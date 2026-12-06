#!/usr/bin/env python3
"""Runs the guest helpers under an ARM emulator (unicorn) with a kernel-style stack and checks what they do:
lt-mkdirs by the system calls it makes, lt-unpack by the files it leaves in a small in-memory filesystem.

    pip install unicorn && python3 ios/guest-helper/test.py
"""
import base64
import re
import struct
import sys
import os

from unicorn import Uc, UC_ARCH_ARM, UC_MODE_ARM, UC_HOOK_INTR, UC_HOOK_CODE, UcError
from unicorn.arm_const import UC_ARM_REG_CPSR, UC_ARM_REG_R9, UC_ARM_REG_R11, UC_ARM_REG_LR, \
    UC_ARM_REG_SP, UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R12, \
    UC_ARM_REG_PC, UC_ARM_REG_R3

HERE = os.path.dirname(os.path.abspath(__file__))


def load(name):
    src = open(os.path.join(HERE, "..", "App", "Sources", name)).read()
    return base64.b64decode("".join(re.findall(r'"([A-Za-z0-9+/=]+)"', src.split("data = Data(")[1])))


blob = load("GuestHelperBinary.swift")
unpack_blob = load("GuestUnpackBinary.swift")


def unixthread_pc(image):
    """The entry point, found by walking the load commands rather than counting bytes to them: the static helpers
    gained a __LINKEDIT segment when they started carrying a code signature (iPhone OS 2 requires one), which moved
    LC_UNIXTHREAD along and silently invalidated a fixed offset."""
    ncmds = struct.unpack_from("<I", image, 16)[0]
    at = 28
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", image, at)
        if cmd == 0x5:                                  # LC_UNIXTHREAD: flavour, count, then r0-r12, sp, lr, pc
            return struct.unpack_from("<I", image, at + 16 + 15 * 4)[0]
        at += size
    raise AssertionError("no LC_UNIXTHREAD")


def run(args):
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    uc.mem_map(0x1000, 0x2000)   # __TEXT, and the __LINKEDIT holding the signature
    uc.mem_write(0x1000, blob)                      # __TEXT: fileoff 0 at vmaddr 0x1000
    entry = unixthread_pc(blob)
    stack, strings = 0x80000, 0x90000
    uc.mem_map(stack - 0x10000, 0x30000)              # the stack page and the argument strings above it
    ptrs, at = [], strings
    for a in args:
        uc.mem_write(at, a.encode() + b"\0")
        ptrs.append(at)
        at += len(a) + 1
    frame = struct.pack(f"<I{len(ptrs)}III", len(ptrs), *ptrs, 0, 0)   # argc, argv..., NULL, envp NULL
    uc.mem_write(stack, frame)
    uc.reg_write(UC_ARM_REG_SP, stack)
    calls = []

    def cstr(addr):
        out = b""
        while True:
            c = uc.mem_read(addr, 1)
            if c == b"\0":
                return out.decode()
            out += bytes(c)
            addr += 1

    def svc(uc, intno, _):
        n = uc.reg_read(UC_ARM_REG_R12)
        r0, r1, r2 = (uc.reg_read(r) for r in (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2))
        if n == 136:
            calls.append(("mkdir", cstr(r0), oct(r1)))
        elif n == 16:
            calls.append(("chown", cstr(r0), r1, r2))
        elif n == 1:
            calls.append(("exit", r0))
            uc.emu_stop()
        else:
            calls.append(("?", n))
            uc.emu_stop()
        uc.reg_write(UC_ARM_REG_R0, 0)

    uc.hook_add(UC_HOOK_INTR, svc)
    uc.emu_start(entry, 0x2000, count=10000)
    return calls


def check(args, want):
    got = run(args)
    ok = got == want
    print(("ok   " if ok else "FAIL ") + " ".join(args))
    if not ok:
        print("  got ", got, "\n  want", want)
    return ok


good = all([
    check(["/usr/local/bin/lt-mkdirs", "501", "501", "/var/mobile/Applications/X", "/var/mobile/Applications/X/A.app"],
          [("mkdir", "/var/mobile/Applications/X", "0o755"), ("chown", "/var/mobile/Applications/X", 501, 501),
           ("mkdir", "/var/mobile/Applications/X/A.app", "0o755"), ("chown", "/var/mobile/Applications/X/A.app", 501, 501),
           ("exit", 0)]),
    check(["/usr/local/bin/lt-mkdirs", "0", "80", "/Applications/B.app"],
          [("mkdir", "/Applications/B.app", "0o755"), ("chown", "/Applications/B.app", 0, 80), ("exit", 0)]),
    check(["/usr/local/bin/lt-mkdirs", "501"], [("exit", 0)]),
    check(["/usr/local/bin/lt-mkdirs"], [("exit", 0)]),
])


# ---- lt-unpack: a tiny kernel with an in-memory filesystem ----

def pack(items):
    """The archive GuestInstaller.Pack writes: ("dir", path, mode) and ("file", path, mode, bytes)."""
    out = b"LTPK1\0\0\0"
    for item in items:
        kind, path, mode = item[0], item[1], item[2]
        data = item[3] if kind == "file" else b""
        p = path.encode() + b"\0"
        p += b"\0" * (-len(p) % 4)
        out += struct.pack("<IIII", 1 if kind == "dir" else 2, mode, len(p), len(data)) + p
        out += data + b"\0" * (-len(data) % 4)
    return out + struct.pack("<IIII", 0, 0, 0, 0)


def run_unpack(args, archive, short_reads=False, fail_open=None):
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    uc.mem_map(0x1000, 0x2000)   # __TEXT, and the __LINKEDIT holding the signature
    uc.mem_write(0x1000, unpack_blob)
    entry = unixthread_pc(unpack_blob)
    stack, strings = 0x80000, 0x90000
    uc.mem_map(stack - 0x10000, 0x30000)
    ptrs, at = [], strings
    for a in args:
        uc.mem_write(at, a.encode() + b"\0")
        ptrs.append(at)
        at += len(a) + 1
    uc.mem_write(stack, struct.pack(f"<I{len(ptrs)}III", len(ptrs), *ptrs, 0, 0))
    uc.reg_write(UC_ARM_REG_SP, stack)
    fs = {args[3]: bytearray(archive)} if len(args) > 3 else {}
    dirs, modes, owners, fds, log = {}, {}, {}, {}, []
    state = {"next": 3, "exit": None, "synced": False}

    def cstr(addr):
        out = b""
        while True:
            c = bytes(uc.mem_read(addr, 1))
            if c == b"\0":
                return out.decode()
            out += c
            addr += 1

    def ret(value, error=False):
        uc.reg_write(UC_ARM_REG_R0, value)
        cpsr = uc.reg_read(UC_ARM_REG_CPSR)
        uc.reg_write(UC_ARM_REG_CPSR, cpsr | (1 << 29) if error else cpsr & ~(1 << 29))

    def svc(uc, intno, _):
        n = uc.reg_read(UC_ARM_REG_R12)
        r0, r1, r2 = (uc.reg_read(r) for r in (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2))
        if n == 5:                                   # open
            path = cstr(r0)
            if path == fail_open:
                return ret(13, True)
            if r1 & 1:                               # O_WRONLY | O_CREAT | O_TRUNC
                fs[path] = bytearray()
                modes[path] = r2
            elif path not in fs:
                return ret(2, True)
            fd = state["next"]
            state["next"] += 1
            fds[fd] = [path, 0]
            ret(fd)
        elif n == 3:                                 # read
            f = fds[r0]
            data = fs[f[0]][f[1]:f[1] + (min(r2, 5) if short_reads else r2)]
            f[1] += len(data)
            uc.mem_write(r1, bytes(data))
            ret(len(data))
        elif n == 4:                                 # write
            f = fds[r0]
            fs[f[0]] += bytes(uc.mem_read(r1, r2))
            ret(r2)
        elif n == 6:                                 # close
            fds.pop(r0, None)
            ret(0)
        elif n == 136:                               # mkdir
            dirs[cstr(r0)] = r1
            ret(0)
        elif n == 15:                                # chmod
            dirs[cstr(r0)] = r1
            ret(0)
        elif n == 16:                                # chown
            owners[cstr(r0)] = (r1, r2)
            ret(0)
        elif n == 124:                               # fchmod
            modes[fds[r0][0]] = r1
            ret(0)
        elif n == 123:                               # fchown
            owners[fds[r0][0]] = (r1, r2)
            ret(0)
        elif n == 10:                                # unlink
            fs.pop(cstr(r0), None)
            ret(0)
        elif n == 36:                                # sync
            state["synced"] = True
            ret(0)
        elif n == 1:                                 # exit
            state["exit"] = r0
            uc.emu_stop()
        else:
            log.append(("?", n))
            uc.emu_stop()

    uc.hook_add(UC_HOOK_INTR, svc)
    uc.emu_start(entry, 0x2000, count=5_000_000)
    return state, fs, dirs, modes, owners, log


def check_unpack(name, ok):
    print(("ok   " if ok else "FAIL ") + "lt-unpack: " + name)
    return ok


ARCH = "/tmp/lt-install.ltpk"
big = bytes((i * 7) & 0xFF for i in range(100_003))          # over three copy buffers, not a multiple of 4
items = [
    ("dir", "/var/mobile/Applications/U", 0o755),
    ("dir", "/var/mobile/Applications/U/Game.app", 0o755),
    ("file", "/var/mobile/Applications/U/Game.app/Game", 0o755, big),
    ("file", "/var/mobile/Applications/U/Game.app/Info.plist", 0o644, b"<plist/>"),
    ("file", "/var/mobile/Applications/U/Game.app/empty", 0o644, b""),
    ("dir", "/var/mobile/Applications/U/Game.app/en.lproj", 0o755),
    ("file", "/var/mobile/Applications/U/Game.app/en.lproj/a.strings", 0o644, b"abc"),
]
for short in (False, True):
    state, fs, dirs, modes, owners, log = run_unpack(["/usr/local/bin/lt-unpack", "501", "501", ARCH], pack(items),
                                                     short_reads=short)
    files_ok = all(fs.get(i[1]) == i[3] and modes.get(i[1]) == i[2] and owners.get(i[1]) == (501, 501)
                   for i in items if i[0] == "file")
    dirs_ok = all(dirs.get(i[1]) == i[2] and owners.get(i[1]) == (501, 501) for i in items if i[0] == "dir")
    good &= check_unpack("a bundle" + (" (short reads)" if short else ""),
                         state["exit"] == 0 and files_ok and dirs_ok and ARCH not in fs and state["synced"]
                         and not log)
state, fs, *_ = run_unpack(["/usr/local/bin/lt-unpack", "0", "0", ARCH], b"NOPE0000" + bytes(16))
good &= check_unpack("a bad magic is refused (2)", state["exit"] == 2)
state, fs, *_ = run_unpack(["/usr/local/bin/lt-unpack", "0", "0", ARCH], pack(items)[:200])
good &= check_unpack("a cut-off archive is refused (2)", state["exit"] == 2)
state, fs, *_ = run_unpack(["/usr/local/bin/lt-unpack", "0", "0", ARCH], pack(items),
                           fail_open="/var/mobile/Applications/U/Game.app/Info.plist")
good &= check_unpack("an unwritable file stops it (3)", state["exit"] == 3)
state, *_ = run_unpack(["/usr/local/bin/lt-unpack", "0"], b"")
good &= check_unpack("too few arguments (1)", state["exit"] == 1)
state, *_ = run_unpack(["/usr/local/bin/lt-unpack", "0", "0", "/missing"], b"")
good &= check_unpack("a missing archive (2)", state["exit"] == 2)

# --- lt-install: dyld's part played here, then libSystem, CoreFoundation and MobileInstallation faked ---------------
install_blob = load("GuestInstallBinary.swift")
notify_blob = load("GuestNotifyBinary.swift")

LC_SEGMENT_, LC_UNIXTHREAD_, LC_DYLD_INFO_ONLY_, LC_LOAD_DYLINKER_, LC_LOAD_DYLIB_ = 1, 5, 0x80000022, 0xE, 0xC
LC_SYMTAB_, LC_DYSYMTAB_ = 0x2, 0xB


def load_commands(blob):
    magic, cpu, sub, ftype, ncmds, size, flags = struct.unpack_from("<IiiIIII", blob, 0)
    assert magic == 0xFEEDFACE and cpu == 12 and ftype == 2, "not an armv6/7 executable"
    off, cmds = 28, []
    for _ in range(ncmds):
        cmd, csize = struct.unpack_from("<II", blob, off)
        cmds.append((cmd, blob[off:off + csize]))
        off += csize
    assert off == 28 + size, "sizeofcmds disagrees with the commands"
    return flags, cmds


def uleb_at(data, i):
    value = shift = 0
    while True:
        b = data[i]
        i += 1
        value |= (b & 0x7F) << shift
        shift += 7
        if not b & 0x80:
            return value, i


def binds(blob, segments):
    """What dyld binds: (address, library ordinal, symbol), read the classic way dyld reads it on these devices --
    the indirect symbol table over an S_NON_LAZY_SYMBOL_POINTERS section, through the symbol and string tables.

    This used to walk LC_DYLD_INFO_ONLY's compressed opcodes. 2.2.1 refused that format outright (`dyld: unknown
    required load command 0x80000022`), so the helpers are classic-linked now and this reads what they carry."""
    _, cmds = load_commands(blob)
    symtab = next(c for k, c in cmds if k == LC_SYMTAB_)
    dysymtab = next(c for k, c in cmds if k == LC_DYSYMTAB_)
    symoff, nsyms, stroff, strsize = struct.unpack_from("<4I", symtab, 8)
    fields = struct.unpack_from("<18I", dysymtab, 8)
    iundef, nundef, indirectoff, nindirect = fields[4], fields[5], fields[12], fields[13]
    assert (iundef, nundef) == (0, nsyms), "every symbol here is an undefined external"

    def name_of(index):
        strx, ntype, nsect, ndesc, nvalue = struct.unpack_from("<IBBhI", blob, symoff + 12 * index)
        assert ntype == 0x01 and nsect == 0 and nvalue == 0, f"symbol {index} is not an undefined external"
        end = blob.index(b"\0", stroff + strx)
        return blob[stroff + strx:end].decode(), ndesc >> 8

    # The one section dyld fills: its reserved1 is where its slots start in the indirect table.
    slots = None
    for kind, c in cmds:
        if kind != LC_SEGMENT_:
            continue
        count = struct.unpack_from("<I", c, 48)[0]
        for k in range(count):
            sect = 56 + k * 68
            addr, size, _, _, _, _, flags, reserved1, _ = struct.unpack_from("<9I", c, sect + 32)
            if flags & 0xFF == 0x6:                                   # S_NON_LAZY_SYMBOL_POINTERS
                assert slots is None, "one pointer section is enough"
                slots = (addr, size // 4, reserved1)
    assert slots, "no S_NON_LAZY_SYMBOL_POINTERS section: nothing would be bound"
    address, count, first = slots
    assert first + count <= nindirect, "the indirect table does not cover these slots"
    out = []
    for k in range(count):
        index = struct.unpack_from("<I", blob, indirectoff + 4 * (first + k))[0]
        symbol, ordinal = name_of(index)
        out.append((address + 4 * k, ordinal, symbol))
    return out


def run_install(args, mi_result=0, missing=(), path_file=None, call_back=False):
    flags, cmds = load_commands(install_blob)
    segments, entry, dylinker, dylibs = [], None, None, []
    for cmd, c in cmds:
        if cmd == LC_SEGMENT_:
            name = c[8:24].rstrip(b"\0").decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<IIII", c, 24)
            segments.append((vmaddr, vmsize, fileoff, filesize, name))
        elif cmd == LC_UNIXTHREAD_:
            entry = struct.unpack_from("<17I", c, 16)[15]
        elif cmd == LC_LOAD_DYLINKER_:
            dylinker = c[struct.unpack_from("<I", c, 8)[0]:].split(b"\0")[0].decode()
        elif cmd == LC_LOAD_DYLIB_:
            dylibs.append(c[struct.unpack_from("<I", c, 8)[0]:].split(b"\0")[0].decode())
    assert dylinker == "/usr/lib/dyld" and dylibs == ["/usr/lib/libSystem.B.dylib"] and flags & 4
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    for vmaddr, vmsize, fileoff, filesize, name in segments:
        if vmsize and name != "__PAGEZERO":
            uc.mem_map(vmaddr, vmsize)
            uc.mem_write(vmaddr, install_blob[fileoff:fileoff + filesize])

    # The fakes: each a `bx lr` at its own address, its effect done in a code hook.
    FAKES, STRUCTS = 0x00F00000, 0x00F10000
    uc.mem_map(FAKES, 0x20000)
    names = ["dlopen", "dlsym", "CFStringCreateWithCString", "CFDictionaryCreate", "MobileInstallationInstall",
             "CFShow"]
    at = {n: FAKES + 16 * i for i, n in enumerate(names)}
    for a in at.values():
        uc.mem_write(a, struct.pack("<I", 0xE12FFF1E))     # bx lr
    data_syms = {"kCFTypeDictionaryKeyCallBacks": STRUCTS, "kCFTypeDictionaryValueCallBacks": STRUCTS + 0x40}
    for addr, ordinal, symbol in binds(install_blob, segments):
        assert ordinal == 1, "every bind is from libSystem"
        uc.mem_write(addr, struct.pack("<I", at[symbol.lstrip("_")]))

    state = {"exit": None, "out": b"", "opened": [], "looked": [], "strings": {}, "dict": None, "install": None,
             "read_path_from": None, "became": [], "dup2": [], "shown": []}

    def cstr(addr):
        out = b""
        while True:
            c = uc.mem_read(addr, 1)
            if c == b"\0":
                return out.decode()
            out += c
            addr += 1

    def reg(r):
        return uc.reg_read(r)

    def fake(uc, address, size, _):
        r0, r1, r2, r3 = (reg(r) for r in (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3))
        sp = uc.reg_read(UC_ARM_REG_SP)
        name = next((n for n, a in at.items() if a == address), None)
        result = 0
        if name == "dlopen":
            path = cstr(r0)
            state["opened"].append((path, r1))
            result = {"/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation": 0x111,
                      "/System/Library/PrivateFrameworks/MobileInstallation.framework/MobileInstallation": 0x222
                      }.get(path, 0)
        elif name == "dlsym":
            sym = cstr(r1)
            state["looked"].append((r0, sym))
            if sym not in missing:
                result = data_syms.get(sym) or at.get(sym, 0)
        elif name == "CFStringCreateWithCString":
            assert r0 == 0 and r2 == 0x08000100, "CFStringCreateWithCString(NULL, s, UTF8)"
            result = 0x7000 + 8 * len(state["strings"])
            state["strings"][result] = cstr(r1)
        elif name == "CFDictionaryCreate":
            keys, values = struct.unpack("<I", uc.mem_read(r1, 4))[0], struct.unpack("<I", uc.mem_read(r2, 4))[0]
            kcb, vcb = struct.unpack("<II", uc.mem_read(sp, 8))
            state["dict"] = (r0, state["strings"].get(keys), state["strings"].get(values), r3, kcb, vcb, sp % 8)
            result = 0x9000
        elif name == "MobileInstallationInstall":
            state["install"] = (state["strings"].get(r0), r1, r2, state["strings"].get(r3), sp % 8)
            result = mi_result & 0xFFFFFFFF
        elif name == "CFShow":
            state["shown"].append(r0)
        uc.reg_write(UC_ARM_REG_R0, result)

    uc.hook_add(UC_HOOK_CODE, fake, begin=FAKES, end=FAKES + 0x1000)

    PATH_FILE = "/var/mobile/Media/PublicStaging/lt-install.path"
    fd = {"open": None, "at": 0}

    def ret(value, error=False):
        uc.reg_write(UC_ARM_REG_R0, value)
        cpsr = uc.reg_read(UC_ARM_REG_CPSR)
        uc.reg_write(UC_ARM_REG_CPSR, cpsr | (1 << 29) if error else cpsr & ~(1 << 29))

    def svc(uc, intno, _):
        num = uc.reg_read(UC_ARM_REG_R12)
        if num == 4:
            buf, n = reg(UC_ARM_REG_R1), reg(UC_ARM_REG_R2)
            state["out"] += bytes(uc.mem_read(buf, n))
            uc.reg_write(UC_ARM_REG_R0, n)
        elif num == 1:
            state["exit"] = reg(UC_ARM_REG_R0)
            uc.emu_stop()
        elif num == 5:                                    # open, for the path file only
            name = cstr(reg(UC_ARM_REG_R0))
            state["read_path_from"] = name
            assert name == PATH_FILE, f"lt-install opened {name}, not its path file"
            if path_file is None:
                return ret(2, True)                       # ENOENT, the way the kernel reports it
            fd["open"], fd["at"] = 7, 0
            return ret(7)
        elif num == 3:                                    # read
            assert reg(UC_ARM_REG_R0) == fd["open"], "lt-install read a file it had not opened"
            want = reg(UC_ARM_REG_R2)
            blob = path_file.encode() if isinstance(path_file, str) else path_file
            chunk = blob[fd["at"]:fd["at"] + want]
            uc.mem_write(reg(UC_ARM_REG_R1), chunk)
            fd["at"] += len(chunk)
            return ret(len(chunk))
        elif num == 6:                                    # close
            fd["open"] = None
            return ret(0)
        elif num in (23, 181):                            # setuid, setgid
            state["became"].append((num, reg(UC_ARM_REG_R0)))
            return ret(0)
        elif num == 90:                                   # dup2
            state["dup2"].append((reg(UC_ARM_REG_R0), reg(UC_ARM_REG_R1)))
            return ret(reg(UC_ARM_REG_R1))
        else:
            raise AssertionError(f"lt-install made system call {num}")

    uc.hook_add(UC_HOOK_INTR, svc)
    stack, strings = 0x80000, 0x90000
    uc.mem_map(stack - 0x10000, 0x30000)
    ptrs, at_s = [], strings
    for a in args:
        if a is None:                                     # a null argv entry, which dyld should never hand us
            ptrs.append(0)
            continue
        uc.mem_write(at_s, a.encode() + b"\0")
        ptrs.append(at_s)
        at_s += len(a) + 1
    frame = struct.pack(f"<I{len(ptrs)}II", len(ptrs), *ptrs, 0)
    sp = stack - 12                                       # a misaligned start: the code aligns it itself
    uc.mem_write(sp, frame)
    uc.reg_write(UC_ARM_REG_SP, sp)
    uc.emu_start(entry, 0, count=200_000)
    if call_back and state["install"] and state["install"][2]:
        STOP, STATUS = FAKES + 0x800, 0x00ABC000
        uc.reg_write(UC_ARM_REG_R0, STATUS)
        uc.reg_write(UC_ARM_REG_R1, 0)
        uc.reg_write(UC_ARM_REG_R11, 0x55555555)          # MobileInstallationInstall's frame, not ours
        uc.reg_write(UC_ARM_REG_LR, STOP)
        uc.emu_start(state["install"][2], STOP, count=50)
        state["callback_returned"] = uc.reg_read(UC_ARM_REG_PC) == STOP
    return state


def check_install(name, ok, state=None):
    print(("ok   " if ok else "FAIL ") + "lt-install: " + name)
    if not ok and state is not None:
        print("  ", {k: v for k, v in state.items() if k != "strings"})
    return ok


IPA = "/var/mobile/Media/LightTouch/install/Game.ipa"
st = run_install(["/usr/local/bin/lt-install", IPA])
good &= check_install(
    "installs through MobileInstallationInstall(path, {ApplicationType: User}, callback, path)",
    st["exit"] == 0 and st["out"] == b"lt-install: 0\n"
    and st["opened"] == [("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 2),
                         ("/System/Library/PrivateFrameworks/MobileInstallation.framework/MobileInstallation", 2)]
    and st["dict"] == (0, "ApplicationType", "User", 1, 0x00F10000, 0x00F10040, 0)
    and st["install"][0] == IPA and st["install"][1] == 0x9000 and st["install"][2] != 0
    and st["install"][3:] == (IPA, 0)
    and st["dup2"] == [(1, 2)], st)
st = run_install(["/usr/local/bin/lt-install", IPA], mi_result=-1, call_back=True)
good &= check_install("installd's callback prints its status dictionary with CFShow, even with r11 not ours",
                      st["shown"] == [0x00ABC000] and st.get("callback_returned") is True, st)
st = run_install(["/usr/local/bin/lt-install", IPA], missing=("CFShow",))
good &= check_install("without CFShow it installs exactly as before, with no callback",
                      st["exit"] == 0 and st["install"] is not None and st["install"][2] == 0, st)
st = run_install(["/usr/local/bin/lt-install", IPA], mi_result=-1)
good &= check_install("a refusal is reported with its code and exit 1",
                      st["exit"] == 1 and st["out"] == b"lt-install: -1\n"
                      and st["install"] is not None, st)
st = run_install(["/usr/local/bin/lt-install", IPA], mi_result=0xE8008015)
good &= check_install("a big error code prints in full",
                      st["exit"] == 1 and st["out"] == f"lt-install: {0xE8008015 - (1 << 32)}\n".encode(), st)
st = run_install(["/usr/local/bin/lt-install", IPA], mi_result=123456)
good &= check_install("a positive code prints in full",
                      st["exit"] == 1 and st["out"] == b"lt-install: 123456\n", st)
NOTE = b"argv did not arrive: read the path from its file instead\n"
# No argv and no file: -7, which is deliberately not -1. For five updates lt-install printed -1 for this and for
# installd's refusal both, and the app read every one as a refusal.
st = run_install(["/usr/local/bin/lt-install"])
good &= check_install("no path anywhere is -7, not -1, and installd is never called",
                      st["exit"] == 1 and st["out"] == NOTE + b"lt-install: -7\n"
                      and st["opened"] == [] and st["install"] is None, st)
st = run_install(["/usr/local/bin/lt-install", None])
good &= check_install("a null argv[1] falls back the same way",
                      st["exit"] == 1 and st["out"] == NOTE + b"lt-install: -7\n"
                      and st["install"] is None, st)
# No argv but the file is there: it installs anyway, and says which way it went.
st = run_install(["/usr/local/bin/lt-install"], path_file=IPA + "\n")
good &= check_install("with no argv it reads the path from the file and installs",
                      st["exit"] == 0 and st["out"] == NOTE + b"lt-install: 0\n"
                      and st["read_path_from"] == "/var/mobile/Media/PublicStaging/lt-install.path"
                      and st["install"] is not None and st["install"][0] == IPA, st)
st = run_install(["/usr/local/bin/lt-install"], path_file=IPA)
good &= check_install("the file needs no trailing newline",
                      st["exit"] == 0 and st["install"] is not None and st["install"][0] == IPA, st)
st = run_install(["/usr/local/bin/lt-install"], path_file="\n")
good &= check_install("a file holding only a newline is -7",
                      st["exit"] == 1 and st["out"] == NOTE + b"lt-install: -7\n"
                      and st["install"] is None, st)
st = run_install(["/usr/local/bin/lt-install"], path_file="x" * 4000)
good &= check_install("an absurdly long file is cut at the buffer, not run past it",
                      st["install"] is not None and st["install"][0] == "x" * 1020, st)
# And with argv present the file is never touched, so the working path is unchanged.
# The uid argument: setgid before setuid, both to the number given, and installd still gets the right path.
st = run_install(["/usr/local/bin/lt-install", IPA, "501"])
good &= check_install("argv[2] becomes that user first (setgid 501 then setuid 501)",
                      st["exit"] == 0 and st["became"] == [(181, 501), (23, 501)]
                      and st["install"] is not None and st["install"][0] == IPA, st)
st = run_install(["/usr/local/bin/lt-install", IPA, "0"])
good &= check_install("a uid of 0 stays root and drops nothing",
                      st["exit"] == 0 and st["became"] == [] and st["install"] is not None, st)
st = run_install(["/usr/local/bin/lt-install", IPA])
good &= check_install("no uid argument stays root, exactly as iOS 4 and 5 already accept",
                      st["exit"] == 0 and st["became"] == [], st)
st = run_install(["/usr/local/bin/lt-install", IPA, "mobile"])
good &= check_install("a uid that is not a number stays root rather than becoming 0 by accident",
                      st["exit"] == 0 and st["became"] == [], st)
st = run_install(["/usr/local/bin/lt-install", IPA], path_file="/wrong.ipa\n")
good &= check_install("argv wins over the file, which is not even opened",
                      st["exit"] == 0 and st["out"] == b"lt-install: 0\n"
                      and st["read_path_from"] is None and st["install"][0] == IPA, st)
st = run_install(["/usr/local/bin/lt-install", IPA], missing=("MobileInstallationInstall",))
good &= check_install("MobileInstallationInstall missing (-5)",
                      st["exit"] == 1 and st["out"] == b"lt-install: -5\n" and st["install"] is None, st)
st = run_install(["/usr/local/bin/lt-install", IPA], missing=("CFDictionaryCreate",))
good &= check_install("a CoreFoundation function missing (-4)",
                      st["exit"] == 1 and st["out"] == b"lt-install: -4\n", st)
def run_notify(args, missing=False, results=None):
    """lt-notify under the same emulator, with libSystem and notify_post faked."""
    flags, cmds = load_commands(notify_blob)
    segments, entry = [], None
    for cmd, c in cmds:
        if cmd == LC_SEGMENT_:
            name = c[8:24].rstrip(b"\0").decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<IIII", c, 24)
            segments.append((vmaddr, vmsize, fileoff, filesize, name))
        elif cmd == LC_UNIXTHREAD_:
            entry = struct.unpack_from("<17I", c, 16)[15]
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    for vmaddr, vmsize, fileoff, filesize, name in segments:
        if vmsize and name != "__PAGEZERO":
            uc.mem_map(vmaddr, vmsize)
            uc.mem_write(vmaddr, notify_blob[fileoff:fileoff + filesize])
    FAKES = 0x00F00000
    uc.mem_map(FAKES, 0x10000)
    at = {n: FAKES + 16 * i for i, n in enumerate(["dlopen", "dlsym", "notify_post"])}
    for a in at.values():
        uc.mem_write(a, struct.pack("<I", 0xE12FFF1E))     # bx lr
    for addr, ordinal, symbol in binds(notify_blob, segments):
        uc.mem_write(addr, struct.pack("<I", at[symbol.lstrip("_")]))

    state = {"exit": None, "out": b"", "err": b"", "posted": [], "opened": []}

    def cstr(addr):
        out = b""
        while True:
            ch = uc.mem_read(addr, 1)
            if ch == b"\0":
                return out.decode()
            out += ch
            addr += 1

    def fake(uc, address, size, _):
        if address == at["dlopen"]:
            state["opened"].append(cstr(uc.reg_read(UC_ARM_REG_R0)))
            uc.reg_write(UC_ARM_REG_R0, 0x1234)
        elif address == at["dlsym"]:
            name = cstr(uc.reg_read(UC_ARM_REG_R1))
            uc.reg_write(UC_ARM_REG_R0, 0 if missing else at.get(name, 0))
        elif address == at["notify_post"]:
            name = cstr(uc.reg_read(UC_ARM_REG_R0))
            state["posted"].append(name)
            # iOS treats r9 as a volatile scratch register (Apple's ARM ABI departs from AAPCS here), so a real
            # notify_post may come back with it holding anything. lt-notify used r9 as its loop counter and posted
            # only the first of three names on the device while passing here, because this fake was politer than
            # the real thing. It isn't any more.
            for reg in (UC_ARM_REG_R9, UC_ARM_REG_R12):
                uc.reg_write(reg, 0xDEADBEEF)
            uc.reg_write(UC_ARM_REG_R0, (results or {}).get(name, 0))

    uc.hook_add(UC_HOOK_CODE, fake, begin=FAKES, end=FAKES + 0x1000)

    def svc(uc, intno, _):
        num = uc.reg_read(UC_ARM_REG_R12)
        if num == 4:
            fd = uc.reg_read(UC_ARM_REG_R0)
            buf, n = uc.reg_read(UC_ARM_REG_R1), uc.reg_read(UC_ARM_REG_R2)
            state["err" if fd == 2 else "out"] += bytes(uc.mem_read(buf, n))
            uc.reg_write(UC_ARM_REG_R0, n)
        elif num == 1:
            state["exit"] = uc.reg_read(UC_ARM_REG_R0)
            uc.emu_stop()
        else:
            raise AssertionError(f"lt-notify made system call {num}")

    uc.hook_add(UC_HOOK_INTR, svc)
    stack, strings = 0x80000, 0x90000
    uc.mem_map(stack - 0x10000, 0x30000)
    ptrs, at_s = [], strings
    for a in args:
        uc.mem_write(at_s, a.encode() + b"\0")
        ptrs.append(at_s)
        at_s += len(a) + 1
    uc.mem_write(stack - 12, struct.pack(f"<I{len(ptrs)}II", len(ptrs), *ptrs, 0))
    uc.reg_write(UC_ARM_REG_SP, stack - 12)
    uc.emu_start(entry, 0, count=200_000)
    return state


def check_notify(name, ok, state=None):
    print(("ok   " if ok else "FAIL ") + "lt-notify: " + name)
    if not ok and state is not None:
        print("  ", state)
    return ok


INSTALLED = "com.apple.mobile.application_installed"
st = run_notify(["/usr/local/bin/lt-notify", INSTALLED])
good &= check_notify("posts the name it is given and exits 0",
                     st["exit"] == 0 and st["posted"] == [INSTALLED]
                     and st["out"] == f"lt-notify: {INSTALLED} 0\n".encode()
                     and st["opened"] == ["/usr/lib/libSystem.B.dylib"], st)
st = run_notify(["/usr/local/bin/lt-notify", INSTALLED, "com.apple.LaunchServices.applicationRegistered"])
good &= check_notify("posts every name, in order",
                     st["exit"] == 0
                     and st["posted"] == [INSTALLED, "com.apple.LaunchServices.applicationRegistered"], st)
st = run_notify(["/usr/local/bin/lt-notify", INSTALLED], results={INSTALLED: 7})
good &= check_notify("a failing post is reported with its code and exit 1",
                     st["exit"] == 1 and st["out"] == f"lt-notify: {INSTALLED} 7\n".encode(), st)
st = run_notify(["/usr/local/bin/lt-notify"])
good &= check_notify("no names at all says so on stderr and exits 1",
                     st["exit"] == 1 and st["err"] == b"lt-notify: no notification names\n"
                     and st["posted"] == [], st)
st = run_notify(["/usr/local/bin/lt-notify", INSTALLED], missing=True)
good &= check_notify("an iOS with no notify_post says so rather than pretending",
                     st["exit"] == 1 and st["err"] == b"lt-notify: this iOS has no notify_post\n"
                     and st["posted"] == [], st)

locate_blob = load("GuestLocateBinary.swift")


def run_locate(args, no_class=(), no_selector=(), no_lib=False):
    """lt-locate under the same emulator, with dyld's libraries, the Objective-C runtime and strtod faked. The
    runtime fake keeps every message sent, so a test can check the calls and their arguments in order."""
    flags, cmds = load_commands(locate_blob)
    segments, entry = [], None
    for cmd, c in cmds:
        if cmd == LC_SEGMENT_:
            name = c[8:24].rstrip(b"\0").decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<IIII", c, 24)
            segments.append((vmaddr, vmsize, fileoff, filesize, name))
        elif cmd == LC_UNIXTHREAD_:
            entry = struct.unpack_from("<17I", c, 16)[15]
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    for vmaddr, vmsize, fileoff, filesize, name in segments:
        if vmsize and name != "__PAGEZERO":
            uc.mem_map(vmaddr, vmsize)
            uc.mem_write(vmaddr, locate_blob[fileoff:fileoff + filesize])
    FAKES = 0x00F00000
    uc.mem_map(FAKES, 0x10000)
    names = ["dlopen", "dlsym", "objc_getClass", "sel_registerName", "objc_msgSend", "strtod", "usleep"]
    at = {n: FAKES + 16 * i for i, n in enumerate(names)}
    for a in at.values():
        uc.mem_write(a, struct.pack("<I", 0xE12FFF1E))     # bx lr
    for addr, ordinal, symbol in binds(locate_blob, segments):
        uc.mem_write(addr, struct.pack("<I", at[symbol.lstrip("_")]))

    state = {"exit": None, "out": b"", "err": b"", "opened": [], "sent": [], "slept": None, "made": None}
    sels, objects = {}, {}

    def cstr(addr):
        out = b""
        while True:
            ch = uc.mem_read(addr, 1)
            if ch == b"\0":
                return out.decode()
            out += ch
            addr += 1

    def r(n):
        return uc.reg_read([UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2, UC_ARM_REG_R3][n])

    def fake(uc, address, size, _):
        if address == at["dlopen"]:
            state["opened"].append(cstr(r(0)))
            uc.reg_write(UC_ARM_REG_R0, 0 if no_lib else 0x1000 + len(state["opened"]))
        elif address == at["dlsym"]:
            uc.reg_write(UC_ARM_REG_R0, at.get(cstr(r(1)), 0))
        elif address == at["objc_getClass"]:
            name = cstr(r(0))
            uc.reg_write(UC_ARM_REG_R0, 0 if name in no_class else {"CLSimulationManager": 0xC1A55, "CLLocation": 0xC10C}.get(name, 0))
        elif address == at["sel_registerName"]:
            name = cstr(r(0))
            sel = 0x5E000 + 0x10 * (list(sels.values()).index(name) if name in sels.values() else len(sels))
            sels[sel] = name
            uc.reg_write(UC_ARM_REG_R0, sel)
        elif address == at["objc_msgSend"]:
            receiver, sel = r(0), sels[r(1)]
            result = 0
            if sel == "alloc":
                result = 0xA000 + receiver
            elif sel == "init":
                result = receiver
            elif sel == "respondsToSelector:":
                result = 0 if sels[r(2)] in no_selector else 1
            elif sel == "initWithLatitude:longitude:":
                sp = uc.reg_read(UC_ARM_REG_SP)
                lat = struct.unpack("<d", struct.pack("<II", r(2), r(3)))[0]
                lon = struct.unpack("<d", bytes(uc.mem_read(sp, 8)))[0]
                state["made"] = (round(lat, 6), round(lon, 6), sp % 8)
                result = 0xB0B0
            else:
                state["sent"].append((sel, r(2) if sel.endswith(":") else None))
            for reg in (UC_ARM_REG_R9, UC_ARM_REG_R12, UC_ARM_REG_R2, UC_ARM_REG_R3):
                uc.reg_write(reg, 0xDEADBEEF)
            uc.reg_write(UC_ARM_REG_R0, result)
        elif address == at["strtod"]:
            value = float(cstr(r(0)))
            lo, hi = struct.unpack("<II", struct.pack("<d", value))
            uc.reg_write(UC_ARM_REG_R0, lo)
            uc.reg_write(UC_ARM_REG_R1, hi)
            uc.reg_write(UC_ARM_REG_R9, 0xDEADBEEF)
        elif address == at["usleep"]:
            state["slept"] = r(0)

    uc.hook_add(UC_HOOK_CODE, fake, begin=FAKES, end=FAKES + 0x1000)

    def svc(uc, intno, _):
        num = uc.reg_read(UC_ARM_REG_R12)
        if num == 4:
            fd = uc.reg_read(UC_ARM_REG_R0)
            buf, n = uc.reg_read(UC_ARM_REG_R1), uc.reg_read(UC_ARM_REG_R2)
            state["err" if fd == 2 else "out"] += bytes(uc.mem_read(buf, n))
            uc.reg_write(UC_ARM_REG_R0, n)
        elif num == 1:
            state["exit"] = uc.reg_read(UC_ARM_REG_R0)
            uc.emu_stop()
        else:
            raise AssertionError(f"lt-locate made system call {num}")

    uc.hook_add(UC_HOOK_INTR, svc)
    stack, strings = 0x80000, 0x90000
    uc.mem_map(stack - 0x10000, 0x30000)
    ptrs, at_s = [], strings
    for a in args:
        uc.mem_write(at_s, a.encode() + b"\0")
        ptrs.append(at_s)
        at_s += len(a) + 1
    uc.mem_write(stack - 12, struct.pack(f"<I{len(ptrs)}II", len(ptrs), *ptrs, 0))
    uc.reg_write(UC_ARM_REG_SP, stack - 12)
    uc.emu_start(entry, 0, count=400_000)
    return state


def check_locate(name, ok, state=None):
    print(("ok   " if ok else "FAIL ") + "lt-locate: " + name)
    if not ok and state is not None:
        print("  ", state)
    return ok


LOC = "/usr/local/bin/lt-locate"
st = run_locate([LOC, "43.615", "-116.2023"])
good &= check_locate("sets the location: stop, clear, append it, flush, start, then waits for locationd",
                     st["exit"] == 0 and st["out"] == b"lt-locate: ok\n"
                     and st["made"] == (43.615, -116.2023, 0)
                     and st["sent"] == [("stopLocationSimulation", None), ("clearSimulatedLocations", None),
                                        ("appendSimulatedLocation:", 0xB0B0), ("flush", None),
                                        ("startLocationSimulation", None)]
                     and st["slept"] == 1500000
                     and st["opened"] == ["/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib",
                                          "/System/Library/Frameworks/CoreLocation.framework/CoreLocation"], st)
st = run_locate([LOC, "stop"])
good &= check_locate("stop ends the simulation: stop, clear, flush",
                     st["exit"] == 0 and st["made"] is None
                     and st["sent"] == [("stopLocationSimulation", None), ("clearSimulatedLocations", None),
                                        ("flush", None)], st)
st = run_locate([LOC, "-33.8688", "151.2093"])
good &= check_locate("southern and eastern coordinates keep their signs",
                     st["exit"] == 0 and st["made"] == (-33.8688, 151.2093, 0), st)
st = run_locate([LOC, "43.615", "-116.2023"], no_class=("CLSimulationManager",))
good &= check_locate("an iOS without CLSimulationManager says so and exits 2",
                     st["exit"] == 2 and st["out"] == b"lt-locate: no CLSimulationManager\n" and st["sent"] == [], st)
st = run_locate([LOC, "43.615", "-116.2023"], no_selector=("startLocationSimulation",))
good &= check_locate("a missing method is named, the rest still sent, exit 2",
                     st["exit"] == 2 and st["out"] == b"lt-locate: no startLocationSimulation\n"
                     and [s for s, _ in st["sent"]] == ["stopLocationSimulation", "clearSimulatedLocations",
                                                        "appendSimulatedLocation:", "flush"], st)
st = run_locate([LOC])
good &= check_locate("no coordinates is a usage line on stderr, exit 1",
                     st["exit"] == 1 and st["err"] == b"lt-locate: give LATITUDE LONGITUDE, or stop to end\n", st)
st = run_locate([LOC, "43.615"])
good &= check_locate("a latitude alone is a usage line too, and nothing is sent",
                     st["exit"] == 1 and st["err"].startswith(b"lt-locate: give") and st["sent"] == [], st)
st = run_locate([LOC, "1", "2"], no_lib=True)
good &= check_locate("a library that won't load says so on stderr, exit 1",
                     st["exit"] == 1 and st["err"] == b"lt-locate: a library this needs did not load\n", st)

sys.exit(0 if good else 1)
