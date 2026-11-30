import Foundation

/// SMPTE RDD 18 acquisition metadata, as Sony XAVC records it per frame in an `rtmd` track.
///
/// RDD 18 (2012) §4 defines three KLV sets coded per SMPTE ST 336: a 16-byte set key
/// `06.0E.2B.34.02.53.01.vv.0C.02.01.01.kk.01.00.00` (kk 01h Lens Unit, 02h Camera Unit, 7Fh
/// User Defined), a BER length, then a local set of 2-byte tags with 2-byte lengths. Tags are
/// unique only within their set, so each is read only from the set that defines it.
///
/// A sample is not only KLV: Sony's begin with a header whose first two bytes give its
/// length (28 in an ILCE-6700's), which RDD 18 does not define. A sample that starts with
/// the key is read from its start.
enum AcquisitionMetadata {
    private static let keyPrefix: [UInt8] = [0x06, 0x0E, 0x2B, 0x34]
    private static let lensUnitSet: UInt8 = 0x01
    private static let cameraUnitSet: UInt8 = 0x02

    /// The frame's exposure, or nil when the sample holds no Lens or Camera Unit set this
    /// decoder can read. Packets are read in order until one does not fit the sample.
    static func frameExposure(inSample data: Data) -> FrameExposure? {
        let bytes = [UInt8](data)
        guard let start = firstKeyOffset(bytes) else {
            return nil
        }
        var lens: [UInt16: ArraySlice<UInt8>] = [:]
        var camera: [UInt16: ArraySlice<UInt8>] = [:]
        var cursor = start
        while cursor + 17 <= bytes.count, bytes[cursor..<(cursor + 4)].elementsEqual(keyPrefix) {
            guard let (length, lengthSize) = berLength(bytes, at: cursor + 16) else {
                break
            }
            let valueStart = cursor + 16 + lengthSize
            guard valueStart <= bytes.count, length <= bytes.count - valueStart else {
                break
            }
            let value = bytes[valueStart..<(valueStart + length)]
            switch setKind(bytes[cursor..<(cursor + 16)]) {
            case lensUnitSet:
                lens = localSetItems(value)
            case cameraUnitSet:
                camera = localSetItems(value)
            default:
                break
            }
            cursor = valueStart + length
        }
        let frame = FrameExposure(
            fNumber: lens[0x8000].flatMap(unsigned).flatMap(fNumber(irisValue:)),
            shutterSeconds: shutterSeconds(camera),
            isoSensitivity: camera[0x810B].flatMap(unsigned).flatMap { $0 > 0 ? Double($0) : nil },
            masterGainDecibels: camera[0x810A].flatMap(signed16).map { Double($0) / 100 },
            neutralDensityFactor: camera[0x8103].flatMap(unsigned).flatMap { $0 > 0 ? Double($0) : nil }
        )
        return frame.isEmpty ? nil : frame
    }

    /// RDD 18 §5.3.1: value = 10000h × (1 − log2(F) / 8), so F = 2^(8 × (1 − value / 10000h)).
    /// 0000h–6000h is a closed iris, which has no F-number.
    static func fNumber(irisValue: UInt64) -> Double? {
        guard irisValue > 0x6000, irisValue <= 0xFFFF else {
            return nil
        }
        return pow(2, 8 * (1 - Double(irisValue) / 0x10000))
    }

    /// The shutter angle (§5.4.9, minutes of a 21600-minute frame period) at the capture frame
    /// rate (§5.3, 8106h) when both are recorded, which RDD 18 gives priority; else the
    /// shutter time (§5.4.10).
    private static func shutterSeconds(_ camera: [UInt16: ArraySlice<UInt8>]) -> Double? {
        if let angle = camera[0x8108].flatMap(unsigned), angle > 0,
           let frameRate = camera[0x8106].flatMap(rational) {
            return Double(angle) / 21600 / frameRate
        }
        return camera[0x8109].flatMap(rational)
    }

    private static func firstKeyOffset(_ bytes: [UInt8]) -> Int? {
        if bytes.starts(with: keyPrefix) {
            return 0
        }
        guard bytes.count >= 2 else {
            return nil
        }
        let headerLength = Int(bytes[0]) << 8 | Int(bytes[1])
        guard headerLength >= 2, headerLength <= bytes.count - 4,
              bytes[headerLength..<(headerLength + 4)].elementsEqual(keyPrefix) else {
            return nil
        }
        return headerLength
    }

    /// The set kind (byte 13) of an Acquisition Metadata set key, or nil for any other key.
    /// The version bytes (7 and 8) are not compared.
    private static func setKind(_ key: ArraySlice<UInt8>) -> UInt8? {
        let key = Array(key)
        guard key[4] == 0x02, key[5] == 0x53,
              key[8] == 0x0C, key[9] == 0x02, key[10] == 0x01, key[11] == 0x01 else {
            return nil
        }
        return key[12]
    }

    /// A BER length (SMPTE ST 336): short form below 80h, else 80h + the count of length bytes.
    private static func berLength(_ bytes: [UInt8], at offset: Int) -> (Int, Int)? {
        guard offset < bytes.count else {
            return nil
        }
        let first = bytes[offset]
        guard first & 0x80 != 0 else {
            return (Int(first), 1)
        }
        let count = Int(first & 0x7F)
        guard count >= 1, count <= 4, offset + 1 + count <= bytes.count else {
            return nil
        }
        let length = bytes[(offset + 1)...(offset + count)].reduce(0) { $0 << 8 | Int($1) }
        return (length, 1 + count)
    }

    /// A local set's items by tag; an item whose length runs past the set ends it.
    private static func localSetItems(_ set: ArraySlice<UInt8>) -> [UInt16: ArraySlice<UInt8>] {
        var items: [UInt16: ArraySlice<UInt8>] = [:]
        var cursor = set.startIndex
        while cursor + 4 <= set.endIndex {
            let tag = UInt16(set[cursor]) << 8 | UInt16(set[cursor + 1])
            let length = Int(set[cursor + 2]) << 8 | Int(set[cursor + 3])
            let valueStart = cursor + 4
            guard length <= set.endIndex - valueStart else {
                break
            }
            items[tag] = set[valueStart..<(valueStart + length)]
            cursor = valueStart + length
        }
        return items
    }

    private static func unsigned(_ value: ArraySlice<UInt8>) -> UInt64? {
        guard (1...8).contains(value.count) else {
            return nil
        }
        return value.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func signed16(_ value: ArraySlice<UInt8>) -> Int16? {
        guard value.count == 2 else {
            return nil
        }
        return Int16(bitPattern: UInt16(value[value.startIndex]) << 8 | UInt16(value[value.startIndex + 1]))
    }

    /// A rational of two 32-bit signed integers, numerator first; both must be positive.
    private static func rational(_ value: ArraySlice<UInt8>) -> Double? {
        guard value.count == 8,
              let numerator = unsigned(value.prefix(4)).map({ Int32(bitPattern: UInt32($0)) }),
              let denominator = unsigned(value.suffix(4)).map({ Int32(bitPattern: UInt32($0)) }),
              numerator > 0, denominator > 0 else {
            return nil
        }
        return Double(numerator) / Double(denominator)
    }
}

/// Apple's exposure keys: the per-frame scene illuminance iPhone HDR clips write in a `mebx`
/// timed-metadata track, and the SMPTE-derived QuickTime camera keys (macOS 27.2 SDK,
/// `AVMetadataIdentifiers.h`), which a file may write per frame in `mebx` or for the clip in
/// a `keys`/`ilst` item list.
enum QuickTimeExposureKey: Equatable, Sendable {
    case sceneIlluminance
    case isoSensitivity
    case shutterSpeedTime
    case lensIrisFNumber

    /// `kCMMetadataDataType_QuickTimeMetadataMilliLux`: thousandths of a lux, a UInt32.
    static let milliLuxDataType = "com.apple.quicktime.milli-lux"
    /// The well-known `mebx` data type for UTF-8 text (QuickTime File Format, Table 3-6).
    static let utf8WellKnownType: UInt32 = 1

    init?(key: String) {
        switch key {
        case "com.apple.quicktime.scene-illuminance": self = .sceneIlluminance
        case "org.smpte.rdd18.camera.isosensitivity": self = .isoSensitivity
        case "org.smpte.rdd18.camera.shutterspeed_time": self = .shutterSpeedTime
        case "com.apple.quicktime.camera.lens_irisfnumber": self = .lensIrisFNumber
        default: return nil
        }
    }

    static let keys: Set<String> = [
        "com.apple.quicktime.scene-illuminance",
        "org.smpte.rdd18.camera.isosensitivity",
        "org.smpte.rdd18.camera.shutterspeed_time",
        "com.apple.quicktime.camera.lens_irisfnumber",
    ]

    /// Whether a `mebx` value of this data type carries this key's unit. Scene illuminance
    /// needs the milli-lux type, since a plain integer does not say its unit; the camera keys
    /// are UTF-8.
    func accepts(_ dataType: MebxDataType?) -> Bool {
        switch (self, dataType) {
        case (.sceneIlluminance, .reverseDNS(Self.milliLuxDataType)):
            true
        case (.sceneIlluminance, _):
            false
        case (_, .wellKnown(Self.utf8WellKnownType)), (_, nil):
            true
        case (_, _):
            false
        }
    }

    /// Sets this key's value from a `mebx` item's bytes.
    func apply(mebxValue value: Data, to frame: inout FrameExposure) {
        switch self {
        case .sceneIlluminance:
            guard value.count == 4 else {
                return
            }
            let milliLux = value.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            frame.sceneIlluminanceLux = Double(milliLux) / 1000
        case .isoSensitivity, .shutterSpeedTime, .lensIrisFNumber:
            if let text = String(data: value, encoding: .utf8) {
                apply(text: text, to: &frame)
            }
        }
    }

    /// Sets this key's value from its text: `"800"`; `"1/50"` or `"0.02"` seconds;
    /// `"F2.8"`, `"f/2.8"` or `"2.8"`. Text that is not a positive number is not a value.
    func apply(text: String, to frame: inout FrameExposure) {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
        switch self {
        case .sceneIlluminance:
            break
        case .isoSensitivity:
            frame.isoSensitivity = Self.positiveNumber(trimmed)
        case .shutterSpeedTime:
            let seconds = trimmed.hasSuffix("s") ? String(trimmed.dropLast()) : trimmed
            frame.shutterSeconds = Self.positiveFraction(seconds)
        case .lensIrisFNumber:
            var number = Substring(trimmed)
            if number.first == "F" || number.first == "f" {
                number = number.dropFirst()
            }
            if number.first == "/" {
                number = number.dropFirst()
            }
            frame.fNumber = Self.positiveNumber(String(number))
        }
    }

    private static func positiveNumber(_ text: String) -> Double? {
        guard let value = Double(text), value.isFinite, value > 0 else {
            return nil
        }
        return value
    }

    private static func positiveFraction(_ text: String) -> Double? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            return positiveNumber(text)
        case 2:
            guard let numerator = positiveNumber(String(parts[0])),
                  let denominator = positiveNumber(String(parts[1])) else {
                return nil
            }
            return numerator / denominator
        default:
            return nil
        }
    }
}

/// A `mebx` key's data type, from its `dtyp` box: a well-known type code (namespace 0) or a
/// reverse-DNS type name (namespace 1).
enum MebxDataType: Equatable, Sendable {
    case wellKnown(UInt32)
    case reverseDNS(String)
}
