import AppKit
import ApplicationServices
import TatamiCore

/// `free`: a Floating Window keeps its own frame, on the Monitor of its Desk.
enum Placement: Equatable { case frame(Rect), parked, free(on: Rect) }

enum WindowEvent {
    case opened(WindowID, AppWorker, at: Rect, title: String, floating: Bool, initial: Bool)
    /// The Window's title changed (titles identify Windows across a reboot).
    case title(WindowID, String)
    case closed(WindowID)
    case focused(WindowID)
    /// A Tiled Window is not where tatami put it (mouse drag, or the app moved itself).
    case changed(WindowID)
    /// The Window will not grow to its tile.
    case fixed(WindowID)
    /// The size the Window stopped growing at; 0 for a dimension that filled its tile.
    case maximum(WindowID, width: Double, height: Double)
    case nativeFullscreen(WindowID, Bool)
    /// Where the Window really is now (for its border).
    case frame(WindowID, Rect)
}

/// Where hidden Desks park their Windows: the bottom-right corner of all Monitors.
var parkCorner = CGPoint.zero
/// Monitor frames, for centring a Window that stops being tiled.
var monitorRects: [Rect] = []

/// Counts the focus requests of all workers, so one that waited in a slow app's queue knows a newer one was made.
private let focusLock = NSLock()
private var focusRequests = 0

/// All Accessibility traffic for one app, on its own serial queue, so a hung app only stalls itself.
final class AppWorker {
    let app: NSRunningApplication
    private let emit: (WindowEvent) -> Void  // always called on the main queue
    private let queue: DispatchQueue
    private let element: AXUIElement
    private var observer: AXObserver?

    // Touched only on `queue`.
    private var windows: [WindowID: AXUIElement] = [:]
    private var wanted: [WindowID: Placement] = [:]  // what the daemon last asked for
    private var placed: [WindowID: Placement] = [:]  // what was applied successfully
    private var retryScheduled = false
    private var retries: [WindowID: Int] = [:]  // clamped-resize retries for the current target
    private var refusals: [WindowID: Int] = [:]  // placements the app refused outright, for the current target
    private var putBack: [WindowID: Int] = [:]  // times its app moved a window off its tile and it was put back, same
    private var puttingBack: Set<WindowID> = []
    private var sizes: [WindowID: CGSize] = [:]  // last size set, to skip the slow resize call on a Desk switch
    private var saved: [WindowID: CGPoint] = [:]  // position before parking
    private var native: Set<WindowID> = []  // in macOS native fullscreen
    private var leftFullscreen: [WindowID: Date] = [:]  // when: it is on no Space while that animates
    private var hungUntil: UInt64 = 0
    private var scanned = false

    init(app: NSRunningApplication, emit: @escaping (WindowEvent) -> Void) {
        self.app = app
        self.emit = emit
        queue = DispatchQueue(label: "tatami.app.\(app.processIdentifier)")
        element = AXUIElementCreateApplication(app.processIdentifier)
        queue.async { self.start(attempt: 0) }
    }

    /// Call before dropping the worker: the observer holds an unretained pointer to it.
    /// Async: a hung app can hold its queue for seconds, and this is called from the main thread.
    /// The block keeps the worker alive until the observer is gone.
    func invalidate() {
        queue.async { [self] in
            if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
            observer = nil
        }
    }

    func place(_ id: WindowID, _ target: Placement) {
        queue.async { [self] in
            if wanted[id] != target { retries[id] = nil; refusals[id] = nil; putBack[id] = nil }
            wanted[id] = target
            apply(id)
        }
    }

    private func apply(_ id: WindowID) {
        guard let w = windows[id], let target = wanted[id], placed[id] != target, !native.contains(id) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard !hung else { return retryLater() }
        // An app busy with the last move answers the next call late, and its other windows and its focus wait behind.
        defer {
            let took = (DispatchTime.now().uptimeNanoseconds - now) / 1_000_000
            if took > 50 { debug("\(app.localizedName ?? "?") took \(took) ms to place window \(id)") }
        }
        let animated = calm()
        defer { if animated { excite() } }
        var err = AXError.success
        switch target {
        case .frame(let r):
            // Position, size, position: the size can be clamped by the old position, and can shift the origin.
            let p = CGPoint(x: r.x, y: r.y), s = CGSize(width: r.w, height: r.h)
            err = setPosition(w, p)
            if err == .success, sizes[id] != s {
                err = setSize(w, s)
                if err == .success {
                    sizes[id] = s
                    setPosition(w, p)
                    // A window just moved to another Monitor has its resize clamped to the old one until the app
                    // catches up: try again shortly, twice at most (some windows really are smaller than asked).
                    if let got = size(w), got.width < s.width - 1 || got.height < s.height - 1 {
                        if retries[id, default: 0] < 2 {
                            retries[id, default: 0] += 1
                            queue.asyncAfter(deadline: .now() + 0.15) { [self] in
                                guard wanted[id] == target else { return }
                                placed[id] = nil; sizes[id] = nil
                                apply(id)
                            }
                        } else {
                            // Still smaller after the retries, and no longer changing: a window with a maximum size.
                            // The Window beside it gets what it leaves (Rex's Settings window stops at 900 px wide).
                            // Far short of its tile (System Settings) it floats, rather than leave it half empty.
                            // ponytail: 32 and 100 px thresholds, so a terminal snapping to whole character cells is
                            // neither. Raise the first if a big font makes a terminal's neighbour creep.
                            func short(_ z: CGSize?, by d: CGFloat) -> Bool { z.map { $0.width < s.width - d || $0.height < s.height - d } ?? false }
                            var last = size(w), still = 0
                            for _ in 0..<20 where short(last, by: 32) && still < 3 {
                                usleep(50_000)
                                let next = size(w)
                                still = next == last ? still + 1 : 0
                                last = next
                            }
                            if let got = last, short(got, by: 32) {
                                send(.maximum(id, width: got.width < s.width - 32 ? got.width : 0,
                                              height: got.height < s.height - 32 ? got.height : 0))
                                if short(got, by: 100) { send(.fixed(id)) }
                            }
                        }
                    }
                }
            }
        case .parked:
            guard let p = position(w) else { return }
            saved[id] = p
            err = setPosition(w, parkCorner)
        case .free(let home):
            defer {
                // Its Desk shows on another Monitor (sent or moved there): the Window follows, same spot on that one.
                // Only when the target changes, so dragging it across Monitors by hand is not fought.
                if err == .success, let r = frame(w), !home.contains(r.x + r.w / 2, r.y + r.h / 2) {
                    let from = monitorRects.first { $0.contains(r.x + r.w / 2, r.y + r.h / 2) }
                    err = setPosition(w, from.map { CGPoint(x: home.x + r.x - $0.x, y: home.y + r.y - $0.y) }
                        ?? CGPoint(x: home.x + (home.w - r.w) / 2, y: home.y + (home.h - r.h) / 2))
                }
            }
            if placed[id] == .parked {
                err = setPosition(w, saved[id] ?? CGPoint(x: 40, y: 40))
            } else if case .frame(let tile)? = placed[id],
                      let m = monitorRects.first(where: { $0.contains(tile.x + tile.w / 2, tile.y + tile.h / 2) }) {
                // Was tiled, now floats: a tile-shaped Floating Window is no use, so centre it at a comfortable size.
                // Position first: where the tile was, the Monitor's edge would clamp the new size.
                var s = CGSize(width: m.w * 0.6, height: m.h * 0.7)
                setPosition(w, CGPoint(x: m.x + (m.w - s.width) / 2, y: m.y + (m.h - s.height) / 2))
                setSize(w, s)
                s = size(w) ?? s
                err = setPosition(w, CGPoint(x: m.x + (m.w - s.width) / 2, y: m.y + (m.h - s.height) / 2))
                sizes[id] = nil
            }
        }
        if err == .success {
            refusals[id] = nil
            placed[id] = target
            if target != .parked, let r = frame(w) { send(.frame(id, r)) }
        } else if err == .cannotComplete {
            // Timed out: skip the app for a while instead of paying the timeout per call, then try again.
            hungUntil = now + 2_000_000_000
            log("\(app.localizedName ?? "?") is not answering, retrying in 2 s")
            retryLater()
        } else {
            log("\(app.localizedName ?? "?"): could not place window \(id) (AXError \(err.rawValue))")
            // While displays are being reconnected or wake up, apps refuse for a moment (seen: -25202 from cmux,
            // Finder and Telegram). Without another try the window stayed wherever macOS had left it.
            if refusals[id, default: 0] < 3 {
                refusals[id, default: 0] += 1
                retryLater()
            }
        }
    }

    /// Skipped for a while after a timeout, instead of paying the timeout on every call.
    private var hung: Bool { DispatchTime.now().uptimeNanoseconds < hungUntil }

    /// An app in "enhanced user interface" mode (an assistive tool or extension switched it on; seen with Zen)
    /// animates every move it is asked to make: a Desk switch then slides its window in from the corner over
    /// 200 ms. Off while tatami moves its windows, then back on. Returns whether it was on.
    private func calm() -> Bool {
        guard attribute(element, "AXEnhancedUserInterface") as? Bool == true else { return false }
        // The result says nothing: Zen answers "not implemented" (-25208) and still obeys.
        AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        return true
    }

    private func excite() { AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }

    private func retryLater() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + 2.1) { [self] in
            retryScheduled = false
            wanted.keys.forEach(apply)
        }
    }

    /// Forget what was applied, so the next `place` sets the frame again (after a mouse drag).
    func forgetPlacement(_ id: WindowID) {
        queue.async { [self] in placed[id] = nil; sizes[id] = nil }
    }

    func frame(of id: WindowID, reply: @escaping (Rect?) -> Void) {
        queue.async { [self] in
            let r = hung ? nil : windows[id].flatMap(frame)
            DispatchQueue.main.async { reply(r) }
        }
    }

    /// `raise` false is focus-follows-mouse. `previous` is the Window that had focus.
    func focus(_ id: WindowID, raise: Bool, previous: (pid: pid_t, window: WindowID)?, then done: (() -> Void)? = nil) {
        let mine = focusLock.withLock { focusRequests += 1; return focusRequests }
        queue.async { [self] in
            defer { if let done { DispatchQueue.main.async(execute: done) } }
            guard !hung, let w = windows[id] else { return }
            // Each app has its own queue, and this one may have been busy placing windows of a slow app while tatami
            // asked for another Window (Desk 3 and straight back to 1): sent now, macOS would end on the Window of
            // the Desk just hidden.
            guard focusLock.withLock({ focusRequests }) == mine else {
                return debug("focus on window \(id) of \(app.localizedName ?? "?") dropped: a newer one was asked for meanwhile")
            }
            focusWindow(pid: app.processIdentifier, window: id, previous: previous, raise: raise)
            // Raise once the app is frontmost: before that, it only reorders the window within its own app.
            if raise { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
        }
    }

    /// Bring the Window forward without touching the keyboard or making its app the front one.
    func raise(_ id: WindowID, then done: @escaping () -> Void) {
        queue.async { [self] in
            if let w = windows[id] { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Move the cursor to the Window's centre, unless it is already inside.
    func warp(_ id: WindowID) {
        queue.async { [self] in
            guard !hung, let w = windows[id], let r = frame(w), let cursor = CGEvent(source: nil)?.location,
                  !r.contains(cursor.x, cursor.y) else { return }
            CGWarpMouseCursorPosition(CGPoint(x: r.x + r.w / 2, y: r.y + r.h / 2))
        }
    }

    /// Bring parked Windows back on-screen (tatami is quitting or paused).
    func restore(in group: DispatchGroup) {
        queue.async(group: group) { [self] in
            let animated = calm()
            defer { if animated { excite() } }
            for (id, p) in placed where p == .parked {
                if let w = windows[id] { setPosition(w, saved[id] ?? CGPoint(x: 40, y: 40)) }
                placed[id] = nil; wanted[id] = nil  // a pause ends with a fresh `place`
            }
        }
    }

    /// The parking corner moved (Monitors changed).
    func repark() {
        queue.async { [self] in
            let animated = calm()
            defer { if animated { excite() } }
            for (id, p) in placed where p == .parked {
                if let w = windows[id] { setPosition(w, parkCorner) }
            }
        }
    }

    /// Look for Windows again. Started with the lid closed or the screen asleep (login, then straight to sleep),
    /// nothing is on screen and the app may not answer: its Windows were skipped, and windows that already exist
    /// announce nothing later. Found this way they count as already open: no focus, Desk of their Monitor.
    func rescan() {
        queue.async { [self] in
            if observer == nil { start(attempt: 0) } else { scan(initial: true) }
        }
    }

    // MARK: On `queue`

    private func start(attempt: Int) {
        var created: AXObserver?
        guard observer == nil, AXObserverCreate(app.processIdentifier, observerCallback, &created) == .success, let created else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        let err = AXObserverAddNotification(created, element, kAXWindowCreatedNotification as CFString, me)
        guard err == .success || err == .notificationAlreadyRegistered else {
            // A freshly launched app may not answer yet.
            if attempt < 5, !app.isTerminated { queue.asyncAfter(deadline: .now() + 1) { self.start(attempt: attempt + 1) } }
            return
        }
        for n in [kAXFocusedWindowChangedNotification, kAXApplicationActivatedNotification,
                  kAXApplicationHiddenNotification, kAXApplicationShownNotification] {
            AXObserverAddNotification(created, element, n as CFString, me)
        }
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        scan()
        reportFocus()
    }

    fileprivate func notified(_ name: String, _ el: AXUIElement) {
        queue.async { [self] in
            switch name {
            case kAXWindowCreatedNotification, kAXWindowDeminiaturizedNotification, kAXApplicationShownNotification:
                scan()
                // Some apps announce a window before it is listed, has its subrole, or is on screen.
                for delay in [0.3, 1.0] { queue.asyncAfter(deadline: .now() + delay) { self.scan() } }
            case kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification:
                if let id = id(of: el) { forget(id) }
                // The front tab closed: the one behind it is on screen now, with no news of its own.
                if name == kAXUIElementDestroyedNotification { for delay in [0, 0.3] { queue.asyncAfter(deadline: .now() + delay) { self.scan() } } }
            case kAXApplicationHiddenNotification:
                // Hide: the Windows leave the tiling. The daemon remembers their Desks for when they return.
                windows.keys.forEach(forget)
            case kAXWindowMovedNotification, kAXWindowResizedNotification:
                if let id = id(of: el) { moved(id) }
            case kAXTitleChangedNotification:
                if let id = id(of: el) { send(.title(id, attribute(el, kAXTitleAttribute) as? String ?? "")) }
            default:
                reportFocus()
            }
        }
    }

    private func id(of el: AXUIElement) -> WindowID? { windows.first { CFEqual($0.value, el) }?.key }

    private func forget(_ id: WindowID) {
        windows[id] = nil; wanted[id] = nil; placed[id] = nil; sizes[id] = nil; saved[id] = nil; native.remove(id)
        putBack[id] = nil; leftFullscreen[id] = nil
        send(.closed(id))
    }

    /// Whether the window is in native fullscreen now, telling the daemon when that changed.
    private func fullscreen(_ id: WindowID, _ w: AXUIElement) -> Bool {
        let fullscreen = attribute(w, "AXFullScreen") as? Bool == true
        if fullscreen != native.contains(id) {
            if fullscreen { native.insert(id) } else { native.remove(id); leftFullscreen[id] = Date() }
            placed[id] = nil; sizes[id] = nil
            send(.nativeFullscreen(id, fullscreen))
        }
        return fullscreen
    }

    private func moved(_ id: WindowID) {
        guard let w = windows[id], !fullscreen(id, w), let got = frame(w) else { return }
        send(.frame(id, got))
        guard case .frame(let want)? = placed[id] else { return }
        let off = [got.x - want.x, got.y - want.y, got.w - want.w, got.h - want.h].contains { abs($0) > 2 }
        guard off else { return }
        send(.changed(id))
        // No mouse button down: its app moved it, not the user (Rex takes back the frame it had last time a moment
        // after opening, and sat at half its tile). Back to its tile once it has settled. A few times at most: a
        // window that will not shrink to its tile is off it too, and would be asked for ever.
        guard NSEvent.pressedMouseButtons == 0, putBack[id, default: 0] < 3, puttingBack.insert(id).inserted else { return }
        putBack[id, default: 0] += 1
        queue.asyncAfter(deadline: .now() + 0.5) { [self] in
            puttingBack.remove(id)
            placed[id] = nil; sizes[id] = nil
            apply(id)
        }
    }

    private func scan(initial: Bool = false) {
        guard let observer, !app.isHidden, let list = attribute(element, kAXWindowsAttribute) as? [AXUIElement] else { return }
        // Apps keep invisible helper windows around: a real one is in the window server's on-screen list.
        let visible = Set((CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[CFString: Any]] ?? [])
            .filter { $0[kCGWindowLayer] as? Int == 0 }.compactMap { $0[kCGWindowNumber] as? WindowID })
        let me = Unmanaged.passUnretained(self).toOpaque()
        var floated = false
        for w in list {
            var id: CGWindowID = 0
            guard _AXUIElementGetWindow(w, &id) == .success, windows[id] == nil, visible.contains(id),
                  let subrole = attribute(w, kAXSubroleAttribute) as? String else { continue }
            // A system dialog is a panel that does not activate its app: what apps build overlays, dropdowns, tooltips
            // and indicators from. Those are part of a Window, not Windows (Rex lays an invisible one over its whole
            // window: as a Floating Window it got a border, a Desk of its own, and the keyboard from the mouse).
            guard [kAXStandardWindowSubrole, kAXDialogSubrole, kAXFloatingWindowSubrole].contains(subrole) else {
                debug("window \(id) of \(app.localizedName ?? "?"): \(subrole), left alone")
                continue
            }
            for n in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
                      kAXWindowMovedNotification, kAXWindowResizedNotification, kAXTitleChangedNotification] {
                AXObserverAddNotification(observer, w, n as CFString, me)
            }
            // Minimized Windows are ignored until restored.
            guard attribute(w, kAXMinimizedAttribute) as? Bool != true, let r = frame(w) else { continue }
            windows[id] = w
            if r.x >= parkCorner.x - 2 {
                // Left parked by a tatami that crashed: its original position is gone. (macOS clamps y, so x decides.)
                placed[id] = .parked
            }
            // Dialogs, panels, windows that cannot be resized, and anything a menu bar app shows, float.
            var resizable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &resizable)
            let floating = subrole != kAXStandardWindowSubrole || !resizable.boolValue || app.activationPolicy != .regular
            floated = floated || floating
            debug("window \(id) of \(app.localizedName ?? "?"): \(subrole), resizable \(resizable.boolValue)")
            send(.opened(id, self, at: r, title: attribute(w, kAXTitleAttribute) as? String ?? "", floating: floating, initial: initial || !scanned))
            if attribute(w, "AXFullScreen") as? Bool == true {
                native.insert(id)
                send(.nativeFullscreen(id, true))
            }
        }
        // Native tabs (Finder, Terminal): each tab is a window, and only the front one is shown. The ones behind
        // are on no Space at all, so nowhere on screen: they leave the tiling as a closed window does, or each would
        // keep a tile nobody sees. The front one was opened first, beside the tab it covers, and inherits its tile.
        // A window is on no Space while it animates into or out of native fullscreen too: that one stays.
        // ponytail: 2 s for that animation. And a tab coming back rejoins the Desk it left from, which is wrong
        // only if its window changed Desk meanwhile.
        for (id, w) in windows where !visible.contains(id) && isOnNoSpace(id) && !fullscreen(id, w) {
            let since = Date().timeIntervalSince(leftFullscreen[id] ?? .distantPast)
            if since > 2 { forget(id) } else { queue.asyncAfter(deadline: .now() + 2.1 - since) { self.scan() } }
        }
        // tatami does not give a dialog or panel focus: if the app already did, before the window was known, say so now.
        if floated, scanned { reportFocus() }
        scanned = true
    }

    private func reportFocus() {
        // A window that closes makes its app pick the next key window, and that news can arrive before the news
        // of the close. The daemon must hear of the close first: it is how it tells macOS's choice from the user's.
        for (id, w) in windows {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXRoleAttribute as CFString, &v) == .invalidUIElement { forget(id) }
        }
        guard app.isActive, let w = attribute(element, kAXFocusedWindowAttribute) else { return }
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(w as! AXUIElement, &id) == .success else { return }
        if windows[id] == nil { scan() }  // a tab picked in its window: on screen again, with no news of a new window
        if windows[id] != nil { send(.focused(id)) }
    }

    private func send(_ event: WindowEvent) { DispatchQueue.main.async { self.emit(event) } }

    private func frame(_ w: AXUIElement) -> Rect? {
        guard let p = position(w), let s = size(w) else { return nil }
        return Rect(p.x, p.y, s.width, s.height)
    }
}

private let observerCallback: AXObserverCallback = { _, element, notification, me in
    Unmanaged<AppWorker>.fromOpaque(me!).takeUnretainedValue().notified(notification as String, element)
}

private func attribute(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

private func position(_ w: AXUIElement) -> CGPoint? {
    guard let v = attribute(w, kAXPositionAttribute) else { return nil }
    var p = CGPoint.zero
    AXValueGetValue(v as! AXValue, .cgPoint, &p)
    return p
}

private func size(_ w: AXUIElement) -> CGSize? {
    guard let v = attribute(w, kAXSizeAttribute) else { return nil }
    var s = CGSize.zero
    AXValueGetValue(v as! AXValue, .cgSize, &s)
    return s
}

@discardableResult private func setPosition(_ w: AXUIElement, _ p: CGPoint) -> AXError {
    var p = p
    return AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
}

@discardableResult private func setSize(_ w: AXUIElement, _ s: CGSize) -> AXError {
    var s = s
    return AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
}
