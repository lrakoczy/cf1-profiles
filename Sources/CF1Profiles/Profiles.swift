import Foundation

/// One rider: their HR strap and the fan settings that go with it.
struct Profile: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    /// ANT+ device number of the rider's HR strap (as shown by the CYCplus app, e.g. 204518).
    var antID: Int
    /// Power range in watts for the fan's power mode.
    var powerMin: Int
    var powerMax: Int
    /// Heart rate range in bpm for the fan's heart rate mode.
    var hrMin: Int
    var hrMax: Int

    static let powerLimits = 0...2000
    static let hrLimits = 30...240
    static let defaultHR = (min: 100, max: 160)

    init(id: UUID = UUID(), name: String, antID: Int, powerMin: Int, powerMax: Int,
         hrMin: Int = Profile.defaultHR.min, hrMax: Int = Profile.defaultHR.max) {
        self.id = id
        self.name = name
        self.antID = antID
        self.powerMin = powerMin
        self.powerMax = powerMax
        self.hrMin = hrMin
        self.hrMax = hrMax
    }

    private enum CodingKeys: String, CodingKey { case id, name, antID, powerMin, powerMax, hrMin, hrMax }

    /// Profiles saved before the HR range existed get the default HR range.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        antID = try c.decode(Int.self, forKey: .antID)
        powerMin = try c.decode(Int.self, forKey: .powerMin)
        powerMax = try c.decode(Int.self, forKey: .powerMax)
        hrMin = try c.decodeIfPresent(Int.self, forKey: .hrMin) ?? Self.defaultHR.min
        hrMax = try c.decodeIfPresent(Int.self, forKey: .hrMax) ?? Self.defaultHR.max
    }

    /// Problems that prevent saving, empty when the profile is valid.
    var validationErrors: [String] {
        var errors: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            errors.append(L("profile.error.name", "Enter a name."))
        }
        if !(1...0xFFFFF).contains(antID) {
            errors.append(L("profile.error.antID", "The ANT+ ID must be a number from 1 to 1048575."))
        }
        if !Self.powerLimits.contains(powerMin) || !Self.powerLimits.contains(powerMax) || powerMin >= powerMax {
            errors.append(L("profile.error.power", "The power range must satisfy 0 ≤ minimum < maximum ≤ 2000 W."))
        }
        if !Self.hrLimits.contains(hrMin) || !Self.hrLimits.contains(hrMax) || hrMin >= hrMax {
            errors.append(L("profile.error.hr", "The heart rate range must satisfy 30 ≤ minimum < maximum ≤ 240 bpm."))
        }
        return errors
    }

    var summary: String {
        L("profile.summary", "%@ – strap %ld, %ld–%ld W, %ld–%ld bpm", name, antID, powerMin, powerMax, hrMin, hrMax)
    }
}

/// Profiles saved in UserDefaults as JSON.
final class ProfileStore {
    private static let key = "profiles"
    private let defaults: UserDefaults
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var profiles: [Profile] {
        get {
            guard let data = defaults.data(forKey: Self.key),
                  let list = try? JSONDecoder().decode([Profile].self, from: data) else { return [] }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.key)
            }
            onChange?()
        }
    }

    func profile(antID: Int) -> Profile? {
        profiles.first { $0.antID == antID }
    }

    func profile(id: UUID) -> Profile? {
        profiles.first { $0.id == id }
    }
}

/// App settings.
final class Preferences {
    private enum Key {
        static let autoOnAppLaunch = "autoOnAppLaunch"
        static let autoOnStrap = "autoOnStrap"
        static let preventSleep = "preventSleepWhileStrapWorn"
        static let triggerApps = "triggerBundleIDs"
        static let fanIdentifier = "fanPeripheralIdentifier"
        static let fanName = "fanName"
    }

    static let defaultTriggerApps = ["com.whoosh.whooshgame"]   // MyWhoosh

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.autoOnAppLaunch: true,
            Key.autoOnStrap: true,
            Key.preventSleep: true,
            Key.triggerApps: Self.defaultTriggerApps,
        ])
    }

    /// Run the automatic switch when one of `triggerApps` is launched.
    var autoOnAppLaunch: Bool {
        get { defaults.bool(forKey: Key.autoOnAppLaunch) }
        set { defaults.set(newValue, forKey: Key.autoOnAppLaunch) }
    }

    /// Run the automatic switch when a known strap is put on or taken off.
    var autoOnStrap: Bool {
        get { defaults.bool(forKey: Key.autoOnStrap) }
        set { defaults.set(newValue, forKey: Key.autoOnStrap) }
    }

    /// Keep the Mac awake while a strap with a profile is transmitting.
    var preventSleep: Bool {
        get { defaults.bool(forKey: Key.preventSleep) }
        set { defaults.set(newValue, forKey: Key.preventSleep) }
    }

    var triggerApps: [String] {
        get { defaults.stringArray(forKey: Key.triggerApps) ?? Self.defaultTriggerApps }
        set { defaults.set(newValue, forKey: Key.triggerApps) }
    }

    /// CoreBluetooth identifier of the fan found last time (lets us connect without scanning).
    var fanIdentifier: UUID? {
        get { defaults.string(forKey: Key.fanIdentifier).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Key.fanIdentifier) }
    }

    var fanName: String? {
        get { defaults.string(forKey: Key.fanName) }
        set { defaults.set(newValue, forKey: Key.fanName) }
    }

    var diagnosticDescription: String {
        "autoOnAppLaunch=\(autoOnAppLaunch) autoOnStrap=\(autoOnStrap) preventSleep=\(preventSleep) triggerApps=\(triggerApps) fan=\(fanName ?? "-")"
    }
}
