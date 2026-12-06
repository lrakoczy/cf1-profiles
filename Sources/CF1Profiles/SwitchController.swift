import AppKit
import os

enum Log {
    static let subsystem = "local.CF1Profiles"
}

/// Runs fan sessions one at a time, retries the automatic switch while the fan is not reachable yet
/// or does not hear a strap yet, and keeps the last result for the menu.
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
    /// Every finished session, including scans and failed reads (lastResult keeps only some).
    var onSessionFinished: ((SessionResult) -> Void)?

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
    private var pending: (reason: String, retry: Bool, readOnly: Bool)?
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
            pending = ("\(p.reason); \(reason)", p.retry || retry, false)
        } else {
            pending = (reason, retry, false)
        }
        schedulePending()
    }

    /// Reads what is set on the fan (paired strap, ranges) without changing anything. Merged like
    /// `requestAuto`; an automatic switch requested meanwhile reads the fan anyway.
    func requestRead(reason: String) {
        if let p = pending {
            pending = ("\(p.reason); \(reason)", p.retry, p.readOnly)
        } else {
            pending = (reason, false, true)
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
        if p.readOnly {
            log.notice("Reading the fan: \(p.reason, privacy: .public)")
            run(.read, attempt: 0)
        } else {
            runAuto(reason: p.reason, retry: p.retry)
        }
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

    /// Stops retries and any running session (the app quits).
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
        log.notice("Result: \(String(describing: result.outcome), privacy: .public), power \(String(describing: result.power), privacy: .public), paired \(result.pairedAntID.map(String.init) ?? "-", privacy: .public)")

        if mode == .scan {
            let completion = scanCompletion
            scanCompletion = nil
            completion?(result)
        } else if mode == .read, result.outcome != .checked {
            // The phone app may be connected: keep showing what we knew.
        } else {
            lastResultDate = Date()
            lastResult = result
        }
        onSessionFinished?(result)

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
        guard prefs.autoSwitch else { return }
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

    /// The fan was just turned on: if a rider is already wearing a strap, make sure the fan uses it
    /// (and that rider's ranges) instead of waiting for a strap to be put on or taken off.
    /// Otherwise just read what is set on the fan, so the menu bar shows the right rider (the other
    /// Mac or the CYCplus app may have changed it).
    func fanTurnedOn(present: Set<Int>) {
        let known = Set(store.profiles.map(\.antID))
        if prefs.autoSwitch, !present.isDisjoint(with: known) {
            controller.requestAuto(reason: "fan turned on", retry: true)
        } else {
            controller.requestRead(reason: "fan turned on")
        }
    }

    /// Sleep is blocked while a strap with a profile is transmitting.
    func refresh(present: Set<Int>) {
        let known = Set(store.profiles.map(\.antID))
        setSleepBlocked(prefs.preventSleep && !present.isDisjoint(with: known))
    }
}
