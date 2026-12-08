import AppKit
import ScreenCaptureKit

func uwLog(_ s: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/UltrawideFix.log")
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
    private let queue = DispatchQueue(label: "uwf.pane", qos: .userInteractive)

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
        uwLog("split: capture stopped: \(error.localizedDescription)")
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
    private var pendingCheck: DispatchWorkItem?
    private var monitor: Any?
    private(set) var count = 0
    var isActive: Bool { count > 0 }

    /// Even pixel widths that add up to the full width.
    static func widths(total: Int, count: Int) -> [Int] {
        let base = (total / count) & ~1
        var w = [Int](repeating: base, count: count)
        w[count / 2] += total - base * count
        return w
    }

    @MainActor
    func start(count n: Int, on physical: CGDirectDisplayID, requireCapture: Bool = true) async throws {
        if isActive { stop() }
        if requireCapture && !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            throw SplitError.noPermission
        }
        self.physical = physical
        let bounds = CGDisplayBounds(physical)
        let pw = CGDisplayPixelsWide(physical), ph = CGDisplayPixelsHigh(physical)
        let mm = CGDisplayScreenSize(physical)
        let hz = max(60, Int((CGDisplayCopyDisplayMode(physical)?.refreshRate ?? 60).rounded()))
        let fps = min(hz, 120)
        let widths = Self.widths(total: pw, count: n)

        for (i, w) in widths.enumerated() {
            let d = CGVirtualDisplayDescriptor()
            d.setDispatchQueue(DispatchQueue.main)
            d.name = "Ultrawide Fix \(i + 1)"
            d.maxPixelsWide = UInt32(w)
            d.maxPixelsHigh = UInt32(ph)
            d.sizeInMillimeters = CGSize(width: mm.width * CGFloat(w) / CGFloat(pw), height: mm.height)
            d.vendorID = 0x5546      // "UF"
            d.productID = UInt32(0x1000 + n)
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
        try await Task.sleep(nanoseconds: 1_200_000_000)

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

        if CGPreflightScreenCaptureAccess() {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            for p in panes {
                guard let d = content.displays.first(where: { $0.displayID == p.display.displayID }) else { continue }
                try await p.startCapture(d, fps: fps)
            }
        }
        uwLog("split: \(n) screens \(widths) x \(ph) @ \(fps) fps")
    }

    private func physicalScreen() -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == physical
        }
    }

    /// Puts the virtual row at `slot` (the monitor's place in the arrangement) and parks the
    /// monitor's own desktop above or below it, wherever no other display is in the way.
    @MainActor
    private func arrange(at slot: CGPoint) async {
        guard let first = panes.first else { return }
        arranging = true
        defer { arranging = false }
        let size = CGDisplayBounds(physical).size
        let mine = Set(panes.map { $0.display.displayID } + [physical])
        var online = [CGDirectDisplayID](repeating: 0, count: 16); var c: UInt32 = 0
        CGGetOnlineDisplayList(16, &online, &c)
        let others = online.prefix(Int(c)).filter { !mine.contains($0) }.map { CGDisplayBounds($0) }
        let above = CGRect(x: slot.x, y: slot.y - size.height, width: size.width, height: size.height)
        let below = CGRect(x: slot.x, y: slot.y + CGFloat(first.height), width: size.width, height: size.height)
        let park = others.contains { $0.intersects(above) } && !others.contains { $0.intersects(below) } ? below : above

        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        var x = Int32(slot.x)
        for p in panes {
            CGConfigureDisplayOrigin(cfg, p.display.displayID, x, Int32(slot.y))
            x += Int32(p.width)
        }
        CGConfigureDisplayOrigin(cfg, physical, Int32(park.minX), Int32(park.minY))
        CGCompleteDisplayConfiguration(cfg, .forSession)
        try? await Task.sleep(nanoseconds: 1_200_000_000)

        self.slot = CGDisplayBounds(first.display.displayID).origin
        self.parked = CGDisplayBounds(physical).origin
        layoutPanes()
    }

    private func layoutPanes() {
        guard let screen = physicalScreen() else { return }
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
            return
        }
        guard Date().timeIntervalSince(lastArrange) > 3 else { return }
        lastArrange = Date()
        // If macOS moved the monitor itself, that is where the row belongs now.
        let target = (cur == parked) ? slot : cur
        uwLog("split: arrangement changed, moving row to \(Int(target.x)),\(Int(target.y))")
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
        panes.forEach { $0.close() }
        panes = []          // releasing the virtual displays removes them
        count = 0
        let id = physical, origin = slot
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            var cfg: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&cfg)
            CGConfigureDisplayOrigin(cfg, id, Int32(origin.x), Int32(origin.y))
            CGCompleteDisplayConfiguration(cfg, .forSession)
        }
        uwLog("split: off")
    }
}
