import AppKit
import SwiftUI

struct FoundStrap: Identifiable, Equatable {
    let antID: Int
    let rssi: Int
    var id: Int { antID }
}

/// Editing state for the Profiles window. Changes are saved only with Save.
final class ProfilesModel: ObservableObject {
    @Published var drafts: [Profile] = []
    @Published var scanning = false
    @Published var scanMessage: String?
    @Published var found: [FoundStrap] = []

    private let store: ProfileStore
    private let controller: SwitchController
    var onClose: (() -> Void)?

    init(store: ProfileStore, controller: SwitchController) {
        self.store = store
        self.controller = controller
    }

    func reload() {
        drafts = store.profiles
        found = []
        scanMessage = nil
    }

    var errors: [String] {
        var list: [String] = []
        for (i, p) in drafts.enumerated() {
            let label = p.name.isEmpty ? L("profiles.unnamed", "Profile %ld", i + 1) : p.name
            list += p.validationErrors.map { "\(label): \($0)" }
        }
        let ids = drafts.map(\.antID)
        if Set(ids).count != ids.count {
            list.append(L("profiles.error.duplicate", "Two profiles use the same ANT+ ID."))
        }
        return list
    }

    var hasChanges: Bool { drafts != store.profiles }

    func add(antID: Int = 0) {
        drafts.append(Profile(name: "", antID: antID, powerMin: 100, powerMax: 200))
    }

    func remove(_ id: UUID) {
        drafts.removeAll { $0.id == id }
    }

    func save() {
        guard errors.isEmpty else { return }
        store.profiles = drafts.map { p in
            var p = p
            p.name = p.name.trimmingCharacters(in: .whitespaces)
            return p
        }
        onClose?()
    }

    func cancel() {
        reload()
        onClose?()
    }

    func scan() {
        found = []
        scanMessage = nil
        let started = controller.scan { [weak self] result in
            guard let self else { return }
            self.scanning = false
            self.found = result.found.map { FoundStrap(antID: $0.key, rssi: $0.value) }.sorted { $0.rssi > $1.rssi }
            switch result.outcome {
            case .scanned:
                self.scanMessage = self.found.isEmpty
                    ? L("profiles.scan.none", "No strap is transmitting. Put the strap on (moisten the electrodes) and try again.")
                    : nil
            case .fanNotFound:
                self.scanMessage = L("status.fanNotFound", "Fan not found – it is off, or the phone app or the other Mac is connected to it")
            case .failed(let message):
                self.scanMessage = message
            default:
                self.scanMessage = nil
            }
        }
        scanning = started
        if !started { scanMessage = L("profiles.scan.busy", "The fan is busy – try again in a moment.") }
    }

    func owner(of antID: Int) -> String? {
        drafts.first { $0.antID == antID }.map { $0.name.isEmpty ? "?" : $0.name }
    }
}

struct ProfilesView: View {
    @ObservedObject var model: ProfilesModel

    private let numberFormat = IntegerFormatStyle<Int>.number.grouping(.never)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("profiles.intro", "Each rider has an HR strap (its ANT+ ID is shown in the CYCplus app, e.g. 204518), a power range and a heart rate range for the fan. When a strap is detected, the fan is paired with it and set to its rider's ranges."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach($model.drafts) { $profile in
                        GroupBox {
                            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                                GridRow {
                                    Text(L("profiles.name", "Name"))
                                    TextField("", text: $profile.name, prompt: Text(L("profiles.name.prompt", "e.g. Łukasz")))
                                        .gridCellColumns(3)
                                    Button(role: .destructive) { model.remove(profile.id) } label: {
                                        Image(systemName: "trash")
                                    }
                                    .help(L("profiles.delete", "Delete Profile"))
                                }
                                GridRow {
                                    Text(L("profiles.antID", "HR strap ANT+ ID"))
                                    TextField("", value: $profile.antID, format: numberFormat)
                                        .gridCellColumns(3)
                                }
                                GridRow {
                                    Text(L("profiles.icon", "Menu bar icon"))
                                    IconPicker(selection: $profile.icon)
                                        .gridCellColumns(3)
                                }
                                GridRow {
                                    Text(L("profiles.power", "Power range (W)"))
                                    TextField("", value: $profile.powerMin, format: numberFormat)
                                        .frame(width: 70)
                                    Text("–")
                                    TextField("", value: $profile.powerMax, format: numberFormat)
                                        .frame(width: 70)
                                }
                                GridRow {
                                    Text(L("profiles.hr", "Heart rate range (bpm)"))
                                    TextField("", value: $profile.hrMin, format: numberFormat)
                                        .frame(width: 70)
                                    Text("–")
                                    TextField("", value: $profile.hrMax, format: numberFormat)
                                        .frame(width: 70)
                                }
                            }
                            .padding(4)
                        }
                    }
                    if model.drafts.isEmpty {
                        Text(L("profiles.empty", "No profiles yet. Add one, or put on a strap and use Find Straps."))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 60)
                    }
                }
            }
            .frame(minHeight: 180)

            HStack {
                Button(L("profiles.add", "Add Profile")) { model.add() }
                Spacer()
                if model.scanning { ProgressView().controlSize(.small) }
                Button(L("profiles.scan", "Find Straps")) { model.scan() }
                    .disabled(model.scanning)
                    .help(L("profiles.scan.help", "Asks the fan which HR straps are transmitting (about 15 s)."))
            }

            if let message = model.scanMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            if !model.found.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("profiles.found", "Transmitting straps:")).font(.callout.bold())
                    ForEach(model.found) { strap in
                        HStack {
                            Text(L("profiles.strap", "ANT+ %ld (%ld dBm)", strap.antID, strap.rssi))
                                .monospacedDigit()
                            Spacer()
                            if let owner = model.owner(of: strap.antID) {
                                Text(L("profiles.strap.owner", "profile %@", owner)).foregroundStyle(.secondary)
                            } else {
                                Button(L("profiles.strap.add", "Add Profile")) { model.add(antID: strap.antID) }
                            }
                        }
                    }
                }
            }

            ForEach(model.errors, id: \.self) { error in
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button(L("alert.cancel", "Cancel")) { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(L("profiles.save", "Save")) { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.errors.isEmpty || !model.hasChanges)
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 500, minHeight: 380)
    }
}

/// A row of the badge symbols, plus "none".
struct IconPicker: View {
    @Binding var selection: String?

    var body: some View {
        HStack(spacing: 2) {
            choice(nil, image: "circle.slash", help: L("profiles.icon.none", "No icon"))
            ForEach(Profile.icons, id: \.self) { choice($0, image: $0, help: nil) }
        }
        .help(L("profiles.icon.help", "Shown small on the fan in the menu bar while this rider's strap is paired."))
    }

    private func choice(_ value: String?, image: String, help: String?) -> some View {
        let selected = selection == value
        return Button { selection = value } label: {
            Image(systemName: image)
                .frame(width: 22, height: 22)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help ?? "")
    }
}

final class ProfilesWindowController {
    private let model: ProfilesModel
    private var window: NSWindow?

    init(store: ProfileStore, controller: SwitchController) {
        model = ProfilesModel(store: store, controller: controller)
        model.onClose = { [weak self] in self?.window?.close() }
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ProfilesView(model: model)))
            window.title = L("profiles.title", "CF1 Profiles – Riders")
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 500, height: 580))
            window.center()
            self.window = window
        }
        if window?.isVisible != true { model.reload() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
