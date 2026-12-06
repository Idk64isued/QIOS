// GuestCodeSignature.swift -- what to do about an app whose code signature no longer matches its code.
//
// "The application ... cannot be opened", and nothing else: no crash report, no console line naming the app. The
// kernel log says it once, with no name attached:
//
//     CODESIGNING: vm_fault_enter(0x1000): page 0xe019d3b4 obj 0xc141e3d4 off 0x0 *** INVALID PAGE ***
//
// 0x1000 is where an armv6 app's first page lands, and off 0x0 is the first page of the file. The kernel hashes
// each page the first time it is touched and compares it against the CodeDirectory the binary carries; a page
// that does not match is refused and the process dies before main().
//
// A decrypted App Store app is exactly that. FairPlay hashes cover the *encrypted* bytes, so the moment a crack
// writes the decrypted ones back, the signature describes a binary that no longer exists and the first page is
// refused. These devices boot with amfi_allow_any_signature=1, which is why the log is full of "AMFI: Invalid
// signature but permitting execution" -- but that boot argument governs whether a signature has to be *trusted*,
// not whether the pages have to *match*, and not whether a signature has to be there at all. iPhone OS 2 is
// older than cs_enforcement_disable and insists on all three, which is why DP 4 found our own unsigned helper
// killed on sight (SIGKILL, exit 137) and DP 5 fixed it by signing it rather than by taking anything away.
//
// So the fix here cannot be to remove the signature: on iPhone OS 2 an unsigned app is killed just as surely as
// a mis-signed one. The signature is rebuilt instead -- an ad-hoc one, SHA-1 over the pages as they actually are,
// the same kind the guest agent and the helpers carry, made the same way build.py makes theirs. The app's own
// identifier and its entitlements are carried across; only the hashes and the vouching change, and there was
// never anything vouching for these.
//
// A signature that still matches is left untouched, so a legitimately signed app keeps everything it had and
// nothing about the working case changes.

import CryptoKit
import Foundation

/// Reading and rebuilding the code signature of a Mach-O file, fat or thin, 32-bit or 64-bit.
enum MachOSignature {

    /// What a binary's signature says about the binary.
    enum State: Equatable {
        /// No LC_CODE_SIGNATURE: nothing to check, and this kernel runs it.
        case unsigned
        /// Signed, and every page hashes to what the CodeDirectory says it should.
        case matches
        /// Signed, and page `page` does not. The kernel refuses this page and kills the process.
        case stale(page: Int)
        /// Signed with a hash this code doesn't know (nothing here uses anything but SHA-1 and SHA-256).
        case unknownHash(UInt8)
        /// Not a Mach-O, or too damaged to read.
        case notMachO
    }

    /// What `inspect` found, per architecture slice, and whether the file is still FairPlay-encrypted.
    struct Report {
        var states: [State] = []
        /// True when any slice has LC_ENCRYPTION_INFO with a non-zero cryptid: the code is still encrypted, which
        /// only the device it was bought on can undo. Signing it again will not make such an app run.
        var stillEncrypted = false
        /// The hash each slice's CodeDirectory is built from: 1 is SHA-1, 2 and 3 are SHA-256. It matters because
        /// the kernel doing the checking was built in 2008 and knows only SHA-1: a CodeDirectory full of SHA-256
        /// hashes verifies perfectly here and is gibberish to it, which is a signature that cannot be met.
        var hashTypes: [UInt8] = []
        /// True where a slice is signed with something this device's kernel cannot hash.
        var needsSHA1: Bool { hashTypes.contains { $0 != 1 } }
        /// True when at least one slice is signed and its pages no longer match.
        var isStale: Bool { states.contains { if case .stale = $0 { return true } else { return false } } }
        /// One short line for the log, said whether or not anything needs doing about it.
        var description: String {
            var parts = states.map { state -> String in
                switch state {
                case .unsigned: return "no signature"
                case .matches: return "signature matches the code"
                case .stale(let page): return "signature stale from page \(page)"
                case .unknownHash(let kind): return "signature hashed with type \(kind), which this cannot check"
                case .notMachO: return "signature present but unreadable"
                }
            }
            if parts.isEmpty { parts = ["not a Mach-O after all"] }
            let named = hashTypes.map { $0 == 1 ? "SHA-1" : $0 == 2 || $0 == 3 ? "SHA-256" : "hash type \($0)" }
            if !named.isEmpty { parts.append("hashed with " + Set(named).sorted().joined(separator: " and ")) }
            if stillEncrypted { parts.append("still FairPlay-encrypted") }
            return parts.joined(separator: " + ")
        }
    }

    // MARK: - Mach-O geography

    private static let fatMagic: UInt32 = 0xCAFE_BABE
    private static let fatMagic64: UInt32 = 0xCAFE_BABF
    private static let machoMagic32: UInt32 = 0xFEED_FACE
    private static let machoMagic64: UInt32 = 0xFEED_FACF
    private static let lcCodeSignature: UInt32 = 0x1D
    private static let lcEncryptionInfo: UInt32 = 0x21
    private static let lcEncryptionInfo64: UInt32 = 0x2C
    private static let superBlobMagic: UInt32 = 0xFADE_0CC0
    private static let codeDirectoryMagic: UInt32 = 0xFADE_0C02

    private static func be32(_ d: Data, _ o: Int) -> UInt32 {
        guard o >= 0, o + 4 <= d.count else { return 0 }
        let b = d[d.startIndex + o ..< d.startIndex + o + 4]
        return b.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    private static func le32(_ d: Data, _ o: Int) -> UInt32 {
        guard o >= 0, o + 4 <= d.count else { return 0 }
        let b = [UInt8](d[d.startIndex + o ..< d.startIndex + o + 4])
        return UInt32(b[3]) << 24 | UInt32(b[2]) << 16 | UInt32(b[1]) << 8 | UInt32(b[0])
    }

    /// Where each architecture starts in the file. One entry for a thin binary, several for a fat one.
    /// Empty when this isn't a Mach-O at all.
    private static func slices(_ data: Data) -> [Int] {
        let magic = be32(data, 0)
        if magic == fatMagic || magic == fatMagic64 {
            let count = Int(be32(data, 4))
            guard count > 0, count <= 16 else { return [] }
            let entry = magic == fatMagic ? 20 : 32
            // offset is the third word of a fat_arch (cputype, cpusubtype, offset, ...), and the second half of an
            // eight-byte offset in a fat_arch_64 -- which is the half that fits in a file this size either way.
            return (0..<count).compactMap { i -> Int? in
                let base = 8 + i * entry
                let offset = magic == fatMagic ? Int(be32(data, base + 8)) : Int(be32(data, base + 12))
                return offset > 0 && offset < data.count ? offset : nil
            }
        }
        let thin = le32(data, 0)
        return (thin == machoMagic32 || thin == machoMagic64) ? [0] : []
    }

    /// Walks one slice's load commands. `visit` is given each command's kind and its offset in the file.
    private static func loadCommands(_ data: Data, slice: Int, visit: (UInt32, Int) -> Void) {
        let magic = le32(data, slice)
        guard magic == machoMagic32 || magic == machoMagic64 else { return }
        let count = Int(le32(data, slice + 16))
        guard count > 0, count <= 4096 else { return }
        var at = slice + (magic == machoMagic64 ? 32 : 28)
        for _ in 0..<count {
            let kind = le32(data, at)
            let size = Int(le32(data, at + 4))
            guard size >= 8, at + size <= data.count else { return }
            visit(kind, at)
            at += size
        }
    }

    // MARK: - Reading

    /// What the signature of every slice of `url` says. A file that isn't a Mach-O comes back with no states.
    nonisolated static func inspect(_ url: URL) -> Report {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return Report() }
        var report = Report()
        for slice in slices(data) {
            var signature: (off: Int, size: Int)?
            loadCommands(data, slice: slice) { kind, at in
                switch kind {
                case lcCodeSignature:
                    signature = (slice + Int(le32(data, at + 8)), Int(le32(data, at + 12)))
                case lcEncryptionInfo, lcEncryptionInfo64:
                    if le32(data, at + 16) != 0 { report.stillEncrypted = true }
                default:
                    break
                }
            }
            guard let signature, signature.size > 8, signature.off + signature.size <= data.count else {
                report.states.append(.unsigned)
                continue
            }
            var kind: UInt8?
            report.states.append(check(data, slice: slice, signatureAt: signature.off, hashType: &kind))
            if let kind { report.hashTypes.append(kind) }
        }
        return report
    }

    /// Hashes the slice's pages and compares them with its CodeDirectory.
    private static func check(_ data: Data, slice: Int, signatureAt base: Int,
                              hashType found: inout UInt8?) -> State {
        // An embedded signature is a SuperBlob: magic, total length, how many blobs, then (type, offset) pairs.
        guard be32(data, base) == superBlobMagic else { return .notMachO }
        let count = Int(be32(data, base + 8))
        guard count > 0, count <= 64 else { return .notMachO }
        var directory: Int?
        for i in 0..<count {
            let offset = Int(be32(data, base + 12 + i * 8 + 4))
            if be32(data, base + offset) == codeDirectoryMagic { directory = base + offset; break }
        }
        // The CodeDirectory's own header is 44 bytes; four of its fields below are single bytes, which have to be
        // in the file before they can be read.
        guard let cd = directory, cd >= 0, cd + 44 <= data.count else { return .notMachO }

        let hashOffset = Int(be32(data, cd + 16))
        let slots = Int(be32(data, cd + 28))
        let codeLimit = Int(be32(data, cd + 32))
        let hashSize = Int(data[data.startIndex + cd + 36])
        let hashType = data[data.startIndex + cd + 37]
        found = hashType
        let pageShift = data[data.startIndex + cd + 39]
        guard slots > 0, hashSize > 0, pageShift > 0, pageShift < 31,
            codeLimit > 0, slice + codeLimit <= data.count
        else { return .notMachO }
        let pageSize = 1 << Int(pageShift)

        func digest(_ bytes: Data) -> [UInt8] {
            switch hashType {
            case 1: return Array(Insecure.SHA1.hash(data: bytes))
            case 2, 3: return Array(SHA256.hash(data: bytes))
            default: return []
            }
        }
        guard !digest(Data()).isEmpty else { return .unknownHash(hashType) }

        for slot in 0..<slots {
            let from = slot * pageSize
            guard from < codeLimit else { break }
            let to = min(from + pageSize, codeLimit)
            let page = data[data.startIndex + slice + from ..< data.startIndex + slice + to]
            let want = cd + hashOffset + slot * hashSize
            guard want >= 0, want + hashSize <= data.count else { return .notMachO }
            let stored = [UInt8](data[data.startIndex + want ..< data.startIndex + want + hashSize])
            // A CodeDirectory can hold a truncated hash (SHA-256 cut to 20 bytes); compare what it kept.
            let made = digest(Data(page))
            guard made.count >= hashSize, Array(made.prefix(hashSize)) == stored else { return .stale(page: slot) }
        }
        return .matches
    }

    // MARK: - Rebuilding

    /// Rebuilds the code-page hashes of every CodeDirectory in the file as an ad-hoc signature, in place.
    /// Returns how many slices were mended; 0 when there was nothing to do or it could not be done.
    ///
    /// This is the Mac app's own `Activation.signed`, which has been doing exactly this to guest binaries for
    /// far longer than any of my attempts. Three things in it that mine did not do, in the order they matter:
    ///
    /// 1. **It sets CS_ADHOC.** A CodeDirectory whose flags do not say "ad-hoc" is one the kernel expects a CMS
    ///    signature to vouch for, and when it cannot be vouched for the pages are refused. Mine wrote flags = 0,
    ///    which is a signature that claims to be endorsed and is not. That is the likeliest reason three
    ///    signatures this app read as perfectly valid were all refused at the first page.
    /// 2. **It rewrites in place and never changes the file's size.** Nothing is rebuilt, nothing moves, the
    ///    signing allocation stays as it was, and entitlements and special-slot hashes are kept untouched --
    ///    so there is no layout to get wrong, which is the other half of what I was risking.
    /// 3. **It mends every CodeDirectory**, not the first one. A modern signature carries two (SHA-1 and
    ///    SHA-256) and the kernel picks; mending one and leaving the other is a signature that half matches.
    ///
    /// The CMS blob goes: it vouched for the old hashes and cannot vouch for these. Its bytes stay where they
    /// are and are simply no longer listed, which is what keeps the size the same.
    @discardableResult
    nonisolated static func resign(_ url: URL, force: Bool = false) throws -> Int {
        var data = try Data(contentsOf: url)
        var done = 0
        for slice in slices(data).sorted(by: >) {
            guard let command = signatureCommand(data, slice: slice),
                let start = signatureOffset(data, slice: slice)
            else { continue }
            if !force {
                var kind: UInt8?
                guard isStale(check(data, slice: slice, signatureAt: start, hashType: &kind)) else { continue }
            }
            let size = Int(le32(data, command + 12))
            guard size >= 12, start + size <= data.count, be32(data, start) == superBlobMagic else { continue }
            let length = Int(be32(data, start + 4))
            let count = Int(be32(data, start + 8))
            guard length >= 12, length <= size, count > 0, count <= (length - 12) / 8 else { continue }

            var kept: [(UInt32, Int)] = []
            var directories = 0
            var bad = false
            for i in 0..<count {
                let type = be32(data, start + 12 + i * 8)
                let offset = Int(be32(data, start + 16 + i * 8))
                guard offset >= 12 + count * 8, offset <= length - 8 else { bad = true; break }
                let blob = start + offset
                let blobLength = Int(be32(data, blob + 4))
                guard blobLength >= 8, blobLength <= length - offset else { bad = true; break }
                // 0 is the CodeDirectory; 0x1000...0x1005 are the alternates a modern signature carries.
                if type == 0 || (0x1000...0x1005).contains(type) {
                    guard blobLength >= 44, be32(data, blob) == codeDirectoryMagic else { bad = true; break }
                    let hashOffset = Int(be32(data, blob + 16))
                    let special = Int(be32(data, blob + 24))
                    let slots = Int(be32(data, blob + 28))
                    let limit = Int(be32(data, blob + 32))
                    let hashSize = Int(data[data.startIndex + blob + 36])
                    let hashType = data[data.startIndex + blob + 37]
                    let exponent = Int(data[data.startIndex + blob + 39])
                    guard exponent > 0, exponent <= 20, limit > 0, slice + limit <= start,
                        (hashType == 1 && hashSize == 20) || (hashType == 2 && hashSize == 32),
                        hashOffset >= 44 + special * hashSize, hashOffset <= blobLength,
                        slots <= (blobLength - hashOffset) / hashSize
                    else { bad = true; break }
                    let page = 1 << exponent
                    guard slots == (limit + page - 1) / page else { bad = true; break }
                    // A scatter layout maps pages differently, so stop before touching anything.
                    if be32(data, blob + 8) >= 0x0002_0100 {
                        guard blobLength >= 48, be32(data, blob + 44) == 0 else { bad = true; break }
                    }
                    write32be(&data, blob + 12, be32(data, blob + 12) | 2)   // CS_ADHOC
                    for slot in 0..<slots {
                        let from = slice + slot * page
                        let to = slice + min(limit, (slot + 1) * page)
                        let bytes = Data(data[data.startIndex + from ..< data.startIndex + to])
                        let digest: [UInt8] = hashType == 1
                            ? Array(Insecure.SHA1.hash(data: bytes)) : Array(SHA256.hash(data: bytes))
                        let at = blob + hashOffset + slot * hashSize
                        data.replaceSubrange(
                            data.startIndex + at ..< data.startIndex + at + hashSize, with: digest.prefix(hashSize))
                    }
                    directories += 1
                }
                // 0x10000 is the CMS wrapper: it vouched for the hashes that were there and cannot vouch for
                // these, so it stops being listed. Its bytes stay put, which is what keeps the size the same.
                if type != 0x10000 { kept.append((type, offset)) }
            }
            guard !bad, directories > 0, kept.contains(where: { $0.0 == 0 }) else { continue }
            for i in 0..<count {
                write32be(&data, start + 12 + i * 8, i < kept.count ? kept[i].0 : 0)
                write32be(&data, start + 16 + i * 8, i < kept.count ? UInt32(kept[i].1) : 0)
            }
            write32be(&data, start + 8, UInt32(kept.count))
            done += 1
        }
        guard done > 0 else { return 0 }
        try data.write(to: url, options: .atomic)
        return done
    }

    /// Takes LC_CODE_SIGNATURE out of every slice, leaving the signature bytes in place but unreferenced.
    ///
    /// Not a fix: an experiment. iPhone OS 2 kills a *static* program that has no signature -- DP 4 proved that
    /// with exit 137 -- and it kills a *dynamic* one that has an ad-hoc signature, which DP X proved with
    /// lt-notify. Those two facts cannot both be the whole rule, and this is how to find out which half is
    /// wrong: run a dynamic program with no signature at all and see which way it falls.
    ///
    /// The load command is lifted out and the ones after it slide up; the header's count and total size come
    /// down to match. Nothing else moves, so every file offset in the binary is still right.
    /// Whether any slice of `data` carries an LC_CODE_SIGNATURE.
    nonisolated static func hasSignature(_ data: Data) -> Bool {
        slices(data).contains { signatureCommand(data, slice: $0) != nil }
    }

    @discardableResult
    nonisolated static func strip(_ url: URL) throws -> Int {
        var data = try Data(contentsOf: url)
        var removed = 0
        for slice in slices(data) {
            guard let at = signatureCommand(data, slice: slice) else { continue }
            let size = Int(le32(data, at + 4))
            let magic = le32(data, slice)
            let count = Int(le32(data, slice + 16))
            let total = Int(le32(data, slice + 20))
            let first = slice + (magic == machoMagic64 ? 32 : 28)
            let end = first + total
            guard size >= 8, count > 1, end <= data.count, at + size <= end else { continue }
            let tail = data[data.startIndex + at + size ..< data.startIndex + end]
            data.replaceSubrange(data.startIndex + at ..< data.startIndex + end,
                                 with: tail + Data(repeating: 0, count: size))
            write32le(&data, slice + 16, UInt32(count - 1))
            write32le(&data, slice + 20, UInt32(total - size))
            removed += 1
        }
        guard removed > 0 else { return 0 }
        try data.write(to: url, options: .atomic)
        return removed
    }

    /// The file offset of a slice's signature, from its LC_CODE_SIGNATURE.
    private static func signatureOffset(_ data: Data, slice: Int) -> Int? {
        guard let at = signatureCommand(data, slice: slice) else { return nil }
        let off = slice + Int(le32(data, at + 8))
        return off < data.count ? off : nil
    }

    /// The file offset of a slice's LC_CODE_SIGNATURE load command.
    private static func signatureCommand(_ data: Data, slice: Int) -> Int? {
        var found: Int?
        loadCommands(data, slice: slice) { kind, at in
            if kind == lcCodeSignature, found == nil { found = at }
        }
        return found
    }

    /// Whether a state is one the kernel will refuse.
    private static func isStale(_ state: State) -> Bool {
        if case .stale = state { return true }
        return false
    }

    /// Mach-O's own header fields are little-endian, unlike everything inside a signature.
    private static func write32le(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        guard offset >= 0, offset + 4 <= data.count else { return }
        let i = data.startIndex + offset
        data[i] = UInt8(value & 0xFF)
        data[i + 1] = UInt8((value >> 8) & 0xFF)
        data[i + 2] = UInt8((value >> 16) & 0xFF)
        data[i + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func write32be(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        guard offset >= 0, offset + 4 <= data.count else { return }
        let i = data.startIndex + offset
        data[i] = UInt8((value >> 24) & 0xFF)
        data[i + 1] = UInt8((value >> 16) & 0xFF)
        data[i + 2] = UInt8((value >> 8) & 0xFF)
        data[i + 3] = UInt8(value & 0xFF)
    }

}
