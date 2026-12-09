import SwiftUI
import MorphCore
import AppKit
@preconcurrency import UserNotifications

/// Two-column macOS Settings dialog for Morph Code (⌘,).
public struct SettingsView: View {
    @Bindable var state: MorphAppState
    @Environment(\.openURL) private var openURL
    @State private var editingProviderKey: LocalProviderChoice?
    @State private var escapeKeyMonitor: Any?

    public init(state: MorphAppState) {
        self.state = state
    }

    public var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(MorphSettingsSection.allCases) { section in
                    SettingsNavRow(section: section, isSelected: state.settingsSection == section) {
                        state.settingsSection = section
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 14)
            .frame(width: 212)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(AnymorphColor.bgSidebar)
            .overlay(alignment: .trailing) {
                Rectangle().fill(AnymorphColor.strokeLight).frame(width: 1)
            }

            ScrollView {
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
            .id(state.settingsSection)
            .animation(nil, value: state.settingsSection)
            .background(AnymorphColor.bgBase)
        }
        .overlay(alignment: .topTrailing) {
            Button {
                state.isSettingsPresented = false
            } label: {
                Image(systemName: "xmark")
            }
            .morphRound(diameter: 30)
            .keyboardShortcut(editingProviderKey != nil ? nil : .cancelAction)
            .padding(12)
            .help(L("Close"))
            .accessibilityLabel(L("Close Settings"))
        }
        .focusEffectDisabled()
        .onKeyPress(.escape) {
            guard editingProviderKey == nil else { return .ignored }
            state.isSettingsPresented = false
            return .handled
        }
        .onAppear {
            if escapeKeyMonitor == nil {
                escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.keyCode == 53, editingProviderKey == nil else { return event }
                    state.isSettingsPresented = false
                    return nil
                }
            }
        }
        .onDisappear {
            if let monitor = escapeKeyMonitor {
                NSEvent.removeMonitor(monitor)
                escapeKeyMonitor = nil
            }
        }
        .sheet(item: $editingProviderKey) { choice in
            ConfigureProviderKeySheet(state: state, provider: choice)
        }
    }

    @ViewBuilder
    private func sectionContent(_ section: MorphSettingsSection) -> some View {
        switch section {
        case .general:
            generalSection
        case .notifications:
            notificationsSection
        case .providers:
            providersSection
        case .harness:
            harnessSection
        }
    }

    // MARK: - General

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            MorphSettingsGroup(L("Appearance")) {
                MorphSettingsRow(L("Theme"), detail: L("Match macOS or lock light/dark appearance")) {
                    EmptyView()
                } trailing: {
                    AnymorphSegmentControl(
                        items: MorphThemeMode.allCases,
                        selection: $state.themeMode,
                        label: { $0.label }
                    )
                }

                MorphSettingsRow(L("Language"), detail: L("Follow macOS system language or choose Korean / English")) {
                    EmptyView()
                } trailing: {
                    AnymorphSegmentControl(
                        items: MorphAppLanguage.allCases,
                        selection: $state.appLanguage,
                        label: { $0.pickerLabel }
                    )
                }
            }

            MorphSettingsGroup("Morph Code") {
                MorphSettingsRow(L("Follow-up Messages"), detail: L("Steer the active run immediately or queue behind it")) {
                    EmptyView()
                } trailing: {
                    AnymorphSegmentControl(
                        items: CodeFollowUpMode.allCases,
                        selection: $state.codeFollowUpMode,
                        label: { $0.label }
                    )
                }

                MorphSettingsRow(L("New Thread Title"), detail: state.codeTitleStyle.example) {
                    EmptyView()
                } trailing: {
                    AnymorphSegmentControl(
                        items: CodeTitleStyle.allCases,
                        selection: $state.codeTitleStyle,
                        label: { $0.label }
                    )
                }

                if state.codeTitleStyle == .custom {
                    MorphSettingsRow(L("Title Format"), detail: L("Keep brackets and separators as-is; the remaining slot fills from your prompt")) {
                        EmptyView()
                    } trailing: {
                        AnymorphTextField(
                            "e.g. [Area] Short action title",
                            text: $state.codeTitleFormat
                        )
                        .frame(width: 220)
                    }
                }
            }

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

            MorphSettingsGroup(L("About")) {
                let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "4.0.0"
                MorphSettingsRow("Morph Code", detail: L("Local-first macOS coding client · Version %@", appVersion)) {
                    MorphAssistantMark(width: 22)
                } trailing: {
                    AnymorphBadge("v\(appVersion)")
                }
            }
        }
    }

    // MARK: - Notifications

    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            MorphSettingsGroup(
                L("Code Notifications"),
                footnote: L("Only notifies when you are viewing another thread or Morph Code is in the background. Clicking a notification jumps directly to that thread.")
            ) {
                MorphSettingsRow(L("Code Notifications"), detail: L("Alerts for completed turns, failures, approvals, and questions")) {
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

                MorphSettingsRow(L("Turn Completed"), detail: L("Notify when an agent finishes responding")) {
                    EmptyView()
                } trailing: {
                    Toggle(L("Turn Completed"), isOn: $state.codeNotifyTurnDone)
                        .toggleStyle(AnymorphSwitchStyle())
                        .labelsHidden()
                        .disabled(!state.codeNotificationsEnabled)
                }

                MorphSettingsRow(L("Turn Failed"), detail: L("Notify if a run exits with an error")) {
                    EmptyView()
                } trailing: {
                    Toggle(L("Turn Failed"), isOn: $state.codeNotifyTurnFailed)
                        .toggleStyle(AnymorphSwitchStyle())
                        .labelsHidden()
                        .disabled(!state.codeNotificationsEnabled)
                }

                MorphSettingsRow(L("Approvals & Questions"), detail: L("Notify when a tool run or question needs your input")) {
                    EmptyView()
                } trailing: {
                    Toggle(L("Approvals & Questions"), isOn: $state.codeNotifyAttention)
                        .toggleStyle(AnymorphSwitchStyle())
                        .labelsHidden()
                        .disabled(!state.codeNotificationsEnabled)
                }

                MorphSettingsRow(L("Notification Sound"), detail: L("Play the default alert sound")) {
                    EmptyView()
                } trailing: {
                    Toggle(L("Notification Sound"), isOn: $state.codeNotificationSoundEnabled)
                        .toggleStyle(AnymorphSwitchStyle())
                        .labelsHidden()
                        .disabled(!state.codeNotificationsEnabled)
                }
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
        let hasCLI = choice.supportsLocalCLI && (state.nativeCliAvailable[choice.rawValue] == true)
        let hasKey = choice.supportsAPIKey && (state.providerKeyStatus[choice.rawValue] == true)
        let detail: String = {
            var parts: [String] = []
            if choice.supportsLocalCLI {
                parts.append(hasCLI ? L("Local %@ CLI detected", choice.cliBinaryName) : L("%@ CLI not found", choice.cliBinaryName))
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
                if hasCLI || hasKey {
                    AnymorphBadge(hasKey ? L("API Key") : L("Local CLI"))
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
                } else if !hasCLI {
                    AnymorphBadge(L("Not Installed"))
                }
            }
        }
    }

    // MARK: - Harness & MCP

    private var harnessSection: some View {
        CodeHarnessSettingsSection(state: state)
    }
}

// MARK: - Navigation Row

private struct SettingsNavRow: View {
    let section: MorphSettingsSection
    let isSelected: Bool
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
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous)
                    .fill(isSelected ? AnymorphColor.bgSelected : (hovered ? AnymorphColor.bgHover : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.lg, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

// MARK: - Code Harness Settings Section

private struct CodeHarnessSettingsSection: View {
    @Bindable var state: MorphAppState

    @State private var selectedProjectId: String?
    @State private var showsMCPForm = false
    @State private var mcpName = ""
    @State private var mcpTransport: HarnessMCPTransport = .stdio
    @State private var mcpCommand = ""
    @State private var mcpArgs = ""
    @State private var mcpURL = ""
    @State private var mcpHeaders = ""
    @State private var mcpEnv = ""

    @State private var globalAgentsDraft = ""
    @State private var projectAgentsDraft = ""
    @State private var isSavingAgents = false

    @State private var skillDraft: HarnessSkillDraft?

    @State private var showsScriptForm = false
    @State private var scriptName = ""
    @State private var scriptCommand = ""
    @State private var scriptKind: HarnessScriptKind = .custom
    @State private var scriptRunsOnWorktree = false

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

    @State private var isCheckingVersions = false

    private var projects: [CodeProject] { state.codeFolderProjects }
    private var selectedProject: CodeProject? {
        guard let id = selectedProjectId else { return nil }
        return projects.first { $0.id == id }
    }
    private var servers: [CodeMCPServerConfig] { state.codeHarnessConfig?.mcpServers ?? [] }
    private var scripts: [CodeProjectScript] {
        guard let pid = selectedProjectId else { return [] }
        return state.codeProjectScriptsByProject[pid] ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            projectGroup
            if state.isLocalBridgeOutdated {
                versionGroup
            }
            mcpGroup
            agentsGroup
            skillsGroup
            scriptsGroup
            approvalRulesGroup
            permissionRulesGroup
            hooksGroup
            compactSandboxGroup
            if !state.isLocalBridgeOutdated {
                versionGroup
            }
        }
        .task {
            if selectedProjectId == nil {
                selectedProjectId = state.selectedCodeThread?.projectId ?? state.codeFolderProjects.first?.id
            }
            await reloadProjectScoped()
            await state.refreshCodeApprovalRules()
            await state.refreshCodeDaemonHealth()
        }
        .onChange(of: selectedProjectId) { _, _ in
            skillDraft = nil
            showsScriptForm = false
            showsHookForm = false
            showsRuleForm = false
            Task { await reloadProjectScoped() }
        }
    }

    private func reloadProjectScoped() async {
        let pid = selectedProjectId
        await state.refreshCodeHarnessConfig(projectId: pid)
        syncAgentsDrafts()
        await state.refreshCodeSkills(projectId: pid)
        if let pid {
            await state.refreshCodeProjectScripts(projectId: pid)
        }
    }

    private func syncAgentsDrafts() {
        globalAgentsDraft = state.codeHarnessConfig?.agentsMd ?? ""
        projectAgentsDraft = state.codeHarnessConfig?.projectAgentsMd ?? ""
    }

    private var projectGroup: some View {
        MorphSettingsGroup(L("Target Project"), footnote: L("Project AGENTS.md, skills, and scripts apply to the selected repository.")) {
            MorphSettingsRow(
                selectedProject?.name ?? "Global Only",
                detail: selectedProject?.workspacePath ?? "Select a project to also edit repository-scoped settings"
            ) {
                MorphServiceIcon("folder")
            } trailing: {
                MorphPopupButton(selectedProject?.name ?? "Global Only", menuWidth: 260, name: "harness-project") {
                    MorphMenuItem("Global Only", icon: .symbol("globe"), isSelected: selectedProjectId == nil) {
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

    // MARK: MCP Servers

    private var mcpGroup: some View {
        MorphSettingsGroup(
            "MCP Servers",
            footnote: "Configured MCP servers are synced to morphcode, Claude Code, and Codex. Secret header and env values are hidden after saving."
        ) {
            Button(showsMCPForm ? L("Close") : L("Add MCP Server")) {
                withAnimation(AnymorphMotion.base) { showsMCPForm.toggle() }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if state.isLoadingCodeHarnessConfig && state.codeHarnessConfig == nil {
                MorphSettingsRow(L("Loading…"), detail: L("Reading harness configuration"))
            } else if servers.isEmpty && !showsMCPForm {
                MorphSettingsRow(L("No MCP servers configured"), detail: L("Add stdio or HTTP MCP servers to expose extra tools to your agents"))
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
                    "Enable \(server.name)",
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
                Text(L("Environment variables (optional, one KEY=VALUE per line)"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                HarnessCodeEditor(text: $mcpEnv, minHeight: 64, maxHeight: 120)
            } else {
                AnymorphTextField("URL (e.g. https://mcp.example.com/mcp)", text: $mcpURL)
                Text(L("HTTP headers (optional, one KEY: VALUE per line)"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                HarnessCodeEditor(text: $mcpHeaders, minHeight: 64, maxHeight: 120)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) { resetMCPForm() }
                    .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) { addMCPServer() }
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

    // MARK: AGENTS.md

    private var agentsGroup: some View {
        MorphSettingsGroup(
            "Global & Project AGENTS.md",
            footnote: "Saved instructions are synced to AGENTS.md and CLAUDE.md for morphcode, Claude Code, and Codex."
        ) {
            VStack(alignment: .leading, spacing: 8) {
                editorCaption("Global AGENTS.md", path: state.codeHarnessConfig?.agentsMdPath)
                HarnessCodeEditor(text: $globalAgentsDraft, minHeight: 140, maxHeight: 280)
            }
            .padding(16)
            if let project = selectedProject {
                VStack(alignment: .leading, spacing: 8) {
                    editorCaption("\(project.name) · AGENTS.md / CLAUDE.md", path: state.codeHarnessConfig?.projectAgentsPath)
                    HarnessCodeEditor(text: $projectAgentsDraft, minHeight: 140, maxHeight: 280)
                }
                .padding(16)
            }
            HStack(spacing: 8) {
                Text(agentsDirty ? L("Unsaved changes") : L("Synced"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                Spacer(minLength: 8)
                Button(L("Revert")) { syncAgentsDrafts() }
                    .anymorphButton(size: .md, appearance: .secondary)
                    .disabled(!agentsDirty || isSavingAgents)
                Button(isSavingAgents ? L("Saving…") : L("Save & Sync")) { saveAgents() }
                    .anymorphButton(size: .md, appearance: .solid)
                    .disabled(!agentsDirty || isSavingAgents)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var agentsDirty: Bool {
        let config = state.codeHarnessConfig
        let globalChanged = globalAgentsDraft != (config?.agentsMd ?? "")
        let projectChanged = selectedProject != nil && projectAgentsDraft != (config?.projectAgentsMd ?? "")
        return globalChanged || projectChanged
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
        let project = pid != nil && projectAgentsDraft != (config?.projectAgentsMd ?? "") ? projectAgentsDraft : nil
        isSavingAgents = true
        Task {
            let ok = await state.saveCodeHarnessConfig(projectId: pid, agentsMd: global, projectAgentsMd: project)
            isSavingAgents = false
            if ok { syncAgentsDrafts() }
        }
    }

    // MARK: Skills

    private var skillsGroup: some View {
        MorphSettingsGroup(L("Skills (/skill)"), footnote: L("Invoke skills from the composer using /name. Project skills appear only in the selected project.")) {
            Button(skillDraft?.isNew == true ? L("Close") : L("New Skill")) {
                withAnimation(AnymorphMotion.base) {
                    skillDraft = skillDraft?.isNew == true ? nil : HarnessSkillDraft(isProject: selectedProjectId != nil)
                }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if state.codeSkills.isEmpty && skillDraft == nil {
                MorphSettingsRow(L("No skills found"), detail: L("Create a skill to save reusable Markdown instructions as SKILL.md"))
            }
            if let draft = skillDraft, draft.isNew {
                skillEditor
            }
            ForEach(state.codeSkills) { skill in
                if let draft = skillDraft, !draft.isNew, draft.originalName == skill.name, draft.source == skill.source {
                    skillEditor
                } else {
                    skillRow(skill)
                }
            }
        }
    }

    private func skillRow(_ skill: CodeSkillItem) -> some View {
        let deletable = ["global", "project", "custom", "user"].contains(skill.source)
        return MorphSettingsRow("/\(skill.name)", detail: skill.description.isEmpty ? skill.path : skill.description) {
            EmptyView()
        } trailing: {
            HStack(spacing: 6) {
                AnymorphBadge(skill.source)
                Button {
                    withAnimation(AnymorphMotion.base) {
                        skillDraft = HarnessSkillDraft(editing: skill)
                    }
                } label: {
                    Image(systemName: "pencil")
                }
                .morphRound(diameter: 26)
                .help(L("Edit"))
                if deletable {
                    Button {
                        let projectId = skill.source == "project" ? selectedProjectId : nil
                        Task { _ = await state.deleteCodeSkill(name: skill.name, projectId: projectId) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .morphRound(diameter: 26)
                    .help(L("Delete"))
                }
            }
        }
    }

    @ViewBuilder
    private var skillEditor: some View {
        if let draft = skillDraft {
            let binding = Binding<HarnessSkillDraft>(
                get: { skillDraft ?? draft },
                set: { skillDraft = $0 }
            )
            VStack(alignment: .leading, spacing: 10) {
                AnymorphTextField(L("Name (e.g. review-pr)"), text: binding.name)
                    .disabled(!draft.isNew)
                AnymorphTextField(L("Description (when to use this skill)"), text: binding.description)
                if draft.isNew, selectedProject != nil {
                    AnymorphSegmentControl(items: HarnessSkillScope.allCases, selection: binding.scope, label: { $0.label })
                }
                Text(L("SKILL.md Body (Markdown)"))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                HarnessCodeEditor(text: binding.content, minHeight: 160, maxHeight: 320)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button(L("Cancel")) {
                        withAnimation(AnymorphMotion.base) { skillDraft = nil }
                    }
                    .anymorphButton(size: .md, appearance: .secondary)
                    Button(L("Save")) { saveSkill() }
                        .anymorphButton(size: .md, appearance: .solid)
                        .disabled(!(skillDraft?.canSave ?? false))
                }
            }
            .padding(16)
        }
    }

    private func saveSkill() {
        guard let draft = skillDraft, draft.canSave else { return }
        let projectId = draft.scope == .project ? selectedProjectId : nil
        Task {
            let ok = await state.saveCodeSkill(
                name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                description: draft.description.trimmingCharacters(in: .whitespacesAndNewlines),
                content: draft.content,
                projectId: projectId
            )
            if ok {
                withAnimation(AnymorphMotion.base) { skillDraft = nil }
            }
        }
    }

    // MARK: Project Scripts

    private var scriptsGroup: some View {
        MorphSettingsGroup(L("Project Scripts"), footnote: L("Scripts with 'Run on worktree creation' enabled run automatically whenever a new worktree is created.")) {
            if selectedProject != nil {
                Button(showsScriptForm ? L("Close") : L("Add Script")) {
                    withAnimation(AnymorphMotion.base) { showsScriptForm.toggle() }
                }
                .anymorphButton(size: .inline, appearance: .ghost)
            }
        } content: {
            if let project = selectedProject {
                if scripts.isEmpty && !showsScriptForm {
                    MorphSettingsRow(L("No scripts saved"), detail: L("Save setup, dev, test, or lint commands for %@", project.name))
                }
                ForEach(scripts) { script in
                    scriptRow(script, project: project)
                }
                if showsScriptForm {
                    scriptForm(project: project)
                }
            } else {
                MorphSettingsRow(L("Select a project"), detail: L("Scripts are stored per project"))
            }
        }
    }

    private func scriptRow(_ script: CodeProjectScript, project: CodeProject) -> some View {
        let detail = [script.kind, script.command, script.runOnWorktree == true ? "Auto-run on worktree" : nil]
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
                .help(L("Delete"))
            }
        }
    }

    private func scriptForm(project: CodeProject) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            AnymorphTextField(L("Name (e.g. Test)"), text: $scriptName)
            AnymorphTextField(L("Command (e.g. npm test)"), text: $scriptCommand)
            AnymorphSegmentControl(items: HarnessScriptKind.allCases, selection: $scriptKind, label: { $0.rawValue })
            HStack(spacing: 12) {
                Text(L("Run on worktree creation"))
                    .anymorphText(.callout, weight: .emphasis, color: AnymorphColor.fgPrimary)
                Spacer(minLength: 8)
                Toggle(L("Run on worktree creation"), isOn: $scriptRunsOnWorktree)
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(L("Cancel")) { resetScriptForm() }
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

    // MARK: Approval Rules

    private var approvalRulesGroup: some View {
        MorphSettingsGroup(
            "Auto-Allow Rules",
            footnote: L("Added when you pick 'Always allow this prefix' on an approval card.")
        ) {
            if state.codeApprovalRules.isEmpty {
                MorphSettingsRow(L("No auto-allow rules"), detail: L("Approve commands with 'Always allow' to add prefix rules here"))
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
            .help(L("Delete"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 52)
    }

    // MARK: Auto-Compact & Sandbox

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
            "Auto-Compact & Network Sandbox",
            footnote: "Synced to morphcode, Claude Code, and Codex configuration."
        ) {
            MorphSettingsRow(L("Auto-Compact Context"), detail: L("Automatically summarize conversation when context approaches the threshold")) {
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
            MorphSettingsRow(L("Compact Threshold"), detail: L("Trigger compaction once token usage reaches this limit")) {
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
            footnote: L("Shell commands executed before/after tool use, on notifications, or when a turn finishes.")
        ) {
            Button(showsHookForm ? L("Close") : L("Add Hook")) {
                withAnimation(AnymorphMotion.base) { showsHookForm.toggle() }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if hooks.isEmpty && !showsHookForm {
                MorphSettingsRow(L("No hooks configured"), detail: L("Example: run a formatter after Edit|Write or chime on Stop"))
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
                "Enable \(hook.command)",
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
            .help(L("Delete"))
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
                Button(L("Cancel")) { resetHookForm() }
                    .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) { addHook() }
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

    // MARK: Permission Rules

    private var permissionRules: [CodeHarnessPermissionRule] {
        state.codeHarnessConfig?.permissionRules ?? []
    }

    private var permissionRulesGroup: some View {
        MorphSettingsGroup(
            "Permission Rules (Allow · Ask · Deny)",
            footnote: "Fine-grained tool policies enforced by the local morphcode harness."
        ) {
            Button(showsRuleForm ? L("Close") : L("Add Rule")) {
                withAnimation(AnymorphMotion.base) { showsRuleForm.toggle() }
            }
            .anymorphButton(size: .inline, appearance: .ghost)
        } content: {
            if permissionRules.isEmpty && !showsRuleForm {
                MorphSettingsRow(L("No permission rules"), detail: L("Example: deny Bash rm -rf or allow WebFetch docs.example.com"))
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
            .help(L("Delete"))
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
                MorphPopupButton("Pick Tool", menuWidth: 200, name: "harness-rule-tool") {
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
                Button(L("Cancel")) { resetRuleForm() }
                    .anymorphButton(size: .md, appearance: .secondary)
                Button(L("Save")) { addPermissionRule() }
                    .anymorphButton(size: .md, appearance: .solid)
                    .disabled(ruleTool.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private static let permissionRuleTools = ["Bash", L("Read"), "Write", L("Edit"), "WebFetch", "MCP"]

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

    // MARK: Shared Helpers

    @ViewBuilder
    private func scopePicker(selection: Binding<HarnessEntryScope>) -> some View {
        if selectedProject != nil {
            AnymorphSegmentControl(items: HarnessEntryScope.allCases, selection: selection, label: { $0.label })
        } else {
            Text(L("Saved globally because no project is selected."))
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

    // MARK: Local Daemon Version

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
            MorphSettingsRow(L("Protocol"), detail: state.localBridgeHealth?.protocolVersion.map { "v\($0)" } ?? L("Not checked yet")) {
                MorphServiceIcon("arrow.left.arrow.right")
            } trailing: {
                Button(isCheckingVersions ? L("Checking…") : L("Check Again")) {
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
        guard let version, !version.isEmpty else { return L("Not connected") }
        var parts = ["v\(version)"]
        if let status = health?.status, !status.isEmpty {
            parts.append(status)
        }
        if let caps = health?.capabilities, !caps.isEmpty {
            parts.append("\(caps.count) capabilities")
        }
        return parts.joined(separator: " · ")
    }

    private func compatibilityLabel(_ version: String?, health: CodeDaemonHealth?) -> String {
        guard let version, !version.isEmpty else { return L("Unknown") }
        if version.compare(MorphAppState.minimumSupportedDaemonVersion, options: .numeric) == .orderedAscending {
            return L("Update recommended")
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
        case .inherit: return L("Default (inherit)")
        case .restricted: return L("Restricted")
        case .open: return L("Open")
        }
    }

    var detail: String {
        switch self {
        case .inherit: return L("Follow each provider's default network settings")
        case .restricted: return L("Block WebFetch/WebSearch and strip outbound proxies")
        case .open: return L("Unrestricted network access")
        }
    }
}

private enum HarnessHookEvent: String, CaseIterable, Identifiable, Hashable {
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case notification = "Notification"
    case stop = "Stop"

    var id: String { rawValue }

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
        case .allow: return L("Allow")
        case .ask: return L("Ask")
        case .deny: return L("Deny")
        }
    }
}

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

private enum HarnessSkillScope: String, CaseIterable, Identifiable, Hashable {
    case global
    case project

    var id: String { rawValue }

    var label: String {
        switch self {
        case .global: return L("Global")
        case .project: return L("This Project")
        }
    }
}

private struct HarnessSkillDraft: Equatable {
    var originalName: String?
    var source: String?
    var name = ""
    var description = ""
    var content = ""
    var scope: HarnessSkillScope = .global

    var isNew: Bool { originalName == nil }

    var canSave: Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return clean.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    init(isProject: Bool) {
        scope = isProject ? .project : .global
    }

    init(editing skill: CodeSkillItem) {
        originalName = skill.name
        source = skill.source
        name = skill.name
        description = skill.description
        content = skill.content ?? ""
        scope = skill.source == "project" ? .project : .global
    }
}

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
