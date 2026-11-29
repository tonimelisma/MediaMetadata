import Foundation
@testable import MediaMetadata
import XCTest

/// A camera's log encoding, read from the two places cameras record it.
///
/// Apple writes a `logs` box inside the video sample entry, holding the reverse-DNS
/// identifier Core Media calls `LogTransferFunction` (measured with `AVAssetWriter` on
/// macOS 27: `com.apple.rec2020.apple-log` beside `colr` nclc 9/2/9, and
/// `com.apple.apple-wide-gamut.apple-log` beside nclc 2/2/9). Sony writes the picture
/// profile into its non-real-time XML in the `meta` box (handler `nrtm`):
/// `<Item name="CaptureGammaEquation" value="…"/>` and `CaptureColorPrimaries`.
final class LogEncodingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Apple

    // Validates: MM-051
    func testAppleLogIsReadFromTheSampleEntrysLogsBox() throws {
        let url = try write(movie(sampleEntryChildren: colr(9, 2, 9) + logs("com.apple.rec2020.apple-log")))
        XCTAssertEqual(
            MediaMetadataReader.read(url: url).video?.logEncoding,
            LogEncoding(curve: .appleLog, gamut: .rec2020)
        )
    }

    // Validates: MM-051
    func testAppleLog2IsReadFromTheSampleEntrysLogsBox() throws {
        let url = try write(movie(sampleEntryChildren: colr(2, 2, 9) + logs("com.apple.apple-wide-gamut.apple-log")))
        XCTAssertEqual(
            MediaMetadataReader.read(url: url).video?.logEncoding,
            LogEncoding(curve: .appleLog, gamut: .appleWideGamut)
        )
    }

    // Validates: MM-051
    func testALogsBoxWithATrailingNulIsStillRead() throws {
        let url = try write(movie(sampleEntryChildren: logs("com.apple.rec2020.apple-log\0")))
        XCTAssertEqual(MediaMetadataReader.read(url: url).video?.logEncoding?.curve, .appleLog)
    }

    // Validates: MM-051
    func testAnUnknownLogsIdentifierReportsNoEncodingButKeepsTheEvidence() throws {
        let url = try write(movie(sampleEntryChildren: logs("com.example.some-future-log")))
        let result = MediaMetadataReader.read(url: url)
        XCTAssertNil(result.video?.logEncoding)
        XCTAssertEqual(result.outcome, .parsed)
        XCTAssertEqual(result.video?.codec, .hevc)
    }

    // Validates: MM-051
    func testAnAudioTracksSampleEntryIsNotReadForALogEncoding() throws {
        let url = try write(movie(handler: "soun", sampleEntryChildren: logs("com.apple.rec2020.apple-log")))
        XCTAssertNil(MediaMetadataReader.read(url: url).video?.logEncoding)
    }

    // Validates: MM-051
    func testAMovieWithoutOneReportsNone() throws {
        let url = try write(movie(sampleEntryChildren: colr(9, 18, 9)))
        let result = MediaMetadataReader.read(url: url)
        XCTAssertNil(result.video?.logEncoding)
        XCTAssertEqual(result.video?.codec, .hevc)
    }

    // Validates: MM-051
    func testATruncatedSampleEntryReportsNoneAndStillReadsTheCodec() throws {
        // The entry's size still claims its `logs` child, but the bytes stop inside its header.
        let entry = sampleEntry(children: logs("com.apple.rec2020.apple-log"))
        let url = try write(movie(rawSampleEntry: Data(entry.prefix(40))))
        let result = MediaMetadataReader.read(url: url)
        XCTAssertNil(result.video?.logEncoding)
        XCTAssertEqual(result.video?.codec, .hevc)
    }

    // MARK: - Sony

    // Validates: MM-051
    func testSonySLog3CineIsReadFromTheNRTMXML() throws {
        let url = try write(movie(udta: Data()) + sonyMeta(gamma: "s-log3-cine", primaries: "s-gamut3-cine"), extension: "mp4")
        XCTAssertEqual(MediaMetadataReader.read(url: url).video?.logEncoding, LogEncoding(curve: .sLog3, gamut: .sGamut3Cine))
    }

    // Validates: MM-051
    func testSonyCurvesAndGamutsMapToTheirEncodings() throws {
        let cases: [(String, String?, LogEncoding?)] = [
            ("s-log3", "s-gamut3", LogEncoding(curve: .sLog3, gamut: .sGamut3)),
            ("s-log3", "s-gamut3-cine", LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)),
            ("s-log2", "s-gamut", LogEncoding(curve: .sLog2, gamut: .sGamut)),
            ("s-log2", "s-gamut3-cine", LogEncoding(curve: .sLog2, gamut: .sGamut3Cine)),
            ("s-log3", "rec2020", LogEncoding(curve: .sLog3, gamut: .rec2020)),
            ("s-log3", "rec709", LogEncoding(curve: .sLog3, gamut: .rec709)),
            // The gamma value names S-Gamut3.Cine itself; a file without primaries keeps it.
            ("s-log3-cine", nil, LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)),
            ("s-log3", nil, LogEncoding(curve: .sLog3, gamut: nil)),
            // Sony's spelling varies in case and in `.` for `-`.
            ("S-Log3", "S-Gamut3.Cine", LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)),
            ("s-log3", "Unknown", LogEncoding(curve: .sLog3, gamut: nil)),
            // Not log: HLG (plain, and with S-Log3's OOTF look), standard gammas, picture profiles.
            ("rec2100-hlg", "rec2020", nil),
            ("hlg-slog3ootf", "rec2020", nil),
            ("rec709-xvycc", "rec709", nil),
            ("s-cinetone", "s-gamut3-cine", nil),
            ("user9", nil, nil),
            // S-Log (the first) is not a curve this library names.
            ("s-log", "s-gamut", nil),
        ]
        for (gamma, primaries, expected) in cases {
            let url = try write(movie() + sonyMeta(gamma: gamma, primaries: primaries), extension: "mp4")
            XCTAssertEqual(MediaMetadataReader.read(url: url).video?.logEncoding, expected, "\(gamma) \(primaries ?? "-")")
        }
    }

    // Validates: MM-051
    func testSonyXMLInsideMoovIsReadToo() throws {
        let url = try write(movie(moovChildren: sonyMeta(gamma: "s-log3", primaries: "s-gamut3")), extension: "mp4")
        XCTAssertEqual(MediaMetadataReader.read(url: url).video?.logEncoding, LogEncoding(curve: .sLog3, gamut: .sGamut3))
    }

    // Validates: MM-051
    /// The committed Sony A6700 clip was recorded in HLG with S-Log3's OOTF look
    /// (`hlg-slog3ootf` / `rec2020`): an HLG signal, not log.
    func testTheCommittedSonyHLGClipReportsNoLogEncoding() throws {
        let url = Self.fixturesURL.appendingPathComponent("videometa/sony_a6700.mp4")
        let result = MediaMetadataReader.read(url: url)
        XCTAssertNotNil(result.video)
        XCTAssertNil(result.video?.logEncoding)
    }

    // MARK: - Identifiers

    // Validates: MM-052
    func testEveryCurveAndGamutRoundTripsThroughItsIdentifier() {
        for curve in LogCurve.allCases {
            XCTAssertEqual(LogCurve(identifier: curve.identifier), curve)
        }
        for gamut in LogGamut.allCases {
            XCTAssertEqual(LogGamut(identifier: gamut.identifier), gamut)
        }
        XCTAssertNil(LogCurve(identifier: "not-a-curve"))
        XCTAssertNil(LogGamut(identifier: "not-a-gamut"))
    }

    // MARK: - Read granularity

    // Validates: MM-005
    func testTheLogEncodingDoesNotDependOnReadGranularity() throws {
        let bytes = movie(sampleEntryChildren: colr(9, 2, 9) + logs("com.apple.rec2020.apple-log"))
        let exact = MediaMetadataReader.read(source: DataSource(bytes: bytes), filenameHint: "a.mov")
        XCTAssertNotNil(exact.video?.logEncoding)
        for chunkSize in [1, 3, 16, 1024] {
            let cached = CachingByteSource(wrapping: DataSource(bytes: bytes), chunkSize: chunkSize)
            XCTAssertEqual(
                MediaMetadataReader.read(source: cached, filenameHint: "a.mov").video,
                exact.video,
                "chunk \(chunkSize)"
            )
        }
    }

    // MARK: - Fixtures

    /// A QuickTime movie with one track whose sample description has one visual sample
    /// entry (`hvc1`) carrying `sampleEntryChildren` after its 78-byte header.
    func movie(handler: String = "vide", sampleEntryChildren: Data = Data(), udta: Data = Data(), moovChildren: Data = Data()) -> Data {
        movie(handler: handler, rawSampleEntry: sampleEntry(children: sampleEntryChildren), udta: udta, moovChildren: moovChildren)
    }

    func movie(handler: String = "vide", rawSampleEntry: Data, udta: Data = Data(), moovChildren: Data = Data()) -> Data {
        let stsd = box("stsd", payload: be32(0) + be32(1) + rawSampleEntry)
        let hdlr = box("hdlr", payload: be32(0) + be32(0) + Data(handler.utf8) + Data(repeating: 0, count: 13))
        let mdia = box("mdia", payload: hdlr + box("minf", payload: box("stbl", payload: stsd)))
        let trak = box("trak", payload: mdia)
        let ftyp = box("ftyp", payload: Data("qt  ".utf8) + be32(0) + Data("qt  ".utf8))
        let userData = udta.isEmpty ? Data() : box("udta", payload: udta)
        return ftyp + box("moov", payload: trak + userData + moovChildren)
    }

    /// Sony's non-real-time metadata: a `meta` full box, handler `nrtm`, an `xml ` full box.
    func sonyMeta(gamma: String, primaries: String?) -> Data {
        let primariesItem = primaries.map { #"<Item name="CaptureColorPrimaries" value="\#($0)"/>"# } ?? ""
        let xml = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20">
        <AcquisitionRecord><Group name="CameraUnitMetadataSet">
        <Item name="CaptureGammaEquation" value="\#(gamma)"/>
        \#(primariesItem)
        <Item name="CodingEquations" value="rec709"/>
        </Group></AcquisitionRecord>
        </NonRealTimeMeta>
        """#
        let handler = box("hdlr", payload: be32(0) + be32(0) + Data("nrtm".utf8) + Data(repeating: 0, count: 13))
        return box("meta", payload: be32(0) + handler + box("xml ", payload: be32(0) + Data(xml.utf8)))
    }

    static let fixturesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    func sampleEntry(fourCC: String = "hvc1", children: Data) -> Data {
        // 6 reserved, data-reference index, then the 70 bytes of a visual sample entry.
        var header = Data(repeating: 0, count: 6) + be16(1)
        header += Data(repeating: 0, count: 16) + be16(64) + be16(64)
        header += be32(0x0048_0000) + be32(0x0048_0000) + be32(0) + be16(1)
        header += Data(repeating: 0, count: 32) + be16(0x18) + be16(0xFFFF)
        return box(fourCC, payload: header + children)
    }

    func colr(_ primaries: UInt16, _ transfer: UInt16, _ matrix: UInt16) -> Data {
        box("colr", payload: Data("nclc".utf8) + be16(primaries) + be16(transfer) + be16(matrix))
    }

    func logs(_ identifier: String) -> Data {
        box("logs", payload: Data(identifier.utf8))
    }

    func box(_ type: String, payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    func write(_ data: Data, extension fileExtension: String = "mov") throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension)
        try data.write(to: url)
        return url
    }

    func be16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    func be32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }
}

/// An in-memory `MediaByteSource` that answers every in-range read exactly.
private struct DataSource: MediaByteSource {
    let bytes: Data
    var size: UInt64 { UInt64(bytes.count) }

    func data(offset: UInt64, length: Int) throws -> Data? {
        guard length >= 0, offset <= UInt64(bytes.count), length <= bytes.count - Int(offset) else {
            return nil
        }
        return bytes.subdata(in: Int(offset)..<(Int(offset) + length))
    }

    func close() {}
}
