import Foundation
import MorphCore

/// Persistent `/goal` state on a Morph Code thread (ENG-7625).
extension MorphAppState {
    public func setCodeThreadGoal(
        threadId: String,
        text: String,
        criteria: [String]? = nil,
        status: CodeThreadGoalStatus? = nil
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let hasGoal = codeThread(id: threadId)?.goal != nil
        await changeCodeThreadGoal(threadId: threadId, failure: L("Couldn't save the goal.")) { transport in
            if hasGoal {
                return try await transport.updateCodeThreadGoal(threadId: threadId, text: trimmed, criteria: criteria, status: status)
            }
            return try await transport.setCodeThreadGoal(threadId: threadId, text: trimmed, criteria: criteria, status: status)
        }
    }

    public func pauseCodeThreadGoal(threadId: String) async {
        await updateCodeThreadGoalStatus(threadId: threadId, status: .paused)
    }

    public func resumeCodeThreadGoal(threadId: String) async {
        await updateCodeThreadGoalStatus(threadId: threadId, status: .active)
    }

    public func completeCodeThreadGoal(threadId: String) async {
        await updateCodeThreadGoalStatus(threadId: threadId, status: .completed)
    }

    public func clearCodeThreadGoal(threadId: String) async {
        await changeCodeThreadGoal(threadId: threadId, failure: L("Couldn't clear the goal.")) { transport in
            try await transport.clearCodeThreadGoal(threadId: threadId)
            return nil
        }
    }

    /// Writes the goal onto the in-memory thread without touching its other fields.
    func applyCodeThreadGoal(_ goal: CodeThreadGoal?, threadId: String) {
        guard var thread = codeThread(id: threadId), thread.goal != goal else { return }
        thread.goal = goal
        applyThreadUpdateInMemory(thread, isLocal: isLocalCodeThread(threadId), insertIfMissing: false)
    }

    private func updateCodeThreadGoalStatus(threadId: String, status: CodeThreadGoalStatus) async {
        await changeCodeThreadGoal(threadId: threadId, failure: L("Couldn't update the goal.")) { transport in
            try await transport.updateCodeThreadGoal(threadId: threadId, text: nil, criteria: nil, status: status)
        }
    }

    private func changeCodeThreadGoal(
        threadId: String,
        failure: String,
        _ change: (MorphTransport) async throws -> CodeThreadGoal?
    ) async {
        let isLocal = isLocalCodeThread(threadId)
        do {
            let transport = try await codeTransport(local: isLocal)
            let goal = try await change(transport)
            applyCodeThreadGoal(goal, threadId: threadId)
        } catch {
            showError("\(failure) \(error.localizedDescription)")
        }
    }
}
