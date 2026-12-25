"""Plays a Raspberry Pi Pico or Pico 2, for `limen build`'s UF2 file: the
processor is the Unicorn emulator's (apt install python3-unicorn), and of the
chip there is just enough to notice a start-up done in the wrong order.

    pico.py PROGRAM.uf2 PROGRAM.elf rp2040|rp2350|rp2350-riscv [WHAT IS TYPED]

prints what the serial port sends, and then the clock and the baud rate."""

import struct
import subprocess
import sys

from unicorn import *
from unicorn.arm_const import *
from unicorn.riscv_const import *

uf2, elf, name = sys.argv[1:4]
typed = bytearray((sys.argv[4] + "\n").encode() if len(sys.argv) > 4 else b"")
old, riscv = name == "rp2040", name == "rp2350-riscv"
FLASH, RAM = 0x10000000, 0x20000000

# where the two chips differ
RESETS, CLOCKS, XOSC, PLL, UART, PINS, PADS = (
    (0x4000C000, 0x40008000, 0x40024000, 0x40028000, 0x40034000, 0x40014000, 0x4001C000)
    if old
    else (0x40020000, 0x40010000, 0x40048000, 0x40050000, 0x40070000, 0x40028000, 0x40038000)
)
RANDOM = 0x40060000 if old else 0x400F0000
in_reset = {PINS: 5, PADS: 8, UART: 22, PLL: 12} if old else {PINS: 6, PADS: 9, UART: 26, PLL: 14, RANDOM: 25}
family, all_resets, pad, off_bits, ram_size = (
    (0xE48BFF56, 0x01FFFFFF, 0x56, 0x80, 264 << 10) if old else (0xE48BFF5A if riscv else 0xE48BFF59, 0x1FFFFFFF, 0x116, 0x180, 520 << 10)
)

# ---- the file, in flash ----
data = open(uf2, "rb").read()
flash = bytearray(b"\xff" * (4 << 20))
for i in range(0, len(data), 512):
    head = struct.unpack("<8I", data[i : i + 32])
    assert head[:3] + head[4:] == (0x0A324655, 0x9E5D5157, 0x2000, 256, i // 512, len(data) // 512, family), "UF2"
    at = head[3] - FLASH
    flash[at : at + 256] = data[i + 32 : i + 288]

if riscv:
    cpu = Uc(UC_ARCH_RISCV, UC_MODE_RISCV32)
else:
    cpu = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
    cpu.ctl_set_cpu_model(UC_CPU_ARM_CORTEX_M0 if old else UC_CPU_ARM_CORTEX_M33)
    cpu.mem_map(0xE000E000, 0x1000)
cpu.mem_map(RAM, ram_size)


def flash_reads():
    cpu.mem_map(FLASH, len(flash), UC_PROT_READ | UC_PROT_EXEC)
    cpu.mem_write(FLASH, bytes(flash))


# ---- the devices ----
regs = {RESETS: all_resets, PLL + 4: 0x2D, PADS + 4: pad, PADS + 8: pad}
sent = bytearray()
seed = 1


def reg(at, unset=0):
    return regs.get(at, unset)


def pll_runs():
    return not reg(PLL + 4) & 0x21 and reg(PLL + 8) != 0


def value(at):
    global seed
    if at == RESETS + 8:
        return ~reg(RESETS) & all_resets
    if at == XOSC + 4:
        return 1 << 31 if reg(XOSC) >> 12 == 0xFAB else 0
    if at == CLOCKS + 0x38:
        return 1 << (reg(CLOCKS + 0x30) & 3)
    if at == CLOCKS + 0x44:
        return 1 << (reg(CLOCKS + 0x3C) & 1)
    if at == PLL:
        return reg(at, 1) | (1 << 31 if pll_runs() else 0)
    if at == UART + 0x18:
        return 0x80 | (0 if typed else 0x10)
    if at == UART:
        return typed.pop(0) if typed else 0
    if not old and at in (RANDOM + 0x104, RANDOM + 0x110):
        return reg(RANDOM + 0x12C)
    if at == RANDOM + 0x1C if old else RANDOM + 0x114 <= at <= RANDOM + 0x128:
        seed = seed * 1103515245 + 12345 & 0xFFFFFFFF
        return seed >> 16 & 1 if old else seed
    return reg(at)


def usable(at):
    bit = in_reset.get(at & ~0xFFF)
    if bit is not None and reg(RESETS) >> bit & 1:
        sys.exit("used while in reset: %#x" % at)


def read(_, offset, size, base):
    at = base + offset & ~0x3000
    usable(at)
    return value(at)


def write(_, offset, size, v, base):
    at = base + offset
    how = at >> 12 & 3
    at &= ~0x3000
    usable(at)
    was = reg(at)
    regs[at] = (v, was ^ v, was | v, was & ~v)[how] & 0xFFFFFFFF
    if at == CLOCKS + 0x3C and regs[at] & 1 and not pll_runs():
        sys.exit("the clock of a PLL that is not running")
    if at == UART:
        on = reg(UART + 0x30) & 0x101 == 0x101 and reg(CLOCKS + 0x48) & 0x800
        if not on or reg(PINS + 4) != 2 or reg(PADS + 4) & off_bits:
            sys.exit("a byte sent before the UART reaches its pin")
        sent.append(v & 255)


for base in (RESETS, CLOCKS, XOSC, PLL, UART, PINS, PADS, RANDOM):
    cpu.mmio_map(base, 0x4000, read, base, write, base)

# ---- exceptions, which Unicorn leaves to us: `svc`, and reading the thread
# pointer from a coprocessor that is not there, as the C library does ----


def symbols(path):
    b = open(path, "rb").read()
    (shoff,), (size, count) = struct.unpack("<I", b[32:36]), struct.unpack("<2H", b[46:50])
    parts = [struct.unpack("<10I", b[shoff + i * size :][:40]) for i in range(count)]
    found = {}
    for p in parts:
        if p[1] == 2:
            names = parts[p[6]][4]
            for at in range(p[4], p[4] + p[5], 16):
                n, v = struct.unpack("<2I", b[at : at + 8])
                found[b[names + n : b.index(0, names + n)].decode()] = v & ~1
    return found


names = symbols(elf)
R0, R1, R2, R3, R4, R7 = (UC_ARM_REG_R0 + i for i in (0, 1, 2, 3, 4, 7))
SP, LR, PC = UC_ARM_REG_SP, UC_ARM_REG_LR, UC_ARM_REG_PC
pushed = [R0, R1, R2, R3, UC_ARM_REG_R12, LR, PC, UC_ARM_REG_XPSR]
RETURN = RAM + 0x100000
cpu.mem_map(RETURN, 0x1000)
cpu.mem_write(RETURN, b"\x00\xbf\x00\xbf")
frames, calls, ticks, thread_pointer = [], [], 0, 0


def exception(_, number, __):
    global thread_pointer
    if number == 17:
        at = cpu.reg_read(PC)
        first, second = struct.unpack("<2H", cpu.mem_read(at, 4))
        if first == 0xEE1D and second & 0xFFF == 0xF70:
            cpu.reg_write(UC_ARM_REG_R0 + (second >> 12), thread_pointer)
            cpu.reg_write(PC, at + 4 | 1)
            return
    if number != 2:
        sys.exit("exception %d at %#x, after %r" % (number, cpu.reg_read(PC), bytes(sent)))
    at = cpu.reg_read(SP) - 32
    cpu.mem_write(at, struct.pack("<8I", *[cpu.reg_read(r) & 0xFFFFFFFF for r in pushed]))
    frames.append(at)
    calls.append(cpu.reg_read(R7))
    if calls[-1] == 0xF0005:
        thread_pointer = cpu.reg_read(R0)
    to = [(R2, cpu.reg_read(R4)), (R0, at), (R1, calls[-1]), (SP, at - 64 & ~7), (LR, RETURN | 1), (PC, names["w_svc_call"] | 1)]
    for r, v in to:
        cpu.reg_write(r, v)


def step(_, at, size, __):
    global ticks
    if at == RETURN:
        frame = frames.pop()
        kept = list(struct.unpack("<8I", cpu.mem_read(frame, 32)))
        kept[0] = cpu.reg_read(R0)
        cpu.reg_write(SP, frame + 32)
        for r, v in zip(pushed[:6], kept):
            cpu.reg_write(r, v)
        cpu.reg_write(PC, kept[6] | 1)
    elif size == 2 and cpu.mem_read(at, 2) == b"\x30\xbf":  # wfi: SysTick is next
        if calls and calls[-1] in (1, 248):  # exit, exit_group
            cpu.emu_stop()
        ticks += 1
        cpu.reg_write(PC, at + 2 | 1)
        cpu.mem_write(names["ticks_lo"], struct.pack("<I", ticks))


if riscv:
    import hazard3

    hazard3.add_to(cpu)
else:
    cpu.hook_add(UC_HOOK_INTR, exception)
    cpu.hook_add(UC_HOOK_CODE, step)

# ---- the chip's own start-up code ----
if old:
    # the first 256 bytes, checked and run in RAM; they turn the flash on
    crc = 0xFFFFFFFF
    for byte in flash[:252]:
        crc ^= byte << 24
        for _ in range(8):
            crc = (crc << 1 ^ (0x04C11DB7 if crc >> 31 else 0)) & 0xFFFFFFFF
    assert crc == struct.unpack("<I", flash[252:256])[0], "the CRC of boot2"
    ssi = {8: 1}

    def ssi_write(_, offset, size, v, __):
        if offset != 8 and ssi[8]:
            sys.exit("XIP_SSI changed while it is on")
        ssi[offset] = v
        if offset == 8 and v:
            assert ssi == {8: 1, 0x14: 4, 0: 0x1F0300, 4: 0, 0xF4: 0x03000218}, ssi
            flash_reads()

    cpu.mmio_map(0x18000000, 0x1000, lambda _, offset, size, __: ssi.get(offset, 0), None, ssi_write, None)
    entry = RAM + ram_size - 256
    cpu.mem_write(entry, bytes(flash[:256]))
    cpu.reg_write(SP, entry)
    cpu.reg_write(LR, 0)
else:
    assert struct.pack("<5I", 0xFFFFDED3, 0x11010142 if riscv else 0x10210142, 0x1FF, 0, 0xAB123579) in flash[:4096], "the image definition"
    flash_reads()
    if riscv:
        entry = FLASH
    else:
        stack, entry = struct.unpack("<2I", flash[:8])
        cpu.reg_write(SP, stack)
try:
    cpu.emu_start(entry if riscv else entry | 1, 0, count=100_000_000)
except UcError as e:
    print("stopped at %#x: %s" % (cpu.reg_read(UC_RISCV_REG_PC if riscv else PC), e))
dividers = reg(PLL + 0xC)
hz = 12e6 * reg(PLL + 8) / (dividers >> 16 & 7) / (dividers >> 12 & 7)
print(sent.decode().replace("\r", ""), end="")
print("%.0f MHz, %.1f thousand baud" % (hz / 1e6, hz / 16 / (reg(UART + 0x24) + reg(UART + 0x28) / 64) / 1e3))
