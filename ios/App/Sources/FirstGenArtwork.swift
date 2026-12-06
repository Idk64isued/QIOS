import CoreGraphics
import Foundation
import ImageIO

// Song covers on iPhone OS 1.x and 2.x: iTunes' image database ("mhfd") at iTunes_Control/Artwork/ArtworkDB, which
// MusicLibrary reads (ReadITImageDB), and beside it each cover's thumbnails as raw pixels in .ithmb files, one file
// per format.
//
// This is the writer half of the Mac app's PhotoDatabase (LightTouchCore/Features/PhotoDatabase.swift), carried over
// unchanged. Its reader is left behind because it wants a parsing library this app does not link, and because the
// library here is rebuilt from this app's own record of what it added rather than read back -- the same choice
// FirstGenMusic makes for the iTunesDB. Upstream has done covers this way on 1.x all along; this app had concluded,
// wrongly, that it didn't, from reading only its USB media sync.

enum FirstGenArtwork {
    /// Where the database and its thumbnail files live.
    static let folder = "/var/mobile/Media/iTunes_Control/Artwork"
    static let databasePath = folder + "/ArtworkDB"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// One of the device's image formats (Checkpoint.xml's ImageSpecifications): 16-bit "L555" pixels, little-endian
    /// RGB 5-5-5 with the top bit set, each row padded to 16 bytes.
    struct Format: Sendable, Equatable {
        let id: UInt32
        let width: Int
        let height: Int
        /// Filled, cut to the format's shape; otherwise fitted inside it with white about it.
        let cropped: Bool
        var rowBytes: Int { (width * 2 + 15) / 16 * 16 }
        var imageSize: Int { rowBytes * height }
    }

    /// The cover formats MusicLibrary's GetPurplePredefinediTunesFormat lays out plainly (libgpod's
    /// ipod_touch_1_cover_art_info; 3001 to 3003 are stored in its recursive tiling and left out): Now Playing's 320,
    /// the lists' 55 and 88. Music takes the best of those a cover has.
    static let artworkFormats = [
        Format(id: 3005, width: 320, height: 320, cropped: true),
        Format(id: 3006, width: 55, height: 55, cropped: true),
        Format(id: 3007, width: 88, height: 88, cropped: true)
    ]

    /// libgpod's first cover ID (ipod_artwork_db_set_ids).
    static let firstArtworkID: UInt32 = 0x64

    /// One image's copy in one format: which .ithmb (`file` as the database names it, ":F3005_100.ithmb") and where,
    /// and the picture's size inside the format's, padding included.
    struct Thumbnail: Sendable, Equatable {
        var format: UInt32
        var file: String
        var offset: UInt32
        var size: UInt32
        var verticalPadding: Int16
        var horizontalPadding: Int16
        var height: Int16
        var width: Int16

        /// As this app keeps it in its own record, so the database can be written again without the pixels.
        var record: [String: Any] {
            ["format": NSNumber(value: format), "file": file, "offset": NSNumber(value: offset),
             "size": NSNumber(value: size), "vpad": NSNumber(value: verticalPadding),
             "hpad": NSNumber(value: horizontalPadding), "height": NSNumber(value: height),
             "width": NSNumber(value: width)]
        }

        init(format: UInt32, file: String, offset: UInt32, size: UInt32, verticalPadding: Int16,
             horizontalPadding: Int16, height: Int16, width: Int16) {
            self.format = format
            self.file = file
            self.offset = offset
            self.size = size
            self.verticalPadding = verticalPadding
            self.horizontalPadding = horizontalPadding
            self.height = height
            self.width = width
        }

        init?(record: [String: Any]) {
            guard let format = (record["format"] as? NSNumber)?.uint32Value,
                let file = record["file"] as? String,
                let size = (record["size"] as? NSNumber)?.uint32Value
            else { return nil }
            self.format = format
            self.file = file
            self.offset = (record["offset"] as? NSNumber)?.uint32Value ?? 0
            self.size = size
            self.verticalPadding = (record["vpad"] as? NSNumber)?.int16Value ?? 0
            self.horizontalPadding = (record["hpad"] as? NSNumber)?.int16Value ?? 0
            self.height = (record["height"] as? NSNumber)?.int16Value ?? 0
            self.width = (record["width"] as? NSNumber)?.int16Value ?? 0
        }
    }

    struct Image: Sendable, Equatable {
        var id: UInt32
        /// The cover's track: its persistent ID.
        var songID: UInt64
        var thumbnails: [Thumbnail]
    }

    /// The database: every image (mhsd 1), an empty album list (2; an ArtworkDB has no master album), the formats (3).
    static func make(_ images: [Image], formats: [Format] = artworkFormats) -> Data {
        let items = images.map(mhii).reduce(Data(), +)
        let list = chunk("mhsd", 0x60, [1], body: chunk("mhli", 0x5C, [UInt32(images.count)], hasTotal: false) + items)
        let albums = chunk("mhsd", 0x60, [2], body: chunk("mhla", 0x5C, [0], hasTotal: false))
        let files = formats.map { chunk("mhif", 0x7C, [0, $0.id, UInt32($0.imageSize)]) }.reduce(Data(), +)
        let list3 = chunk(
            "mhsd", 0x60, [3], body: chunk("mhlf", 0x5C, [UInt32(formats.count)], hasTotal: false) + files)
        // past every record ID
        let next = (images.map(\.id).max() ?? firstArtworkID - 1) + 1
        // mhfd: unknown, 2 (iTunes 4.9 on), three lists, unknown, the next ID, then 2 in the first flag byte (0x30)
        let header = le(UInt32(0)) + le(UInt32(2)) + le(UInt32(3)) + le(UInt32(0)) + le(next) + Data(count: 16)
        return chunk("mhfd", 0x84, raw: header + Data([2]), body: list + albums + list3)
    }

    /// The picture in `url` (anything ImageIO reads: JPEG, PNG, CMYK, ICC-tagged, grayscale -- it is redrawn into
    /// plain RGB here, so none of that reaches the device).
    static func picture(at url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let picture = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw Failure(message: "This cover couldn\u{2019}t be read.") }
        return picture
    }

    /// `image` drawn in `format` as the .ithmb holds it, with the thumbnail record for it at `offset` in `file`:
    /// filled and centered where the format is cropped, fitted and centered on white where it isn't.
    static func pixels(of image: CGImage, in format: Format, file: String, offset: UInt32) throws -> (Data, Thumbnail) {
        let (width, height) = (image.width, image.height)
        guard width > 0, height > 0 else { throw Failure(message: "This cover is empty.") }
        let fill = Double(format.width) / Double(width) > Double(format.height) / Double(height)
        let scale =
            format.cropped == fill
            ? Double(format.width) / Double(width) : Double(format.height) / Double(height)
        let drawn = (
            width: min(format.width, Int((Double(width) * scale).rounded())),
            height: min(format.height, Int((Double(height) * scale).rounded()))
        )
        let padding = (horizontal: (format.width - drawn.width) / 2, vertical: (format.height - drawn.height) / 2)
        guard
            let context = CGContext(
                data: nil,
                width: format.width,
                height: format.height,
                bitsPerComponent: 8,
                bytesPerRow: format.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else { throw Failure(message: "The cover couldn\u{2019}t be prepared.") }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: format.width, height: format.height))
        context.interpolationQuality = .high
        // centered: a cropped format's overhang is cut equally from both sides
        let size = (width: Double(width) * scale, height: Double(height) * scale)
        context.draw(
            image,
            in: CGRect(
                x: (Double(format.width) - size.width) / 2,
                y: (Double(format.height) - size.height) / 2,
                width: size.width,
                height: size.height
            )
        )
        guard let rgbx = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw Failure(message: "The cover couldn\u{2019}t be prepared.")
        }
        var data = Data(count: format.imageSize)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt16.self)
            for y in 0..<format.height {
                for x in 0..<format.rowBytes / 2 {
                    // the row's padding white, as libgpod's back color
                    let p = x < format.width ? rgbx + (y * format.width + x) * 4 : nil
                    let (r, g, b) = p.map { (UInt16($0[0]), UInt16($0[1]), UInt16($0[2])) } ?? (255, 255, 255)
                    out[y * format.rowBytes / 2 + x] = (0x8000 | (r >> 3) << 10 | (g >> 3) << 5 | b >> 3).littleEndian
                }
            }
        }
        let thumbnail = Thumbnail(
            format: format.id,
            file: file,
            offset: offset,
            size: UInt32(format.imageSize),
            verticalPadding: Int16(padding.vertical),
            horizontalPadding: Int16(padding.horizontal),
            height: Int16(padding.vertical + drawn.height),
            width: Int16(padding.horizontal + drawn.width)
        )
        return (data, thumbnail)
    }

    // MARK: - Writing

    private static func mhii(_ image: Image) -> Data {
        // children, its ID, its song ID, then rating, dates and size, all 0
        let fields = le(UInt32(image.thumbnails.count)) + le(image.id) + le(image.songID)
        let thumbnails = image.thumbnails.map { thumbnail in
            var fields = le(UInt32(1)) + le(thumbnail.format) + le(thumbnail.offset) + le(thumbnail.size)
            fields += le(thumbnail.verticalPadding) + le(thumbnail.horizontalPadding)
            fields += le(thumbnail.height) + le(thumbnail.width)
            let mhni = chunk("mhni", 0x4C, raw: fields, body: fileName(thumbnail.file))
            return container(mhni)
        }
        return chunk("mhii", 0x98, raw: fields, body: thumbnails.reduce(Data(), +))
    }

    /// An mhod type 2, holding one mhni.
    private static func container(_ mhni: Data) -> Data {
        Data("mhod".utf8) + le(UInt32(24)) + le(UInt32(24 + mhni.count)) + le(UInt16(2)) + Data(count: 10) + mhni
    }

    /// An mhod type 3, a file name: UTF-16LE, as libgpod writes them for little-endian devices.
    private static func fileName(_ text: String) -> Data {
        string(3, Data(text.utf16.flatMap { le($0) }), encoding: 2)
    }

    /// libgpod's ArtworkDB_MhodHeaderString: header length 24, the type's 16 bits, its padding's length, the string's
    /// length at 24, its encoding at 28, the string at 36, padded to 4 bytes.
    private static func string(_ type: UInt16, _ bytes: Data, encoding: UInt8) -> Data {
        let padding = (4 - (36 + bytes.count) % 4) % 4
        var mhod = Data("mhod".utf8) + le(UInt32(24)) + le(UInt32(36 + bytes.count + padding)) + le(type)
        mhod += Data([0, UInt8(padding)]) + Data(count: 8) + le(UInt32(bytes.count)) + Data([encoding, 0, 0, 0])
        return mhod + Data(count: 4) + bytes + Data(count: padding)
    }

    /// A chunk: tag, header length, its total length (or, `hasTotal` false, the first word), the rest of the header
    /// (`words` or `raw`, from offset 12) zero-padded to `header`, then `body`.
    private static func chunk(
        _ tag: String,
        _ header: Int,
        _ words: [UInt32] = [],
        raw: Data? = nil,
        body: Data = Data(),
        hasTotal: Bool = true
    ) -> Data {
        var rest = raw ?? words.reduce(Data()) { $0 + le($1) }
        if !hasTotal {
            return Data(tag.utf8) + le(UInt32(header)) + rest + Data(count: header - 8 - rest.count) + body
        }
        rest += Data(count: max(0, header - 12 - rest.count))
        return Data(tag.utf8) + le(UInt32(header)) + le(UInt32(header + body.count)) + rest + body
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
