"""Checks a UF2 file for the RP2350: every block, and what its flash holds."""
import struct
import sys

data = open(sys.argv[1], "rb").read()
assert len(data) % 512 == 0
flash = b""
for i in range(0, len(data), 512):
    start0, start1, flags, at, size, number, count, family = struct.unpack("<8I", data[i : i + 32])
    assert (start0, start1, struct.unpack("<I", data[i + 508 : i + 512])[0]) == (0x0A324655, 0x9E5D5157, 0x0AB16F30)
    assert (flags, family) == (0x2000, 0xE48BFF59)  # the block has a family: the RP2350's Arm cores
    assert (at, size, number, count) == (0x10000000 + i // 2, 256, i // 512, len(data) // 512)
    flash += data[i + 32 : i + 32 + size]
stack, start = struct.unpack("<2I", flash[:8])
assert stack == 0x20082000  # the end of its RAM
assert start & 1 and 0x10000000 < start < 0x10000000 + len(flash)
# the image definition, in the first 4 KB
assert struct.pack("<5I", 0xFFFFDED3, 0x10210142, 0x000001FF, 0, 0xAB123579) in flash[:4096]
print("ok")
