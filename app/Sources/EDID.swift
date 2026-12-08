import Foundation
import CryptoKit

/// Reads a monitor EDID and builds a corrected copy that macOS treats as a monitor
/// at its native resolution. Mirrors tools/patch_edid.py.
enum EDIDTool {
    /// 4K/8K "TV" formats that make macOS label the display a Television.
    static let tvVICs: Set<Int> = Set(93...107).union(114...127).union(193...219)

    struct Analysis {
        var name: String
        var tvVICs: [Int] = []
        var native: (w: Int, h: Int)?
        var reportedCm: (w: Int, h: Int)
        var correctedMm: (w: Int, h: Int)?
        var patched: Data?
        var needsFix: Bool { patched != nil }
    }

    static func sha(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    static func isValid(_ d: Data) -> Bool {
        let header: [UInt8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0]
        return d.count >= 128 && d.count % 128 == 0 && Array(d.prefix(8)) == header
    }

    static func name(_ d: Data) -> String {
        let b = [UInt8](d)
        guard b.count >= 128 else { return "Display" }
        for p in stride(from: 54, to: 126, by: 18) where b[p] == 0 && b[p + 1] == 0 && b[p + 3] == 0xFC {
            let s = String(bytes: b[(p + 5)..<(p + 18)], encoding: .ascii) ?? ""
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return "Display"
    }

    /// CGDisplayVendorNumber / CGDisplayModelNumber equivalents.
    static func vendorModel(_ d: Data) -> (vendor: UInt32, model: UInt32) {
        let b = [UInt8](d.prefix(12))
        guard b.count == 12 else { return (0, 0) }
        return (UInt32(b[8]) << 8 | UInt32(b[9]), UInt32(b[11]) << 8 | UInt32(b[10]))
    }

    private static func vic(_ byte: UInt8) -> Int {
        (129...192).contains(Int(byte)) ? Int(byte & 0x7F) : Int(byte)
    }

    private static func checksum(_ b: inout [UInt8], _ start: Int) {
        var sum = 0
        for i in start..<(start + 127) { sum += Int(b[i]) }
        b[start + 127] = UInt8((256 - sum % 256) % 256)
    }

    static func analyze(_ data: Data) -> Analysis {
        var a = Analysis(name: name(data), reportedCm: (0, 0))
        guard isValid(data) else { return a }
        var b = [UInt8](data)
        let blocks = b.count / 128
        a.reportedCm = (Int(b[21]), Int(b[22]))
        var changed = false

        // Largest timing the monitor advertises = its native resolution.
        var timings: [(Int, Int)] = []
        func dtdTimings(_ lo: Int, _ hi: Int) {
            var p = lo
            while p + 18 <= hi {
                if b[p] != 0 || b[p + 1] != 0 {
                    timings.append((Int(b[p + 2]) | (Int(b[p + 4]) & 0xF0) << 4,
                                    Int(b[p + 5]) | (Int(b[p + 7]) & 0xF0) << 4))
                }
                p += 18
            }
        }
        dtdTimings(54, 126)

        for e in 1..<max(blocks, 1) {
            let s = 128 * e
            if b[s] == 0x02 {
                // CTA-861: rebuild data blocks without TV formats.
                let off = Int(b[s + 2])
                guard off >= 4, off <= 127 else { continue }
                var body: [UInt8] = []
                var i = 4
                while i < off {
                    let tag = b[s + i] >> 5, len = Int(b[s + i] & 31)
                    guard i + 1 + len <= off else { break }
                    var blk = Array(b[(s + i)...(s + i + len)])
                    if tag == 2 {
                        let keep = blk.dropFirst().filter { vic($0) != 0 && !tvVICs.contains(vic($0)) }
                        a.tvVICs += blk.dropFirst().map(vic).filter { tvVICs.contains($0) }
                        if keep.count != len {
                            blk = [UInt8(2 << 5 | keep.count)] + keep
                            changed = changed || !a.tvVICs.isEmpty
                        }
                    }
                    body += blk
                    i += 1 + len
                }
                dtdTimings(s + off, s + 127)
                if !a.tvVICs.isEmpty {
                    var rest = Array(b[(s + off)..<(s + 127)])
                    while rest.last == 0 { rest.removeLast() }
                    var nb = [UInt8](repeating: 0, count: 128)
                    nb[0] = b[s]; nb[1] = b[s + 1]; nb[2] = UInt8(4 + body.count); nb[3] = b[s + 3]
                    if 4 + body.count + rest.count <= 127 {
                        nb.replaceSubrange(4..<(4 + body.count), with: body)
                        nb.replaceSubrange((4 + body.count)..<(4 + body.count + rest.count), with: rest)
                        b.replaceSubrange(s..<(s + 128), with: nb)
                    }
                }
            } else if b[s] == 0x70 {
                // DisplayID: type I (0x03) and type VII (0x22) detailed timings, 20 bytes each.
                let end = min(s + 5 + Int(b[s + 2]), s + 127)
                var p = s + 5
                while p + 3 <= end {
                    let tag = b[p], len = Int(b[p + 2])
                    if tag == 0 && len == 0 { break }
                    if tag == 0x03 || tag == 0x22 {
                        for k in 0..<(len / 20) {
                            let t = p + 3 + 20 * k
                            guard t + 20 <= s + 127 else { break }
                            timings.append(((Int(b[t + 4]) | Int(b[t + 5]) << 8) + 1,
                                            (Int(b[t + 12]) | Int(b[t + 13]) << 8) + 1))
                        }
                    }
                    p += 3 + len
                }
            }
        }
        a.native = timings.max { $0.0 * $0.1 < $1.0 * $1.1 }.map { (w: $0.0, h: $0.1) }

        // Physical size: keep the reported diagonal, use the native aspect ratio.
        if let n = a.native, a.reportedCm.w > 0, a.reportedCm.h > 0, n.h > 0 {
            let ra = Double(a.reportedCm.w) / Double(a.reportedCm.h)
            let na = Double(n.w) / Double(n.h)
            if abs(ra / na - 1) > 0.08 {
                let diag = hypot(Double(a.reportedCm.w), Double(a.reportedCm.h)) * 10
                let w = Int((diag * na / (na * na + 1).squareRoot()).rounded())
                let h = Int((Double(w) / na).rounded())
                if w < 4096, h < 4096, w / 10 < 256 {
                    a.correctedMm = (w, h)
                    b[21] = UInt8((Double(w) / 10).rounded()); b[22] = UInt8((Double(h) / 10).rounded())
                    func fixDTDs(_ lo: Int, _ hi: Int) {
                        var p = lo
                        while p + 18 <= hi {
                            if b[p] != 0 || b[p + 1] != 0 {
                                b[p + 12] = UInt8(w & 0xFF); b[p + 13] = UInt8(h & 0xFF)
                                b[p + 14] = UInt8((w >> 8) << 4 | (h >> 8))
                            }
                            p += 18
                        }
                    }
                    fixDTDs(54, 126)
                    for e in 1..<blocks where b[128 * e] == 0x02 {
                        fixDTDs(128 * e + Int(b[128 * e + 2]), 128 * e + 127)
                    }
                    changed = true
                }
            }
        }

        if changed {
            checksum(&b, 0)
            for e in 1..<blocks where b[128 * e] == 0x02 { checksum(&b, 128 * e) }
            a.patched = Data(b)
        }
        return a
    }
}
