import Foundation

/// How a video was exposed, as its camera recorded it: a summary of the per-frame exposure a
/// timed-metadata track records, with the clip-level camera keys filling what a frame does
/// not record.
///
/// Every value is the median over the frames read. A track of more samples than the read's
/// `exposureSampleLimit` (``defaultSampleLimit`` unless the consumer chose another) is read at
/// that many frames spread evenly through it, so a read costs the same for a long clip as for
/// a short one. The sources, and which fields each records:
///
/// - SMPTE RDD 18 acquisition metadata in an `rtmd` track (Sony XAVC): the iris from the Lens
///   Unit set, and ND, shutter, master gain and ISO from the Camera Unit set.
/// - Apple's `mebx` timed metadata: `mdta/com.apple.quicktime.scene-illuminance` (milli-lux),
///   and the SMPTE-derived QuickTime camera keys `org.smpte.rdd18.camera.isosensitivity`,
///   `org.smpte.rdd18.camera.shutterspeed_time` and
///   `com.apple.quicktime.camera.lens_irisfnumber`.
/// - The same QuickTime camera keys at track or movie level, for the whole clip.
public struct VideoExposure: Equatable, Sendable {
    /// The most timed-metadata samples a read takes from one track unless told otherwise:
    /// about one read of a few kilobytes each inside the media data.
    public static let defaultSampleLimit = 64

    /// The timed-metadata samples the summary was taken from; 0 when only clip-level keys
    /// record the exposure.
    public let samplesRead: Int
    /// The aperture as an F-number (`2.8` for ƒ/2.8). RDD 18 records a closed iris as no
    /// F-number.
    public let fNumber: Double?
    /// How long each frame was exposed, in seconds. RDD 18's shutter angle wins over its
    /// shutter time when the capture frame rate is recorded (§5.4.9).
    public let shutterSeconds: Double?
    /// The ISO exposure index.
    public let isoSensitivity: Double?
    /// The camera's master gain in decibels, 0 when no gain is applied.
    public let masterGainDecibels: Double?
    /// The built-in neutral density filter's attenuation denominator: 16 for ND16. `nil` when
    /// the camera records no filter, which ``exposureValue100`` treats as clear.
    public let neutralDensityFactor: Double?
    /// The scene's exposure value at ISO 100, computed for each frame that records the
    /// F-number, shutter and ISO: log2(N² / t) − log2(ISO / 100) + log2(ND). Lower is darker:
    /// about −1 for a night street, 15 for sunlit snow.
    public let exposureValue100: Double?
    /// The scene illuminance the camera measured, in lux.
    public let sceneIlluminanceLux: Double?

    public init(
        samplesRead: Int = 0,
        fNumber: Double? = nil,
        shutterSeconds: Double? = nil,
        isoSensitivity: Double? = nil,
        masterGainDecibels: Double? = nil,
        neutralDensityFactor: Double? = nil,
        exposureValue100: Double? = nil,
        sceneIlluminanceLux: Double? = nil
    ) {
        self.samplesRead = samplesRead
        self.fNumber = fNumber
        self.shutterSeconds = shutterSeconds
        self.isoSensitivity = isoSensitivity
        self.masterGainDecibels = masterGainDecibels
        self.neutralDensityFactor = neutralDensityFactor
        self.exposureValue100 = exposureValue100
        self.sceneIlluminanceLux = sceneIlluminanceLux
    }
}

/// One frame's exposure as a timed-metadata sample, or a clip-level key, records it. Internal
/// evidence; ``VideoExposure`` is the public summary.
struct FrameExposure: Equatable, Sendable {
    var fNumber: Double?
    var shutterSeconds: Double?
    var isoSensitivity: Double?
    var masterGainDecibels: Double?
    var neutralDensityFactor: Double?
    var sceneIlluminanceLux: Double?

    var isEmpty: Bool {
        self == FrameExposure()
    }

    /// This frame's values, with `clip`'s for any it does not record.
    func filling(from clip: FrameExposure) -> FrameExposure {
        FrameExposure(
            fNumber: fNumber ?? clip.fNumber,
            shutterSeconds: shutterSeconds ?? clip.shutterSeconds,
            isoSensitivity: isoSensitivity ?? clip.isoSensitivity,
            masterGainDecibels: masterGainDecibels ?? clip.masterGainDecibels,
            neutralDensityFactor: neutralDensityFactor ?? clip.neutralDensityFactor,
            sceneIlluminanceLux: sceneIlluminanceLux ?? clip.sceneIlluminanceLux
        )
    }

    var exposureValue100: Double? {
        guard let fNumber, let shutterSeconds, let isoSensitivity,
              fNumber > 0, shutterSeconds > 0, isoSensitivity > 0 else {
            return nil
        }
        return log2(fNumber * fNumber / shutterSeconds) - log2(isoSensitivity / 100) + log2(neutralDensityFactor ?? 1)
    }
}

/// The exposure evidence a parse gathered: every frame read from timed metadata, and the
/// clip-level camera keys.
struct RawVideoExposure: Equatable, Sendable {
    var frames: [FrameExposure] = []
    var clip = FrameExposure()

    var isEmpty: Bool {
        frames.isEmpty && clip.isEmpty
    }
}

extension VideoExposure {
    init?(_ raw: RawVideoExposure) {
        let frames = raw.frames.isEmpty ? [raw.clip] : raw.frames.map { $0.filling(from: raw.clip) }
        let summary = VideoExposure(
            samplesRead: raw.frames.count,
            fNumber: Self.median(frames.compactMap(\.fNumber)),
            shutterSeconds: Self.median(frames.compactMap(\.shutterSeconds)),
            isoSensitivity: Self.median(frames.compactMap(\.isoSensitivity)),
            masterGainDecibels: Self.median(frames.compactMap(\.masterGainDecibels)),
            neutralDensityFactor: Self.median(frames.compactMap(\.neutralDensityFactor)),
            exposureValue100: Self.median(frames.compactMap(\.exposureValue100)),
            sceneIlluminanceLux: Self.median(frames.compactMap(\.sceneIlluminanceLux))
        )
        guard summary != VideoExposure(samplesRead: summary.samplesRead) else {
            return nil
        }
        self = summary
    }

    /// The middle value, or the mean of the middle two for an even count.
    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else {
            return nil
        }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
