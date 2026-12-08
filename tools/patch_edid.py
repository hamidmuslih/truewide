#!/usr/bin/env python3
"""Patch a monitor EDID so macOS treats an ultrawide as a monitor at its native resolution.

Two fixes, each optional:

  --remove-tv-vics     Drop 4K/8K "TV" video formats (CTA VICs 93-107, 114-127, 193-219)
                       from the CTA-861 extension. These make macOS label the display a
                       Television and offer stretched 16:9 TV resolutions.
  --remove-vic N       Drop a specific VIC (repeatable).
  --size-mm W H        Set the reported physical size. Some ultrawides report a 16:9 size;
                       macOS then picks a 16:9 mode as native and only offers the real
                       32:9 resolution as a double-size HiDPI mode.

Checksums are recomputed. The DisplayID extension (where 5120-wide timings live) is untouched.

Usage:
  python3 patch_edid.py original.bin patched.bin --remove-tv-vics --size-mm 1198 337
  python3 patch_edid.py original.bin --info
"""
import argparse
import sys

TV_VICS = set(range(93, 108)) | set(range(114, 128)) | set(range(193, 220))


def vic(b):
    """VIC from a video data block byte: 129-192 are VICs 1-64 with the native flag set."""
    return b & 0x7F if 129 <= b <= 192 else b


def checksum(d, start):
    d[start + 127] = (-sum(d[start:start + 127])) & 0xFF


def cta_blocks(d, start):
    off = d[start + 2]
    i, out = 4, []
    while i < off:
        tag, ln = d[start + i] >> 5, d[start + i] & 31
        out.append((tag, bytes(d[start + i:start + i + 1 + ln])))
        i += 1 + ln
    return out


def info(d):
    print(f"id {d[8]:02x}{d[9]:02x}:{d[10]:02x}{d[11]:02x}, size {d[21]}x{d[22]} cm, {d[126]} extension(s)")
    for e in range(1, len(d) // 128):
        s = 128 * e
        if d[s] == 0x02:
            for tag, blk in cta_blocks(d, s):
                if tag == 2:
                    print("  CTA VICs:", [vic(v) for v in blk[1:]])
        elif d[s] == 0x70:
            print("  DisplayID extension present")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("src")
    ap.add_argument("dst", nargs="?")
    ap.add_argument("--remove-tv-vics", action="store_true")
    ap.add_argument("--remove-vic", type=int, action="append", default=[])
    ap.add_argument("--size-mm", type=int, nargs=2, metavar=("W", "H"))
    ap.add_argument("--info", action="store_true")
    a = ap.parse_args()

    d = bytearray(open(a.src, "rb").read())
    if len(d) < 128 or len(d) % 128 or d[:8] != b"\x00\xff\xff\xff\xff\xff\xff\x00":
        sys.exit("not an EDID file")
    if a.info or not a.dst:
        info(d)
        return

    drop = set(a.remove_vic) | (TV_VICS if a.remove_tv_vics else set())

    for e in range(1, len(d) // 128):
        s = 128 * e
        if d[s] != 0x02:
            continue
        off = d[s + 2]
        dtds = bytes(d[s + off:s + 127])
        body = b""
        for tag, blk in cta_blocks(d, s):
            if tag == 2 and drop:
                keep = [v for v in blk[1:] if vic(v) not in drop and vic(v) != 0]
                removed = [vic(v) for v in blk[1:] if v not in keep]
                if removed:
                    print("removed VICs:", removed)
                blk = bytes([(2 << 5) | len(keep)] + keep)
            body += blk
        new = bytearray(128)
        new[0:2] = d[s:s + 2]
        new[2] = 4 + len(body)
        new[3] = d[s + 3]
        new[4:4 + len(body)] = body
        rest = dtds.rstrip(b"\x00")
        if 4 + len(body) + len(rest) > 127:
            sys.exit("CTA block overflow")
        new[4 + len(body):4 + len(body) + len(rest)] = rest
        d[s:s + 128] = new

    if a.size_mm:
        w, h = a.size_mm
        d[21], d[22] = round(w / 10), round(h / 10)

        def fix_dtds(lo, hi):
            p = lo
            while p + 18 <= hi:
                if d[p] or d[p + 1]:
                    d[p + 12], d[p + 13] = w & 0xFF, h & 0xFF
                    d[p + 14] = ((w >> 8) << 4) | (h >> 8)
                p += 18

        fix_dtds(54, 126)
        for e in range(1, len(d) // 128):
            s = 128 * e
            if d[s] == 0x02:
                fix_dtds(s + d[s + 2], s + 127)
        print(f"size set to {d[21]}x{d[22]} cm ({w}x{h} mm)")

    for s in range(0, len(d), 128):
        if d[s] in (0x00, 0x02):  # base block / CTA; DisplayID has its own checksum and is not modified
            checksum(d, s)
    open(a.dst, "wb").write(d)
    print(f"wrote {a.dst} ({len(d)} bytes)")


if __name__ == "__main__":
    main()
