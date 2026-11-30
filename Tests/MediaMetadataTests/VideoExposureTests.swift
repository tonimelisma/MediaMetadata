import Foundation
@testable import MediaMetadata
import XCTest

/// A video's exposure as its camera records it frame by frame in timed metadata.
///
/// Sony XAVC writes SMPTE RDD 18 acquisition metadata in an `rtmd` track: each sample is a
/// short header whose first two bytes give its length (28 in an ILCE-6700's), then KLV
/// packets — the Lens Unit set (iris) and the Camera Unit set (ND, shutter, gain, ISO), each a
/// local set of 2-byte tags with 2-byte lengths. iPhone HDR clips write
/// `mdta/com.apple.quicktime.scene-illuminance` (data type `com.apple.quicktime.milli-lux`, a
/// UInt32) in a `mebx` track, and the clip's iris as the track-level key
/// `com.apple.quicktime.camera.lens_irisfnumber` (`"F1.80"`). Both shapes were measured on
/// camera originals; the fixtures here are synthetic.
final class VideoExposureTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Sony rtmd

    // Validates: MM-053
    /// The values a Sony a6700 records on every frame of a night clip: f/1.4 (0xF05F), 1/30 s,
    /// +40 dB and ISO 12800, which is EV100 = log2(1.403² × 30) − log2(128) ≈ −1.12.
    func testSonyRTMDExposureIsReadFromEveryFrame() throws {
        let sample = rtmdSample(iris: 0xF05F, shutter: (1, 30), gainCentidecibels: 4000, iso: 12800)
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: Array(repeating: sample, count: 12))).video?.exposure)
        XCTAssertEqual(exposure.samplesRead, 12)
        XCTAssertEqual(try XCTUnwrap(exposure.fNumber), 1.403, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(exposure.shutterSeconds), 1.0 / 30.0, accuracy: 1e-9)
        XCTAssertEqual(exposure.isoSensitivity, 12800)
        XCTAssertEqual(exposure.masterGainDecibels, 40)
        XCTAssertNil(exposure.neutralDensityFactor)
        XCTAssertEqual(try XCTUnwrap(exposure.exposureValue100), -1.116, accuracy: 0.001)
        XCTAssertNil(exposure.sceneIlluminanceLux)
    }

    // Validates: MM-053
    func testEachFieldIsTheMedianOverTheFramesAndEVIsComputedPerFrame() throws {
        let samples = [
            rtmdSample(iris: 0xE000, shutter: (1, 50), gainCentidecibels: 0, iso: 100),
            rtmdSample(iris: 0xE000, shutter: (1, 50), gainCentidecibels: 600, iso: 400),
            rtmdSample(iris: 0xE000, shutter: (1, 50), gainCentidecibels: 1200, iso: 1600),
        ]
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: samples)).video?.exposure)
        XCTAssertEqual(exposure.isoSensitivity, 400)
        XCTAssertEqual(exposure.masterGainDecibels, 6)
        // f/2 (0xE000) at 1/50 s: log2(4 × 50) = 7.64, less 0, 2 and 4 stops of gain.
        XCTAssertEqual(try XCTUnwrap(exposure.exposureValue100), log2(200) - 2, accuracy: 1e-9)
    }

    // Validates: MM-053
    func testAnEvenNumberOfFramesTakesTheMeanOfTheMiddleTwo() throws {
        let samples = [100, 200, 400, 800].map { rtmdSample(iris: 0xE000, shutter: (1, 50), iso: UInt16($0)) }
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: samples)).video?.exposure)
        XCTAssertEqual(exposure.isoSensitivity, 300)
    }

    // Validates: MM-053
    /// RDD 18 §5.4.5: the value is the denominator of the filter's attenuation, 1 for clear.
    func testTheNeutralDensityFilterAddsItsStopsToTheSceneExposure() throws {
        let sample = rtmdSample(iris: 0xE000, shutter: (1, 50), iso: 100, neutralDensity: 16)
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: [sample])).video?.exposure)
        XCTAssertEqual(exposure.neutralDensityFactor, 16)
        XCTAssertEqual(try XCTUnwrap(exposure.exposureValue100), log2(200) + 4, accuracy: 1e-9)
    }

    // Validates: MM-053
    /// RDD 18 §5.3.1: 0000h–6000h is a closed iris, which records no F-number.
    func testAClosedIrisRecordsNoFNumberAndNoExposureValue() throws {
        let sample = rtmdSample(iris: 0x6000, shutter: (1, 50), iso: 100)
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: [sample])).video?.exposure)
        XCTAssertNil(exposure.fNumber)
        XCTAssertNil(exposure.exposureValue100)
        XCTAssertEqual(exposure.isoSensitivity, 100)
    }

    // Validates: MM-053
    /// RDD 18 §5.4.9: when both are recorded the shutter angle wins; it is a share of the
    /// capture frame period, 21600 minutes to one frame.
    func testTheShutterAngleWinsOverTheShutterTimeWhenTheFrameRateIsRecorded() throws {
        let sample = rtmdSample(
            iris: 0xE000,
            shutter: (1, 30),
            iso: 100,
            shutterAngleMinutes: 10800,
            captureFrameRate: (60000, 1001)
        )
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: [sample])).video?.exposure)
        XCTAssertEqual(try XCTUnwrap(exposure.shutterSeconds), 0.5 * 1001 / 60000, accuracy: 1e-12)
    }

    // Validates: MM-053
    func testAnAngleWithoutACaptureFrameRateFallsBackToTheShutterTime() throws {
        let sample = rtmdSample(iris: 0xE000, shutter: (1, 30), iso: 100, shutterAngleMinutes: 10800)
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: [sample])).video?.exposure)
        XCTAssertEqual(try XCTUnwrap(exposure.shutterSeconds), 1.0 / 30.0, accuracy: 1e-12)
    }

    // Validates: MM-053
    func testASampleWithoutAHeaderIsReadFromItsFirstKLVPacket() throws {
        let sample = rtmdSample(iris: 0xE000, shutter: (1, 50), iso: 100, header: false)
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: [sample])).video?.exposure)
        XCTAssertEqual(exposure.isoSensitivity, 100)
    }

    // Validates: MM-053
    /// A User Defined set (kind 7Fh) uses tags of its own; an 8000h there is not the iris.
    func testTagsOutsideTheLensAndCameraSetsAreNotRead() throws {
        let userSet = klv(setKind: 0x7F, items: item(0x8000, be16(0xE000)) + item(0x810B, be16(3200)))
        let sample = sonyHeader() + userSet + klv(setKind: 0x02, items: item(0x810B, be16(100)))
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: [sample])).video?.exposure)
        XCTAssertNil(exposure.fNumber)
        XCTAssertEqual(exposure.isoSensitivity, 100)
    }

    // Validates: MM-053
    /// A long clip is summarised from 64 frames spread evenly through it, so the cost of a
    /// read does not grow with the clip's length.
    func testALongTrackIsSummarisedFromFramesSpreadEvenlyThroughIt() throws {
        // The first half at ISO 100, the second at ISO 6400: an even spread sees both halves.
        let samples = (0..<1000).map { index in
            rtmdSample(iris: 0xE000, shutter: (1, 50), iso: index < 500 ? 100 : 6400)
        }
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: samples)).video?.exposure)
        XCTAssertEqual(exposure.samplesRead, 64)
        XCTAssertEqual(exposure.isoSensitivity, 3250)
    }

    // Validates: MM-055
    /// The frame budget is the consumer's: a transport where each read is a round trip may
    /// take fewer, or none and keep only what the clip-level keys record.
    func testTheConsumerChoosesHowManySamplesAreRead() throws {
        let samples = (0..<100).map { rtmdSample(iris: 0xE000, shutter: (1, 50), iso: UInt16(100 + $0)) }
        let bytes = movie(rtmdSamples: samples, videoTrackMetadata: [("com.apple.quicktime.camera.lens_irisfnumber", "F2.8")])
        let url = directory.appendingPathComponent("limit.mp4")
        try bytes.write(to: url)
        let eight = try XCTUnwrap(MediaMetadataReader.read(url: url, exposureSampleLimit: 8).video?.exposure)
        XCTAssertEqual(eight.samplesRead, 8)
        let none = try XCTUnwrap(MediaMetadataReader.read(url: url, exposureSampleLimit: 0).video?.exposure)
        XCTAssertEqual(none, VideoExposure(fNumber: 2.8))
        XCTAssertEqual(MediaMetadataReader.read(url: url, exposureSampleLimit: -3).video?.exposure, none)
        let fromSource = MediaMetadataReader.read(source: InMemorySource(bytes: bytes), filenameHint: "a.mp4", exposureSampleLimit: 0)
        XCTAssertEqual(fromSource.video?.exposure, none)
        XCTAssertGreaterThan(
            MediaMetadataReader.read(url: url).readCost.readOperationCount,
            MediaMetadataReader.read(url: url, exposureSampleLimit: 0).readCost.readOperationCount
        )
    }

    // Validates: MM-053
    /// Samples spread over chunks of different lengths, with a size table, are each found.
    func testSamplesAreLocatedThroughVariableChunksAndSampleSizes() throws {
        let samples = [100, 200, 400, 800, 1600].enumerated().map { index, iso in
            rtmdSample(iris: 0xE000, shutter: (1, 50), iso: UInt16(iso)) + Data(repeating: 0, count: index * 7)
        }
        let layout = SampleLayout(chunkLengths: [2, 1, 2], fixedSampleSize: false, largeOffsets: true)
        let exposure = try XCTUnwrap(try read(movie(rtmdSamples: samples, layout: layout)).video?.exposure)
        XCTAssertEqual(exposure.samplesRead, 5)
        XCTAssertEqual(exposure.isoSensitivity, 400)
    }

    // MARK: - Apple mebx and QuickTime camera keys

    // Validates: MM-054
    func testIPhoneSceneIlluminanceIsReadInLuxWithTheClipsIris() throws {
        let values: [UInt32] = [514_000, 745_539, 744_529]
        let bytes = movie(
            mebxKeys: [(1, "com.apple.quicktime.scene-illuminance", .reverseDNS("com.apple.quicktime.milli-lux"))],
            mebxSamples: values.map { mebxItem(key: 1, value: be32($0)) },
            videoTrackMetadata: [("com.apple.quicktime.camera.lens_irisfnumber", "F1.80")]
        )
        let exposure = try XCTUnwrap(try read(bytes).video?.exposure)
        XCTAssertEqual(exposure.samplesRead, 3)
        XCTAssertEqual(try XCTUnwrap(exposure.sceneIlluminanceLux), 744.529, accuracy: 1e-9)
        XCTAssertEqual(exposure.fNumber, 1.8)
        XCTAssertNil(exposure.exposureValue100)
    }

    // Validates: MM-054
    /// Without the milli-lux data type the unit is not recorded, so no illuminance is reported.
    func testSceneIlluminanceWithoutTheMilliLuxDataTypeIsNotRead() throws {
        let bytes = movie(
            mebxKeys: [(1, "com.apple.quicktime.scene-illuminance", .wellKnown(77))],
            mebxSamples: [mebxItem(key: 1, value: be32(514_000))]
        )
        XCTAssertNil(try read(bytes).video?.exposure)
    }

    // Validates: MM-054
    /// The SMPTE-derived QuickTime camera keys are UTF-8 (AVMetadataIdentifiers.h, macOS 27.2
    /// SDK): `"800"`, a time in seconds, and `"F2.8"` or `"2.8"`.
    func testQuickTimeCameraKeysGiveTheExposureValue() throws {
        let bytes = movie(
            mebxKeys: [
                (1, "org.smpte.rdd18.camera.isosensitivity", .wellKnown(1)),
                (2, "org.smpte.rdd18.camera.shutterspeed_time", .wellKnown(1)),
            ],
            mebxSamples: [
                mebxItem(key: 1, value: Data("800".utf8)) + mebxItem(key: 2, value: Data("1/50".utf8)),
                mebxItem(key: 1, value: Data("800".utf8)) + mebxItem(key: 2, value: Data("0.02".utf8)),
            ],
            videoTrackMetadata: [("com.apple.quicktime.camera.lens_irisfnumber", "2.8")]
        )
        let exposure = try XCTUnwrap(try read(bytes).video?.exposure)
        XCTAssertEqual(exposure.isoSensitivity, 800)
        XCTAssertEqual(try XCTUnwrap(exposure.shutterSeconds), 0.02, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(exposure.exposureValue100), log2(2.8 * 2.8 / 0.02) - 3, accuracy: 1e-9)
    }

    // Validates: MM-054
    func testClipLevelCameraKeysAloneGiveTheExposure() throws {
        let bytes = movie(videoTrackMetadata: [
            ("com.apple.quicktime.camera.lens_irisfnumber", "f/4"),
            ("org.smpte.rdd18.camera.isosensitivity", "200"),
            ("org.smpte.rdd18.camera.shutterspeed_time", "1/100"),
        ])
        let exposure = try XCTUnwrap(try read(bytes).video?.exposure)
        XCTAssertEqual(exposure.samplesRead, 0)
        XCTAssertEqual(exposure.fNumber, 4)
        XCTAssertEqual(try XCTUnwrap(exposure.exposureValue100), log2(16 * 100) - 1, accuracy: 1e-9)
    }

    // Validates: MM-054
    func testUnparsableCameraKeyValuesAreNotReported() throws {
        let bytes = movie(videoTrackMetadata: [
            ("com.apple.quicktime.camera.lens_irisfnumber", "wide open"),
            ("org.smpte.rdd18.camera.isosensitivity", "-5"),
            ("org.smpte.rdd18.camera.shutterspeed_time", "1/0"),
        ])
        XCTAssertNil(try read(bytes).video?.exposure)
    }

    // MARK: - None, robustness, granularity

    // Validates: MM-053
    func testAVideoWithoutTimedExposureReportsNone() throws {
        let result = try read(movie())
        XCTAssertNotNil(result.video)
        XCTAssertNil(result.video?.exposure)
    }

    // Validates: MM-053
    func testTheCommittedSonyHLGClipReadsWithoutError() throws {
        let url = LogEncodingTests.fixturesURL.appendingPathComponent("videometa/sony_a6700.mp4")
        let result = MediaMetadataReader.read(url: url)
        XCTAssertEqual(result.outcome, .parsed)
        XCTAssertNotNil(result.video)
    }

    // Validates: MM-053
    func testMalformedTimedMetadataNeverCrashesAndReportsWhatIsSound() throws {
        let good = rtmdSample(iris: 0xE000, shutter: (1, 50), iso: 100)
        let cases: [(String, Data)] = [
            ("header longer than the sample", be16(0xFFFF) + good),
            ("set length past the sample", sonyHeader() + ul(setKind: 0x02) + Data([0x83, 0x7F, 0xFF, 0xFF])),
            ("item length past the set", sonyHeader() + klv(setKind: 0x02, items: be16(0x810B) + be16(40) + be16(100))),
            ("empty", Data()),
            ("zeros", Data(repeating: 0, count: 64)),
        ]
        for (name, sample) in cases {
            let result = try read(movie(rtmdSamples: [sample, good]))
            XCTAssertEqual(result.outcome, .parsed, name)
            XCTAssertEqual(result.video?.exposure?.isoSensitivity, 100, name)
        }
        let pastTheEnd = movie(rtmdSamples: [good], layout: SampleLayout(chunkOffsetShift: 1 << 30))
        XCTAssertNil(try read(pastTheEnd).video?.exposure)
        let emptyChunks = movie(rtmdSamples: [good], layout: SampleLayout(samplesPerChunkOverride: 0))
        XCTAssertNil(try read(emptyChunks).video?.exposure)
    }

    // Validates: MM-005
    func testTheExposureDoesNotDependOnReadGranularity() throws {
        let samples = (0..<90).map { rtmdSample(iris: 0xE000, shutter: (1, 50), iso: UInt16(100 + $0)) }
        let bytes = movie(
            rtmdSamples: samples,
            mebxKeys: [(1, "com.apple.quicktime.scene-illuminance", .reverseDNS("com.apple.quicktime.milli-lux"))],
            mebxSamples: (0..<70).map { mebxItem(key: 1, value: be32(UInt32(1000 * $0))) }
        )
        let exact = MediaMetadataReader.read(source: InMemorySource(bytes: bytes), filenameHint: "a.mp4")
        XCTAssertNotNil(exact.video?.exposure?.sceneIlluminanceLux)
        XCTAssertNotNil(exact.video?.exposure?.isoSensitivity)
        for chunkSize in [1, 3, 16, 1024] {
            let cached = CachingByteSource(wrapping: InMemorySource(bytes: bytes), chunkSize: chunkSize)
            XCTAssertEqual(
                MediaMetadataReader.read(source: cached, filenameHint: "a.mp4").video,
                exact.video,
                "chunk \(chunkSize)"
            )
        }
    }

    // MARK: - Fixtures

    enum DataType {
        case wellKnown(UInt32)
        case reverseDNS(String)
    }

    /// How a timed-metadata track's samples are laid out in `mdat`.
    struct SampleLayout {
        /// Samples per chunk, in order; the last length repeats for the remaining samples.
        var chunkLengths: [Int] = [4]
        var fixedSampleSize = true
        var largeOffsets = false
        var chunkOffsetShift: UInt64 = 0
        var samplesPerChunkOverride: UInt32?
    }

    private struct TimedTrack {
        let sampleEntry: Data
        let samples: [Data]
        let layout: SampleLayout
    }

    func read(_ bytes: Data) throws -> MediaMetadataResult {
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        try bytes.write(to: url)
        return MediaMetadataReader.read(url: url)
    }

    /// An MP4 with a video track and, when given, an `rtmd` track and a `mebx` track whose
    /// samples sit in one `mdat` before the `moov`.
    func movie(
        rtmdSamples: [Data] = [],
        layout: SampleLayout = SampleLayout(),
        mebxKeys: [(UInt32, String, DataType)] = [],
        mebxSamples: [Data] = [],
        videoTrackMetadata: [(String, String)] = []
    ) -> Data {
        var tracks: [TimedTrack] = []
        if !rtmdSamples.isEmpty {
            tracks.append(TimedTrack(sampleEntry: box("rtmd", payload: Data(repeating: 0, count: 6) + be16(1)), samples: rtmdSamples, layout: layout))
        }
        if !mebxKeys.isEmpty {
            tracks.append(TimedTrack(sampleEntry: mebxEntry(keys: mebxKeys), samples: mebxSamples, layout: SampleLayout(chunkLengths: [30], fixedSampleSize: false)))
        }
        let ftyp = box("ftyp", payload: Data("mp42".utf8) + be32(0) + Data("mp42".utf8))
        var mdatPayload = Data()
        var chunkOffsets: [[UInt64]] = []
        let mdatPayloadStart = UInt64(ftyp.count + 8)
        for track in tracks {
            var offsets: [UInt64] = []
            var index = 0
            var chunk = 0
            while index < track.samples.count {
                let length = track.layout.chunkLengths[min(chunk, track.layout.chunkLengths.count - 1)]
                offsets.append(mdatPayloadStart + UInt64(mdatPayload.count) + track.layout.chunkOffsetShift)
                for sample in track.samples[index..<min(index + length, track.samples.count)] {
                    mdatPayload += sample
                }
                index += length
                chunk += 1
            }
            chunkOffsets.append(offsets)
        }
        let mdat = box("mdat", payload: mdatPayload)
        var traks = videoTrak(metadata: videoTrackMetadata)
        for (track, offsets) in zip(tracks, chunkOffsets) {
            traks += metadataTrak(track, chunkOffsets: offsets)
        }
        return ftyp + mdat + box("moov", payload: traks)
    }

    private func videoTrak(metadata: [(String, String)]) -> Data {
        let entry = visualSampleEntry()
        let stbl = box("stbl", payload: box("stsd", payload: be32(0) + be32(1) + entry))
        let mdia = box("mdia", payload: handler("vide") + box("minf", payload: stbl))
        return box("trak", payload: mdia + (metadata.isEmpty ? Data() : trackMeta(metadata)))
    }

    /// A track-level `meta` box (handler `mdta`) holding UTF-8 `keys`/`ilst` items, as the
    /// iPhone records its lens iris on the video track.
    private func trackMeta(_ items: [(String, String)]) -> Data {
        var keys = be32(0) + be32(UInt32(items.count))
        var ilst = Data()
        for (index, (key, value)) in items.enumerated() {
            keys += be32(UInt32(8 + key.utf8.count)) + Data("mdta".utf8) + Data(key.utf8)
            let data = box("data", payload: be32(1) + be32(0) + Data(value.utf8))
            ilst += be32(UInt32(8 + data.count)) + be32(UInt32(index + 1)) + data
        }
        let hdlr = box("hdlr", payload: be32(0) + be32(0) + Data("mdta".utf8) + Data(repeating: 0, count: 13))
        return box("meta", payload: be32(0) + hdlr + box("keys", payload: keys) + box("ilst", payload: ilst))
    }

    private func metadataTrak(_ track: TimedTrack, chunkOffsets: [UInt64]) -> Data {
        let stsd = box("stsd", payload: be32(0) + be32(1) + track.sampleEntry)
        let count = UInt32(track.samples.count)
        let stts = box("stts", payload: be32(0) + be32(1) + be32(count) + be32(1001))
        var stscEntries = Data()
        var runs = 0
        var previous: UInt32?
        for (index, _) in chunkOffsets.enumerated() {
            let length = UInt32(track.layout.chunkLengths[min(index, track.layout.chunkLengths.count - 1)])
            let samplesPerChunk = track.layout.samplesPerChunkOverride ?? length
            if samplesPerChunk != previous {
                stscEntries += be32(UInt32(index + 1)) + be32(samplesPerChunk) + be32(1)
                runs += 1
                previous = samplesPerChunk
            }
        }
        let stsc = box("stsc", payload: be32(0) + be32(UInt32(runs)) + stscEntries)
        let sizes = track.samples.map { UInt32($0.count) }
        let stsz: Data = if track.layout.fixedSampleSize, Set(sizes).count == 1, let size = sizes.first {
            box("stsz", payload: be32(0) + be32(size) + be32(count))
        } else {
            box("stsz", payload: be32(0) + be32(0) + be32(count) + sizes.reduce(Data()) { $0 + be32($1) })
        }
        let offsets: Data = if track.layout.largeOffsets {
            box("co64", payload: be32(0) + be32(UInt32(chunkOffsets.count)) + chunkOffsets.reduce(Data()) { $0 + be64($1) })
        } else {
            box("stco", payload: be32(0) + be32(UInt32(chunkOffsets.count)) + chunkOffsets.reduce(Data()) { $0 + be32(UInt32(truncatingIfNeeded: $1)) })
        }
        let stbl = box("stbl", payload: stsd + stts + stsc + stsz + offsets)
        let minf = box("minf", payload: box("nmhd", payload: be32(0)) + stbl)
        return box("trak", payload: box("mdia", payload: handler("meta") + minf))
    }

    /// An `hvc1` visual sample entry: its 78-byte header and no children.
    private func visualSampleEntry() -> Data {
        var header = Data(repeating: 0, count: 6) + be16(1)
        header += Data(repeating: 0, count: 16) + be16(64) + be16(64)
        header += be32(0x0048_0000) + be32(0x0048_0000) + be32(0) + be16(1)
        header += Data(repeating: 0, count: 32) + be16(0x18) + be16(0xFFFF)
        return box("hvc1", payload: header)
    }

    private func handler(_ type: String) -> Data {
        box("hdlr", payload: be32(0) + be32(0) + Data(type.utf8) + Data(repeating: 0, count: 13))
    }

    /// A `mebx` sample entry: its `keys` box holds one box per local key ID, each with a
    /// `keyd` (namespace and key) and a `dtyp` (namespace 0 and a well-known type, or 1 and a
    /// reverse-DNS type name).
    func mebxEntry(keys: [(UInt32, String, DataType)]) -> Data {
        var keyBoxes = Data()
        for (id, key, dataType) in keys {
            let keyd = box("keyd", payload: Data("mdta".utf8) + Data(key.utf8))
            let dtyp: Data = switch dataType {
            case let .wellKnown(code): box("dtyp", payload: be32(0) + be32(code))
            case let .reverseDNS(name): box("dtyp", payload: be32(1) + Data(name.utf8))
            }
            keyBoxes += be32(UInt32(8 + keyd.count + dtyp.count)) + be32(id) + keyd + dtyp
        }
        return box("mebx", payload: Data(repeating: 0, count: 6) + be16(1) + box("keys", payload: keyBoxes))
    }

    func mebxItem(key: UInt32, value: Data) -> Data {
        be32(UInt32(8 + value.count)) + be32(key) + value
    }

    /// One `rtmd` sample: Sony's 28-byte header (when `header`), the Lens Unit set with the
    /// iris and the Camera Unit set with what is given.
    func rtmdSample(
        iris: UInt16,
        shutter: (UInt32, UInt32),
        gainCentidecibels: Int16? = nil,
        iso: UInt16,
        neutralDensity: UInt16? = nil,
        shutterAngleMinutes: UInt32? = nil,
        captureFrameRate: (UInt32, UInt32)? = nil,
        header: Bool = true
    ) -> Data {
        let lens = klv(setKind: 0x01, items: item(0x8000, be16(iris)) + item(0x8001, be16(0x1234)))
        var camera = Data()
        if let neutralDensity {
            camera += item(0x8103, be16(neutralDensity))
        }
        if let captureFrameRate {
            camera += item(0x8106, be32(captureFrameRate.0) + be32(captureFrameRate.1))
        }
        if let shutterAngleMinutes {
            camera += item(0x8108, be32(shutterAngleMinutes))
        }
        camera += item(0x8109, be32(shutter.0) + be32(shutter.1))
        if let gainCentidecibels {
            camera += item(0x810A, be16(UInt16(bitPattern: gainCentidecibels)))
        }
        camera += item(0x810B, be16(iso))
        let packets = lens + klv(setKind: 0x02, items: camera) + Data(repeating: 0, count: 40)
        return header ? sonyHeader() + packets : packets
    }

    func sonyHeader() -> Data {
        be16(28) + Data(repeating: 0xA5, count: 26)
    }

    /// An RDD 18 set: its key, a 4-byte BER long-form length and the local set.
    func klv(setKind: UInt8, items: Data) -> Data {
        let length = UInt32(items.count)
        return ul(setKind: setKind) + Data([0x83, UInt8(length >> 16), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]) + items
    }

    func ul(setKind: UInt8) -> Data {
        Data([0x06, 0x0E, 0x2B, 0x34, 0x02, 0x53, 0x01, 0x01, 0x0C, 0x02, 0x01, 0x01, setKind, 0x01, 0x00, 0x00])
    }

    func item(_ tag: UInt16, _ value: Data) -> Data {
        be16(tag) + be16(UInt16(value.count)) + value
    }

    func box(_ type: String, payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    func be16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    func be32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    func be64(_ value: UInt64) -> Data {
        be32(UInt32(value >> 32)) + be32(UInt32(value & 0xFFFF_FFFF))
    }
}

/// An in-memory `MediaByteSource` that answers every in-range read exactly.
private struct InMemorySource: MediaByteSource {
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
