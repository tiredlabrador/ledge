import AppKit

// Runs PlayerModel against a pretend player and a pretend clock: no real apps,
// no waiting. Run with ./test.sh

final class World: PlayerLink {
    var time: TimeInterval = 1000
    private var queue: [(at: TimeInterval, n: Int, run: () -> Void)] = []
    private var n = 0
    func later(_ d: TimeInterval, _ f: @escaping () -> Void) { n += 1; queue.append((time + d, n, f)) }

    /// Move the clock on, ticking the model once a second like the real app.
    func run(_ seconds: TimeInterval) {
        let end = time + seconds
        while let next = queue.filter({ $0.at <= end }).min(by: { ($0.at, $0.n) < ($1.at, $1.n) }) {
            queue.removeAll { $0.n == next.n }
            time = max(time, next.at)
            next.run()
        }
        time = end
    }

    var running: Set<Source> = [.music, .spotify]
    var replies: [Source: Reply] = [.music: .nothing, .spotify: .nothing]
    var delay = 0.05
    var hang: Set<Source> = []      // request goes out, nothing ever comes back
    var asked: [Source] = []
    var commands: [Command] = []
    var covers: [String: NSImage] = [:]
    var coverRequests = 0

    func isRunning(_ s: Source) -> Bool { running.contains(s) }
    func status(_ s: Source, started: @escaping () -> Void, reply: @escaping (Reply) -> Void) {
        asked.append(s)
        started()
        if hang.contains(s) { return }
        let r = replies[s]! // the answer as of when it was asked
        later(delay) { reply(r) }
    }
    func artwork(_ s: Source, for song: NowPlaying, reply: @escaping (NSImage?) -> Void) {
        coverRequests += 1
        later(0.1) { reply(self.covers[song.id]) }
    }
    func send(_ c: Command, to s: Source, done: @escaping () -> Void) {
        commands.append(c)
        later(0.05, done)
    }
}

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    print(ok ? "  ok    " : "  FAIL  ", what, ok ? "" : "(line \(line))")
    if !ok { failures += 1 }
}
func song(_ id: String, playing: Bool = true, at p: Double = 0, length: Double = 200) -> Reply {
    .song(NowPlaying(playing: playing, id: id, name: "Song \(id)", artist: "Artist", duration: length, position: p))
}
func test(_ name: String, _ body: (World, PlayerModel) -> Void) {
    print(name)
    for k in ["LedgeHideDelay", "LedgeHideOnLaptop"] { UserDefaults.standard.removeObject(forKey: k) }
    let w = World()
    let m = PlayerModel(link: w, now: { w.time }, later: w.later)
    m.onUpdate = { [unowned m] in if m.visible != m.shouldShow { m.visible = m.shouldShow } }
    func beat() { m.tick(); w.later(1, beat) }
    w.later(0, beat) // first question goes out once the test has set its scene
    body(w, m)
}

test("A new song appears as soon as the player announces it") { w, m in
    w.replies[.spotify] = song("A"); w.run(1)
    check(m.track?.id == "A" && m.shouldShow, "shows A")
    w.run(0.3); w.replies[.spotify] = song("B"); m.playerAnnounced(.spotify, state: "Playing"); w.run(0.1)
    check(m.track?.id == "B", "B within a tenth of a second")
}

test("An announcement during a request isn't lost") { w, m in
    w.delay = 0.5; w.replies[.music] = song("A"); w.run(1)
    m.playerAnnounced(.music, state: "Playing"); w.run(0.1)
    w.replies[.music] = song("B"); m.playerAnnounced(.music, state: "Playing"); w.run(1)
    check(m.track?.id == "B", "asks again and finds B")
}

test("The play/pause button doesn't flick back") { w, m in
    w.delay = 0.4; w.replies[.music] = song("A"); w.run(2)
    var seen: [Bool] = []; let sub = m.$isPlaying.sink { seen.append($0) }
    m.playerAnnounced(.music, state: "Playing")  // an answer saying "playing" is on its way
    w.run(0.1); m.playPause(); w.replies[.music] = song("A", playing: false); w.run(3)
    check(seen == [true, false], "goes playing to paused once, saw \(seen)")
    check(w.commands == [.playPause], "sent one command"); sub.cancel()
}

test("A failed press corrects itself") { w, m in
    w.replies[.music] = song("A"); w.run(2); m.playPause()
    check(!m.isPlaying, "looks paused at once"); w.run(1)
    check(m.isPlaying, "goes back to playing when the player says so")
}

test("One slow answer doesn't make the widget vanish, a dead player does") { w, m in
    w.replies[.spotify] = song("A"); w.run(6)
    w.replies[.spotify] = .noAnswer; w.run(6)
    check(m.shouldShow && m.track?.id == "A", "still up after a hiccup")
    w.replies[.spotify] = song("A"); w.run(2); w.replies[.spotify] = .noAnswer; w.run(16)
    check(m.track == nil, "gone once it can't be confirmed")
}

test("A request that never returns") { w, m in
    var prompts = 0; m.onNeedsPrompt = { prompts += 1 }
    w.replies[.spotify] = song("A"); w.run(3); w.hang = [.spotify]; w.run(11)
    check(prompts == 1, "comes forward once for the permission prompt")
    w.run(8); check(m.track == nil, "old song cleared")
    w.hang = [.music]; w.run(30); check(prompts == 2, "and once for the other app when it needs it")
}

test("Never asks a player that's closed or closing") { w, m in
    w.running = [.spotify]; w.replies[.spotify] = song("A", playing: false); w.run(20)
    check(!w.asked.contains(.music), "Music left alone while closed")
    let before = w.asked.count; m.playerAnnounced(.spotify, state: "Stopped")
    m.hovering = true; w.run(1.2)
    check(w.asked.count == before, "holds off when a player announces it stopped, even if hovered")
    m.hovering = false
    w.running = []; w.run(30); check(w.asked.count == before, "and never asks once it has gone")
    check(m.track == nil, "song cleared")
}

test("Closing one player doesn't bring up the other's paused song") { w, m in
    w.replies = [.spotify: song("S"), .music: song("M", playing: false)]; w.run(3)
    check(m.track?.id == "S", "Spotify playing wins")
    w.running = [.music]; w.run(3); check(!m.shouldShow, "hidden, not showing Music's")
}

test("Lingers after pausing, then hides") { w, m in
    w.replies[.music] = song("A"); w.run(3); w.replies[.music] = song("A", playing: false)
    m.playerAnnounced(.music, state: "Paused"); w.run(115); check(m.shouldShow, "still up at 115s")
    w.run(10); check(!m.shouldShow, "gone by 125s")
}

test("Starting with a paused song stays hidden") { w, m in
    w.replies[.spotify] = song("A", playing: false); w.run(5); check(!m.shouldShow, "hidden")
    m.setHideDelay(.infinity); check(m.shouldShow, "unless set to never hide")
}

test("Hiding for a few seconds") { w, m in
    var over = true; m.isMouseOverWidget = { over }
    w.replies[.music] = song("A"); w.run(2); m.snooze(5); check(!m.shouldShow, "hides")
    w.run(10); check(!m.shouldShow, "stays away while the mouse is there")
    over = false; w.run(1); check(m.shouldShow, "returns after")
}

test("Off entirely on the laptop screen") { w, m in
    var laptop = true; m.isOnLaptopScreen = { laptop }
    w.replies[.music] = song("A"); w.run(3); m.setHideOnLaptop(true)
    let n = w.asked.count; w.run(60); m.playerAnnounced(.music, state: "Playing")
    check(!m.shouldShow && w.asked.count == n, "hidden, and asks nothing for a minute")
    laptop = false; m.tick(); w.run(0.2); check(m.shouldShow, "back at once on the big screen")
}

test("Coming back from the laptop screen") { w, m in
    var laptop = false, prompts = 0; m.isOnLaptopScreen = { laptop }; m.onNeedsPrompt = { prompts += 1 }
    w.replies = [.spotify: song("S"), .music: song("M", playing: false)]; m.setHideOnLaptop(true); w.run(3)
    w.replies[.spotify] = song("S", playing: false); m.playerAnnounced(.spotify, state: "Paused"); w.run(1)
    laptop = true; m.tick(); w.run(5); laptop = false; m.tick(); w.run(1)
    check(m.track?.id == "S" && m.shouldShow, "Spotify's song again, not Music's paused one")
    w.hang = [.music]; w.run(5); laptop = true; m.tick(); w.run(5); laptop = false; m.tick(); w.run(8)
    check(prompts == 1, "a stuck permission request is still dealt with")
}

test("Covers") { w, m in
    let a = NSImage(size: .init(width: 1, height: 1)), b = NSImage(size: .init(width: 1, height: 1))
    w.replies[.music] = song("A"); w.run(0.3); check(m.artwork == nil, "not ready yet")
    w.covers["A"] = a; w.run(2); check(m.artwork === a, "tries again")
    w.covers["B"] = b; w.replies[.music] = song("B"); m.playerAnnounced(.music, state: nil); w.run(0.06)
    check(m.artwork == nil, "never shows the last song's cover"); w.run(0.2); check(m.artwork === b, "B's cover")
    let n = w.coverRequests; w.replies[.music] = song("A"); m.playerAnnounced(.music, state: nil); w.run(0.06)
    check(m.artwork === a && w.coverRequests == n, "A again is instant, from memory")
}

test("Time remaining keeps moving between answers") { w, m in
    w.replies[.music] = song("A", at: 50); w.run(3.5)
    w.replies[.music] = song("A", at: 53.5); m.hovering = true
    check(abs(m.position - 53) < 1, "right the moment you hover, \(m.position)")
    let p = m.position; w.run(3); check(m.position > p + 2, "counts on")
}

test("Quiet when nothing changes") { w, m in
    w.replies[.music] = song("A", at: 1); w.run(3)
    var redraws = 0; let sub = m.objectWillChange.sink { redraws += 1 }; let n = w.asked.count
    w.run(60)
    check(redraws == 0, "no redraws in a minute, saw \(redraws)")
    check(w.asked.count - n <= 26, "few questions in a minute (was 120), saw \(w.asked.count - n)"); sub.cancel()
}

test("Reading what a player says") { _, _ in
    check(ScriptLink.parse("stopped") == .nothing, "stopped")
    check(ScriptLink.parse("playing") == .noAnswer, "between songs is not an empty song")
    if case .song(let s) = ScriptLink.parse("fast forwarding|~|12,5|~|200|~|N|~|A|~|id") {
        check(s.playing && s.position == 12.5 && s.duration == 200, "fast forwarding, comma decimals")
    } else { check(false, "parses") }
    let big = NSImage(size: .init(width: 3000, height: 3000), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
    let small = ScriptLink.thumbnail(big.tiffRepresentation!)
    check(small.map { $0.size.width <= 184 } ?? false, "big covers shrunk")
}

print(failures == 0 ? "\nAll good" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
