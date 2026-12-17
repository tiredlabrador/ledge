import AppKit
import SwiftUI

// MARK: - Panel

/// Borderless, non-activating panel that floats above the desktop, never steals
/// focus, hides over full-screen apps, and can be dragged by its background.
final class FloatPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false // the SwiftUI glass draws its own
        hidesOnDeactivate = false
        isMovable = true
        isMovableByWindowBackground = false // we move the window ourselves (no magnetism)
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Don't let AppKit pull the window back inside the screen while dragging —
    /// this is what caused the "sticking at the edges" feel. Fully free placement.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = PlayerModel()
    private var panel: FloatPanel!
    private var visible = false
    private var activity: NSObjectProtocol?
    private var seeThrough = false
    private var seeThroughTimer: Timer?
    private var fade = 0 // which fade is the latest

    // Keep in sync with WidgetView.glassW / glassH / margin.
    private static let glassW: CGFloat = 270
    private static let glassH: CGFloat = 60
    private static let margin: CGFloat = 16
    private static var windowSize: NSSize {
        NSSize(width: glassW + margin * 2, height: glassH + margin * 2)
    }
    // Spots are measured from their own screen's corner, so they still mean the
    // same place when screens are rearranged or one is unplugged.
    private static let spotKey = "LedgeSpots" // [displayID: [x, y]] current spot
    private static let homeKey = "LedgeHomes" // [displayID: [x, y]] user's home spot
    /// Where versions before 1.11 kept them, measured from the main screen's corner.
    private static let oldKeys = [spotKey: "LedgePositions", homeKey: "LedgeDefaults"]

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep polling timers accurate even while the window is invisible (no App Nap).
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Now-playing polling"
        )

        let p = FloatPanel(contentRect: NSRect(origin: .zero, size: Self.windowSize))
        p.contentView = NSHostingView(rootView: WidgetView(model: model, ui: WidgetUIState()))
        p.delegate = self
        p.alphaValue = 0
        p.ignoresMouseEvents = true
        panel = p

        reposition()
        p.orderFrontRegardless()

        model.onSetDefault = { [weak self] in self?.setDefaultPosition() }
        model.onResetPosition = { [weak self] in self?.resetPosition() }
        model.currentWindowOrigin = { [weak self] in self?.panel.frame.origin ?? .zero }
        model.onMoveWindowTo = { [weak self] p in self?.panel.setFrameOrigin(p) }
        model.onDragEnded = { [weak self] in self?.saveCurrentPosition() }
        model.onNeedsPrompt = { NSApp.activate(ignoringOtherApps: true) }
        model.isMouseOverWidget = { [weak self] in
            guard let self else { return false }
            return self.glassRect.contains(NSEvent.mouseLocation)
        }
        model.onUpdate = { [weak self] in self?.sync() }
        model.isOnLaptopScreen = { [weak self] in
            guard let self, let screen = self.dockScreen(),
                  let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayIsBuiltin(n.uint32Value) != 0
        }
        model.start()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if !self.model.hiddenByLaptopRule { self.reposition() } // else don't flash up there
            self.model.tick()
        }
    }

    /// Opening Ledge again while it's running is the way back if it's hidden by
    /// "Hide on Laptop Screen" — otherwise there'd be nothing to right-click.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.hiddenByLaptopRule { model.setHideOnLaptop(false) }
        return false
    }

    /// Fade the panel in/out to match whether music is (recently) playing.
    private func sync() {
        updateSeeThroughTimer()
        let should = model.shouldShow
        guard should != visible else { return }
        visible = should
        if should { reposition() } // place it correctly as it appears
        model.visible = should
        updateSeeThroughTimer()
        applyAppearance(duration: should ? 0.45 : 0.9)
    }

    /// One place decides opacity and click-through, from visibility + see-through.
    private func applyAppearance(duration: Double) {
        // An invisible or ghosted window must never eat clicks meant for what's behind.
        panel.ignoresMouseEvents = !visible || seeThrough
        let target: CGFloat = !visible ? 0 : (seeThrough ? 0.12 : 1)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = target
        }
        // While the display is asleep, fades neither run nor report finishing, which
        // would leave Ledge invisible on waking. So settle the result on a timer.
        fade += 1
        let latest = fade
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak self] in
            guard let self, self.fade == latest else { return } // a newer fade took over
            if self.panel.alphaValue != target { self.panel.alphaValue = target }
        }
    }

    // MARK: - See-through (tap Option over the widget)

    /// The visible glass pill, excluding the transparent shadow margin.
    private var glassRect: NSRect {
        panel.frame.insetBy(dx: Self.margin, dy: Self.margin)
    }

    /// Watch the Option key only while the cursor is over the widget. Reads the
    /// live modifier state directly, so it needs no extra permissions.
    private func updateSeeThroughTimer() {
        if visible && model.seeThroughEnabled
            && (seeThrough || model.hovering || glassRect.contains(NSEvent.mouseLocation)) {
            guard seeThroughTimer == nil else { return }
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.checkSeeThrough() }
            RunLoop.main.add(t, forMode: .common)
            seeThroughTimer = t
        } else {
            seeThroughTimer?.invalidate()
            seeThroughTimer = nil
            if seeThrough { setSeeThrough(false) }
        }
    }

    /// Option over the widget → ghost it. It stays ghosted until the mouse leaves,
    /// so you can let go of Option and click behind it normally (an Option-click
    /// would mean something different in most apps).
    private func checkSeeThrough() {
        let over = glassRect.contains(NSEvent.mouseLocation)
        if !seeThrough {
            if over && NSEvent.modifierFlags.contains(.option) { setSeeThrough(true) }
        } else if !over {
            setSeeThrough(false)
        }
        if !over { updateSeeThroughTimer() } // left: stop watching
    }

    private func setSeeThrough(_ on: Bool) {
        seeThrough = on
        model.seeThrough = on
        applyAppearance(duration: on ? 0.12 : 0.25)
    }

    // MARK: - Positioning

    /// Move the panel to its remembered spot on the current dock screen, or, if it
    /// has never been placed there, to a sensible default just above the dock.
    private func reposition() {
        guard let screen = dockScreen() else { return }

        // Prefer exactly where it was last left; else the user's saved default;
        // else the built-in bottom-left home.
        let last = spot(Self.spotKey, on: screen), home = spot(Self.homeKey, on: screen)
        let origin = last ?? home ?? homeOrigin(for: screen)

        let frame = NSRect(origin: origin, size: Self.windowSize)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// Save wherever the widget currently sits as this screen's default "home".
    private func setDefaultPosition() {
        saveSpot(under: Self.homeKey)
    }

    /// Jump back to the saved default home (or the built-in bottom-left one).
    private func resetPosition() {
        guard let screen = screenContaining(panel.frame) ?? dockScreen() else { return }
        let target = spot(Self.homeKey, on: screen) ?? homeOrigin(for: screen)
        panel.setFrameOrigin(target)
        saveCurrentPosition()
    }

    /// Built-in home: bottom-left, just above the dock band.
    private func homeOrigin(for screen: NSScreen) -> NSPoint {
        let v = screen.visibleFrame // what's left after the Dock, whichever side it's on
        let y = max(v.minY, screen.frame.minY + 8)
        return NSPoint(x: v.minX + 12 - Self.margin, y: y + 6 - Self.margin)
    }

    /// Remember the current spot. Called only after the user drags or resets,
    /// not on every window move, because macOS also shifts windows around when
    /// displays sleep or reconnect, and those moves overwrote the chosen spot.
    private func saveCurrentPosition() { saveSpot(under: Self.spotKey) }

    // MARK: - Position storage / screen helpers

    private func spots(_ key: String) -> [String: [Double]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
    }

    private func saveSpot(under key: String) {
        guard let screen = screenContaining(panel.frame) else { return }
        var all = spots(key)
        let o = panel.frame.origin, c = screen.frame.origin
        all[displayID(for: screen)] = [Double(o.x - c.x), Double(o.y - c.y)]
        UserDefaults.standard.set(all, forKey: key)
    }

    /// The saved spot, or nil if there isn't one that can be seen on this screen.
    private func spot(_ key: String, on screen: NSScreen) -> NSPoint? {
        let id = displayID(for: screen), f = screen.frame
        func place(_ xy: [Double]?) -> NSPoint? {
            guard let xy, xy.count == 2 else { return nil }
            let p = NSPoint(x: f.minX + xy[0], y: f.minY + xy[1])
            return isReasonablyVisible(NSRect(origin: p, size: Self.windowSize), on: screen) ? p : nil
        }
        var all = spots(key)
        if let xy = all[id] { return place(xy) }
        // Not seen since updating: convert the old entry now, while this screen is
        // here to measure against. If it was the main screen then, it needs no change.
        guard let old = spots(Self.oldKeys[key]!)[id], old.count == 2 else { return nil }
        for xy in [[old[0] - f.minX, old[1] - f.minY], old] {
            guard let p = place(xy) else { continue }
            all[id] = xy
            UserDefaults.standard.set(all, forKey: key)
            return p
        }
        return nil
    }

    /// A key that identifies the physical monitor. macOS hands a display a NEW
    /// number each time it reconnects (sleep, replug), so keying by that number
    /// lost the saved spot every time; the display's UUID stays the same.
    private func displayID(for screen: NSScreen) -> String {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return "main" }
        if let uuid = CGDisplayCreateUUIDFromDisplayID(num.uint32Value)?.takeRetainedValue(),
           let str = CFUUIDCreateString(nil, uuid) as String? {
            return str
        }
        return num.stringValue
    }

    /// Whichever screen currently hosts the Dock, on any side. If the Dock is set
    /// to hide itself there's no telling, so use the main display: always the same
    /// one, rather than whichever was clicked last.
    private func dockScreen() -> NSScreen? {
        NSScreen.screens.first {
            $0.visibleFrame.minY - $0.frame.minY > 8
                || $0.visibleFrame.minX - $0.frame.minX > 8
                || $0.frame.maxX - $0.visibleFrame.maxX > 8
        } ?? NSScreen.screens.first
    }

    private func screenContaining(_ frame: NSRect) -> NSScreen? {
        let c = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first { $0.frame.contains(c) }
            ?? NSScreen.screens.max { a, b in
                a.frame.intersection(frame).area < b.frame.intersection(frame).area
            }
    }

    /// True if enough of the widget lands on the screen that it isn't lost. Used
    /// only to fall back to the default, never to move an otherwise-fine spot.
    private func isReasonablyVisible(_ frame: NSRect, on screen: NSScreen) -> Bool {
        let i = screen.frame.intersection(frame)
        return i.width > 60 && i.height > 40
    }
}

private extension NSRect {
    var area: CGFloat { width * height }
}

// MARK: - Bootstrap

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
