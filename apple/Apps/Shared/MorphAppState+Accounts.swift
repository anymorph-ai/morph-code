import Foundation
import MorphCore

extension MorphAppState {
    // MARK: - Local Custom Providers

    public func loadCustomProviders() async {
        isLoadingCustomProviders = true
        defer { isLoadingCustomProviders = false }
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            return
        }
        do {
            let res = try await transport.fetchCustomProviders()
            customProviders = res.providers
            if let presets = res.presets, !presets.isEmpty {
                customProviderPresets = presets
            }
        } catch {
            // Daemon may not expose custom providers yet.
        }
    }

    @discardableResult
    public func saveCustomProvider(_ request: UpsertCustomProviderRequest) async -> Bool {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            showError("Unable to connect to the local morphcode daemon.")
            return false
        }
        do {
            let res = try await transport.upsertCustomProvider(request)
            await loadCustomProviders()
            await refreshCodeState()
            if let warn = res.discoverWarning, !warn.isEmpty {
                showInfo(L("Saved %1$@ (model discovery warning: %2$@)", res.provider.name, warn))
            } else {
                showInfo(L("Saved provider %@.", res.provider.name))
            }
            return true
        } catch {
            showError(L("Failed to save provider: %@", error.localizedDescription))
            return false
        }
    }

    public func deleteCustomProvider(id: String) async {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            try await transport.deleteCustomProvider(id: id)
            await loadCustomProviders()
            await refreshCodeState()
            showInfo(L("Removed provider %@.", id))
        } catch {
            showError(L("Failed to remove provider: %@", error.localizedDescription))
        }
    }

    public func discoverCustomProviderModels(id: String) async {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let res = try await transport.discoverCustomProviderModels(id: id, save: true)
            await loadCustomProviders()
            await refreshCodeState()
            showInfo(L("Loaded %1$@ models for %2$@.", res.models.count, res.provider.name))
        } catch {
            showError(L("Failed to discover models: %@", error.localizedDescription))
        }
    }

    // MARK: - Per-Provider Execution Harness (Morph Harness vs Native CLI)

    public func loadProviderHarnesses() async {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            return
        }
        do {
            let cfg = try await transport.fetchCodeHarnessConfig(projectId: nil)
            if let map = cfg.providerHarnesses, !map.isEmpty {
                providerHarnesses = map
            } else {
                providerHarnesses = ["claude": "morphcode", "codex": "morphcode", "agy": "native"]
            }
            if let orchModel = cfg.orchestratorModel?.trimmingCharacters(in: .whitespacesAndNewlines), !orchModel.isEmpty {
                orchestratorModel = orchModel
            } else {
                orchestratorModel = "claude/claude-sonnet-5-5"
            }
            workerDefaultModel = cfg.workerDefaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            workerEffort = cfg.workerEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if let workers = cfg.workerHarnesses, !workers.isEmpty {
                workerHarnesses = workers
            } else {
                workerHarnesses = ["claude": "morphcode", "codex": "morphcode", "agy": "native"]
            }
            nativeCliAvailable = cfg.nativeCliAvailable ?? [:]
        } catch {
            // Keep defaults when daemon is offline or older.
        }
    }

    public func setOrchestratorModel(_ modelId: String) async {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let prev = orchestratorModel
        orchestratorModel = trimmed
        isSavingProviderHarnesses = true
        defer { isSavingProviderHarnesses = false }

        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            orchestratorModel = prev
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let cfg = try await transport.saveCodeOrchestratorConfig(
                orchestratorModel: trimmed,
                workerDefaultModel: nil,
                workerEffort: nil,
                workerHarnesses: nil
            )
            if let saved = cfg.orchestratorModel, !saved.isEmpty {
                orchestratorModel = saved
            }
            if let avail = cfg.nativeCliAvailable {
                nativeCliAvailable = avail
            }
            await refreshCodeState()
            let label = CodeModelMenu.name(of: orchestratorModel, in: availableCodeModels)
            showInfo(L("Orchestrator model set to %@.", label))
        } catch {
            orchestratorModel = prev
            showError(L("Failed to save orchestrator model: %@", error.localizedDescription))
        }
    }

    public func setWorkerDefaultModel(_ modelId: String) async {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let prev = workerDefaultModel
        workerDefaultModel = trimmed
        isSavingProviderHarnesses = true
        defer { isSavingProviderHarnesses = false }

        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            workerDefaultModel = prev
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            var nextEffort: String? = nil
            if let currentEffort = CodeReasoningEffort(rawValue: workerEffort) {
                let effectiveModel = trimmed.isEmpty ? orchestratorModel : trimmed
                let supported = CodeModelMenu.efforts(of: effectiveModel, in: availableCodeModels)
                if !supported.isEmpty {
                    let snapped = currentEffort.nearest(in: supported)
                    if snapped != currentEffort {
                        nextEffort = snapped.rawValue
                        workerEffort = snapped.rawValue
                    }
                }
            }
            let cfg = try await transport.saveCodeOrchestratorConfig(
                orchestratorModel: nil,
                workerDefaultModel: trimmed,
                workerEffort: nextEffort,
                workerHarnesses: nil
            )
            workerDefaultModel = cfg.workerDefaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed
            if let savedEffort = cfg.workerEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                workerEffort = savedEffort
            }
            if let avail = cfg.nativeCliAvailable {
                nativeCliAvailable = avail
            }
            let label = workerDefaultModel.isEmpty
                ? "Same as Orchestrator"
                : CodeModelMenu.name(of: workerDefaultModel, in: availableCodeModels)
            showInfo(L("Default worker model set to %@.", label))
        } catch {
            workerDefaultModel = prev
            showError(L("Failed to save default worker model: %@", error.localizedDescription))
        }
    }

    public func setWorkerEffort(_ rawEffort: String) async {
        let trimmed = rawEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prev = workerEffort
        workerEffort = trimmed
        isSavingProviderHarnesses = true
        defer { isSavingProviderHarnesses = false }

        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            workerEffort = prev
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let cfg = try await transport.saveCodeOrchestratorConfig(
                orchestratorModel: nil,
                workerDefaultModel: nil,
                workerEffort: trimmed,
                workerHarnesses: nil
            )
            workerEffort = cfg.workerEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? trimmed
            if let avail = cfg.nativeCliAvailable {
                nativeCliAvailable = avail
            }
            let label = CodeReasoningEffort(rawValue: workerEffort)?.label ?? "Same as Orchestrator"
            showInfo(L("Worker effort set to %@.", label))
        } catch {
            workerEffort = prev
            showError(L("Failed to save worker effort: %@", error.localizedDescription))
        }
    }

    public func setWorkerHarness(provider: String, mode: CodeProviderHarnessMode) async {
        let key = provider.lowercased()
        let prev = workerHarnesses
        workerHarnesses[key] = mode.rawValue
        isSavingProviderHarnesses = true
        defer { isSavingProviderHarnesses = false }

        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            workerHarnesses = prev
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let cfg = try await transport.saveCodeOrchestratorConfig(
                orchestratorModel: nil,
                workerDefaultModel: nil,
                workerEffort: nil,
                workerHarnesses: [key: mode.rawValue]
            )
            if let workers = cfg.workerHarnesses, !workers.isEmpty {
                workerHarnesses = workers
            }
            if let avail = cfg.nativeCliAvailable {
                nativeCliAvailable = avail
            }
            showInfo(L("%1$@ worker harness switched to %2$@.", provider.capitalized, mode.label))
        } catch {
            workerHarnesses = prev
            showError(L("Failed to save worker harness: %@", error.localizedDescription))
        }
    }

    public func setProviderHarness(provider: String, mode: CodeProviderHarnessMode, syncWorker: Bool = false) async {
        let key = provider.lowercased()
        if key == "agy" && mode != .native {
            providerHarnesses["agy"] = CodeProviderHarnessMode.native.rawValue
            showError(L("morphcode OAuth is disabled for Antigravity (Agy). Only the official agy CLI is supported."))
            return
        }
        let prev = providerHarnesses
        let prevWorkers = workerHarnesses
        providerHarnesses[key] = mode.rawValue
        if syncWorker {
            workerHarnesses[key] = mode.rawValue
        }
        isSavingProviderHarnesses = true
        defer { isSavingProviderHarnesses = false }

        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            providerHarnesses = prev
            workerHarnesses = prevWorkers
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let cfg = try await transport.saveCodeProviderHarnesses([key: mode.rawValue])
            if var map = cfg.providerHarnesses, !map.isEmpty {
                map["agy"] = CodeProviderHarnessMode.native.rawValue
                providerHarnesses = map
            }
            if let avail = cfg.nativeCliAvailable {
                nativeCliAvailable = avail
            }
            if syncWorker {
                let workerCfg = try await transport.saveCodeOrchestratorConfig(
                    orchestratorModel: nil,
                    workerDefaultModel: nil,
                    workerEffort: nil,
                    workerHarnesses: [key: mode.rawValue]
                )
                if var workers = workerCfg.workerHarnesses, !workers.isEmpty {
                    workers["agy"] = CodeProviderHarnessMode.native.rawValue
                    workerHarnesses = workers
                }
            }
            showInfo(L("%1$@ harness switched to %2$@.", provider.capitalized, mode.label))
            if mode == .native, nativeCliAvailable[key] != true, let tool = NativeCLITool(rawValue: key) {
                installNativeCLI(tool)
            }
        } catch {
            providerHarnesses = prev
            workerHarnesses = prevWorkers
            showError(L("Failed to save execution harness: %@", error.localizedDescription))
        }
    }

    public func syncWorkerHarnessesToProviders() async {
        let desired: [String: String] = [
            "claude": (providerHarnesses["claude"] ?? "morphcode").lowercased(),
            "codex": (providerHarnesses["codex"] ?? "morphcode").lowercased(),
        ]
        let prev = workerHarnesses
        for (key, value) in desired {
            workerHarnesses[key] = value
        }
        workerHarnesses["agy"] = CodeProviderHarnessMode.native.rawValue
        isSavingProviderHarnesses = true
        defer { isSavingProviderHarnesses = false }

        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            workerHarnesses = prev
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let cfg = try await transport.saveCodeOrchestratorConfig(
                orchestratorModel: nil,
                workerDefaultModel: nil,
                workerEffort: nil,
                workerHarnesses: desired
            )
            if var workers = cfg.workerHarnesses, !workers.isEmpty {
                workers["agy"] = CodeProviderHarnessMode.native.rawValue
                workerHarnesses = workers
            }
            showInfo(L("Synced worker execution mode to match the default."))
        } catch {
            workerHarnesses = prev
            showError(L("Failed to sync worker execution mode: %@", error.localizedDescription))
        }
    }

    public func ensureNativeCLIsInstalled() {
        guard !hasStartedNativeCLIAutoInstall else { return }
        if ProcessInfo.processInfo.environment["MORPH_DISABLE_CLI_AUTOINSTALL"] == "1" {
            return
        }
        hasStartedNativeCLIAutoInstall = true
        for tool in NativeCLITool.allCases {
            if let existing = NativeCLIInstaller.findInstalledBinary(for: tool) {
                nativeCliInstallStatus[tool.id] = .installed(path: existing)
            } else {
                installNativeCLI(tool)
            }
        }
    }

    public func installNativeCLI(_ tool: NativeCLITool, force: Bool = false) {
        if let existingTask = nativeCLIInstallTasks[tool], !existingTask.isCancelled {
            return
        }
        if !force, let existing = NativeCLIInstaller.findInstalledBinary(for: tool) {
            nativeCliInstallStatus[tool.id] = .installed(path: existing)
            return
        }
        nativeCliInstallStatus[tool.id] = .installing
        let task = Task { [weak self] in
            let result = await NativeCLIInstaller.install(tool, force: force)
            guard let self else { return }
            self.nativeCLIInstallTasks[tool] = nil
            self.nativeCliInstallStatus[tool.id] = result
            if case .installed = result {
                self.nativeCliAvailable[tool.id] = true
            }
        }
        nativeCLIInstallTasks[tool] = task
    }

    // MARK: - Local Built-In Provider API Keys & CLI Detection

    public func loadProviderKeys() async {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            return
        }
        do {
            let res = try await transport.fetchProviderKeys()
            providerKeyStatus = res.providerKeys
            nativeCliAvailable = res.cliAvailable
            if let urls = res.baseUrls {
                providerBaseURLs = urls
            }
        } catch {
            // Keep existing status if daemon is still starting.
        }
    }

    @discardableResult
    public func saveProviderKey(provider: String, apiKey: String, baseURL: String? = nil) async -> Bool {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBase = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty || (cleanBase != nil && !cleanBase!.isEmpty) else {
            showError(L("Enter an API key."))
            return false
        }
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            showError("Unable to connect to the local morphcode daemon.")
            return false
        }
        do {
            let res = try await transport.setProviderKey(
                provider: provider,
                apiKey: cleanKey.isEmpty ? nil : cleanKey,
                baseURL: cleanBase
            )
            providerKeyStatus = res.providerKeys
            nativeCliAvailable = res.cliAvailable
            await loadProviderKeys()
            await refreshCodeState()
            showInfo(L("Saved %@ provider settings.", provider.capitalized))
            return true
        } catch {
            showError(L("Failed to save provider settings: %@", error.localizedDescription))
            return false
        }
    }

    public func clearProviderKey(provider: String) async {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            showError("Unable to connect to the local morphcode daemon.")
            return
        }
        do {
            let res = try await transport.setProviderKey(provider: provider, apiKey: "", baseURL: nil)
            providerKeyStatus = res.providerKeys
            nativeCliAvailable = res.cliAvailable
            await refreshCodeState()
            showInfo(L("Cleared %@ API key.", provider.capitalized))
        } catch {
            showError(L("Failed to clear API key: %@", error.localizedDescription))
        }
    }
}
