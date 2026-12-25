#!/usr/bin/env python3
"""Write jagcd_nocart.bin: the 512 KiB cartridge-window image the unified core loads for CD games when no Memory
Track ROM is present. It contains no third-party data. The CD BIOS checks the cartridge port before booting a disc;
this image fails that check by construction, so a cartridge left in memory by an earlier cartridge session can never
be booted instead of the disc.
  0x000      FF    negative block count
  0x001-041  10x65 first block, rejected by the CD BIOS's cartridge signature check
  0x400-403  04x4  ROMCONFIG -> MEMCON1 $1865 (the CD BIOS's own value)
  everything else 00
    make_nocart.py <out>     (sha256 5ae0765cb1f4fbc3fb6094e97323c2a67d0e21bdfb42082ce4e56328e81b9d4b)
"""
import sys
b = bytearray(0x80000)
b[0] = 0xFF
b[1:0x42] = b"\x10" * 65
b[0x400:0x404] = b"\x04" * 4
open(sys.argv[1], "xb").write(bytes(b))
