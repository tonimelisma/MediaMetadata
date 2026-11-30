#if canImport(AVFoundation)
import AVFoundation
import CoreMedia
import Foundation
@testable import MediaMetadata
import XCTest

/// The `mebx` shapes ``VideoExposureTests`` builds by hand, written by Apple's own
/// `AVAssetWriter`: per-frame scene illuminance in `com.apple.quicktime.milli-lux`, the
/// SMPTE-derived camera keys as UTF-8, and the iris as movie-level metadata.
final class AppleTimedExposureWriterTests: XCTestCase {
    // Validates: MM-054
    func testExposureWrittenByAVAssetWriterIsRead() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let illuminance = "mdta/com.apple.quicktime.scene-illuminance"
        let iso = "mdta/org.smpte.rdd18.camera.isosensitivity"
        let shutter = "mdta/org.smpte.rdd18.camera.shutterspeed_time"
        let specifications: [[String: String]] = [
            Self.specification(illuminance, dataType: Self.milliLux),
            Self.specification(iso, dataType: kCMMetadataBaseDataType_UTF8 as String),
            Self.specification(shutter, dataType: kCMMetadataBaseDataType_UTF8 as String),
        ]
        var description: CMFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: specifications as CFArray,
            formatDescriptionOut: &description
        )
        XCTAssertEqual(status, noErr)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        writer.add(input)
        writer.metadata = [Self.item("mdta/com.apple.quicktime.camera.lens_irisfnumber", "F1.80" as NSString, dataType: kCMMetadataBaseDataType_UTF8 as String)]
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (frame, milliLux) in [514_000, 745_539, 744_529].enumerated() {
            XCTAssertTrue(input.isReadyForMoreMediaData)
            let items = [
                Self.item(illuminance, NSNumber(value: UInt32(milliLux)), dataType: Self.milliLux),
                Self.item(iso, "800" as NSString, dataType: kCMMetadataBaseDataType_UTF8 as String),
                Self.item(shutter, "1/50" as NSString, dataType: kCMMetadataBaseDataType_UTF8 as String),
            ]
            let range = CMTimeRange(start: CMTime(value: CMTimeValue(frame), timescale: 30), duration: CMTime(value: 1, timescale: 30))
            XCTAssertTrue(adaptor.append(AVTimedMetadataGroup(items: items, timeRange: range)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, String(describing: writer.error))

        let exposure = try XCTUnwrap(MediaMetadataReader.read(url: url).video?.exposure)
        XCTAssertEqual(exposure.samplesRead, 3)
        XCTAssertEqual(try XCTUnwrap(exposure.sceneIlluminanceLux), 744.529, accuracy: 1e-9)
        XCTAssertEqual(exposure.isoSensitivity, 800)
        XCTAssertEqual(try XCTUnwrap(exposure.shutterSeconds), 0.02, accuracy: 1e-12)
        XCTAssertEqual(exposure.fNumber, 1.8)
        XCTAssertEqual(try XCTUnwrap(exposure.exposureValue100), log2(1.8 * 1.8 / 0.02) - 3, accuracy: 1e-9)
    }

    /// `kCMMetadataDataType_QuickTimeMetadataMilliLux`, which the SDK marks macOS 15 and later.
    private static let milliLux = "com.apple.quicktime.milli-lux"

    private static func specification(_ identifier: String, dataType: String) -> [String: String] {
        [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: identifier,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: dataType,
        ]
    }

    private static func item(_ identifier: String, _ value: NSCopying & NSObjectProtocol, dataType: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier(rawValue: identifier)
        item.value = value
        item.dataType = dataType
        return item
    }
}
#endif
