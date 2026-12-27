import SwiftUI
import MorphCore

/// Orchestrator & per-provider execution harness settings for local Morph Code.
struct MorphProviderHarnessesSection: View {
    @Bindable var state: MorphAppState
    @State private var showsWorkerHarnessOverride = false

    private struct ProviderSpec: Identifiable {
        let id: String
        let title: String
        let cliName: String
        let brand: MorphBrand
        let nativeOnly: Bool
    }

    private let providers: [ProviderSpec] = [
        ProviderSpec(id: "claude", title: "Claude", cliName: "claude", brand: .claude, nativeOnly: false),
        ProviderSpec(id: "codex", title: "Codex", cliName: "codex", brand: .openai, nativeOnly: false),
        ProviderSpec(id: "agy", title: "Antigravity (Agy)", cliName: "agy", brand: .gemini, nativeOnly: true),
    ]

    private var hasDivergentWorkerHarness: Bool {
        providers.filter { !$0.nativeOnly }.contains { spec in
            let base = (state.providerHarnesses[spec.id] ?? "morphcode").lowercased()
            let worker = (state.workerHarnesses[spec.id] ?? "morphcode").lowercased()
            return base != worker
        }
    }

    /// Curated models for the Orchestrator picker.
    private var orchestratorModelOptions: [CodeModelOption] {
        CodeModelMenu.orchestratorOptions(in: state.availableCodeModels)
    }

    private func concreteModelSections(selection: String) -> CodeModelMenu.Sections {
        let concrete = state.availableCodeModels.filter { opt in
            let id = opt.id.lowercased()
            return id != "auto" && id != "orchestrator"
        }
        return CodeModelMenu.sections(concrete, selection: selection)
    }

    private func providerDisplayName(for modelId: String) -> String {
        if let opt = CodeModelMenu.current(modelId, in: state.availableCodeModels) {
            return MorphEngine.name(for: opt.provider)
        }
        let prefix = modelId.split(separator: "/").first.map(String.init) ?? modelId
        return MorphEngine.name(for: prefix)
    }

    private func cliStatusLabel(for spec: ProviderSpec) -> String {
        #if os(macOS)
        if let status = state.nativeCliInstallStatus[spec.id] {
            switch status {
            case .installing:
                return L("Installing %@ CLI automatically…", spec.cliName)
            case .installed:
                return L("%@ CLI installed", spec.cliName)
            case .failed(let message):
                return "\(spec.cliName) CLI \(message)"
            case .notInstalled:
                return L("%@ CLI not installed", spec.cliName)
            case .checking:
                return L("Checking %@ CLI", spec.cliName)
            }
        }
        #endif
        if let installed = state.nativeCliAvailable[spec.id] {
            return installed ? L("%@ CLI installed", spec.cliName) : L("%@ CLI not installed", spec.cliName)
        }
        return L("Checking %@ CLI", spec.cliName)
    }

    @ViewBuilder
    private func localInstallActionButton(for spec: ProviderSpec) -> some View {
        #if os(macOS)
        if let tool = NativeCLITool(rawValue: spec.id) {
            let status = state.nativeCliInstallStatus[spec.id]
            let isInstalled = (status?.isInstalled ?? false) || (state.nativeCliAvailable[spec.id] == true)
            let isInstalling = status?.isInstalling ?? false
            if isInstalling {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
            } else if !isInstalled {
                let isRetry: Bool = {
                    if case .failed = status { return true }
                    return false
                }()
                Button(isRetry ? L("Reinstall") : L("Install")) {
                    state.installNativeCLI(tool, force: isRetry)
                }
                .buttonStyle(AnymorphButtonStyle(size: .inline, appearance: .light))
            }
        }
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            MorphSettingsGroup(
                L("Orchestrator"),
                footnote: L("When you select Orchestrator in the model menu, the model below breaks down and verifies tasks while running subagents in parallel with the default worker model.")
            ) {
                let isAgyOrch = state.orchestratorModel.lowercased().hasPrefix("agy/")
                MorphSettingsRow(
                    L("Orchestrator Model"),
                    detail: isAgyOrch
                        ? L("%@ · Official agy CLI + local worker MCP", providerDisplayName(for: state.orchestratorModel))
                        : L("%@ · morphcode Go Harness", providerDisplayName(for: state.orchestratorModel))
                ) {
                    EmptyView()
                } trailing: {
                    let current = state.orchestratorModel
                    MorphPopupButton(
                        CodeModelMenu.name(of: current, in: state.availableCodeModels),
                        brand: CodeModelMenu.current(current, in: state.availableCodeModels).flatMap(MorphBrand.init(codeModel:))
                            ?? MorphBrand(codeModelId: current),
                        disabled: state.isSavingProviderHarnesses,
                        menuWidth: 280,
                        name: "orchestrator-model"
                    ) {
                        ForEach(orchestratorModelOptions) { option in
                            let subtitle = CodeModelMenu.unavailableReason(option)
                                ?? CodeModelMenu.purpose(option)
                                ?? (option.detail.isEmpty ? nil : option.detail)
                            MorphMenuItem(
                                CodeModelMenu.name(option),
                                subtitle: subtitle,
                                isSelected: CodeModelMenu.isSameModel(option.id, current),
                                isMuted: option.available == false,
                                id: "orch-\(option.id)"
                            ) {
                                guard option.id != current else { return }
                                Task { await state.setOrchestratorModel(option.id) }
                            }
                        }
                    }
                }

                MorphSettingsRow(
                    L("Default Worker Model"),
                    detail: state.workerDefaultModel.isEmpty
                        ? L("Uses the same model as the orchestrator when no worker model is specified")
                        : L("%@ · Default when no worker model is specified", providerDisplayName(for: state.workerDefaultModel))
                ) {
                    EmptyView()
                } trailing: {
                    let current = state.workerDefaultModel
                    let sections = concreteModelSections(selection: current)
                    let title = current.isEmpty
                        ? L("Same as orchestrator")
                        : CodeModelMenu.name(of: current, in: state.availableCodeModels)
                    let brand: MorphBrand? = current.isEmpty
                        ? nil
                        : (CodeModelMenu.current(current, in: state.availableCodeModels).flatMap(MorphBrand.init(codeModel:))
                            ?? MorphBrand(codeModelId: current))
                    MorphPopupButton(
                        title,
                        brand: brand,
                        disabled: state.isSavingProviderHarnesses,
                        menuWidth: 300,
                        name: "worker-default-model"
                    ) {
                        MorphMenuItem(
                            L("Same as orchestrator"),
                            subtitle: L("Use the orchestrator model (%@)", CodeModelMenu.name(of: state.orchestratorModel, in: state.availableCodeModels)),
                            isSelected: current.isEmpty,
                            id: "worker-inherit"
                        ) {
                            guard !current.isEmpty else { return }
                            Task { await state.setWorkerDefaultModel("") }
                        }
                        if !sections.main.isEmpty {
                            MorphMenuDivider()
                        }
                        MorphCodeModelRows(sections: sections, selection: current) { id in
                            guard id != current else { return }
                            Task { await state.setWorkerDefaultModel(id) }
                        }
                        MorphCodeMoreModels(groups: sections.more, selection: current) { id in
                            guard id != current else { return }
                            Task { await state.setWorkerDefaultModel(id) }
                        }
                    }
                }

                let effectiveWorkerModel = state.workerDefaultModel.isEmpty ? state.orchestratorModel : state.workerDefaultModel
                let workerEfforts = CodeModelMenu.efforts(of: effectiveWorkerModel, in: state.availableCodeModels)
                if !workerEfforts.isEmpty {
                    let selectedWorkerEffort = CodeReasoningEffort(rawValue: state.workerEffort)
                    MorphSettingsRow(
                        L("Worker Effort"),
                        detail: selectedWorkerEffort == nil
                            ? L("Follows the orchestrator's Effort setting from the thread composer")
                            : L("Fixed to %@ when running worker subagents", selectedWorkerEffort!.label)
                    ) {
                        EmptyView()
                    } trailing: {
                        MorphPopupButton(
                            selectedWorkerEffort?.label ?? L("Same as orchestrator"),
                            disabled: state.isSavingProviderHarnesses,
                            menuWidth: 268,
                            name: "worker-effort"
                        ) {
                            MorphMenuItem(
                                L("Same as orchestrator"),
                                subtitle: L("Apply the Effort selected in the thread composer to workers"),
                                isSelected: selectedWorkerEffort == nil,
                                id: "worker-effort-inherit"
                            ) {
                                guard selectedWorkerEffort != nil else { return }
                                Task { await state.setWorkerEffort("") }
                            }
                            MorphMenuDivider()
                            ForEach(workerEfforts) { level in
                                MorphMenuItem(
                                    level.label,
                                    tag: level == .medium ? MorphMenuTag(L("Recommended")) : nil,
                                    isSelected: selectedWorkerEffort == level,
                                    id: "worker-effort-\(level.rawValue)"
                                ) {
                                    guard selectedWorkerEffort != level else { return }
                                    Task { await state.setWorkerEffort(level.rawValue) }
                                }
                            }
                        }
                    }
                }
            }

            MorphSettingsGroup(
                L("Provider Execution Mode"),
                footnote: L("For Claude and Codex, choose between the default morphcode runtime (no external CLI) or the official native CLI. Antigravity always runs via the official agy CLI. Workers inherit these defaults unless overridden below.")
            ) {
                ForEach(providers) { spec in
                    let currentMode: CodeProviderHarnessMode = spec.nativeOnly
                        ? .native
                        : (CodeProviderHarnessMode(
                            rawValue: (state.providerHarnesses[spec.id] ?? "morphcode").lowercased()
                        ) ?? .morphcode)
                    let cliState = cliStatusLabel(for: spec)
                    let statusDetail: String = {
                        if spec.nativeOnly {
                            return L("Official %1$@ CLI (fixed) · %2$@", spec.cliName, cliState)
                        }
                        if currentMode == .morphcode {
                            return L("Built-in morphcode Go Harness · %@", cliState)
                        }
                        return L("Official %1$@ CLI proxy · %2$@", spec.cliName, cliState)
                    }()

                    MorphSettingsRow(spec.title, detail: statusDetail) {
                        MorphServiceIcon(brand: spec.brand)
                    } trailing: {
                        HStack(spacing: 8) {
                            localInstallActionButton(for: spec)
                            AnymorphSegmentControl(
                                items: CodeProviderHarnessMode.allCases,
                                selection: Binding(
                                    get: { currentMode },
                                    set: { newMode in
                                        guard !spec.nativeOnly, newMode != currentMode else { return }
                                        Task {
                                            await state.setProviderHarness(
                                                provider: spec.id,
                                                mode: newMode,
                                                syncWorker: !showsWorkerHarnessOverride
                                            )
                                        }
                                    }
                                ),
                                label: { $0.label }
                            )
                            .opacity(spec.nativeOnly ? 0.55 : 1)
                            .disabled(spec.nativeOnly || state.isSavingProviderHarnesses)
                        }
                    }
                }

                MorphSettingsRow(
                    L("Override Worker Execution Mode"),
                    detail: showsWorkerHarnessOverride
                        ? L("Use a separate execution mode for orchestrator workers only")
                        : L("When off, workers use the provider execution mode above")
                ) {
                    EmptyView()
                } trailing: {
                    Toggle(
                        L("Override Worker Execution Mode"),
                        isOn: Binding(
                            get: { showsWorkerHarnessOverride },
                            set: { enabled in
                                withAnimation(AnymorphMotion.base) {
                                    showsWorkerHarnessOverride = enabled
                                }
                                if !enabled && hasDivergentWorkerHarness {
                                    Task {
                                        await state.syncWorkerHarnessesToProviders()
                                    }
                                }
                            }
                        )
                    )
                    .toggleStyle(AnymorphSwitchStyle())
                    .labelsHidden()
                    .disabled(state.isSavingProviderHarnesses)
                }

                if showsWorkerHarnessOverride {
                    ForEach(providers.filter { !$0.nativeOnly }) { spec in
                        let workerMode: CodeProviderHarnessMode = CodeProviderHarnessMode(
                            rawValue: (state.workerHarnesses[spec.id] ?? "morphcode").lowercased()
                        ) ?? .morphcode
                        let cliLabel = cliStatusLabel(for: spec)
                        let detail = workerMode == .morphcode
                            ? L("Worker: morphcode Go Harness · %@", cliLabel)
                            : L("Worker: Official %1$@ CLI subagent · %2$@", spec.cliName, cliLabel)

                        MorphSettingsRow(L("%@ Worker", spec.title), detail: detail) {
                            MorphServiceIcon(brand: spec.brand)
                        } trailing: {
                            AnymorphSegmentControl(
                                items: CodeProviderHarnessMode.allCases,
                                selection: Binding(
                                    get: { workerMode },
                                    set: { newMode in
                                        guard newMode != workerMode else { return }
                                        Task {
                                            await state.setWorkerHarness(provider: spec.id, mode: newMode)
                                        }
                                    }
                                ),
                                label: { $0.label }
                            )
                            .disabled(state.isSavingProviderHarnesses)
                        }
                    }
                }
            }
        }
        .task {
            await state.loadProviderHarnesses()
            if hasDivergentWorkerHarness {
                showsWorkerHarnessOverride = true
            }
        }
    }
}

/// Dynamic Custom Provider management section (OpenRouter, Groq, xAI, Ollama, Anthropic-compatible, etc.).
struct MorphCustomProvidersSection: View {
    @Bindable var state: MorphAppState

    @State private var showsAddForm = false
    @State private var providerId = ""
    @State private var providerName = ""
    @State private var protocolKind: CustomProviderProtocol = .openAIChat
    @State private var baseURL = ""
    @State private var apiKey = ""
    @State private var modelsCSV = ""
    @State private var isSaving = false

    var body: some View {
        MorphSettingsGroup(
            "Custom Model Providers",
            footnote: "Add any OpenAI- or Anthropic-compatible endpoint (OpenRouter, Ollama, Groq, xAI, or self-hosted gateways) to use with morphcode's full toolset."
        ) {
            Button(showsAddForm ? L("Close") : L("Add Provider")) {
                withAnimation(AnymorphMotion.base) {
                    showsAddForm.toggle()
                }
            }
            .anymorphButton(size: .inline, appearance: showsAddForm ? .ghost : .solid)
        } content: {
            if showsAddForm {
                addFormView
            }

            if state.customProviders.isEmpty {
                MorphSettingsRow(
                    "No custom providers configured",
                    detail: L("Add OpenRouter, Ollama, xAI, Groq, or any OpenAI/Anthropic-compatible endpoint.")
                ) {
                    MorphServiceIcon("cpu")
                } trailing: {
                    EmptyView()
                }
            } else {
                ForEach(state.customProviders) { provider in
                    MorphSettingsRow(
                        provider.name,
                        detail: L("%1$@ · %2$@ · %3$@ models · %4$@", provider.id, provider.protocolKind.label, provider.models?.count ?? 0, provider.baseUrl)
                    ) {
                        if let brand = MorphBrand(provider: provider.id) {
                            MorphServiceIcon(brand: brand)
                        } else {
                            MorphServiceIcon("server.rack")
                        }
                    } trailing: {
                        HStack(spacing: 6) {
                            Button(L("Discover Models")) {
                                Task { await state.discoverCustomProviderModels(id: provider.id) }
                            }
                            .anymorphButton(size: .inline, appearance: .secondary)

                            Button(L("Remove")) {
                                Task { await state.deleteCustomProvider(id: provider.id) }
                            }
                            .anymorphButton(size: .inline, appearance: .ghost)
                        }
                    }
                }
            }
        }
        .task {
            await state.loadCustomProviders()
        }
    }

    private var addFormView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !state.customProviderPresets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.customProviderPresets) { preset in
                            Button(preset.name) {
                                applyPreset(preset)
                            }
                            .anymorphButton(size: .inline, appearance: providerId == preset.id ? .solid : .secondary)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Provider ID"))
                        .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                    TextField(L("e.g. openrouter, ollama"), text: $providerId)
                        .textFieldStyle(.plain)
                        .anymorphInputSurface()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Display Name"))
                        .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                    TextField(L("e.g. OpenRouter"), text: $providerName)
                        .textFieldStyle(.plain)
                        .anymorphInputSurface()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L("Protocol"))
                    .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                AnymorphSegmentControl(
                    items: CustomProviderProtocol.allCases,
                    selection: $protocolKind,
                    label: { $0.label }
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L("Base URL"))
                    .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                TextField("https://openrouter.ai/api/v1", text: $baseURL)
                    .textFieldStyle(.plain)
                    .anymorphInputSurface()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L("API Key (optional for local Ollama)"))
                    .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                SecureField("sk-...", text: $apiKey)
                    .textFieldStyle(.plain)
                    .anymorphInputSurface()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L("Model IDs (comma-separated · leave empty to auto-discover via /models)"))
                    .anymorphText(.caption, color: AnymorphColor.fgSecondary)
                TextField(L("e.g. anthropic/claude-sonnet-4, google/gemini-2.5-pro"), text: $modelsCSV)
                    .textFieldStyle(.plain)
                    .anymorphInputSurface()
            }

            HStack {
                Spacer()
                Button(isSaving ? L("Saving…") : L("Save")) {
                    Task { await submitForm() }
                }
                .anymorphButton(size: .md, appearance: .solid)
                .disabled(isSaving || providerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private func applyPreset(_ preset: CustomProviderPreset) {
        providerId = preset.id
        providerName = preset.name
        protocolKind = preset.protocolKind
        baseURL = preset.baseUrl
        modelsCSV = (preset.defaultModels ?? []).map(\.id).joined(separator: ", ")
    }

    private func submitForm() async {
        isSaving = true
        defer { isSaving = false }
        let parsedModels: [CustomModelSpec] = modelsCSV
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { CustomModelSpec(id: $0) }
        let trimmedBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = UpsertCustomProviderRequest(
            id: providerId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: providerName.trimmingCharacters(in: .whitespacesAndNewlines),
            protocolKind: protocolKind,
            baseUrl: trimmedBaseURL,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            headers: state.customProviderPresets.first { $0.baseUrl == trimmedBaseURL }?.headers,
            models: parsedModels.isEmpty ? nil : parsedModels,
            enabled: true,
            discoverModels: parsedModels.isEmpty
        )
        if await state.saveCustomProvider(req) {
            providerId = ""
            providerName = ""
            baseURL = ""
            apiKey = ""
            modelsCSV = ""
            withAnimation(AnymorphMotion.base) {
                showsAddForm = false
            }
        }
    }
}

private extension View {
    func anymorphInputSurface() -> some View {
        self
            .anymorphText(.body)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(AnymorphColor.bgCard)
            .clipShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                    .stroke(AnymorphColor.strokeBase, lineWidth: 1)
            )
    }
}
