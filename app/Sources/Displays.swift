import Foundation
import IOKit
import CoreGraphics

/// Runtime EDID override through private IOKit symbols (Apple Silicon only).
/// Same approach as danii1/force-edid and kdotc2/mac-edid-override.
enum AVService {
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyFn = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    private typealias SetFn = @convention(c) (CFTypeRef, UInt32, CFData?) -> IOReturn

    private static let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
    private static func sym<T>(_ name: String) -> T? {
        guard let h = handle, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
    private static let create: CreateFn? = sym("IOAVServiceCreateWithService")
    private static let copy: CopyFn? = sym("IOAVServiceCopyEDID")
    private static let set: SetFn? = sym("IOAVServiceSetVirtualEDIDMode")

    static var available: Bool { create != nil && copy != nil && set != nil }

    struct External {
        let service: CFTypeRef
        let edid: Data
    }

    static func externals() -> [External] {
        guard let create, let copy else { return [] }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var out: [External] = []
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard loc == "External", let av = create(kCFAllocatorDefault, s)?.takeRetainedValue() else { continue }
            var raw: Unmanaged<CFData>?
            guard copy(av, &raw) == kIOReturnSuccess, let data = raw?.takeRetainedValue() else { continue }
            out.append(External(service: av, edid: data as Data))
        }
        return out
    }

    @discardableResult
    static func apply(_ edid: Data, to service: CFTypeRef) -> Bool {
        guard let set else { return false }
        _ = set(service, 0, nil)
        usleep(500_000)
        return set(service, 1, edid as CFData) == kIOReturnSuccess
    }

    @discardableResult
    static func reset(_ service: CFTypeRef) -> Bool {
        guard let set else { return false }
        return set(service, 0, nil) == kIOReturnSuccess
    }
}

/// Display modes, including the ones System Settings hides.
enum Modes {
    struct Key: Hashable {
        let w: Int, h: Int, pw: Int, ph: Int
        var hiDPI: Bool { pw > w }
        var title: String { "\(w) × \(h)" + (hiDPI ? "  (HiDPI)" : "") }
    }

    static func displayID(for edid: Data) -> CGDirectDisplayID? {
        let (vendor, model) = EDIDTool.vendorModel(edid)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        let hits = ids.filter { CGDisplayIsBuiltin($0) == 0 && CGDisplayVendorNumber($0) == vendor && CGDisplayModelNumber($0) == model }
        return hits.count == 1 ? hits[0] : nil
    }

    static func all(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        return ((CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []).filter { $0.isUsableForDesktopGUI() }
    }

    static func key(_ m: CGDisplayMode) -> Key { Key(w: m.width, h: m.height, pw: m.pixelWidth, ph: m.pixelHeight) }
    static func hz(_ m: CGDisplayMode) -> Int { Int(m.refreshRate.rounded()) }

    @discardableResult
    static func set(_ id: CGDirectDisplayID, key: Key, hz: Int?) -> Bool {
        let candidates = all(id).filter { Modes.key($0) == key }
        let current = CGDisplayCopyDisplayMode(id).map(Modes.hz) ?? 60
        let want = hz ?? current
        guard let mode = candidates.min(by: { abs(Modes.hz($0) - want) < abs(Modes.hz($1) - want) }) else { return false }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
        return CGCompleteDisplayConfiguration(cfg, .permanently) == .success
    }
}
