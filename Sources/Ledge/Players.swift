import AppKit
import ImageIO

/// The two apps Ledge follows.
enum Source: CaseIterable {
    case music, spotify

    var bundleID: String { self == .music ? "com.apple.Music" : "com.spotify.client" }
    var appName: String { self == .music ? "Music" : "Spotify" }
}

/// What a player told us about its current song.
struct NowPlaying: Equatable {
    var playing: Bool
    var id: String
    var name: String
    var artist: String
    var duration: Double
    var position: Double
    var artworkURL: String?
}

enum Reply: Equatable {
    case song(NowPlaying)
    case nothing   // stopped, or not running
    case noAnswer  // too slow, or between songs: says nothing about what's playing
    case denied    // the user said no to macOS's permission prompt
    case needsPermission
}

enum Command { case playPause, next, previous }

/// Everything the model needs from the outside world, so tests can stand in a
/// pretend player. All callbacks arrive on the main thread.
protocol PlayerLink: AnyObject {
    func isRunning(_ s: Source) -> Bool
    /// `started` fires when the request is actually sent, not when it's queued.
    func status(_ s: Source, started: @escaping () -> Void, reply: @escaping (Reply) -> Void)
    func artwork(_ s: Source, for song: NowPlaying, reply: @escaping (NSImage?) -> Void)
    func send(_ c: Command, to s: Source, done: @escaping () -> Void)
}

/// Talks to Music and Spotify with AppleScript.
final class ScriptLink: PlayerLink {
    // ALL AppleScript runs on this one serial queue. It isn't safe to run from
    // several threads at once: concurrent use deadlocked its compiler (v1.7-1.9).
    private let queue = DispatchQueue(label: "ledge.scripting", qos: .userInitiated,
                                      autoreleaseFrequency: .workItem)
    /// Scripts compiled once and reused (touched only on `queue`).
    private var compiled: [String: NSAppleScript] = [:]

    func isRunning(_ s: Source) -> Bool {
        // Treat a terminating app as gone, so we never script it back to life.
        NSRunningApplication.runningApplications(withBundleIdentifier: s.bundleID)
            .contains { !$0.isTerminated }
    }

    func status(_ s: Source, started: @escaping () -> Void, reply: @escaping (Reply) -> Void) {
        queue.async {
            DispatchQueue.main.async(execute: started)
            let r = self.ask(s)
            DispatchQueue.main.async { reply(r) }
        }
    }

    func send(_ c: Command, to s: Source, done: @escaping () -> Void) {
        let verb: String
        switch c {
        case .playPause: verb = "playpause"
        case .next: verb = "next track"
        // Music's `back track` restarts the song first, then goes back: the native feel.
        case .previous: verb = s == .music ? "back track" : "previous track"
        }
        queue.async {
            _ = self.run("with timeout of 3 seconds\ntell application \"\(s.appName)\" to \(verb)\nend timeout", on: s)
            DispatchQueue.main.async(execute: done)
        }
    }

    func artwork(_ s: Source, for song: NowPlaying, reply: @escaping (NSImage?) -> Void) {
        switch s {
        case .spotify:
            guard let url = song.artworkURL.flatMap(URL.init(string:)) else { return reply(nil) }
            URLSession.shared.dataTask(with: url) { data, _, _ in
                let img = data.flatMap(Self.thumbnail)
                DispatchQueue.main.async { reply(img) }
            }.resume()
        case .music:
            queue.async {
                // The song may have changed while this waited its turn, so the answer
                // says which song the picture belongs to.
                var img: NSImage?
                if case .success(let d) = self.run(Self.musicArtwork, on: s),
                   d.atIndex(1)?.stringValue == song.id, let data = d.atIndex(2)?.data {
                    img = Self.thumbnail(data)
                }
                DispatchQueue.main.async { reply(img) }
            }
        }
    }

    /// Covers can be 3000px square (36 MB in memory each) but are shown at 46pt.
    static func thumbnail(_ data: Data) -> NSImage? {
        let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 184] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }

    // MARK: - Running scripts (on `queue`)

    private enum Outcome { case success(NSAppleEventDescriptor), failure(Int), notRunning }

    private func run(_ source: String, on s: Source) -> Outcome {
        // Checked immediately before compiling or sending: either one would
        // relaunch an app that has quit.
        guard isRunning(s) else { return .notRunning }
        var err: NSDictionary?
        if compiled[source] == nil, let fresh = NSAppleScript(source: source), fresh.compileAndReturnError(&err) {
            compiled[source] = fresh
        }
        guard let script = compiled[source] else { return .failure(Self.code(err)) }
        err = nil
        let out = script.executeAndReturnError(&err)
        guard let err else { return .success(out) }
        let code = Self.code(err)
        // Anything but "slow" or "not allowed" may mean the app was updated or
        // relaunched under us, so prepare the script afresh next time.
        if ![-1712, -1743, -1744].contains(code) { compiled[source] = nil }
        return .failure(code)
    }

    private static func code(_ err: NSDictionary?) -> Int { (err?[NSAppleScript.errorNumber] as? Int) ?? 0 }

    private func ask(_ s: Source) -> Reply {
        switch run(s == .music ? Self.musicStatus : Self.spotifyStatus, on: s) {
        case .notRunning: return .nothing
        case .failure(let code):
            NSLog("Ledge: %@ status error %d", s.appName, code)
            return code == -1743 ? .denied : code == -1744 ? .needsPermission : .noAnswer
        case .success(let d): return Self.parse(d.stringValue ?? "")
        }
    }

    static func parse(_ text: String) -> Reply {
        let p = text.components(separatedBy: "|~|")
        if p[0] == "stopped" { return .nothing }
        // Playing, but the song couldn't be read: it's between songs.
        guard p.count >= 6, !p[5].isEmpty else { return .noAnswer }
        func number(_ t: String) -> Double { Double(t.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        return .song(NowPlaying(playing: p[0] != "paused", id: p[5], name: p[3], artist: p[4],
                                duration: number(p[2]), position: number(p[1]),
                                artworkURL: p.count > 6 ? p[6] : nil))
    }

    // `with timeout` covers a slow app. It does NOT cover macOS waiting on a
    // permission prompt; the model watches for that.
    private static func statusScript(_ app: String, duration: String, id: String) -> String {
        """
        with timeout of 3 seconds
        tell application "\(app)"
            set theState to (player state as string)
            if theState is "stopped" then return theState
            try
                set t to current track
                return theState & "|~|" & (player position as string) & "|~|" & ((\(duration)) as string) & "|~|" & (name of t) & "|~|" & (artist of t) & "|~|" & \(id)
            on error number n
                if n is -1712 then error number n
                return theState
            end try
        end tell
        end timeout
        """
    }
    private static let musicStatus = statusScript("Music", duration: "duration of t", id: "(persistent ID of t)")
    private static let spotifyStatus = statusScript("Spotify", duration: "(duration of t) / 1000",
                                                    id: "(id of t) & \"|~|\" & (artwork url of t)")
    private static let musicArtwork = """
        with timeout of 5 seconds
        tell application "Music"
            set t to current track
            return {persistent ID of t, raw data of artwork 1 of t}
        end tell
        end timeout
        """
}
