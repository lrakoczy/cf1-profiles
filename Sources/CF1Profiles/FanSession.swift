import Foundation

// MARK: - Transport and timing abstractions (real Bluetooth in BluetoothTransport.swift, fakes in Tests/)

enum TransportError: Error, Equatable {
    case bluetoothOff
    case unauthorized
    case unsupported(String)
    case connectionFailed(String)

    var message: String {
        switch self {
        case .bluetoothOff:
            return L("error.bluetoothOff", "Bluetooth is turned off.")
        case .unauthorized:
            return L("error.unauthorized", "No Bluetooth permission. Allow it in System Settings → Privacy & Security → Bluetooth.")
        case .unsupported(let detail):
            return L("error.unsupported", "Unsupported device: %@", detail)
        case .connectionFailed(let detail):
            return L("error.connection", "Connection failed: %@", detail)
        }
    }
}

enum TransportEvent: Equatable {
    /// Connected, UART characteristic found and notifications enabled.
    case ready(name: String)
    case data([UInt8])
    case failed(TransportError)
    case disconnected
}

/// One connection to the fan. Events are delivered on the main queue.
protocol FanTransport: AnyObject {
    var onEvent: ((TransportEvent) -> Void)? { get set }
    func connect()
    func write(_ bytes: [UInt8])
    func disconnect()
}

protocol Cancellable { func cancel() }
extension DispatchWorkItem: Cancellable {}

protocol Scheduler {
    func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) -> Cancellable
}

struct MainQueueScheduler: Scheduler {
    func after(_ seconds: TimeInterval, _ block: @escaping () -> Void) -> Cancellable {
        let item = DispatchWorkItem(block: block)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }
}

// MARK: - Session

enum SessionMode: Equatable {
    /// Keep the paired strap if it is connected, otherwise pair the known strap that is transmitting.
    case auto
    /// Pair this rider's strap.
    case force(Profile)
    /// Only list the straps that are transmitting, then restore the previous pairing.
    case scan
    /// Only read which strap is paired and the ranges set; change nothing.
    case read
}

enum SessionOutcome: Equatable {
    case unchanged
    case switched
    /// No known strap is transmitting; the previous pairing was restored.
    case noStrapFound
    /// The fan heard the strap but did not accept it or did not connect to it in time.
    case pairFailed(antID: Int)
    /// Switch To: the rider's strap is not transmitting (not worn), so the fan cannot pair it (it rejects
    /// a strap it does not hear). The previous pairing was restored. Not a fault.
    case strapNotTransmitting(antID: Int)
    case scanned
    /// Read only: `pairedAntID` and the ranges tell what is set on the fan.
    case checked
    case failed(String)
    /// The fan could not be found (it is off, or the CYCplus app on a phone is connected to it).
    case fanNotFound
}

/// What happened to one of the rider's ranges (power or heart rate).
enum RangeOutcome: Equatable {
    case notNeeded          // no profile to apply
    case alreadySet
    case applied
    case noConfirmation     // sent, but the fan did not report the new range
    case differs            // read only: the fan has another range than the profile
    case unknownFanState    // the fan did not report its settings
}

struct SessionResult: Equatable {
    var outcome: SessionOutcome
    var profile: Profile?
    /// HR strap paired in the fan at the end of the session.
    var pairedAntID: Int?
    var pairedConnected = false
    var power = RangeOutcome.notNeeded
    var hr = RangeOutcome.notNeeded
    /// Straps heard while searching: ANT+ ID → RSSI (dBm).
    var found: [Int: Int] = [:]
    var fanName: String?
    var settings: FanSettings?
}

struct SessionTiming {
    /// Finding and connecting to the fan; measured up to ~15 s at -85 dBm.
    var connect: TimeInterval = 30
    var handshake: TimeInterval = 4
    var search: TimeInterval = 12
    var pair: TimeInterval = 15
    var range: TimeInterval = 3
}

/// One connect → (search) → pair → power and HR range → disconnect run, driven by fan messages and timeouts.
final class FanSession {
    enum Phase: Equatable { case idle, connecting, handshake, searching, pairing, applyingRanges, done }

    private(set) var phase = Phase.idle
    var onPhase: ((Phase) -> Void)?
    var onFinish: ((SessionResult) -> Void)?
    var onLog: ((String) -> Void)?

    private let transport: FanTransport
    private let scheduler: Scheduler
    private let profiles: [Profile]
    private let mode: SessionMode
    private let timing: SessionTiming

    private var parser = FrameParser()
    private var seq: UInt8 = 0
    private var timer: Cancellable?
    private var hrStatus: (antID: Int, connected: Bool)?
    private var result = SessionResult(outcome: .unchanged)
    private var target: Profile?
    private var pairingID: Int?
    private var pairAccepted = false
    private enum RangeKind { case power, hr }
    private var pendingRanges: [RangeKind] = []
    private var currentRange: RangeKind?

    init(transport: FanTransport, profiles: [Profile], mode: SessionMode,
         scheduler: Scheduler = MainQueueScheduler(), timing: SessionTiming = SessionTiming()) {
        self.transport = transport
        self.profiles = profiles
        self.mode = mode
        self.scheduler = scheduler
        self.timing = timing
    }

    func start() {
        guard phase == .idle else { return }
        transport.onEvent = { [weak self] in self?.handle($0) }
        set(.connecting)
        arm(timing.connect) { [weak self] in self?.finish(.fanNotFound) }
        transport.connect()
    }

    /// Ends the session early (e.g. the app quits).
    func cancel() {
        finish(.failed(L("error.cancelled", "Cancelled")))
    }

    // MARK: Events

    private func handle(_ event: TransportEvent) {
        guard phase != .done else { return }
        switch event {
        case .ready(let name):
            result.fanName = name
            log("connected to \(name)")
            set(.handshake)
            arm(timing.handshake) { [weak self] in self?.afterHandshake() }
        case .data(let bytes):
            for frame in parser.feed(bytes) {
                if frame.cmd != FanProtocol.Command.ack.rawValue {
                    transport.write(FanProtocol.ack(seq: frame.seq))
                }
                handle(FanMessage(frame))
            }
        case .failed(let error):
            finish(.failed(error.message))
        case .disconnected:
            finish(.failed(L("error.disconnected", "The fan disconnected.")))
        }
    }

    private func handle(_ message: FanMessage) {
        switch message {
        case .hrStatus(let id, let connected):
            hrStatus = (id, connected)
            log("HR status: \(id) \(connected ? "connected" : "not connected")")
            if phase == .handshake, result.settings != nil { afterHandshake() }
            if phase == .pairing, id == pairingID, connected { pairConnected() }
        case .settings(let settings):
            result.settings = settings
            log("settings: \(settings.hex) (power \(settings.powerMin)–\(settings.powerMax) W, HR \(settings.hrMin)–\(settings.hrMax) bpm)")
            if phase == .handshake, hrStatus != nil { afterHandshake() }
        case .hrFound(let id, let rssi):
            if phase == .searching {
                result.found[id] = rssi
                log("found strap \(id) (\(rssi) dBm)")
            }
        case .hrPairResult(let accepted):
            if phase == .pairing {
                pairAccepted = accepted
                log("pair result: \(accepted ? "accepted" : "rejected")")
                if target == nil {
                    // Restoring the previous strap: no need to wait for it to connect. The fan rejects a
                    // strap it does not hear (not worn), which is fine here.
                    finish(result.outcome)
                } else if !accepted, let id = pairingID {
                    finish(.pairFailed(antID: id))
                }
            }
        case .powerRange(let min, let max):
            log("power range now \(min)–\(max) W")
            if currentRange == .power, min == target?.powerMin, max == target?.powerMax { rangeDone(.applied) }
        case .hrRange(let min, let max):
            log("HR range now \(min)–\(max) bpm")
            if currentRange == .hr, min == target?.hrMin, max == target?.hrMax { rangeDone(.applied) }
        case .ack, .other:
            break
        }
    }

    // MARK: Steps

    private func afterHandshake() {
        guard phase == .handshake else { return }
        timer?.cancel()
        let current = hrStatus
        switch mode {
        case .auto:
            // A connected strap is never replaced automatically (even one without a profile): someone is
            // riding with it, and searching would drop it. Only "Switch To" replaces a connected strap.
            if let current, current.connected {
                target = profiles.first { $0.antID == current.antID }
                result.outcome = .unchanged
                markPaired(current.antID, connected: true)
                if target != nil { applyRanges() } else { finish(.unchanged) }
            } else {
                startSearch()
            }
        case .force(let profile):
            target = profile
            if let current, current.connected, current.antID == profile.antID {
                result.outcome = .unchanged
                markPaired(current.antID, connected: true)
                applyRanges()
            } else {
                startSearch()
            }
        case .scan:
            startSearch()
        case .read:
            markPaired(current?.antID, connected: current?.connected ?? false)
            target = current.flatMap { c in profiles.first { $0.antID == c.antID } }
            if let profile = target {
                result.profile = profile
                if let s = result.settings {
                    result.power = s.powerMin == profile.powerMin && s.powerMax == profile.powerMax ? .alreadySet : .differs
                    result.hr = s.hrMin == profile.hrMin && s.hrMax == profile.hrMax ? .alreadySet : .differs
                } else {
                    result.power = .unknownFanState
                    result.hr = .unknownFanState
                }
            }
            finish(.checked)
        }
    }

    private func startSearch() {
        set(.searching)
        result.found = [:]
        send { FanProtocol.search(seq: $0) }
        arm(timing.search) { [weak self] in self?.searchDone() }
    }

    private func searchDone() {
        guard phase == .searching else { return }
        switch mode {
        case .read:
            finish(.checked)          // not reached: read never searches
        case .scan:
            result.outcome = .scanned
            restoreOrFinish()
        case .force(let profile):
            if result.found[profile.antID] != nil {
                result.outcome = .switched
                pair(profile.antID)
            } else {
                // The fan rejects pairing a strap it does not hear (measured 6 Dec 2026).
                result.outcome = .strapNotTransmitting(antID: profile.antID)
                restoreOrFinish()
            }
        case .auto:
            let known = result.found.filter { id, _ in profiles.contains { $0.antID == id } }
            if let previous = hrStatus?.antID, result.found[previous] != nil {
                // The paired strap is transmitting (it had only dropped out, or the fan had not connected
                // to it yet): keep it, whatever else transmits and however strong.
                target = profiles.first { $0.antID == previous }
                result.outcome = .unchanged
                pair(previous)
            } else if let best = known.max(by: { $0.value < $1.value }) {
                target = profiles.first { $0.antID == best.key }
                result.outcome = .switched
                pair(best.key)
            } else {
                result.outcome = .noStrapFound
                restoreOrFinish()
            }
        }
    }

    /// Searching makes the fan drop its strap, so pair the previous one again.
    private func restoreOrFinish() {
        target = nil
        if let previous = hrStatus?.antID {
            pair(previous)
        } else {
            finish(result.outcome)
        }
    }

    private func pair(_ antID: Int) {
        set(.pairing)
        pairingID = antID
        pairAccepted = false
        markPaired(antID, connected: false)
        send { FanProtocol.pair(antID: antID, seq: $0) }
        arm(timing.pair) { [weak self] in self?.pairTimedOut() }
    }

    private func pairConnected() {
        timer?.cancel()
        markPaired(pairingID, connected: true)
        if target != nil { applyRanges() } else { finish(result.outcome) }
    }

    private func pairTimedOut() {
        guard phase == .pairing, let id = pairingID else { return }
        if target == nil {
            finish(result.outcome)            // restoring after a scan / no strap: the strap is simply not worn
        } else if pairAccepted {
            applyRanges()                      // paired, the strap will connect once it transmits
        } else {
            finish(.pairFailed(antID: id))
        }
    }

    private func applyRanges() {
        guard let profile = target else { return finish(result.outcome) }
        result.profile = profile
        guard let settings = result.settings else {
            result.power = .unknownFanState
            result.hr = .unknownFanState
            return finish(result.outcome)
        }
        pendingRanges = []
        if settings.powerMin == profile.powerMin, settings.powerMax == profile.powerMax {
            result.power = .alreadySet
        } else {
            pendingRanges.append(.power)
        }
        if settings.hrMin == profile.hrMin, settings.hrMax == profile.hrMax {
            result.hr = .alreadySet
        } else {
            pendingRanges.append(.hr)
        }
        nextRange()
    }

    /// Sends the next range and waits for the fan to report it back, as it does to the CYCplus app.
    private func nextRange() {
        guard let profile = target, !pendingRanges.isEmpty else { return finish(result.outcome) }
        let kind = pendingRanges.removeFirst()
        currentRange = kind
        set(.applyingRanges)
        switch kind {
        case .power: send { FanProtocol.setPowerRange(min: profile.powerMin, max: profile.powerMax, seq: $0) }
        case .hr: send { FanProtocol.setHRRange(min: profile.hrMin, max: profile.hrMax, seq: $0) }
        }
        arm(timing.range) { [weak self] in self?.rangeDone(.noConfirmation) }
    }

    private func rangeDone(_ outcome: RangeOutcome) {
        guard phase == .applyingRanges, let kind = currentRange else { return }
        timer?.cancel()
        currentRange = nil
        switch kind {
        case .power: result.power = outcome
        case .hr: result.hr = outcome
        }
        nextRange()
    }

    private func finish(_ outcome: SessionOutcome) {
        guard phase != .done else { return }
        timer?.cancel()
        result.outcome = outcome
        if case .pairFailed = outcome { result.pairedConnected = false }
        set(.done)
        transport.onEvent = nil
        transport.disconnect()
        log("finished: \(outcome), power: \(result.power), HR: \(result.hr)")
        onFinish?(result)
    }

    // MARK: Helpers

    private func markPaired(_ antID: Int?, connected: Bool) {
        result.pairedAntID = antID
        result.pairedConnected = connected
    }

    private func nextSeq() -> UInt8 {
        seq = seq == 0xFF ? 1 : seq + 1
        return seq
    }

    private func send(_ build: (UInt8) -> [UInt8]) {
        transport.write(build(nextSeq()))
    }

    private func arm(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
        timer?.cancel()
        timer = scheduler.after(seconds, block)
    }

    private func set(_ phase: Phase) {
        self.phase = phase
        onPhase?(phase)
    }

    private func log(_ text: String) {
        onLog?(text)
    }
}
