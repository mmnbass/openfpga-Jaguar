#!/usr/bin/env python3
"""CUE/BIN disc address model used by jcd_image.py.

Reads a Redump-style CUE sheet and lays its track files on one absolute sector timeline, the way the Jaguar CD
controller addresses the disc: sector 0 = track 1 INDEX 01; each BIN follows the previous one, with a fixed
inter-session gap (default 11,400 sectors = 6,750 lead-out + 4,500 lead-in + 150 pregap) at each session change.
Areas no BIN covers read as zeros. Standard library only; reads the CUE/BINs and writes nothing.
"""
import os, re

SECTOR = 2352

def msf_to_lba(m, s, f): return (m * 60 + s) * 75 + f
def lba_to_msf(n): return (n // 4500, (n // 75) % 60, n % 75)

class Track:
    def __init__(s, num, session): s.num, s.session, s.idx, s.path, s.flags, s.mode = num, session, {}, None, "", ""

class Disc:
    """Absolute sector timeline. Sector 0 = start of track 1 index 1 (time 00:02:00).
    session_gap is the swappable inter-session rule: sectors between the last dumped sector of a
    session + 1 and the first dumped sector of the next. 11,400 = 6,750 lead-out + 4,500 lead-in
    + 150 pregap (the usual second-session figure); Redump's ranges for this disc give 11,400."""
    def __init__(self, cue, session_gap=11400):
        base = os.path.dirname(os.path.abspath(cue))
        self.tracks, self.files = [], []
        session, cur, path = 0, None, None
        for line in open(cue, "r", encoding="utf-8", errors="replace"):
            t = line.strip()
            m = re.match(r"REM SESSION (\d+)", t)
            if m: session = int(m.group(1)); continue
            m = re.match(r'FILE "(.*)" (\w+)', t)
            if m: path = os.path.join(base, m.group(1)); continue
            m = re.match(r"TRACK (\d+) (\S+)", t)
            if m:
                cur = Track(int(m.group(1)), session or 1); cur.mode = m.group(2); cur.path = path
                self.tracks.append(cur); continue
            m = re.match(r"FLAGS (.*)", t)
            if m and cur: cur.flags = m.group(1); continue
            m = re.match(r"INDEX (\d+) (\d+):(\d+):(\d+)", t)
            if m and cur: cur.idx[int(m.group(1))] = msf_to_lba(*map(int, m.groups()[1:]))
        pos, prev_sess = 0, None
        self.sessions = {}
        for t in self.tracks:
            size = os.path.getsize(t.path)
            assert size % SECTOR == 0, "track file is not a whole number of 2,352-byte sectors"
            if prev_sess is not None and t.session != prev_sess:
                pos += session_gap
            t.file_lba, t.nsec = pos, size // SECTOR
            t.start = pos + t.idx.get(1, 0)                   # INDEX 01
            t.start0 = pos + t.idx.get(0, t.idx.get(1, 0))    # INDEX 00 if stored, else INDEX 01
            pos += t.nsec
            s = self.sessions.setdefault(t.session, {"first": t.num, "lba0": t.file_lba})
            s["last"], s["end"] = t.num, pos                  # end = last dumped sector + 1
            prev_sess = t.session
            self.files.append((t.file_lba * SECTOR, pos * SECTOR, t.path))
        self._fh = {}
        self.unmapped_reads = 0

    def read(self, off, n):
        """n bytes at absolute byte offset off (sector*2352). Unmapped areas read as zeros."""
        out = bytearray(n)
        got = 0
        for lo, hi, path in self.files:
            a, b = max(off, lo), min(off + n, hi)
            if a < b:
                fh = self._fh.get(path) or self._fh.setdefault(path, open(path, "rb"))
                fh.seek(a - lo); out[a - off:b - off] = fh.read(b - a); got += b - a
        self.unmapped_reads += n - got
        return bytes(out)

    def mapped(self, off, n):
        return any(lo <= off and off + n <= hi for lo, hi, _ in self.files)

    def locate(self, off):
        for t in self.tracks:
            if t.file_lba * SECTOR <= off < (t.file_lba + t.nsec) * SECTOR:
                rel = off - t.file_lba * SECTOR
                return "track %02d file byte %d (file sector %d + %d; %+d bytes from INDEX 01)" % (
                    t.num, rel, rel // SECTOR, rel % SECTOR, off - t.start * SECTOR)
        return "outside the dump"

# ---------------------------------------------------------------- sample stream as Jerry longs
# A 'long' is what the DSP forms: (right << 16) | left  (readrsa.das:878-885, md5.das:589-596).
# Which two dump words form one long is a property of the hardware path, not of the source, so
# it is a parameter:  phase = byte offset (mod 4) in the dump where a long begins;
#                     order = 'hl' first dump word is the high half, 'lh' first word is the low half.
PAIRINGS = [(2, "hl"), (0, "lh"), (0, "hl"), (2, "lh")]
