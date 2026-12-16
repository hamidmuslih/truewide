import AppKit
import ScreenCaptureKit

func twLog(_ s: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TrueWide.log")
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(s)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Shows one virtual display inside a borderless window on the physical monitor.
private final class Pane: NSObject, SCStreamOutput, SCStreamDelegate {
    let display: CGVirtualDisplay
    let width: Int, height: Int
    var window: NSWindow?
    var stream: SCStream?
    private let layer = CALayer()
    private let queue = DispatchQueue(label: "truewide.pane", qos: .userInteractive)

    init(display: CGVirtualDisplay, width: Int, height: Int) {
        self.display = display; self.width = width; self.height = height
    }

    func show(frame: NSRect) {
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Topmost, so system overlays drawn on the parked desktop (such as the screen-sharing
        // picker highlight) do not cover the panes.
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        w.isOpaque = true
        w.backgroundColor = .black
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(origin: .zero, size: frame.size))
        v.wantsLayer = true
        layer.frame = v.bounds
        layer.contentsGravity = .resize
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(layer)
        w.contentView = v
        w.setFrame(frame, display: true)
        w.orderFrontRegardless()
        window = w
    }

    func startCapture(_ scDisplay: SCDisplay, fps: Int) async throws {
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 5
        cfg.showsCursor = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: SCContentFilter(display: scDisplay, excludingWindows: []), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = sb.imageBuffer, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async { [layer] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = surface
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        twLog("split: capture stopped: \(error.localizedDescription)")
    }

    func close() {
        stream?.stopCapture { _ in }
        stream = nil
        window?.close()
        window = nil
    }
}

/// Experimental: splits one physical monitor into 2 or 3 virtual displays shown side by side on it.
/// Each virtual display is a real display to macOS (own menu bar, Spaces, full screen, shareable).
/// The picture you see is a live capture, so it lags slightly behind a normal screen.
final class VirtualSplit {
    enum SplitError: Error { case noPermission, notReady }

    private var panes: [Pane] = []
    private var physical: CGDirectDisplayID = 0
    private var slot = CGPoint.zero        // where the virtual row sits
    private var parked = CGPoint.zero      // where the monitor's own desktop is parked
    private var arranging = false
    private var lastArrange = Date.distantPast
    private var observer: NSObjectProtocol?
    private var pickerTimer: Timer?
    private var wallTimer: Timer?
    private var strayChecks = 0
    private var pickerOpen = false
    /// Returns the 1-based screen to aim at when the share picker opens (0 = none), given the screen count.
    var defaultShareScreen: (Int) -> Int = { _ in 0 }
    private var pendingCheck: DispatchWorkItem?
    private var rescueTimer: Timer?
    /// Windows sitting on the parked desktop, where nobody can see them. Moved onto the split
    /// screens when TrueWide has the Accessibility permission; only counted otherwise.
    private(set) var hiddenWindows = 0
    private var monitor: Any?
    private(set) var count = 0
    var isActive: Bool { count > 0 }

    /// A way to divide the monitor. Fractions are of the full width, left to right.
    struct Layout: Equatable {
        let id: Int
        let title: String
        let fractions: [Double]

        static let all: [Layout] = [
            Layout(id: 1, title: "2 Screens: Equal", fractions: [0.5, 0.5]),
            Layout(id: 2, title: "2 Screens: Wide Left", fractions: [43.0 / 64, 21.0 / 64]),
            Layout(id: 3, title: "2 Screens: Wide Right", fractions: [21.0 / 64, 43.0 / 64]),
            Layout(id: 4, title: "3 Screens: Equal", fractions: [1.0 / 3, 1.0 / 3, 1.0 / 3]),
            Layout(id: 5, title: "3 Screens: Wide Middle", fractions: [0.25, 0.5, 0.25]),
            Layout(id: 6, title: "3 Screens: Narrow Left", fractions: [0.25, 0.375, 0.375]),
            Layout(id: 7, title: "3 Screens: Narrow Right", fractions: [0.375, 0.375, 0.25]),
        ]

        /// Even pixel widths that add up to the full width; the widest screen takes the remainder.
        func widths(total: Int) -> [Int] {
            var w = fractions.map { Int(Double(total) * $0) & ~1 }
            let widest = w.indices.max { w[$0] < w[$1] } ?? 0
            let middle = w.count / 2
            let target = w[middle] == w[widest] ? middle : widest
            w[target] += total - w.reduce(0, +)
            return w
        }
    }

    private(set) var layout: Layout?

    @MainActor
    func start(layout: Layout, on physical: CGDirectDisplayID, requireCapture: Bool = true) async throws {
        let n = layout.fractions.count
        if isActive { stop() }
        if requireCapture && !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            throw SplitError.noPermission
        }
        self.physical = physical
        let modeBefore = CGDisplayCopyDisplayMode(physical)
        let bounds = CGDisplayBounds(physical)
        let pw = CGDisplayPixelsWide(physical), ph = CGDisplayPixelsHigh(physical)
        let mm = CGDisplayScreenSize(physical)
        let hz = max(60, Int((CGDisplayCopyDisplayMode(physical)?.refreshRate ?? 60).rounded()))
        let fps = min(hz, 120)
        let widths = layout.widths(total: pw)

        for (i, w) in widths.enumerated() {
            let d = CGVirtualDisplayDescriptor()
            d.setDispatchQueue(DispatchQueue.main)
            d.name = "TrueWide \(i + 1)"
            d.maxPixelsWide = UInt32(w)
            d.maxPixelsHigh = UInt32(ph)
            d.sizeInMillimeters = CGSize(width: mm.width * CGFloat(w) / CGFloat(pw), height: mm.height)
            d.vendorID = 0x5546      // "UF"
            d.productID = UInt32(0x1000 + layout.id)   // each layout keeps its own arrangement in macOS
            d.serialNum = UInt32(i + 1)
            let v = CGVirtualDisplay(descriptor: d)
            let s = CGVirtualDisplaySettings()
            s.hiDPI = 0
            s.modes = [CGVirtualDisplayMode(width: UInt(w), height: UInt(ph), refreshRate: CGFloat(fps)),
                       CGVirtualDisplayMode(width: UInt(w), height: UInt(ph), refreshRate: 60)]
            guard v.apply(s) else { panes.forEach { $0.close() }; panes = []; throw SplitError.notReady }
            panes.append(Pane(display: v, width: w, height: ph))
        }
        count = n
        self.layout = layout
        try await Task.sleep(nanoseconds: 1_200_000_000)

        // macOS keeps a separate saved configuration for every set of connected displays. Adding
        // the virtual displays switches to the set "monitor + virtual screens", which can bring
        // back an older resolution or refresh rate for the monitor. Put back the mode it had.
        if let want = modeBefore, let now = CGDisplayCopyDisplayMode(physical), now.ioDisplayModeID != want.ioDisplayModeID {
            var cfg: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&cfg) == .success {
                CGConfigureDisplayWithDisplayMode(cfg, physical, want, nil)
                CGCompleteDisplayConfiguration(cfg, .permanently)
            }
            twLog("split: kept the monitor at \(want.pixelWidth)x\(want.pixelHeight) @ \(Int(want.refreshRate.rounded())) Hz")
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }

        await arrange(at: bounds.origin)
        guard physicalScreen() != nil else { stop(); throw SplitError.notReady }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.pendingCheck?.cancel()
            let w = DispatchWorkItem { Task { @MainActor in await self?.checkLayout() } }
            self?.pendingCheck = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
        }

        // Keep the pointer off the parked desktop: it sits behind the panes.
        let wall: (NSEvent) -> Void = { [weak self] _ in self?.keepPointerInRow() }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged], handler: wall)
        keepPointerInRow()
        // Mission Control and other system modes swallow mouse events, so the monitor above goes
        // quiet and the pointer could slip onto the parked desktop (it then shows up at the
        // opposite edge of the monitor). Polling the pointer position covers those modes.
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.keepPointerInRow() }
        RunLoop.main.add(t, forMode: .common)
        wallTimer = t

        if CGPreflightScreenCaptureAccess() {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            for p in panes {
                guard let d = content.displays.first(where: { $0.displayID == p.display.displayID }) else { continue }
                try await p.startCapture(d, fps: fps)
            }
        }
        pickerTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.watchPicker() }
        rescueTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.rescueWindows() }
        rescueWindows()
        twLog("split: \(layout.title) \(widths) x \(ph) @ \(fps) fps")
    }

    private func physicalScreen() -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == physical
        }
    }

    // MARK: Other displays around the row
    //
    // Where the user puts their other displays (the laptop screen, say) next to the split row is
    // remembered per monitor, as an offset from the row's top-left corner. Every layout's row is
    // the monitor's full width, so one arrangement serves them all. A reconnect brings back
    // whatever macOS saved for "laptop + monitor", often the laptop below; the split puts the
    // remembered arrangement back each time it starts.

    private static let neighboursKey = "splitNeighbours"

    /// A display's identity that survives reconnects, unlike its CGDirectDisplayID.
    private static func identity(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }

    private func onlineOthers() -> [CGDirectDisplayID] {
        let mine = Set(panes.map { $0.display.displayID } + [physical])
        var online = [CGDirectDisplayID](repeating: 0, count: 16); var c: UInt32 = 0
        CGGetOnlineDisplayList(16, &online, &c)
        // A display mirroring another has no place of its own in the arrangement.
        return online.prefix(Int(c)).filter { !mine.contains($0) && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
    }

    /// Saved offsets from the row's corner, by display identity, for this monitor.
    private func savedNeighbours() -> [String: CGPoint] {
        let all = UserDefaults.standard.dictionary(forKey: Self.neighboursKey) as? [String: [String: [Double]]] ?? [:]
        return (all[Self.identity(physical)] ?? [:]).compactMapValues { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
    }

    /// Records where the other displays sit relative to the row's corner at `row`, if that changed.
    private func rememberNeighbours(row: CGPoint) {
        var mine = savedNeighbours()
        var changed = false
        for id in onlineOthers() {
            let o = CGDisplayBounds(id).origin
            let off = CGPoint(x: o.x - row.x, y: o.y - row.y)
            let key = Self.identity(id)
            if mine[key] != off { mine[key] = off; changed = true }
        }
        guard changed else { return }
        let d = UserDefaults.standard
        var all = d.dictionary(forKey: Self.neighboursKey) as? [String: [String: [Double]]] ?? [:]
        all[Self.identity(physical)] = mine.mapValues { [Double($0.x), Double($0.y)] }
        d.set(all, forKey: Self.neighboursKey)
        twLog("split: remembered the other displays: " + mine.map { "\($0.key) at \(Int($0.value.x)),\(Int($0.value.y))" }.sorted().joined(separator: "; "))
    }

    /// Puts the virtual row at `slot` (the monitor's place in the arrangement), the other displays
    /// where the user last put them next to the row, and parks the monitor's own desktop above or
    /// below the row, wherever no other display is in the way.
    @MainActor
    private func arrange(at slot: CGPoint) async {
        guard let first = panes.first else { return }
        arranging = true
        defer { arranging = false }
        let size = CGDisplayBounds(physical).size
        let rowWidth = CGFloat(panes.reduce(0) { $0 + $1.width })
        let row = CGRect(x: slot.x, y: slot.y, width: rowWidth, height: CGFloat(first.height))

        // Other displays: at their remembered offset from the row, else where they are.
        let saved = savedNeighbours()
        var origins: [CGDirectDisplayID: CGPoint] = [:]
        var others: [CGRect] = []
        for id in onlineOthers() {
            var b = CGDisplayBounds(id)
            if let off = saved[Self.identity(id)] {
                let want = CGRect(origin: CGPoint(x: slot.x + off.x, y: slot.y + off.y), size: b.size)
                if !want.intersects(row) { b = want }
            }
            origins[id] = b.origin
            others.append(b)
        }

        let above = CGRect(x: slot.x, y: slot.y - size.height, width: size.width, height: size.height)
        let below = CGRect(x: slot.x, y: slot.y + CGFloat(first.height), width: size.width, height: size.height)
        let park = others.contains { $0.intersects(above) } && !others.contains { $0.intersects(below) } ? below : above

        var x = slot.x
        for p in panes {
            origins[p.display.displayID] = CGPoint(x: x, y: slot.y)
            x += CGFloat(p.width)
        }
        origins[physical] = park.origin

        // macOS keeps the main display at 0,0, so shift the whole arrangement to match.
        let main = CGMainDisplayID()
        let shift = origins[main].map { CGPoint(x: -$0.x, y: -$0.y) } ?? .zero

        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        for (id, o) in origins {
            CGConfigureDisplayOrigin(cfg, id, Int32(o.x + shift.x), Int32(o.y + shift.y))
        }
        CGCompleteDisplayConfiguration(cfg, .forSession)
        try? await Task.sleep(nanoseconds: 1_200_000_000)

        self.slot = CGDisplayBounds(first.display.displayID).origin
        self.parked = CGDisplayBounds(physical).origin
        layoutPanes()
    }

    private func layoutPanes() {
        guard let screen = physicalScreen() else { stop(); return }
        let total = CGFloat(panes.reduce(0) { $0 + $1.width })
        let scale = screen.frame.width / total
        var offset: CGFloat = 0
        for p in panes {
            let f = NSRect(x: screen.frame.minX + offset * scale, y: screen.frame.minY,
                           width: CGFloat(p.width) * scale, height: screen.frame.height)
            if let w = p.window { w.setFrame(f, display: true); w.orderFrontRegardless() } else { p.show(frame: f) }
            offset += CGFloat(p.width)
        }
    }

    /// macOS or the user changed the arrangement: follow it instead of fighting it.
    @MainActor
    private func checkLayout() async {
        guard isActive, !arranging, let first = panes.first else { return }
        guard isHealthy() else { twLog("split: monitor changed or went away, turning off"); stop(); return }
        let cur = CGDisplayBounds(physical).origin
        let row = CGDisplayBounds(first.display.displayID).origin
        var contiguous = true
        var x = row.x
        for p in panes {
            let b = CGDisplayBounds(p.display.displayID)
            if b.origin.x != x || b.origin.y != row.y { contiguous = false }
            x += b.width
        }
        if contiguous && cur.x - row.x == parked.x - slot.x && cur.y - row.y == parked.y - slot.y {
            slot = row; parked = cur          // same layout, possibly shifted as a whole
            layoutPanes()
            rememberNeighbours(row: row)      // the user may have moved another display
            return
        }
        guard Date().timeIntervalSince(lastArrange) > 3 else { return }
        lastArrange = Date()
        // If macOS moved the monitor itself, that is where the row belongs now.
        let target = (cur == parked) ? slot : cur
        rememberNeighbours(row: target)
        twLog("split: arrangement changed, moving row to \(Int(target.x)),\(Int(target.y))")
        await arrange(at: target)
    }

    private func keepPointerInRow() {
        guard isActive, !arranging, let loc = CGEvent(source: nil)?.location else { return }
        let park = CGDisplayBounds(physical)
        // Only act while the layout is the one we set; otherwise the pointer must stay free.
        guard park.origin == parked, park.contains(loc), let first = panes.first, let last = panes.last else { return }
        let a = CGDisplayBounds(first.display.displayID), b = CGDisplayBounds(last.display.displayID)
        guard a.origin == slot else { return }
        let y = park.midY < a.midY ? a.minY + 1 : a.maxY - 2
        CGWarpMouseCursorPosition(CGPoint(x: min(max(loc.x, a.minX + 1), b.maxX - 2), y: y))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    // MARK: Windows on the parked desktop
    //
    // macOS treats the parked desktop as an ordinary display, so windows can open there (an app
    // reopening where it last was, say), behind the panes where nobody can see them. Moving
    // another app's window takes the Accessibility permission.

    /// Moves every window on the parked desktop onto the nearest split screen.
    func rescueWindows() {
        guard isActive, !arranging, !panes.isEmpty else { return }
        let park = CGDisplayBounds(physical)
        guard park.origin == parked else { return }      // mid-change: look again next time
        let me = getpid()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var pids = Set<pid_t>()
        var count = 0
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let b = CGRect(dictionaryRepresentation: bd), b.width >= 50, b.height >= 50,
                  park.contains(CGPoint(x: b.midX, y: b.midY)) else { continue }
            pids.insert(pid)
            count += 1
        }
        let trusted = AXIsProcessTrusted()
        hiddenWindows = trusted ? 0 : count
        guard count > 0, trusted else { return }
        for pid in pids { rescue(pid: pid, from: park) }
    }

    private func rescue(pid: pid_t, from park: CGRect) {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        for w in windows {
            guard !Self.bool(w, kAXMinimizedAttribute), !Self.bool(w, "AXFullScreen"),
                  let f = Self.frame(of: w), park.contains(CGPoint(x: f.midX, y: f.midY)) else { continue }
            // The split screen whose span is nearest the window's centre, preferring one that shows
            // its desktop: on one showing a full-screen app the window would land behind that app.
            let all = panes.map { $0.display.displayID }
            let full = Self.showingFullScreen()
            let open = all.filter { !full.contains($0) }
            let screens = (open.isEmpty ? all : open).map { CGDisplayBounds($0) }
            let gap = { (r: CGRect) in r.contains(CGPoint(x: f.midX, y: r.midY)) ? 0 : min(abs(r.minX - f.midX), abs(r.maxX - f.midX)) }
            guard let t = screens.min(by: { gap($0) < gap($1) }) else { continue }
            let top = t.minY + Self.menuBarHeight
            var size = CGSize(width: min(f.width, t.width), height: min(f.height, t.maxY - top))
            var origin = CGPoint(x: min(max(f.minX, t.minX), t.maxX - size.width), y: top)
            if size != f.size, let v = AXValueCreate(.cgSize, &size) {
                AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
            }
            if let v = AXValueCreate(.cgPoint, &origin) {
                AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
            }
            let n = (panes.firstIndex { CGDisplayBounds($0.display.displayID) == t } ?? 0) + 1
            twLog("split: moved a \(name) window off the hidden full monitor onto split screen \(n)")
        }
    }

    /// Displays whose current Space belongs to a full-screen app (Space type 4).
    private static func showingFullScreen() -> Set<CGDirectDisplayID> {
        guard let list = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] else { return [] }
        var uuids = Set<String>()
        for d in list {
            guard let uuid = d["Display Identifier"] as? String,
                  let cur = d["Current Space"] as? [String: Any], (cur["type"] as? Int) == 4 else { continue }
            uuids.insert(uuid)
        }
        var online = [CGDirectDisplayID](repeating: 0, count: 16); var c: UInt32 = 0
        CGGetOnlineDisplayList(16, &online, &c)
        return Set(online.prefix(Int(c)).filter { id in
            guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let s = CFUUIDCreateString(nil, u) as String? else { return false }
            return uuids.contains(s)
        })
    }

    private static var menuBarHeight: CGFloat {
        NSScreen.screens.first.map { $0.frame.maxY - $0.visibleFrame.maxY } ?? 25
    }

    private static func bool(_ e: AXUIElement, _ attr: String) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success && (v as? Bool) == true
    }

    private static func frame(of e: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &s) == .success,
              let pv = p, let sv = s else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    /// The macOS share picker is open while Control Center shows its bars (window layer 499)
    /// across the displays.
    private func pickerIsOpen() -> Bool {
        let wins = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return wins.contains { w in
            guard (w[kCGWindowLayer as String] as? Int) == 499,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.controlcenter",
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let b = CGRect(dictionaryRepresentation: bd) else { return false }
            return b.width >= 1000
        }
    }

    /// The panes must only ever sit on the monitor they were made for. If that monitor goes
    /// away or re-connects (unplugged, EDID changed, sleep), macOS moves the panes to another
    /// screen, where they would cover everything. Any doubt turns the split off.
    private func isHealthy() -> Bool {
        guard CGDisplayIsOnline(physical) != 0, CGDisplayIsActive(physical) != 0, physicalScreen() != nil else { return false }
        for p in panes {
            guard let w = p.window else { continue }
            guard let n = (w.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
                strayChecks += 1
                return strayChecks < 3
            }
            if n != physical { return false }
        }
        strayChecks = 0
        return true
    }

    private func watchPicker() {
        if !arranging && !isHealthy() {
            twLog("split: monitor changed or went away, turning off")
            stop()
            return
        }
        let open = pickerIsOpen()
        defer { pickerOpen = open }
        guard open, !pickerOpen else { return }
        let n = defaultShareScreen(panes.count)
        guard n > 0 else { return }
        // Give the picker a moment to finish appearing, then aim at that screen's Share button.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.movePointer(toScreen: n) }
    }

    /// Moves the pointer onto virtual screen `n` (1-based), at the spot where the macOS share
    /// picker puts its "Share Entire Screen" button: the top-right corner of each display.
    /// The picker's layer hides the panes, so this is how a screen is picked while it is open.
    func movePointer(toScreen n: Int) {
        guard isActive, n >= 1, n <= panes.count else { return }
        let b = CGDisplayBounds(panes[n - 1].display.displayID)
        CGWarpMouseCursorPosition(CGPoint(x: b.maxX - 95, y: b.minY + 26))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func stop() {
        guard isActive else { return }
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        pendingCheck?.cancel()
        pickerTimer?.invalidate(); pickerTimer = nil; pickerOpen = false
        wallTimer?.invalidate(); wallTimer = nil
        rescueTimer?.invalidate(); rescueTimer = nil; hiddenWindows = 0
        panes.forEach { $0.window?.orderOut(nil) }   // off screen first, whatever happens next
        panes.forEach { $0.close() }
        panes = []          // releasing the virtual displays removes them
        count = 0
        layout = nil
        let id = physical, origin = slot
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard CGDisplayIsOnline(id) != 0 else { return }
            var cfg: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&cfg)
            CGConfigureDisplayOrigin(cfg, id, Int32(origin.x), Int32(origin.y))
            CGCompleteDisplayConfiguration(cfg, .forSession)
        }
        twLog("split: off")
    }
}
