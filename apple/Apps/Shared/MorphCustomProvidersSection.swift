import SwiftUI
import MorphCore

/// Orchestrator & per-provider execution harness settings for local Morph Code.
struct MorphProviderHarnessesSection: View {
    @Bindable var state: MorphAppState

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

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            MorphSettingsGroup(
                L("Orchestrator"),
                footnote: L("When you pick Orchestrator in the model menu, the selected model decomposes and verifies tasks and dispatches worker subagents.")
            ) {
                let isAgyOrch = state.orchestratorModel.lowercased().hasPrefix("agy/")
                MorphSettingsRow(
                    "Orchestrator Model",
                    detail: isAgyOrch
                        ? "\(providerDisplayName(for: state.orchestratorModel)) · Official agy CLI (ACP)"
                        : "\(providerDisplayName(for: state.orchestratorModel)) · morphcode Go harness"
                ) {
                    EmptyView()
                } trailing: {
                    let current = state.orchestratorModel
                    let sections = concreteModelSections(selection: current)
                    MorphPopupButton(
                        CodeModelMenu.name(of: current, in: state.availableCodeModels),
                        brand: CodeModelMenu.current(current, in: state.availableCodeModels).flatMap(MorphBrand.init(codeModel:))
                            ?? MorphBrand(codeModelId: current),
                        disabled: state.isSavingProviderHarnesses,
                        menuWidth: 300,
                        name: "orchestrator-model"
                    ) {
                        MorphCodeModelRows(sections: sections, selection: current) { id in
                            guard id != current else { return }
                            Task { await state.setOrchestratorModel(id) }
                        }
                        MorphCodeMoreModels(groups: sections.more, selection: current) { id in
                            guard id != current else { return }
                            Task { await state.setOrchestratorModel(id) }
                        }
                    }
                }

                MorphSettingsRow(
                    "Default Worker Model",
                    detail: state.workerDefaultModel.isEmpty
                        ? "Workers inherit the Orchestrator model unless overridden"
                        : "\(providerDisplayName(for: state.workerDefaultModel)) · default model for worker subagents"
                ) {
                    EmptyView()
                } trailing: {
                    let current = state.workerDefaultModel
                    let sections = concreteModelSections(selection: current)
                    let title = current.isEmpty
                        ? "Same as Orchestrator"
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
                            "Same as Orchestrator",
                            subtitle: L("Use %@", CodeModelMenu.name(of: state.orchestratorModel, in: state.availableCodeModels)),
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
                        "Worker Effort",
                        detail: selectedWorkerEffort == nil
                            ? "Follows the composer's selected reasoning effort"
                            : "Fixed at \(selectedWorkerEffort!.label) for worker subagents"
                    ) {
                        EmptyView()
                    } trailing: {
                        MorphPopupButton(
                            selectedWorkerEffort?.label ?? "Same as Orchestrator",
                            disabled: state.isSavingProviderHarnesses,
                            menuWidth: 268,
                            name: "worker-effort"
                        ) {
                            MorphMenuItem(
                                "Same as Orchestrator",
                                subtitle: L("Inherit effort from the thread composer"),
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

                ForEach(providers) { spec in
                    let workerMode: CodeProviderHarnessMode = spec.nativeOnly
                        ? .native
                        : (CodeProviderHarnessMode(
                            rawValue: (state.workerHarnesses[spec.id] ?? "morphcode").lowercased()
                        ) ?? .morphcode)
                    let cliInstalled = state.nativeCliAvailable[spec.id]
                    let cliLabel: String = {
                        if let installed = cliInstalled {
                            return installed ? L("%@ CLI installed", spec.cliName) : L("%@ CLI not found", spec.cliName)
                        }
                        return L("Checking %@ CLI", spec.cliName)
                    }()
                    let detail = spec.nativeOnly
                        ? "Worker: official \(spec.cliName) CLI (ACP) · \(cliLabel)"
                        : (workerMode == .morphcode
                            ? "Worker: built-in morphcode Go harness · \(cliLabel)"
                            : "Worker: official \(spec.cliName) CLI · \(cliLabel)")

                    MorphSettingsRow(L("%@ Worker", spec.title), detail: detail) {
                        MorphServiceIcon(brand: spec.brand)
                    } trailing: {
                        if spec.nativeOnly {
                            AnymorphBadge(L("Native CLI"))
                        } else {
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

            MorphSettingsGroup(
                "Default Provider Harness",
                footnote: "Choose whether Claude and Codex run through morphcode's built-in Go harness (zero external CLI dependency) or their official local CLI. Antigravity (Agy) runs exclusively via the official local agy CLI (ACP)."
            ) {
                ForEach(providers) { spec in
                    let currentMode: CodeProviderHarnessMode = spec.nativeOnly
                        ? .native
                        : (CodeProviderHarnessMode(
                            rawValue: (state.providerHarnesses[spec.id] ?? "morphcode").lowercased()
                        ) ?? .morphcode)
                    let cliInstalled = state.nativeCliAvailable[spec.id]
                    let cliState: String = {
                        if let installed = cliInstalled {
                            return installed ? L("%@ CLI installed", spec.cliName) : L("%@ CLI not found", spec.cliName)
                        }
                        return L("Checking %@ CLI", spec.cliName)
                    }()
                    let statusDetail = spec.nativeOnly
                        ? "Official \(spec.cliName) CLI (ACP) · \(cliState)"
                        : (currentMode == .morphcode
                            ? "Built-in morphcode Go harness · \(cliState)"
                            : "Official \(spec.cliName) CLI · \(cliState)")

                    MorphSettingsRow(spec.title, detail: statusDetail) {
                        MorphServiceIcon(brand: spec.brand)
                    } trailing: {
                        if spec.nativeOnly {
                            AnymorphBadge(L("Native CLI"))
                        } else {
                            AnymorphSegmentControl(
                                items: CodeProviderHarnessMode.allCases,
                                selection: Binding(
                                    get: { currentMode },
                                    set: { newMode in
                                        guard newMode != currentMode else { return }
                                        Task {
                                            await state.setProviderHarness(provider: spec.id, mode: newMode)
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
        }
    }
}

/// Dynamic Custom Provider management section (OpenRouter, Venice, Groq, xAI, Ollama, Anthropic-compatible, etc.).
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
            footnote: "Add any OpenAI- or Anthropic-compatible endpoint (OpenRouter, Ollama, Groq, xAI, Venice, or self-hosted gateways) to use with morphcode's full toolset."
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
        let req = UpsertCustomProviderRequest(
            id: providerId.trimmingCharacters(in: .whitespacesAndNewlines),
            name: providerName.trimmingCharacters(in: .whitespacesAndNewlines),
            protocolKind: protocolKind,
            baseUrl: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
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
