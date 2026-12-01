import AppKit
import ApplicationServices
import TatamiCore

/// Menu bar item showing each Monitor's Active Desk, left to right: "1 | 4≡". The focused one is bold, an Accordion
/// Desk carries a ≡. The menu switches Desks, toggles the focused Window and the Layout, and pauses tiling.
final class StatusBar: NSObject, NSMenuDelegate {
    struct State {
        var active: [Int] = []  // each Monitor's Active Desk
        var focused = 1
        var counts: [Int: Int] = [:]  // Windows per Desk
        var accordion: Set<Int> = []
        var orientation: Bool?  // what `split toggle` turns, true left to right; nil if nothing
        var window: (floating: Bool, fullscreen: Bool)?  // the focused Window; nil if there is none
        var paused = false
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let run: (String) -> Void
    private var state = State()
    /// The config's binds, for the key hints next to menu items.
    var binds: [(keys: String, command: Command)] = []
    /// Why the last reload was refused (the running config stayed); nil once a reload succeeds.
    var configError: String? { didSet { show(state) } }

    /// `run` executes a tatami command line ("reload", "desk 2", "stop").
    init(run: @escaping (String) -> Void) {
        self.run = run
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
    }

    func show(_ state: State) {
        self.state = state
        let dim: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor]
        let title = NSMutableAttributedString()
        if !AXIsProcessTrusted() || configError != nil { title.append(NSAttributedString(string: "⚠ ")) }
        if state.paused { title.append(NSAttributedString(string: "⏸ ", attributes: dim)) }
        for (i, desk) in state.active.enumerated() {
            if i > 0 { title.append(NSAttributedString(string: " | ", attributes: dim)) }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: desk == state.focused ? .bold : .regular),
            ]
            if state.paused { attributes[.foregroundColor] = NSColor.secondaryLabelColor }
            title.append(NSAttributedString(string: String(desk), attributes: attributes))
            if state.accordion.contains(desk) { title.append(NSAttributedString(string: "≡", attributes: dim)) }
        }
        item.button?.attributedTitle = title
    }

    // MARK: Menu

    /// Built when it opens, from the state of the last `show`.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !AXIsProcessTrusted() {
            addAction(menu, "⚠ Accessibility access missing: open Settings", #selector(openSettings))
            menu.addItem(.separator())
        }
        if let configError {
            addAction(menu, "⚠ Config not applied, \(configError)", #selector(openConfig))
            menu.addItem(.separator())
        }
        add(menu, state.paused ? "Resume tiling" : "Pause tiling", "pause toggle")
        menu.addItem(.separator())

        let desks = submenu("Desks", in: menu)
        add(desks, "Next desk", "desk next")
        add(desks, "Previous desk", "desk prev")
        desks.addItem(.separator())
        for n in Command.deskNumbers {
            let count = state.counts[n, default: 0]
            let title = count == 0 ? "Desk \(n)" : "Desk \(n) · \(count) window\(count == 1 ? "" : "s")"
            add(desks, title, "desk \(n)", checked: state.active.contains(n), dim: count == 0)
        }

        let accordion = state.accordion.contains(state.focused)
        add(menu, accordion ? "Change to Dwindle" : "Change to Accordion", "layout toggle")
        let now = state.orientation.map { $0 ? " (now ↔)" : " (now ↕)" } ?? ""
        add(menu, "Change orientation" + now, state.orientation == nil ? nil : "split toggle")
        menu.addItem(.separator())

        add(menu, "Float", state.window == nil ? nil : "float toggle", checked: state.window?.floating == true)
        add(menu, "Fullscreen", state.window == nil ? nil : "fullscreen toggle", checked: state.window?.fullscreen == true)
        let send = submenu("Send to desk", in: menu)
        for n in Command.deskNumbers where n != state.focused {
            add(send, "Desk \(n)", state.window == nil ? nil : "send \(n)")
        }
        menu.addItem(.separator())

        addAction(menu, "Open config", #selector(openConfig))
        add(menu, "Reload config", "reload")
        menu.addItem(.separator())
        let about = NSMenuItem(title: "tatami \(appVersion)", action: nil, keyEquivalent: "")
        about.isEnabled = false
        menu.addItem(about)
        add(menu, "Stop tatami", "stop")
    }

    private func submenu(_ title: String, in menu: NSMenu) -> NSMenu {
        let sub = NSMenu(title: title)
        sub.autoenablesItems = false
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = sub
        menu.addItem(parent)
        return sub
    }

    /// An item running the tatami command `line`; without one it is greyed out, unless it is `checked` (the current choice).
    private func add(_ menu: NSMenu, _ title: String, _ line: String?, checked: Bool = false, dim: Bool = false) {
        let mi = NSMenuItem(title: title, action: line == nil ? nil : #selector(command(_:)), keyEquivalent: "")
        mi.target = self
        mi.representedObject = line
        mi.isEnabled = line != nil || checked
        mi.state = checked ? .on : .off
        if dim { mi.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.secondaryLabelColor]) }
        if let line, let hint = hint(for: line) { (mi.keyEquivalent, mi.keyEquivalentModifierMask) = hint }
        menu.addItem(mi)
    }

    private func addAction(_ menu: NSMenu, _ title: String, _ action: Selector) {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        menu.addItem(mi)
    }

    @objc private func command(_ sender: NSMenuItem) { if let line = sender.representedObject as? String { run(line) } }

    /// In the default text editor; a missing file is created first, pointing at the built-in config.
    @objc private func openConfig() {
        let url = Daemon.configURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("# Only what differs from `tatami defaults`. Apply with `tatami reload`.\n".utf8).write(to: url)
        }
        _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-t", url.path])
    }

    @objc private func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // MARK: Key hints

    private func hint(for line: String) -> (String, NSEvent.ModifierFlags)? {
        guard let command = Command(line), let keys = binds.first(where: { $0.command == command })?.keys else { return nil }
        var mask: NSEvent.ModifierFlags = [], key: String?
        for part in keys.lowercased().split(separator: "+", omittingEmptySubsequences: false) {
            switch part {
            case "alt", "opt", "option": mask.insert(.option)
            case "shift": mask.insert(.shift)
            case "ctrl", "control": mask.insert(.control)
            case "cmd", "super": mask.insert(.command)
            default: key = part.count == 1 ? String(part) : StatusBar.named[String(part)]
            }
        }
        return key.map { ($0, mask) }  // nil for keys with no menu glyph (F-keys)
    }

    private static let named: [String: String] = {
        func fn(_ code: Int) -> String { String(UnicodeScalar(code)!) }
        return ["comma": ",", "period": ".", "minus": "-", "equal": "=", "slash": "/", "backslash": "\\", "semicolon": ";",
                "quote": "'", "grave": "`", "leftbracket": "[", "rightbracket": "]", "space": " ", "tab": "\t",
                "enter": "\r", "return": "\r", "escape": "\u{1b}", "backspace": "\u{8}",
                "left": fn(NSLeftArrowFunctionKey), "right": fn(NSRightArrowFunctionKey),
                "up": fn(NSUpArrowFunctionKey), "down": fn(NSDownArrowFunctionKey)]
    }()
}
