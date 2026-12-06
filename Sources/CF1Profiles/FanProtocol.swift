import Foundation

/// CYCplus F1 frame protocol, reverse engineered from the CYCplus app (see docs/PROTOCOL.md).
///
///     header | len | cmd | seq | data[len] | checksum (2 B, big-endian)
///
/// header: 55 A5 app → fan, AA 5A fan → app; checksum = ~(len + cmd + seq + data) & 0xFFFF.
enum FanProtocol {
    static let appHeader: [UInt8] = [0x55, 0xA5]
    static let fanHeader: [UInt8] = [0xAA, 0x5A]

    enum Command: UInt8 {
        case ack = 0xFF
        case hrRange = 0x03          // app → fan: set; fan → app: the new range (confirmation)
        case powerRange = 0x04       // app → fan: set; fan → app: the new range (confirmation)
        case sensorStatus = 0x06     // fan → app
        case sensor = 0x07           // fan → app: sensor found while searching; app → fan: pair this sensor
        case search = 0x09           // app → fan
        case pairResult = 0x0A       // fan → app
        case settings = 0x10         // fan → app on connect: settings block (see FanSettings)
    }

    static let sensorTypeHR: UInt8 = 0x02

    static func checksum<S: Sequence>(_ body: S) -> UInt16 where S.Element == UInt8 {
        ~body.reduce(UInt16(0)) { $0 &+ UInt16($1) }
    }

    static func frame(cmd: UInt8, seq: UInt8, data: [UInt8] = [], header: [UInt8] = appHeader) -> [UInt8] {
        let body = [UInt8(data.count), cmd, seq] + data
        let sum = checksum(body)
        return header + body + [UInt8(sum >> 8), UInt8(sum & 0xFF)]
    }

    static func ack(seq: UInt8) -> [UInt8] { frame(cmd: Command.ack.rawValue, seq: seq) }

    static func search(seq: UInt8) -> [UInt8] {
        frame(cmd: Command.search.rawValue, seq: seq, data: [sensorTypeHR])
    }

    /// The meaning of the leading and trailing 0x00 is unknown; they are sent exactly as the app does.
    static func pair(antID: Int, seq: UInt8) -> [UInt8] {
        frame(cmd: Command.sensor.rawValue, seq: seq, data: [0x00] + antIDBytes(antID) + [0x00])
    }

    /// Power range of the power mode: maximum, then minimum, each 2 bytes little-endian (watts).
    static func setPowerRange(min: Int, max: Int, seq: UInt8) -> [UInt8] {
        frame(cmd: Command.powerRange.rawValue, seq: seq, data: powerRangeData(min: min, max: max))
    }

    static func powerRangeData(min: Int, max: Int) -> [UInt8] {
        [UInt8(max & 0xFF), UInt8((max >> 8) & 0xFF), UInt8(min & 0xFF), UInt8((min >> 8) & 0xFF)]
    }

    /// Heart rate range of the HR mode: maximum, then minimum, 1 byte each (bpm).
    static func setHRRange(min: Int, max: Int, seq: UInt8) -> [UInt8] {
        frame(cmd: Command.hrRange.rawValue, seq: seq, data: hrRangeData(min: min, max: max))
    }

    static func hrRangeData(min: Int, max: Int) -> [UInt8] {
        [UInt8(clamping: max), UInt8(clamping: min)]
    }

    /// ANT+ device number as 3 bytes, little-endian (20-bit extended device numbers fit).
    static func antIDBytes(_ id: Int) -> [UInt8] {
        [UInt8(id & 0xFF), UInt8((id >> 8) & 0xFF), UInt8((id >> 16) & 0xFF)]
    }

    static func antID(_ bytes: ArraySlice<UInt8>) -> Int {
        let b = Array(bytes.prefix(3))
        guard b.count == 3 else { return 0 }
        return Int(b[0]) | Int(b[1]) << 8 | Int(b[2]) << 16
    }
}

/// One frame received from the fan.
struct FanFrame: Equatable {
    let cmd: UInt8
    let seq: UInt8
    let data: [UInt8]
}

/// What a fan frame means for us.
enum FanMessage: Equatable {
    /// HR sensor state: the paired ANT+ ID and whether it is connected right now.
    case hrStatus(antID: Int, connected: Bool)
    /// HR strap heard while searching.
    case hrFound(antID: Int, rssi: Int)
    case hrPairResult(accepted: Bool)
    case settings(FanSettings)
    /// The fan confirms a new power range (W).
    case powerRange(min: Int, max: Int)
    /// The fan confirms a new heart rate range (bpm).
    case hrRange(min: Int, max: Int)
    case ack(seq: UInt8)
    case other(cmd: UInt8)

    init(_ f: FanFrame) {
        let d = f.data
        let hr = FanProtocol.sensorTypeHR
        switch FanProtocol.Command(rawValue: f.cmd) {
        case .sensorStatus where d.count >= 6 && d[0] == hr:
            self = .hrStatus(antID: FanProtocol.antID(d[3...]), connected: d[2] == 1)
        case .sensor where d.count >= 6 && d[0] == hr:
            self = .hrFound(antID: FanProtocol.antID(d[2...]), rssi: Int(Int8(bitPattern: d[5])))
        case .pairResult where d.count >= 2 && d[0] == hr:
            self = .hrPairResult(accepted: d[1] == 1)
        case .settings where d.count >= 13:
            self = .settings(FanSettings(raw: d))
        case .powerRange where d.count == 4:
            self = .powerRange(min: Int(d[2]) | Int(d[3]) << 8, max: Int(d[0]) | Int(d[1]) << 8)
        case .hrRange where d.count == 2:
            self = .hrRange(min: Int(d[1]), max: Int(d[0]))
        case .ack:
            self = .ack(seq: f.seq)
        default:
            self = .other(cmd: f.cmd)
        }
    }
}

/// Settings block the fan sends on connect (cmd 0x10). Bytes 7–12 have the same layout as the
/// HR range (0x03) and power range (0x04) commands; the rest is unknown (see docs/PROTOCOL.md).
struct FanSettings: Equatable {
    let raw: [UInt8]

    var hrMax: Int { Int(raw[7]) }
    var hrMin: Int { Int(raw[8]) }
    var powerMax: Int { Int(raw[9]) | Int(raw[10]) << 8 }
    var powerMin: Int { Int(raw[11]) | Int(raw[12]) << 8 }

    var hex: String { raw.map { String(format: "%02X", $0) }.joined(separator: " ") }
}

/// Assembles fan frames from notifications; copes with frames that are split or glued together
/// and resynchronizes on a bad checksum.
struct FrameParser {
    private var buffer: [UInt8] = []
    private let header: [UInt8]

    /// Parses fan frames by default; tests use `FanProtocol.appHeader` to read what the app sent.
    init(header: [UInt8] = FanProtocol.fanHeader) {
        self.header = header
    }

    mutating func feed(_ chunk: [UInt8]) -> [FanFrame] {
        buffer += chunk
        var frames: [FanFrame] = []
        while true {
            guard let start = Self.find(header, in: buffer) else {
                buffer = buffer.last == header[0] ? [header[0]] : []
                return frames
            }
            buffer.removeFirst(start)
            guard buffer.count >= 3 else { return frames }
            let len = Int(buffer[2])
            let total = 7 + len
            guard buffer.count >= total else { return frames }
            let body = buffer[2..<(5 + len)]
            let sum = UInt16(buffer[total - 2]) << 8 | UInt16(buffer[total - 1])
            if sum != FanProtocol.checksum(body) {
                buffer.removeFirst(1)
                continue
            }
            frames.append(FanFrame(cmd: buffer[3], seq: buffer[4], data: Array(buffer[5..<(5 + len)])))
            buffer.removeFirst(total)
        }
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && hay[i + 1] == needle[1] {
            return i
        }
        return nil
    }
}
