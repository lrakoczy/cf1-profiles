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
    /// (e.g. a training app on a phone) advertises only about every 10 s, and Garmin straps keep advertising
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

/// Whether the fan has just been turned on, from its advertisements ("F1_E2C6", service 0x0001).
/// The fan advertises while it is on and nothing is connected to it, so a first advertisement after a
/// long silence means it was off (or connected to a phone app for a while). Our own sessions keep it
/// silent for well under `silenceBeforeOn`, so they do not count.
struct FanPresence {
    static let namePrefix = "F1_"          // "F1_E2C6"
    var silenceBeforeOn: TimeInterval = 120
    /// For the menu bar icon: the fan advertises about every 3 s while it is on and free, so 30 s of
    /// silence means it is off (or connected to another device).
    var silenceBeforeOff: TimeInterval = 30
    private(set) var lastSeen: TimeInterval?

    /// True when this advertisement means the fan was just turned on.
    mutating func seen(at now: TimeInterval) -> Bool {
        defer { lastSeen = now }
        guard let lastSeen else { return true }
        return now - lastSeen > silenceBeforeOn
    }

    /// We were just connected to the fan, so it is on (it is silent while connected).
    mutating func connected(at now: TimeInterval) {
        lastSeen = now
    }

    /// Bluetooth stopped (off, sleep): the next advertisement counts as the fan turning on.
    mutating func reset() {
        lastSeen = nil
    }

    /// Whether the fan is advertising, i.e. on and free (for the menu bar icon).
    func isOn(at now: TimeInterval) -> Bool {
        guard let lastSeen else { return false }
        return now - lastSeen <= silenceBeforeOff
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Listens to HR strap and fan advertisements (passively: nothing is connected to) and reports straps
/// being put on and taken off, and the fan being turned on.
final class StrapWatcher: NSObject {
    static let hrService = CBUUID(string: "180D")
    static let fanService = CBUUID(string: "0001")     // advertised by the CYCplus F1
    static let tickInterval: TimeInterval = 5

    var onEvent: ((StrapPresence.Event) -> Void)?
    var onFanOn: (() -> Void)?
    var onChange: (() -> Void)?

    private let log = Logger(subsystem: Log.subsystem, category: "Straps")
    private var central: CBCentralManager?
    private var presence = StrapPresence()
    private var fan = FanPresence()
    private var timer: Timer?
    private var running = false

    var straps: [StrapPresence.Strap] {
        presence.straps.values.sorted { $0.rssi > $1.rssi }
    }

    /// The fan is advertising (on, and not connected to a phone or to us).
    private(set) var isFanOn = false

    /// A session of ours has just been connected to the fan: it is on, though silent meanwhile.
    func fanConnected() {
        fan.connected(at: Date().timeIntervalSinceReferenceDate)
        updateFanOn()
    }

    private func updateFanOn() {
        let on = fan.isOn(at: Date().timeIntervalSinceReferenceDate)
        guard on != isFanOn else { return }
        isFanOn = on
        log.notice("Fan \(on ? "advertising" : "silent", privacy: .public)")
        onChange?()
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
        fan.reset()
        updateFanOn()
        emit(presence.reset())
    }

    private func startScan() {
        log.info("Listening for HR straps and the fan")
        central?.scanForPeripherals(withServices: [Self.hrService, Self.fanService],
                                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func tick() {
        updateFanOn()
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
            fan.reset()
            updateFanOn()
            emit(presence.reset())
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        if let name, name.hasPrefix(FanPresence.namePrefix) {
            let turnedOn = fan.seen(at: Date().timeIntervalSinceReferenceDate)
            updateFanOn()
            if turnedOn {
                log.notice("Fan \(name, privacy: .public) turned on")
                onFanOn?()
            }
            return
        }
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
