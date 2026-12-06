import CryptoKit
import Foundation

// The music library iPhone OS 1.x and 2.x keep: a binary iTunesDB, written whole.
//
// From 3.1 the device has a MusicLibrary import API and the `itmedia` helper uses it (MusicImport.swift). Before
// that there is no API at all -- iTunes wrote this file over USB and nothing else could add a song, which is why
// adding music used to be refused on those versions.
//
// This is the writer from the Mac app's ITunesDB (LightTouchCore), carried over unchanged apart from two things:
// its reader is left behind (it is only needed to list what iTunes put there, and it wants a parsing library this
// app does not link), and `Crypto` becomes `CryptoKit`, which is the same API on this phone.
//
// Because the reader is not here, the database is rebuilt from this app's own record of what it has added rather
// than appended to. In an emulated device nothing else writes it, so the two amount to the same thing.

enum FirstGenMusic {
    /// Whether this guest keeps its library in the binary database rather than behind the 3.1 import API.
    static func usesBinaryDatabase(major: Int) -> Bool { major <= 2 }

    /// Where the database and the audio live under /var/mobile/Media.
    static let databasePath = "/var/mobile/Media/iTunes_Control/iTunes/iTunesDB"
    static let musicFolder = "/var/mobile/Media/iTunes_Control/Music/F00"
    /// This app's own list of what it has put there, beside the database.
    static let recordPath = "/var/mobile/Media/iTunes_Control/iTunes/LightTouchSongs.plist"

    /// One song or video as the database lists it.
    public struct Track: Sendable, Equatable {
        public init(
            id: UInt32,
            persistentID: UInt64,
            title: String,
            location: String,
            fileType: String,
            kind: String,
            bytes: UInt32,
            milliseconds: UInt32,
            mediaType: UInt32 = Self.audio,
            sampleRate: UInt32 = 44100,
            artist: String? = nil,
            album: String? = nil,
            genre: String? = nil,
            artwork: UInt32? = nil
        ) {
            self.id = id
            self.persistentID = persistentID
            self.title = title
            self.location = location
            self.fileType = fileType
            self.kind = kind
            self.sampleRate = sampleRate
            self.bytes = bytes
            self.milliseconds = milliseconds
            self.mediaType = mediaType
            self.artist = artist
            self.album = album
            self.genre = genre
            self.artwork = artwork
        }
        public var id: UInt32
        public var persistentID: UInt64
        public var title: String
        /// Colon-separated under the Media folder: ":iTunes_Control:Music:F00:LTM0001.mp3".
        public var location: String
        /// The four-character marker: "MP3 ", "M4A ", "M4V ".
        public var fileType: String
        /// The file kind's words: "MPEG audio file".
        public var kind: String
        /// What the file is sampled at. iTunes writes the file's own rate here; this was 44100 whatever the file
        /// was, which is a lie told to the one part of the device that has to decode it.
        public var sampleRate: UInt32
        public var bytes: UInt32
        public var milliseconds: UInt32
        /// libgpod's ITDB_MEDIATYPE: 1 audio, 2 movie, 0x20 music video, 0x40 TV show.
        public var mediaType: UInt32
        public var artist: String?
        public var album: String?
        public var genre: String?
        /// Its cover's image in the ArtworkDB (libgpod's mhii_link; the image's song ID is this track's persistent ID).
        public var artwork: UInt32?

        public static let audio: UInt32 = 1
        public static let movie: UInt32 = 2
    }


    /// iTunes 7.4's database version (libgpod mk_mhbd's table).
    public static let defaultVersion: UInt32 = 0x19

    /// The database, unsigned: tracks (mhsd 1), the master playlist as podcasts' list (3) and the playlists' (2).
    public static func make(
        _ tracks: [Track],
        version: UInt32 = defaultVersion,
        databaseID: UInt64,
        playlistName: String = "Light Touch",
        date: Date = Date()
    ) -> Data {
        let stamp = macTime(date)
        var trackList = Data()
        for track in tracks { trackList += mhit(track, stamp: stamp) }
        let songs = chunk("mhsd", 96, [1], body: chunk("mhlt", 92, [UInt32(tracks.count)], hasTotal: false) + trackList)
        var items = Data()
        for (position, track) in tracks.enumerated() {
            let order = chunk("mhod", 24, [100, 0, 0, UInt32(position), 0, 0, 0, 0], headerOnly: true)
            items += chunk("mhip", 76, [1, 0, 0, track.id, stamp, 0], body: order)
        }
        // mhyp: mhods, items; master flag byte; timestamp; its ID; then the string mhod count (1)
        var playlist = le(UInt32(2)) + le(UInt32(tracks.count)) + Data([1, 0, 0, 0]) + le(stamp) + le(databaseID ^ 1)
        playlist += le(UInt32(0)) + le(UInt16(1)) + le(UInt16(0)) + le(UInt32(0))
        let master = chunk("mhyp", 108, raw: playlist, body: string(1, playlistName) + playlistColumns + items)
        func playlists(_ type: UInt32) -> Data {
            chunk("mhsd", 96, [type], body: chunk("mhlp", 92, [1], hasTotal: false) + master)
        }
        let body = songs + playlists(3) + playlists(2)
        var header = le(UInt32(1)) + le(version) + le(UInt32(3)) + le(databaseID)
        header += le(UInt16(1)) + le(UInt16(0)) + le(databaseID) + le(UInt32(0))  // 0x20: Mac, 0x24
        header += Data(count: 0x46 - 0x30) + Data("en".utf8) + le(databaseID)  // 0x46 language, 0x48 persistent ID
        return chunk("mhbd", 0xF4, raw: header, body: body)
    }

    /// `database` signed with hash58 for the device whose FireWire ID starts with these 8 bytes: hashing scheme 1 at
    /// 0x30, the HMAC at 0x58 (taken with 0x18, 0x32 and 0x58 zeroed, which are then restored).
    public static func signed(_ database: Data, fireWireID: [UInt8]) -> Data {
        precondition(fireWireID.count >= 8 && database.count >= 0x6C)
        var bytes = [UInt8](database)
        bytes.replaceSubrange(0x30..<0x32, with: [1, 0])
        var zeroed = bytes
        for range in [0x18..<0x20, 0x32..<0x46, 0x58..<0x6C] {
            zeroed.replaceSubrange(range, with: repeatElement(0, count: range.count))
        }
        let code = HMAC<Insecure.SHA1>.authenticationCode(for: zeroed, using: SymmetricKey(data: key(fireWireID)))
        bytes.replaceSubrange(0x58..<0x6C, with: Array(code))
        return Data(bytes)
    }

    /// The FireWire ID from lockdown's FairPlayID (or a UDID): its first 16 hex digits as 8 bytes; nil if they aren't.
    public static func fireWireID(_ hex: String) -> [UInt8]? {
        let digits = Array(hex.utf8.prefix(16))
        guard digits.count == 16 else { return nil }
        let bytes = stride(from: 0, to: 16, by: 2).compactMap {
            UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)
        }
        return bytes.count == 8 ? bytes : nil
    }

    /// libgpod's generate_key: the LCM of each pair of ID bytes through AES's S-box and inverse S-box (its table1
    /// and table2), SHA-1'd after 18 fixed bytes.
    static func key(_ id: [UInt8]) -> Data {
        var y: [UInt8] = []
        for i in 0..<4 {
            let (a, b) = (Int(id[i * 2]), Int(id[i * 2 + 1]))
            let lcm = a == 0 || b == 0 ? 1 : a * b / gcd(a, b)
            let (hi, lo) = (lcm >> 8 & 0xFF, lcm & 0xFF)
            y += [sBox[hi], inverseSBox[hi], sBox[lo], inverseSBox[lo]]
        }
        let fixed: [UInt8] = [
            0x67, 0x23, 0xFE, 0x30, 0x45, 0x33, 0xF8, 0x90, 0x99, 0x21, 0x07, 0xC1, 0xD0, 0x12, 0xB2, 0xA1, 0x07, 0x81
        ]
        return Data(Insecure.SHA1.hash(data: fixed + y))
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }

    /// AES's S-box: each byte's inverse in GF(2^8) through the affine map.
    static let sBox: [UInt8] = (0..<256).map { x in
        let v = x == 0 ? 0 : (1..<256).first { gfMultiply(UInt8(x), UInt8($0)) == 1 } ?? 0
        let b = UInt8(v)
        func rotl(_ n: UInt8) -> UInt8 { b << n | b >> (8 - n) }
        return b ^ rotl(1) ^ rotl(2) ^ rotl(3) ^ rotl(4) ^ 0x63
    }

    static let inverseSBox: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for (x, s) in sBox.enumerated() { table[Int(s)] = UInt8(x) }
        return table
    }()

    private static func gfMultiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var (a, b, product) = (a, b, UInt8(0))
        while b != 0 {
            if b & 1 != 0 { product ^= a }
            a = a << 1 ^ (a & 0x80 != 0 ? 0x1B : 0)
            b >>= 1
        }
        return product
    }


    // MARK: - Writing

    private static func mhit(_ track: Track, stamp: UInt32) -> Data {
        var fields = [UInt8](repeating: 0, count: 0x184 - 12)
        func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            fields.replaceSubrange(offset - 12..<offset - 12 + MemoryLayout<T>.size, with: le(value))
        }
        let mhods = [
            (1, track.title), (2, track.location), (3, track.album), (4, track.artist), (5, track.genre),
            (6, track.kind)
        ]
        .compactMap { type, text in text.map { string(UInt32(type), $0) } }
        put(UInt32(mhods.count), at: 0x0C)
        put(track.id, at: 0x10)
        put(UInt32(1), at: 0x14)  // visible
        put(track.fileType.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, at: 0x18)
        put(UInt8(track.fileType == "MP3 " ? 1 : 0), at: 0x1D)
        put(stamp, at: 0x20)
        put(track.bytes, at: 0x24)
        put(track.milliseconds, at: 0x28)
        put(track.sampleRate << 16, at: 0x3C)
        put(stamp, at: 0x68)  // added
        put(track.persistentID, at: 0x70)
        put(track.persistentID, at: 0xA8)
        // libgpod's movie_flag: video before the media type (0xD0) was read
        put(UInt8(track.mediaType == Track.audio ? 0 : 1), at: 0xB1)
        put(track.mediaType, at: 0xD0)
        if let artwork = track.artwork {
            // libgpod's artwork_count and has_artwork (1; 2 is none), then mhii_link; artwork_size (0x80) left 0
            put(UInt16(1), at: 0x7C)
            put(UInt8(1), at: 0xA4)
            put(artwork, at: 0x160)
        }
        return chunk("mhit", 0x184, raw: Data(fields), body: mhods.reduce(Data(), +))
    }

    /// A string mhod: UTF-16LE, as iTunes writes them.
    private static func string(_ type: UInt32, _ text: String) -> Data {
        let utf16 = text.utf16.flatMap { le($0) }
        var mhod = Data("mhod".utf8) + le(UInt32(24)) + le(UInt32(40 + utf16.count)) + le(type) + Data(count: 8)
        mhod += le(UInt32(1)) + le(UInt32(utf16.count)) + le(UInt32(1)) + le(UInt32(0))
        return mhod + Data(utf16)
    }

    /// The master playlist's column settings mhod, iTunes' and libgpod's constant (mk_long_mhod_id_playlist).
    private static let playlistColumns: Data = {
        var words: [UInt32] = [100, 0, 0, 0, 0, 0, 0, 0x010084, 5, 9, 3, 0x120001, 0, 0, 0, 0xC80002, 0, 0, 0]
        words += [0x3C000D, 0, 0, 0, 0x7D0004, 0, 0, 0, 0x7D0003, 0, 0, 0, 0x640008, 0, 0, 0, 0x640017, 1, 0, 0]
        words += [0x500014, 1, 0, 0, 0x7D0015, 1] + repeatElement(0, count: 114)
        return Data("mhod".utf8) + le(UInt32(0x18)) + le(UInt32(0x288)) + words.reduce(Data()) { $0 + le($1) }
    }()

    /// A chunk: tag, header length, its total length (or, `hasTotal` false, the first word), the rest of the header
    /// (`words` or `raw`, from offset 12) zero-padded to `header`, then `body`. `headerOnly`: the words are the whole
    /// chunk past the total.
    private static func chunk(
        _ tag: String,
        _ header: Int,
        _ words: [UInt32] = [],
        raw: Data? = nil,
        body: Data = Data(),
        hasTotal: Bool = true,
        headerOnly: Bool = false
    ) -> Data {
        var rest = raw ?? words.reduce(Data()) { $0 + le($1) }
        if !hasTotal {
            return Data(tag.utf8) + le(UInt32(header)) + rest + Data(count: header - 8 - rest.count) + body
        }
        if headerOnly {
            let total = 12 + rest.count
            return Data(tag.utf8) + le(UInt32(header)) + le(UInt32(max(total, header))) + rest
                + Data(count: max(0, header - total))
        }
        rest += Data(count: max(0, header - 12 - rest.count))
        return Data(tag.utf8) + le(UInt32(header)) + le(UInt32(header + body.count)) + rest + body
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func macTime(_ date: Date) -> UInt32 {
        UInt32(clamping: Int(date.timeIntervalSince1970) + 2_082_844_800)
    }
}

// MARK: - Importing on the device

extension GuestAgent {
    /// Adds `song` to the library of an iPhone OS 1.x or 2.x guest, by writing the database itself.
    ///
    /// There is no import API before 3.1 and no `itmedia` to call: the audio is placed where the Music app looks
    /// and the whole iTunesDB is rewritten from this app's own record of what it has added, which is kept beside
    /// the database. Signing is attempted when the device's identity is known and skipped when it is not -- 1.x
    /// predates the devices that check, and an unsigned database is what iTunes wrote for them.
    /// The device's own identity, for signing the database, or nil to leave it unsigned.
    ///
    /// Where lockdownd keeps its own values, including the ones below. It flattens domain and key into one
    /// string: `-BrickState` for the global domain, `<domain>-<key>` for everything else.
    private static let lockdownArk = "/var/root/Library/Lockdown/data_ark.plist"

    /// A value lockdownd holds, read out of its store. The Mac app asks lockdownd for these over USB
    /// (`services.lockdownValue`); there is no USB here, and the agent is root, so the file answers instead.
    func lockdownValue(_ key: String, domain: String) async -> String? {
        guard let data = await getFile(Self.lockdownArk),
            let ark = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        for name in ["\(domain)-\(key)", "-\(key)", key] {
            if let value = ark[name] as? String, !value.isEmpty { return value }
        }
        // Last resort: any domain at all with this key, since the only thing certain about the flattening is
        // the dash, which `-BrickState` shows.
        for (name, value) in ark where name.hasSuffix("-" + key) {
            if let text = value as? String, !text.isEmpty { return text }
        }
        let shown = ark.keys.filter { $0.localizedCaseInsensitiveContains("itunes") || $0.hasSuffix("ID") }
        log("Lockdown has no \(key): the keys it does have that look related are "
            + (shown.isEmpty ? "none" : shown.sorted().joined(separator: ", ")))
        return nil
    }

    /// The FairPlayID lockdown keeps for iTunes, whose first 8 bytes key hash58. This is what the Mac app reads,
    /// from the same place by a different road.
    ///
    /// It used to return nil on the belief that the hardware here predates the firmware that checks the
    /// signature. It does not: the iPod touch 2G on 2.2.1 checks it, and an unsigned library is simply not
    /// listed -- the songs copy in, the database is written, and Music shows an empty library with nothing
    /// anywhere to say why.
    func firstGenIdentity() async -> String? {
        await lockdownValue("FairPlayID", domain: "com.apple.mobile.iTunes")
    }

    /// Where iPhone OS keeps the database version it expects.
    private static let checkpoint = "/System/Library/Lockdown/Checkpoint.xml"

    /// iPhone OS 2 ships `DBVersion = 4`, which makes MusicLibrary's ReadDulcimerDB demand FairPlay's hash72 and
    /// an `iTunesDB.p7b` beside the library -- neither of which anything but iTunes can produce. Lowering it to 2
    /// tells ReadDulcimerDB to read the plain binary iTunesDB this app writes, which is what 1.x does anyway.
    ///
    /// Straight out of the Mac app (`FirstGenLibrary.ensureLegacyDatabaseVersion`), which has needed it all along.
    /// It changes nothing where the file already says 2 or less, and lockdownd is restarted so it reads the new
    /// value rather than the one it loaded at boot.
    func ensureLegacyDatabaseVersion() async {
        guard let data = await getFile(Self.checkpoint),
            var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            log("Music: couldn\u{2019}t read \(Self.checkpoint), so the database version is whatever it was.")
            return
        }
        let was = (plist["DBVersion"] as? NSNumber)?.intValue ?? 0
        guard was > 2 else { return }

        // Checkpoint.xml cannot be the test on its own: its write fails (error 5) on a stock 2.2.1, so it says 4
        // forever, and deciding from it alone rewrote lockdownd's store and restarted lockdownd on every song
        // imported. lockdownd's override is what it actually goes by, so a 2 already there means this is done.
        if let data = await getFile(Self.lockdownArk),
            let ark = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let set = (ark["com.apple.mobile.iTunes-DBVersion"] as? NSNumber)?.intValue, set <= 2 {
            return
        }

        // Two ways to say it, because the obvious one does not work here. Checkpoint.xml holds the defaults
        // lockdownd starts from, and writing it back came out as "Put failed: error 5 (Input/output error)" on a
        // stock 2.2.1 -- that file will not be overwritten in place whatever the agent is allowed to do.
        //
        // data_ark.plist is lockdownd's own store of changed values, and it is the file that overrides those
        // defaults: it is exactly what a value set over USB lands in, and the brick flag is already written there
        // every time a device is rescued, so it is known to take a write and to be read at the next start.
        var arkWritten = false
        if let data = await getFile(Self.lockdownArk),
            var ark = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            ark["com.apple.mobile.iTunes-DBVersion"] = 2
            if let out = try? PropertyListSerialization.data(fromPropertyList: ark, format: .binary, options: 0),
                await putData(out, guestPath: Self.lockdownArk, mode: "0600") {
                _ = await chown(uid: 0, gid: 0, path: Self.lockdownArk)
                arkWritten = true
            }
        }

        plist["DBVersion"] = 2
        var fileWritten = false
        if let out = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            fileWritten = await putData(out, guestPath: Self.checkpoint, mode: "0644")
        }

        guard arkWritten || fileWritten else {
            log("Music: DBVersion is \(was) and neither \(Self.checkpoint) nor lockdown\u{2019}s own store would "
                + "take the change, so this device will refuse the library. \(lastLog)")
            return
        }
        _ = await sync()
        log("Music: DBVersion was \(was), which makes this device demand a FairPlay-signed library. Set to 2 in "
            + (arkWritten && fileWritten ? "both lockdown\u{2019}s store and Checkpoint.xml"
               : arkWritten ? "lockdown\u{2019}s own store (Checkpoint.xml would not take it)"
               : "Checkpoint.xml") + ", so it reads the one this app writes. Restarting lockdownd.")
        _ = await run(["/bin/launchctl", "stop", "com.apple.mobile.lockdown"], timeout: 20)
    }

    func importSongFirstGen(_ song: PreparedSong, progress: @escaping (String) -> Void) async throws -> String {
        let tags = (try? PropertyListSerialization.propertyList(
            from: Data(contentsOf: song.metadata), format: nil) as? [String: Any]) ?? [:]
        let ext = song.audio.pathExtension.lowercased()
        let marker: String
        let kind: String
        switch ext {
        case "mp3":          marker = "MP3 "; kind = "MPEG audio file"
        case "m4a", "aac":   marker = "M4A "; kind = "AAC audio file"
        case "wav":          marker = "WAV "; kind = "WAV audio file"
        case "aif", "aiff":  marker = "AIFF"; kind = "AIFF audio file"
        default:
            throw InstallFailure(message: "\(ext.uppercased()) files can't be added to iPhone OS \(guestVersion ?? "1").")
        }

        progress("Preparing \(song.title)\u{2026}")
        // runHelper runs lt-mkdirs in the guest, which has to be there first. The 3.1+ path does this too.
        try await ensureHelper()
        // And the device has to be willing to read a library of this kind at all before one is written.
        await ensureLegacyDatabaseVersion()
        // Every level, in order. lt-mkdirs is mkdir(2) once per path and nothing more -- it does not make parents,
        // and it ignores its errors and exits 0 so that setting the owner of files that already exist is not an
        // error either. With "Music" missing from this list, mkdir of "Music/F00" failed with ENOENT, said nothing,
        // and the first part of the song landed on a folder that was never there:
        //     putpart failed at 258047: error 2 (No such file or directory)
        // iTunes_Control is made by the first iTunes sync, which no device here has ever had, so on a fresh guest
        // none of these exist and all four have to be asked for.
        try await runHelper(uid: 501, gid: 501,
                            paths: ["/var/mobile/Media/iTunes_Control",
                                    "/var/mobile/Media/iTunes_Control/iTunes",
                                    "/var/mobile/Media/iTunes_Control/Music",
                                    FirstGenMusic.musicFolder,
                                    FirstGenArtwork.folder],
                            what: "make the music folders")
        // And proof that they are there. lt-mkdirs cannot report a failure -- it exits 0 whatever happened -- so
        // without this the next thing to notice a missing folder is the song copy, three megabytes later, with
        // only an errno to say why. A file that can be made and taken away again says the folder exists and is
        // writable, which is everything the rest of this needs. One byte rather than none, so that an agent that
        // treats an empty body as nothing to do cannot answer yes to a question that was never asked.
        let probe = FirstGenMusic.musicFolder + "/.ltm-folder"
        guard await putData(Data([0x2E]), guestPath: probe, mode: "0644") else {
            throw InstallFailure(message: "The device wouldn\u{2019}t make its music folders "
                + "(\(FirstGenMusic.musicFolder)), so there is nowhere to put \(song.title).")
        }
        _ = await unlink(path: probe)

        // This app's own record of what it has put there: the database is rebuilt from it every time.
        var songs: [[String: Any]] = []
        if let data = await getFile(FirstGenMusic.recordPath),
           let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] {
            songs = list
        }
        let index = songs.count + 1
        let name = String(format: "LTM%04d.%@", index, ext)
        let guestAudio = FirstGenMusic.musicFolder + "/" + name

        let bytes = (try? FileManager.default.attributesOfItem(atPath: song.audio.path)[.size] as? NSNumber)?
            .uint32Value ?? 0
        guard await putFile(localURL: song.audio, guestPath: guestAudio, mode: "0644", progress: { sent, total in
            let percent = total > 0 ? Int(Double(sent) / Double(total) * 100) : 0
            progress("Copying \(song.title)\u{2026} \(percent)%")
        }) else {
            throw InstallFailure(message: "Copying \(song.title) into the device failed. \(lastLog)")
        }
        try await runHelper(uid: 501, gid: 501, paths: [guestAudio], what: "give the song to the Music app")

        // The cover, the way the Mac app does it on these versions (FirstGenLibrary): three thumbnails as raw pixels
        // in .ithmb files and an ArtworkDB naming them. A cover that cannot be drawn costs the song nothing.
        var art: (id: UInt32, thumbnails: [[String: Any]])?
        if let cover = song.artwork, let picture = try? FirstGenArtwork.picture(at: cover) {
            let used = songs.compactMap { ($0["art"] as? NSNumber)?.uint32Value }
            let id = (used.max() ?? FirstGenArtwork.firstArtworkID - 1) + 1
            var thumbnails: [[String: Any]] = []
            var paths: [String] = []
            for format in FirstGenArtwork.artworkFormats {
                let name = "F\(format.id)_\(id).ithmb"
                guard let drawn = try? FirstGenArtwork.pixels(
                        of: picture, in: format, file: ":" + name, offset: 0),
                    await putData(drawn.0, guestPath: FirstGenArtwork.folder + "/" + name, mode: "0644")
                else { thumbnails = []; break }
                thumbnails.append(drawn.1.record)
                paths.append(FirstGenArtwork.folder + "/" + name)
            }
            if !thumbnails.isEmpty {
                try? await runHelper(uid: 501, gid: 501, paths: paths, what: "give the cover to the Music app")
                art = (id, thumbnails)
            } else {
                log("Music: the cover for \(song.title) couldn\u{2019}t be written; the song goes in without it.")
            }
        }

        songs.append([
            "name": name,
            "title": (tags["title"] as? String) ?? song.title,
            "artist": (tags["artist"] as? String) ?? "",
            "album": (tags["album"] as? String) ?? "",
            "genre": (tags["genre"] as? String) ?? "",
            "kind": kind,
            "marker": marker,
            "bytes": NSNumber(value: bytes),
            "rate": NSNumber(value: UInt32(clamping: (tags["sample_rate"] as? Int) ?? 44100)),
            "ms": NSNumber(value: UInt32(clamping: Int((tags["duration_ms"] as? Double) ?? 0))),
        ])
        if let art {
            songs[songs.count - 1]["art"] = NSNumber(value: art.id)
            songs[songs.count - 1]["thumbs"] = art.thumbnails
        }

        progress("Adding \(song.title) to Music\u{2026}")
        var tracks: [FirstGenMusic.Track] = songs.enumerated().map { position, entry in
            let file = (entry["name"] as? String) ?? ""
            func text(_ key: String) -> String? {
                let value = (entry[key] as? String) ?? ""
                return value.isEmpty ? nil : value
            }
            return FirstGenMusic.Track(
                id: UInt32(position + 1),
                // Stable, and distinct per song: the library keys everything off this.
                persistentID: 0x4C54_4D00_0000_0000 | UInt64(position + 1),
                title: (entry["title"] as? String) ?? file,
                location: ":iTunes_Control:Music:F00:" + file,
                fileType: (entry["marker"] as? String) ?? "MP3 ",
                kind: (entry["kind"] as? String) ?? "MPEG audio file",
                bytes: (entry["bytes"] as? NSNumber)?.uint32Value ?? 0,
                milliseconds: (entry["ms"] as? NSNumber)?.uint32Value ?? 0,
                sampleRate: (entry["rate"] as? NSNumber)?.uint32Value ?? 44100,
                artist: text("artist"), album: text("album"), genre: text("genre"),
                artwork: (entry["art"] as? NSNumber)?.uint32Value
            )
        }
        // The covers' database goes first, as upstream writes it: a track naming a cover the database does not
        // hold yet is the one ordering that can show a broken image.
        let covers: [FirstGenArtwork.Image] = zip(songs, tracks).compactMap { entry, track in
            guard let id = track.artwork,
                let thumbs = (entry["thumbs"] as? [[String: Any]])?.compactMap(FirstGenArtwork.Thumbnail.init(record:)),
                !thumbs.isEmpty
            else { return nil }
            return FirstGenArtwork.Image(id: id, songID: track.persistentID, thumbnails: thumbs)
        }
        if !covers.isEmpty {
            if await putData(FirstGenArtwork.make(covers), guestPath: FirstGenArtwork.databasePath, mode: "0644") {
                try? await runHelper(uid: 501, gid: 501, paths: [FirstGenArtwork.databasePath],
                                     what: "hand the covers to the Music app")
                log("ArtworkDB now holds \(covers.count) cover(s)")
            } else {
                // No track may name a cover the device has no record of.
                for i in tracks.indices { tracks[i].artwork = nil }
                log("Music: the covers\u{2019} database couldn\u{2019}t be written; songs go in without covers.")
            }
        }
        var database = FirstGenMusic.make(tracks, databaseID: 0x4C54_4D44_4200_0001)
        if let hex = await firstGenIdentity(), let id = FirstGenMusic.fireWireID(hex) {
            database = FirstGenMusic.signed(database, fireWireID: id)
            log("iTunesDB signed (hash58) for \(hex.prefix(16))")
        } else {
            log("iTunesDB left unsigned: this device has no FairPlayID to sign it with. Where the device checks "
                + "the signature, Music will show an empty library.")
        }
        guard await putData(database, guestPath: FirstGenMusic.databasePath, mode: "0644") else {
            throw InstallFailure(message: "Writing the music library failed. \(lastLog)")
        }
        if let record = try? PropertyListSerialization.data(
            fromPropertyList: songs, format: .binary, options: 0) {
            _ = await putData(record, guestPath: FirstGenMusic.recordPath, mode: "0644")
        }
        try await runHelper(uid: 501, gid: 501,
                            paths: [FirstGenMusic.databasePath, FirstGenMusic.recordPath],
                            what: "hand the library to the Music app")
        log("first-gen library now lists \(tracks.count) song(s)")
        return song.title
    }
}
