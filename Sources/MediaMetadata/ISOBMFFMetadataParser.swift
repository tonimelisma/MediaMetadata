import Foundation

private let isoParserName = "MediaMetadata.ISOBMFFMetadataParser"
private let mdtaMetadataKeysOfInterest: Set<String> = Set([
    "com.android.manufacturer",
    "com.android.model",
    "com.apple.quicktime.camera.lens_model",
    "com.apple.quicktime.content.identifier",
    "com.apple.quicktime.creationdate",
    "com.apple.quicktime.location.date",
    "com.apple.quicktime.location.ISO6709",
    "com.apple.quicktime.make",
    "com.apple.quicktime.model",
    "samsung.android.utc_offset",
]).union(QuickTimeExposureKey.keys)

struct ISOBMFFMetadataParser {
    static let quickTimeEpoch = Date(timeIntervalSince1970: -2_082_844_800)
    private static let maxMetadataPayloadLength = 1_048_576
    /// A `logs` identifier is a short reverse-DNS string; anything longer is not one.
    private static let maxLogTransferFunctionLength: UInt64 = 256
    /// The fixed fields of a visual sample entry before its child boxes.
    private static let visualSampleEntryHeaderLength: UInt64 = 78
    /// The fixed fields of any sample entry before its child boxes (reserved, data-reference index).
    private static let sampleEntryHeaderLength: UInt64 = 8
    /// How much of a timed-metadata sample is read. RDD 18's Lens and Camera Unit sets lead
    /// Sony's 19,456-byte samples and end within 400 bytes; Apple's `mebx` samples are a few
    /// items. A set or item beyond this is not read.
    private static let maxTimedSampleReadLength: UInt64 = 4096
    /// Sample-table bounds: a `stsc` run list or a `mebx` key table longer than this is not read.
    private static let maxSampleToChunkEntries: UInt32 = 100_000
    private static let maxMebxKeys = 1_000
    private static let sonyUSMTUUID: [UInt8] = [
        0x55, 0x53, 0x4D, 0x54, 0x21, 0xD2, 0x4F, 0xCE,
        0xBB, 0x88, 0x69, 0x5C, 0xFA, 0xC9, 0xC7, 0x40,
    ]

    private struct Box {
        let start: UInt64
        let size: UInt64
        let typeBytes: [UInt8]
        let headerSize: UInt64

        var type: String {
            String(bytes: typeBytes, encoding: .isoLatin1) ?? ""
        }

        var payloadStart: UInt64 {
            start + headerSize
        }

        var end: UInt64 {
            start + size
        }

        var payloadLength: UInt64 {
            end - payloadStart
        }
    }

    private struct ItemExtent {
        let offset: UInt64
        let length: UInt64
    }

    /// A HEIF transformative item property (`irot`/`imir`) and where its payload byte
    /// lives, held as evidence until the primary item's associations are resolved.
    private struct HEIFTransformProperty: Equatable {
        enum Kind: Equatable {
            /// `irot`: rotation of `angle` × 90° in the anticlockwise direction (`angle` is 0...3).
            case rotation(UInt8)
            /// `imir`: mirror along an axis — 0 exchanges top and bottom, 1 exchanges left
            /// and right (ISO/IEC 23008-12 §6.5.12, 2022 edition; verified against ImageIO).
            case mirror(UInt8)
        }
        let kind: Kind
        let byteRange: Range<UInt64>?
    }

    private struct GoProMetadata {
        var creationEpoch: UInt64?
        var timeZoneMinutes: Int?
        var model: String?
        var serialNumber: String?
    }

    private enum CameraField {
        case make
        case model
        case lensModel
        case serialNumber
    }

    private let source: MediaByteSource
    private let fileExtension: String
    /// The most timed-metadata samples read from one track (``VideoExposure/defaultSampleLimit``).
    private let exposureSampleLimit: Int
    private var brand: String?
    private var findings: [MetadataFinding] = []
    private var timestamps: [CaptureTimestampCandidate] = []
    private var locations: [CaptureLocationCandidate] = []
    private var camera: CameraMetadata?
    private var diagnostics: [MetadataDiagnostic] = []
    private var exifItemIDs = Set<UInt32>()
    private var itemExtents: [UInt32: [ItemExtent]] = [:]
    private var primaryItemID: UInt32?
    private var heifTransformProperties: [Int: HEIFTransformProperty] = [:]
    private var heifImageExtents: [Int: (width: Int, height: Int)] = [:]
    private var heifItemPropertyAssociations: [UInt32: [Int]] = [:]
    private var rawVideo = RawVideoInfo()
    /// The log encoding Sony's XML names; the video sample entry's own wins over it.
    private var sonyLogEncoding: LogEncoding?
    private var currentTrack = TrackScratch()
    private var sawVideoTrack = false
    private var sawAudioTrack = false
    private var sawImageSequenceTrack = false
    /// Whether an `rtmd` track was read, and which Apple keys a `mebx` track already gave:
    /// the first track recording each is the one read.
    private var readAcquisitionMetadataTrack = false
    private var readQuickTimeExposureKeys = Set<QuickTimeExposureKey>()

    /// Per-track scratch gathered while walking a `trak`, finalized in ``finalizeTrack()``.
    private struct TrackScratch {
        var handler: String?
        var mediaTimescale: UInt32?
        var mediaDurationUnits: UInt64?
        var sampleCount: UInt64?
        var codecFourCC: String?
        var logEncoding: LogEncoding?
        /// A `meta` track's sample table, for reading its timed-metadata samples.
        var sampleTable = SampleTable()
        /// A `mebx` sample entry's exposure keys by local key ID, each one whose data type it reads.
        var mebxKeys: [UInt32: QuickTimeExposureKey] = [:]
    }

    /// Where a track's samples are: ISO/IEC 14496-12 §8.7 `stsz`, `stsc` and `stco`/`co64`.
    private struct SampleTable {
        struct ChunkRun {
            let firstChunk: UInt32
            let samplesPerChunk: UInt32
            let descriptionIndex: UInt32
        }

        var sampleCount: UInt32 = 0
        /// Nonzero when every sample has this size.
        var fixedSampleSize: UInt32 = 0
        /// The first entry of `stsz`'s size table, when samples differ in size.
        var sampleSizesOffset: UInt64?
        var chunkRuns: [ChunkRun] = []
        var chunkOffsetsStart: UInt64?
        var chunkCount: UInt32 = 0
        var chunkOffsetSize: UInt64 = 4
    }

    init(source: MediaByteSource, fileExtension: String, exposureSampleLimit: Int = VideoExposure.defaultSampleLimit) {
        self.source = source
        self.fileExtension = fileExtension
        self.exposureSampleLimit = exposureSampleLimit
    }

    mutating func parse() -> ParsedMetadata {
        walkChildren(start: 0, end: source.size, path: "iso")
        parseHEIFEXIFItems()
        applyHEIFImageDimensions()
        applyHEIFTransformOrientation()
        return ParsedMetadata(
            identity: FormatIdentity(
                family: inferredFamily(),
                observedExtension: fileExtension,
                detectedByMagic: true,
                brand: brand,
                kind: structuralKind()
            ),
            findings: findings,
            timestamps: timestamps,
            locations: locations,
            camera: camera,
            diagnostics: diagnostics,
            provenance: [
                ParserProvenance(parser: isoParserName, status: .parsed)
            ],
            video: videoInfo()
        )
    }

    private mutating func walkChildren(start: UInt64, end: UInt64, path: String) {
        var cursor = start
        while cursor + 8 <= end, let box = readBox(at: cursor, limit: end) {
            parse(box, path: "\(path).\(box.type)")
            guard box.end > cursor else {
                appendDiagnostic(code: "isoNonAdvancingBox", message: "ISO BMFF box \(box.type) did not advance the cursor.", byteRange: cursor..<min(cursor + 8, source.size))
                break
            }
            cursor = box.end
        }
    }

    private mutating func parse(_ box: Box, path: String) {
        switch box.type {
        case "ftyp":
            parseFileType(box, path: path)
        case "trak":
            parseTrack(box, path: path)
        case "moov", "mdia", "minf", "dinf", "stbl", "edts", "iprp", "ipco", "ipma":
            walkChildren(start: box.payloadStart, end: box.end, path: path)
        case "udta":
            parseUserData(box, path: path)
        case "meta":
            parseMeta(box, path: path)
        case "mvhd":
            recordQuickTimeContainerCreationDate(box, path: path)
            parseMovieDuration(box)
        case "mdhd":
            recordQuickTimeContainerCreationDate(box, path: path)
            parseMediaHeader(box)
        case "hdlr":
            parseTrackHandler(box)
        case "stsd":
            parseSampleDescription(box, path: path)
        case "stts":
            parseTimeToSample(box)
        case "stsz", "stsc", "stco", "co64":
            if currentTrack.handler == "meta" {
                parseSampleTable(box)
            }
        case "tkhd":
            recordQuickTimeContainerCreationDate(box, path: path)
            parseTrackDimensions(box, path: path)
        case "uuid":
            parseUUID(box, path: path)
        default:
            break
        }
    }

    private mutating func parseTrack(_ box: Box, path: String) {
        currentTrack = TrackScratch()
        walkChildren(start: box.payloadStart, end: box.end, path: path)
        finalizeTrack(path: path)
    }

    /// Adopts the first video track's codec and frame rate once its boxes are walked, and
    /// reads a timed-metadata track's exposure.
    private mutating func finalizeTrack(path: String) {
        switch currentTrack.handler {
        case "vide":
            sawVideoTrack = true
        case "soun":
            sawAudioTrack = true
        case "pict":
            // An image sequence (animated HEIF/AVIF) is still a picture, not a movie.
            sawImageSequenceTrack = true
        default:
            break
        }
        if currentTrack.handler == "meta" {
            readTimedExposure(path: path)
        }
        guard currentTrack.handler == "vide" else {
            return
        }
        if rawVideo.codecFourCC == nil {
            rawVideo.codecFourCC = currentTrack.codecFourCC
            rawVideo.logEncoding = currentTrack.logEncoding
        }
        if rawVideo.frameRate == nil,
           let count = currentTrack.sampleCount, count > 0,
           let timescale = currentTrack.mediaTimescale, timescale > 0,
           let durationUnits = currentTrack.mediaDurationUnits, durationUnits > 0 {
            let seconds = Double(durationUnits) / Double(timescale)
            if seconds > 0 {
                rawVideo.frameRate = Double(count) / seconds
            }
        }
    }

    /// Movie-level duration from `mvhd` (timescale + duration), in seconds.
    private mutating func parseMovieDuration(_ box: Box) {
        guard let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        let timescaleOffset: UInt64
        let durationOffset: UInt64
        let durationIs64: Bool
        switch version {
        case 0:
            timescaleOffset = box.payloadStart + 12
            durationOffset = box.payloadStart + 16
            durationIs64 = false
        case 1:
            timescaleOffset = box.payloadStart + 20
            durationOffset = box.payloadStart + 24
            durationIs64 = true
        default:
            return
        }
        guard let timescale = readUInt32(offset: timescaleOffset), timescale > 0 else {
            return
        }
        let durationUnits: UInt64?
        if durationIs64 {
            durationUnits = durationOffset + 8 <= box.end ? readUInt64(offset: durationOffset) : nil
        } else {
            durationUnits = durationOffset + 4 <= box.end ? readUInt32(offset: durationOffset).map(UInt64.init) : nil
        }
        guard let durationUnits, durationUnits > 0 else {
            return
        }
        rawVideo.durationSeconds = Double(durationUnits) / Double(timescale)
    }

    /// Media timescale + duration from a track's `mdhd`, used to compute frame rate.
    private mutating func parseMediaHeader(_ box: Box) {
        guard let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        let timescaleOffset: UInt64
        let durationOffset: UInt64
        let durationIs64: Bool
        switch version {
        case 0:
            timescaleOffset = box.payloadStart + 12
            durationOffset = box.payloadStart + 16
            durationIs64 = false
        case 1:
            timescaleOffset = box.payloadStart + 20
            durationOffset = box.payloadStart + 24
            durationIs64 = true
        default:
            return
        }
        currentTrack.mediaTimescale = readUInt32(offset: timescaleOffset)
        if durationIs64 {
            currentTrack.mediaDurationUnits = durationOffset + 8 <= box.end ? readUInt64(offset: durationOffset) : nil
        } else {
            currentTrack.mediaDurationUnits = durationOffset + 4 <= box.end ? readUInt32(offset: durationOffset).map(UInt64.init) : nil
        }
    }

    /// Media handler type from `hdlr` (e.g. `vide`, `soun`). First wins: the media
    /// handler in `mdia` precedes the QuickTime data handler in `minf`, which must
    /// not overwrite it.
    private mutating func parseTrackHandler(_ box: Box) {
        guard currentTrack.handler == nil,
              box.payloadStart + 12 <= box.end else {
            return
        }
        currentTrack.handler = readASCIIString(offset: box.payloadStart + 8, length: 4)
    }

    /// First sample-entry four-character code from `stsd` (the codec) and, for a video
    /// track, the log encoding its sample entry names.
    private mutating func parseSampleDescription(_ box: Box, path: String) {
        guard let entryCount = readUInt32(offset: box.payloadStart + 4), entryCount >= 1 else {
            return
        }
        let entryStart = box.payloadStart + 8
        guard entryStart + 8 <= box.end else {
            return
        }
        currentTrack.codecFourCC = readASCIIString(offset: entryStart + 4, length: 4)
        guard let entry = readBox(at: entryStart, limit: box.end) else {
            return
        }
        switch (currentTrack.handler, entry.type) {
        case ("vide", _):
            parseVisualSampleEntryChildren(entry, path: "\(path).\(entry.type)")
        case ("meta", "mebx"):
            parseMebxKeys(entry, path: "\(path).mebx")
        default:
            break
        }
    }

    /// The child boxes of a visual sample entry, after its 78-byte header (ISO/IEC 14496-12
    /// `VisualSampleEntry`, the same size in QuickTime's video sample description). Only
    /// Apple's `logs` box is read: the log curve Core Media calls `LogTransferFunction`.
    private mutating func parseVisualSampleEntryChildren(_ entry: Box, path: String) {
        var cursor = entry.payloadStart + Self.visualSampleEntryHeaderLength
        while cursor + 8 <= entry.end, let child = readBox(at: cursor, limit: entry.end) {
            if child.type == "logs" {
                parseLogTransferFunction(child, path: "\(path).logs")
            }
            guard child.end > cursor else {
                break
            }
            cursor = child.end
        }
    }

    private mutating func parseLogTransferFunction(_ box: Box, path: String) {
        guard box.payloadLength > 0,
              box.payloadLength <= Self.maxLogTransferFunctionLength,
              let data = readData(offset: box.payloadStart, length: box.payloadLength),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        let identifier = text.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
        appendFinding(namespace: "quicktime.sampleEntry", key: "LogTransferFunction", value: identifier, sourcePath: path, byteRange: box.payloadStart..<box.end)
        currentTrack.logEncoding = LogEncoding(quickTimeLogTransferFunction: identifier)
    }

    // MARK: - Timed exposure metadata

    /// Records where a `meta` track's samples are, without reading the tables' entries: a
    /// sample's size and its chunk's offset are read only for the samples summarised.
    private mutating func parseSampleTable(_ box: Box) {
        let payload = box.payloadStart
        switch box.type {
        case "stsz":
            guard let size = readUInt32(offset: payload + 4), let count = readUInt32(offset: payload + 8) else {
                return
            }
            if size == 0 {
                guard 12 + UInt64(count) * 4 <= box.payloadLength else {
                    return
                }
                currentTrack.sampleTable.sampleSizesOffset = payload + 12
            }
            currentTrack.sampleTable.fixedSampleSize = size
            currentTrack.sampleTable.sampleCount = count
        case "stsc":
            guard let count = readUInt32(offset: payload + 4), count <= Self.maxSampleToChunkEntries,
                  8 + UInt64(count) * 12 <= box.payloadLength,
                  let entries = readData(offset: payload + 8, length: UInt64(count) * 12) else {
                return
            }
            currentTrack.sampleTable.chunkRuns = (0..<Int(count)).map { index in
                SampleTable.ChunkRun(
                    firstChunk: Self.readUInt32(from: entries, offset: index * 12),
                    samplesPerChunk: Self.readUInt32(from: entries, offset: index * 12 + 4),
                    descriptionIndex: Self.readUInt32(from: entries, offset: index * 12 + 8)
                )
            }
        default:
            let entrySize: UInt64 = box.type == "co64" ? 8 : 4
            guard let count = readUInt32(offset: payload + 4), 8 + UInt64(count) * entrySize <= box.payloadLength else {
                return
            }
            currentTrack.sampleTable.chunkOffsetsStart = payload + 8
            currentTrack.sampleTable.chunkCount = count
            currentTrack.sampleTable.chunkOffsetSize = entrySize
        }
    }

    /// The exposure keys of a `mebx` sample entry's `keys` box: one box per local key ID (its
    /// type), holding a `keyd` (namespace `mdta` and the key) and a `dtyp` (namespace 0 and a
    /// well-known type, or 1 and a reverse-DNS type name).
    private mutating func parseMebxKeys(_ entry: Box, path: String) {
        var cursor = entry.payloadStart + Self.sampleEntryHeaderLength
        while cursor + 8 <= entry.end, let child = readBox(at: cursor, limit: entry.end) {
            if child.type == "keys" {
                var keyCursor = child.payloadStart
                var keysSeen = 0
                while keyCursor + 8 <= child.end, keysSeen < Self.maxMebxKeys,
                      let keyBox = readBox(at: keyCursor, limit: child.end) {
                    parseMebxKey(keyBox, path: path)
                    keysSeen += 1
                    keyCursor = keyBox.end
                }
            }
            cursor = child.end
        }
    }

    private mutating func parseMebxKey(_ keyBox: Box, path: String) {
        var name: String?
        var dataType: MebxDataType?
        var cursor = keyBox.payloadStart
        while cursor + 8 <= keyBox.end, let child = readBox(at: cursor, limit: keyBox.end) {
            switch child.type {
            case "keyd" where child.payloadLength > 4 && child.payloadLength <= 1024:
                if readASCIIString(offset: child.payloadStart, length: 4) == "mdta" {
                    name = readString(offset: child.payloadStart + 4, length: child.payloadLength - 4)
                }
            case "dtyp" where child.payloadLength >= 8 && child.payloadLength <= 1024:
                switch readUInt32(offset: child.payloadStart) {
                case 0:
                    dataType = readUInt32(offset: child.payloadStart + 4).map(MebxDataType.wellKnown)
                case 1:
                    dataType = readString(offset: child.payloadStart + 4, length: child.payloadLength - 4).map(MebxDataType.reverseDNS)
                default:
                    break
                }
            default:
                break
            }
            cursor = child.end
        }
        guard let name, let key = QuickTimeExposureKey(key: name), key.accepts(dataType) else {
            return
        }
        currentTrack.mebxKeys[Self.readUInt32(from: keyBox.typeBytes)] = key
        appendFinding(namespace: "quicktime.mebx", key: name, value: String(Self.readUInt32(from: keyBox.typeBytes)), sourcePath: "\(path).keys", byteRange: keyBox.start..<keyBox.end)
    }

    /// Reads the exposure of a timed-metadata track — the first `rtmd` track, and each `mebx`
    /// track for the Apple keys no earlier track gave — from up to `exposureSampleLimit` of
    /// its samples, spread evenly through it.
    private mutating func readTimedExposure(path: String) {
        let isAcquisitionMetadata = currentTrack.codecFourCC == "rtmd" && !readAcquisitionMetadataTrack
        let keys = currentTrack.mebxKeys.filter { !readQuickTimeExposureKeys.contains($0.value) }
        guard exposureSampleLimit > 0, isAcquisitionMetadata || !keys.isEmpty else {
            return
        }
        let table = currentTrack.sampleTable
        var framesRead = 0
        var unreadable = 0
        // Every sample is located before any is read: the tables are in `moov` and the
        // samples in `mdat`, and interleaving them would make a read buffer that holds one
        // region fetch `moov` again for every sample.
        let locations = Self.summarisedSampleIndices(count: table.sampleCount, limit: exposureSampleLimit).map { sampleLocation($0, in: table) }
        for location in locations {
            guard let location,
                  let data = readData(offset: location.offset, length: min(location.size, Self.maxTimedSampleReadLength)) else {
                unreadable += 1
                continue
            }
            let frame = isAcquisitionMetadata
                ? AcquisitionMetadata.frameExposure(inSample: data)
                : Self.mebxFrameExposure(data, keys: keys)
            if let frame {
                rawVideo.exposure.frames.append(frame)
                framesRead += 1
            }
        }
        if isAcquisitionMetadata {
            readAcquisitionMetadataTrack = true
        } else {
            readQuickTimeExposureKeys.formUnion(keys.values)
        }
        appendFinding(namespace: "quicktime.timedMetadata", key: currentTrack.codecFourCC ?? "", value: "\(framesRead) of \(table.sampleCount) samples", sourcePath: path, byteRange: nil)
        if unreadable > 0 {
            appendDiagnostic(code: "timedMetadataSampleUnreadable", message: "\(unreadable) timed-metadata samples could not be located or read.", byteRange: nil)
        }
    }

    /// Every sample of a track of up to `limit`; else the middle sample of each of `limit`
    /// equal parts of the track.
    private static func summarisedSampleIndices(count: UInt32, limit: Int) -> [UInt32] {
        let limit = UInt64(limit)
        guard UInt64(count) > limit else {
            return Array(0..<count)
        }
        return (0..<limit).map { part in UInt32((2 * part + 1) * UInt64(count) / (2 * limit)) }
    }

    /// A `mebx` sample's items: boxes typed by local key ID, holding the value.
    private static func mebxFrameExposure(_ data: Data, keys: [UInt32: QuickTimeExposureKey]) -> FrameExposure? {
        var frame = FrameExposure()
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = Int(readUInt32(from: data, offset: cursor))
            guard size >= 8, size <= data.count - cursor else {
                break
            }
            if let key = keys[readUInt32(from: data, offset: cursor + 4)] {
                key.apply(mebxValue: data.subdata(in: (data.startIndex + cursor + 8)..<(data.startIndex + cursor + size)), to: &frame)
            }
            cursor += size
        }
        return frame.isEmpty ? nil : frame
    }

    /// Sample `index` (0-based)'s byte range, found through the chunk runs of `stsc`. Only
    /// the first sample description's samples are read: its keys are the ones parsed.
    private func sampleLocation(_ index: UInt32, in table: SampleTable) -> (offset: UInt64, size: UInt64)? {
        guard let chunkOffsetsStart = table.chunkOffsetsStart else {
            return nil
        }
        var firstSampleOfRun: UInt64 = 0
        for (position, run) in table.chunkRuns.enumerated() {
            let nextFirstChunk = position + 1 < table.chunkRuns.count
                ? UInt64(table.chunkRuns[position + 1].firstChunk)
                : UInt64(table.chunkCount) + 1
            guard run.firstChunk >= 1, run.samplesPerChunk >= 1, nextFirstChunk > UInt64(run.firstChunk) else {
                return nil
            }
            // At most (2^32 − 1)², and `firstSampleOfRun` grows only while it stays at or below
            // `index` (< 2^32), so neither the product nor the sum below can overflow.
            let runSamples = (nextFirstChunk - UInt64(run.firstChunk)) * UInt64(run.samplesPerChunk)
            guard UInt64(index) < firstSampleOfRun + runSamples else {
                firstSampleOfRun += runSamples
                continue
            }
            let withinRun = UInt64(index) - firstSampleOfRun
            let chunk = UInt64(run.firstChunk) + withinRun / UInt64(run.samplesPerChunk)
            let indexInChunk = withinRun % UInt64(run.samplesPerChunk)
            guard run.descriptionIndex == 1, chunk <= UInt64(table.chunkCount),
                  let chunkOffset = readVariableInteger(offset: chunkOffsetsStart + (chunk - 1) * table.chunkOffsetSize, byteCount: Int(table.chunkOffsetSize)),
                  let (precedingBytes, size) = sampleSizes(before: UInt64(index), count: indexInChunk, in: table),
                  let offset = checkedAdd(chunkOffset, precedingBytes),
                  offset < source.size else {
                return nil
            }
            return (offset, size)
        }
        return nil
    }

    /// The total size of the `count` samples before sample `index` in its chunk, and the size
    /// of sample `index`.
    private func sampleSizes(before index: UInt64, count: UInt64, in table: SampleTable) -> (UInt64, UInt64)? {
        if table.fixedSampleSize > 0 {
            return (count * UInt64(table.fixedSampleSize), UInt64(table.fixedSampleSize))
        }
        guard let sizesOffset = table.sampleSizesOffset,
              let sizes = readData(offset: sizesOffset + (index - count) * 4, length: (count + 1) * 4),
              sizes.count == Int(count + 1) * 4 else {
            return nil
        }
        let values = (0...Int(count)).map { UInt64(Self.readUInt32(from: sizes, offset: $0 * 4)) }
        return (values.dropLast().reduce(0, +), values[Int(count)])
    }

    /// A clip-level QuickTime camera key from a `keys`/`ilst` item list.
    private mutating func applyClipExposureValue(_ value: MetadataValue, key: String, path: String) {
        guard let exposureKey = QuickTimeExposureKey(key: key) else {
            return
        }
        let text: String = switch value {
        case let .string(rawValue): rawValue
        case let .signed(rawValue): String(rawValue)
        case let .unsigned(rawValue): String(rawValue)
        }
        appendFinding(namespace: "quicktime.mdta", key: key, value: text, sourcePath: path, byteRange: nil)
        exposureKey.apply(text: text, to: &rawVideo.exposure.clip)
    }

    /// Sums the time-to-sample (`stts`) table to get the track's video sample count.
    private mutating func parseTimeToSample(_ box: Box) {
        guard let entryCount = readUInt32(offset: box.payloadStart + 4),
              entryCount <= 1_000_000 else {
            return
        }
        var cursor = box.payloadStart + 8
        var sampleCount: UInt64 = 0
        for _ in 0..<entryCount {
            guard cursor + 8 <= box.end,
                  let count = readUInt32(offset: cursor) else {
                return
            }
            let (sum, overflow) = sampleCount.addingReportingOverflow(UInt64(count))
            guard !overflow else {
                return
            }
            sampleCount = sum
            cursor += 8
        }
        currentTrack.sampleCount = sampleCount
    }

    private mutating func parseFileType(_ box: Box, path: String) {
        guard let majorBrand = readASCIIString(offset: box.payloadStart, length: 4) else {
            return
        }
        brand = majorBrand
        appendFinding(namespace: "iso.ftyp", key: "majorBrand", value: majorBrand, sourcePath: "\(path).majorBrand", byteRange: box.payloadStart..<(box.payloadStart + 4))
    }

    private mutating func parseUserData(_ box: Box, path: String) {
        var cursor = box.payloadStart
        while cursor + 8 <= box.end, let child = readBox(at: cursor, limit: box.end) {
            if child.type == "meta" {
                parseMeta(child, path: "\(path).meta")
            } else if child.type == "uuid" {
                parseUUID(child, path: "\(path).uuid")
            } else if child.typeBytes == [0xA9, 0x78, 0x79, 0x7A] {
                parseOldStyleGPS(child, path: "\(path).gpsCoordinates")
            } else if child.typeBytes == [0xA9, 0x64, 0x61, 0x79] {
                for value in parseDataValues(child) {
                    if case let .string(rawValue) = value {
                        recordTimestamp(rawValue, role: .quickTimeContentCreateDate, namespace: "quicktime.udta", key: "contentCreateDate", sourcePath: "\(path).contentCreateDate")
                    }
                }
            } else if child.type == "TAGS" {
                parsePentaxTags(child, path: "\(path).TAGS")
            } else if child.type == "GPMF" {
                parseGoProGPMF(child, path: "\(path).GPMF")
            }
            guard child.end > cursor else {
                break
            }
            cursor = child.end
        }
    }

    private mutating func parseMeta(_ box: Box, path: String) {
        var cursor = box.payloadStart
        if !startsWithChildBox(at: cursor, limit: box.end) {
            cursor += min(4, box.end - cursor)
        }

        var handlerType: String?
        var keys: [String] = [""]

        while cursor + 8 <= box.end, let child = readBox(at: cursor, limit: box.end) {
            switch child.type {
            case "hdlr":
                handlerType = parseMetaHandler(child)
            case "keys":
                keys = parseKeys(child)
            case "ilst":
                if handlerType == "mdta", keys.count > 1 {
                    parseMdtaItemList(child, keys: keys, path: "\(path).ilst")
                } else {
                    parseStandardItemList(child, path: "\(path).ilst")
                }
            case "idat":
                if handlerType == "nrtm" {
                    parseSonyNRTMDataBox(child, path: "\(path).idat")
                }
            case "xml ":
                if handlerType == "nrtm" {
                    parseSonyNRTMXMLBox(child, path: "\(path).xml")
                }
            case "iinf":
                parseItemInfo(child, path: "\(path).iinf")
            case "iloc":
                parseItemLocation(child, path: "\(path).iloc")
            case "pitm":
                parsePrimaryItem(child)
            case "iprp":
                parseItemProperties(child, path: "\(path).iprp")
            case "meta":
                parseMeta(child, path: "\(path).meta")
            case "uuid":
                parseUUID(child, path: "\(path).uuid")
            default:
                break
            }
            guard child.end > cursor else {
                break
            }
            cursor = child.end
        }
    }

    private func parseMetaHandler(_ box: Box) -> String? {
        guard box.payloadStart + 12 <= box.end else {
            return nil
        }
        return readASCIIString(offset: box.payloadStart + 8, length: 4)
    }

    private func parseKeys(_ box: Box) -> [String] {
        guard box.payloadStart + 8 <= box.end,
              let entryCount = readUInt32(offset: box.payloadStart + 4),
              entryCount <= 10_000 else {
            return [""]
        }

        var keys = Array(repeating: "", count: Int(entryCount) + 1)
        guard entryCount > 0 else {
            return keys
        }
        var cursor = box.payloadStart + 8
        for index in 1...Int(entryCount) {
            guard cursor + 8 <= box.end,
                  let keySize = readUInt32(offset: cursor),
                  keySize >= 8,
                  cursor + UInt64(keySize) <= box.end else {
                break
            }
            let keyLength = UInt64(keySize) - 8
            if keyLength <= 1024,
               let key = readString(offset: cursor + 8, length: keyLength) {
                keys[index] = key
            }
            cursor += UInt64(keySize)
        }
        return keys
    }

    private mutating func parseMdtaItemList(_ box: Box, keys: [String], path: String) {
        var cursor = box.payloadStart
        while cursor + 8 <= box.end, let atom = readBox(at: cursor, limit: box.end) {
            let keyIndex = Int(Self.readUInt32(from: atom.typeBytes))
            if keyIndex > 0, keyIndex < keys.count {
                let key = keys[keyIndex]
                if mdtaMetadataKeysOfInterest.contains(key) {
                    for value in parseDataValues(atom) {
                        applyMdtaValue(value, key: key, path: "\(path).\(key)")
                    }
                }
            }
            guard atom.end > cursor else {
                break
            }
            cursor = atom.end
        }
    }

    private mutating func parseStandardItemList(_ box: Box, path: String) {
        var cursor = box.payloadStart
        while cursor + 8 <= box.end, let atom = readBox(at: cursor, limit: box.end) {
            if atom.typeBytes == [0xA9, 0x78, 0x79, 0x7A] {
                for value in parseDataValues(atom) {
                    if case let .string(rawValue) = value {
                        recordLocation(rawValue, namespace: "quicktime.ilst", key: "gpsCoordinates", sourcePath: "\(path).gpsCoordinates")
                    }
                }
            } else if atom.typeBytes == [0xA9, 0x64, 0x61, 0x79] {
                for value in parseDataValues(atom) {
                    if case let .string(rawValue) = value {
                        recordTimestamp(rawValue, role: .quickTimeContentCreateDate, namespace: "quicktime.ilst", key: "contentCreateDate", sourcePath: "\(path).contentCreateDate")
                    }
                }
            }
            guard atom.end > cursor else {
                break
            }
            cursor = atom.end
        }
    }

    private mutating func applyMdtaValue(_ value: MetadataValue, key: String, path: String) {
        switch key {
        case "com.android.manufacturer", "com.apple.quicktime.make":
            if case let .string(rawValue) = value {
                recordCameraValue(rawValue, field: .make, namespace: "quicktime.mdta", key: key, sourcePath: path)
            }
        case "com.android.model", "com.apple.quicktime.model":
            if case let .string(rawValue) = value {
                recordCameraValue(rawValue, field: .model, namespace: "quicktime.mdta", key: key, sourcePath: path)
            }
        case "com.apple.quicktime.camera.lens_model":
            if case let .string(rawValue) = value {
                recordCameraValue(rawValue, field: .lensModel, namespace: "quicktime.mdta", key: key, sourcePath: path)
            }
        case ContentIdentifierEvidence.quickTimeKey.key:
            if case let .string(rawValue) = value {
                appendFinding(namespace: ContentIdentifierEvidence.quickTimeKey.namespace, key: key, value: rawValue, sourcePath: path, byteRange: nil)
            }
        case "com.apple.quicktime.creationdate":
            if case let .string(rawValue) = value {
                recordTimestamp(rawValue, role: .quickTimeCreationDate, namespace: "quicktime.mdta", key: key, sourcePath: path)
            }
        case "com.apple.quicktime.location.date":
            if case let .string(rawValue) = value {
                recordTimestamp(rawValue, role: .quickTimeLocationDate, namespace: "quicktime.mdta", key: key, sourcePath: path)
            }
        case "com.apple.quicktime.location.ISO6709":
            if case let .string(rawValue) = value {
                recordLocation(rawValue, namespace: "quicktime.mdta", key: key, sourcePath: path)
            }
        case _ where QuickTimeExposureKey(key: key) != nil:
            applyClipExposureValue(value, key: key, path: path)
        case "samsung.android.utc_offset":
            switch value {
            case let .string(rawValue):
                appendFinding(namespace: "quicktime.mdta", key: key, value: rawValue, sourcePath: path, byteRange: nil)
            case let .signed(rawValue):
                appendFinding(namespace: "quicktime.mdta", key: key, value: String(rawValue), sourcePath: path, byteRange: nil)
            case let .unsigned(rawValue):
                appendFinding(namespace: "quicktime.mdta", key: key, value: String(rawValue), sourcePath: path, byteRange: nil)
            }
        default:
            break
        }
    }

    private mutating func parseOldStyleGPS(_ box: Box, path: String) {
        let length = min(box.payloadLength, UInt64(Self.maxMetadataPayloadLength))
        guard let data = readData(offset: box.payloadStart, length: length) else {
            return
        }
        let text: String
        if data.count >= 4 {
            let textSize = Int(Self.readUInt16(from: data, offset: 0))
            if textSize > 0, textSize <= data.count - 4 {
                text = Self.decodeString(data.subdata(in: 4..<(4 + textSize))) ?? ""
            } else {
                text = Self.decodeString(data) ?? ""
            }
        } else {
            text = Self.decodeString(data) ?? ""
        }
        recordLocation(text, namespace: "quicktime.udta", key: "gpsCoordinates", sourcePath: path)
    }

    private mutating func parseTrackDimensions(_ box: Box, path: String) {
        guard let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        let relativeOffset: UInt64
        switch version {
        case 0:
            relativeOffset = 76
        case 1:
            relativeOffset = 88
        default:
            return
        }
        let dimensionOffset = box.payloadStart + relativeOffset
        guard dimensionOffset + 8 <= box.end,
              let widthFixed = readUInt32(offset: dimensionOffset),
              let heightFixed = readUInt32(offset: dimensionOffset + 4) else {
            return
        }
        let width = Int(widthFixed >> 16)
        let height = Int(heightFixed >> 16)
        guard width > 0, height > 0,
              camera?.pixelWidth == nil,
              camera?.pixelHeight == nil else {
            return
        }
        appendFinding(
            namespace: "quicktime.track",
            key: "ImageWidth",
            value: String(width),
            sourcePath: "\(path).ImageWidth",
            byteRange: dimensionOffset..<(dimensionOffset + 4)
        )
        appendFinding(
            namespace: "quicktime.track",
            key: "ImageHeight",
            value: String(height),
            sourcePath: "\(path).ImageHeight",
            byteRange: (dimensionOffset + 4)..<(dimensionOffset + 8)
        )
        // The transformation matrix is the 36 bytes immediately before width/height in both
        // header versions. Width/height describe the stored raster; the matrix is how it is
        // shown — every portrait phone video is a landscape raster with a quarter turn.
        let matrixOffset = dimensionOffset - 36
        let orientation = trackOrientation(matrixOffset: matrixOffset)
        if let orientation {
            appendFinding(
                namespace: "quicktime.track",
                key: "Orientation",
                value: String(orientation),
                sourcePath: "\(path).Matrix",
                byteRange: matrixOffset..<dimensionOffset
            )
        }
        mergeCamera(CameraMetadata(orientation: orientation, pixelWidth: width, pixelHeight: height))
    }

    /// Translates a track's transformation matrix into an EXIF orientation, or `nil` when it
    /// is not a pure quarter-turn rotation and/or mirror (a scale, skew or odd angle has no
    /// EXIF equivalent, and reporting the nearest one would mislead).
    ///
    /// The matrix maps `[x y 1]` as a row vector — `x' = a·x + c·y`, `y' = b·x + d·y` in a
    /// y-down raster — so as a column-vector transform its rows are `[a c]` and `[b d]`. The
    /// common iPhone portrait matrix (`a=0 b=1 c=-1 d=0`, ExifTool "Rotation 90") lands on
    /// orientation 6, a 90° clockwise turn, which is how it displays.
    private func trackOrientation(matrixOffset: UInt64) -> Int? {
        func unit(_ relative: UInt64) -> Int? {
            guard let raw = readUInt32(offset: matrixOffset + relative) else {
                return nil
            }
            switch Int32(bitPattern: raw) {
            case 0x0001_0000: return 1
            case -0x0001_0000: return -1
            case 0: return 0
            default: return nil
            }
        }
        guard let a = unit(0), let b = unit(4), let c = unit(12), let d = unit(16) else {
            return nil
        }
        let matrix = OrientationMatrix(a: a, b: c, c: b, d: d)
        return Self.exifOrientationMatrices.first { $0.matrix == matrix }?.orientation
    }

    private mutating func parsePentaxTags(_ box: Box, path: String) {
        guard box.payloadLength >= 24,
              let data = readData(offset: box.payloadStart, length: 24) else {
            return
        }
        let bytes = data.prefix { $0 != 0 }
        guard let value = String(data: Data(bytes), encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty else {
            return
        }
        recordCameraValue(value, field: .make, namespace: "pentax.tags", key: "Make", sourcePath: "\(path).Make")
    }

    private mutating func parseGoProGPMF(_ box: Box, path: String) {
        guard box.payloadLength > 0,
              box.payloadLength <= UInt64(Self.maxMetadataPayloadLength),
              let data = readData(offset: box.payloadStart, length: box.payloadLength) else {
            return
        }
        var metadata = GoProMetadata()
        var recordCount = 0
        guard Self.parseGoProGPMFContainer(data, depth: 0, recordCount: &recordCount, metadata: &metadata) else {
            appendDiagnostic(code: "goproGPMFMalformed", message: "GoPro GPMF metadata is malformed or exceeds safety limits.", byteRange: box.start..<box.end)
            return
        }

        if let epoch = metadata.creationEpoch,
           epoch <= UInt64(Int64.max) {
            let creationFindingID = appendFinding(
                namespace: "gopro.gpmf",
                key: "CreationDate",
                value: String(epoch),
                sourcePath: "\(path).CreationDate",
                byteRange: nil
            )
            let date = Date(timeIntervalSince1970: TimeInterval(epoch))
            timestamps.append(
                CaptureTimestampCandidate(
                    role: .quickTimeCreationDate,
                    rawTimestamp: String(epoch),
                    dateComponents: CaptureDateComponents.utcComponents(from: date),
                    instant: date,
                    offsetSeconds: 0,
                    authority: .absoluteInstant,
                    evidenceIDs: [creationFindingID]
                )
            )
            if let minutes = metadata.timeZoneMinutes {
                let timeZoneFindingID = appendFinding(
                    namespace: "gopro.gpmf",
                    key: "TimeZone",
                    value: String(minutes),
                    sourcePath: "\(path).TimeZone",
                    byteRange: nil
                )
                let offsetSeconds = minutes * 60
                timestamps.append(
                    CaptureTimestampCandidate(
                        role: .quickTimeCreationDate,
                        rawTimestamp: "\(epoch)/TZON:\(minutes)",
                        dateComponents: CaptureDateComponents.localComponents(from: date, offsetSeconds: offsetSeconds),
                        instant: date,
                        offsetSeconds: offsetSeconds,
                        authority: .localWithOffset,
                        evidenceIDs: [creationFindingID, timeZoneFindingID]
                    )
                )
            }
        } else if let minutes = metadata.timeZoneMinutes {
            appendFinding(
                namespace: "gopro.gpmf",
                key: "TimeZone",
                value: String(minutes),
                sourcePath: "\(path).TimeZone",
                byteRange: nil
            )
        }
        if let model = metadata.model {
            recordCameraValue(model, field: .model, namespace: "gopro.gpmf", key: "Model", sourcePath: "\(path).Model")
        }
        if let serialNumber = metadata.serialNumber {
            recordCameraValue(serialNumber, field: .serialNumber, namespace: "gopro.gpmf", key: "CameraSerialNumber", sourcePath: "\(path).CameraSerialNumber")
        }
    }

    private static func parseGoProGPMFContainer(
        _ data: Data,
        depth: Int,
        recordCount: inout Int,
        metadata: inout GoProMetadata
    ) -> Bool {
        guard depth <= 16 else {
            return false
        }
        var offset = 0
        while offset + 8 <= data.count {
            recordCount += 1
            guard recordCount <= 10_000 else {
                return false
            }
            let tag = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let type = data[offset + 4]
            let size = Int(data[offset + 5])
            let count = Int(readUInt16(from: data, offset: offset + 6))
            let (payloadLength, payloadOverflow) = size.multipliedReportingOverflow(by: count)
            guard !payloadOverflow else {
                return false
            }
            let (paddedBase, paddingOverflow) = payloadLength.addingReportingOverflow(3)
            guard !paddingOverflow else {
                return false
            }
            let paddedLength = paddedBase & ~3
            let (recordLength, recordOverflow) = 8.addingReportingOverflow(paddedLength)
            guard !recordOverflow,
                  payloadLength <= data.count - offset - 8,
                  recordLength <= data.count - offset else {
                return false
            }
            let payloadStart = offset + 8
            let payload = data.subdata(in: payloadStart..<(payloadStart + payloadLength))

            if type == 0 {
                guard parseGoProGPMFContainer(payload, depth: depth + 1, recordCount: &recordCount, metadata: &metadata) else {
                    return false
                }
            } else {
                applyGoProRecord(tag: tag, payload: payload, metadata: &metadata)
            }
            offset += recordLength
        }
        return data[offset...].allSatisfy { $0 == 0 }
    }

    private static func applyGoProRecord(tag: String, payload: Data, metadata: inout GoProMetadata) {
        switch tag {
        case "CASN":
            metadata.serialNumber = metadata.serialNumber ?? decodedGoProString(payload)
        case "MINF":
            metadata.model = metadata.model ?? decodedGoProString(payload)
        case "CDAT":
            if metadata.creationEpoch == nil, payload.count >= 8 {
                metadata.creationEpoch = readUInt64(from: payload, offset: 0)
            }
        case "TZON":
            if metadata.timeZoneMinutes == nil, payload.count >= 2 {
                let raw = readUInt16(from: payload, offset: 0)
                metadata.timeZoneMinutes = Int(Int16(bitPattern: raw))
            }
        default:
            break
        }
    }

    private static func decodedGoProString(_ data: Data) -> String? {
        let bytes = data.prefix { $0 != 0 }
        guard let value = String(data: Data(bytes), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty else {
            return nil
        }
        return value
    }

    private func parseDataValues(_ atom: Box) -> [MetadataValue] {
        var values: [MetadataValue] = []
        var cursor = atom.payloadStart
        while cursor + 8 <= atom.end, let dataBox = readBox(at: cursor, limit: atom.end) {
            if dataBox.type == "data",
               dataBox.payloadStart + 8 <= dataBox.end {
                let typeIndicator = readUInt32(offset: dataBox.payloadStart) ?? 0
                let valueStart = dataBox.payloadStart + 8
                let valueLength = dataBox.end - valueStart
                if valueLength <= UInt64(Self.maxMetadataPayloadLength),
                   let data = readData(offset: valueStart, length: valueLength),
                   let value = Self.decodeMetadataValue(typeIndicator: typeIndicator, data: data) {
                    values.append(value)
                }
            }
            guard dataBox.end > cursor else {
                break
            }
            cursor = dataBox.end
        }
        return values
    }

    private mutating func parseSonyNRTMDataBox(_ box: Box, path: String) {
        guard box.payloadLength > 0,
              box.payloadLength <= UInt64(Self.maxMetadataPayloadLength),
              let data = readData(offset: box.payloadStart, length: box.payloadLength),
              let xml = Self.extractXMLString(from: data) else {
            return
        }
        applySonyNRTMMetadata(Self.parseSonyNRTMXML(xml), path: path)
    }

    private mutating func parseSonyNRTMXMLBox(_ box: Box, path: String) {
        let xmlPayloadStart = min(box.payloadStart + 4, box.end)
        let xmlPayloadLength = box.end - xmlPayloadStart
        guard xmlPayloadLength > 0,
              xmlPayloadLength <= UInt64(Self.maxMetadataPayloadLength),
              let data = readData(offset: xmlPayloadStart, length: xmlPayloadLength),
              let xml = Self.extractXMLString(from: data) else {
            return
        }
        applySonyNRTMMetadata(Self.parseSonyNRTMXML(xml), path: path)
    }

    private func videoInfo() -> RawVideoInfo? {
        var video = rawVideo
        if video.logEncoding == nil, sawVideoTrack {
            video.logEncoding = sonyLogEncoding
        }
        return video.isEmpty ? nil : video
    }

    private mutating func applySonyNRTMMetadata(_ metadata: SonyNRTMMetadata, path: String) {
        if let gamma = metadata.captureGammaEquation {
            appendFinding(namespace: "sony.nrtm", key: "CaptureGammaEquation", value: gamma, sourcePath: "\(path).CaptureGammaEquation", byteRange: nil)
            if let primaries = metadata.captureColorPrimaries {
                appendFinding(namespace: "sony.nrtm", key: "CaptureColorPrimaries", value: primaries, sourcePath: "\(path).CaptureColorPrimaries", byteRange: nil)
            }
            sonyLogEncoding = LogEncoding(sonyGammaEquation: gamma, colorPrimaries: metadata.captureColorPrimaries)
        }
        if let creationTimestamp = metadata.creationTimestamp {
            recordTimestamp(creationTimestamp, role: .quickTimeCreationDate, namespace: "sony.nrtm", key: "CreationDate", sourcePath: "\(path).CreationDate")
        }
        if let timeZone = metadata.timeZone {
            appendFinding(namespace: "sony.nrtm", key: "TimeZone", value: timeZone, sourcePath: "\(path).TimeZone", byteRange: nil)
        }
        if let manufacturer = metadata.manufacturer {
            recordCameraValue(manufacturer, field: .make, namespace: "sony.nrtm", key: "Make", sourcePath: "\(path).Make")
        }
        if let model = metadata.model {
            recordCameraValue(model, field: .model, namespace: "sony.nrtm", key: "Model", sourcePath: "\(path).Model")
        }
        if let serialNumber = metadata.serialNumber {
            recordCameraValue(serialNumber, field: .serialNumber, namespace: "sony.nrtm", key: "DeviceSerialNo", sourcePath: "\(path).DeviceSerialNo")
        }
        if let latitude = metadata.latitude,
           let latitudeRef = metadata.latitudeRef,
           let longitude = metadata.longitude,
           let longitudeRef = metadata.longitudeRef,
           let parsedLatitude = Self.parseDMSCoordinate(latitude, ref: latitudeRef),
           let parsedLongitude = Self.parseDMSCoordinate(longitude, ref: longitudeRef) {
            let raw = "\(latitudeRef) \(latitude) \(longitudeRef) \(longitude)"
            let findingID = appendFinding(namespace: "sony.nrtm", key: "GPS", value: raw, sourcePath: "\(path).GPS", byteRange: nil)
            locations.append(
                CaptureLocationCandidate(
                    latitude: parsedLatitude,
                    longitude: parsedLongitude,
                    altitudeMeters: nil,
                    rawValue: raw,
                    source: "sony.nrtm.gps",
                    origin: .sonyNRTM,
                    evidenceIDs: [findingID]
                )
            )
        }
        if let dateStamp = metadata.gpsDateStamp,
           let timeStamp = metadata.gpsTimeStamp,
           let date = Self.parseGPSDateTime(dateStamp: dateStamp, timeStamp: timeStamp) {
            let raw = "\(dateStamp) \(timeStamp)"
            let findingID = appendFinding(namespace: "sony.nrtm", key: "GPSTimestamp", value: raw, sourcePath: "\(path).GPSTimestamp", byteRange: nil)
            timestamps.append(
                CaptureTimestampCandidate(
                    role: .gps,
                    rawTimestamp: raw,
                    dateComponents: CaptureDateComponents.utcComponents(from: date),
                    instant: date,
                    offsetSeconds: 0,
                    authority: .absoluteInstant,
                    evidenceIDs: [findingID]
                )
            )
        }
    }

    private mutating func parseUUID(_ box: Box, path: String) {
        guard box.payloadStart + 16 <= box.end,
              let uuidData = readData(offset: box.payloadStart, length: 16) else {
            return
        }
        let uuid = Array(uuidData)
        guard uuid == Self.sonyUSMTUUID else {
            return
        }
        parseSonyUSMT(start: box.payloadStart + 16, end: box.end, path: path)
    }

    private mutating func parseSonyUSMT(start: UInt64, end: UInt64, path: String) {
        var cursor = start
        while cursor + 8 <= end, let child = readBox(at: cursor, limit: end) {
            if child.type == "MTDT" {
                parseSonyMTDT(child, path: "\(path).MTDT")
            }
            guard child.end > cursor else {
                break
            }
            cursor = child.end
        }
    }

    private mutating func parseSonyMTDT(_ box: Box, path: String) {
        guard box.payloadStart + 2 <= box.end,
              let entryCount = readUInt16(offset: box.payloadStart) else {
            return
        }
        var cursor = box.payloadStart + 2
        for _ in 0..<Int(entryCount) {
            guard cursor + 10 <= box.end,
                  let dataSize = readUInt16(offset: cursor),
                  dataSize >= 10,
                  cursor + UInt64(dataSize) <= box.end,
                  let dataType = readUInt32(offset: cursor + 2) else {
                break
            }
            let valueStart = cursor + 10
            if dataType == 0x000B,
               let rawTimeZone = readUInt16(offset: valueStart) {
                let minutes = Int(Int16(bitPattern: rawTimeZone))
                appendFinding(namespace: "sony.usmt", key: "TimeZone", value: String(minutes * 60), sourcePath: "\(path).TimeZone", byteRange: valueStart..<(valueStart + 2))
            }
            cursor += UInt64(dataSize)
        }
    }

    private mutating func parseItemInfo(_ box: Box, path: String) {
        guard let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        var cursor = box.payloadStart + 4
        let entryCount: UInt32
        if version == 0 {
            guard let count = readUInt16(offset: cursor) else {
                return
            }
            entryCount = UInt32(count)
            cursor += 2
        } else {
            guard let count = readUInt32(offset: cursor) else {
                return
            }
            entryCount = count
            cursor += 4
        }
        guard entryCount <= 10_000 else {
            appendDiagnostic(code: "isoItemInfoLimitExceeded", message: "ISO BMFF item-info entry count exceeds the safety limit.", byteRange: box.start..<box.end)
            return
        }
        for _ in 0..<entryCount {
            guard cursor + 8 <= box.end,
                  let child = readBox(at: cursor, limit: box.end) else {
                break
            }
            if child.type == "infe" {
                parseItemInfoEntry(child, path: "\(path).infe")
            }
            cursor = child.end
        }
    }

    private mutating func parseItemInfoEntry(_ box: Box, path: String) {
        guard let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        var cursor = box.payloadStart + 4
        guard version >= 2 else {
            return
        }
        let itemID: UInt32
        if version == 2 {
            guard let id = readUInt16(offset: cursor) else {
                return
            }
            itemID = UInt32(id)
            cursor += 2
        } else {
            guard let id = readUInt32(offset: cursor) else {
                return
            }
            itemID = id
            cursor += 4
        }
        cursor += 2
        guard cursor + 4 <= box.end,
              let itemType = readASCIIString(offset: cursor, length: 4) else {
            return
        }
        if itemType == "Exif" {
            exifItemIDs.insert(itemID)
            appendFinding(namespace: "iso.iinf", key: "itemType", value: "Exif", sourcePath: "\(path).\(itemID)", byteRange: cursor..<(cursor + 4))
        }
    }

    private mutating func parseItemLocation(_ box: Box, path: String) {
        guard let version = readUInt8(offset: box.payloadStart),
              let sizeBytePair = readUInt16(offset: box.payloadStart + 4) else {
            return
        }
        let offsetSize = Int((sizeBytePair >> 12) & 0x0F)
        let lengthSize = Int((sizeBytePair >> 8) & 0x0F)
        let baseOffsetSize = Int((sizeBytePair >> 4) & 0x0F)
        let indexSize = version == 1 || version == 2 ? Int(sizeBytePair & 0x0F) : 0
        var cursor = box.payloadStart + 6
        let itemCount: UInt32
        if version < 2 {
            guard let count = readUInt16(offset: cursor) else {
                return
            }
            itemCount = UInt32(count)
            cursor += 2
        } else {
            guard let count = readUInt32(offset: cursor) else {
                return
            }
            itemCount = count
            cursor += 4
        }
        guard itemCount <= 10_000 else {
            appendDiagnostic(code: "isoItemLocationLimitExceeded", message: "ISO BMFF item-location count exceeds the safety limit.", byteRange: box.start..<box.end)
            return
        }

        for _ in 0..<itemCount {
            let itemID: UInt32
            if version < 2 {
                guard let id = readUInt16(offset: cursor) else {
                    return
                }
                itemID = UInt32(id)
                cursor += 2
            } else {
                guard let id = readUInt32(offset: cursor) else {
                    return
                }
                itemID = id
                cursor += 4
            }
            var constructionMethod: UInt16 = 0
            if version == 1 || version == 2 {
                guard let raw = readUInt16(offset: cursor) else {
                    return
                }
                constructionMethod = raw & 0x000F
                cursor += 2
            }
            cursor += 2
            guard let baseOffset = readVariableInteger(offset: cursor, byteCount: baseOffsetSize) else {
                return
            }
            cursor += UInt64(baseOffsetSize)
            guard let extentCount = readUInt16(offset: cursor) else {
                return
            }
            cursor += 2
            var extents: [ItemExtent] = []
            for _ in 0..<extentCount {
                if indexSize > 0 {
                    cursor += UInt64(indexSize)
                }
                guard let extentOffset = readVariableInteger(offset: cursor, byteCount: offsetSize) else {
                    return
                }
                cursor += UInt64(offsetSize)
                guard let extentLength = readVariableInteger(offset: cursor, byteCount: lengthSize) else {
                    return
                }
                cursor += UInt64(lengthSize)
                if constructionMethod == 0 {
                    guard let absoluteOffset = checkedAdd(baseOffset, extentOffset) else {
                        appendDiagnostic(
                            code: "isoItemLocationExtentOverflow",
                            message: "ISO BMFF item-location extent offset overflowed UInt64.",
                            byteRange: box.start..<box.end
                        )
                        continue
                    }
                    extents.append(ItemExtent(offset: absoluteOffset, length: extentLength))
                }
            }
            if !extents.isEmpty {
                itemExtents[itemID] = extents
            }
        }
        appendFinding(namespace: "iso.iloc", key: "itemLocationCount", value: String(itemCount), sourcePath: path, byteRange: box.start..<box.end)
    }

    /// Records the primary item from `pitm`, naming the item whose transform
    /// properties decide the displayed orientation.
    private mutating func parsePrimaryItem(_ box: Box) {
        guard let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        let idOffset = box.payloadStart + 4
        if version == 0 {
            primaryItemID = readUInt16(offset: idOffset).map(UInt32.init)
        } else {
            primaryItemID = readUInt32(offset: idOffset)
        }
    }

    /// Walks `iprp`, collecting the ordered property container (`ipco`) and the
    /// item→property associations (`ipma`).
    private mutating func parseItemProperties(_ box: Box, path: String) {
        var cursor = box.payloadStart
        while cursor + 8 <= box.end, let child = readBox(at: cursor, limit: box.end) {
            switch child.type {
            case "ipco":
                parseItemPropertyContainer(child, path: "\(path).ipco")
            case "ipma":
                parseItemPropertyAssociations(child)
            default:
                break
            }
            guard child.end > cursor else {
                break
            }
            cursor = child.end
        }
    }

    /// Indexes the transformative properties (`irot`/`imir`) inside `ipco` by their
    /// 1-based position, which is how `ipma` refers to them. Non-transform
    /// properties still consume an index but carry no payload we need.
    private mutating func parseItemPropertyContainer(_ box: Box, path: String) {
        var cursor = box.payloadStart
        var index = 0
        while cursor + 8 <= box.end, let child = readBox(at: cursor, limit: box.end) {
            index += 1
            guard index <= 10_000 else {
                appendDiagnostic(code: "isoItemPropertyLimitExceeded", message: "ISO BMFF item-property count exceeds the safety limit.", byteRange: box.start..<box.end)
                return
            }
            // `irot`/`imir` are plain boxes carrying a single payload byte; a box whose
            // declared size overran its parent would have been rejected by `readBox`,
            // and a byte past the end makes `readUInt8` return nil — either way the
            // property is dropped rather than crashing.
            if child.type == "irot", child.payloadStart < child.end,
               let raw = readUInt8(offset: child.payloadStart) {
                heifTransformProperties[index] = HEIFTransformProperty(
                    kind: .rotation(raw & 0x03),
                    byteRange: child.payloadStart..<(child.payloadStart + 1)
                )
            } else if child.type == "imir", child.payloadStart < child.end,
                      let raw = readUInt8(offset: child.payloadStart) {
                heifTransformProperties[index] = HEIFTransformProperty(
                    kind: .mirror(raw & 0x01),
                    byteRange: child.payloadStart..<(child.payloadStart + 1)
                )
            } else if child.type == "ispe",
                      child.payloadStart + 12 <= child.end,
                      let width = readUInt32(offset: child.payloadStart + 4),
                      let height = readUInt32(offset: child.payloadStart + 8),
                      width > 0, height > 0 {
                // `ispe` is a FullBox: 4 bytes of version/flags precede the 32-bit
                // stored width and height (the coded image size, before any transform).
                // A UInt32 always fits in the 64-bit Int these platforms use.
                heifImageExtents[index] = (Int(width), Int(height))
            }
            guard child.end > cursor else {
                break
            }
            cursor = child.end
        }
    }

    /// Parses `ipma`, recording each item's ordered list of property indices. Handles
    /// both the 1-byte (7-bit index) and 2-byte (15-bit index) association forms and
    /// masks off the essential bit; index 0 means "no property".
    private mutating func parseItemPropertyAssociations(_ box: Box) {
        guard let version = readUInt8(offset: box.payloadStart),
              let flagsLowByte = readUInt8(offset: box.payloadStart + 3) else {
            return
        }
        let usesLargeIndex = (flagsLowByte & 0x01) == 1
        var cursor = box.payloadStart + 4
        guard let entryCount = readUInt32(offset: cursor) else {
            return
        }
        cursor += 4
        guard entryCount <= 10_000 else {
            appendDiagnostic(code: "isoItemPropertyAssociationLimitExceeded", message: "ISO BMFF item-property-association count exceeds the safety limit.", byteRange: box.start..<box.end)
            return
        }
        for _ in 0..<entryCount {
            let itemID: UInt32
            if version < 1 {
                guard let id = readUInt16(offset: cursor) else {
                    return
                }
                itemID = UInt32(id)
                cursor += 2
            } else {
                guard let id = readUInt32(offset: cursor) else {
                    return
                }
                itemID = id
                cursor += 4
            }
            guard let associationCount = readUInt8(offset: cursor) else {
                return
            }
            cursor += 1
            var indices: [Int] = []
            for _ in 0..<associationCount {
                if usesLargeIndex {
                    guard let raw = readUInt16(offset: cursor) else {
                        return
                    }
                    indices.append(Int(raw & 0x7FFF))
                    cursor += 2
                } else {
                    guard let raw = readUInt8(offset: cursor) else {
                        return
                    }
                    indices.append(Int(raw & 0x7F))
                    cursor += 1
                }
            }
            heifItemPropertyAssociations[itemID] = indices
        }
    }

    /// Fills the stored pixel dimensions from the primary item's `ispe` when the
    /// embedded Exif did not supply them.
    ///
    /// `ispe` is the coded (stored, unrotated) size of the image item and is always
    /// present, so it is the dimension source for HEIF/AVIF files that carry no Exif —
    /// exactly the files this parser previously reported with `nil` dimensions. Exif
    /// `PixelXDimension`/`PixelYDimension` is kept as the preferred source when present
    /// (``mergeCamera(_:preferIncoming:)`` keeps the existing value), so files that have
    /// both are unchanged. Runs after ``parseHEIFEXIFItems()`` for that reason.
    private mutating func applyHEIFImageDimensions() {
        guard let primaryItemID,
              let associations = heifItemPropertyAssociations[primaryItemID] else {
            return
        }
        for index in associations {
            guard let extents = heifImageExtents[index] else {
                continue
            }
            appendFinding(namespace: "heif.ispe", key: "ImageWidth", value: String(extents.width), sourcePath: "iso.meta.iprp.ipco.\(index).ImageWidth", byteRange: nil)
            appendFinding(namespace: "heif.ispe", key: "ImageHeight", value: String(extents.height), sourcePath: "iso.meta.iprp.ipco.\(index).ImageHeight", byteRange: nil)
            mergeCamera(CameraMetadata(pixelWidth: extents.width, pixelHeight: extents.height))
            return
        }
    }

    /// Resolves the primary item's transform properties into an EXIF orientation and
    /// lets it decide ``CameraMetadata/orientation``.
    ///
    /// HEIF readers apply `irot`/`imir` to the reconstructed image, so when the primary
    /// item carries either, that transform — not the Exif `Orientation` tag — is what a
    /// display sees; applying both would rotate twice. Runs after ``parseHEIFEXIFItems()``
    /// so a transform value overrides any Exif orientation already merged, while a file
    /// with no transform property keeps its Exif orientation untouched. Pixel dimensions
    /// stay as stored, exactly as for Exif-oriented JPEGs.
    private mutating func applyHEIFTransformOrientation() {
        guard let primaryItemID,
              let associations = heifItemPropertyAssociations[primaryItemID] else {
            return
        }
        var transforms: [HEIFTransformProperty.Kind] = []
        for index in associations {
            guard let property = heifTransformProperties[index] else {
                continue
            }
            switch property.kind {
            case let .rotation(angle):
                appendFinding(namespace: "heif.irot", key: "Rotation", value: String(angle), sourcePath: "iso.meta.iprp.ipco.\(index).Rotation", byteRange: property.byteRange)
            case let .mirror(axis):
                appendFinding(namespace: "heif.imir", key: "Mirror", value: String(axis), sourcePath: "iso.meta.iprp.ipco.\(index).Mirror", byteRange: property.byteRange)
            }
            transforms.append(property.kind)
        }
        guard !transforms.isEmpty,
              let orientation = Self.exifOrientation(for: transforms) else {
            return
        }
        appendFinding(namespace: "heif.transform", key: "Orientation", value: String(orientation), sourcePath: "iso.meta.iprp.Orientation", byteRange: nil)
        mergeCamera(CameraMetadata(orientation: orientation), preferIncoming: true)
    }

    private mutating func parseHEIFEXIFItems() {
        for itemID in exifItemIDs.sorted() {
            guard let extents = itemExtents[itemID] else {
                appendDiagnostic(code: "heifExifItemMissingLocation", message: "HEIF EXIF item \(itemID) has no item-location extent.", byteRange: nil)
                continue
            }
            for extent in extents {
                guard extent.length > 0,
                      extent.length <= UInt64(Self.maxMetadataPayloadLength),
                      let tiffOffset = heifEXIFTIFFOffset(itemOffset: extent.offset, itemLength: extent.length) else {
                    appendDiagnostic(
                        code: "heifExifItemUnreadable",
                        message: "HEIF EXIF item \(itemID) did not contain a readable TIFF payload.",
                        byteRange: boundedRange(offset: extent.offset, length: extent.length)
                    )
                    continue
                }
                var parser = TIFFMetadataParser(source: source, fileExtension: fileExtension, baseOffset: tiffOffset, family: .heif)
                mergeEmbedded(result: parser.parse())
            }
        }
    }

    private func heifEXIFTIFFOffset(itemOffset: UInt64, itemLength: UInt64) -> UInt64? {
        let probeLength = Int(min(itemLength, 64))
        guard let itemEnd = checkedAdd(itemOffset, itemLength),
              let probe = readData(offset: itemOffset, length: UInt64(probeLength)) else {
            return nil
        }
        if probe.count >= 6,
           Data(probe[0..<6]) == Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00]),
           let tiffOffset = checkedAdd(itemOffset, 6),
           isTIFFHeader(at: tiffOffset) {
            return tiffOffset
        }
        if isTIFFHeader(at: itemOffset) {
            return itemOffset
        }
        if probe.count >= 4 {
            let offset = UInt64(Self.readUInt32(from: probe, offset: 0))
            let candidates = [
                checkedAdd(itemOffset, offset),
                checkedAdd(itemOffset, 4).flatMap { checkedAdd($0, offset) },
            ].compactMap { $0 }
            for candidate in candidates where candidate < itemEnd && isTIFFHeader(at: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func boundedRange(offset: UInt64, length: UInt64) -> Range<UInt64>? {
        guard offset < source.size else {
            return nil
        }
        let end = checkedAdd(offset, length).map { min($0, source.size) } ?? source.size
        guard end >= offset else {
            return nil
        }
        return offset..<end
    }

    private func checkedAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    private func isTIFFHeader(at offset: UInt64) -> Bool {
        guard let header = readData(offset: offset, length: 4), header.count == 4 else {
            return false
        }
        return (header[0] == 0x49 && header[1] == 0x49 && header[2] == 0x2A && header[3] == 0x00)
            || (header[0] == 0x4D && header[1] == 0x4D && header[2] == 0x00 && header[3] == 0x2A)
    }

    private mutating func mergeEmbedded(result: ParsedMetadata) {
        let idOffset = findings.count
        findings.append(
            contentsOf: result.findings.map { finding in
                MetadataFinding(
                    id: idOffset + finding.id,
                    namespace: finding.namespace,
                    key: finding.key,
                    rawValue: finding.rawValue,
                    parser: finding.parser,
                    sourcePath: finding.sourcePath,
                    byteRange: finding.byteRange
                )
            }
        )
        timestamps.append(
            contentsOf: result.timestamps.map { timestamp in
                timestamp.rebasingEvidence(by: idOffset)
            }
        )
        locations.append(contentsOf: result.locations.map { location in
            location.rebasingEvidence(by: idOffset)
        })
        if let embeddedCamera = result.camera {
            mergeCamera(embeddedCamera, preferIncoming: true)
        }
        diagnostics.append(contentsOf: result.diagnostics)
    }

    private mutating func recordQuickTimeContainerCreationDate(_ box: Box, path: String) {
        guard box.payloadStart + 8 <= box.end,
              let version = readUInt8(offset: box.payloadStart) else {
            return
        }
        let creationOffset = box.payloadStart + 4
        let seconds: UInt64?
        if version == 1,
           creationOffset + 8 <= box.end {
            seconds = readUInt64(offset: creationOffset)
        } else if version == 0,
                  creationOffset + 4 <= box.end,
                  let value = readUInt32(offset: creationOffset) {
            seconds = UInt64(value)
        } else {
            seconds = nil
        }
        guard let seconds,
              let date = Self.quickTimeDate(seconds: seconds) else {
            return
        }
        let findingID = appendFinding(namespace: "quicktime.container", key: box.type, value: String(seconds), sourcePath: path, byteRange: creationOffset..<min(creationOffset + (version == 1 ? 8 : 4), box.end))
        timestamps.append(
            CaptureTimestampCandidate(
                role: .quickTimeContainerCreationDate,
                rawTimestamp: String(seconds),
                dateComponents: CaptureDateComponents.utcComponents(from: date),
                instant: date,
                offsetSeconds: 0,
                authority: .absoluteInstant,
                evidenceIDs: [findingID]
            )
        )
    }

    private mutating func recordTimestamp(
        _ rawValue: String,
        role: CaptureTimestampCandidate.Role,
        namespace: String,
        key: String,
        sourcePath: String
    ) {
        let findingID = appendFinding(namespace: namespace, key: key, value: rawValue, sourcePath: sourcePath, byteRange: nil)
        if let parsed = Self.parseTimestampWithOffset(rawValue) {
            timestamps.append(
                CaptureTimestampCandidate(
                    role: role,
                    rawTimestamp: rawValue,
                    dateComponents: parsed.offsetKind == .utc ? CaptureDateComponents.utcComponents(from: parsed.instant) : parsed.localComponents,
                    instant: parsed.instant,
                    offsetSeconds: parsed.offsetKind.secondsFromGMT,
                    authority: parsed.offsetKind == .utc ? .absoluteInstant : .localWithOffset,
                    evidenceIDs: [findingID]
                )
            )
        } else if let components = Self.parseLocalTimestampComponents(rawValue) {
            timestamps.append(
                CaptureTimestampCandidate(
                    role: role,
                    rawTimestamp: rawValue,
                    dateComponents: components,
                    instant: nil,
                    offsetSeconds: nil,
                    authority: .localWithoutOffset,
                    evidenceIDs: [findingID]
                )
            )
        }
    }

    private mutating func recordLocation(
        _ rawValue: String,
        namespace: String,
        key: String,
        sourcePath: String
    ) {
        guard let location = Self.parseLocation(from: rawValue) else {
            return
        }
        let findingID = appendFinding(namespace: namespace, key: key, value: rawValue, sourcePath: sourcePath, byteRange: nil)
        locations.append(
            CaptureLocationCandidate(
                latitude: location.latitude,
                longitude: location.longitude,
                altitudeMeters: location.altitudeMeters,
                rawValue: rawValue,
                source: sourcePath,
                origin: .quickTime,
                evidenceIDs: [findingID]
            )
        )
    }

    private mutating func recordCameraValue(
        _ rawValue: String,
        field: CameraField,
        namespace: String,
        key: String,
        sourcePath: String
    ) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            return
        }
        appendFinding(namespace: namespace, key: key, value: value, sourcePath: sourcePath, byteRange: nil)
        switch field {
        case .make:
            mergeCamera(CameraMetadata(make: value))
        case .model:
            mergeCamera(CameraMetadata(model: value))
        case .lensModel:
            mergeCamera(CameraMetadata(lensModel: value))
        case .serialNumber:
            mergeCamera(CameraMetadata(serialNumber: value))
        }
    }

    private mutating func mergeCamera(_ incoming: CameraMetadata, preferIncoming: Bool = false) {
        guard let current = camera else {
            camera = incoming
            return
        }
        camera = CameraMetadata(
            make: preferIncoming ? incoming.make ?? current.make : current.make ?? incoming.make,
            model: preferIncoming ? incoming.model ?? current.model : current.model ?? incoming.model,
            lensModel: preferIncoming ? incoming.lensModel ?? current.lensModel : current.lensModel ?? incoming.lensModel,
            serialNumber: preferIncoming ? incoming.serialNumber ?? current.serialNumber : current.serialNumber ?? incoming.serialNumber,
            orientation: preferIncoming ? incoming.orientation ?? current.orientation : current.orientation ?? incoming.orientation,
            pixelWidth: preferIncoming ? incoming.pixelWidth ?? current.pixelWidth : current.pixelWidth ?? incoming.pixelWidth,
            pixelHeight: preferIncoming ? incoming.pixelHeight ?? current.pixelHeight : current.pixelHeight ?? incoming.pixelHeight
        )
    }

    @discardableResult
    private mutating func appendFinding(
        namespace: String,
        key: String,
        value: String,
        sourcePath: String,
        byteRange: Range<UInt64>?
    ) -> Int {
        let id = findings.count
        findings.append(
            MetadataFinding(
                id: id,
                namespace: namespace,
                key: key,
                rawValue: value,
                parser: isoParserName,
                sourcePath: sourcePath,
                byteRange: byteRange
            )
        )
        return id
    }

    private mutating func appendDiagnostic(code: String, message: String, byteRange: Range<UInt64>?) {
        diagnostics.append(
            MetadataDiagnostic(
                severity: .warning,
                code: code,
                message: message,
                parser: isoParserName,
                byteRange: byteRange
            )
        )
    }

    /// HEIF is the item-based image format of ISO/IEC 23008-12; AVIF and every other MIAF
    /// profile are that format with a different codec, so they report the same family.
    private func inferredFamily() -> FormatIdentity.Family {
        let heifExtensions: Set<String> = ["heic", "heics", "heif", "heifs", "hif", "avci", "avcs", "avif", "avifs"]
        let heifBrands: Set<String> = [
            "heic", "heix", "heim", "heis", "hevc", "hevx", "hevm", "hevs",
            "mif1", "msf1", "miaf", "avif", "avis",
        ]
        if heifExtensions.contains(fileExtension) || heifBrands.contains(brand ?? "") {
            return .heif
        }
        return .isoBMFF
    }

    /// Decides still/movie/sound from what was actually in the file, not its name.
    ///
    /// A video track makes a movie even when a poster image item sits beside it; a primary
    /// image item (or an image-sequence track) makes a still; a file whose only track is
    /// sound is audio. `nil` when none of those was seen — a truncated or unusual file —
    /// so the public kind falls back to what the family implies.
    private func structuralKind() -> FormatIdentity.Kind? {
        // Canon's CR3 is a still in a movie's clothing: its full-size raster, preview and
        // thumbnail are each a `vide` track. The `crx ` brand is the only reliable tell.
        if brand == "crx " {
            return .image
        }
        if sawVideoTrack {
            return .video
        }
        if primaryItemID != nil || sawImageSequenceTrack {
            return .image
        }
        if sawAudioTrack {
            return .audio
        }
        return nil
    }

    private func startsWithChildBox(at offset: UInt64, limit: UInt64) -> Bool {
        guard let box = readBox(at: offset, limit: limit) else {
            return false
        }
        return box.size > 0 && box.end <= limit && box.type.isLikelyASCIIBoxType
    }

    private func readBox(at offset: UInt64, limit: UInt64) -> Box? {
        guard offset + 8 <= limit,
              let header = readData(offset: offset, length: 8) else {
            return nil
        }
        let size32 = Self.readUInt32(from: header, offset: 0)
        let typeBytes = Array(header[4..<8])
        var size = UInt64(size32)
        var headerSize: UInt64 = 8
        if size32 == 1 {
            guard offset + 16 <= limit,
                  let extendedHeader = readData(offset: offset, length: 16) else {
                return nil
            }
            size = Self.readUInt64(from: extendedHeader, offset: 8)
            headerSize = 16
        } else if size32 == 0 {
            size = limit - offset
        }
        guard size >= headerSize,
              offset + size <= limit else {
            return nil
        }
        return Box(start: offset, size: size, typeBytes: typeBytes, headerSize: headerSize)
    }

    private func readData(offset: UInt64, length: UInt64) -> Data? {
        guard length <= UInt64(Int.max) else {
            return nil
        }
        return try? source.data(offset: offset, length: Int(length))
    }

    private func readUInt8(offset: UInt64) -> UInt8? {
        readData(offset: offset, length: 1)?.first
    }

    private func readUInt16(offset: UInt64) -> UInt16? {
        readData(offset: offset, length: 2).map { Self.readUInt16(from: $0, offset: 0) }
    }

    private func readUInt32(offset: UInt64) -> UInt32? {
        readData(offset: offset, length: 4).map { Self.readUInt32(from: $0, offset: 0) }
    }

    private func readUInt64(offset: UInt64) -> UInt64? {
        readData(offset: offset, length: 8).map { Self.readUInt64(from: $0, offset: 0) }
    }

    private func readVariableInteger(offset: UInt64, byteCount: Int) -> UInt64? {
        guard byteCount >= 0, byteCount <= 8 else {
            return nil
        }
        if byteCount == 0 {
            return 0
        }
        guard let data = readData(offset: offset, length: UInt64(byteCount)) else {
            return nil
        }
        return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private func readASCIIString(offset: UInt64, length: UInt64) -> String? {
        readData(offset: offset, length: length).flatMap {
            String(data: $0, encoding: .ascii)
        }
    }

    private func readString(offset: UInt64, length: UInt64) -> String? {
        readData(offset: offset, length: length).flatMap(Self.decodeString)
    }

    private static func readUInt16(from data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private static func readUInt32(from bytes: [UInt8]) -> UInt32 {
        bytes.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func readUInt32(from data: Data, offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func readUInt64(from data: Data, offset: Int) -> UInt64 {
        data[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    /// A 2×2 integer transform of image coordinates (x rightward, y downward), used to
    /// compose HEIF rotations and mirrors and then match the result to an EXIF orientation.
    private struct OrientationMatrix: Equatable {
        let a, b, c, d: Int   // rows: [[a, b], [c, d]]

        func multiplied(by other: OrientationMatrix) -> OrientationMatrix {
            OrientationMatrix(
                a: a * other.a + b * other.c,
                b: a * other.b + b * other.d,
                c: c * other.a + d * other.c,
                d: c * other.b + d * other.d
            )
        }
    }

    /// The eight EXIF orientations as the transform each applies to the stored image to
    /// produce the displayed image. These are the eight elements of the dihedral group of
    /// the square, so any composition of rotations and mirrors matches exactly one.
    private static let exifOrientationMatrices: [(orientation: Int, matrix: OrientationMatrix)] = [
        (1, OrientationMatrix(a: 1, b: 0, c: 0, d: 1)),
        (2, OrientationMatrix(a: -1, b: 0, c: 0, d: 1)),
        (3, OrientationMatrix(a: -1, b: 0, c: 0, d: -1)),
        (4, OrientationMatrix(a: 1, b: 0, c: 0, d: -1)),
        (5, OrientationMatrix(a: 0, b: 1, c: 1, d: 0)),
        (6, OrientationMatrix(a: 0, b: -1, c: 1, d: 0)),
        (7, OrientationMatrix(a: 0, b: -1, c: -1, d: 0)),
        (8, OrientationMatrix(a: 0, b: 1, c: -1, d: 0)),
    ]

    private static func transformMatrix(_ kind: HEIFTransformProperty.Kind) -> OrientationMatrix {
        switch kind {
        case let .rotation(angle):
            // `angle` × 90° in the anticlockwise direction about the image centre.
            let rotate90Anticlockwise = OrientationMatrix(a: 0, b: 1, c: -1, d: 0)
            var matrix = OrientationMatrix(a: 1, b: 0, c: 0, d: 1)
            for _ in 0..<Int(angle % 4) {
                matrix = rotate90Anticlockwise.multiplied(by: matrix)
            }
            return matrix
        case let .mirror(axis):
            // axis 0 exchanges top and bottom (EXIF 4); axis 1 exchanges left and right (EXIF 2).
            return axis == 0
                ? OrientationMatrix(a: 1, b: 0, c: 0, d: -1)
                : OrientationMatrix(a: -1, b: 0, c: 0, d: 1)
        }
    }

    /// Composes transform properties in the order `ipma` lists them (each applied after
    /// the one before) and returns the matching EXIF orientation (1...8), or `nil` when
    /// the composition is somehow not one of the eight.
    private static func exifOrientation(for transforms: [HEIFTransformProperty.Kind]) -> Int? {
        var matrix = OrientationMatrix(a: 1, b: 0, c: 0, d: 1)
        for kind in transforms {
            matrix = transformMatrix(kind).multiplied(by: matrix)
        }
        return exifOrientationMatrices.first { $0.matrix == matrix }?.orientation
    }

}

private extension String {
    var isLikelyASCIIBoxType: Bool {
        count == 4 && utf8.allSatisfy { byte in
            byte >= 0x20 && byte <= 0x7E
        }
    }
}

extension String {
    var isLikelyISOBoxType: Bool {
        count == 4 && utf8.allSatisfy { byte in
            (byte >= 0x20 && byte <= 0x7E) || (byte >= 0xA9 && byte <= 0xFF)
        }
    }
}
