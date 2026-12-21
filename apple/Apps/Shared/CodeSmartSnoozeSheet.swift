import SwiftUI
import MorphCore

/// Sheet for snoozing a Morph Code thread until an exact time, with an optional instruction to run when it wakes,
/// or linking the snooze to an existing bound schedule so it resurfaces in `도착함` when it runs.
/// The snooze menu's last row opens it; a plain wake time is one click in the menu itself.
struct CodeSmartSnoozeSheet: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    @Environment(\.dismiss) private var dismiss

    private enum TimingChoice: Hashable {
        case existingSchedule(String)
        /// A row of the snooze menu, by its id.
        case preset(String)
        case custom
    }

    @State private var timing: TimingChoice
    @State private var customDate: Date
    @State private var prompt: String = ""
    @State private var title: String = ""
    @State private var showAgentOptions = false
    @State private var model: String
    @State private var effort: CodeReasoningEffort
    @State private var accessMode: CodeAccessMode
    @State private var isSaving = false

    private let existingSchedule: CodeSchedule?
    /// The snooze menu's wake times as the sheet opened. A wake with no time runs no instruction, so it is left out.
    private let presets: [CodeSnoozePreset]

    init(state: MorphAppState, thread: CodeThread) {
        self.state = state
        self.thread = thread
        let bound = state.nextActiveCodeSchedule(for: thread.id)
        self.existingSchedule = bound
        self.presets = CodeSnooze.presets(includesIndefinite: false)
        if let bound, thread.snoozedScheduleId == bound.id {
            _timing = State(initialValue: .existingSchedule(bound.id))
        } else {
            // The sheet is where an exact time is picked, so it opens on the date picker.
            _timing = State(initialValue: .custom)
        }
        let currentWake = thread.isIndefinitelySnoozed ? nil : thread.snoozedUntilDate
        _customDate = State(initialValue: currentWake.flatMap { $0 > Date() ? $0 : nil } ?? Date().addingTimeInterval(3600))
        _model = State(initialValue: thread.model.isEmpty ? state.selectedCodeModel : thread.model)
        _effort = State(initialValue: thread.reasoningEffort ?? state.selectedCodeEffort)
        _accessMode = State(initialValue: thread.accessMode ?? .defaultPermissions)
    }

    private var trimmedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isLinkingExistingSchedule: Bool {
        if case .existingSchedule = timing { return true }
        return false
    }

    private var resolvedDate: Date {
        switch timing {
        case .existingSchedule:
            return Date().addingTimeInterval(3600)
        case .preset(let id):
            // A duration counts from now, not from when the sheet opened.
            if id.hasPrefix("after:"), let fresh = CodeSnooze.presets(includesIndefinite: false).first(where: { $0.id == id }) {
                return fresh.until
            }
            return presets.first(where: { $0.id == id })?.until ?? Date().addingTimeInterval(3600)
        case .custom:
            return customDate
        }
    }

    private var canSubmit: Bool {
        guard !isSaving else { return false }
        if isLinkingExistingSchedule {
            return existingSchedule != nil
        }
        if case .custom = timing {
            return customDate > Date().addingTimeInterval(15)
        }
        return resolvedDate > Date()
    }

    private var primaryButtonTitle: String {
        if isLinkingExistingSchedule {
            return L("Snooze Until Schedule")
        }
        return trimmedPrompt.isEmpty ? L("Snooze__code") : L("Schedule & Snooze")
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    timingSection
                    if !isLinkingExistingSchedule {
                        promptSection
                        if !trimmedPrompt.isEmpty {
                            agentSection
                        }
                    } else if let schedule = existingSchedule {
                        linkedScheduleSummary(schedule)
                    }
                }
                .padding(20)
            }
            AnymorphDivider()
            HStack(spacing: 8) {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .morphPill(.plain)
                    .keyboardShortcut(.cancelAction)
                Button(primaryButtonTitle, action: submit)
                    .morphPill(.primary)
                    .disabled(!canSubmit)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .tint(AnymorphColor.fgPrimary)
        #if os(macOS)
        .frame(width: 480, height: trimmedPrompt.isEmpty ? 470 : (showAgentOptions ? 640 : 520))
        #endif
        .background(AnymorphColor.bgBase)
        .animation(AnymorphMotion.fast, value: trimmedPrompt.isEmpty)
        .animation(AnymorphMotion.fast, value: showAgentOptions)
        .animation(AnymorphMotion.fast, value: timing)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Snooze & Schedule Wakeup"))
                .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
            Text(thread.title)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .lineLimit(1)
        }
    }

    private var timingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("When should this thread return to Review?"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 8)], alignment: .leading, spacing: 8) {
                if let schedule = existingSchedule {
                    timingChip(
                        label: L("Next Scheduled Run"),
                        detail: MorphCodeScheduledView.runTime(schedule.nextRunAt),
                        icon: "clock.badge.checkmark",
                        choice: .existingSchedule(schedule.id)
                    )
                }
                ForEach(presets) { preset in
                    timingChip(label: preset.label, detail: preset.detail, icon: preset.symbol, choice: .preset(preset.id))
                }
                timingChip(label: L("Pick Date & Time"), icon: "calendar", choice: .custom)
            }
            if case .custom = timing {
                MorphSettingsGroup("") {
                    MorphSettingsRow(L("Wakeup Time")) {
                        EmptyView()
                    } trailing: {
                        DatePicker(
                            L("Wakeup Time"),
                            selection: $customDate,
                            in: Date().addingTimeInterval(60)...,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        .labelsHidden()
                        .fixedSize()
                        .tint(AnymorphColor.fgPrimary)
                    }
                }
            }
        }
    }

    private func timingChip(label: String, detail: String? = nil, icon: String, choice: TimingChoice) -> some View {
        let selected = timing == choice
        return Button {
            timing = choice
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .anymorphText(.footnote, weight: .emphasis, color: selected ? AnymorphColor.fgInverse : AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .anymorphText(.caption, weight: .base, color: selected ? AnymorphColor.fgInverse.opacity(0.8) : AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(selected ? AnymorphColor.fgInverse : AnymorphColor.fgSecondary)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(selected ? AnymorphColor.bgInverse : AnymorphColor.bgGrouped)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .strokeBorder(selected ? Color.clear : AnymorphColor.strokeBase, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.morphPlain)
    }

    private func linkedScheduleSummary(_ schedule: CodeSchedule) -> some View {
        MorphSettingsGroup(L("Linked Schedule"), footnote: L("This thread stays hidden until the schedule runs and then reappears in Review with the result.")) {
            MorphSettingsRow(schedule.title, detail: MorphCodeScheduledView.runTime(schedule.nextRunAt)) {
                EmptyView()
            } trailing: {
                Text(CodeScheduleCadence.shortLabel(for: schedule))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
        }
    }

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("Run an instruction on wakeup (optional)"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                Spacer()
                if !trimmedPrompt.isEmpty {
                    Text(L("One-time schedule"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                }
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $prompt)
                    .font(AnymorphFonts.font(.callout, weight: .base))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .accessibilityLabel(L("Instructions"))
                if prompt.isEmpty {
                    Text(L("Leave blank to just revisit later, or add an instruction (e.g., Check PR comments and CI status) to run automatically when it wakes."))
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgQuaternary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 96)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                    .fill(AnymorphColor.bgGrouped)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous)
                    .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
            )
        }
    }

    private var agentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                showAgentOptions.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showAgentOptions ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgTertiary)
                    Text(L("Execution Settings"))
                        .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                    Text("· \(CodeModelMenu.name(of: model, in: state.availableCodeModels)) · \(accessMode.label)")
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.morphPlain)

            if showAgentOptions {
                MorphSettingsGroup("") {
                    MorphSettingsRow(L("Model")) {
                        EmptyView()
                    } trailing: {
                        let options = state.availableCodeModels
                        let sections = CodeModelMenu.sections(options, selection: model)
                        MorphPopupButton(
                            CodeModelMenu.name(of: model, in: options),
                            brand: CodeModelMenu.current(model, in: options).flatMap(MorphBrand.init(codeModel:)),
                            menuWidth: 280,
                            name: "smart-snooze-model"
                        ) {
                            MorphCodeModelRows(sections: sections, selection: model) { id in
                                model = id
                                effort = state.preferredCodeEffort(for: id, in: state.availableCodeModels)
                            }
                            MorphCodeMoreModels(groups: sections.more, selection: model) { id in
                                model = id
                                effort = state.preferredCodeEffort(for: id, in: state.availableCodeModels)
                            }
                        }
                    }
                    let efforts = CodeModelMenu.efforts(of: model, in: state.availableCodeModels)
                    if !efforts.isEmpty {
                        MorphSettingsRow(L("Reasoning")) {
                            EmptyView()
                        } trailing: {
                            MorphPopupButton(effort.label, menuWidth: 240) {
                                MorphEffortRows(selection: effort, levels: efforts) { option in
                                    effort = option
                                }
                            }
                        }
                    }
                    MorphSettingsRow(L("Permissions")) {
                        EmptyView()
                    } trailing: {
                        MorphPopupButton(accessMode.label, menuWidth: 280) {
                            MorphAccessModeRows(selection: accessMode) { option in
                                accessMode = option
                            }
                        }
                    }
                }
            }
        }
    }

    private func submit() {
        isSaving = true
        Task {
            let ok: Bool
            switch timing {
            case .existingSchedule(let scheduleId):
                if let schedule = existingSchedule, schedule.id == scheduleId {
                    await state.snoozeCodeThreadUntilSchedule(id: thread.id, schedule: schedule)
                    ok = true
                } else {
                    ok = false
                }
            default:
                let untilISO = MorphPalette.isoString(from: resolvedDate)
                if trimmedPrompt.isEmpty {
                    await state.snoozeCodeThread(id: thread.id, until: untilISO)
                    ok = true
                } else {
                    let input = CodeThreadSnoozeInput(
                        until: untilISO,
                        prompt: trimmedPrompt,
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : title.trimmingCharacters(in: .whitespacesAndNewlines),
                        timezone: TimeZone.current.identifier,
                        model: model,
                        reasoningEffort: effort,
                        accessMode: accessMode,
                        reviewOnRun: true
                    )
                    ok = await state.smartSnoozeCodeThread(threadId: thread.id, input: input)
                }
            }
            isSaving = false
            if ok {
                dismiss()
            }
        }
    }
}
