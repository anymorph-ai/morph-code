import SwiftUI
import MorphCore

/// 예약됨's main area: the task picked in the sidebar, the way ChatGPT shows a scheduled task's conversation. Its
/// prompt sits as the member's request, then when it runs next, a card to edit it, and the runs it made.
struct MorphCodeScheduledView: View {
    @Bindable var state: MorphAppState
    var topInset: CGFloat = 0

    var body: some View {
        Group {
            if let schedule = state.selectedCodeSchedule {
                CodeScheduleDetail(state: state, schedule: schedule, topInset: topInset)
                    .id(schedule.id)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            MorphTileIcon("clock", size: 44)
            Text(L("No Scheduled Tasks"))
                .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
            Text(L("Set recurring instructions like daily checks or weekly cleanups, and the agent will run them on schedule."))
                .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button {
                state.editCodeSchedule()
            } label: {
                Label(L("New Thread__v3"), systemImage: "plus")
            }
            .morphPill(.primary)
            .padding(.top, 4)
        }
        .padding(.top, topInset)
        .padding(.horizontal, 24)
    }

    /// "오늘 09:00", "내일 09:00", "어제 18:00" or "12월 3일 (목) 09:00", in this device's time zone.
    static func runTime(_ iso: String?) -> String? {
        MorphPalette.scheduledRunTime(iso)
    }

    /// When a task runs next, for the 예약됨 list: today and tomorrow with the time, a later day by its date alone,
    /// such as "12월 4일 (금)".
    static func runDay(_ iso: String?) -> String? {
        MorphPalette.scheduledRunDay(iso)
    }
}

/// One task as a conversation: the day it was made, its prompt, when it runs next, its card, then its runs.
private struct CodeScheduleDetail: View {
    @Bindable var state: MorphAppState
    let schedule: CodeSchedule
    let topInset: CGFloat
    @State private var showsFullPrompt = false
    @State private var showsAllRuns = false
    /// The task waiting for the member to confirm its deletion.
    @State private var schedulePendingDelete: CodeSchedule?
    @State private var isStartingRun = false

    /// Runs the list shows before 더 보기.
    private static let shownRuns = 5

    /// A run as the list shows it. Only the newest run in a thread carries the thread's live status and unread dot.
    private struct RunRow: Identifiable {
        let run: CodeScheduleRun
        let thread: CodeThread?
        let isNewestInThread: Bool

        var id: String { run.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let made = MorphCodeScheduledView.runTime(schedule.createdAt) {
                    Text(made)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .frame(maxWidth: .infinity)
                }
                prompt
                Text(nextRunLine)
                    .anymorphText(.reading, weight: .base, color: AnymorphColor.fgPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                card
                runs
            }
            .frame(maxWidth: MorphCodeWorkspaceView.columnWidth, alignment: .leading)
            .padding(.horizontal, MorphCodeWorkspaceView.horizontalPadding)
            .padding(.top, 24 + topInset)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .morphDialog(item: $schedulePendingDelete) { schedule in
            MorphDialogContent(
                title: L("Delete Scheduled Task?"),
                message: L("“%@” will no longer run. Threads from previous runs will remain in your project list.", schedule.title),
                confirmTitle: L("Remove"),
                isDestructive: true
            ) { _ in
                await state.deleteCodeSchedule(schedule)
            }
        }
    }

    /// The task's prompt as the member's request, folded after ten lines.
    private var prompt: some View {
        let isLong = schedule.prompt.count > 400 || schedule.prompt.split(separator: "\n").count > 10
        return VStack(alignment: .trailing, spacing: 6) {
            CodeRequestBubble(text: schedule.prompt)
                .lineLimit(isLong && !showsFullPrompt ? 10 : nil)
            if isLong {
                Button(showsFullPrompt ? L("Collapse") : L("Show More")) {
                    withAnimation(AnymorphMotion.fast) {
                        showsFullPrompt.toggle()
                    }
                }
                .morphPill(.plain)
            }
        }
        .frame(maxWidth: 660, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 60)
    }

    /// When the task runs next, worded the way ChatGPT confirms a scheduled task.
    private var nextRunLine: String {
        guard schedule.enabled else { return L("This task is turned off. Turn it back on to schedule the next run.") }
        guard let next = MorphCodeScheduledView.runTime(schedule.nextRunAt) else { return L("No upcoming run scheduled.") }
        return L("Scheduled. Next run: %@.", next)
    }

    /// The task's card, as ChatGPT ends a scheduled task's reply: its name, how often and where it runs, 편집, and a
    /// menu to run it now, turn it off or on, or delete it.
    private var card: some View {
        AnymorphCard(.chat) {
            HStack(spacing: 12) {
                Image(systemName: "clock")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(schedule.title)
                        .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                        .lineLimit(1)
                    Text(cardDetail)
                        .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button(L("Edit")) {
                    state.editCodeSchedule(schedule)
                }
                .morphPill(.secondary)
                MorphDropdown(placement: .belowTrailing, width: 180) {
                    MorphMenuItem(L("Run Now"), icon: .symbol("play"), isEnabled: !isStartingRun) {
                        isStartingRun = true
                        Task {
                            await state.runCodeScheduleNow(schedule)
                            isStartingRun = false
                        }
                    }
                    MorphMenuItem(schedule.enabled ? L("Turn Off") : L("Turn On"), icon: .symbol(schedule.enabled ? "pause" : "play.circle")) {
                        Task { await state.setCodeScheduleEnabled(schedule, !schedule.enabled) }
                    }
                    MorphMenuDivider()
                    MorphMenuItem(L("Remove"), icon: .symbol("trash")) {
                        schedulePendingDelete = schedule
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 28, height: 28)
                        .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxl))
                }
                .accessibilityLabel(L("Task Menu"))
            }
            .padding(14)
        }
    }

    /// How often the task runs and where its runs go: its project or the thread it runs in.
    private var cardDetail: String {
        let when = CodeScheduleCadence.label(for: schedule.rrule, timezone: schedule.timezone)
        let place = schedule.threadId.flatMap { id in state.codeThreads.first { $0.id == id }?.title }.map { L("Thread %@", $0) }
            ?? state.codeProjects.first { $0.id == schedule.projectId }?.name
        let local = state.isLocalCodeSchedule(schedule.id) ? state.localDeviceDisplayName : nil
        return [when, place, local].compactMap { $0 }.joined(separator: " · ")
    }

    /// The task's runs, newest first. A started run whose thread was archived or deleted stays out.
    private var runRows: [RunRow] {
        var seenThreads = Set<String>()
        return schedule.runs.compactMap { run in
            let thread = run.threadId.flatMap { id in state.codeThreads.first { $0.id == id } }
            guard run.status == "started" else {
                return RunRow(run: run, thread: thread, isNewestInThread: false)
            }
            guard let thread, !thread.isEffectivelyArchived else { return nil }
            return RunRow(run: run, thread: thread, isNewestInThread: seenThreads.insert(thread.id).inserted)
        }
    }

    @ViewBuilder
    private var runs: some View {
        let rows = runRows
        if !rows.isEmpty {
            MorphSettingsGroup(L("Run History")) {
                ForEach(showsAllRuns ? rows : Array(rows.prefix(Self.shownRuns))) { row in
                    if let thread = row.thread, row.run.status == "started" {
                        startedRow(row.run, thread: thread, isNewest: row.isNewestInThread)
                    } else {
                        missedRow(row.run)
                    }
                }
                if rows.count > Self.shownRuns {
                    moreRow(hidden: rows.count - Self.shownRuns)
                }
            }
        }
    }

    /// A run that started, by its time and what its thread is doing. It opens the thread.
    private func startedRow(_ run: CodeScheduleRun, thread: CodeThread, isNewest: Bool) -> some View {
        let status = isNewest ? threadStatus(thread) : (icon: "checkmark.circle", text: L("Done"))
        let unseen = isNewest && thread.unreadCount > 0
        let time = MorphCodeScheduledView.runTime(run.startedAt)
        return Button {
            Task { await state.selectCodeThread(thread) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: status.icon)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .frame(width: 16)
                if let time {
                    Text(time)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                }
                Text(status.text)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if unseen {
                    Circle()
                        .fill(AnymorphColor.fgPrimary)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgQuaternary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.morphPlain)
        .accessibilityLabel([time, status.text, unseen ? L("Unread") : nil].compactMap { $0 }.joined(separator: ", "))
    }

    /// A run that did not start: skipped while the thread was still busy, or refused by the server. It reads like a
    /// started run, with the time first and the reason after the status.
    private func missedRow(_ run: CodeScheduleRun) -> some View {
        let skipped = run.status == "skipped"
        let time = MorphCodeScheduledView.runTime(run.startedAt)
        let status = [skipped ? L("Skipped") : L("Failed to Start"), run.note].compactMap { $0 }.joined(separator: " · ")
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: skipped ? "forward.end" : "exclamationmark.triangle")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .frame(width: 16)
            if let time {
                Text(time)
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary, tabular: true)
                    .fixedSize()
            }
            Text(status)
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func moreRow(hidden: Int) -> some View {
        Button {
            withAnimation(AnymorphMotion.fast) {
                showsAllRuns.toggle()
            }
        } label: {
            HStack {
                Text(showsAllRuns ? L("Collapse") : L("Show %@ More Runs", hidden))
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.morphPlain)
    }

    /// What a run's thread is doing now.
    private func threadStatus(_ thread: CodeThread) -> (icon: String, text: String) {
        if state.codeLiveRuns[thread.id] != nil || thread.status == "running" { return ("play.circle", L("Running")) }
        if thread.status == "awaiting_approval" { return ("hand.raised", L("Approval required")) }
        if thread.status == "error" { return ("exclamationmark.triangle", L("Failed__v2")) }
        return ("checkmark.circle", L("Done"))
    }
}

/// The scheduled task editor, the way Codex edits an automation: what the agent runs, where the runs go, when, and the
/// model, effort and access it runs with.
struct CodeScheduleEditorSheet: View {
    @Bindable var state: MorphAppState
    let draft: CodeScheduleDraft
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var prompt: String
    @State private var projectId: String
    @State private var runsInThread: Bool
    @State private var cadence: CodeScheduleCadence
    @State private var model: String
    @State private var effort: CodeReasoningEffort
    @State private var accessMode: CodeAccessMode
    @State private var isSaving = false

    init(state: MorphAppState, draft: CodeScheduleDraft) {
        self.state = state
        self.draft = draft
        let schedule = draft.schedule
        let threadId = schedule?.threadId ?? draft.threadId
        let thread = state.codeThreads.first { $0.id == threadId }
        _title = State(initialValue: schedule?.title ?? "")
        _prompt = State(initialValue: schedule?.prompt ?? "")
        _projectId = State(initialValue: schedule?.projectId ?? thread?.projectId ?? state.selectedCodeThread?.projectId ?? state.codeFolderProjects.first?.id ?? "")
        _runsInThread = State(initialValue: threadId != nil)
        _cadence = State(initialValue: schedule.map { CodeScheduleCadence(rrule: $0.rrule) } ?? CodeScheduleCadence())
        _model = State(initialValue: schedule?.model ?? thread?.model ?? state.selectedCodeModel)
        _effort = State(initialValue: schedule?.reasoningEffort.flatMap(CodeReasoningEffort.init(rawValue:)) ?? thread?.reasoningEffort ?? state.selectedCodeEffort)
        _accessMode = State(initialValue: schedule?.accessMode.flatMap(CodeAccessMode.init(rawValue:)) ?? thread?.accessMode ?? .defaultPermissions)
    }

    /// The thread the task runs in, or was made from.
    private var thread: CodeThread? {
        state.codeThreads.first { $0.id == (draft.schedule?.threadId ?? draft.threadId) }
    }

    private var isLocalProject: Bool {
        state.isLocalCodeProject(projectId)
    }

    private var projectName: String {
        state.codeProjects.first { $0.id == projectId }?.name ?? L("No Project")
    }

    /// A new task runs on this device's wall clock; a saved one keeps its own.
    private var timezone: String {
        draft.schedule?.timezone ?? TimeZone.current.identifier
    }

    private var canSave: Bool {
        !isSaving && !projectId.isEmpty && !cadence.rrule.isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(draft.schedule == nil ? L("New Thread__v3") : L("Edit Schedule"))
                        .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
                    taskFields
                    placeGroup
                    cadenceGroup
                    agentGroup
                }
                .padding(20)
            }
            AnymorphDivider()
            HStack(spacing: 6) {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .morphPill(.plain)
                    .keyboardShortcut(.cancelAction)
                Button(draft.schedule == nil ? L("Create Schedule") : L("Save"), action: save)
                    .morphPill(.primary)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        #if os(macOS)
        .frame(width: 560, height: 680)
        #endif
        .background(AnymorphColor.bgBase)
    }

    private var taskFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            AnymorphTextField(L("Name (generated from instructions if blank)"), text: $title)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $prompt)
                    .font(AnymorphFonts.font(.callout, weight: .base))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .accessibilityLabel(L("Instructions"))
                if prompt.isEmpty {
                    Text(L("e.g., Check failing tests on main and summarize the root causes"))
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgQuaternary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 120)
            .background(RoundedRectangle(cornerRadius: AnymorphRadius.xl, style: .continuous).fill(AnymorphColor.bgGrouped))
        }
    }

    private var placeGroup: some View {
        MorphSettingsGroup(L("Run Location"), footnote: isLocalProject ? L("Runs only while the local bridge on this Mac is active.") : nil) {
            MorphSettingsRow(L("Project")) {
                EmptyView()
            } trailing: {
                if draft.schedule == nil && !runsInThread {
                    MorphPopupButton(projectName, menuWidth: 240) {
                        ForEach(state.codeFolderProjects) { project in
                            MorphMenuItem(project.name, isSelected: project.id == projectId, id: project.id) {
                                projectId = project.id
                            }
                        }
                    }
                } else {
                    Text(projectName)
                        .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary)
                }
            }
            if let thread {
                MorphSettingsRow(
                    L("Output"),
                    detail: runsInThread ? L("Continues in the '%@' thread on each run.", thread.title) : L("Creates a new thread on each run.")
                ) {
                    EmptyView()
                } trailing: {
                    if draft.schedule == nil {
                        AnymorphSegmentControl(items: RunPlace.allCases, selection: runPlace, label: \.label)
                    }
                }
            }
        }
    }

    private var cadenceGroup: some View {
        MorphSettingsGroup(L("Repeat"), footnote: L("Runs %@.", CodeScheduleCadence.label(for: cadence.rrule, timezone: timezone))) {
            MorphSettingsRow(L("Frequency")) {
                EmptyView()
            } trailing: {
                MorphPopupButton(cadence.kind.label, menuWidth: 180) {
                    ForEach(CodeScheduleCadence.Kind.allCases) { kind in
                        MorphMenuItem(kind.label, isSelected: kind == cadence.kind, id: kind.id) {
                            pickCadence(kind)
                        }
                    }
                }
            }
            switch cadence.kind {
            case .once:
                timeRow
            case .everyMinutes:
                MorphSettingsRow(L("Interval")) {
                    EmptyView()
                } trailing: {
                    numberStepper(L("Every %@ minutes", cadence.minuteInterval), value: $cadence.minuteInterval, in: CodeScheduleCadence.minMinuteInterval...720, step: 1)
                }
            case .hourly:
                MorphSettingsRow(L("Minute")) {
                    EmptyView()
                } trailing: {
                    numberStepper(L("At minute %@", cadence.minute), value: $cadence.minute, in: 0...59, step: 5)
                }
            case .daily, .weekdays:
                timeRow
            case .weekly:
                weekdayRow
                timeRow
            case .monthly:
                MorphSettingsRow(L("Day"), detail: cadence.monthDay > 28 ? L("Months without this date are skipped.") : nil) {
                    EmptyView()
                } trailing: {
                    numberStepper(L("Day %@ of month", cadence.monthDay), value: $cadence.monthDay, in: 1...31)
                }
                timeRow
            case .custom:
                MorphSettingsRow(L("Rule"), detail: L("Supports RRULE fields: FREQ, INTERVAL, BYDAY, BYHOUR, BYMINUTE, and BYMONTHDAY.")) {
                    EmptyView()
                } trailing: {
                    TextField("FREQ=WEEKLY;BYDAY=MO,WE;BYHOUR=9;BYMINUTE=0", text: $cadence.customRule)
                        .textFieldStyle(.plain)
                        .font(AnymorphFonts.font(.footnote, weight: .base, monospaced: true))
                        .foregroundStyle(AnymorphColor.fgPrimary)
                        .padding(.horizontal, 10)
                        .frame(width: 260, height: 30)
                        .background(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).fill(AnymorphColor.bgBase))
                        .overlay(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous).strokeBorder(AnymorphColor.strokeBase, lineWidth: 1))
                        .accessibilityLabel(L("Recurrence Rule"))
                }
            }
        }
    }

    /// Picks the task's model, moving an effort the model does not run at to its nearest level.
    private func selectModel(_ id: String) {
        model = id
        effort = effort.nearest(in: CodeModelMenu.efforts(of: id, in: state.availableCodeModels))
    }

    private var agentGroup: some View {
        MorphSettingsGroup(L("Agent")) {
            MorphSettingsRow(L("Model")) {
                EmptyView()
            } trailing: {
                let options = state.availableCodeModels
                let sections = CodeModelMenu.sections(options, selection: model)
                MorphPopupButton(
                    CodeModelMenu.name(of: model, in: options),
                    brand: CodeModelMenu.current(model, in: options).flatMap(MorphBrand.init(codeModel:)),
                    menuWidth: 300,
                    name: "schedule-model"
                ) {
                    MorphCodeModelRows(sections: sections, selection: model) { id in
                        selectModel(id)
                    }
                    MorphCodeMoreModels(groups: sections.more, selection: model) { id in
                        selectModel(id)
                    }
                }
            }
            let efforts = CodeModelMenu.efforts(of: model, in: state.availableCodeModels)
            if !efforts.isEmpty {
                MorphSettingsRow(L("Reasoning")) {
                    EmptyView()
                } trailing: {
                    MorphPopupButton(effort.label, menuWidth: 268) {
                        MorphEffortRows(selection: effort, levels: efforts) { option in
                            effort = option
                        }
                    }
                }
            }
            MorphSettingsRow(L("Permissions"), detail: accessMode.detail) {
                EmptyView()
            } trailing: {
                MorphPopupButton(accessMode.label, menuWidth: 304) {
                    MorphAccessModeRows(selection: accessMode) { option in
                        accessMode = option
                    }
                }
            }
        }
    }

    private var timeRow: some View {
        MorphSettingsRow(L("Time")) {
            EmptyView()
        } trailing: {
            DatePicker(L("Time"), selection: timeOfDay, displayedComponents: .hourAndMinute)
                .labelsHidden()
                .fixedSize()
                .tint(AnymorphColor.fgPrimary)
        }
    }

    private var weekdayRow: some View {
        MorphSettingsRow(L("Days")) {
            EmptyView()
        } trailing: {
            HStack(spacing: 4) {
                ForEach(1...7, id: \.self) { day in
                    let isOn = cadence.weekdays.contains(day)
                    let name = CodeScheduleCadence.dayNames[day - 1]
                    Button {
                        // A weekly task keeps at least one day.
                        if !isOn {
                            cadence.weekdays.insert(day)
                        } else if cadence.weekdays.count > 1 {
                            cadence.weekdays.remove(day)
                        }
                    } label: {
                        Text(name)
                            .anymorphText(.footnote, weight: .emphasis, color: isOn ? AnymorphColor.fgInverse : AnymorphColor.fgSecondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(isOn ? AnymorphColor.bgInverse : AnymorphColor.bgSelected))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.morphPlain)
                    .accessibilityLabel(L("Weekday %@", name))
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
        }
    }

    /// The task's hour and minute as a time today, for the time picker.
    private var timeOfDay: Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: cadence.hour, minute: cadence.minute, second: 0, of: Date()) ?? Date()
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            cadence.hour = parts.hour ?? cadence.hour
            cadence.minute = parts.minute ?? cadence.minute
        }
    }

    private enum RunPlace: String, CaseIterable, Identifiable {
        case thread
        case newThread

        var id: String { rawValue }

        var label: String {
            switch self {
            case .thread: return L("This Thread")
            case .newThread: return L("New Thread")
            }
        }
    }

    private var runPlace: Binding<RunPlace> {
        Binding {
            runsInThread ? .thread : .newThread
        } set: { place in
            runsInThread = place == .thread
            if runsInThread, let thread {
                projectId = thread.projectId
            }
        }
    }

    /// Switches the preset. A rule typed by hand starts from the one the presets made.
    private func pickCadence(_ kind: CodeScheduleCadence.Kind) {
        let current = cadence.rrule
        cadence.kind = kind
        if kind == .custom {
            cadence.customRule = current
        }
    }

    private func numberStepper(_ label: String, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1) -> some View {
        AnymorphStepper(label, value: value, in: range, step: step)
    }

    private func save() {
        var input = CodeScheduleInput(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            rrule: cadence.rrule,
            model: model,
            reasoningEffort: effort,
            accessMode: accessMode
        )
        if draft.schedule == nil {
            input.projectId = projectId
            input.threadId = runsInThread ? thread?.id : nil
            input.timezone = timezone
        }
        isSaving = true
        Task {
            let saved = await state.saveCodeSchedule(input, editing: draft.schedule)
            isSaving = false
            if saved {
                dismiss()
            }
        }
    }
}

