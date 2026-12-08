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
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 2)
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

/// Experimental: splits one physical monitor into N virtual displays shown side by side on it.
/// Each virtual display is a real display to macOS (own menu bar, Spaces, full screen, shareable).
/// The picture you see is a live capture, so it lags slightly behind a normal screen.
final class VirtualSplit {
    enum SplitError: Error { case noPermission, notReady }

    private var panes: [Pane] = []
    private var physical: CGDirectDisplayID = 0
    private var originalOrigin = CGPoint.zero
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
        originalOrigin = bounds.origin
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

        // Put the virtual row where the monitor was, and park the monitor's own desktop out of the way.
        var builtinBelow = true
        var online = [CGDirectDisplayID](repeating: 0, count: 16); var c: UInt32 = 0
        CGGetOnlineDisplayList(16, &online, &c)
        if let b = online.prefix(Int(c)).first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            builtinBelow = CGDisplayBounds(b).midY >= bounds.midY
        }
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        var x = Int32(bounds.minX)
        for p in panes {
            CGConfigureDisplayOrigin(cfg, p.display.displayID, x, Int32(bounds.minY))
            x += Int32(p.width)
        }
        let parkY = builtinBelow ? Int32(bounds.minY) - Int32(bounds.height) : Int32(bounds.minY) + Int32(ph)
        CGConfigureDisplayOrigin(cfg, physical, Int32(bounds.minX), parkY)
        CGCompleteDisplayConfiguration(cfg, .forSession)
        try await Task.sleep(nanoseconds: 1_200_000_000)

        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == physical
        }) else { stop(); throw SplitError.notReady }
        let scale = screen.frame.width / CGFloat(pw)
        var offset: CGFloat = 0
        for p in panes {
            p.show(frame: NSRect(x: screen.frame.minX + offset * scale, y: screen.frame.minY,
                                 width: CGFloat(p.width) * scale, height: screen.frame.height))
            offset += CGFloat(p.width)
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

    private func keepPointerInRow() {
        guard isActive, let loc = CGEvent(source: nil)?.location else { return }
        let park = CGDisplayBounds(physical)
        guard park.contains(loc), let first = panes.first, let last = panes.last else { return }
        let a = CGDisplayBounds(first.display.displayID), b = CGDisplayBounds(last.display.displayID)
        let y = park.midY < a.midY ? a.minY + 1 : a.maxY - 2
        CGWarpMouseCursorPosition(CGPoint(x: min(max(loc.x, a.minX + 1), b.maxX - 2), y: y))
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    func stop() {
        guard isActive else { return }
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        panes.forEach { $0.close() }
        panes = []          // releasing the virtual displays removes them
        count = 0
        let id = physical, origin = originalOrigin
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            var cfg: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&cfg)
            CGConfigureDisplayOrigin(cfg, id, Int32(origin.x), Int32(origin.y))
            CGCompleteDisplayConfiguration(cfg, .forSession)
        }
        uwLog("split: off")
    }
}
