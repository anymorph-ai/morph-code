import SwiftUI
import MorphCore
import AppKit
@preconcurrency import UserNotifications

/// Two-column macOS Settings dialog for Morph Code (⌘,).
public struct SettingsView: View {
    @Bindable var state: MorphAppState
    @Environment(\.openURL) private var openURL
    @State private var searchQuery = ""
    @State private var editingProviderKey: LocalProviderChoice?
    @State private var isEditingSkill = false
    @State private var settingsWindow = MorphWeakWindowBox()
    @State private var escapeMonitor: Any?

    public init(state: MorphAppState) {
        self.state = state
    }

    private var isEditingSettings: Bool {
        editingProviderKey != nil || (state.settingsSection == .skills && isEditingSkill)
    }

    private var matchingGroups: [(group: MorphSettingsSectionGroup, sections: [MorphSettingsSection])] {
        let term = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return MorphSettingsSectionGroup.allCases.compactMap { group in
            let sections = group.sections.filter { section in
                if term.isEmpty || group.title.localizedStandardContains(term) { return true }
                let keywords: [String] = switch section {
                case .general: [L("Appearance"), L("Language"), "theme", "테마", "title", "제목", "daemon", "데몬"]
                case .notifications: ["push", "sound", "소리", "badge", "알림"]
                case .providers: ["Claude", "Codex", "Gemini", "Agy", "DeepSeek", "API", "model", "모델", "orchestrator", "CLI"]
                case .harness: ["MCP", L("Permissions"), "AGENTS.md", "hooks", "sandbox", "환경", "지침", "권한"]
                case .skills: ["SKILL.md", "스킬", "slash", "슬래시"]
                case .memory: ["기억", "메모리"]
                case .archivedSessions: ["archive", "session", "thread", "아카이브", "보관", "세션", "스레드"]
                }
                return ([section.title, section.rawValue] + keywords).contains { $0.localizedStandardContains(term) }
            }
            return sections.isEmpty ? nil : (group, sections)
        }
    }

    @ViewBuilder private var settingsSearch: some View {
        HStack(spacing: 4) {
            AnymorphTextField(L("Search"), text: $searchQuery, leadingSystemImage: "magnifyingglass", focusOnAppear: true)
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .anymorphButton(size: .inline, appearance: .ghost, iconOnly: true)
                    .accessibilityLabel(L("Clear"))
            }
        }
        .padding(.bottom, 6)
        if matchingGroups.isEmpty {
            MorphEmptyState(symbol: "magnifyingglass", title: L("No results found"))
                .padding(.top, 16)
        }
    }

    public var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                settingsSearch
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(matchingGroups, id: \.group.id) { match in
                            Text(match.group.title)
                                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .padding(.bottom, 4)
                            ForEach(match.sections) { section in
                                SettingsNavRow(section: section, isSelected: state.settingsSection == section) {
                                    isEditingSkill = false
                                    state.settingsSection = section
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 14)
            .frame(width: 212)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(AnymorphColor.bgSidebar)
            .overlay(alignment: .trailing) {
                Rectangle().fill(AnymorphColor.sidebarDivider).frame(width: 1)
            }

            Group {
                if state.settingsSection == .skills {
                    MorphSkillsSettingsSection(
                        state: state,
                        isTwoColumn: true,
                        isEditing: $isEditingSkill
                    )
                } else {
                    sectionContainer(state.settingsSection) {
                        VStack(alignment: .leading, spacing: 24) {
                            Text(state.settingsSection.title)
                                .anymorphText(.title, weight: .strong, color: AnymorphColor.fgPrimary)
                            sectionContent(state.settingsSection)
                        }
                        .padding(.horizontal, 32)
                        .padding(.top, 26)
                        .padding(.bottom, 32)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .id(state.settingsSection)
            .animation(nil, value: state.settingsSection)
            .background(AnymorphColor.bgBase)
        }
        .overlay(alignment: .topTrailing) {
            MorphSheetNavigationButton { state.isSettingsPresented = false }
                .padding(12)
        }
        .background(MorphWindowReader(box: settingsWindow))
        .focusEffectDisabled()
        .onAppear {
            // AppKit field editors can consume Esc before SwiftUI's cancel shortcut.
            guard escapeMonitor == nil else { return }
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      let window = settingsWindow.window, event.window === window, window.attachedSheet == nil,
                      state.isSettingsPresented, !state.isCommandPalettePresented, !isEditingSettings,
                      !MorphOverlayKeyState.shared.isActive, !MorphDropdownStack.shared.isOpen,
                      (window.firstResponder as? NSTextView)?.hasMarkedText() != true else {
                    return event
                }
                state.isSettingsPresented = false
                return nil
            }
        }
        .onDisappear {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
        }
        .sheet(item: $editingProviderKey) { choice in
            ConfigureProviderKeySheet(state: state, provider: choice)
        }
    }

    // MARK: - Sections

    /// The archive's List needs a bounded viewport and handles scrolling itself.
    @ViewBuilder
    private func sectionContainer<Content: View>(_ section: MorphSettingsSection, @ViewBuilder content: () -> Content) -> some View {
        if section == .archivedSessions {
            content()
        } else {
            ScrollView { content() }
        }
    }

    @ViewBuilder
    private func sectionContent(_ section: MorphSettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            switch section {
            case .general:
                appearanceGroup
                codeFollowUpGroup
                localDaemonGroup
                aboutGroup
            case .notifications:
                MorphNotificationSettingsSection(state: state)
            case .providers:
                providersSection
            case .harness:
                MorphHarnessSettingsSection(state: state)
            case .skills:
                MorphSkillsSettingsSection(
                    state: state,
                    isTwoColumn: false,
                    isEditing: $isEditingSkill
                )
            case .memory:
                MorphMemorySettingsSection(state: state)
            case .archivedSessions:
                MorphCodeArchiveList(state: state, includesSnoozed: false) { thread in
                    state.isSettingsPresented = false
                    state.prepareSelectCodeThread(thread)
                    Task { await state.selectCodeThread(thread, alreadyPrepared: true) }
                }
            }
        }
    }

    // MARK: - General

    private var appearanceGroup: some View {
        MorphSettingsGroup(L("Appearance")) {
            MorphSettingsRow(L("Theme"), detail: L("Follow system settings or pin to Light or Dark mode")) {
                EmptyView()
            } trailing: {
                AnymorphSegmentControl(
                    items: MorphThemeMode.allCases,
                    selection: $state.themeMode,
                    label: { $0.label }
                )
            }

            MorphSettingsRow(L("Language"), detail: L("Follow system language or choose Korean / English")) {
                EmptyView()
            } trailing: {
                AnymorphSegmentControl(
                    items: MorphAppLanguage.allCases,
                    selection: $state.appLanguage,
                    label: { $0.pickerLabel }
                )
            }
        }
    }

    private var codeFollowUpGroup: some View {
        MorphSettingsGroup("Morph Code") {
            MorphSettingsRow(L("Messages Sent While Running"), detail: L("Apply immediately to the current run, or queue them to run after it finishes")) {
                EmptyView()
            } trailing: {
                AnymorphSegmentControl(
                    items: CodeFollowUpMode.allCases,
                    selection: $state.codeFollowUpMode,
                    label: { $0.label }
                )
            }

            MorphSettingsRow(L("New Thread Title__v2"), detail: state.codeTitleStyle.example) {
                EmptyView()
            } trailing: {
                AnymorphSegmentControl(
                    items: CodeTitleStyle.allCases,
                    selection: $state.codeTitleStyle,
                    label: { $0.label }
                )
            }

            if state.codeTitleStyle == .custom {
                MorphSettingsRow(L("Title Format"), detail: L("Use a template like [TEAM #] Brief summary or a rule like keyword only")) {
                    EmptyView()
                } trailing: {
                    CodeTitleFormatField(state: state)
                }
            }

            MorphSettingsRow(
                L("Auto-Update Thread Titles"),
                detail: L("Refines a thread's title after its first reply, and renames it when a new issue comes up or its context is compacted. When off, a thread keeps its first title.")
            ) {
                EmptyView()
            } trailing: {
                Toggle(
                    L("Auto-Update Thread Titles"),
                    isOn: Binding(
                        get: { state.codeTitleAutoRefresh },
                        set: { state.setCodeTitleAutoRefresh($0) }
                    )
                )
                .toggleStyle(AnymorphSwitchStyle())
                .labelsHidden()
            }

            MorphSettingsRow(
                L("Show Project Name in Working"),
                detail: L("Shows each thread's project name below its title in the sidebar's Working section. Turn off for compact single-line rows.")
            ) {
                EmptyView()
            } trailing: {
                Toggle(L("Show Project Name in Working"), isOn: $state.codeWorkingShowsProjectSubtitle)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
                    .accessibilityIdentifier("code.settings.workingProjectSubtitle")
            }

            MorphSettingsRow(
                L("New Thread Permission Mode"),
                detail: L("New threads and scheduled tasks start in this mode. Existing threads keep their own mode.")
            ) {
                EmptyView()
            } trailing: {
                MorphPopupButton(state.codeDefaultAccessMode.label, menuWidth: 304) {
                    MorphAccessModeRows(selection: state.codeDefaultAccessMode) { option in
                        state.codeDefaultAccessMode = option
                    }
                }
            }
        }
    }

    private var localDaemonGroup: some View {
        MorphSettingsGroup(
            "Local Daemon",
            footnote: "Morph Code runs all sessions, Git operations, terminals, and provider calls through the local morphcode daemon on \(MacBridgeAgent.activeListenAddress)."
        ) {
            let version = state.localBridgeHealth?.version ?? state.localCodeDaemonVersion
            MorphSettingsRow(
                state.localBridgeOnline ? L("Connected") : L("Offline"),
                detail: version.map { "http://\(MacBridgeAgent.activeListenAddress) · v\($0)" } ?? "http://\(MacBridgeAgent.activeListenAddress)"
            ) {
                MorphServiceIcon(state.localBridgeOnline ? "bolt.horizontal.circle" : "bolt.slash")
            } trailing: {
                HStack(spacing: 8) {
                    AnymorphBadge(state.localBridgeOnline ? L("Online") : L("Offline"))
                    Button(L("Restart Daemon")) {
                        Task { await state.restartLocalDaemon() }
                    }
                    .anymorphButton(size: .md, appearance: .secondary)
                }
            }
        }
    }

    private var aboutGroup: some View {
        MorphSettingsGroup(L("About")) {
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "4.0.0"
            MorphSettingsRow("Morph Code", detail: L("Local-first macOS coding client · Version %@", appVersion)) {
                MorphAssistantMark(width: 22)
            } trailing: {
                AnymorphBadge("v\(appVersion)")
            }
        }
    }

    // MARK: - Providers & Models

    private var providersSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            MorphSettingsGroup(
                "Built-In Providers & Local CLIs",
                footnote: L("Morph Code automatically uses your locally installed Antigravity (agy), Claude Code, or Codex CLI authentication. You can also configure API keys stored locally in ~/.morph-code/providers.json (0600) or via standard environment variables.")
            ) {
                Button {
                    Task {
                        await state.loadProviderKeys()
                        await state.loadProviderHarnesses()
                        await state.refreshCodeState()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .morphRound(diameter: 26)
                .help(L("Refresh provider status"))
            } content: {
                ForEach(LocalProviderChoice.allCases) { choice in
                    builtinProviderRow(choice)
                }
            }

            MorphProviderHarnessesSection(state: state)

            MorphCustomProvidersSection(state: state)
        }
        .task {
            await state.loadProviderKeys()
            await state.loadProviderHarnesses()
            await state.loadCustomProviders()
            await state.refreshCodeState()
        }
    }

    private func builtinProviderRow(_ choice: LocalProviderChoice) -> some View {
        let installStatus = state.nativeCliInstallStatus[choice.rawValue]
        let hasCLI = choice.supportsLocalCLI && (state.nativeCliAvailable[choice.rawValue] == true || installStatus?.isInstalled == true)
        let hasKey = choice.supportsAPIKey && (state.providerKeyStatus[choice.rawValue] == true)
        let detail: String = {
            var parts: [String] = []
            if choice.supportsLocalCLI {
                if installStatus?.isInstalling == true {
                    parts.append(L("Installing %@ CLI…", choice.cliBinaryName))
                } else {
                    parts.append(hasCLI ? L("Local %@ CLI detected", choice.cliBinaryName) : L("%@ CLI not found", choice.cliBinaryName))
                }
            }
            if choice.supportsAPIKey {
                parts.append(hasKey ? L("API key configured") : L("Env: %@", choice.envKeyName))
            } else {
                parts.append("Official \(choice.cliBinaryName) CLI (ACP)")
            }
            return parts.joined(separator: " · ")
        }()

        return MorphSettingsRow(choice.title, detail: detail) {
            MorphServiceIcon(brand: choice.brand)
        } trailing: {
            HStack(spacing: 8) {
                if installStatus?.isInstalling == true {
                    AnymorphBadge(L("Installing…"))
                } else if hasCLI || hasKey {
                    AnymorphBadge(hasKey ? L("API Key") : L("Local CLI"))
                }
                if !hasCLI, installStatus?.isInstalling != true, let cliTool = NativeCLITool(rawValue: choice.rawValue) {
                    Button(L("Install CLI")) {
                        state.installNativeCLI(cliTool, force: false)
                    }
                    .anymorphButton(size: .inline, appearance: .secondary)
                }
                if choice.supportsAPIKey {
                    Button(hasKey ? L("Update Key") : L("Set API Key")) {
                        editingProviderKey = choice
                    }
                    .anymorphButton(size: .inline, appearance: .secondary)
                    if hasKey {
                        Button {
                            Task { await state.clearProviderKey(provider: choice.rawValue) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .morphRound(diameter: 24)
                        .help(L("Clear saved API key"))
                    }
                }
            }
        }
    }
}

// MARK: - Navigation Row

/// A section in the settings dialog's left column: icon and title, on the selected gray while open.
private struct SettingsNavRow: View {
    let section: MorphSettingsSection
    let isSelected: Bool
    var badge: String? = nil
    var warningCount: Int = 0
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .frame(width: 18)
                Text(section.title)
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                Spacer(minLength: 4)
                if warningCount > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text("\(warningCount)")
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.caution, tabular: true)
                    }
                    .foregroundStyle(AnymorphColor.caution)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(AnymorphColor.caution.opacity(0.14)))
                } else if let badge, !badge.isEmpty {
                    AnymorphBadge(badge)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(isSelected ? AnymorphColor.sidebarSelected : (hovered ? AnymorphColor.sidebarHover : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Custom Thread Title Format Field

/// The user's title format or style instruction for the custom title style.
/// Valid edits save automatically; Return trims and confirms, and blank input keeps the last saved value.
struct CodeTitleFormatField: View {
    @Bindable var state: MorphAppState
    @State private var draft = ""
    @State private var showsSaved = false
    @State private var hideSavedTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 8) {
            savedIndicator
            AnymorphTextField(MorphAppState.defaultCodeTitleFormat, text: $draft, onSubmit: confirmSave)
                .frame(width: 220)
                .accessibilityLabel(L("Title Format"))
        }
        .animation(AnymorphMotion.fast, value: showsSaved)
        .onAppear {
            draft = state.codeTitleFormat
        }
        .onChange(of: draft) { _, typed in
            if applyFormat(typed, notify: false) {
                flashSaved()
            }
        }
        .onChange(of: state.codeTitleFormat) { _, format in
            if CodeTitleFormatPolicy.shouldSyncDraft(draft, toSaved: format) {
                draft = format
            }
        }
        .onDisappear {
            hideSavedTask?.cancel()
            _ = applyFormat(draft, notify: false)
        }
    }

    private var savedIndicator: some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
            Text(L("Saved"))
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
        }
        .foregroundStyle(AnymorphColor.fgTertiary)
        .opacity(showsSaved ? 1 : 0)
        .accessibilityHidden(!showsSaved)
    }

    @discardableResult
    private func applyFormat(_ rawFormat: String, notify: Bool) -> Bool {
        guard let normalized = CodeTitleFormatPolicy.normalized(rawFormat) else { return false }
        let changed = normalized != state.codeTitleFormat
        if changed {
            state.codeTitleFormat = normalized
        }
        if notify {
            state.showInfo(L("Saved title format."))
        }
        return changed
    }

    private func confirmSave() {
        guard let normalized = CodeTitleFormatPolicy.normalized(draft) else {
            draft = state.codeTitleFormat
            return
        }
        _ = applyFormat(normalized, notify: true)
        draft = normalized
        flashSaved()
    }

    private func flashSaved() {
        hideSavedTask?.cancel()
        showsSaved = true
        hideSavedTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            showsSaved = false
        }
    }
}

// MARK: - Add Local Provider Account / Key Sheet

private enum LocalProviderChoice: String, CaseIterable, Identifiable {
    case agy
    case claude
    case codex
    case deepseek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agy: return "Antigravity (Agy)"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .deepseek: return "DeepSeek"
        }
    }

    var supportsLocalCLI: Bool {
        self == .agy || self == .claude || self == .codex
    }

    var supportsAPIKey: Bool {
        self != .agy
    }

    var cliBinaryName: String {
        switch self {
        case .agy: return "agy"
        case .claude: return "claude"
        case .codex: return "codex"
        case .deepseek: return ""
        }
    }

    var envKeyName: String {
        switch self {
        case .agy: return ""
        case .claude: return "ANTHROPIC_API_KEY"
        case .codex: return "OPENAI_API_KEY"
        case .deepseek: return "DEEPSEEK_API_KEY"
        }
    }

    var brand: MorphBrand {
        switch self {
        case .agy: return .gemini
        case .claude: return .claude
        case .codex: return .openai
        case .deepseek: return .deepseek
        }
    }
}

private struct ConfigureProviderKeySheet: View {
    @Bindable var state: MorphAppState
    let provider: LocalProviderChoice
    @Environment(\.dismiss) private var dismiss

    @State private var apiKey = ""
    @State private var baseURL = ""
    @State private var isBusy = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                MorphBrandMark(provider.brand, size: 17)
                Text(L("Configure %@", provider.title))
                    .anymorphText(.subhead, weight: .strong, color: AnymorphColor.fgPrimary)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .morphRound(diameter: 26)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L("API Key (%@)", provider.envKeyName))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                SecureField("sk-...", text: $apiKey)
                    .textFieldStyle(.plain)
                    .anymorphText(.body)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(AnymorphColor.bgCard)
                    .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                            .stroke(AnymorphColor.strokeBase, lineWidth: 1)
                    )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L("Base URL (optional)"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                AnymorphTextField(L("Default official endpoint"), text: $baseURL)
            }

            Text(L("Stored locally in ~/.morph-code/providers.json with 0600 permissions. Leave empty to use your local CLI login or environment variable."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .anymorphButton(size: .md, appearance: .secondary)
                Button(isBusy ? L("Saving…") : L("Save")) {
                    Task { await save() }
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(isBusy || (apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(AnymorphColor.bgBase)
        .onAppear {
            baseURL = state.providerBaseURLs[provider.rawValue] ?? ""
        }
    }

    private func save() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let ok = await state.saveProviderKey(
            provider: provider.rawValue,
            apiKey: apiKey,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : baseURL
        )
        if ok {
            dismiss()
        } else {
            errorMessage = state.notice?.text ?? "Could not save provider settings."
        }
    }
}

// MARK: - Notifications

/// Dedicated macOS Notifications settings tab for Morph Code alerts, sound controls, and live macOS
/// notification permission status.
struct MorphNotificationSettingsSection: View {
    @Bindable var state: MorphAppState
    @Environment(\.openURL) private var openURL
    @State private var authorizationStatus: UNAuthorizationStatus = .authorized

    private var canQueryNotificationCenter: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && !(Bundle.main.bundleIdentifier?.isEmpty ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if authorizationStatus == .denied {
                MorphSettingsGroup(
                    L("macOS Notification Permission"),
                    footnote: L("Notifications are turned off in System Settings, so macOS alerts cannot be delivered.")
                ) {
                    MorphSettingsRow(L("System Notifications Off"), detail: L("Allow Morph Code notifications in System Settings")) {
                        MorphServiceIcon("bell.slash")
                    } trailing: {
                        Button(L("Open System Settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                openURL(url)
                            }
                        }
                        .anymorphButton(size: .md, appearance: .secondary)
                    }
                }
            } else if authorizationStatus == .notDetermined {
                MorphSettingsGroup(
                    L("macOS Notification Permission"),
                    footnote: L("Allow notifications to receive Morph Code task updates while working in another window.")
                ) {
                    MorphSettingsRow(L("Notification Permission Required"), detail: L("Allow permission to receive desktop alerts")) {
                        MorphServiceIcon("bell.badge")
                    } trailing: {
                        Button(L("Allow__v2")) {
                            Task {
                                if canQueryNotificationCenter {
                                    _ = try? await UNUserNotificationCenter.current()
                                        .requestAuthorization(options: [.alert, .sound, .badge])
                                }
                                await refreshAuthorizationStatus()
                            }
                        }
                        .anymorphButton(size: .md, appearance: .solid)
                    }
                }
            }

            MorphCodeNotificationSettingsGroup(state: state)
        }
        .task {
            await refreshAuthorizationStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshAuthorizationStatus() }
        }
    }

    private func refreshAuthorizationStatus() async {
        guard canQueryNotificationCenter else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }
}

/// Morph Code notification controls: master toggle, per-event granularity, and sound.
struct MorphCodeNotificationSettingsGroup: View {
    @Bindable var state: MorphAppState

    var body: some View {
        MorphSettingsGroup(
            L("Code Notifications"),
            footnote: L("Notifies only when viewing another thread or when the app is in the background. Opening a notification jumps directly to that thread.")
        ) {
            MorphSettingsRow(L("Code Notifications"), detail: L("Receive task completion, failure, approval, and question alerts")) {
                EmptyView()
            } trailing: {
                Toggle(
                    L("Code Notifications"),
                    isOn: Binding(
                        get: { state.codeNotificationsEnabled },
                        set: { enabled in
                            state.codeNotificationsEnabled = enabled
                            if enabled {
                                MorphNotificationManager.shared.requestAuthorizationIfNeeded()
                            }
                        }
                    )
                )
                .toggleStyle(AnymorphSwitchStyle())
                .labelsHidden()
            }
            MorphSettingsRow(L("Completed"), detail: L("Notify when an agent finishes a task")) {
                EmptyView()
            } trailing: {
                Toggle(L("Completed"), isOn: $state.codeNotifyTurnDone)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
                    .disabled(!state.codeNotificationsEnabled)
            }
            MorphSettingsRow(L("Task Failures & Errors"), detail: L("Notify when a task stops due to an error")) {
                EmptyView()
            } trailing: {
                Toggle(L("Task Failures & Errors"), isOn: $state.codeNotifyTurnFailed)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
                    .disabled(!state.codeNotificationsEnabled)
            }
            MorphSettingsRow(L("Approvals & Questions__v2"), detail: L("Notify when execution approval or additional input is needed")) {
                EmptyView()
            } trailing: {
                Toggle(L("Approvals & Questions__v2"), isOn: $state.codeNotifyAttention)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
                    .disabled(!state.codeNotificationsEnabled)
            }
            MorphSettingsRow(L("Code Sound"), detail: L("Play a sound with Code notifications")) {
                EmptyView()
            } trailing: {
                Toggle(L("Code Sound"), isOn: $state.codeNotificationSoundEnabled)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
                    .disabled(!state.codeNotificationsEnabled)
            }
        }
    }
}

// MARK: - Harness & MCP (Tools · Instructions · Permissions · Automation)

/// Local Morph Code harness settings split into two underline subtabs under the selected project:
/// Instructions & Tools (MCP servers, External MCP Clients, Global AGENTS.md, project scripts) and
/// Permissions & Automation (auto-allow rules, fine-grained permission rules, hooks, compaction/sandbox, daemon version).
struct MorphHarnessSettingsSection: View {
    @Bindable var state: MorphAppState

    private enum Subtab: String, CaseIterable, Identifiable, Hashable {
        case tools
        case permissions

        var id: String { rawValue }
        var title: String {
            switch self {
            case .tools: return L("Instructions · Tools")
            case .permissions: return L("Permissions · Automation")
            }
        }
    }

    @State private var activeSubtab: Subtab = .tools
    @State private var selectedProjectId: String?
    @State private var globalAgentsDraft = ""
    @State private var isSavingAgents = false

    @State private var showsMCPForm = false
    @State private var mcpName = ""
    @State private var mcpTransport: HarnessMCPTransport = .stdio
    @State private var mcpCommand = ""
    @State private var mcpArgs = ""
    @State private var mcpURL = ""
    @State private var mcpHeaders = ""
    @State private var mcpEnv = ""

    @State private var showsScriptForm = false
    @State private var scriptName = ""
    @State private var scriptCommand = ""
    @State private var scriptKind: HarnessScriptKind = .custom
    @State private var scriptRunsOnWorktree = false

    @State private var isCheckingVersions = false

    @State private var showsHookForm = false
    @State private var hookEvent: HarnessHookEvent = .preToolUse
    @State private var hookMatcher = "Bash"
    @State private var hookCommand = ""
    @State private var hookScope: HarnessEntryScope = .global

    @State private var showsRuleForm = false
    @State private var ruleEffect: HarnessRuleEffect = .deny
    @State private var ruleTool = "Bash"
    @State private var rulePattern = ""
    @State private var ruleScope: HarnessEntryScope = .global

    init(state: MorphAppState) {
        self.state = state
        let folders = state.codeFolderProjects
        let current = state.selectedCodeThread?.projectId
        let initial = folders.first { $0.id == current }?.id ?? folders.first?.id
        _selectedProjectId = State(initialValue: initial)
    }

    private var projects: [CodeProject] {
        state.codeFolderProjects
    }

    private var selectedProject: CodeProject? {
        projects.first { $0.id == selectedProjectId }
    }

    private var servers: [CodeMCPServerConfig] {
        state.codeHarnessConfig?.mcpServers ?? []
    }

    private var scripts: [CodeProjectScript] {
        guard let pid = selectedProjectId else { return [] }
        return state.codeProjectScriptsByProject[pid] ?? selectedProject?.scripts ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            projectGroup
            if state.isLocalBridgeOutdated {
                versionGroup
            }

            AnymorphUnderlineTabs(
                items: Subtab.allCases,
                selection: $activeSubtab,
                title: { $0.title },
                count: { tab in
                    switch tab {
                    case .tools:
                        return servers.isEmpty ? nil : servers.count
                    case .permissions:
                        return nil
                    }
                }
            )

            switch activeSubtab {
            case .tools:
                mcpGroup
                MorphExternalMCPSettingsSection()
                agentsGroup
                scriptsGroup
            case .permissions:
                approvalRulesGroup
                permissionRulesGroup
                hooksGroup
                compactSandboxGroup
                if !state.isLocalBridgeOutdated {
                    versionGroup
                }
            }
        }
        .task {
            await reloadProjectScoped()
            await state.refreshCodeApprovalRules()
            await state.refreshCodeDaemonHealth()
        }
        .onChange(of: selectedProjectId) { _, _ in
            showsScriptForm = false
            showsHookForm = false
            showsRuleForm = false
            Task { await reloadProjectScoped() }
        }
    }

    private func reloadProjectScoped() async {
        let pid = selectedProjectId
        await state.refreshCodeHarnessConfig(projectId: pid)
        syncAgentsDraft()
        if let pid {
            await state.refreshCodeProjectScripts(projectId: pid)
        }
    }

    private func syncAgentsDraft() {
        globalAgentsDraft = state.codeHarnessConfig?.agentsMd ?? ""
    }

    // MARK: Project

    private var projectGroup: some View {
        MorphSettingsGroup(
            L("Target Project"),
            footnote: L("Project scripts, hooks, and permission rules are saved to the selected project.")
        ) {
            MorphSettingsRow(
                selectedProject?.name ?? L("Global Settings Only"),
                detail: selectedProject?.workspacePath ?? L("Select a project to edit its project-level settings as well")
            ) {
                MorphServiceIcon("folder")
            } trailing: {
                MorphPopupButton(selectedProject?.name ?? L("Global Only"), menuWidth: 260, name: "harness-project") {
                    MorphMenuItem(L("Global Only"), icon: .symbol("globe"), isSelected: selectedProjectId == nil) {
                        selectedProjectId = nil
                    }
                    ForEach(projects) { project in
                        MorphMenuItem(
                            project.name,
                            subtitle: project.workspacePath,
                            icon: .symbol("folder"),
                            isSelected: selectedProjectId == project.id,
                            id: project.id
                        ) {
                            selectedProjectId = project.id
                        }
                    }
                }
            }
        }
    }

    // MARK: MCP servers

    private var mcpGroup: some View {
        MorphSettingsGroup(
            "MCP Servers",
            footnote: "Configured MCP servers are synced to morphcode, Claude Code, Codex, and agy on this Mac. Secret header and env values are hidden after saving."
        ) {
            Button(showsMCPForm ? L("Close") : L("Add MCP Server")) {
                withAnimation(AnymorphMotion.base) { showsMCPForm.toggle() }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if state.isLoadingCodeHarnessConfig && state.codeHarnessConfig == nil {
                MorphSettingsRow(L("Loading"), detail: L("Reading harness configuration"))
            } else if servers.isEmpty && !showsMCPForm {
                MorphSettingsRow(L("No custom MCP servers"), detail: L("Added servers sync across agy, Claude, and Codex settings"))
            }
            ForEach(servers) { server in
                mcpRow(server)
            }
            if showsMCPForm {
                mcpForm
            }
        }
    }

    private func mcpRow(_ server: CodeMCPServerConfig) -> some View {
        let target = server.transport == "http"
            ? (server.url ?? "")
            : ([server.command ?? ""] + (server.args ?? [])).filter { !$0.isEmpty }.joined(separator: " ")
        let envKeys = (server.envKeys ?? server.env.map { Array($0.keys) } ?? []).sorted()
        let headerKeys = (server.headerKeys ?? server.headers.map { Array($0.keys) } ?? []).sorted()
        let secretKeys = headerKeys + envKeys
        let isCustom = server.source == nil || server.source == "custom"
        return MorphSettingsRow(server.name, detail: "\(server.transport) · \(target.isEmpty ? "—" : target)") {
            MorphServiceIcon(server.transport == "http" ? "network" : "terminal")
        } trailing: {
            HStack(spacing: 6) {
                ForEach(secretKeys.prefix(3), id: \.self) { key in
                    AnymorphBadge(key)
                }
                if secretKeys.count > 3 {
                    AnymorphBadge("+\(secretKeys.count - 3)")
                }
                if !isCustom, let source = server.source {
                    AnymorphBadge(source)
                }
                Toggle(
                    L("Use %@", server.name),
                    isOn: Binding(
                        get: { server.enabled },
                        set: { enabled in
                            var updated = server
                            updated.enabled = enabled
                            saveServers(servers.map { $0.name == server.name ? updated : $0 })
                        }
                    )
                )
                .toggleStyle(AnymorphSwitchStyle())
                .labelsHidden()
                if isCustom {
                    Button {
                        saveServers(servers.filter { $0.name != server.name })
                    } label: {
                        Image(systemName: "trash")
                    }
                    .morphRound(diameter: 26)
                    .help(L("Remove"))
                    .accessibilityLabel(L("Remove %@", server.name))
                }
            }
        }
    }

    private var mcpForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            AnymorphTextField(L("Name (e.g. github, postgres)"), text: $mcpName)
            AnymorphSegmentControl(items: HarnessMCPTransport.allCases, selection: $mcpTransport, label: { $0.label })
            if mcpTransport == .stdio {
                AnymorphTextField(L("Command (e.g. npx)"), text: $mcpCommand)
                AnymorphTextField(L("Arguments (space-separated, e.g. -y @modelcontextprotocol/server-github)"), text: $mcpArgs)
                Text(L("Environment variables (optional, one KEY=VALUE per line)__v2"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                HarnessCodeEditor(text: $mcpEnv, minHeight: 64, maxHeight: 120)
            } else {
                AnymorphTextField("URL (e.g. https://mcp.example.com/mcp)", text: $mcpURL)
                Text(L("HTTP headers (optional, one KEY: VALUE per line — e.g., Authorization: Bearer ...)"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                HarnessCodeEditor(text: $mcpHeaders, minHeight: 64, maxHeight: 120)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) {
                    resetMCPForm()
                }
                .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) {
                    addMCPServer()
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(!canSaveMCPServer)
            }
        }
        .padding(16)
    }

    private var canSaveMCPServer: Bool {
        let name = mcpName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !servers.contains(where: { $0.name == name }) else { return false }
        switch mcpTransport {
        case .stdio: return !mcpCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .http: return URL(string: mcpURL.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme != nil
        }
    }

    private func addMCPServer() {
        let name = mcpName.trimmingCharacters(in: .whitespacesAndNewlines)
        var env: [String: String] = [:]
        for line in mcpEnv.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty else { continue }
            env[parts[0]] = parts[1]
        }
        var headers: [String: String] = [:]
        for line in mcpHeaders.split(whereSeparator: \.isNewline) {
            let sep: Character = line.contains(":") ? ":" : "="
            let parts = line.split(separator: sep, maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            headers[parts[0]] = parts[1]
        }
        let server: CodeMCPServerConfig
        switch mcpTransport {
        case .stdio:
            let args = mcpArgs.split(whereSeparator: \.isWhitespace).map(String.init)
            server = CodeMCPServerConfig(
                name: name,
                transport: "stdio",
                command: mcpCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                args: args.isEmpty ? nil : args,
                env: env.isEmpty ? nil : env,
                envKeys: env.isEmpty ? nil : env.keys.sorted()
            )
        case .http:
            server = CodeMCPServerConfig(
                name: name,
                transport: "http",
                url: mcpURL.trimmingCharacters(in: .whitespacesAndNewlines),
                headers: headers.isEmpty ? nil : headers,
                headerKeys: headers.isEmpty ? nil : headers.keys.sorted(),
                env: env.isEmpty ? nil : env,
                envKeys: env.isEmpty ? nil : env.keys.sorted()
            )
        }
        saveServers(servers + [server]) { ok in
            if ok { resetMCPForm() }
        }
    }

    private func resetMCPForm() {
        withAnimation(AnymorphMotion.base) { showsMCPForm = false }
        mcpName = ""
        mcpTransport = .stdio
        mcpCommand = ""
        mcpArgs = ""
        mcpURL = ""
        mcpHeaders = ""
        mcpEnv = ""
    }

    private func saveServers(_ list: [CodeMCPServerConfig], completion: ((Bool) -> Void)? = nil) {
        let pid = selectedProjectId
        Task {
            let ok = await state.saveCodeHarnessConfig(projectId: pid, mcpServers: list)
            completion?(ok)
        }
    }

    // MARK: Global AGENTS.md

    private var agentsGroup: some View {
        MorphSettingsGroup(
            L("Global AGENTS.md"),
            footnote: L("Saving syncs to AGENTS.md and CLAUDE.md used by Claude Code, Codex, and agy.")
        ) {
            VStack(alignment: .leading, spacing: 8) {
                editorCaption("Global AGENTS.md", path: state.codeHarnessConfig?.agentsMdPath)
                HarnessCodeEditor(text: $globalAgentsDraft, minHeight: 140, maxHeight: 280)
            }
            .padding(16)
            HStack(spacing: 8) {
                Text(agentsDirty ? L("Unsaved changes__v2") : L("Synced with CLI"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                Spacer(minLength: 8)
                Button(L("Revert")) {
                    syncAgentsDraft()
                }
                .anymorphButton(size: .md, appearance: .secondary)
                .disabled(!agentsDirty || isSavingAgents)
                Button(isSavingAgents ? L("Saving…") : L("Save & Sync CLI")) {
                    saveAgents()
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(!agentsDirty || isSavingAgents)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var agentsDirty: Bool {
        globalAgentsDraft != (state.codeHarnessConfig?.agentsMd ?? "")
    }

    private func editorCaption(_ title: String, path: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
            Spacer(minLength: 8)
            if let path, !path.isEmpty {
                Text(path)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, monospaced: true)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
    }

    private func saveAgents() {
        let config = state.codeHarnessConfig
        let pid = selectedProjectId
        let global = globalAgentsDraft != (config?.agentsMd ?? "") ? globalAgentsDraft : nil
        isSavingAgents = true
        Task {
            let ok = await state.saveCodeHarnessConfig(projectId: pid, agentsMd: global)
            isSavingAgents = false
            if ok { syncAgentsDraft() }
        }
    }

    // MARK: Project scripts

    private var scriptsGroup: some View {
        MorphSettingsGroup(L("Project Scripts"), footnote: L("Scripts with Auto-Run on Worktree Creation enabled run first when creating a new Worktree.")) {
            if selectedProject != nil {
                Button(showsScriptForm ? L("Close") : L("Add Script")) {
                    withAnimation(AnymorphMotion.base) { showsScriptForm.toggle() }
                }
                .anymorphButton(size: .inline, appearance: .ghost)
            }
        } content: {
            if let project = selectedProject {
                if scripts.isEmpty && !showsScriptForm {
                    MorphSettingsRow(L("No scripts saved"), detail: L("Save setup, dev, test, and lint commands for %@ to run in one click", project.name))
                }
                ForEach(scripts) { script in
                    scriptRow(script, project: project)
                }
                if showsScriptForm {
                    scriptForm(project: project)
                }
            } else {
                MorphSettingsRow(L("Select a project__v2"), detail: L("Scripts are saved per project"))
            }
        }
    }

    private func scriptRow(_ script: CodeProjectScript, project: CodeProject) -> some View {
        let detail = [script.kind, script.command, script.runOnWorktree == true ? L("Auto-Run on Worktree Creation") : nil]
            .compactMap { $0 }
            .joined(separator: " · ")
        return MorphSettingsRow(script.name, detail: detail) {
            MorphServiceIcon(HarnessScriptKind(rawValue: script.kind)?.systemImage ?? "terminal")
        } trailing: {
            HStack(spacing: 6) {
                Button(L("Run")) {
                    let threadId = state.selectedCodeThread.flatMap { $0.projectId == project.id ? $0.id : nil }
                    Task { await state.runCodeProjectScript(projectId: project.id, scriptId: script.id, threadId: threadId) }
                }
                .anymorphButton(size: .md, appearance: .secondary)
                Button {
                    let remaining = scripts.filter { $0.id != script.id }
                    Task { _ = await state.saveCodeProjectScripts(projectId: project.id, scripts: remaining) }
                } label: {
                    Image(systemName: "trash")
                }
                .morphRound(diameter: 26)
                .help(L("Remove"))
                .accessibilityLabel(L("Remove %@", script.name))
            }
        }
    }

    private func scriptForm(project: CodeProject) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            AnymorphTextField(L("Name (e.g. Test)"), text: $scriptName)
            AnymorphTextField(L("Command (e.g. npm test)"), text: $scriptCommand)
            AnymorphSegmentControl(items: HarnessScriptKind.allCases, selection: $scriptKind, label: { $0.rawValue })
            HStack(spacing: 12) {
                Text(L("Auto-Run on Worktree Creation"))
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                Spacer(minLength: 8)
                Toggle(L("Auto-Run on Worktree Creation"), isOn: $scriptRunsOnWorktree)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) {
                    resetScriptForm()
                }
                .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) {
                    let script = CodeProjectScript(
                        name: scriptName.trimmingCharacters(in: .whitespacesAndNewlines),
                        command: scriptCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                        kind: scriptKind.rawValue,
                        runOnWorktree: scriptRunsOnWorktree ? true : nil
                    )
                    let next = scripts + [script]
                    Task {
                        if await state.saveCodeProjectScripts(projectId: project.id, scripts: next) {
                            resetScriptForm()
                        }
                    }
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(
                    scriptName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || scriptCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(16)
    }

    private func resetScriptForm() {
        withAnimation(AnymorphMotion.base) { showsScriptForm = false }
        scriptName = ""
        scriptCommand = ""
        scriptKind = .custom
        scriptRunsOnWorktree = false
    }

    // MARK: Approval rules

    private var approvalRulesGroup: some View {
        MorphSettingsGroup(
            L("Auto-Allow Rules"),
            footnote: L("Added when you choose “Always Allow This Pattern” on an approval card. Commands starting with this prefix run without asking.")
        ) {
            if state.codeApprovalRules.isEmpty {
                MorphSettingsRow(L("No saved rules"), detail: L("Approve commands with 'Always allow' to add prefix rules here"))
            }
            ForEach(state.codeApprovalRules) { rule in
                approvalRuleRow(rule)
            }
        }
    }

    private func approvalRuleRow(_ rule: CodeApprovalRule) -> some View {
        let scope = rule.projectId.map { id in state.codeProjects.first { $0.id == id }?.name ?? L("Project") } ?? L("Global")
        let detail = [scope, rule.actionKind].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.prefix)
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary, monospaced: true)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            }
            Spacer(minLength: 8)
            AnymorphBadge(rule.projectId == nil ? "global" : "project")
            Button {
                Task { await state.deleteCodeApprovalRule(id: rule.id) }
            } label: {
                Image(systemName: "trash")
            }
            .morphRound(diameter: 26)
            .help(L("Remove"))
            .accessibilityLabel(L("Delete %@ rule", rule.prefix))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 52)
    }

    // MARK: Auto-compact · network sandbox

    private var autoCompactEnabled: Bool {
        state.codeHarnessConfig?.autoCompactEnabled ?? true
    }

    private var autoCompactTokens: Int {
        state.codeHarnessConfig?.effectiveAutoCompactTokens ?? CodeHarnessConfig.defaultAutoCompactTokens
    }

    private var networkSandbox: HarnessNetworkSandbox {
        HarnessNetworkSandbox(rawValue: state.codeHarnessConfig?.networkSandbox ?? "") ?? .inherit
    }

    private var compactSandboxGroup: some View {
        MorphSettingsGroup(
            L("Auto-Compaction & Network Sandbox"),
            footnote: L("Applies to Claude Code, Codex, and agy settings.")
        ) {
            MorphSettingsRow(L("Auto-Compact Context"), detail: L("Compacts context using each CLI's default method when it reaches the threshold")) {
                MorphServiceIcon("rectangle.compress.vertical")
            } trailing: {
                Toggle(
                    L("Auto-Compact Context"),
                    isOn: Binding(
                        get: { autoCompactEnabled },
                        set: { enabled in saveHarnessExtras(autoCompactEnabled: enabled) }
                    )
                )
                .toggleStyle(AnymorphSwitchStyle())
                .labelsHidden()
            }
            MorphSettingsRow(L("Compact Threshold"), detail: L("Compacts when context reaches this token count. Models with smaller windows follow their window limit")) {
                MorphServiceIcon("gauge.with.dots.needle.67percent")
            } trailing: {
                MorphPopupButton(CodeHarnessConfig.tokenLimitLabel(autoCompactTokens), disabled: !autoCompactEnabled, menuWidth: 160, name: "harness-compact-threshold") {
                    ForEach(Self.autoCompactTokenLimits, id: \.self) { tokens in
                        MorphMenuItem(CodeHarnessConfig.tokenLimitLabel(tokens), isSelected: tokens == autoCompactTokens, id: "compact-\(tokens)") {
                            saveHarnessExtras(autoCompactTokens: tokens)
                        }
                    }
                }
            }
            MorphSettingsRow(L("Network Sandbox"), detail: networkSandbox.detail) {
                MorphServiceIcon("network.badge.shield.half.filled")
            } trailing: {
                MorphPopupButton(networkSandbox.label, menuWidth: 300, name: "harness-network-sandbox") {
                    ForEach(HarnessNetworkSandbox.allCases) { mode in
                        MorphMenuItem(mode.label, subtitle: mode.detail, isSelected: mode == networkSandbox, id: mode.rawValue) {
                            saveHarnessExtras(networkSandbox: mode.rawValue)
                        }
                    }
                }
            }
        }
    }

    private static let autoCompactTokenLimits = [200_000, 300_000, 400_000, 500_000, 600_000, 800_000, 1_000_000]

    // MARK: Hooks

    private var hooks: [CodeHarnessHook] {
        state.codeHarnessConfig?.hooks ?? []
    }

    private var hooksGroup: some View {
        MorphSettingsGroup(
            "Hooks (PreToolUse · PostToolUse · Notification · Stop)",
            footnote: L("Shell commands that run before or after tool use, on notifications, or when a turn finishes.")
        ) {
            Button(showsHookForm ? L("Close") : L("Add Hook")) {
                withAnimation(AnymorphMotion.base) { showsHookForm.toggle() }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if hooks.isEmpty && !showsHookForm {
                MorphSettingsRow(L("No hooks configured__v2"), detail: L("e.g., run a formatter after Edit|Write, or send a notification on Stop"))
            }
            ForEach(hooks) { hook in
                hookRow(hook)
            }
            if showsHookForm {
                hookForm
            }
        }
    }

    private func hookRow(_ hook: CodeHarnessHook) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    AnymorphBadge(hook.event)
                    if !hook.matcher.isEmpty {
                        Text(hook.matcher)
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgSecondary, monospaced: true)
                            .lineLimit(1)
                    }
                }
                Text(hook.command)
                    .anymorphText(.callout, weight: .base, color: hook.enabled ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary, monospaced: true)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            AnymorphBadge(HarnessEntryScope(rawValue: hook.scope)?.label ?? hook.scope)
            Toggle(
                L("Use %@", hook.command),
                isOn: Binding(
                    get: { hook.enabled },
                    set: { enabled in
                        var updated = hook
                        updated.enabled = enabled
                        saveHarnessExtras(hooks: hooks.map { $0.id == hook.id ? updated : $0 })
                    }
                )
            )
            .toggleStyle(AnymorphSwitchStyle())
            .labelsHidden()
            Button {
                saveHarnessExtras(hooks: hooks.filter { $0.id != hook.id })
            } label: {
                Image(systemName: "trash")
            }
            .morphRound(diameter: 26)
            .help(L("Remove"))
            .accessibilityLabel(L("Delete %@ hook", hook.event))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 52)
    }

    private var hookForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            AnymorphSegmentControl(items: HarnessHookEvent.allCases, selection: $hookEvent, label: { $0.rawValue })
            if hookEvent.usesMatcher {
                AnymorphTextField(L("Tool matcher (e.g. Bash, Edit|Write, *)"), text: $hookMatcher)
            }
            AnymorphTextField(L("Command (e.g. make fmt)"), text: $hookCommand)
            scopePicker(selection: $hookScope)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) {
                    resetHookForm()
                }
                .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) {
                    addHook()
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(hookCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private func addHook() {
        let matcher = hookMatcher.trimmingCharacters(in: .whitespacesAndNewlines)
        let hook = CodeHarnessHook(
            event: hookEvent.rawValue,
            matcher: hookEvent.usesMatcher ? (matcher.isEmpty ? "*" : matcher) : "",
            command: hookCommand.trimmingCharacters(in: .whitespacesAndNewlines),
            scope: effectiveScope(hookScope).rawValue
        )
        saveHarnessExtras(hooks: hooks + [hook]) { ok in
            if ok { resetHookForm() }
        }
    }

    private func resetHookForm() {
        withAnimation(AnymorphMotion.base) { showsHookForm = false }
        hookEvent = .preToolUse
        hookMatcher = "Bash"
        hookCommand = ""
        hookScope = .global
    }

    // MARK: Permission rules

    private var permissionRules: [CodeHarnessPermissionRule] {
        state.codeHarnessConfig?.permissionRules ?? []
    }

    private var permissionRulesGroup: some View {
        MorphSettingsGroup(
            L("Fine-Grained Permission Rules (Allow · Ask · Deny)"),
            footnote: "Fine-grained tool policies enforced by the local morphcode harness."
        ) {
            Button(showsRuleForm ? L("Close") : L("Add Rule")) {
                withAnimation(AnymorphMotion.base) { showsRuleForm.toggle() }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if permissionRules.isEmpty && !showsRuleForm {
                MorphSettingsRow(L("No permission rules configured"), detail: L("e.g., Deny Bash rm -rf, Allow WebFetch docs.example.com"))
            }
            ForEach(permissionRules) { rule in
                permissionRuleRow(rule)
            }
            if showsRuleForm {
                permissionRuleForm
            }
        }
    }

    private func permissionRuleRow(_ rule: CodeHarnessPermissionRule) -> some View {
        HStack(spacing: 12) {
            AnymorphBadge(HarnessRuleEffect(rawValue: rule.effect)?.label ?? rule.effect)
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.tool)
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                Text(rule.pattern.isEmpty ? L("All invocations") : rule.pattern)
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary, monospaced: !rule.pattern.isEmpty)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            AnymorphBadge(HarnessEntryScope(rawValue: rule.scope)?.label ?? rule.scope)
            Button {
                saveHarnessExtras(permissionRules: permissionRules.filter { $0.id != rule.id })
            } label: {
                Image(systemName: "trash")
            }
            .morphRound(diameter: 26)
            .help(L("Remove"))
            .accessibilityLabel(L("Delete %@ rule", rule.tool))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 52)
    }

    private var permissionRuleForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            AnymorphSegmentControl(items: HarnessRuleEffect.allCases, selection: $ruleEffect, label: { $0.formLabel })
            HStack(spacing: 8) {
                AnymorphTextField(L("Tool (e.g. Bash)"), text: $ruleTool)
                MorphPopupButton(L("Select Tool"), menuWidth: 200, name: "harness-rule-tool") {
                    ForEach(Self.permissionRuleTools, id: \.self) { tool in
                        MorphMenuItem(tool, isSelected: tool == ruleTool, id: "rule-tool-\(tool)") {
                            ruleTool = tool
                        }
                    }
                }
            }
            AnymorphTextField(rulePatternPlaceholder, text: $rulePattern)
            scopePicker(selection: $ruleScope)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) {
                    resetRuleForm()
                }
                .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) {
                    addPermissionRule()
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(ruleTool.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private static let permissionRuleTools = ["Bash", "Read", "Write", "Edit", "WebFetch", "MCP"]

    /// What the pattern matches for the tool: a command prefix, a path glob or a domain.
    private var rulePatternPlaceholder: String {
        switch ruleTool.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "Bash": return L("Command prefix (e.g. rm -rf)")
        case "Read", "Write", "Edit": return L("Path glob (e.g. ./secrets/**)")
        case "WebFetch": return L("Domain (e.g. docs.example.com)")
        case "MCP": return L("Server or tool (e.g. github)")
        default: return L("Pattern (empty matches all)")
        }
    }

    private func addPermissionRule() {
        let rule = CodeHarnessPermissionRule(
            effect: ruleEffect.rawValue,
            tool: ruleTool.trimmingCharacters(in: .whitespacesAndNewlines),
            pattern: rulePattern.trimmingCharacters(in: .whitespacesAndNewlines),
            scope: effectiveScope(ruleScope).rawValue
        )
        saveHarnessExtras(permissionRules: permissionRules + [rule]) { ok in
            if ok { resetRuleForm() }
        }
    }

    private func resetRuleForm() {
        withAnimation(AnymorphMotion.base) { showsRuleForm = false }
        ruleEffect = .deny
        ruleTool = "Bash"
        rulePattern = ""
        ruleScope = .global
    }

    // MARK: Hooks and rules, shared

    /// Global or this project, offered only while a project is picked at the top.
    @ViewBuilder
    private func scopePicker(selection: Binding<HarnessEntryScope>) -> some View {
        if selectedProject != nil {
            AnymorphSegmentControl(items: HarnessEntryScope.allCases, selection: selection, label: { $0.label })
        } else {
            Text(L("No project selected; changes will be saved globally."))
                .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
        }
    }

    private func effectiveScope(_ scope: HarnessEntryScope) -> HarnessEntryScope {
        selectedProjectId == nil ? .global : scope
    }

    private func saveHarnessExtras(
        hooks: [CodeHarnessHook]? = nil,
        permissionRules: [CodeHarnessPermissionRule]? = nil,
        autoCompactEnabled: Bool? = nil,
        autoCompactTokens: Int? = nil,
        networkSandbox: String? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        let pid = selectedProjectId
        Task {
            let ok = await state.saveCodeHarnessConfig(
                projectId: pid,
                hooks: hooks,
                permissionRules: permissionRules,
                autoCompactEnabled: autoCompactEnabled,
                autoCompactTokens: autoCompactTokens,
                networkSandbox: networkSandbox
            )
            completion?(ok)
        }
    }

    // MARK: Local daemon version

    private var versionGroup: some View {
        let localVersion = state.localBridgeHealth?.version ?? state.localCodeState?.daemonVersion
        let minimum = MorphAppState.minimumSupportedDaemonVersion
        return MorphSettingsGroup(
            "Daemon Version",
            footnote: "Recommended minimum morphcode version is v\(minimum)."
        ) {
            MorphSettingsRow("Local Daemon (morphcode)", detail: versionDetail(localVersion, health: state.localBridgeHealth)) {
                MorphServiceIcon("laptopcomputer")
            } trailing: {
                AnymorphBadge(compatibilityLabel(localVersion, health: state.localBridgeHealth))
            }
            MorphSettingsRow(L("Protocol"), detail: state.localBridgeHealth?.protocolVersion.map { "v\($0)" } ?? L("Not checked yet__v2")) {
                MorphServiceIcon("arrow.left.arrow.right")
            } trailing: {
                Button(isCheckingVersions ? L("Checking…") : L("Recheck Versions")) {
                    isCheckingVersions = true
                    Task {
                        await state.refreshCodeDaemonHealth()
                        isCheckingVersions = false
                    }
                }
                .anymorphButton(size: .md, appearance: .secondary)
                .disabled(isCheckingVersions)
            }
        }
    }

    private func versionDetail(_ version: String?, health: CodeDaemonHealth?) -> String {
        guard let version, !version.isEmpty else { return L("Not connected on this device") }
        var parts = ["v\(version)"]
        if let status = health?.status, !status.isEmpty {
            parts.append(status)
        }
        if let caps = health?.capabilities, !caps.isEmpty {
            parts.append(L("%@ capabilities", caps.count))
        }
        return parts.joined(separator: " · ")
    }

    private func compatibilityLabel(_ version: String?, health: CodeDaemonHealth?) -> String {
        guard let version, !version.isEmpty else { return L("Unchecked") }
        if version.compare(MorphAppState.minimumSupportedDaemonVersion, options: .numeric) == .orderedAscending {
            return L("Update Required")
        }
        if let minApp = health?.minAppVersion, !minApp.isEmpty,
           let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           appVersion.compare(minApp, options: .numeric) == .orderedAscending {
            return L("App Update Required")
        }
        return L("Compatible")
    }
}

private enum HarnessMCPTransport: String, CaseIterable, Identifiable, Hashable {
    case stdio
    case http

    var id: String { rawValue }

    var label: String {
        switch self {
        case .stdio: return L("stdio (Command)")
        case .http: return L("http (URL)")
        }
    }
}

private enum HarnessNetworkSandbox: String, CaseIterable, Identifiable, Hashable {
    case inherit
    case restricted
    case open

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inherit: return L("Inherit (Default)")
        case .restricted: return L("Restricted__v2")
        case .open: return L("Open__v4")
        }
    }

    var detail: String {
        switch self {
        case .inherit: return L("Follows each CLI's default network settings")
        case .restricted: return L("Block WebFetch/WebSearch and strip outbound proxies")
        case .open: return L("Allows unrestricted network access")
        }
    }
}

private enum HarnessHookEvent: String, CaseIterable, Identifiable, Hashable {
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case notification = "Notification"
    case stop = "Stop"

    var id: String { rawValue }

    /// Only tool events pick the tools they run for.
    var usesMatcher: Bool {
        self == .preToolUse || self == .postToolUse
    }
}

private enum HarnessRuleEffect: String, CaseIterable, Identifiable, Hashable {
    case allow
    case ask
    case deny

    var id: String { rawValue }

    var label: String {
        switch self {
        case .allow: return L("Allow")
        case .ask: return L("Ask")
        case .deny: return L("Deny")
        }
    }

    var formLabel: String {
        switch self {
        case .allow: return L("Allow__v3")
        case .ask: return L("Ask__v2")
        case .deny: return L("Deny__v3")
        }
    }
}

/// Where a hook or permission rule applies: every project, or the project picked at the top.
private enum HarnessEntryScope: String, CaseIterable, Identifiable, Hashable {
    case global
    case project

    var id: String { rawValue }

    var label: String {
        switch self {
        case .global: return L("Global")
        case .project: return L("Project")
        }
    }
}

private enum HarnessScriptKind: String, CaseIterable, Identifiable, Hashable {
    case setup
    case dev
    case test
    case lint
    case custom

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .setup: return "shippingbox"
        case .dev: return "play"
        case .test: return "checkmark.seal"
        case .lint: return "wand.and.stars"
        case .custom: return "terminal"
        }
    }
}

/// A monospace text editor on the page ground with the input hairline, for Global AGENTS.md and env pairs.
private struct HarnessCodeEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 120
    var maxHeight: CGFloat = 260

    var body: some View {
        TextEditor(text: $text)
            .font(AnymorphFonts.font(.footnote, weight: .base, monospaced: true))
            .foregroundStyle(AnymorphColor.fgPrimary)
            .scrollContentBackground(.hidden)
            .autocorrectionDisabled()
            .padding(8)
            .frame(minHeight: minHeight, maxHeight: maxHeight)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(AnymorphColor.bgBase)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .strokeBorder(AnymorphColor.strokeBase, lineWidth: 1)
            )
    }
}
