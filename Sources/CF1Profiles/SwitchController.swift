import AppKit
import os

enum Log {
    static let subsystem = "local.CF1Profiles"
}

/// Runs fan sessions one at a time, retries the automatic switch while a training app is starting
/// up and nobody has put a strap on yet, and keeps the last result for the menu.
final class SwitchController {
    enum State: Equatable {
        case idle
        case running(FanSession.Phase)
        case waitingToRetry(attempt: Int)
    }

    private(set) var state = State.idle { didSet { onChange?() } }
    private(set) var lastResult: SessionResult? { didSet { onChange?() } }
    private(set) var lastResultDate: Date?
    var onChange: (() -> Void)?

    static let retryInterval: TimeInterval = 30
    static let maxRetries = 10
    /// Strap events are coalesced: putting a strap on can be followed by the other being taken off.
    static let requestDelay: TimeInterval = 5

    private let log = Logger(subsystem: Log.subsystem, category: "Switch")
    private let makeTransport: () -> FanTransport
    private let store: ProfileStore
    private let scheduler: Scheduler
    private let timing: SessionTiming
    private var session: FanSession?
    private var retryTimer: Cancellable?
    private var scanCompletion: ((SessionResult) -> Void)?
    private var pending: (reason: String, retry: Bool)?
    private var pendingTimer: Cancellable?

    init(store: ProfileStore, scheduler: Scheduler = MainQueueScheduler(), timing: SessionTiming = SessionTiming(),
         makeTransport: @escaping () -> FanTransport) {
        self.store = store
        self.scheduler = scheduler
        self.timing = timing
        self.makeTransport = makeTransport
    }

    var isBusy: Bool {
        if case .running = state { return true }
        return false
    }

    /// Automatic switch. With `retry`, tries again every 30 s (up to 10 times) while no known strap transmits.
    func runAuto(reason: String, retry: Bool = false) {
        log.notice("Automatic switch: \(reason, privacy: .public)")
        run(.auto, attempt: retry ? 1 : 0)
    }

    /// Automatic switch requested by an event (a strap put on or taken off). Requests within
    /// `requestDelay` are merged; a request arriving while a session runs is carried out after it.
    func requestAuto(reason: String, retry: Bool) {
        if let p = pending {
            pending = ("\(p.reason); \(reason)", p.retry || retry)
        } else {
            pending = (reason, retry)
        }
        schedulePending()
    }

    private func schedulePending() {
        pendingTimer?.cancel()
        pendingTimer = scheduler.after(Self.requestDelay) { [weak self] in self?.firePending() }
    }

    private func firePending() {
        pendingTimer = nil
        guard session == nil, let p = pending else { return }   // a running session fires it when it ends
        pending = nil
        runAuto(reason: p.reason, retry: p.retry)
    }

    func force(_ profile: Profile) {
        log.notice("Switch to \(profile.name, privacy: .public)")
        run(.force(profile), attempt: 0)
    }

    /// Lists the straps that are transmitting (used when adding a profile).
    /// Returns false when another session is running.
    @discardableResult
    func scan(completion: @escaping (SessionResult) -> Void) -> Bool {
        guard session == nil else { return false }
        scanCompletion = completion
        run(.scan, attempt: 0)
        return true
    }

    /// Stops retries (e.g. the training app quit) and any running session.
    func stop() {
        retryTimer?.cancel()
        retryTimer = nil
        session?.cancel()
        if case .waitingToRetry = state { state = .idle }
    }

    private func run(_ mode: SessionMode, attempt: Int) {
        guard session == nil else {
            log.info("A session is already running – request ignored")
            return
        }
        retryTimer?.cancel()
        retryTimer = nil
        let profiles = store.profiles
        let session = FanSession(transport: makeTransport(), profiles: profiles, mode: mode,
                                 scheduler: scheduler, timing: timing)
        self.session = session
        session.onLog = { [weak self] text in self?.log.info("\(text, privacy: .public)") }
        session.onPhase = { [weak self] phase in
            if phase != .done { self?.state = .running(phase) }
        }
        session.onFinish = { [weak self] result in
            self?.finished(result, mode: mode, attempt: attempt)
        }
        session.start()
    }

    private func finished(_ result: SessionResult, mode: SessionMode, attempt: Int) {
        session = nil
        lastResultDate = Date()
        log.notice("Result: \(String(describing: result.outcome), privacy: .public), power \(String(describing: result.power), privacy: .public), paired \(result.pairedAntID.map(String.init) ?? "-", privacy: .public)")

        if mode == .scan {
            let completion = scanCompletion
            scanCompletion = nil
            completion?(result)
        } else {
            lastResult = result
        }

        let retryable = result.outcome == .noStrapFound || result.outcome == .fanNotFound
        if mode == .auto, attempt > 0, retryable, attempt < Self.maxRetries {
            state = .waitingToRetry(attempt: attempt)
            retryTimer = scheduler.after(Self.retryInterval) { [weak self] in
                self?.run(.auto, attempt: attempt + 1)
            }
        } else {
            state = .idle
        }
        if pending != nil, pendingTimer == nil { schedulePending() }
    }
}

/// Turns strap events into automatic switches and keeps the Mac awake while a known strap is worn.
final class StrapTriggers {
    private let prefs: Preferences
    private let store: ProfileStore
    private let controller: SwitchController
    private let setSleepBlocked: (Bool) -> Void
    private let log = Logger(subsystem: Log.subsystem, category: "Straps")

    init(prefs: Preferences, store: ProfileStore, controller: SwitchController,
         setSleepBlocked: @escaping (Bool) -> Void) {
        self.prefs = prefs
        self.store = store
        self.controller = controller
        self.setSleepBlocked = setSleepBlocked
    }

    /// `present`: ANT+ IDs of all straps heard right now (after the event).
    func handle(_ event: StrapPresence.Event, present: Set<Int>) {
        refresh(present: present)
        guard prefs.autoOnStrap else { return }
        let known = Set(store.profiles.map(\.antID))
        switch event {
        case .appeared(let id) where known.contains(id):
            // The fan may still be off, or not hear the strap yet: keep trying for a few minutes.
            controller.requestAuto(reason: "strap \(id) put on", retry: true)
        case .disappeared(let id) where known.contains(id) && !present.isDisjoint(with: known):
            // Someone else's strap is still on: the fan may have to move to it.
            controller.requestAuto(reason: "strap \(id) taken off", retry: false)
        default:
            break
        }
    }

    /// Sleep is blocked while a strap with a profile is transmitting.
    func refresh(present: Set<Int>) {
        let known = Set(store.profiles.map(\.antID))
        setSleepBlocked(prefs.preventSleep && !present.isDisjoint(with: known))
    }
}

/// Starts the automatic switch when a training app (MyWhoosh by default) is launched.
final class AppLaunchWatcher {
    private let prefs: Preferences
    private let controller: SwitchController
    private var observers: [NSObjectProtocol] = []

    init(prefs: Preferences, controller: SwitchController) {
        self.prefs = prefs
        self.controller = controller
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let self, self.prefs.autoOnAppLaunch, let app = self.triggerApp(note) else { return }
            self.controller.runAuto(reason: "\(app) launched", retry: true)
        })
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                            object: nil, queue: .main) { [weak self] note in
            guard let self, self.triggerApp(note) != nil else { return }
            self.controller.stop()
        })
    }

    /// The training app is already running when CF1 Profiles starts (e.g. launched after it).
    var isTriggerAppRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier.map(prefs.triggerApps.contains) ?? false
        }
    }

    private func triggerApp(_ note: Notification) -> String? {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier, prefs.triggerApps.contains(id) else { return nil }
        return app.localizedName ?? id
    }
}
