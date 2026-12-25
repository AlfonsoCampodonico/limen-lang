"""What the RP2350's RISC-V processor has and the Unicorn emulator's has not, for
pico.py: traps, the clock, Xh3irq's interrupts, and the instructions of Zba,
Zbb and Zbs."""

import struct
import sys

from unicorn import *
from unicorn.riscv_const import *

X, PC = UC_RISCV_REG_X0, UC_RISCV_REG_PC
MSTATUS, MIE, MTVEC, MEPC, MCAUSE = UC_RISCV_REG_MSTATUS, UC_RISCV_REG_MIE, UC_RISCV_REG_MTVEC, UC_RISCV_REG_MEPC, UC_RISCV_REG_MCAUSE
M32 = 0xFFFFFFFF
FORCE, ENABLE, NEXT = 0xBE2, 0xBE0, 0xBE4


def add_to(cpu):
    csrs, arrays, calls = {}, {ENABLE: set(), FORCE: set()}, []
    clock = {"on": 0, "now": 0, "then": 1 << 64}

    def x(n):
        return cpu.reg_read(X + n) & M32 if n else 0

    def trap(at, cause):
        was = cpu.reg_read(MSTATUS)
        cpu.reg_write(MSTATUS, was & ~0x88 | (was & 8) << 4 | 0x1800)
        cpu.reg_write(MEPC, at)
        cpu.reg_write(MCAUSE, cause)
        cpu.reg_write(PC, cpu.reg_read(MTVEC))

    def csr(n, how, v):
        """One this processor alone has, or of the memory protection: what it was."""
        if n in arrays:
            bits = {(v & 31) * 16 + k for k in range(16) if v >> (16 + k) & 1}
            arrays[n] = arrays[n] | bits if how == 2 else arrays[n] - bits
            return 0
        if n == NEXT:
            came = sorted(arrays[ENABLE] & arrays[FORCE])
            arrays[FORCE] -= set(came[:1])
            return came[0] << 2 if came else 1 << 31
        was = csrs.get(n, 0)
        csrs[n] = (v, was | v, was & ~v)[how - 1] & M32
        return was

    def more(op, a, b):
        """a and b (a register, or the bits where one would be) under `op`:
        the function's 7 bits, and its 3; None for an instruction Unicorn has."""
        n = b & 31
        signed = lambda v: v - (v >> 31 << 32)
        return {
            (0x10, 2): lambda: (a << 1) + b,
            (0x10, 4): lambda: (a << 2) + b,
            (0x10, 6): lambda: (a << 3) + b,
            (0x20, 7): lambda: a & ~b,
            (0x20, 6): lambda: a | ~b,
            (0x20, 4): lambda: ~(a ^ b),
            (0x05, 4): lambda: a if signed(a) < signed(b) else b,
            (0x05, 5): lambda: min(a, b),
            (0x05, 6): lambda: b if signed(a) < signed(b) else a,
            (0x05, 7): lambda: max(a, b),
            (0x04, 4): lambda: a & 0xFFFF,
            (0x30, 1): lambda: a << n | a >> (32 - n),
            (0x30, 5): lambda: a >> n | a << (32 - n),
            (0x24, 1): lambda: a & ~(1 << n),
            (0x24, 5): lambda: a >> n & 1,
            (0x34, 1): lambda: a ^ 1 << n,
            (0x14, 1): lambda: a | 1 << n,
        }.get(op)

    def alone(op, a, n):
        """The ones of a register alone, which have a number in n."""
        if op == (0x30, 1):
            return {
                0: lambda: 32 - a.bit_length(),
                1: lambda: (a & -a).bit_length() - 1 if a else 32,
                2: lambda: bin(a).count("1"),
                4: lambda: (a & 0xFF) - ((a & 0x80) << 1),
                5: lambda: (a & 0xFFFF) - ((a & 0x8000) << 1),
            }.get(n)
        if op == (0x14, 5) and n == 7:
            return lambda: sum(0xFF << k for k in (0, 8, 16, 24) if a >> k & 0xFF)
        if op == (0x34, 5) and n == 24:
            return lambda: int.from_bytes(a.to_bytes(4, "little"), "big")

    def step(_, at, size, __):
        if arrays[ENABLE] & arrays[FORCE] and cpu.reg_read(MSTATUS) & 8 and cpu.reg_read(MIE) & 1 << 11:
            return trap(at, 1 << 31 | 11)
        if size == 2:
            return
        i = struct.unpack("<I", cpu.mem_read(at, 4))[0]
        op, rd, f3, rs1, rs2, f7 = i & 0x7F, i >> 7 & 31, i >> 12 & 7, i >> 15 & 31, i >> 20 & 31, i >> 25
        result = None
        if i == 0x73:  # ecall
            calls.append(x(17))
            return trap(at, 11)
        if i == 0x10500073:  # wfi
            if calls and calls[-1] in (93, 94):  # exit, exit_group
                return cpu.emu_stop()
            if not cpu.reg_read(MIE) & 0x80:
                sys.exit("a wfi that nothing ends, at %#x" % at)
            clock["now"] = max(clock["now"], clock["then"])
        elif op == 0x73 and f3 and (0x3A0 <= i >> 20 < 0x3F0 or 0xBC0 <= i >> 20 < 0xC00):
            v = rs1 if f3 & 4 else x(rs1)
            result = csr(i >> 20, 2 if f3 & 3 != 1 and rs1 == 0 else f3 & 3, v)
        elif op in (0x33, 0x13):
            f = (op == 0x13 and alone((f7, f3), x(rs1), rs2)) or (more((f7, f3), x(rs1), x(rs2) if op == 0x33 else rs2) if op == 0x33 or f3 in (1, 5) else None)
            if not f:
                return
            result = f()
        else:
            return
        if result is not None and rd:
            cpu.reg_write(X + rd, result & M32)
        cpu.reg_write(PC, at + 4)

    def sio(_, offset, size, __):
        if offset not in (0x1B0, 0x1B4):
            return 0
        clock["now"] += 15 * clock["on"]
        return clock["now"] >> (32 if offset == 0x1B4 else 0) & M32

    def sio_write(_, offset, size, v, __):
        for at, name in ((0x1B0, "now"), (0x1B8, "then")):
            if offset == at:
                clock[name] = clock[name] >> 32 << 32 | v
            if offset == at + 4:
                clock[name] = clock[name] & M32 | v << 32
        if offset == 0x1A4:
            assert v in (0, 3), "MTIME_CTRL"
            clock["on"] = v & 1

    cpu.mmio_map(0xD0000000, 0x1000, sio, None, sio_write, None)
    cpu.hook_add(UC_HOOK_CODE, step)
    cpu.hook_add(UC_HOOK_INTR, lambda _, number, __: sys.exit("exception %d at %#x" % (number, cpu.reg_read(PC))))
