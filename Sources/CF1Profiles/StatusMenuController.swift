import AppKit

/// Menu bar icon and its menu.
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let controller: SwitchController
    private let store: ProfileStore
    private let prefs: Preferences
    private let straps: StrapWatcher
    private let loginItem: LoginItemController
    var onPrefsChange: (() -> Void)?
    private let onShowProfiles: () -> Void
    private let onQuit: () -> Void
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private weak var loginMenuItem: NSMenuItem?

    init(controller: SwitchController, store: ProfileStore, prefs: Preferences, straps: StrapWatcher,
         loginItem: LoginItemController,
         onShowProfiles: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.controller = controller
        self.store = store
        self.prefs = prefs
        self.straps = straps
        self.loginItem = loginItem
        self.onShowProfiles = onShowProfiles
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        refresh()
    }

    func refresh() {
        updateIcon()
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateLoginMenuItem()
    }

    // MARK: - Icon

    /// The fan is on: it advertises, or one of our sessions is talking to it.
    private var fanOn: Bool { straps.isFanOn || controller.isBusy }

    /// Off: a dimmed fan. On: the fan with the badge of the rider set on it ("?" for a strap without a
    /// profile). While checking: the fan with an "A" badge. After a problem: a warning sign.
    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let description = L("icon.description", "CF1 Profiles")
        var image: NSImage?
        var dimmed = false
        switch controller.state {
        case .running, .waitingToRetry:
            image = NSImage(systemSymbolName: "fan.badge.automatic", accessibilityDescription: description)
        case .idle:
            if !fanOn {
                dimmed = true
                image = MenuBarIcon.image(badge: nil, description: description)
            } else if let r = controller.lastResult, isProblem(r) {
                image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: description)
            } else {
                image = MenuBarIcon.image(badge: riderBadge, description: description)
            }
        }
        if image == nil { image = MenuBarIcon.image(badge: nil, description: description) }
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = dimmed
        button.title = image == nil ? "F1" : ""
        button.toolTip = [description, fanStateText, currentProfileText].compactMap { $0 }.joined(separator: " – ")
    }

    /// Badge of the rider whose strap is paired in the fan, as far as this Mac knows.
    private var riderBadge: String? {
        guard let id = controller.lastResult?.pairedAntID else { return nil }
        guard let profile = store.profile(antID: id) else { return "questionmark" }
        return profile.icon
    }

    private var fanStateText: String {
        fanOn ? L("fan.on", "Fan on")
              : L("fan.off", "Fan off or connected to another device")
    }

    /// "Fan not found" is a problem only while the fan advertises (on and free, yet we could not
    /// connect). While it is silent it is off, or the other Mac or the phone app is connected to it.
    private func isProblem(_ r: SessionResult) -> Bool {
        switch r.outcome {
        case .failed, .pairFailed: return true
        case .fanNotFound: return straps.isFanOn
        default: return false
        }
    }

    // MARK: - Menu

    private func rebuildMenu() {
        menu.removeAllItems()

        menu.addItem(infoItem(statusText))
        menu.addItem(infoItem(fanStateText, small: true))
        for line in detailLines {
            menu.addItem(infoItem(line, small: true))
        }
        menu.addItem(infoItem(strapsLine, small: true))

        menu.addItem(.separator())

        let detect = NSMenuItem(title: L("menu.detect", "Detect Rider Now"), action: #selector(detect), keyEquivalent: "d")
        detect.target = self
        detect.isEnabled = !controller.isBusy && !store.profiles.isEmpty
        menu.addItem(detect)

        let switchItem = NSMenuItem(title: L("menu.switchTo", "Switch To"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for profile in store.profiles {
            let item = NSMenuItem(title: profile.summary, action: #selector(switchTo(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = profile.id
            item.image = profile.icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            item.isEnabled = !controller.isBusy
            item.state = controller.lastResult?.pairedAntID == profile.antID ? .on : .off
            submenu.addItem(item)
        }
        if store.profiles.isEmpty {
            submenu.addItem(infoItem(L("menu.noProfiles", "No profiles yet")))
        }
        switchItem.submenu = submenu
        menu.addItem(switchItem)

        let profiles = NSMenuItem(title: L("menu.profiles", "Profiles…"), action: #selector(showProfiles), keyEquivalent: ",")
        profiles.target = self
        menu.addItem(profiles)

        menu.addItem(.separator())

        let auto = NSMenuItem(title: L("menu.autoSwitch", "Switch Automatically"),
                              action: #selector(toggleAutoSwitch), keyEquivalent: "")
        auto.target = self
        auto.state = prefs.autoSwitch ? .on : .off
        auto.toolTip = L("menu.autoSwitch.help",
            "Checks the fan when a rider's strap is put on or taken off, and when the fan is turned on. A connected strap is never replaced.")
        menu.addItem(auto)

        let sleep = NSMenuItem(title: L("menu.preventSleep", "Keep the Mac Awake While a Strap Is Worn"),
                               action: #selector(togglePreventSleep), keyEquivalent: "")
        sleep.target = self
        sleep.state = prefs.preventSleep ? .on : .off
        menu.addItem(sleep)

        let login = NSMenuItem(title: L("menu.launchAtLogin", "Launch at Login"),
                               action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        menu.addItem(login)
        loginMenuItem = login
        updateLoginMenuItem()

        menu.addItem(.separator())

        let quit = NSMenuItem(title: L("menu.quit", "Quit CF1 Profiles"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private var strapsLine: String {
        let list = straps.straps
        guard !list.isEmpty else { return L("straps.none", "No heart rate strap transmitting") }
        let names = list.map { strap -> String in
            let name = store.profile(antID: strap.antID)?.name ?? String(strap.antID)
            return L("straps.item", "%@ (%ld dBm)", name, strap.rssi)
        }
        return L("straps.list", "Straps transmitting: %@", names.joined(separator: ", "))
    }

    private var currentProfileText: String? {
        guard let r = controller.lastResult, let id = r.pairedAntID else { return nil }
        return store.profile(antID: id)?.name ?? String(id)
    }

    private var statusText: String {
        switch controller.state {
        case .running(let phase):
            switch phase {
            case .idle, .connecting: return L("status.connecting", "Connecting to the fan…")
            case .handshake: return L("status.reading", "Reading the fan's settings…")
            case .searching: return L("status.searching", "Looking for HR straps…")
            case .pairing: return L("status.pairing", "Pairing the HR strap…")
            case .applyingRanges: return L("status.ranges", "Setting the rider's ranges…")
            case .done: return L("status.done", "Done")
            }
        case .waitingToRetry(let attempt, let max):
            if controller.lastResult?.outcome == .fanNotFound {
                return L("status.retryFan", "Fan busy or off – retrying (%ld/%ld)", attempt, max)
            }
            return L("status.retry", "No strap transmitting yet – retrying (%ld/%ld)", attempt, max)
        case .idle:
            guard let r = controller.lastResult else {
                return store.profiles.isEmpty
                    ? L("status.noProfiles", "Add profiles to get started")
                    : L("status.ready", "Ready")
            }
            let name = currentProfileText ?? "?"
            switch r.outcome {
            case .unchanged: return L("status.unchanged", "Fan: %@ (no change needed)", name)
            case .switched: return L("status.switched", "Fan switched to %@", name)
            case .noStrapFound: return L("status.noStrap", "No known strap is transmitting – kept %@", name)
            case .pairFailed(let id): return L("status.pairFailed", "The fan did not connect to strap %ld", id)
            case .strapNotTransmitting(let id):
                let rider = store.profile(antID: id)?.name ?? String(id)
                return L("status.strapNotTransmitting", "%@'s strap is not transmitting – put it on, then switch again", rider)
            case .scanned: return L("status.ready", "Ready")
            case .checked:
                return r.pairedAntID == nil
                    ? L("status.checkedNone", "No HR strap is paired in the fan")
                    : L("status.checked", "Fan set to %@", name)
            case .fanNotFound: return L("status.fanNotFound", "Fan not found – it is off, or the phone app or the other Mac is connected to it")
            case .failed(let message): return "⚠︎ \(message)"
            }
        }
    }

    private var detailLines: [String] {
        guard case .idle = controller.state, let r = controller.lastResult else { return [] }
        var lines: [String] = []
        if let profile = r.profile {
            if r.power == .unknownFanState || r.hr == .unknownFanState {
                lines.append(L("detail.rangesUnknown", "Ranges unchanged: the fan did not report its settings"))
            } else {
                let power = L("detail.power", "power %ld–%ld W", profile.powerMin, profile.powerMax)
                let hr = L("detail.hr", "heart rate %ld–%ld bpm", profile.hrMin, profile.hrMax)
                for (text, outcome) in [(power, r.power), (hr, r.hr)] {
                    switch outcome {
                    case .applied: lines.append(L("detail.rangeApplied", "Set %@", text))
                    case .alreadySet: lines.append(L("detail.rangeSet", "Already set: %@", text))
                    case .noConfirmation: lines.append(L("detail.rangeNoConfirm", "⚠︎ Sent %@, the fan did not confirm it", text))
                    case .differs: lines.append(L("detail.rangeDiffers", "⚠︎ Not set on the fan: %@", text))
                    case .notNeeded, .unknownFanState: break
                    }
                }
            }
        }
        if r.pairedAntID != nil, !r.pairedConnected, r.outcome != .noStrapFound, r.outcome != .checked {
            lines.append(L("detail.notConnected", "The strap is paired but not transmitting yet"))
        }
        if let date = controller.lastResultDate {
            let f = DateFormatter()
            f.timeStyle = .short
            f.dateStyle = .none
            lines.append(L("detail.time", "Checked at %@", f.string(from: date)))
        }
        return lines
    }

    private func updateLoginMenuItem() {
        guard let item = loginMenuItem else { return }
        item.state = loginItem.isOn ? .on : (loginItem.isPending ? .mixed : .off)
        item.toolTip = loginItem.isPending
            ? L("menu.launchAtLogin.pending", "Waiting for approval in System Settings → General → Login Items")
            : nil
    }

    private func infoItem(_ title: String, small: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if small {
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }
        return item
    }

    // MARK: - Actions

    @objc private func detect() {
        controller.runAuto(reason: "menu")
    }

    @objc private func switchTo(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let profile = store.profile(id: id) else { return }
        controller.force(profile)
    }

    @objc private func showProfiles() {
        onShowProfiles()
    }

    @objc private func toggleAutoSwitch() {
        prefs.autoSwitch.toggle()
        refresh()
    }

    @objc private func togglePreventSleep() {
        prefs.preventSleep.toggle()
        onPrefsChange?()
        refresh()
    }

    @objc private func toggleLaunchAtLogin() {
        switch loginItem.toggle() {
        case .enabled, .disabled:
            break
        case .needsApproval:
            let alert = NSAlert()
            alert.messageText = L("alert.loginApproval.title", "Approval Required")
            alert.informativeText = L("alert.loginApproval.text",
                "To launch CF1 Profiles at login, allow it in System Settings → General → Login Items.")
            alert.addButton(withTitle: L("alert.openSettings", "Open System Settings"))
            alert.addButton(withTitle: L("alert.cancel", "Cancel"))
            if runAlert(alert) == .alertFirstButtonReturn {
                loginItem.openSystemSettings()
            }
        case .failed(let message):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("alert.loginError.title", "Could Not Change Launch at Login")
            alert.informativeText = message
            alert.addButton(withTitle: L("alert.ok", "OK"))
            runAlert(alert)
        }
        updateLoginMenuItem()
    }

    /// The app has no Dock icon (LSUIElement), so it must be activated for the alert to come to the front.
    @discardableResult
    private func runAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    @objc private func quit() {
        onQuit()
    }
}
