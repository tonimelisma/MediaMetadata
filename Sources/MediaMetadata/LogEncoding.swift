import Foundation

/// A camera log encoding a video file records: the log curve its pixels are encoded with and,
/// when the file names it, the colour gamut.
///
/// A log clip plays flat and grey until it is converted, and only the camera's own metadata
/// says which curve it is: the codec's colour tags cannot (H.264, HEVC and QuickTime `colr`
/// define no log transfer characteristics). This is that metadata, as the file records it.
/// What to do with it — which conversion, and what to assume when the gamut is missing —
/// is the consumer's.
public struct LogEncoding: Equatable, Hashable, Sendable {
    /// The log curve.
    public let curve: LogCurve
    /// The gamut the file records beside the curve; nil when it records none.
    public let gamut: LogGamut?

    public init(curve: LogCurve, gamut: LogGamut?) {
        self.curve = curve
        self.gamut = gamut
    }
}

/// A camera maker's published log curve.
///
/// The set is every log curve whose maker publishes its formula, whether or not any camera
/// records it in a way this library reads, so a consumer can name a clip's curve itself (a
/// clip whose metadata is missing) with the same type the reader reports. A maker's named
/// variant that only changes the gamut is that curve with another ``LogGamut``: Apple Log 2
/// is ``appleLog`` with ``LogGamut/appleWideGamut``, Fujifilm F-Log2 C is ``fLog2`` with
/// ``LogGamut/fGamutC``. DJI publishes no formula for D-Log M, so it is not here.
public enum LogCurve: String, CaseIterable, Hashable, Sendable {
    /// Sony S-Log2.
    case sLog2
    /// Sony S-Log3.
    case sLog3
    /// Canon Log (the first, "C-Log").
    case canonLog
    /// Canon Log 2.
    case canonLog2
    /// Canon Log 3.
    case canonLog3
    /// Panasonic V-Log.
    case vLog
    /// Fujifilm F-Log.
    case fLog
    /// Fujifilm F-Log2.
    case fLog2
    /// Nikon N-Log.
    case nLog
    /// DJI D-Log.
    case dLog
    /// Apple Log, the curve of Apple Log and of Apple Log 2 (which pairs it with Apple Wide
    /// Gamut).
    case appleLog

    /// A stable string for storing the curve, round-trippable through ``init(identifier:)``.
    public var identifier: String {
        rawValue
    }

    /// Rebuilds a curve from ``identifier``, or returns nil for a string it never produces.
    public init?(identifier: String) {
        self.init(rawValue: identifier)
    }
}

/// A colour gamut a camera records log footage in.
public enum LogGamut: String, CaseIterable, Hashable, Sendable {
    /// Sony S-Gamut.
    case sGamut
    /// Sony S-Gamut3.
    case sGamut3
    /// Sony S-Gamut3.Cine.
    case sGamut3Cine
    /// Canon Cinema Gamut.
    case cinemaGamut
    /// ITU-R BT.709 primaries.
    case rec709
    /// ITU-R BT.2020 primaries.
    case rec2020
    /// Panasonic V-Gamut.
    case vGamut
    /// Fujifilm F-Gamut.
    case fGamut
    /// Fujifilm F-Gamut C.
    case fGamutC
    /// DJI D-Gamut.
    case dGamut
    /// Apple Wide Gamut, Apple Log 2's gamut.
    case appleWideGamut

    /// A stable string for storing the gamut, round-trippable through ``init(identifier:)``.
    public var identifier: String {
        rawValue
    }

    /// Rebuilds a gamut from ``identifier``, or returns nil for a string it never produces.
    public init?(identifier: String) {
        self.init(rawValue: identifier)
    }
}

extension LogEncoding {
    /// The encoding a QuickTime `logs` box names: Core Media's `LogTransferFunction`, a
    /// reverse-DNS identifier that names the gamut and the curve together.
    init?(quickTimeLogTransferFunction identifier: String) {
        switch identifier {
        case "com.apple.rec2020.apple-log":
            self.init(curve: .appleLog, gamut: .rec2020)
        case "com.apple.apple-wide-gamut.apple-log":
            self.init(curve: .appleLog, gamut: .appleWideGamut)
        default:
            return nil
        }
    }

    /// The encoding Sony's XAVC non-real-time XML names, from `CaptureGammaEquation` and
    /// `CaptureColorPrimaries` (Sony firmware's vocabulary: `s-log2`, `s-log3`, `s-log3-cine`;
    /// `s-gamut`, `s-gamut3`, `s-gamut3-cine`, `rec709`, `rec2020`). Matched without regard to
    /// case or to `.` for `-`. `s-log3-cine` is S-Log3 with S-Gamut3.Cine, which a primaries
    /// item may still name otherwise. Every other gamma — HLG, `hlg-slog3ootf` (HLG with
    /// S-Log3's look), the standard and Cine gammas, S-Log (the first) — is not a log
    /// encoding this library names.
    init?(sonyGammaEquation gamma: String, colorPrimaries: String?) {
        func normalized(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: ".", with: "-")
        }
        let curve: LogCurve
        var gamut: LogGamut?
        switch normalized(gamma) {
        case "s-log2":
            curve = .sLog2
        case "s-log3":
            curve = .sLog3
        case "s-log3-cine":
            curve = .sLog3
            gamut = .sGamut3Cine
        default:
            return nil
        }
        if let colorPrimaries {
            switch normalized(colorPrimaries) {
            case "s-gamut": gamut = .sGamut
            case "s-gamut3": gamut = .sGamut3
            case "s-gamut3-cine": gamut = .sGamut3Cine
            case "rec709": gamut = .rec709
            case "rec2020": gamut = .rec2020
            default: break
            }
        }
        self.init(curve: curve, gamut: gamut)
    }
}
