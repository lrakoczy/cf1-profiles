import AppKit
import os

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: Log.subsystem, category: "App")

    private let prefs = Preferences()
    private let store = ProfileStore()
    private lazy var transport = BluetoothTransport(prefs: prefs)
    private lazy var controller = SwitchController(store: store) { [unowned self] in self.transport }
    private lazy var profilesWindow = ProfilesWindowController(store: store, controller: controller)
    private let strapWatcher = StrapWatcher()
    private let sleepBlocker = SleepBlocker()
    private lazy var strapTriggers = StrapTriggers(prefs: prefs, store: store, controller: controller) { [unowned self] blocked in
        self.sleepBlocker.setActive(blocked, reason: L("sleep.reason", "A rider is wearing a heart rate strap (CF1 Profiles)"))
    }
    private var menuController: StatusMenuController?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        logEnvironment()
        installSignalHandlers()

        menuController = StatusMenuController(
            controller: controller, store: store, prefs: prefs, straps: strapWatcher,
            loginItem: LoginItemController(service: SystemLoginItemService()),
            onShowProfiles: { [unowned self] in self.profilesWindow.show() },
            onQuit: { NSApp.terminate(nil) })
        controller.onChange = { [weak self] in self?.menuController?.refresh() }
        controller.onSessionFinished = { [weak self] result in
            if result.fanName != nil { self?.strapWatcher.fanConnected() }   // it was on, though silent
        }
        store.onChange = { [weak self] in
            guard let self else { return }
            self.strapTriggers.refresh(present: self.presentStraps)
            self.menuController?.refresh()
        }
        menuController?.onPrefsChange = { [weak self] in
            guard let self else { return }
            self.strapTriggers.refresh(present: self.presentStraps)
        }

        strapWatcher.onEvent = { [weak self] event in
            guard let self else { return }
            self.strapTriggers.handle(event, present: self.presentStraps)
        }
        strapWatcher.onFanOn = { [weak self] in
            guard let self else { return }
            self.strapTriggers.fanTurnedOn(present: self.presentStraps)
        }
        strapWatcher.onChange = { [weak self] in self?.menuController?.refresh() }
        strapWatcher.start()

        if store.profiles.isEmpty {
            profilesWindow.show()      // first launch: nothing to switch between yet
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
        strapWatcher.stop()
        sleepBlocker.setActive(false, reason: "")
    }

    private var presentStraps: Set<Int> { Set(strapWatcher.straps.map(\.antID)) }

    private func logEnvironment() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let revision = info["CF1ProfilesSourceRevision"] as? String ?? "unknown revision"
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let profiles = store.profiles.map { "\($0.name)=\($0.antID) \($0.powerMin)-\($0.powerMax)W \($0.hrMin)-\($0.hrMax)bpm" }
        log.notice("CF1 Profiles \(version, privacy: .public) (\(build, privacy: .public), \(revision, privacy: .public)) on macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion); prefs: \(self.prefs.diagnosticDescription, privacy: .public); profiles: \(profiles, privacy: .public)")
    }

    private func installSignalHandlers() {
        // SIGUSR1 – automatic switch without the menu: `pkill -USR1 -x CF1Profiles`.
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            self?.controller.runAuto(reason: "SIGUSR1")
        }
        source.resume()
        signalSources.append(source)

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume()
            signalSources.append(s)
        }
    }
}
