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
            Text("예약한 작업이 없습니다")
                .anymorphText(.headline, weight: .strong, color: AnymorphColor.fgPrimary)
            Text("매일 아침 점검이나 주간 정리처럼 반복할 지시를 맡기면 정해 둔 시간에 에이전트가 실행합니다.")
                .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button {
                state.editCodeSchedule()
            } label: {
                Label("새 작업", systemImage: "plus")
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
                title: "예약을 삭제할까요?",
                message: "‘\(schedule.title)’ 예약을 더 실행하지 않습니다. 지난 실행의 스레드는 프로젝트 목록에 남습니다.",
                confirmTitle: "삭제",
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
                Button(showsFullPrompt ? "접기" : "더 보기") {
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
        guard schedule.enabled else { return "꺼 둔 작업입니다. 다시 켜면 다음 실행 시각을 잡습니다." }
        guard let next = MorphCodeScheduledView.runTime(schedule.nextRunAt) else { return "다음 실행 시각이 없습니다." }
        return "예약했습니다. 다음 실행은 \(next)입니다."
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
                Button("편집") {
                    state.editCodeSchedule(schedule)
                }
                .morphPill(.secondary)
                MorphDropdown(placement: .belowTrailing, width: 180) {
                    MorphMenuItem("지금 실행", icon: .symbol("play"), isEnabled: !isStartingRun) {
                        isStartingRun = true
                        Task {
                            await state.runCodeScheduleNow(schedule)
                            isStartingRun = false
                        }
                    }
                    MorphMenuItem(schedule.enabled ? "끄기" : "켜기", icon: .symbol(schedule.enabled ? "pause" : "play.circle")) {
                        Task { await state.setCodeScheduleEnabled(schedule, !schedule.enabled) }
                    }
                    MorphMenuDivider()
                    MorphMenuItem("삭제", icon: .symbol("trash")) {
                        schedulePendingDelete = schedule
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgSecondary)
                        .frame(width: 28, height: 28)
                        .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxl))
                }
                .accessibilityLabel("작업 메뉴")
            }
            .padding(14)
        }
    }

    /// How often the task runs and where its runs go: its project or the thread it runs in.
    private var cardDetail: String {
        let when = CodeScheduleCadence.label(for: schedule.rrule, timezone: schedule.timezone)
        let place = schedule.threadId.flatMap { id in state.codeThreads.first { $0.id == id }?.title }.map { "스레드 \($0)" }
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
            MorphSettingsGroup("실행 기록") {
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
        let status = isNewest ? threadStatus(thread) : (icon: "checkmark.circle", text: "완료")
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
        .accessibilityLabel([time, status.text, unseen ? "안 읽음" : nil].compactMap { $0 }.joined(separator: ", "))
    }

    /// A run that did not start: skipped while the thread was still busy, or refused by the server. It reads like a
    /// started run, with the time first and the reason after the status.
    private func missedRow(_ run: CodeScheduleRun) -> some View {
        let skipped = run.status == "skipped"
        let time = MorphCodeScheduledView.runTime(run.startedAt)
        let status = [skipped ? "건너뜀" : "시작하지 못함", run.note].compactMap { $0 }.joined(separator: " · ")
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
                Text(showsAllRuns ? "접기" : "실행 \(hidden)개 더 보기")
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
        if state.codeLiveRuns[thread.id] != nil || thread.status == "running" { return ("play.circle", "Running") }
        if thread.status == "awaiting_approval" { return ("hand.raised", "승인 필요") }
        if thread.status == "error" { return ("exclamationmark.triangle", "작업 실패") }
        return ("checkmark.circle", "완료")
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
        state.codeProjects.first { $0.id == projectId }?.name ?? "프로젝트 없음"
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
                    Text(draft.schedule == nil ? "새 작업" : "예약 편집")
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
                Button("취소") { dismiss() }
                    .morphPill(.plain)
                    .keyboardShortcut(.cancelAction)
                Button(draft.schedule == nil ? "예약 만들기" : "저장", action: save)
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
            AnymorphTextField("이름 (비우면 지시에서 만듭니다)", text: $title)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $prompt)
                    .font(AnymorphFonts.font(.callout, weight: .base))
                    .foregroundStyle(AnymorphColor.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .accessibilityLabel("지시")
                if prompt.isEmpty {
                    Text("예: main에서 실패한 테스트를 확인하고 원인을 정리해 줘")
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
        MorphSettingsGroup("실행 위치", footnote: isLocalProject ? "이 Mac의 로컬 브리지가 켜져 있을 때만 실행됩니다." : nil) {
            MorphSettingsRow("프로젝트") {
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
                    "결과",
                    detail: runsInThread ? "실행할 때마다 '\(thread.title)' 스레드에 이어서 씁니다." : "실행할 때마다 새 스레드를 만듭니다."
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
        MorphSettingsGroup("반복", footnote: "\(CodeScheduleCadence.label(for: cadence.rrule, timezone: timezone))에 실행합니다.") {
            MorphSettingsRow("주기") {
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
            case .everyMinutes:
                MorphSettingsRow("간격") {
                    EmptyView()
                } trailing: {
                    numberStepper("\(cadence.minuteInterval)분마다", value: $cadence.minuteInterval, in: CodeScheduleCadence.minMinuteInterval...720, step: 1)
                }
            case .hourly:
                MorphSettingsRow("분") {
                    EmptyView()
                } trailing: {
                    numberStepper("매시 \(cadence.minute)분", value: $cadence.minute, in: 0...59, step: 5)
                }
            case .daily, .weekdays:
                timeRow
            case .weekly:
                weekdayRow
                timeRow
            case .monthly:
                MorphSettingsRow("날짜", detail: cadence.monthDay > 28 ? "그 날짜가 없는 달은 건너뜁니다." : nil) {
                    EmptyView()
                } trailing: {
                    numberStepper("매월 \(cadence.monthDay)일", value: $cadence.monthDay, in: 1...31)
                }
                timeRow
            case .custom:
                MorphSettingsRow("규칙", detail: "RRULE의 FREQ, INTERVAL, BYDAY, BYHOUR, BYMINUTE, BYMONTHDAY를 씁니다.") {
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
                        .accessibilityLabel("반복 규칙")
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
        MorphSettingsGroup("에이전트") {
            MorphSettingsRow("모델") {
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
                MorphSettingsRow("추론") {
                    EmptyView()
                } trailing: {
                    MorphPopupButton(effort.label, menuWidth: 268) {
                        MorphEffortRows(selection: effort, levels: efforts) { option in
                            effort = option
                        }
                    }
                }
            }
            MorphSettingsRow("권한", detail: accessMode.detail) {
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
        MorphSettingsRow("시각") {
            EmptyView()
        } trailing: {
            DatePicker("시각", selection: timeOfDay, displayedComponents: .hourAndMinute)
                .labelsHidden()
                .fixedSize()
                .tint(AnymorphColor.fgPrimary)
        }
    }

    private var weekdayRow: some View {
        MorphSettingsRow("요일") {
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
                    .accessibilityLabel("\(name)요일")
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
            case .thread: return "이 스레드"
            case .newThread: return "새 스레드"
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

