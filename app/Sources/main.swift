import AppKit
import ServiceManagement
import Carbon.HIToolbox

final class ClosureItem: NSMenuItem {
    private var handler: (() -> Void)?
    convenience init(_ title: String, checked: Bool = false, _ handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.target = self
        self.handler = handler
        self.state = checked ? .on : .off
    }
    @objc private func fire() { handler?() }
}

func info(_ title: String) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.isEnabled = false
    return i
}

/// Fixes the user turned on, keyed by the SHA-256 of the monitor's ORIGINAL EDID.
/// Matching on the full EDID (not just vendor/product) keeps other inputs and
/// picture-by-picture modes of the same monitor untouched.
struct FixStore {
    struct Fix { let original: Data; let patched: Data }
    private let key = "fixes"

    var fixes: [String: Fix] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Data]] ?? [:]
        return raw.compactMapValues { d in
            guard let o = d["original"], let p = d["patched"] else { return nil }
            return Fix(original: o, patched: p)
        }
    }
    func fix(forPatched edid: Data) -> Fix? { fixes.values.first { $0.patched == edid } }
    func add(original: Data, patched: Data) {
        var raw = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        raw[EDIDTool.sha(original)] = ["original": original, "patched": patched]
        UserDefaults.standard.set(raw, forKey: key)
    }
    func remove(original: Data) {
        var raw = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        raw.removeValue(forKey: EDIDTool.sha(original))
        UserDefaults.standard.set(raw, forKey: key)
    }
}

struct DisplayState {
    let service: CFTypeRef
    let original: Data
    let analysis: EDIDTool.Analysis   // of the original EDID
    let fixed: Bool
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store = FixStore()
    private var states: [DisplayState] = []
    private var pending: DispatchWorkItem?
    private var timer: Timer?
    private let split = VirtualSplit()
    private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/UltrawideFix.log")

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "Ultrawide Fix")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        sync()
        if CommandLine.arguments.contains("--auto") {
            for s in states where !s.fixed && s.analysis.needsFix { enable(s) }
        }
        registerHotKeys()
        // --split N starts split screen at launch; --split-test N checks geometry for 20 s without capture.
        let args = CommandLine.arguments
        for flag in ["--split", "--split-test"] {
            if let i = args.firstIndex(of: flag), i + 1 < args.count, let n = Int(args[i + 1]), (2...3).contains(n),
               let s = states.first, let id = Modes.displayID(for: s.original) {
                startSplit(n, on: id, requireCapture: flag == "--split")
                if flag == "--split-test" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.split.stop() }
                }
            }
        }

        CGDisplayRegisterReconfigurationCallback({ _, flags, ctx in
            guard flags.contains(.addFlag) || flags.contains(.enabledFlag) || flags.contains(.setModeFlag), let ctx else { return }
            Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().scheduleSync(after: 2)
        }, Unmanaged.passUnretained(self).toOpaque())

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.scheduleSync(after: 3) }
        }
        // Fallback: a cheap EDID read; re-applies only if an enabled fix was lost.
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.sync() }
    }

    private func log(_ s: String) { uwLog(s) }

    // MARK: Split screen (experimental)

    private func startSplit(_ n: Int, on id: CGDirectDisplayID, requireCapture: Bool = true) {
        Task { @MainActor in
            do {
                try await split.start(count: n, on: id, requireCapture: requireCapture)
            } catch VirtualSplit.SplitError.noPermission {
                let a = NSAlert()
                a.messageText = "Screen Recording permission needed"
                a.informativeText = "Split Screen shows each virtual screen by capturing it. Allow Ultrawide Fix under System Settings > Privacy & Security > Screen & System Audio Recording, then quit and reopen the app."
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
            } catch {
                split.stop()
                log("split: failed: \(error)")
            }
        }
    }

    private func registerHotKeys() {
        // Control-Option-Command-U turns the split off; Control-Option-Command-1/2/3 puts the
        // pointer on that screen's "Share Entire Screen" button while the macOS share picker is open.
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            NotificationCenter.default.post(name: Notification.Name("UWFHotKey"), object: nil, userInfo: ["id": Int(hk.id)])
            return noErr
        }, 1, &spec, nil, nil)
        let mods = UInt32(controlKey | optionKey | cmdKey)
        for (id, key) in [(0, kVK_ANSI_U), (1, kVK_ANSI_1), (2, kVK_ANSI_2), (3, kVK_ANSI_3)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), mods, EventHotKeyID(signature: OSType(0x55574658), id: UInt32(id)),
                                GetApplicationEventTarget(), 0, &ref)
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("UWFHotKey"), object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? Int else { return }
            if id == 0 { self?.split.stop() } else { self?.split.movePointer(toScreen: id) }
        }
    }

    private func scheduleSync(after delay: Double) {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.sync() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    /// Reads every external display and re-applies enabled fixes that are missing.
    private func sync() {
        var out: [DisplayState] = []
        for d in AVService.externals() {
            if let f = store.fix(forPatched: d.edid) {
                out.append(DisplayState(service: d.service, original: f.original, analysis: EDIDTool.analyze(f.original), fixed: true))
            } else if let f = store.fixes[EDIDTool.sha(d.edid)] {
                let ok = AVService.apply(f.patched, to: d.service)
                log("\(EDIDTool.name(d.edid)): re-applied fix \(ok ? "ok" : "FAILED")")
                out.append(DisplayState(service: d.service, original: f.original, analysis: EDIDTool.analyze(f.original), fixed: ok))
            } else {
                out.append(DisplayState(service: d.service, original: d.edid, analysis: EDIDTool.analyze(d.edid), fixed: false))
            }
        }
        states = out
    }

    private func enable(_ s: DisplayState) {
        guard let patched = s.analysis.patched else { return }
        store.add(original: s.original, patched: patched)
        let ok = AVService.apply(patched, to: s.service)
        log("\(s.analysis.name): fix enabled, apply \(ok ? "ok" : "FAILED")")
        scheduleSync(after: 3)
    }

    private func disable(_ s: DisplayState) {
        store.remove(original: s.original)
        let ok = AVService.reset(s.service)
        log("\(s.analysis.name): fix disabled, reset \(ok ? "ok" : "FAILED")")
        scheduleSync(after: 3)
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        sync()
        menu.removeAllItems()

        if !AVService.available {
            menu.addItem(info("Not supported on this Mac (Apple silicon only)"))
        } else if states.isEmpty {
            menu.addItem(info("No external display connected"))
        }

        for s in states {
            let a = s.analysis
            let header = NSMenuItem(title: a.name, action: nil, keyEquivalent: "")
            header.isEnabled = false
            header.attributedTitle = NSAttributedString(string: a.name, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
            menu.addItem(header)

            if s.fixed {
                menu.addItem(info("Fix active: seen as a monitor"))
            } else if a.needsFix {
                var why: [String] = []
                if !a.tvVICs.isEmpty { why.append("reports TV formats") }
                if a.correctedMm != nil { why.append("reports the wrong shape") }
                menu.addItem(info("Needs fix: " + why.joined(separator: ", ")))
            } else {
                menu.addItem(info("No fix needed"))
            }
            if let n = a.native { menu.addItem(info("Native: \(n.w) × \(n.h)")) }

            if s.fixed || a.needsFix {
                menu.addItem(ClosureItem("Fix This Display", checked: s.fixed) { [weak self] in
                    s.fixed ? self?.disable(s) : self?.enable(s)
                })
            }
            addModeMenus(to: menu, edid: s.original, native: a.native)
            if let id = Modes.displayID(for: s.original) {
                let sm = NSMenu()
                sm.addItem(ClosureItem("Off", checked: !split.isActive) { [weak self] in self?.split.stop() })
                for n in 2...3 {
                    sm.addItem(ClosureItem("\(n) Screens", checked: split.count == n) { [weak self] in self?.startSplit(n, on: id) })
                }
                sm.addItem(.separator())
                sm.addItem(info("Turn off anytime: ⌃⌥⌘U"))
                sm.addItem(info("While sharing: ⌃⌥⌘1 / 2 / 3, then click"))
                let item = NSMenuItem(title: "Split Screen (Experimental)", action: nil, keyEquivalent: "")
                item.submenu = sm
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let login = SMAppService.mainApp
        menu.addItem(ClosureItem("Open at Login", checked: login.status == .enabled) { [weak self] in
            do {
                if login.status == .enabled { try login.unregister() } else { try login.register() }
            } catch {
                self?.log("login item: \(error.localizedDescription)")
            }
        })
        menu.addItem(ClosureItem("Show Log") { [logURL] in NSWorkspace.shared.open(logURL) })
        menu.addItem(.separator())
        menu.addItem(ClosureItem("Quit Ultrawide Fix") { NSApp.terminate(nil) })
    }

    private func addModeMenus(to menu: NSMenu, edid: Data, native: (w: Int, h: Int)?) {
        guard let id = Modes.displayID(for: edid), let current = CGDisplayCopyDisplayMode(id) else { return }
        let modes = Modes.all(id)
        let curKey = Modes.key(current), curHz = Modes.hz(current)
        let keys = Array(Set(modes.map(Modes.key))).filter { $0.w >= 1280 }
            .sorted { ($0.w, $0.pw) > ($1.w, $1.pw) }

        // Resolutions with the panel's own shape first; the rest under "Other".
        let aspect = native.map { Double($0.w) / Double($0.h) }
        func matches(_ k: Modes.Key) -> Bool {
            guard let aspect else { return true }
            return abs(Double(k.w) / Double(k.h) / aspect - 1) < 0.03
        }
        let res = NSMenu(), other = NSMenu()
        for k in keys {
            let item = ClosureItem(k.title, checked: k == curKey) { Modes.set(id, key: k, hz: nil) }
            (matches(k) ? res : other).addItem(item)
        }
        if other.items.count > 0 {
            if res.items.count > 0 { res.addItem(.separator()) }
            let o = NSMenuItem(title: "Other", action: nil, keyEquivalent: "")
            o.submenu = other
            res.addItem(o)
        }
        let resItem = NSMenuItem(title: "Resolution: \(curKey.title)", action: nil, keyEquivalent: "")
        resItem.submenu = res
        menu.addItem(resItem)

        let rates = Array(Set(modes.filter { Modes.key($0) == curKey }.map(Modes.hz))).sorted(by: >)
        if rates.count > 1 {
            let hzMenu = NSMenu()
            for r in rates {
                hzMenu.addItem(ClosureItem("\(r) Hz", checked: r == curHz) { Modes.set(id, key: curKey, hz: r) })
            }
            let hzItem = NSMenuItem(title: "Refresh Rate: \(curHz) Hz", action: nil, keyEquivalent: "")
            hzItem.submenu = hzMenu
            menu.addItem(hzItem)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
