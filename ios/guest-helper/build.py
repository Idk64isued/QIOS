#!/usr/bin/env python3
"""Builds the guest helpers, static armv6 Mach-Os, and writes each into the app as Swift source.

    python3 ios/guest-helper/build.py          (needs clang with the ARM target)
    python3 ios/guest-helper/build.py --check  (fails if an app copy is not what its .S builds)

The programs are lt-mkdirs.S (folders and owners), lt-unpack.S (a whole app bundle from one archive) and lt-install.S
(an .ipa to installd, the one that dyld loads: see macho_dyld). Nothing links them: there is no libSystem to link against and no linker left that makes
32-bit iOS binaries, so this script lays out the executable itself, the way a static iPhone OS 1-3 binary looks:
__PAGEZERO, one __TEXT segment holding the header and the code, and LC_UNIXTHREAD pointing the PC at the code. The
kernel maps it and jumps in with sp at argc. Every helper carries an ad-hoc signature (see code_signature): iPhone
OS 1 ignores it, and on 2 and later the kernel's page check wants one even with cs_enforcement_disable=1.

Output: ios/App/Sources/GuestHelperBinary.swift and GuestUnpackBinary.swift (base64), so the app needs no extra
resource.
"""
import base64
import os
import re
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCES = os.path.join(HERE, "..", "App", "Sources")

# (assembly, Swift file, enum, path in the guest, what it is)
HELPERS = [
    ("lt-mkdirs.S", "GuestHelperBinary.swift", "GuestHelperBinary", "/usr/local/bin/lt-mkdirs",
     "lt-mkdirs, a static armv6 program the app puts into the guest to make folders and set owners\n"
     "/// (`lt-mkdirs UID GID PATH...`), which a stock iPhone OS image has no tool for."),
    ("lt-unpack.S", "GuestUnpackBinary.swift", "GuestUnpackBinary", "/usr/local/bin/lt-unpack",
     "lt-unpack, a static armv6 program the app puts into the guest to write a whole app bundle from one archive\n"
     "/// (`lt-unpack UID GID ARCHIVE`, the archive GuestInstaller.Pack writes), instead of one agent request per file."),
    ("lt-install.S", "GuestInstallBinary.swift", "GuestInstallBinary", "/usr/local/bin/lt-install",
     "lt-install, an armv6 program the app puts into the guest to hand an .ipa to the device's own installer\n"
     "/// (`lt-install IPA`: MobileInstallationInstall, which installd answers). Dynamically linked: see macho_dyld."),
    ("lt-notify.S", "GuestNotifyBinary.swift", "GuestNotifyBinary", "/usr/local/bin/lt-notify",
     "lt-notify, an armv6 program the app puts into the guest to post Darwin notifications (`lt-notify NAME...`),\n"
     "/// the way installd does once it has installed something, so the rest of the system re-reads the app list.\n"
     "/// Dynamically linked: see macho_dyld."),
    ("lt-locate.S", "GuestLocateBinary.swift", "GuestLocateBinary", "/usr/local/bin/lt-locate",
     "lt-locate, an armv6 program the app puts into the guest to set where the device is (`lt-locate LAT LON`, or\n"
     "/// `lt-locate stop`) through CoreLocation's simulation interface, as Xcode does with a real phone. Dynamically\n"
     "/// linked and signed with com.apple.locationd.simulation: see macho_dyld and code_signature."),
]

# The helpers dyld loads, and the libSystem symbols bound into their __DATA, in slot order.
DYLD_HELPERS = {"lt-install.S": ["_dlopen", "_dlsym"], "lt-notify.S": ["_dlopen", "_dlsym"],
                "lt-locate.S": ["_dlopen", "_dlsym"]}

# Helpers that need entitlements, and which. locationd takes simulated locations only from a process signed with
# com.apple.locationd.simulation (Xcode's DTSimulateLocation is); the other two are what location-faking tools ask for
# alongside it, harmless where unused.
ENTITLED = {"lt-locate.S": ["com.apple.locationd.simulation", "com.apple.locationd.preauthorized",
                            "com.apple.locationd.effective_bundle"]}

CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V6 = 12, 6
MH_MAGIC, MH_EXECUTE, MH_NOUNDEFS, MH_DYLDLINK, MH_TWOLEVEL = 0xFEEDFACE, 2, 1, 4, 0x80
LC_SEGMENT, LC_UNIXTHREAD, ARM_THREAD_STATE, ARM_THREAD_STATE_COUNT = 0x1, 0x5, 1, 17
LC_SYMTAB, LC_DYSYMTAB, LC_LOAD_DYLIB, LC_LOAD_DYLINKER, LC_DYLD_INFO_ONLY = 0x2, 0xB, 0xC, 0xE, 0x80000022
S_NON_LAZY_SYMBOL_POINTERS = 0x6
N_UNDF, N_EXT = 0x0, 0x1
LC_CODE_SIGNATURE = 0x1D
BASE = 0x1000
PAGE = 0x1000
# Where macho_dyld puts __DATA. lt-install.S addresses it directly (mov r11, #0x2000).
DYLD_DATA = 0x2000


def text_bytes(source):
    with tempfile.TemporaryDirectory() as tmp:
        obj = os.path.join(tmp, "lt.o")
        subprocess.run(["clang", "-target", "armv6-apple-ios3.0", "-c", os.path.join(HERE, source), "-o", obj],
                       check=True)
        return section_text(open(obj, "rb").read())


def section_text(o):
    """__TEXT,__text out of a 32-bit Mach-O object. Its only relocations are branches within the section, which
    the assembler has already resolved (they stay right wherever the section lands)."""
    magic, cpu, _, _, ncmds, _, _ = struct.unpack_from("<IiiIIII", o, 0)
    assert magic == MH_MAGIC and cpu == CPU_TYPE_ARM, "not a 32-bit ARM Mach-O object"
    off = 28
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", o, off)
        if cmd == LC_SEGMENT:
            nsects = struct.unpack_from("<I", o, off + 48)[0]
            for i in range(nsects):
                s = off + 56 + 68 * i
                name, segname = o[s:s + 16].rstrip(b"\0"), o[s + 16:s + 32].rstrip(b"\0")
                _, sz, fo = struct.unpack_from("<III", o, s + 32)
                if name == b"__text" and segname == b"__TEXT":
                    return o[fo:fo + sz]
        off += size
    raise SystemExit("no __text section")


def seg(name, vmaddr, vmsize, fileoff, filesize, prot, sections=b"", nsects=0):
    return struct.pack("<II16sIIIIiiII", LC_SEGMENT, 56 + len(sections), name.encode(), vmaddr, vmsize, fileoff,
                       filesize, prot, prot, nsects, 0) + sections


def macho(code, identifier=None):
    """A static executable. Signed when `identifier` is given, which it always is now.

    This used to carry no signature, on the belief written at the top of this file: that iPhone OS 2 and 3 run
    unsigned code because every prepared device boots with cs_enforcement_disable=1. That is true of 3, and of
    everything later, but not of 2 -- its kernel is older than that boot argument and checks the signature of every
    executable page regardless, so an unsigned program is killed the moment it is run (SIGKILL, which the agent
    reports as exit 137). qemu-ios knows this and signs its own agent for the same reason: see contrib/it-agent,
    "2.x enforces executable-page signatures even where later kernels accept cs_enforcement_disable".

    So lt-mkdirs could never run on iPhone OS 2, and nothing that needs a folder made -- installing an app, adding
    a song -- could work there. The signature is ad-hoc and carries no entitlements: nothing vouches for it, which
    is all the agent's own has, and all that is wanted. A signed program is accepted wherever an unsigned one was.

        __PAGEZERO 0      __TEXT 0x1000 (header, load commands, code, padded to the page the signature covers)
        __LINKEDIT 0x2000 (the signature)
    """
    sign = identifier is not None
    header_size = 28
    pagezero = 56
    text_cmd = 56 + 68
    linkedit_cmd = 56 if sign else 0
    thread = 16 + 4 * ARM_THREAD_STATE_COUNT
    sig_cmd = 16 if sign else 0
    code_off = header_size + pagezero + text_cmd + linkedit_cmd + thread + sig_cmd
    assert code_off % 4 == 0
    total = code_off + len(code)
    entry = BASE + code_off
    assert total <= PAGE, "the helper no longer fits the one page its signature covers"
    # The signature sits after a whole page of __TEXT, so the CodeDirectory covers exactly that page.
    sig_off, ents = PAGE, entitlements_plist([])
    sig_len = signature_size(sig_off, identifier, ents) if sign else 0
    section = struct.pack("<16s16sIIIIIIIII", b"__text", b"__TEXT", entry, len(code), code_off, 2, 0, 0,
                          0x80000400, 0, 0)
    cmds = seg("__PAGEZERO", 0, BASE, 0, 0, 0)
    cmds += seg("__TEXT", BASE, BASE, 0, PAGE if sign else total, 5, section, 1)
    if sign:
        cmds += seg("__LINKEDIT", BASE + PAGE, PAGE, sig_off, sig_len, 1)
    regs = [0] * 13 + [0, 0, entry, 0x10]  # r0-r12, sp (the kernel sets it), lr, pc, cpsr (user mode, ARM state)
    cmds += struct.pack("<IIII", LC_UNIXTHREAD, thread, ARM_THREAD_STATE, ARM_THREAD_STATE_COUNT)
    cmds += struct.pack("<17I", *regs)
    if sign:
        cmds += struct.pack("<IIII", LC_CODE_SIGNATURE, 16, sig_off, sig_len)
    ncmds = 5 if sign else 3
    header = struct.pack("<IiiIIII", MH_MAGIC, CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V6, MH_EXECUTE, ncmds, len(cmds),
                         MH_NOUNDEFS)
    blob = header + cmds + code
    assert len(blob) == total
    if not sign:
        assert total <= BASE
        return blob, entry
    blob += b"\0" * (sig_off - len(blob))
    assert len(blob) == sig_off
    signature = code_signature(blob, identifier, ents)
    assert len(signature) == sig_len
    return blob + signature, entry


def lc_str(cmd, fixed, text):
    """A load command whose fixed part is followed by a NUL-terminated string, padded to a word."""
    raw = text.encode() + b"\0"
    raw += b"\0" * (-len(raw) % 4)
    return struct.pack("<II", cmd, 8 + len(fixed) + len(raw)) + fixed + raw


def uleb(n):
    out = bytearray()
    while True:
        byte, n = n & 0x7F, n >> 7
        out.append(byte | (0x80 if n else 0))
        if not n:
            return bytes(out)


def classic_bind(symbols):
    """The symbol table, string table and indirect symbol table that classic (pre-3.1) binding needs.

    Every dyld from iPhone OS 1 onwards reads this; LC_DYLD_INFO_ONLY's compressed opcodes arrived with 3.1, which is
    why the helper that used them died on 2.2.1 with `dyld: unknown required load command 0x80000022`. There is no
    reason to emit both: classic works everywhere these devices run, so it is the only format here.

    One undefined external symbol each, bound from library 1 (libSystem), and one indirect entry each over the
    __nl_symbol_ptr slots, in the same order, so slot i takes symbol i."""
    strtab = bytearray(b"\0")                                        # index 0 is the empty name, by convention
    symtab = bytearray()
    for i, name in enumerate(symbols):
        strtab += name.encode() + b"\0"
        # n_strx, n_type (undefined, external), n_sect (none), n_desc (library 1 << 8), n_value
        symtab += struct.pack("<IBBhI", len(strtab) - len(name) - 1, N_UNDF | N_EXT, 0, 1 << 8, 0)
    indirect = b"".join(struct.pack("<I", i) for i in range(len(symbols)))
    return bytes(indirect), bytes(symtab), bytes(strtab)


def bind_opcodes(symbols, segment_index):
    """dyld's compressed binding for `symbols`, one pointer each from offset 0 of segment `segment_index`, all from
    the first library (libSystem). DO_BIND advances by a pointer, so consecutive symbols land in consecutive slots."""
    ops = bytearray([0x11, 0x51, 0x70 | segment_index]) + uleb(0)  # dylib 1, type pointer, segment + offset 0
    for name in symbols:
        ops += b"\x40" + name.encode() + b"\0"                      # SET_SYMBOL_TRAILING_FLAGS_IMM(0)
        ops += b"\x90"                                              # DO_BIND
    ops += b"\x00"                                                  # DONE
    ops += b"\0" * (-len(ops) % 4)
    return bytes(ops)


def entitlements_plist(keys):
    body = "".join(f"\t<key>{k}</key>\n\t<true/>\n" for k in keys)
    return ('<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0">\n<dict>\n' + body + '</dict>\n</plist>\n').encode()


def code_signature(image, identifier, entitlements):
    """An ad-hoc code signature for `image` (the file up to where the signature goes), as ldid -S makes one: a
    SuperBlob holding a CodeDirectory (SHA-1 of every 4 KiB page, and of the entitlements and requirements blobs in
    their special slots), an empty requirements set and the entitlements. Nothing vouches for it -- there is no CMS
    signature -- and nothing needs to: every prepared device boots with signature enforcement off ("AMFI: Invalid
    signature but permitting execution"), and the kernel still reads the entitlements out of the blob, which is how
    locationd learns this process may simulate locations."""
    import hashlib
    sha1 = lambda b: hashlib.sha1(b).digest()
    ents = struct.pack(">II", 0xFADE7171, 8 + len(entitlements)) + entitlements
    reqs = struct.pack(">III", 0xFADE0C01, 12, 0)
    ident = identifier.encode() + b"\0"
    pages = [image[i:i + PAGE] for i in range(0, len(image), PAGE)]
    special = [b"\0" * 20] * 5                                       # slots -5 .. -1
    special[0] = sha1(ents)                                          # -5 entitlements
    special[3] = sha1(reqs)                                          # -2 requirements
    hashes = b"".join(special) + b"".join(sha1(p) for p in pages)
    header_len = 44
    ident_off = header_len
    hash_off = ident_off + len(ident) + 5 * 20
    cd_len = hash_off + 20 * len(pages)
    cd = struct.pack(">IIIIIIIIIBBBBI", 0xFADE0C02, cd_len, 0x20001, 0, hash_off, ident_off, 5, len(pages), len(image),
                     20, 1, 0, 12, 0)
    assert len(cd) == header_len
    cd += ident + hashes
    blobs = [(0, cd), (2, reqs), (5, ents)]
    off = 12 + 8 * len(blobs)
    index, payload = b"", b""
    for kind, blob in blobs:
        index += struct.pack(">II", kind, off + len(payload))
        payload += blob
    sb = struct.pack(">III", 0xFADE0CC0, 12 + len(index) + len(payload), len(blobs)) + index + payload
    return sb + b"\0" * (-len(sb) % 16)


def signature_size(image_len, identifier, entitlements):
    """The signature's length for an image this long, known before the image is (its header names it)."""
    return len(code_signature(b"\0" * image_len, identifier, entitlements))


def macho_dyld(code, symbols, entitlements=None, identifier=None):
    """A dynamically linked executable, laid out as ld would for iPhone OS 3-6 without a PIE flag:

        __PAGEZERO 0x0      __TEXT 0x1000 (header, load commands, code)
        __DATA 0x2000 (one pointer per symbol, then scratch the code uses)   __LINKEDIT 0x3000 (bind opcodes)

    LC_LOAD_DYLINKER makes the kernel start dyld, which binds `symbols` from libSystem into the __nl_symbol_ptr slots
    in __DATA, then jumps to the LC_UNIXTHREAD pc with sp at argc, as for a static program. Signed ad-hoc like the
    static helpers (main passes an empty entitlements list where there are none).

    Classic binding, not LC_DYLD_INFO_ONLY: a real symbol table of undefined externals, an indirect symbol table over
    the pointer slots, and a section typed S_NON_LAZY_SYMBOL_POINTERS. The compressed opcodes arrived with iPhone OS
    3.1, and 2.2.1 said so out loud -- `dyld: unknown required load command 0x80000022` -- while upstream's own fit
    check had already written down that 2.x/3.0 dyld "needs classic relocations" (FirmwareKit's Activation.swift,
    earlyARMProblem). Classic is read by every dyld these devices ship, 1.x to 6, so it is the only format emitted."""
    indirect, symtab, strtab = classic_bind(symbols)
    indirect_off = 0
    symtab_off = len(indirect)
    strtab_off = symtab_off + len(symtab)
    linkedit = indirect + symtab + strtab
    linkedit += b"\0" * (-len(linkedit) % 4)
    if entitlements is not None:
        linkedit += b"\0" * (-len(linkedit) % 16)                     # a signature after it starts 16-aligned
    text_vm, data_vm, link_vm = BASE, DYLD_DATA, DYLD_DATA + PAGE
    data_off, link_off = PAGE, 2 * PAGE
    sig_off = link_off + len(linkedit)
    sig_len = signature_size(sig_off, identifier, entitlements) if entitlements is not None else 0

    def build(code_off):
        entry = text_vm + code_off
        section = struct.pack("<16s16sIIIIIIIII", b"__text", b"__TEXT", entry, len(code), code_off, 2, 0, 0,
                              0x80000400, 0, 0)
        cmds = seg("__PAGEZERO", 0, BASE, 0, 0, 0)
        cmds += seg("__TEXT", text_vm, PAGE, 0, PAGE, 5, section, 1)
        # One ordinary section over the slots: dyld binds by segment and offset either way, but a segment with no
        # sections is one tools (and some loaders) skip when they number segments for binding.
        # The slots themselves, typed so dyld knows to fill them, with reserved1 the first indirect entry (0).
        data_section = struct.pack("<16s16sIIIIIIIII", b"__nl_symbol_ptr", b"__DATA", data_vm, 4 * len(symbols),
                                   data_off, 2, 0, 0, S_NON_LAZY_SYMBOL_POINTERS, 0, 0)
        cmds += seg("__DATA", data_vm, PAGE, data_off, PAGE, 3, data_section, 1)
        cmds += seg("__LINKEDIT", link_vm, PAGE, link_off, len(linkedit) + sig_len, 1)
        cmds += struct.pack("<6I", LC_SYMTAB, 24, link_off + symtab_off, len(symbols), link_off + strtab_off,
                            len(strtab))
        # ilocal 0/0, iextdef 0/0, iundef 0..n, no toc/modtab/extrefs, the indirect table, no relocs
        cmds += struct.pack("<II18I", LC_DYSYMTAB, 80, 0, 0, 0, 0, 0, len(symbols), 0, 0, 0, 0, 0, 0,
                            link_off + indirect_off, len(symbols), 0, 0, 0, 0)
        cmds += lc_str(LC_LOAD_DYLINKER, struct.pack("<I", 12), "/usr/lib/dyld")
        # name at 24, timestamp 2, current 1.0.0, compatibility 1.0.0 (every libSystem since 1.0 is >= that)
        cmds += lc_str(LC_LOAD_DYLIB, struct.pack("<IIII", 24, 2, 0x10000, 0x10000), "/usr/lib/libSystem.B.dylib")
        regs = [0] * 13 + [0, 0, entry, 0x10]
        cmds += struct.pack("<IIII", LC_UNIXTHREAD, 16 + 4 * ARM_THREAD_STATE_COUNT, ARM_THREAD_STATE,
                            ARM_THREAD_STATE_COUNT) + struct.pack("<17I", *regs)
        ncmds = 9
        if sig_len:
            cmds += struct.pack("<IIII", LC_CODE_SIGNATURE, 16, sig_off, sig_len)
            ncmds += 1
        # Not MH_NOUNDEFS: the whole point is that these symbols are undefined until dyld binds them.
        header = struct.pack("<IiiIIII", MH_MAGIC, CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V6, MH_EXECUTE, ncmds, len(cmds),
                             MH_DYLDLINK | MH_TWOLEVEL)
        return header, cmds, entry

    header, cmds, _ = build(0)
    code_off = len(header) + len(cmds)
    header, cmds, entry = build(code_off)
    assert len(header) + len(cmds) == code_off and code_off % 4 == 0
    text = header + cmds + code
    assert len(text) <= PAGE, "lt-install's code no longer fits its one page of __TEXT"
    blob = text + b"\0" * (PAGE - len(text)) + b"\0" * PAGE + linkedit
    if sig_len:
        assert len(blob) == sig_off
        signature = code_signature(blob, identifier, entitlements)
        assert len(signature) == sig_len
        blob += signature
    return blob, entry


def embedded(path):
    import re
    current = open(path).read()
    return base64.b64decode("".join(re.findall(r'"([A-Za-z0-9+/=]+)"', current.split("data = Data(")[1])))


def check_path_file():
    """lt-install.S and GuestInstaller.swift both spell out the file lt-install reads when argv is empty. One is
    assembly and one is Swift, so nothing but this makes them agree, and disagreeing would put the install back
    where update 69 found it: lt-install reporting a failure the app reads as installd's refusal."""
    with open(os.path.join(HERE, "lt-install.S"), encoding="utf-8") as f:
        asm = re.findall(r'\.asciz\s+"(/var/mobile/[^"]*lt-install\.path)"', f.read())
    with open(os.path.join(SOURCES, "GuestInstaller.swift"), encoding="utf-8") as f:
        swift = f.read()
    staging = re.search(r'installStaging\s*=\s*"([^"]+)"', swift)
    tail = re.search(r'installPathFile\s*=\s*installStaging\s*\+\s*"([^"]+)"', swift)
    if len(asm) != 1 or not staging or not tail:
        return "lt-install's path file could not be found in both lt-install.S and GuestInstaller.swift"
    if asm[0] != staging.group(1) + tail.group(1):
        return f"lt-install.S reads {asm[0]} but the app writes {staging.group(1) + tail.group(1)}"
    print(f"guest helper: lt-install.S and the app agree on {asm[0]}")
    return None


def main():
    stale = []
    for source, swift_name, enum, guest_path, doc in HELPERS:
        if source in DYLD_HELPERS:
            # Always signed, as the static helpers are. Until 10.3 only lt-locate was (it needs entitlements), so
            # lt-notify and lt-install went into the guest with no signature at all -- and iPhone OS 2's refusal of
            # them was read as "dyld-linked is refused", when the static helper it was compared against was signed
            # and they were not. Signing them takes that difference away, so what is left to compare is dyld.
            ents = entitlements_plist(ENTITLED.get(source, []))
            blob, _ = macho_dyld(text_bytes(source), DYLD_HELPERS[source], ents, source[:-2])
        else:
            blob, _ = macho(text_bytes(source), source[:-2])
        out = os.path.join(SOURCES, swift_name)
        if "--check" in sys.argv:
            if not os.path.exists(out) or embedded(out) != blob:
                stale.append(os.path.relpath(out))
            else:
                print(f"guest helper: the app's copy matches {source}")
            continue
        if "--print" in sys.argv:
            sys.stdout.write(base64.b64encode(blob).decode() + "\n")
            continue
        b64 = base64.b64encode(blob).decode()
        lines = [b64[i:i + 100] for i in range(0, len(b64), 100)]
        swift = (
            f"// Generated by ios/guest-helper/build.py from {source}. Do not edit.\n"
            "import Foundation\n\n"
            f"/// {doc}\n"
            f"enum {enum} {{\n"
            f"    static let guestPath = \"{guest_path}\"\n"
            "    static let data = Data(base64Encoded: [\n"
            + ",\n".join(f'        "{l}"' for l in lines)
            + "\n    ].joined())!\n}\n"
        )
        open(out, "w").write(swift)
        print(f"wrote {os.path.relpath(out)} ({len(blob)} bytes)")
    if "--check" in sys.argv:
        if (problem := check_path_file()) is not None:
            stale.append(problem)
    if stale:
        sys.exit("stale: " + ", ".join(stale) + ": run python3 ios/guest-helper/build.py")


if __name__ == "__main__":
    main()
