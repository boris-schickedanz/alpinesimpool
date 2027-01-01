#if os(macOS)
import AlpineSimPoolCore
import SwiftUI

struct SlotDraft: Identifiable {
    var slot: Slot
    var isNew: Bool
    var id: String { isNew ? "" : slot.id }

    static func new() -> SlotDraft {
        let profile = SlimProfile(name: "custom", mode: "on", except: ["widgets"])
        return SlotDraft(slot: Slot(id: "", slug: "", deviceType: "", deviceName: "", runtime: "iOS", runtimeName: "iOS", count: 1, profile: profile), isNew: true)
    }
}

/// Adds or changes one configuration of the pool.
struct SlotEditorView: View {
    @Environment(DashboardModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var slot: Slot
    @State private var options: DeviceOptions?
    @State private var optionsError = ""
    @State private var isSaving = false
    @State private var saveError = ""
    private let original: SlotDraft

    init(draft: SlotDraft) {
        original = draft
        _slot = State(initialValue: draft.slot)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(original.isNew ? "New configuration" : "Edit \(slot.id)")
                .font(Alpine.font(.semibold, 20)).tracking(-0.3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .frame(height: 56)
            Rule()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if original.isNew {
                        FormRow("Name") {
                            TextField("Name", text: $slot.id, prompt: Text("phone-17-lean").foregroundStyle(Alpine.tertiary))
                                .font(Alpine.mono()).alpineField().frame(width: 240)
                        }
                    }
                    FormRow("Device") {
                        AlpineMenu(title: "Device", options: (slot.deviceType.isEmpty ? [("", "Choose…")] : []) + deviceTypes.map { ($0, $0) }, selection: $slot.deviceType)
                            .frame(width: 240)
                    }
                    FormRow("iOS") {
                        AlpineMenu(title: "iOS", options: [("iOS", "Newest installed")] + runtimes.map { ($0, $0) }, selection: $slot.runtime)
                            .frame(width: 240)
                    }
                    FormRow("Keep warm") {
                        Text("\(slot.count)").font(Alpine.mono(13, .semibold))
                        Stepper("Keep warm", value: $slot.count, in: 0...max(model.fleet?.capacity ?? 1, slot.count)).labelsHidden()
                    }
                    if !optionsError.isEmpty {
                        FormNote("Could not list the installed devices: \(optionsError)", tone: Alpine.limit)
                    }
                    FormRow("Slimming") {
                        AlpineSegments(title: "Slimming", options: [("on", "On"), ("auto", "Auto"), ("off", "Off")], selection: $slot.profile.mode)
                            .frame(width: 240)
                    }
                    FormNote(slimmingNote, tone: Alpine.secondary)
                    if slot.profile.mode != "off" {
                        Text("Services to keep").alpineLabel().accessibilityAddTraits(.isHeader)
                            .padding(.top, 20).padding(.bottom, 8)
                        Rule(color: Alpine.separator)
                        ForEach(DaemonCatalog.categories, id: \.id) { category in
                            FormRow(category.name) {
                                Toggle(category.name, isOn: keeps(category.id))
                                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Alpine.mist)
                                    .disabled(slot.profile.mode == "auto" && category.id == "widgets")
                            }
                            .help(category.downside)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            Rule()
            HStack(spacing: 8) {
                Text(message)
                    .font(Alpine.font(.regular, 12))
                    .foregroundStyle(problem == nil && saveError.isEmpty ? Alpine.secondary : Alpine.limit)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button(isSaving ? "Close" : "Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(AlpineButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(isSaving ? "Saving…" : "Save") { save() }
                    .buttonStyle(AlpineButtonStyle(isPrimary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving || problem != nil || slot.deviceType.isEmpty || (!original.isNew && slot == original.slot))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 520, height: 640)
        .background(Alpine.background)
        .foregroundStyle(Alpine.ink)
        .tint(Alpine.ink)
        .task {
            do { options = try await model.deviceOptions() } catch { optionsError = "\(error)" }
        }
        .onChange(of: slot.deviceType) {
            if !runtimes(for: slot.deviceType).contains(slot.runtime) { slot.runtime = "iOS" }
        }
    }

    /// The configured values stay selectable when they are not installed here.
    private var deviceTypes: [String] {
        let installed = options?.deviceTypes ?? []
        let current = original.slot.deviceType
        return current.isEmpty || installed.contains(current) ? installed : [current] + installed
    }

    private var runtimes: [String] {
        let installed = runtimes(for: slot.deviceType)
        return slot.runtime == "iOS" || installed.contains(slot.runtime) ? installed : [slot.runtime] + installed
    }

    private func runtimes(for deviceType: String) -> [String] {
        (options?.runtimes ?? []).filter { $0.deviceTypes.contains(deviceType) }.map(\.name)
    }

    private func keeps(_ category: String) -> Binding<Bool> {
        Binding {
            slot.profile.effectiveExcept().contains(category)
        } set: { keep in
            slot.profile.except.removeAll { $0 == category }
            if keep { slot.profile.except.append(category) }
        }
    }

    private var slimmingNote: String {
        let kept = slot.profile.keep.isEmpty ? "" : " Also kept: \(slot.profile.keep.joined(separator: ", "))."
        switch slot.profile.mode {
        case "off": return "Stock simulator; all iOS system daemons stay enabled."
        case "auto": return "Disables all cataloged daemons except enabled categories below. Widgets stay enabled." + kept
        default: return "Disables all cataloged daemons except enabled categories below." + kept
        }
    }

    private var message: String {
        if isSaving { return "Applying changes (idle simulators may reboot). Safe to close." }
        return problem ?? (saveError.isEmpty ? effect : saveError)
    }

    private var effect: String {
        if original.isNew { return "Saved to configuration. Click Start to boot." }
        if slot.deviceType != original.slot.deviceType || slot.runtime != original.slot.runtime {
            return "Idle simulators shut down now; active leases shut down on release. Click Start to boot replacements."
        }
        return "Applies immediately to idle simulators (reboots on profile change) and to active leases on release."
    }

    private var problem: String? {
        guard original.isNew, !slot.id.isEmpty else { return original.isNew ? "Give it a name." : nil }
        if slot.id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) == nil {
            return "The name may only contain letters, digits, - and _."
        }
        if (model.fleet?.slots ?? []).contains(where: { $0.id == slot.id || $0.slug == slot.id }) {
            return "\(slot.id) is already taken."
        }
        return nil
    }

    private func save() {
        var saved = slot
        if original.isNew { saved.slug = saved.id }
        if saved.deviceType != original.slot.deviceType { saved.deviceName = saved.deviceType }
        if original.isNew || saved.runtime != original.slot.runtime || saved.deviceType != original.slot.deviceType {
            saved.runtimeName = saved.runtime == "iOS" ? runtimes(for: saved.deviceType).first ?? "iOS" : saved.runtime
        }
        isSaving = true
        saveError = ""
        Task {
            do {
                try await model.save(saved, create: original.isNew)
                dismiss()
            } catch {
                saveError = "\(error)"
            }
            isSaving = false
        }
    }
}
#endif
