// Logic tests: frame encoding against bytes captured from the CYCplus app, and fan sessions
// against a simulated fan. Bluetooth is never touched. Run with: ./scripts/test.sh
import Foundation

// MARK: - Mini framework

var failures = 0
var checks = 0
var currentTest = ""

func check(_ cond: @autoclosure () -> Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond() {
        failures += 1
        print("  ✗ [\(currentTest)] \(msg) (line \(line))")
    }
}

func test(_ name: String, _ body: () -> Void) {
    currentTest = name
    let before = failures
    body()
    print(failures == before ? "✓ \(name)" : "✗ \(name)")
}

func hex(_ s: String) -> [UInt8] {
    let clean = s.replacingOccurrences(of: " ", with: "")
    return stride(from: 0, to: clean.count, by: 2).map {
        let start = clean.index(clean.startIndex, offsetBy: $0)
        return UInt8(clean[start..<clean.index(start, offsetBy: 2)], radix: 16)!
    }
}

// MARK: - Simulator

final class FakeScheduler: Scheduler {
    final class Item: Cancellable {
        let time: TimeInterval
        let block: () -> Void
        var cancelled = false
        init(time: TimeInterval, block: @escaping () -> Void) { self.time = time; self.block = block }
        func cancel() { cancelled = true }
    }

    private(set) var now: TimeInterval = 0
    private var items: [Item] = []

    func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) -> Cancellable {
        let item = Item(time: now + seconds, block: block)
        items.append(item)
        return item
    }

    /// Runs everything due within `seconds`, in time order (including items scheduled meanwhile).
    func advance(_ seconds: TimeInterval) {
        let end = now + seconds
        while let next = items.filter({ !$0.cancelled && $0.time <= end }).min(by: { $0.time < $1.time }) {
            items.removeAll { $0 === next }
            now = next.time
            next.block()
        }
        now = end
    }
}

/// Behaves like the fan in packets/cycplus-hr-switching.pklg. Replies arrive 0.1 s after a write.
final class FakeFan: FanTransport {
    var onEvent: ((TransportEvent) -> Void)?
    let scheduler: FakeScheduler
    var reachable = true
    var pairedID: Int?
    /// Straps that are transmitting: ANT+ ID → RSSI.
    var transmitting: [Int: Int] = [:]
    var settings = hex("C8 77 64 04 14 64 00 A5 87 72 01 C8 00 14 28 3C 50 64")   // HR 135–165, 200–370 W
    var fanSettings: FanSettings { FanSettings(raw: settings) }
    var rejectPairing = false
    var ignoreRanges = false
    var sendSettings = true
    /// Overrides the "connected" flag of the status sent on connect (e.g. a strap that just dropped out).
    var connectedOnConnect: Bool?

    private(set) var written: [FanFrame] = []
    private(set) var rawWritten: [[UInt8]] = []
    private(set) var connects = 0
    private(set) var disconnects = 0
    private var parser = FrameParser(header: FanProtocol.appHeader)
    private var seq: UInt8 = 0
    private var connected = false

    init(scheduler: FakeScheduler) { self.scheduler = scheduler }

    var commands: [FanFrame] { written.filter { $0.cmd != FanProtocol.Command.ack.rawValue } }
    var acks: [UInt8] { written.filter { $0.cmd == FanProtocol.Command.ack.rawValue }.map(\.seq) }

    func connect() {
        connects += 1
        guard reachable else { return }      // like CoreBluetooth: nothing happens, the session times out
        connected = true
        later(0.5) { self.onEvent?(.ready(name: "F1_E2C6")) }
        if sendSettings { send(cmd: 0x10, data: settings, after: 0.8) }
        if let id = pairedID { sendStatus(id, connected: connectedOnConnect, after: 0.9) }
    }

    func write(_ bytes: [UInt8]) {
        rawWritten.append(bytes)
        for frame in parser.feed(bytes) {
            written.append(frame)
            guard frame.cmd != FanProtocol.Command.ack.rawValue else { continue }
            send(cmd: 0xFF, seq: frame.seq, data: [], after: 0.1)
            switch frame.cmd {
            case FanProtocol.Command.search.rawValue:
                if let id = pairedID { sendStatus(id, connected: false, after: 0.2) }
                var t = 1.0
                for (id, rssi) in transmitting.sorted(by: { $0.key < $1.key }) {
                    send(cmd: 0x07, data: [0x02, 0x00] + FanProtocol.antIDBytes(id) + [UInt8(bitPattern: Int8(rssi))], after: t)
                    t += 1
                }
            case FanProtocol.Command.powerRange.rawValue where !ignoreRanges && frame.data.count == 4:
                settings.replaceSubrange(9...12, with: frame.data)
                send(cmd: 0x04, data: frame.data, after: 0.3)
            case FanProtocol.Command.hrRange.rawValue where !ignoreRanges && frame.data.count == 2:
                settings.replaceSubrange(7...8, with: frame.data)
                send(cmd: 0x03, data: frame.data, after: 0.3)
            case FanProtocol.Command.sensor.rawValue:
                let id = FanProtocol.antID(frame.data[1...])
                // The real fan rejects a strap it does not hear (measured 6 Dec 2026).
                let rejected = rejectPairing || transmitting[id] == nil
                send(cmd: 0x0A, data: [0x02, rejected ? 0x00 : 0x01], after: 0.3)
                guard !rejected else { break }
                pairedID = id
                sendStatus(id, connected: false, after: 0.5)
                if transmitting[id] != nil { sendStatus(id, connected: true, after: 3) }
            default:
                break
            }
        }
    }

    func disconnect() {
        disconnects += 1
        connected = false
    }

    private func sendStatus(_ id: Int, connected: Bool? = nil, after: TimeInterval) {
        let isOn = connected ?? (transmitting[id] != nil)
        send(cmd: 0x06, data: [0x02, 0x00, isOn ? 1 : 0] + FanProtocol.antIDBytes(id), after: after)
    }

    private func send(cmd: UInt8, seq fixedSeq: UInt8? = nil, data: [UInt8], after: TimeInterval) {
        let s: UInt8
        if let fixedSeq { s = fixedSeq } else { seq += 1; s = seq }
        let frame = FanProtocol.frame(cmd: cmd, seq: s, data: data, header: FanProtocol.fanHeader)
        later(after) { self.onEvent?(.data(frame)) }
    }

    private func later(_ t: TimeInterval, _ block: @escaping () -> Void) {
        _ = scheduler.after(t) { [weak self] in
            guard let self, self.connected else { return }
            block()
        }
    }
}

let lukasz = Profile(name: "Łukasz", antID: 204518, powerMin: 200, powerMax: 370, hrMin: 135, hrMax: 165)
let zona = Profile(name: "Żona", antID: 227435, powerMin: 100, powerMax: 200, hrMin: 120, hrMax: 160)
let profiles = [lukasz, zona]

/// Runs one session to the end and returns its result.
func runSession(_ fan: FakeFan, _ scheduler: FakeScheduler, mode: SessionMode,
                profiles: [Profile] = profiles) -> SessionResult? {
    var result: SessionResult?
    let session = FanSession(transport: fan, profiles: profiles, mode: mode, scheduler: scheduler)
    session.onFinish = { result = $0 }
    session.start()
    scheduler.advance(120)
    return result
}

func setup(paired: Int? = lukasz.antID, transmitting: [Int: Int] = [:]) -> (FakeFan, FakeScheduler) {
    let scheduler = FakeScheduler()
    let fan = FakeFan(scheduler: scheduler)
    fan.pairedID = paired
    fan.transmitting = transmitting
    return (fan, scheduler)
}

// MARK: - Protocol

test("frames match the bytes the CYCplus app sent") {
    check(FanProtocol.search(seq: 1) == hex("55 a5 01 09 01 02 ff f2"), "search seq 1")
    check(FanProtocol.search(seq: 3) == hex("55 a5 01 09 03 02 ff f0"), "search seq 3")
    check(FanProtocol.pair(antID: 227435, seq: 2) == hex("55 a5 05 07 02 00 6b 78 03 00 ff 0b"), "pair wife's strap")
    check(FanProtocol.pair(antID: 204518, seq: 4) == hex("55 a5 05 07 04 00 e6 1e 03 00 fe e8"), "pair Łukasz's strap")
    for (seq, tail) in [(1, "fe ff"), (5, "fe fb"), (0x12, "fe ee")] {
        check(FanProtocol.ack(seq: UInt8(seq)) == hex("55 a5 00 ff") + [UInt8(seq)] + hex(tail), "ack \(seq)")
    }
}

test("range commands match the bytes the CYCplus app sent") {
    // packets/cycplus-ranges.pklg
    check(FanProtocol.setPowerRange(min: 100, max: 370, seq: 1) == hex("55 a5 04 04 01 72 01 64 00 ff 1f"), "power 100–370")
    check(FanProtocol.setPowerRange(min: 100, max: 200, seq: 2) == hex("55 a5 04 04 02 c8 00 64 00 fe c9"), "power 100–200")
    check(FanProtocol.setPowerRange(min: 200, max: 200, seq: 3) == hex("55 a5 04 04 03 c8 00 c8 00 fe 64"), "power 200–200")
    check(FanProtocol.setPowerRange(min: 200, max: 370, seq: 4) == hex("55 a5 04 04 04 72 01 c8 00 fe b8"), "power 200–370")
    check(FanProtocol.setHRRange(min: 140, max: 165, seq: 5) == hex("55 a5 02 03 05 a5 8c fe c4"), "HR 140–165")
    check(FanProtocol.setHRRange(min: 140, max: 170, seq: 6) == hex("55 a5 02 03 06 aa 8c fe be"), "HR 140–170")
    check(FanProtocol.setHRRange(min: 135, max: 170, seq: 7) == hex("55 a5 02 03 07 aa 87 fe c2"), "HR 135–170")
    check(FanProtocol.setHRRange(min: 135, max: 140, seq: 8) == hex("55 a5 02 03 08 8c 87 fe df"), "HR 135–140")
    var parser = FrameParser()
    let echoes = parser.feed(hex("aa 5a 04 04 06 72 01 64 00 ff 1a") + hex("aa 5a 02 03 0a a5 8c fe bf")).map(FanMessage.init)
    check(echoes == [.powerRange(min: 100, max: 370), .hrRange(min: 140, max: 165)], "fan echoes: \(echoes)")
}

test("fan frames from the capture are decoded") {
    var parser = FrameParser()
    let stream = hex("aa 5a 12 10 01 c8 77 64 04 14 64 00 a5 87 72 01 c8 00 14 28 3c 50 64 fa 2a")
        + hex("aa 5a 06 06 04 02 00 00 e6 1e 03 fe e6")
        + hex("aa 5a 06 07 09 02 00 6b 78 03 d3 fe 2e")
        + hex("aa 5a 02 0a 10 02 01 ff e0")
        + hex("aa 5a 06 06 12 02 00 01 e6 1e 03 fe d7")
        + hex("aa 5a 00 ff 04 fe fc")
        + hex("aa 5a 08 06 03 00 01 00 42 30 43 33 00 ff 05")
    // Split at awkward places, as BLE notifications may be.
    var frames: [FanFrame] = []
    for chunk in stride(from: 0, to: stream.count, by: 7) {
        frames += parser.feed(Array(stream[chunk..<min(chunk + 7, stream.count)]))
    }
    let messages = frames.map(FanMessage.init)
    check(messages.count == 7, "7 frames, got \(messages.count)")
    if case .settings(let s)? = messages.first {
        check(s.powerMin == 200 && s.powerMax == 370, "power range 200–370, got \(s.powerMin)–\(s.powerMax)")
        check(s.hrMin == 135 && s.hrMax == 165, "HR range 135–165, got \(s.hrMin)–\(s.hrMax)")
    } else { check(false, "settings frame") }
    check(messages.dropFirst().first == .hrStatus(antID: 204518, connected: false), "status: Łukasz not connected")
    check(messages.dropFirst(2).first == .hrFound(antID: 227435, rssi: -45), "found wife's strap at -45 dBm")
    check(messages.dropFirst(3).first == .hrPairResult(accepted: true), "pair accepted")
    check(messages.dropFirst(4).first == .hrStatus(antID: 204518, connected: true), "status: Łukasz connected")
    check(messages.dropFirst(5).first == .ack(seq: 4), "ack 4")
    check(messages.last == .other(cmd: 0x06), "status of a non-HR sensor is ignored")
}

test("parser resynchronizes after garbage and a corrupted frame") {
    var parser = FrameParser()
    let good = hex("aa 5a 02 0a 10 02 01 ff e0")
    var bad = good
    bad[6] ^= 0xFF
    let frames = parser.feed(hex("00 aa 13") + bad + good)
    check(frames == [FanFrame(cmd: 0x0A, seq: 0x10, data: [0x02, 0x01])], "only the good frame: \(frames)")
}

test("profile validation") {
    check(lukasz.validationErrors.isEmpty, "valid profile")
    check(!Profile(name: " ", antID: 1, powerMin: 1, powerMax: 2).validationErrors.isEmpty, "empty name")
    check(!Profile(name: "x", antID: 0, powerMin: 1, powerMax: 2).validationErrors.isEmpty, "ANT+ ID 0")
    check(!Profile(name: "x", antID: 1, powerMin: 300, powerMax: 200).validationErrors.isEmpty, "min > max")
    check(!Profile(name: "x", antID: 1, powerMin: 1, powerMax: 2, hrMin: 170, hrMax: 150).validationErrors.isEmpty, "HR min > max")
    check(!Profile(name: "x", antID: 1, powerMin: 1, powerMax: 2, hrMin: 10, hrMax: 150).validationErrors.isEmpty, "HR below 30")
}

test("profiles saved before the HR range existed still load") {
    let old = #"[{"id":"6F1B8B54-3C1E-4C4B-9E25-0B6C1E2A1F00","name":"Żona","antID":227435,"powerMin":100,"powerMax":200}]"#
    let list = try? JSONDecoder().decode([Profile].self, from: Data(old.utf8))
    check(list?.first?.antID == 227435 && list?.first?.powerMax == 200, "old fields kept")
    check(list?.first?.hrMin == Profile.defaultHR.min && list?.first?.hrMax == Profile.defaultHR.max, "default HR range")
    check(list?.first?.icon == nil, "no icon")
}

test("profile icon is saved, and an unknown one is dropped") {
    var p = zona
    p.icon = "heart.fill"
    let data = try! JSONEncoder().encode(p)
    check((try? JSONDecoder().decode(Profile.self, from: data))?.icon == "heart.fill", "round trip")
    let odd = #"{"id":"6F1B8B54-3C1E-4C4B-9E25-0B6C1E2A1F00","name":"A","antID":1,"powerMin":1,"powerMax":2,"icon":"trash"}"#
    check((try? JSONDecoder().decode(Profile.self, from: Data(odd.utf8)))?.icon == nil, "not one of the offered icons")
}

test("profiles are saved and loaded") {
    let defaults = UserDefaults(suiteName: "CF1ProfilesTests")!
    defaults.removePersistentDomain(forName: "CF1ProfilesTests")
    let store = ProfileStore(defaults: defaults)
    check(store.profiles.isEmpty, "empty at start")
    store.profiles = profiles
    check(ProfileStore(defaults: defaults).profiles == profiles, "round trip")
    check(store.profile(antID: 227435)?.name == "Żona", "lookup by ANT+ ID")
    defaults.removePersistentDomain(forName: "CF1ProfilesTests")
}

// MARK: - Sessions

test("auto: paired strap is transmitting → nothing changes") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -55])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged, "unchanged, got \(String(describing: r?.outcome))")
    check(r?.profile == lukasz, "profile Łukasz")
    check(r?.power == .alreadySet && r?.hr == .alreadySet, "power 200–370 and HR 135–165 already set")
    check(fan.commands.isEmpty, "no commands sent: \(fan.commands)")
    check(fan.acks == [1, 2], "acked both fan frames: \(fan.acks)")
    check(fan.disconnects == 1, "disconnected")
}

test("auto: wife's strap transmitting → search and pair it, like the app") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [zona.antID: -45])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .switched, "switched, got \(String(describing: r?.outcome))")
    check(r?.profile == zona && r?.pairedAntID == zona.antID && r?.pairedConnected == true, "paired and connected")
    check(r?.found == [zona.antID: -45], "found list")
    check(fan.rawWritten.first(where: { $0[3] != 0xFF }) == hex("55 a5 01 09 01 02 ff f2"), "same search bytes as the app")
    check(fan.commands.prefix(2).map(\.cmd) == [0x09, 0x07], "search then pair: \(fan.commands.map(\.cmd))")
    check(fan.rawWritten.contains(hex("55 a5 05 07 02 00 6b 78 03 00 ff 0b")), "same pair bytes as the app")
    check(r?.power == .applied && r?.hr == .applied, "both ranges applied: \(String(describing: r?.power)) \(String(describing: r?.hr))")
    check(fan.commands.count == 4 && fan.commands[2].cmd == 0x04 && fan.commands[3].cmd == 0x03, "then power, then HR")
    check(fan.fanSettings.powerMin == 100 && fan.fanSettings.powerMax == 200, "fan power 100–200")
    check(fan.fanSettings.hrMin == 120 && fan.fanSettings.hrMax == 160, "fan HR 120–160")
    check(fan.disconnects == 1, "disconnected")
}

test("auto: both straps transmitting, Łukasz riding → his strap stays, no search") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -70, zona.antID: -40])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged && r?.pairedAntID == lukasz.antID, "kept Łukasz: \(String(describing: r))")
    check(!fan.commands.contains { $0.cmd == FanProtocol.Command.search.rawValue }, "no search, so no dropout")
    check(fan.commands.isEmpty, "nothing sent at all: \(fan.commands.map(\.cmd))")
}

test("auto: both straps transmitting, wife riding → her strap stays") {
    let (fan, scheduler) = setup(paired: zona.antID, transmitting: [lukasz.antID: -40, zona.antID: -70])
    fan.settings = hex("C8 77 64 04 14 64 00 A0 78 C8 00 64 00 14 28 3C 50 64")   // HR 120–160, 100–200 W
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged && r?.pairedAntID == zona.antID && r?.profile == zona, "kept wife: \(String(describing: r))")
    check(fan.commands.isEmpty, "nothing sent: \(fan.commands.map(\.cmd))")
    check(fan.pairedID == zona.antID, "fan still paired with wife's strap")
}

test("auto: paired strap dropped out for a moment, both transmit → paired strap wins over a stronger one") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -75, zona.antID: -40])
    fan.connectedOnConnect = false
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged && r?.pairedAntID == lukasz.antID && r?.pairedConnected == true,
          "Łukasz re-paired: \(String(describing: r))")
    check(fan.pairedID == lukasz.antID, "fan paired with Łukasz's strap")
    check(r?.profile == lukasz && r?.power == .alreadySet && r?.hr == .alreadySet, "his ranges kept")
}

test("auto: connected strap without a profile is kept too") {
    let (fan, scheduler) = setup(paired: 123456, transmitting: [123456: -60, zona.antID: -40])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged && r?.pairedAntID == 123456 && r?.profile == nil, "kept unknown strap: \(String(describing: r))")
    check(fan.commands.isEmpty, "nothing sent: \(fan.commands.map(\.cmd))")
}

test("manual Switch To replaces a connected strap") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -40, zona.antID: -70])
    let r = runSession(fan, scheduler, mode: .force(zona))
    check(r?.outcome == .switched && fan.pairedID == zona.antID && r?.pairedConnected == true, "switched: \(String(describing: r))")
    check(r?.power == .applied && r?.hr == .applied, "wife's ranges applied")
}

test("auto: no strap paired yet, both transmitting → stronger signal wins") {
    let (fan, scheduler) = setup(paired: nil, transmitting: [lukasz.antID: -70, zona.antID: -50])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .switched && r?.profile == zona, "wife's strap (−50 dBm), got \(String(describing: r?.profile?.name))")
}

test("auto: no strap transmitting → previous strap is paired again") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [:])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .noStrapFound, "noStrapFound, got \(String(describing: r?.outcome))")
    check(fan.pairedID == lukasz.antID, "Łukasz's strap restored")
    check(fan.commands.map(\.cmd) == [0x09, 0x07], "search, then re-pair")
    check(r?.power == .notNeeded, "power untouched")
}

test("auto: unknown strap transmitting is ignored") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [123456: -40])
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .noStrapFound, "noStrapFound, got \(String(describing: r?.outcome))")
    check(fan.pairedID == lukasz.antID, "Łukasz's strap restored")
}

test("force: switch to the wife's strap while Łukasz's is connected") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -50, zona.antID: -60])
    let r = runSession(fan, scheduler, mode: .force(zona))
    check(r?.outcome == .switched && r?.pairedAntID == zona.antID, "switched to wife: \(String(describing: r))")
    check(fan.pairedID == zona.antID, "fan paired with wife's strap")
}

test("force: strap not worn → not paired (the fan would reject it), previous one kept, no fault") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [:])
    let r = runSession(fan, scheduler, mode: .force(zona))
    check(r?.outcome == .strapNotTransmitting(antID: zona.antID), "not transmitting: \(String(describing: r?.outcome))")
    check(r?.pairedAntID == lukasz.antID && fan.pairedID == lukasz.antID, "Łukasz's strap still set")
    check(fan.commands.map(\.cmd) == [0x09, 0x07], "search, restore attempt: \(fan.commands.map(\.cmd))")
    check(!fan.commands.contains { $0.cmd == 0x07 && FanProtocol.antID($0.data[1...]) == zona.antID }, "wife's strap not sent")
}

test("force: fan rejects the strap") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [zona.antID: -50])
    fan.rejectPairing = true
    let r = runSession(fan, scheduler, mode: .force(zona))
    check(r?.outcome == .pairFailed(antID: zona.antID), "pairFailed, got \(String(describing: r?.outcome))")
}

test("scan: lists straps and restores the previous pairing") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -50, zona.antID: -60, 99: -80])
    let r = runSession(fan, scheduler, mode: .scan)
    check(r?.outcome == .scanned, "scanned")
    check(r?.found == [lukasz.antID: -50, zona.antID: -60, 99: -80], "all straps listed: \(String(describing: r?.found))")
    check(fan.pairedID == lukasz.antID, "previous strap restored")
}

test("read: reports the paired strap and the ranges, sends nothing") {
    let (fan, scheduler) = setup(paired: zona.antID, transmitting: [zona.antID: -50])
    let r = runSession(fan, scheduler, mode: .read)
    check(r?.outcome == .checked && r?.pairedAntID == zona.antID && r?.pairedConnected == true, "wife's strap, connected")
    check(r?.profile == zona, "her profile")
    check(r?.power == .differs && r?.hr == .differs, "fan still has Łukasz's ranges: \(String(describing: r?.power)) \(String(describing: r?.hr))")
    check(fan.commands.isEmpty, "no commands: \(fan.commands.map(\.cmd))")
    check(fan.disconnects == 1, "disconnected")
    let (fan2, s2) = setup(paired: lukasz.antID)
    let r2 = runSession(fan2, s2, mode: .read)
    check(r2?.pairedAntID == lukasz.antID && r2?.pairedConnected == false, "paired, strap not worn")
    check(r2?.power == .alreadySet && r2?.hr == .alreadySet, "ranges match")
    let (fan3, s3) = setup(paired: nil)
    check(runSession(fan3, s3, mode: .read)?.pairedAntID == nil, "no strap paired")
}

test("fan not reachable → fanNotFound after the connect timeout") {
    let (fan, scheduler) = setup()
    fan.reachable = false
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .fanNotFound, "fanNotFound, got \(String(describing: r?.outcome))")
    check(fan.disconnects == 1, "scan stopped")
}

test("fan without settings → ranges left alone") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -50])
    fan.sendSettings = false
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged && r?.power == .unknownFanState && r?.hr == .unknownFanState, "unknown: \(String(describing: r))")
    check(fan.commands.isEmpty, "nothing sent")
}

test("same rider, HR range changed in the CYCplus app → only the HR range is restored") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [lukasz.antID: -50])
    fan.settings.replaceSubrange(7...8, with: [0x8C, 0x87])     // 135–140, as left by the capture
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .unchanged && r?.power == .alreadySet && r?.hr == .applied, "HR fixed: \(String(describing: r))")
    check(fan.commands.map(\.cmd) == [0x03], "only the HR command: \(fan.commands.map(\.cmd))")
    check(fan.fanSettings.hrMin == 135 && fan.fanSettings.hrMax == 165, "fan HR 135–165")
}

test("fan does not confirm a range → reported, the next range is still sent") {
    let (fan, scheduler) = setup(paired: lukasz.antID, transmitting: [zona.antID: -50])
    fan.ignoreRanges = true
    let r = runSession(fan, scheduler, mode: .auto)
    check(r?.outcome == .switched && r?.power == .noConfirmation && r?.hr == .noConfirmation, "\(String(describing: r))")
    check(fan.commands.map(\.cmd) == [0x09, 0x07, 0x04, 0x03], "both sent: \(fan.commands.map(\.cmd))")
}

test("controller retries until a strap transmits, then stops") {
    let scheduler = FakeScheduler()
    let fan = FakeFan(scheduler: scheduler)
    fan.pairedID = lukasz.antID
    let defaults = UserDefaults(suiteName: "CF1ProfilesTests2")!
    defaults.removePersistentDomain(forName: "CF1ProfilesTests2")
    let store = ProfileStore(defaults: defaults)
    store.profiles = profiles
    let controller = SwitchController(store: store, scheduler: scheduler) { fan }
    controller.runAuto(reason: "test", retry: true)
    scheduler.advance(25)
    check(controller.state == .waitingToRetry(attempt: 1, of: SwitchController.maxRetries), "waiting to retry: \(controller.state)")
    check(controller.lastResult?.outcome == .noStrapFound, "first attempt found nothing")
    fan.transmitting = [zona.antID: -50]          // the wife puts the strap on
    scheduler.advance(60)
    check(controller.state == .idle, "idle after success: \(controller.state)")
    check(controller.lastResult?.outcome == .switched && controller.lastResult?.profile == zona, "switched to wife")
    let connects = fan.connects
    scheduler.advance(300)
    check(fan.connects == connects, "no more attempts after success")
    defaults.removePersistentDomain(forName: "CF1ProfilesTests2")
}

test("controller gives up after the retry limit and ignores requests while busy") {
    let scheduler = FakeScheduler()
    let fan = FakeFan(scheduler: scheduler)
    fan.reachable = false
    let defaults = UserDefaults(suiteName: "CF1ProfilesTests3")!
    defaults.removePersistentDomain(forName: "CF1ProfilesTests3")
    let store = ProfileStore(defaults: defaults)
    store.profiles = profiles
    let controller = SwitchController(store: store, scheduler: scheduler) { fan }
    controller.runAuto(reason: "test", retry: true)
    controller.runAuto(reason: "second request while busy")
    check(fan.connects == 1, "second request ignored")
    check(!controller.scan { _ in }, "scan refused while busy")
    scheduler.advance(3600)
    check(fan.connects == SwitchController.maxRetries, "\(SwitchController.maxRetries) attempts, got \(fan.connects)")
    check(controller.state == .idle, "idle at the end")
    defaults.removePersistentDomain(forName: "CF1ProfilesTests3")
}

// MARK: - Straps

test("ANT+ ID is read from Garmin advertising names") {
    check(StrapPresence.antID(fromName: "HRM200:204518") == 204518, "HRM 200")
    check(StrapPresence.antID(fromName: "HRMPro+:227435") == 227435, "HRM-Pro Plus")
    check(StrapPresence.antID(fromName: "HRM-Dual:12345") == 12345, "HRM-Dual")
    check(StrapPresence.antID(fromName: "Polar H10 A1B2C3D4") == nil, "no colon")
    check(StrapPresence.antID(fromName: "HRM:12a45") == nil, "not a number")
    check(StrapPresence.antID(fromName: "HRM:") == nil, "empty")
    check(StrapPresence.antID(fromName: nil) == nil, "no name")
}

test("strap appears on its first advertisement and disappears after 60 s of silence") {
    var p = StrapPresence()
    check(p.seen(antID: 204518, rssi: -80, at: 0) == [.appeared(antID: 204518)], "appeared")
    check(p.seen(antID: 204518, rssi: -78, at: 10) == [], "seen again: no event")
    check(p.tick(at: 65) == [], "55 s of silence is fine (connected straps advertise every ~10 s)")
    check(p.straps[204518]?.rssi == -78, "RSSI updated")
    check(p.tick(at: 71) == [.disappeared(antID: 204518)], "61 s of silence → gone")
    check(p.seen(antID: 204518, rssi: -80, at: 80) == [.appeared(antID: 204518)], "appears again")
    _ = p.seen(antID: 227435, rssi: -70, at: 81)
    check(p.reset() == [.disappeared(antID: 204518), .disappeared(antID: 227435)], "Bluetooth off → all gone")
}

test("fan counts as turned on after 2 minutes of silence, not after our own sessions") {
    var f = FanPresence()
    check(!f.isOn(at: 0), "unknown at start")
    check(f.seen(at: 0) == true, "first advertisement since start")
    check(f.seen(at: 1) == false, "advertising: already on")
    check(f.seen(at: 45) == false, "silent 44 s while we were connected: still on")
    check(f.isOn(at: 70), "icon: on (advertised 25 s ago)")
    check(!f.isOn(at: 80), "icon: off after 30 s of silence")
    check(f.seen(at: 100) == false, "advertising again after 55 s: not counted as turned on")
    check(f.isOn(at: 100), "icon: on again")
    f.connected(at: 150)
    check(f.isOn(at: 170), "icon: on while our session was connected")
    check(f.seen(at: 400) == true, "back after 250 s: turned on")
    f.reset()
    check(f.seen(at: 401) == true, "after Bluetooth was off: counts as turned on")
}

func makeTriggers(_ name: String, autoSwitch: Bool = true, preventSleep: Bool = true)
    -> (StrapTriggers, SwitchController, FakeFan, FakeScheduler, () -> Bool?) {
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    let prefs = Preferences(defaults: defaults)
    prefs.autoSwitch = autoSwitch
    prefs.preventSleep = preventSleep
    let store = ProfileStore(defaults: defaults)
    store.profiles = profiles
    let scheduler = FakeScheduler()
    let fan = FakeFan(scheduler: scheduler)
    let controller = SwitchController(store: store, scheduler: scheduler) { fan }
    controller.requestJitter = { 0 }
    var blocked: Bool?
    let triggers = StrapTriggers(prefs: prefs, store: store, controller: controller) { blocked = $0 }
    return (triggers, controller, fan, scheduler, { blocked })
}

test("wife puts her strap on after Łukasz took his off → fan switches to her") {
    let (triggers, controller, fan, scheduler, blocked) = makeTriggers("CF1StrapTest1")
    fan.pairedID = lukasz.antID
    fan.transmitting = [zona.antID: -60]
    triggers.handle(.appeared(antID: zona.antID), present: [zona.antID])
    check(blocked() == true, "sleep blocked while a strap is worn")
    check(fan.connects == 0, "nothing yet: requests wait \(SwitchController.requestDelay) s")
    scheduler.advance(60)
    check(controller.lastResult?.outcome == .switched && fan.pairedID == zona.antID, "switched: \(String(describing: controller.lastResult))")
}

test("wife puts her strap on while Łukasz rides → nothing changes") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest2")
    fan.pairedID = lukasz.antID
    fan.transmitting = [lukasz.antID: -80, zona.antID: -50]
    triggers.handle(.appeared(antID: zona.antID), present: [lukasz.antID, zona.antID])
    scheduler.advance(60)
    check(controller.lastResult?.outcome == .unchanged && fan.pairedID == lukasz.antID, "Łukasz kept")
    check(fan.commands.isEmpty, "no search, no dropout: \(fan.commands.map(\.cmd))")
}

test("Łukasz takes his strap off while the wife's is on → fan moves to her") {
    let (triggers, controller, fan, scheduler, blocked) = makeTriggers("CF1StrapTest3")
    fan.pairedID = lukasz.antID
    fan.transmitting = [zona.antID: -50]
    triggers.handle(.disappeared(antID: lukasz.antID), present: [zona.antID])
    check(blocked() == true, "still blocked: wife's strap is on")
    scheduler.advance(60)
    check(controller.lastResult?.outcome == .switched && fan.pairedID == zona.antID, "switched to wife")
}

test("last strap taken off → no fan check, sleep allowed") {
    let (triggers, _, fan, scheduler, blocked) = makeTriggers("CF1StrapTest4")
    triggers.handle(.disappeared(antID: lukasz.antID), present: [])
    scheduler.advance(60)
    check(fan.connects == 0, "fan left alone")
    check(blocked() == false, "sleep allowed")
}

test("unknown strap and disabled options are ignored") {
    let (triggers, _, fan, scheduler, blocked) = makeTriggers("CF1StrapTest5", autoSwitch: false, preventSleep: false)
    triggers.handle(.appeared(antID: lukasz.antID), present: [lukasz.antID])
    scheduler.advance(60)
    check(fan.connects == 0, "automatic switching off")
    check(blocked() == false, "sleep blocking off")
    let (t2, _, fan2, s2, blocked2) = makeTriggers("CF1StrapTest6")
    t2.handle(.appeared(antID: 999), present: [999])
    s2.advance(60)
    check(fan2.connects == 0 && blocked2() == false, "a stranger's strap changes nothing")
}

test("fan turned on while the wife already wears her strap → fan switches to her") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest8")
    fan.pairedID = lukasz.antID
    fan.transmitting = [zona.antID: -50]
    triggers.fanTurnedOn(present: [zona.antID])
    scheduler.advance(60)
    check(controller.lastResult?.outcome == .switched && fan.pairedID == zona.antID, "switched to wife")
}

test("fan turned on with nobody wearing a known strap, or automatic switching off → only read") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest9")
    fan.pairedID = zona.antID
    fan.transmitting = [lukasz.antID: -50]
    triggers.fanTurnedOn(present: [])
    triggers.fanTurnedOn(present: [999])
    scheduler.advance(60)
    check(fan.connects == 1, "one read for both events: \(fan.connects)")
    check(fan.commands.isEmpty, "nothing changed: \(fan.commands.map(\.cmd))")
    check(controller.lastResult?.outcome == .checked && controller.lastResult?.pairedAntID == zona.antID, "knows the wife's strap is set")
    let (t2, c2, fan2, s2, _) = makeTriggers("CF1StrapTest10", autoSwitch: false)
    fan2.pairedID = zona.antID
    fan2.transmitting = [lukasz.antID: -50]
    t2.fanTurnedOn(present: [lukasz.antID])
    s2.advance(60)
    check(fan2.commands.isEmpty && fan2.pairedID == zona.antID, "automatic switching off: only read")
    check(c2.lastResult?.outcome == .checked, "read")
}

test("a read requested together with a strap event becomes one automatic switch") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest12")
    fan.pairedID = lukasz.antID
    fan.transmitting = [zona.antID: -50]
    controller.requestRead(reason: "fan turned on")
    triggers.handle(.appeared(antID: zona.antID), present: [zona.antID])
    scheduler.advance(60)
    check(fan.connects == 1 && controller.lastResult?.outcome == .switched, "one session, switched: \(fan.connects)")
}

test("a read that cannot reach the fan keeps the last known rider") {
    let (_, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest13")
    fan.pairedID = zona.antID
    controller.requestRead(reason: "fan turned on")
    scheduler.advance(60)
    check(controller.lastResult?.pairedAntID == zona.antID, "read")
    fan.reachable = false
    controller.requestRead(reason: "fan turned on")
    scheduler.advance(60)
    check(fan.connects == 2, "tried")
    check(controller.lastResult?.outcome == .checked && controller.lastResult?.pairedAntID == zona.antID, "still the wife, no warning")
    check(controller.state == .idle, "no retries for a read")
}

test("fan turned on while both straps are on → the paired one is kept") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest11")
    fan.pairedID = lukasz.antID
    fan.transmitting = [lukasz.antID: -80, zona.antID: -50]
    triggers.fanTurnedOn(present: [lukasz.antID, zona.antID])
    scheduler.advance(60)
    check(controller.lastResult?.outcome == .unchanged && fan.pairedID == lukasz.antID, "Łukasz kept")
    check(fan.commands.isEmpty, "no search: \(fan.commands.map(\.cmd))")
}

test("other Mac connected to the fan for a while → the event check tries again and succeeds") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest14")
    fan.pairedID = lukasz.antID
    fan.transmitting = [zona.antID: -50]
    fan.reachable = false                                     // the other Mac is connected
    triggers.handle(.disappeared(antID: lukasz.antID), present: [zona.antID])
    scheduler.advance(40)
    check(controller.state == .waitingToRetry(attempt: 1, of: SwitchController.fanRetries), "retrying: \(controller.state)")
    fan.reachable = true                                      // the other Mac has switched it and left
    fan.pairedID = zona.antID
    scheduler.advance(120)
    check(controller.state == .idle && controller.lastResult?.outcome == .unchanged, "the wife's strap kept: \(String(describing: controller.lastResult?.outcome))")
    check(!fan.commands.contains { $0.cmd == 0x09 || $0.cmd == 0x07 }, "no search, no pairing: \(fan.commands.map(\.cmd))")
}

test("event check gives up after a few attempts when the fan stays away; no strap → no retry") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest15")
    fan.reachable = false
    triggers.handle(.disappeared(antID: lukasz.antID), present: [zona.antID])
    scheduler.advance(600)
    check(fan.connects == SwitchController.fanRetries && controller.state == .idle, "\(SwitchController.fanRetries) attempts, got \(fan.connects)")
    let (t2, c2, fan2, s2, _) = makeTriggers("CF1StrapTest16")
    fan2.pairedID = lukasz.antID
    t2.handle(.disappeared(antID: zona.antID), present: [lukasz.antID])
    fan2.transmitting = [:]
    s2.advance(600)
    check(fan2.connects == 1 && c2.lastResult?.outcome == .noStrapFound, "strap taken off, none heard: one check only (\(fan2.connects))")
}

test("requests during a session run once it ends; bursts are merged") {
    let (triggers, controller, fan, scheduler, _) = makeTriggers("CF1StrapTest7")
    fan.pairedID = lukasz.antID
    fan.transmitting = [zona.antID: -50]
    controller.runAuto(reason: "menu")                       // session running (searching)
    scheduler.advance(2)
    triggers.handle(.appeared(antID: zona.antID), present: [zona.antID])
    triggers.handle(.disappeared(antID: lukasz.antID), present: [zona.antID])
    scheduler.advance(120)
    check(fan.connects == 2, "one session for the menu, one merged for both strap events: \(fan.connects)")
    check(controller.state == .idle && fan.pairedID == zona.antID, "ends idle, on the wife's strap")
}

print(failures == 0 ? "\nAll \(checks) checks passed." : "\n\(failures) of \(checks) checks failed.")
exit(failures == 0 ? 0 : 1)
