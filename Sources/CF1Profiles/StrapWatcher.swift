import CoreBluetooth
import Foundation
import IOKit.pwr_mgt
import os

/// Which HR straps are transmitting, from their Bluetooth advertisements.
/// Garmin straps put their ANT+ ID in the advertised name: "HRM200:204518", "HRMPro+:227435".
/// A Garmin strap only wakes up when worn, so "advertising" ≈ "someone is wearing it".
struct StrapPresence {
    enum Event: Equatable {
        case appeared(antID: Int)
        case disappeared(antID: Int)
    }

    struct Strap: Equatable {
        var antID: Int
        var rssi: Int
        var lastSeen: TimeInterval
    }

    /// A strap counts as gone after this long without an advertisement. A strap connected to an app
    /// (e.g. MyWhoosh on a phone) advertises only about every 10 s, and Garmin straps keep advertising
    /// for a while after being taken off.
    var absenceTimeout: TimeInterval = 60
    private(set) var straps: [Int: Strap] = [:]

    /// ANT+ ID from an advertised name ending in ":<digits>".
    static func antID(fromName name: String?) -> Int? {
        guard let name, let colon = name.lastIndex(of: ":") else { return nil }
        let digits = name[name.index(after: colon)...]
        guard (1...7).contains(digits.count), digits.allSatisfy(\.isASCIIDigit), let id = Int(digits),
              (1...0xFFFFF).contains(id) else { return nil }
        return id
    }

    mutating func seen(antID: Int, rssi: Int, at now: TimeInterval) -> [Event] {
        let isNew = straps[antID] == nil
        straps[antID] = Strap(antID: antID, rssi: rssi, lastSeen: now)
        return isNew ? [.appeared(antID: antID)] : []
    }

    mutating func tick(at now: TimeInterval) -> [Event] {
        let gone = straps.values.filter { now - $0.lastSeen > absenceTimeout }.map(\.antID).sorted()
        gone.forEach { straps[$0] = nil }
        return gone.map { .disappeared(antID: $0) }
    }

    /// Everything is forgotten when Bluetooth stops (off, sleep): nothing can be heard then.
    mutating func reset() -> [Event] {
        let all = straps.keys.sorted()
        straps = [:]
        return all.map { .disappeared(antID: $0) }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Listens to HR strap advertisements (passively: nothing is connected to) and reports straps
/// being put on and taken off.
final class StrapWatcher: NSObject {
    static let hrService = CBUUID(string: "180D")
    static let tickInterval: TimeInterval = 5

    var onEvent: ((StrapPresence.Event) -> Void)?
    var onChange: (() -> Void)?

    private let log = Logger(subsystem: Log.subsystem, category: "Straps")
    private var central: CBCentralManager?
    private var presence = StrapPresence()
    private var timer: Timer?
    private var running = false

    var straps: [StrapPresence.Strap] {
        presence.straps.values.sorted { $0.rssi > $1.rssi }
    }

    func start() {
        guard !running else { return }
        running = true
        if let central {
            if central.state == .poweredOn { startScan() }
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
        central?.stopScan()
        emit(presence.reset())
    }

    private func startScan() {
        log.info("Listening for HR straps")
        central?.scanForPeripherals(withServices: [Self.hrService],
                                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func tick() {
        emit(presence.tick(at: Date().timeIntervalSinceReferenceDate))
    }

    private func emit(_ events: [StrapPresence.Event]) {
        guard !events.isEmpty else { return }
        for event in events {
            log.notice("\(String(describing: event), privacy: .public)")
            onEvent?(event)
        }
        onChange?()
    }
}

extension StrapWatcher: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if running { startScan() }
        } else {
            emit(presence.reset())
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard let antID = StrapPresence.antID(fromName: name) else { return }
        let rssi = RSSI.intValue == 127 ? -100 : RSSI.intValue    // 127 = not available
        let events = presence.seen(antID: antID, rssi: rssi, at: Date().timeIntervalSinceReferenceDate)
        emit(events)
    }
}

/// Keeps the Mac from idle-sleeping while someone is wearing a strap (the display may still sleep).
final class SleepBlocker {
    private var assertion: IOPMAssertionID = 0
    private let log = Logger(subsystem: Log.subsystem, category: "Sleep")

    var isActive: Bool { assertion != 0 }

    func setActive(_ active: Bool, reason: String) {
        if active, assertion == 0 {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     reason as CFString, &id)
            if result == kIOReturnSuccess {
                assertion = id
                log.notice("Preventing idle sleep: \(reason, privacy: .public)")
            } else {
                log.error("IOPMAssertionCreateWithName failed: \(result)")
            }
        } else if !active, assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
            log.notice("Idle sleep allowed again")
        }
    }
}
