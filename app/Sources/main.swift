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
    private var lastReconfig = Date()
    private var splitStarting = false
    private var autoStarts: [Date] = []
    private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TrueWide.log")

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "TrueWide")
        let menu = NSMenu()
        menu.delegate = self
        menu.minimumWidth = MenuStyle.width
        statusItem.menu = menu

        sync()
        if CommandLine.arguments.contains("--auto") {
            for s in states where !s.fixed && s.analysis.needsFix { enable(s) }
        }
        registerHotKeys()
        if !CGPreflightScreenCaptureAccess() && !UserDefaults.standard.bool(forKey: "askedScreenRecording") {
            UserDefaults.standard.set(true, forKey: "askedScreenRecording")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.askForScreenRecording() }
        }
        split.defaultShareScreen = { count in
            // 0 off, 1 left, 2 middle, 3 right
            switch UserDefaults.standard.integer(forKey: "defaultShareScreen") {
            case 1: return 1
            case 2: return count >= 3 ? 2 : 1
            case 3: return count
            default: return 0
            }
        }
        // --split N starts split screen at launch; --split-test N checks geometry for 20 s without capture.
        let args = CommandLine.arguments
        for flag in ["--split", "--split-test"] {
            if let i = args.firstIndex(of: flag), i + 1 < args.count, let n = Int(args[i + 1]), (1...VirtualSplit.Layout.all.count).contains(n),
               let s = states.first, let id = Modes.displayID(for: s.original) {
                // 1-7 selects a layout (see VirtualSplit.Layout.all)
                startSplit(VirtualSplit.Layout.all[n - 1], on: id, requireCapture: flag == "--split")
                if flag == "--split-test" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.split.stop() }
                }
            }
        }

        CGDisplayRegisterReconfigurationCallback({ _, flags, ctx in
            guard let ctx else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            me.lastReconfig = Date()
            guard flags.contains(.addFlag) || flags.contains(.enabledFlag) || flags.contains(.setModeFlag) else { return }
            me.scheduleSync(after: 2)
        }, Unmanaged.passUnretained(self).toOpaque())

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.scheduleSync(after: 3) }
        }
        // Never sleep with a split running: the monitor re-connects on wake.
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            if self?.split.isActive == true { self?.log("split: turning off before sleep"); self?.split.stop() }
        }
        // Fallback: a cheap EDID read; re-applies only if an enabled fix was lost.
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.sync() }
    }

    private func log(_ s: String) { twLog(s) }

    // MARK: Split screen (experimental)

    private func startSplit(_ layout: VirtualSplit.Layout, on id: CGDirectDisplayID, requireCapture: Bool = true, auto: Bool = false) {
        if !auto, let s = states.first(where: { Modes.displayID(for: $0.original) == id }) {
            // Remember the split so it can come back after the monitor reconnects.
            let d = UserDefaults.standard
            d.set(true, forKey: "splitWanted")
            d.set(layout.id, forKey: "splitLayout")
            d.set(EDIDTool.sha(s.original), forKey: "splitDisplay")
            autoStarts = []
        }
        splitStarting = true
        Task { @MainActor in
            defer { splitStarting = false }
            do {
                try await split.start(layout: layout, on: id, requireCapture: requireCapture)
                // Asked once, when the user starts a split themselves (never on an automatic restore).
                if !auto && !AXIsProcessTrusted() && !UserDefaults.standard.bool(forKey: "askedAccessibility") {
                    UserDefaults.standard.set(true, forKey: "askedAccessibility")
                    askForAccessibility()
                }
            } catch VirtualSplit.SplitError.noPermission {
                askForScreenRecording()
            } catch {
                split.stop()
                log("split: failed: \(error)")
            }
        }
    }

    /// Split Screen shows each virtual screen by capturing it, which needs Screen Recording.
    /// Asked once at first launch, and again whenever a split is requested without it.
    private func askForScreenRecording() {
        CGRequestScreenCaptureAccess()      // adds TrueWide to the list in System Settings
        let a = NSAlert()
        a.messageText = "Allow Screen Recording for Split Screen"
        a.informativeText = """
        Split Screen shows each virtual screen by capturing it, so macOS asks for the Screen Recording permission. TrueWide does not record or send anything.

        1. Click Open Settings.
        2. Switch TrueWide on under Screen & System Audio Recording.
        3. Quit and reopen TrueWide.

        The resolution fix works without this permission.
        """
        a.addButton(withTitle: "Open Settings")
        a.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// While split, the monitor's own desktop is parked behind the split screens. Windows that open
    /// there cannot be seen; moving them back onto the split takes the Accessibility permission.
    private func askForAccessibility() {
        let a = NSAlert()
        a.messageText = "Allow Accessibility to rescue hidden windows"
        a.informativeText = """
        While the screen is split, macOS sometimes opens a window on the full monitor, which is hidden behind the split screens. With the Accessibility permission, TrueWide moves such windows onto the split right away. It only moves windows; it does not read or type anything.

        1. Click Open Settings.
        2. Switch TrueWide on under Accessibility.

        Without it, the TrueWide menu tells you when a window is hidden, and turning the split off (⌃⌥⌘U) shows it.
        """
        a.addButton(withTitle: "Open Settings")
        a.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            // Adds TrueWide to the Accessibility list and shows the macOS prompt that opens it.
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
    }

    /// Changing the monitor's EDID or mode re-connects it, which must never happen under a
    /// running split: turn the split off first, let the displays settle, then do the work.
    private func withSplitOff(_ work: @escaping () -> Void) {
        guard split.isActive else { work(); return }
        log("split: turning off before changing the monitor")
        split.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func showShareHelp() {
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Info")
        a.messageText = "Sharing one screen in a video call"
        a.informativeText = """
        While the screen is split, each part is its own display, so you can share just one of them.

        1. Choose the screen under Default Screen to Share.
        2. In your call (Google Meet, Zoom, Teams), choose to share your entire screen.
        3. macOS shows its screen picker. It covers the monitor, so the split looks like one empty screen. That is expected.
        4. TrueWide puts the pointer on the Share button of your chosen screen. Click once, without moving the mouse.

        To share a different screen that time, press Control-Option-Command-1, 2 or 3 (left to right) while the picker is open, then click.

        Press Esc to cancel the picker.
        """
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    /// The user turned the split off, so it should stay off until they start it again.
    private func stopSplitByUser() {
        UserDefaults.standard.set(false, forKey: "splitWanted")
        split.stop()
    }

    /// Brings the last split back once its monitor has returned and settled: after a cable
    /// reconnect (any port that reports the same EDID), wake from sleep, or a resolution change.
    private func restoreSplitIfWanted() {
        let d = UserDefaults.standard
        guard d.bool(forKey: "splitWanted"), !d.bool(forKey: "splitRestoreOff"), !split.isActive, !splitStarting else { return }
        guard Date().timeIntervalSince(lastReconfig) > 4, CGPreflightScreenCaptureAccess(),
              let layout = VirtualSplit.Layout.all.first(where: { $0.id == d.integer(forKey: "splitLayout") }),
              let want = d.string(forKey: "splitDisplay"),
              let s = states.first(where: { EDIDTool.sha($0.original) == want }), s.fixed || !s.analysis.needsFix,
              let id = Modes.displayID(for: s.original) else {
            scheduleSync(after: 3)      // not ready yet: look again shortly
            return
        }
        // Never loop: at most three automatic starts in two minutes.
        autoStarts = autoStarts.filter { Date().timeIntervalSince($0) < 120 }
        guard autoStarts.count < 3 else { return }
        autoStarts.append(Date())
        log("split: monitor is back, restoring \(layout.title)")
        startSplit(layout, on: id, auto: true)
    }

    private func registerHotKeys() {
        // Control-Option-Command-U turns the split off; Control-Option-Command-1/2/3 puts the
        // pointer on that screen's "Share Entire Screen" button while the macOS share picker is open.
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            NotificationCenter.default.post(name: Notification.Name("TrueWideHotKey"), object: nil, userInfo: ["id": Int(hk.id)])
            return noErr
        }, 1, &spec, nil, nil)
        let mods = UInt32(controlKey | optionKey | cmdKey)
        for (id, key) in [(0, kVK_ANSI_U), (1, kVK_ANSI_1), (2, kVK_ANSI_2), (3, kVK_ANSI_3)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), mods, EventHotKeyID(signature: OSType(0x55574658), id: UInt32(id)),
                                GetApplicationEventTarget(), 0, &ref)
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("TrueWideHotKey"), object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? Int else { return }
            if id == 0 { self?.stopSplitByUser() } else { self?.split.movePointer(toScreen: id) }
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
        restoreSplitIfWanted()
    }

    private func enable(_ s: DisplayState) {
        guard let patched = s.analysis.patched else { return }
        store.add(original: s.original, patched: patched)
        let ok = AVService.apply(patched, to: s.service)
        log("\(s.analysis.name): fix enabled, apply \(ok ? "ok" : "FAILED")")
        scheduleSync(after: 3)
    }

    private func disable(_ s: DisplayState) {
        UserDefaults.standard.set(false, forKey: "splitWanted")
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
            let native = a.native.map { "Native \($0.w) × \($0.h)" }
            let header: HeaderRow
            if s.fixed {
                header = HeaderRow(name: a.name, status: "Fix active", statusColor: .systemGreen, detail: native, note: nil)
            } else if a.needsFix {
                var why: [String] = []
                if !a.tvVICs.isEmpty { why.append("TV formats") }
                if a.correctedMm != nil { why.append("the wrong shape") }
                header = HeaderRow(name: a.name, status: "Needs fix", statusColor: .systemOrange, detail: native,
                                   note: "Reports " + why.joined(separator: " and "))
            } else {
                header = HeaderRow(name: a.name, status: "No fix needed", statusColor: .systemGray, detail: native, note: nil)
            }
            menu.addItem(.row(header))

            if s.fixed || a.needsFix {
                menu.addItem(.row(SwitchRow(title: "Fix This Display", symbol: "wand.and.stars", isOn: s.fixed) { [weak self, weak menu] on in
                    // The monitor re-connects, so close the menu and let the change settle.
                    menu?.cancelTracking()
                    self?.withSplitOff { on ? self?.enable(s) : self?.disable(s) }
                }))
            }
            addModeMenus(to: menu, edid: s.original, native: a.native)
            if let id = Modes.displayID(for: s.original) {
                let sm = NSMenu()
                sm.addItem(ClosureItem("Off", checked: !split.isActive) { [weak self] in self?.stopSplitByUser() })
                let total = CGDisplayPixelsWide(id)
                var lastCount = 0
                for l in VirtualSplit.Layout.all {
                    if l.fractions.count != lastCount {
                        sm.addItem(.separator())
                        if #available(macOS 14.0, *) {
                            sm.addItem(.sectionHeader(title: "\(l.fractions.count) Screens"))
                        } else {
                            sm.addItem(info("\(l.fractions.count) Screens"))
                        }
                        lastCount = l.fractions.count
                    }
                    // While split, the monitor reports its own width, so sizes are shown for the full panel.
                    let sizes = l.widths(total: total).map(String.init).joined(separator: " + ")
                    let name = l.title.components(separatedBy: ": ").last ?? l.title
                    let item = ClosureItem(name, checked: split.layout == l) { [weak self] in self?.startSplit(l, on: id) }
                    item.attributedTitle = MenuStyle.titled(name, value: sizes)
                    item.image = MenuStyle.layoutGlyph(l.fractions)
                    sm.addItem(item)
                }
                sm.addItem(.separator())
                // Only meaningful while the screen is split, so it is greyed out otherwise.
                sm.autoenablesItems = false
                let dm = NSMenu()
                let cur = UserDefaults.standard.integer(forKey: "defaultShareScreen")
                var choices = [(0, "Off"), (1, "Left Screen"), (3, "Right Screen")]
                if split.count == 3 { choices.insert((2, "Middle Screen"), at: 2) }
                for (value, title) in choices {
                    dm.addItem(ClosureItem(title, checked: cur == value) { UserDefaults.standard.set(value, forKey: "defaultShareScreen") })
                }
                dm.addItem(.separator())
                let how = ClosureItem("How This Works…") { [weak self] in self?.showShareHelp() }
                how.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Info")
                dm.addItem(how)
                let di = NSMenuItem(title: "Default Screen to Share", action: nil, keyEquivalent: "")
                di.submenu = dm
                di.icon("rectangle.inset.filled.and.person.filled")
                if di.image == nil { di.icon("person.crop.rectangle") }
                di.isEnabled = split.isActive
                di.toolTip = split.isActive
                    ? "Pick the screen to share in video calls. Choose How This Works for details."
                    : "Turn on 2 Screens or 3 Screens first."
                sm.addItem(di)
                let restoreOff = UserDefaults.standard.bool(forKey: "splitRestoreOff")
                let ri = ClosureItem("Restore After Reconnect", checked: !restoreOff) { UserDefaults.standard.set(!restoreOff, forKey: "splitRestoreOff") }
                ri.icon("arrow.triangle.2.circlepath")
                ri.toolTip = "Bring the same split back when the monitor is plugged in again or the Mac wakes."
                sm.addItem(ri)
                sm.addItem(.separator())
                sm.addItem(info("Turn off anytime: ⌃⌥⌘U"))
                sm.addItem(info("While sharing: ⌃⌥⌘1 / 2 / 3, then click"))
                let item = NSMenuItem(title: "Split Screen (Experimental)", action: nil, keyEquivalent: "")
                item.submenu = sm
                item.icon("rectangle.split.3x1")
                if let l = split.layout {
                    item.attributedTitle = MenuStyle.titled("Split Screen", value: l.title.replacingOccurrences(of: ": ", with: ", "))
                } else {
                    item.attributedTitle = MenuStyle.titled("Split Screen", value: "Experimental")
                }
                menu.addItem(item)
                split.rescueWindows()
                if split.hiddenWindows > 0 {
                    let n = split.hiddenWindows
                    let hidden = ClosureItem("\(n) window\(n == 1 ? "" : "s") hidden behind the split…") { [weak self] in self?.askForAccessibility() }
                    hidden.icon("exclamationmark.triangle")
                    hidden.toolTip = "Allow Accessibility so TrueWide can move it onto the split, or press ⌃⌥⌘U to turn the split off."
                    menu.addItem(hidden)
                }
            }
            menu.addItem(.separator())
        }

        let login = SMAppService.mainApp
        menu.addItem(.row(SwitchRow(title: "Open at Login", symbol: "arrow.right.circle", isOn: login.status == .enabled) { [weak self] on in
            do {
                if on { try login.register() } else { try login.unregister() }
            } catch {
                self?.log("login item: \(error.localizedDescription)")
            }
        }))
        menu.addItem(ClosureItem("Show Log") { [logURL] in NSWorkspace.shared.open(logURL) }.icon("doc.text"))
        menu.addItem(.separator())
        menu.addItem(ClosureItem("Quit TrueWide") { NSApp.terminate(nil) }.icon("power"))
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
            let item = ClosureItem(k.title, checked: k == curKey) { [weak self] in self?.withSplitOff { Modes.set(id, key: k, hz: nil) } }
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
        resItem.attributedTitle = MenuStyle.titled("Resolution", value: curKey.title)
        resItem.icon("aspectratio")
        menu.addItem(resItem)

        let rates = Array(Set(modes.filter { Modes.key($0) == curKey }.map(Modes.hz))).sorted(by: >)
        if rates.count > 1 {
            let hzMenu = NSMenu()
            for r in rates {
                hzMenu.addItem(ClosureItem("\(r) Hz", checked: r == curHz) { [weak self] in self?.withSplitOff { Modes.set(id, key: curKey, hz: r) } })
            }
            let hzItem = NSMenuItem(title: "Refresh Rate: \(curHz) Hz", action: nil, keyEquivalent: "")
            hzItem.submenu = hzMenu
            hzItem.attributedTitle = MenuStyle.titled("Refresh Rate", value: "\(curHz) Hz")
            hzItem.icon("speedometer")
            menu.addItem(hzItem)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
