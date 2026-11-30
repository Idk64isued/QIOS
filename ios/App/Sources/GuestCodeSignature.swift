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

    /// Replaces the signature of every slice whose pages no longer match with an ad-hoc one that does.
    /// Returns how many slices were re-signed; 0 when there was nothing to do or it could not be done.
    @discardableResult
    nonisolated static func resign(_ url: URL, force: Bool = false) throws -> Int {
        var data = try Data(contentsOf: url)
        let places = slices(data)
        var done = 0
        // Back to front: a slice that has to grow moves everything after it, and in a fat binary that would move
        // the next slice away from the offset its fat header gives. Nothing here grows a fat slice (see below),
        // but working backwards keeps the offsets this loop reads correct whatever happens.
        for slice in places.sorted(by: >) {
            var kind: UInt8?
            guard let command = signatureCommand(data, slice: slice),
                let at = signatureOffset(data, slice: slice),
                force || isStale(check(data, slice: slice, signatureAt: at, hashType: &kind))
            else { continue }
            let was = Int(le32(data, command + 12))
            let identifier = oldIdentifier(data, signatureAt: at) ?? "halcyon"
            let entitlements = oldEntitlements(data, signatureAt: at)
            let made = adHocSignature(
                over: data[data.startIndex + slice ..< data.startIndex + at],
                identifier: identifier, entitlements: entitlements)
            if made.count <= was {
                // It fits where the old one was, which is the ordinary case: the part being dropped is the CMS
                // blob that vouched for the old hashes, and it is bigger than anything being added.
                data.replaceSubrange(
                    data.startIndex + at ..< data.startIndex + at + was,
                    with: made + Data(repeating: 0, count: was - made.count))
            } else if places.count == 1, at + was == data.count {
                // A thin binary whose signature is the last thing in the file: the file can simply get longer,
                // and __LINKEDIT, which is the segment the signature sits inside, is told it has.
                //
                // Both of those are written in the first page of the file, which is a page the signature hashes.
                // So they go in first and the signature is made again over what they left -- a signature made
                // before them would describe a header that no longer exists, which is the very fault this is
                // here to mend. Its length depends only on how much it covers, and that does not change.
                write32(&data, command + 12, UInt32(made.count))
                guard growLinkedit(&data, slice: slice, to: at + made.count) else {
                    write32(&data, command + 12, UInt32(was))
                    continue
                }
                let again = adHocSignature(
                    over: data[data.startIndex + slice ..< data.startIndex + at],
                    identifier: identifier, entitlements: entitlements)
                guard again.count == made.count else { continue }
                data.replaceSubrange(data.startIndex + at ..< data.endIndex, with: again)
            } else {
                continue   // a fat slice that would have to grow: everything after it would move. Left alone.
            }
            done += 1
        }
        guard done > 0 else { return 0 }
        try data.write(to: url, options: .atomic)
        return done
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

    /// The blob of the given kind inside the SuperBlob at `base`, whole, with its own header.
    private static func blob(_ data: Data, at base: Int, magic: UInt32) -> Data? {
        guard be32(data, base) == superBlobMagic else { return nil }
        let count = Int(be32(data, base + 8))
        guard count > 0, count <= 64 else { return nil }
        for i in 0..<count {
            let start = base + Int(be32(data, base + 12 + i * 8 + 4))
            guard be32(data, start) == magic else { continue }
            let length = Int(be32(data, start + 4))
            guard length >= 8, start + length <= data.count else { return nil }
            return data[data.startIndex + start ..< data.startIndex + start + length]
        }
        return nil
    }

    /// The identifier the old CodeDirectory named, so the new one can say the same thing.
    private static func oldIdentifier(_ data: Data, signatureAt base: Int) -> String? {
        guard let cd = blob(data, at: base, magic: codeDirectoryMagic) else { return nil }
        let bytes = [UInt8](cd)
        let offset = Int(be32(cd, 20))
        guard offset > 0, offset < bytes.count else { return nil }
        var end = offset
        while end < bytes.count, bytes[end] != 0 { end += 1 }
        return String(bytes: bytes[offset..<end], encoding: .utf8)
    }

    /// The entitlements the app was signed with, carried across unread. An app that had none gets none.
    private static func oldEntitlements(_ data: Data, signatureAt base: Int) -> Data? {
        guard let ents = blob(data, at: base, magic: 0xFADE_7171), ents.count > 8 else { return nil }
        return Data(ents.dropFirst(8))
    }

    /// An ad-hoc signature over `image`, laid out as `ldid -S` lays one out and as build.py makes the helpers':
    /// a SuperBlob of a CodeDirectory (SHA-1 of each 4 KiB page, and of the entitlements and requirements in
    /// their special slots), an empty requirements set, and the entitlements.
    private static func adHocSignature(over image: Data, identifier: String, entitlements: Data?) -> Data {
        func be(_ values: [UInt32]) -> Data {
            var out = Data()
            for v in values { out.append(contentsOf: [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF),
                                                      UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
            return out
        }
        func sha1(_ d: Data) -> Data { Data(Insecure.SHA1.hash(data: d)) }

        // Entitlements only if the app had them. Adding an empty set where there was none would make this
        // signature bigger than the one it replaces, which is the one case that cannot be written back in place.
        let ents = entitlements.map { be([0xFADE_7171, UInt32(8 + $0.count)]) + $0 }
        let reqs = be([0xFADE_0C01, 12, 0])
        var ident = Data(identifier.utf8); ident.append(0)

        let page = 4096
        var pages: [Data] = []
        var at = 0
        while at < image.count {
            let to = min(at + page, image.count)
            pages.append(Data(image[image.startIndex + at ..< image.startIndex + to]))
            at = to
        }
        // Slots -5 to -1: entitlements, application, resource directory, bundle, requirements. Only the two this
        // signature has anything to say about are filled in; the rest are the zeroes that mean "not present".
        var special = [Data](repeating: Data(repeating: 0, count: 20), count: 5)
        if let ents { special[0] = sha1(ents) }   // -5
        special[3] = sha1(reqs)                   // -2
        var hashes = Data()
        for s in special { hashes += s }
        for p in pages { hashes += sha1(p) }

        let headerLength = 44
        let identOffset = headerLength
        let hashOffset = identOffset + ident.count + 5 * 20
        let length = hashOffset + 20 * pages.count
        var cd = be([codeDirectoryMagic, UInt32(length), 0x0002_0001, 0,
                     UInt32(hashOffset), UInt32(identOffset), 5, UInt32(pages.count), UInt32(image.count)])
        cd.append(contentsOf: [20, 1, 0, 12])   // hash size, SHA-1, no platform, 4 KiB pages
        cd += be([0])                           // spare2
        cd += ident + hashes

        var blobs: [(UInt32, Data)] = [(0, cd), (2, reqs)]
        if let ents { blobs.append((5, ents)) }
        var index = Data(), payload = Data()
        let first = 12 + 8 * blobs.count
        for (kind, body) in blobs {
            index += be([kind, UInt32(first + payload.count)])
            payload += body
        }
        var out = be([superBlobMagic, UInt32(12 + index.count + payload.count), UInt32(blobs.count)])
            + index + payload
        out += Data(repeating: 0, count: (16 - out.count % 16) % 16)
        return out
    }

    /// Tells __LINKEDIT, the segment a signature lives at the end of, that the file now reaches `end`.
    private static func growLinkedit(_ data: inout Data, slice: Int, to end: Int) -> Bool {
        // A 64-bit slice is an arm64 one and nothing emulated here runs those, so only LC_SEGMENT is handled.
        guard le32(data, slice) == machoMagic32 else { return false }
        // Found first and written afterwards: the search reads the same buffer the write changes.
        var segment: Int?
        loadCommands(data, slice: slice) { kind, at in
            guard kind == 0x01, segment == nil else { return }   // LC_SEGMENT
            let name = data[data.startIndex + at + 8 ..< data.startIndex + at + 24]
            if String(decoding: name.prefix { $0 != 0 }, as: UTF8.self) == "__LINKEDIT" { segment = at }
        }
        guard let at = segment else { return false }
        let fileOffset = Int(le32(data, at + 32))
        let size = UInt32(max(0, end - fileOffset))
        write32(&data, at + 28, size)   // vmsize
        write32(&data, at + 36, size)   // filesize
        return true
    }

    /// Whether a state is one the kernel will refuse.
    private static func isStale(_ state: State) -> Bool {
        if case .stale = state { return true }
        return false
    }

    private static func write32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        guard offset >= 0, offset + 4 <= data.count else { return }
        let i = data.startIndex + offset
        data[i] = UInt8(value & 0xFF)
        data[i + 1] = UInt8((value >> 8) & 0xFF)
        data[i + 2] = UInt8((value >> 16) & 0xFF)
        data[i + 3] = UInt8((value >> 24) & 0xFF)
    }
}
