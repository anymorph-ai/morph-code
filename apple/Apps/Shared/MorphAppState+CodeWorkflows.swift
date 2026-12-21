import Foundation
import MorphCore

/// The workflow editor's subject: a workflow to change, or a new one when `existing` is nil.
public struct CodeWorkflowDraft: Identifiable, Sendable {
    public let id = UUID()
    public let existing: CodeWorkflowDefinition?

    public init(existing: CodeWorkflowDefinition? = nil) {
        self.existing = existing
    }
}

/// Checkpointed workflows and general webhooks, served by the local morphcode daemon.
extension MorphAppState {
    public var selectedCodeWorkflow: CodeWorkflowDefinition? {
        guard let selectedCodeWorkflowId else { return nil }
        return codeWorkflows.first { $0.id == selectedCodeWorkflowId }
    }

    /// Runs stopped at an ask step until the member answers.
    public var pendingWorkflowInputRuns: [CodeWorkflowRun] {
        codeWorkflowRuns.filter(\.needsInput)
    }

    public var pendingWorkflowInputCount: Int {
        pendingWorkflowInputRuns.count
    }

    public func codeWorkflowRuns(for workflowId: String) -> [CodeWorkflowRun] {
        codeWorkflowRuns.filter { $0.workflowId == workflowId }
    }

    /// Opens 예약됨 on a workflow. Coming from a thread, it remembers it for the way back.
    public func openCodeWorkflow(_ workflowId: String) {
        inlineReviewScheduledThreadId = nil
        if !isCodeScheduledOpen {
            codeThreadBeforeScheduled = selectedCodeThreadId
        }
        selectedCodeWorkflowId = workflowId
        codeDestination = .scheduled
        Task { await refreshCodeWorkflows(workflowId: workflowId) }
    }

    /// Opens the workflow editor on a workflow to change, or on a new workflow.
    public func editCodeWorkflow(_ workflow: CodeWorkflowDefinition? = nil) {
        codeWorkflowDraft = CodeWorkflowDraft(existing: workflow)
    }

    public func codeWorkflowWebhookURL(for workflow: CodeWorkflowDefinition) -> String? {
        workflow.webhookURL(serverOrigin: serverURLString)
    }

    /// Reloads workflows and their latest runs from the cloud server. Quiet on failure: a server without workflows
    /// answers 404/501/503, which leaves the lists empty instead of raising a banner.
    public func refreshCodeWorkflows(workflowId: String? = nil) async {
        do {
            let transport = try await codeTransport(local: true)
            let workflows = try await transport.fetchCodeWorkflows()
            var runs = try await transport.fetchCodeWorkflowRuns(workflowId: nil, status: nil, needsInput: false, limit: 100)
            if let workflowId {
                let own = try await transport.fetchCodeWorkflowRuns(workflowId: workflowId, status: nil, needsInput: false, limit: 100)
                let known = Set(runs.map(\.id))
                runs += own.filter { !known.contains($0.id) }
            }
            codeWorkflows = workflows
            codeWorkflowRuns = runs.sorted { $0.createdAt > $1.createdAt }
        } catch SyncError.httpStatus(let status, _) where [404, 501, 503].contains(status) {
            codeWorkflows = []
            codeWorkflowRuns = []
        } catch {
            return
        }
    }

    /// Saves the editor's workflow on the cloud server and shows it. Returns whether it saved, so the editor stays
    /// open with the member's input after a refusal.
    public func saveCodeWorkflow(_ input: CodeWorkflowUpsertRequest, editing existing: CodeWorkflowDefinition?) async -> Bool {
        do {
            let transport = try await codeTransport(local: true)
            let saved: CodeWorkflowDefinition
            if let existing {
                saved = try await transport.updateCodeWorkflow(id: existing.id, input)
            } else {
                saved = try await transport.createCodeWorkflow(input)
            }
            replaceCodeWorkflow(saved)
            await refreshCodeWorkflows(workflowId: saved.id)
            selectedCodeWorkflowId = saved.id
            showInfo(L("Workflow saved."))
            return true
        } catch {
            showError(error.localizedDescription)
            return false
        }
    }

    public func toggleCodeWorkflowEnabled(_ workflow: CodeWorkflowDefinition) async {
        do {
            let updated = try await codeTransport(local: true)
                .updateCodeWorkflow(id: workflow.id, CodeWorkflowUpsertRequest(enabled: !workflow.enabled))
            replaceCodeWorkflow(updated)
            await refreshCodeWorkflows(workflowId: workflow.id)
        } catch {
            showError(error.localizedDescription)
        }
    }

    public func deleteCodeWorkflow(_ workflow: CodeWorkflowDefinition) async {
        do {
            try await codeTransport(local: true).deleteCodeWorkflow(id: workflow.id)
            codeWorkflows.removeAll { $0.id == workflow.id }
            codeWorkflowRuns.removeAll { $0.workflowId == workflow.id }
            if selectedCodeWorkflowId == workflow.id {
                selectedCodeWorkflowId = nil
            }
            showInfo(L("Workflow deleted."))
        } catch {
            showError(error.localizedDescription)
        }
    }

    public func rotateCodeWorkflowHook(_ workflow: CodeWorkflowDefinition) async {
        guard codeWorkflowsRotatingToken.insert(workflow.id).inserted else { return }
        defer { codeWorkflowsRotatingToken.remove(workflow.id) }
        do {
            let rotated = try await codeTransport(local: true).rotateCodeWorkflowHook(id: workflow.id)
            replaceCodeWorkflow(rotated)
            showInfo(L("Webhook token rotated. Previous URLs will no longer work."))
        } catch {
            showError(error.localizedDescription)
        }
    }

    public func triggerCodeWorkflow(_ workflow: CodeWorkflowDefinition, input: String? = nil, subjectUrl: String? = nil) async {
        do {
            let res = try await codeTransport(local: true)
                .triggerCodeWorkflow(id: workflow.id, CodeWorkflowTriggerRequest(input: input, subjectUrl: subjectUrl))
            replaceCodeWorkflowRun(res.run)
            showInfo(L("Workflow run started."))
            await refreshCodeWorkflows(workflowId: workflow.id)
        } catch {
            showError(error.localizedDescription)
        }
    }

    /// Answers a run's pending ask. Returns whether the server took the answer, so the form keeps it after a refusal.
    public func signalCodeWorkflowRun(_ run: CodeWorkflowRun, choice: String?, reason: String?) async -> Bool {
        do {
            let updated = try await codeTransport(local: true)
                .signalCodeWorkflowRun(runId: run.id, choice: choice, reason: reason)
            replaceCodeWorkflowRun(updated)
            showInfo(L("Answer submitted."))
            return true
        } catch {
            showError(error.localizedDescription)
            return false
        }
    }

    public func cancelCodeWorkflowRun(_ run: CodeWorkflowRun) async {
        do {
            replaceCodeWorkflowRun(try await codeTransport(local: true).cancelCodeWorkflowRun(runId: run.id))
            showInfo(L("Run cancelled."))
        } catch {
            showError(error.localizedDescription)
        }
    }

    public func resumeCodeWorkflowRun(_ run: CodeWorkflowRun) async {
        do {
            replaceCodeWorkflowRun(try await codeTransport(local: true).resumeCodeWorkflowRun(runId: run.id))
            showInfo(L("Run resumed."))
        } catch {
            showError(error.localizedDescription)
        }
    }

    /// Opens the thread a run's prompt steps went to, reloading the workspace once when it has not arrived yet.
    public func openCodeWorkflowRunThread(_ run: CodeWorkflowRun) async {
        guard !run.threadId.isEmpty else { return }
        if codeThreads.first(where: { $0.id == run.threadId }) == nil {
            await refreshCodeStateQuietly()
        }
        guard let thread = codeThreads.first(where: { $0.id == run.threadId }) else { return }
        await selectCodeThread(thread)
    }

    private func replaceCodeWorkflow(_ workflow: CodeWorkflowDefinition) {
        if let index = codeWorkflows.firstIndex(where: { $0.id == workflow.id }) {
            codeWorkflows[index] = workflow
        } else {
            codeWorkflows.append(workflow)
        }
    }

    private func replaceCodeWorkflowRun(_ run: CodeWorkflowRun) {
        if let index = codeWorkflowRuns.firstIndex(where: { $0.id == run.id }) {
            codeWorkflowRuns[index] = run
        } else {
            codeWorkflowRuns.insert(run, at: 0)
        }
    }
}
