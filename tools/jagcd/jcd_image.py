#!/usr/bin/env python3
"""Jaguar CD disc-image builder and validator for the Pocket core (.jcd from a CUE/BIN set).

Address model = cue_disc.py class Disc (session gap 11,400 sectors):
absolute sector 0 = track 1 INDEX 01 position; each BIN at file_lba (earlier BIN lengths + session gap at every
session change); Butch byte address = absolute sector * 2,352. Unmapped bytes (session gap, beyond the last sector)
read as 0x00.

Image file (all words big-endian, 32-bit):
  [0, 512)            header (HDR fields below; header CRC-32 over the 512 bytes with the CRC word zero)
  [512, core_end)     core section: TOC records, then extent records (CRC-32 in the header)
      TOC record      {6'd0, toc_addr[9:0], toc_data[15:0]}  toc_addr = {track[6:0], k[2:0]}, 8 per track, in load
                      order (track 1 k 0..7, track 2 ...). The words loaded into Butch's TOC memory.
      extent record   4 words {disc_byte_start, disc_byte_end, file_byte_base, kind}; kind 1 = payload (bytes come
                      from file_byte_base + (A - disc_byte_start)), kind 0 = not observed (reads 0x00). Sorted,
                      contiguous, covering [0, disc_byte_end_total). All starts/ends/bases are multiples of 8.
  [payload_off, ...)  payload plane: the BINs in timeline order, dump byte order (the RTL applies the
                      {B4..B7, B0..B3} swizzle). payload_off is 64 KiB aligned.
Usage:
  jcd_image.py build <cue> <out.jcd> [--gap 11400]      writes the image and <out.jcd>.manifest.txt
  jcd_image.py check <cue> <image.jcd> [--gap 11400]    full validation against cue_disc.Disc (read-only)  
  jcd_image.py toc   <image.jcd>                        prints the TOC records (for the RTL-reference compare)
The builder reads the CUE/BINs read-only and refuses to overwrite an existing output.
"""
import hashlib
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)                                     # cue_disc.py sits beside this file
import cue_disc as ref                                        # noqa: E402  (CUE/BIN address model)

SECTOR = 2352
MAGIC = 0x4A434449                                           # "JCDI"
VERSION = 1
HDR = ["magic", "version", "stride", "session_gap", "n_tracks", "n_sessions", "toc_off", "toc_n", "ext_off",
       "ext_n", "core_crc32", "payload_off", "payload_len", "disc_bytes", "first_track", "last_track",
       "hdr_crc32"]
PAYLOAD_ALIGN = 1 << 16


def frames_to_msf(f):                                      
    m, s, r = f // 4500, (f % 4500) // 75, f % 75
    return ((m & 0x7F) << 16) | ((s & 0x3F) << 8) | (r & 0x7F)


def tracks_of(disc):
    """Per track: number, 0-based session index, file_lba, nsec, idx1 (sectors into its BIN), path."""
    out, s0 = [], disc.tracks[0].session
    for t in disc.tracks:
        idx1 = t.idx.get(1, 0)
        out.append({"num": t.num, "sess": t.session - s0, "flba": t.file_lba, "nsec": t.nsec, "idx1": idx1,
                    "path": t.path, "mode": t.mode})
    return out


def validate_cue(disc):
    """Refuses CUE sheets the core cannot play (one BIN per AUDIO track, INDEX 01 < 150, ...)."""
    tr = disc.tracks
    if not tr: raise SystemExit("no tracks")
    if tr[0].num != 1: raise SystemExit("first track is not track 1")
    paths = [t.path for t in tr]
    if len(set(paths)) != len(paths): raise SystemExit("one BIN per TRACK required")
    for i, t in enumerate(tr):
        if t.mode != "AUDIO": raise SystemExit("track %d mode %s (AUDIO only)" % (t.num, t.mode))
        if 1 not in t.idx: raise SystemExit("track %d has no INDEX 01" % t.num)
        if i and t.num != tr[i - 1].num + 1: raise SystemExit("track numbers not consecutive")
        if i and t.session < tr[i - 1].session: raise SystemExit("sessions out of order")
        if t.idx[1] >= t.nsec or t.idx.get(0, t.idx[1]) > t.idx[1]: raise SystemExit("track %d: INDEX outside BIN" % t.num)
        if t.idx[1] >= 150: raise SystemExit("track %d: INDEX 01 >= 150 sectors into its file (Butch gap)" % t.num)
    end = max(t.file_lba + t.nsec for t in tr)
    if end * SECTOR >= 1 << 30: raise SystemExit("disc larger than Butch's 30-bit address")


def toc_words(trk):
    """Butch TOC word (t, k) for every track and k = 0..7, as (toc_addr, data)."""
    out = []
    for t in trk:
        start, pregap, end = t["flba"] + t["idx1"] + 150, t["flba"] + 150, t["flba"] + t["nsec"] + 150
        m_start, m_len, m_gap, m_end = (frames_to_msf(start), frames_to_msf(end - pregap),
                                        frames_to_msf(start - pregap), frames_to_msf(end))
        base = (t["flba"] * SECTOR) & 0x3FFFFFFF
        w = [m_start >> 8, ((m_start & 0xFF) << 8) | (m_len >> 16), m_len & 0xFFFF, m_gap & 0xFFFF,
             ((t["sess"] & 0x7F) << 9) | ((base >> 24) & 0x3F), (base >> 8) & 0xFFFF,
             (((base >> 4) & 0xF) << 12) | (m_end >> 16), m_end & 0xFFFF]
        for k in range(8):
            out.append((((t["num"] & 0x7F) << 3) | k, w[k] & 0xFFFF))
    return out


def extents(trk):
    """Contiguous sorted extents over [0, end): payload for each BIN, not-observed for gaps."""
    ext, pos, fb = [], 0, 0
    for t in trk:
        a = t["flba"] * SECTOR
        if a > pos: ext.append((pos, a, 0, 0))
        ext.append((a, a + t["nsec"] * SECTOR, fb, 1))
        pos, fb = a + t["nsec"] * SECTOR, fb + t["nsec"] * SECTOR
    return ext, pos


def build(cue, out, gap):
    if os.path.exists(out) or os.path.exists(out + ".manifest.txt"):
        raise SystemExit("refusing to overwrite %s" % out)
    disc = ref.Disc(cue, gap)
    validate_cue(disc)
    trk = tracks_of(disc)
    toc = toc_words(trk)
    ext, disc_end = extents(trk)
    core = b"".join(struct.pack(">I", (a << 16) | d) for a, d in toc)
    core += b"".join(struct.pack(">4I", *e) for e in ext)
    toc_off, ext_off = 512, 512 + 4 * len(toc)
    core_end = 512 + len(core)
    payload_off = (core_end + PAYLOAD_ALIGN - 1) // PAYLOAD_ALIGN * PAYLOAD_ALIGN
    payload_len = sum(t["nsec"] for t in trk) * SECTOR
    h = {"magic": MAGIC, "version": VERSION, "stride": SECTOR, "session_gap": gap, "n_tracks": len(trk),
         "n_sessions": len({t["sess"] for t in trk}), "toc_off": toc_off, "toc_n": len(toc), "ext_off": ext_off,
         "ext_n": len(ext), "core_crc32": zlib.crc32(core), "payload_off": payload_off, "payload_len": payload_len,
         "disc_bytes": disc_end, "first_track": trk[0]["num"], "last_track": trk[-1]["num"], "hdr_crc32": 0}
    hb = bytearray(512)
    struct.pack_into(">%dI" % len(HDR), hb, 0, *[h[k] for k in HDR])
    struct.pack_into(">I", hb, 4 * HDR.index("hdr_crc32"), zlib.crc32(bytes(hb)))
    sha = hashlib.sha256()
    with open(out, "xb") as f:
        f.write(hb); sha.update(hb)
        f.write(core); sha.update(core)
        pad = bytes(payload_off - core_end); f.write(pad); sha.update(pad)
        for t in trk:
            with open(t["path"], "rb") as b:
                while True:
                    blk = b.read(1 << 22)
                    if not blk: break
                    f.write(blk); sha.update(blk)
    size = os.path.getsize(out)
    with open(out + ".manifest.txt", "x") as m:
        m.write("jcd_image.py build (format version %d)\n" % VERSION)
        m.write("cue %s\n" % os.path.basename(cue))
        for t in trk:
            m.write("track %d session %d file_lba %d nsec %d idx1 %d bin %s\n" %
                    (t["num"], t["sess"], t["flba"], t["nsec"], t["idx1"], os.path.basename(t["path"])))
        for k in HDR:
            m.write("hdr %-12s %d (0x%X)\n" % (k, h[k] if k != "hdr_crc32" else struct.unpack_from(">I", hb, 4 * HDR.index(k))[0],
                                              h[k] if k != "hdr_crc32" else struct.unpack_from(">I", hb, 4 * HDR.index(k))[0]))
        m.write("image_bytes %d\nimage_sha256 %s\n" % (size, sha.hexdigest()))
    print("built %s: %d bytes, sha256 %s, %d tracks, %d TOC words, %d extents, payload at 0x%X"
          % (out, size, sha.hexdigest(), len(trk), len(toc), len(ext), payload_off))


def read_header(f):
    hb = f.read(512)
    v = struct.unpack_from(">%dI" % len(HDR), hb, 0)
    h = dict(zip(HDR, v))
    z = bytearray(hb); struct.pack_into(">I", z, 4 * HDR.index("hdr_crc32"), 0)
    return h, zlib.crc32(bytes(z)) == h["hdr_crc32"]


class Image:
    """What the RTL will do, in Python: header -> core section -> extent walk -> payload bytes."""
    def __init__(self, path):
        self.f = open(path, "rb")
        self.h, self.hdr_ok = read_header(self.f)
        h = self.h
        self.f.seek(h["toc_off"]); core = self.f.read(4 * h["toc_n"] + 16 * h["ext_n"])
        self.core_ok = zlib.crc32(core) == h["core_crc32"]
        self.toc = [((w >> 16) & 0x3FF, w & 0xFFFF) for w in struct.unpack_from(">%dI" % h["toc_n"], core, 0)]
        raw = struct.unpack_from(">%dI" % (4 * h["ext_n"]), core, 4 * h["toc_n"])
        self.ext = [tuple(raw[4 * i: 4 * i + 4]) for i in range(h["ext_n"])]

    def read(self, off, n):
        out = bytearray(n)
        for a, b, fb, kind in self.ext:
            lo, hi = max(off, a), min(off + n, b)
            if lo < hi and kind == 1:
                self.f.seek(self.h["payload_off"] + fb + (lo - a))
                out[lo - off: hi - off] = self.f.read(hi - lo)
        return bytes(out)


def check(cue, path, gap):
    fails = []

    def chk(c, what):
        print(("  PASS  " if c else "  FAIL  ") + what)
        if not c: fails.append(what)
    disc = ref.Disc(cue, gap)
    trk = tracks_of(disc)
    im = Image(path)
    h = im.h
    chk(h["magic"] == MAGIC and h["version"] == VERSION and im.hdr_ok, "header magic, version and CRC-32")
    chk(im.core_ok, "core section CRC-32")
    chk(h["stride"] == SECTOR and h["session_gap"] == gap, "stride 2,352 and session gap %d" % gap)
    chk(h["payload_off"] % PAYLOAD_ALIGN == 0 and h["payload_off"] >= h["ext_off"] + 16 * h["ext_n"],
        "payload plane 64 KiB aligned, after the core section (P1)")
    chk(os.path.getsize(path) == h["payload_off"] + h["payload_len"], "file size = payload offset + payload length")
    chk(im.toc == toc_words(trk), "TOC records equal the toc_word() port for every track and k (8 per track)")
    pos, ok_ext = 0, True
    for a, b, fb, kind in im.ext:
        ok_ext &= a == pos and b > a and a % 8 == 0 and b % 8 == 0 and fb % 8 == 0 and kind in (0, 1)
        pos = b
    chk(ok_ext and pos == h["disc_bytes"], "extents contiguous from 0, sorted, 8-byte aligned (P6), end = disc_bytes")
    chk(sum(b - a for a, b, fb, k in im.ext if k == 1) == h["payload_len"], "payload extents cover the payload plane exactly")
    # full byte compare against the authenticated model, 1 MiB steps, plus 64 KiB beyond the end (zeros both)
    end, step, bad, first_bad = h["disc_bytes"] + 65536, 1 << 20, 0, None
    for off in range(0, end, step):
        n = min(step, end - off)
        x, y = im.read(off, n), disc.read(off, n)
        if x != y:
            bad += 1
            if first_bad is None: first_bad = off
    chk(bad == 0, "every byte of [0, disc_bytes + 64 KiB) equals cue_disc Disc.read (%d MiB compared; first bad %s)"
        % ((end + step - 1) // step, first_bad))
    # sector-granular spot checks at every track boundary and inside the session gap (line-sized reads)
    spots = []
    for t in trk:
        for s in (t["flba"] - 1, t["flba"], t["flba"] + t["idx1"], t["flba"] + t["nsec"] - 1, t["flba"] + t["nsec"]):
            if s >= 0: spots.append(s * SECTOR)
    sp_ok = all(im.read(o + d, 8) == disc.read(o + d, 8) for o in spots for d in (0, 8, SECTOR - 8))
    chk(sp_ok, "8-byte lines at %d track-boundary sectors match (start, +8, last line of the sector)" % len(spots))
    print("RESULT", "PASS" if not fails else "FAIL (%d)" % len(fails))
    return 0 if not fails else 1


def main(a):
    gap = 11400
    if "--gap" in a:
        i = a.index("--gap"); gap = int(a[i + 1]); del a[i:i + 2]
    if len(a) == 3 and a[0] == "build": return build(a[1], a[2], gap)
    if len(a) == 3 and a[0] == "check": return check(a[1], a[2], gap)
    if len(a) == 2 and a[0] == "toc":
        for ad, d in Image(a[1]).toc: print("%03X %04X" % (ad, d))
        return 0
    print(__doc__); return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]) or 0)
