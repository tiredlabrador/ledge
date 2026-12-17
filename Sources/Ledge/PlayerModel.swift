import AppKit
import Combine
import ServiceManagement

/// Decides what to show and when. Asks the players through a `PlayerLink`.
final class PlayerModel: NSObject, ObservableObject {

    struct Track: Equatable {
        var name: String
        var artist: String
        var id: String
        var duration: Double
        var source: Source
    }

    @Published private(set) var track: Track?
    @Published private(set) var artwork: NSImage?
    @Published private(set) var isPlaying = false
    /// Kept up to date only while hovered, the only time it's on screen.
    @Published private(set) var position: Double = 0
    @Published var visible = false

    /// Menu actions: save the current spot as this screen's default, and jump back to it.
    var onSetDefault: (() -> Void)?
    var onResetPosition: (() -> Void)?

    /// Window-drag plumbing, set by the app, so the view can move the window
    /// itself (no AppKit edge magnetism).
    var currentWindowOrigin: (() -> CGPoint)?
    var onMoveWindowTo: ((CGPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    /// Something that affects visibility may have changed.
    var onUpdate: (() -> Void)?
    /// macOS is waiting to show a permission prompt, which it only does for an
    /// app that's in front.
    var onNeedsPrompt: (() -> Void)?

    private let link: PlayerLink
    private let now: () -> TimeInterval
    private let later: (TimeInterval, @escaping () -> Void) -> Void

    /// Time is uptime, which stands still during sleep, so a request that was in
    /// flight when the lid closed doesn't look hours late on waking.
    init(link: PlayerLink = ScriptLink(),
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         later: @escaping (TimeInterval, @escaping () -> Void) -> Void = {
             DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
         }) {
        self.link = link
        self.now = now
        self.later = later
        super.init()
    }

    // MARK: - Settings

    /// How long the widget lingers after playback stops. `.infinity` = stay put.
    static let hideDelayOptions: [(label: String, seconds: TimeInterval)] = [
        ("10 seconds", 10),
        ("30 seconds", 30),
        ("1 minute", 60),
        ("2 minutes", 120),
        ("5 minutes", 300),
        ("Never hide", .infinity)
    ]

    @Published private(set) var hideDelay: TimeInterval =
        (UserDefaults.standard.object(forKey: "LedgeHideDelay") as? Double) ?? 120

    func setHideDelay(_ seconds: TimeInterval) {
        hideDelay = seconds
        UserDefaults.standard.set(seconds, forKey: "LedgeHideDelay")
        onUpdate?()
    }

    @Published private(set) var showHideButton: Bool =
        (UserDefaults.standard.object(forKey: "LedgeHideButton") as? Bool) ?? true

    func toggleHideButton() {
        showHideButton.toggle()
        UserDefaults.standard.set(showHideButton, forKey: "LedgeHideButton")
    }

    @Published private(set) var seeThroughEnabled: Bool =
        (UserDefaults.standard.object(forKey: "LedgeSeeThrough") as? Bool) ?? true
    /// Set by the app while the widget is ghosted by the Option key.
    @Published var seeThrough = false

    func toggleSeeThrough() {
        seeThroughEnabled.toggle()
        UserDefaults.standard.set(seeThroughEnabled, forKey: "LedgeSeeThrough")
        onUpdate?()
    }

    /// Stay out of the way entirely on the laptop's own screen (shows only when
    /// the Dock is on an external display).
    @Published private(set) var hideOnLaptop: Bool =
        UserDefaults.standard.bool(forKey: "LedgeHideOnLaptop")

    /// Set by the app: is the Dock (and so Ledge) on the built-in laptop screen?
    var isOnLaptopScreen: (() -> Bool)?

    func setHideOnLaptop(_ on: Bool) {
        hideOnLaptop = on
        UserDefaults.standard.set(on, forKey: "LedgeHideOnLaptop")
        tick()
    }

    var hiddenByLaptopRule: Bool { hideOnLaptop && (isOnLaptopScreen?() ?? false) }

    /// Cached: asking macOS is slow, and the menu is rebuilt on every redraw.
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    private func refreshLaunchAtLogin() {
        let on = SMAppService.mainApp.status == .enabled
        if on != launchAtLogin { launchAtLogin = on }
    }

    func toggleLaunchAtLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
            // Switched off in System Settings: only the user can switch it back on there.
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
        refreshLaunchAtLogin()
    }

    // MARK: - Visibility

    /// Set by the view; the widget stays up while hovered.
    var hovering = false {
        didSet {
            if hovering, !oldValue {
                refreshLaunchAtLogin()
                updatePosition()
                Source.allCases.forEach(askNow) // pick up any scrubbing done in the player
            }
            onUpdate?()
        }
    }

    /// Temporary manual hide ("get out of the way for a bit"). Always timed, so
    /// the widget can never be hidden with no way to bring it back.
    static let snoozeOptions: [(label: String, seconds: TimeInterval)] = [
        ("30 seconds", 30),
        ("1 minute", 60),
        ("5 minutes", 300)
    ]
    /// How long the hover "hide" button tucks the widget away.
    static let quickHideSeconds: TimeInterval = 5
    private var hiddenUntil: TimeInterval?

    /// Set by the app: is the cursor over where the widget sits (even while hidden)?
    var isMouseOverWidget: (() -> Bool)?

    func snooze(_ seconds: TimeInterval) {
        hiddenUntil = now() + seconds
        hovering = false // drop hover so it actually disappears under the cursor
    }

    /// Which app last played, and when. Only that app's song lingers: quitting
    /// Spotify mustn't bring up whatever is sitting paused in Music.
    private var lastPlayed: (source: Source, at: TimeInterval)?

    var shouldShow: Bool {
        guard let track, !hiddenByLaptopRule else { return false }
        if let until = hiddenUntil {
            // Don't pop back while the cursor is still where the widget sits:
            // it would land on top of whatever you're clicking.
            if now() < until || (isMouseOverWidget?() ?? false) { return false }
            hiddenUntil = nil
        }
        if isPlaying || hovering || hideDelay == .infinity { return true }
        guard let last = lastPlayed, last.source == track.source else { return false }
        return now() - last.at < hideDelay
    }

    // MARK: - Asking the players

    private struct Feed {
        var song: NowPlaying?
        var songAt: TimeInterval = 0       // when `song.position` was true
        var waiting = false
        var askAgain = false               // something changed while we were waiting
        var askedAt: TimeInterval = -.infinity
        var startedAt: TimeInterval?       // when the request really went out
        var unansweredSince: TimeInterval?
        var holdUntil: TimeInterval = -.infinity // don't ask before this
        var generation = 0                 // bumped to disown a request in flight
    }
    private var feeds: [Source: Feed] = [.music: Feed(), .spotify: Feed()]
    private var prompted: Set<Source> = []
    private var suspended = false
    private var timer: Timer?

    func start() {
        tick()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common) // keep going while a menu is open
        timer = t

        // Both players announce every change, so the regular asking below is only
        // a safety net and can be slow.
        // `deliverImmediately`: otherwise macOS may hold them until Ledge is in front.
        let dnc = DistributedNotificationCenter.default()
        for (name, action) in [("com.apple.Music.playerInfo", #selector(musicAnnounced)),
                               ("com.spotify.client.PlaybackStateChanged", #selector(spotifyAnnounced))] {
            dnc.addObserver(self, selector: action, name: .init(name), object: nil,
                            suspensionBehavior: .deliverImmediately)
        }
    }

    @objc private func musicAnnounced(_ n: Notification) {
        playerAnnounced(.music, state: n.userInfo?["Player State"] as? String)
    }
    @objc private func spotifyAnnounced(_ n: Notification) {
        playerAnnounced(.spotify, state: n.userInfo?["Player State"] as? String)
    }

    func playerAnnounced(_ s: Source, state: String?) {
        guard !suspended else { return }
        // "Stopped" is often an app quitting. Scripting it at that moment would
        // bring it back to life, so let it finish first.
        if state == "Stopped" {
            feeds[s]!.holdUntil = now() + 1.5
            later(1.5) { [weak self] in self?.askNow(s) }
        } else {
            askNow(s)
        }
    }

    func tick() {
        // Nothing to show on this screen, so don't spend battery asking.
        if hiddenByLaptopRule {
            if !suspended {
                suspended = true
                // A request still out keeps its place: it may be stuck on a permission
                // prompt, which needs dealing with when we're back.
                for s in Source.allCases { feeds[s]!.song = nil; feeds[s]!.askedAt = -.infinity }
                resolve()
            }
            onUpdate?()
            return
        }
        suspended = false

        for s in Source.allCases {
            guard link.isRunning(s) else {
                if feeds[s]!.song != nil || feeds[s]!.waiting { feeds[s] = Feed(generation: feeds[s]!.generation + 1) }
                continue
            }
            let f = feeds[s]!
            if f.waiting, let t = f.startedAt, now() - t > 6 {
                // Longer than any script's own time limit: macOS is holding the
                // request for a permission prompt it can't show behind other apps.
                bringUpPrompt(for: s)
            }
            // Don't leave up a song the player hasn't confirmed for a while.
            if let t = f.unansweredSince, now() - t > 8 { feeds[s]!.song = nil }
            let interval: TimeInterval = isPlaying || visible ? 5 : 15
            if !f.waiting, now() - f.askedAt >= interval { askNow(s) }
        }
        resolve()
    }

    private func bringUpPrompt(for s: Source) {
        if prompted.insert(s).inserted { onNeedsPrompt?() }
    }

    private func askNow(_ s: Source) {
        guard !suspended, now() >= feeds[s]!.holdUntil, link.isRunning(s) else { return }
        if feeds[s]!.waiting { feeds[s]!.askAgain = true; return }
        feeds[s]!.waiting = true
        feeds[s]!.askAgain = false
        feeds[s]!.askedAt = now()
        feeds[s]!.startedAt = nil
        if feeds[s]!.unansweredSince == nil { feeds[s]!.unansweredSince = now() }
        let generation = feeds[s]!.generation
        link.status(s, started: { [weak self] in
            guard let self, self.feeds[s]!.generation == generation else { return }
            self.feeds[s]!.startedAt = self.now()
        }, reply: { [weak self] r in
            self?.received(r, from: s, generation: generation)
        })
    }

    private func received(_ r: Reply, from s: Source, generation: Int) {
        guard feeds[s]!.generation == generation else { return }
        feeds[s]!.waiting = false
        feeds[s]!.startedAt = nil
        if suspended { return }
        switch r {
        case .song(let song):
            feeds[s]!.song = song
            feeds[s]!.songAt = now()
            feeds[s]!.unansweredSince = nil
        case .nothing:
            feeds[s]!.song = nil
            feeds[s]!.unansweredSince = nil
        case .needsPermission:
            feeds[s]!.askedAt = -.infinity
            bringUpPrompt(for: s)
        case .noAnswer: // keep what we had for now, and try again in a second
            feeds[s]!.askedAt = -.infinity
        case .denied:
            feeds[s]!.song = nil
            feeds[s]!.unansweredSince = nil
            feeds[s]!.holdUntil = now() + 60
        }
        if feeds[s]!.askAgain { askNow(s) }
        resolve()
    }

    /// Work out which song to show from what each player last said.
    private func resolve() {
        let m = feeds[.music]!.song, sp = feeds[.spotify]!.song
        // Whichever app is actually playing wins; otherwise stick with the one that last did.
        let source: Source?
        if m?.playing == true { source = .music }
        else if sp?.playing == true { source = .spotify }
        else if (lastPlayed?.source ?? track?.source) == .spotify, sp != nil { source = .spotify }
        else if m != nil { source = .music }
        else { source = sp == nil ? nil : .spotify }

        // Publish only real changes: each one redraws the widget.
        guard let source, let song = feeds[source]!.song else {
            if track != nil { track = nil; artwork = nil }
            if isPlaying { isPlaying = false }
            onUpdate?()
            return
        }
        let new = Track(name: song.name, artist: song.artist, id: song.id, duration: song.duration, source: source)
        let changed = new.id != track?.id || new.source != track?.source
        if new != track { track = new }
        if isPlaying != song.playing { isPlaying = song.playing }
        if song.playing { lastPlayed = (source, now()) }
        if changed { showArtwork(for: song, from: source) }
        if hovering { updatePosition() }
        onUpdate?()
    }

    private func updatePosition() {
        guard let s = track?.source, let song = feeds[s]!.song else { return }
        let p = song.position + (song.playing ? now() - feeds[s]!.songAt : 0)
        position = song.duration > 0 ? min(p, song.duration) : p
    }

    // MARK: - Artwork

    private let artworkCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 50
        return c
    }()

    private func showArtwork(for song: NowPlaying, from s: Source) {
        let cached = artworkCache.object(forKey: song.id as NSString)
        if artwork !== cached { artwork = cached }
        if cached == nil { fetchArtwork(for: song, from: s, retries: [1, 3]) }
    }

    /// Covers for streamed songs often aren't ready the moment the song starts.
    private func fetchArtwork(for song: NowPlaying, from s: Source, retries: [TimeInterval]) {
        link.artwork(s, for: song) { [weak self] img in
            guard let self else { return }
            if let img { self.artworkCache.setObject(img, forKey: song.id as NSString) }
            guard self.track?.id == song.id else { return }
            if let img {
                self.artwork = img
            } else if let wait = retries.first {
                self.later(wait) { [weak self] in
                    guard let self, self.track?.id == song.id, self.artwork == nil else { return }
                    self.fetchArtwork(for: song, from: s, retries: Array(retries.dropFirst()))
                }
            }
        }
    }

    // MARK: - Controls

    func playPause() {
        guard let s = track?.source, let song = feeds[s]!.song else { return }
        // Show it straight away; the player's own answer confirms or corrects it.
        updatePosition()
        feeds[s]!.song!.position = position
        feeds[s]!.song!.playing = !song.playing
        feeds[s]!.songAt = now()
        send(.playPause, to: s)
        resolve()
    }

    func next() { track.map { send(.next, to: $0.source) } }
    func previous() { track.map { send(.previous, to: $0.source) } }

    private func send(_ c: Command, to s: Source) {
        // An answer already on its way describes the moment before this press, and
        // would flick the button back.
        feeds[s]!.generation += 1
        feeds[s]!.waiting = false
        feeds[s]!.askedAt = now()
        link.send(c, to: s) { [weak self] in
            self?.later(0.15) { [weak self] in self?.askNow(s) }
        }
    }

    // MARK: - Misc

    /// Copy "Title Artist" for the current track to the clipboard.
    func copyTrackInfo() {
        guard let t = track else { return }
        let text = t.artist.isEmpty ? t.name : "\(t.name) \(t.artist)"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func openSourceApp() {
        guard let s = track?.source,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: s.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
