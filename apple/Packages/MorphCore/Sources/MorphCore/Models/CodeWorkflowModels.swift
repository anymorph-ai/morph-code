import Foundation

// Checkpointed workflows and general webhooks (ENG-7608). Field names follow `morphcode/internal/model/workflows.go`;
// fields the daemon sends with `omitempty` decode to their empty value when absent.

/// How a workflow run starts.
public enum CodeWorkflowTriggerType: String, Codable, Hashable, Sendable, CaseIterable {
    case manual
    case webhook
}

/// What a workflow step does: run an agent prompt or wait for a human answer.
public enum CodeWorkflowStepKind: String, Codable, Hashable, Sendable, CaseIterable {
    case prompt
    case ask
}

/// The lifecycle state of a checkpointed workflow run.
public enum CodeWorkflowRunStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case queued
    case running
    case waitingInput = "waiting_input"
    case completed
    case failed
    case cancelled

    /// Whether a run in this status will never advance again.
    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        case .queued, .running, .waitingInput:
            return false
        }
    }
}

/// One ordered step of a workflow definition.
public struct CodeWorkflowStep: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var kind: CodeWorkflowStepKind
    public var prompt: String
    public var model: String?
    public var accessMode: CodeAccessMode?
    public var reasoningEffort: CodeReasoningEffort?
    public var questionTitle: String
    public var questionDetail: String
    public var choices: [String]
    public var requireReason: Bool

    public init(
        id: String,
        name: String = "",
        kind: CodeWorkflowStepKind,
        prompt: String = "",
        model: String? = nil,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        questionTitle: String = "",
        questionDetail: String = "",
        choices: [String] = [],
        requireReason: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.prompt = prompt
        self.model = model
        self.accessMode = accessMode
        self.reasoningEffort = reasoningEffort
        self.questionTitle = questionTitle
        self.questionDetail = questionDetail
        self.choices = choices
        self.requireReason = requireReason
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, prompt, model, accessMode, reasoningEffort, questionTitle, questionDetail, choices, requireReason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        kind = try c.decode(CodeWorkflowStepKind.self, forKey: .kind)
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        let rawModel = try c.decodeIfPresent(String.self, forKey: .model)
        model = (rawModel?.isEmpty == false) ? rawModel : nil
        accessMode = try c.decodeIfPresent(CodeAccessMode.self, forKey: .accessMode)
        // An effort this app does not know yet leaves the step on its model's default instead of failing the list.
        reasoningEffort = (try? c.decodeIfPresent(CodeReasoningEffort.self, forKey: .reasoningEffort)) ?? nil
        questionTitle = try c.decodeIfPresent(String.self, forKey: .questionTitle) ?? ""
        questionDetail = try c.decodeIfPresent(String.self, forKey: .questionDetail) ?? ""
        choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
        requireReason = try c.decodeIfPresent(Bool.self, forKey: .requireReason) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        if !name.isEmpty { try c.encode(name, forKey: .name) }
        try c.encode(kind, forKey: .kind)
        if !prompt.isEmpty { try c.encode(prompt, forKey: .prompt) }
        if let model, !model.isEmpty { try c.encode(model, forKey: .model) }
        try c.encodeIfPresent(accessMode, forKey: .accessMode)
        try c.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
        if !questionTitle.isEmpty { try c.encode(questionTitle, forKey: .questionTitle) }
        if !questionDetail.isEmpty { try c.encode(questionDetail, forKey: .questionDetail) }
        if !choices.isEmpty { try c.encode(choices, forKey: .choices) }
        if requireReason { try c.encode(requireReason, forKey: .requireReason) }
    }
}

/// A member's reusable, ordered list of steps started manually or by a webhook.
public struct CodeWorkflowDefinition: Codable, Hashable, Sendable, Identifiable {
    /// The org a webhook URL carries when the workflow has none of its own.
    public static let defaultWebhookOrgId = "default"

    public var id: String
    public var memberId: String
    public var orgId: String
    public var projectId: String
    public var name: String
    public var description: String
    public var enabled: Bool
    public var triggerType: CodeWorkflowTriggerType
    public var webhookToken: String
    public var tags: [String]
    public var steps: [CodeWorkflowStep]
    public var createdAt: String
    public var updatedAt: String

    public init(
        id: String,
        memberId: String = "",
        orgId: String = "",
        projectId: String,
        name: String,
        description: String = "",
        enabled: Bool = true,
        triggerType: CodeWorkflowTriggerType = .manual,
        webhookToken: String = "",
        tags: [String] = [],
        steps: [CodeWorkflowStep] = [],
        createdAt: String = "",
        updatedAt: String = ""
    ) {
        self.id = id
        self.memberId = memberId
        self.orgId = orgId
        self.projectId = projectId
        self.name = name
        self.description = description
        self.enabled = enabled
        self.triggerType = triggerType
        self.webhookToken = webhookToken
        self.tags = tags
        self.steps = steps
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, memberId, orgId, projectId, name, description, enabled, triggerType, webhookToken, tags, steps
        case createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        memberId = try c.decodeIfPresent(String.self, forKey: .memberId) ?? ""
        orgId = try c.decodeIfPresent(String.self, forKey: .orgId) ?? ""
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        triggerType = try c.decodeIfPresent(CodeWorkflowTriggerType.self, forKey: .triggerType) ?? .manual
        webhookToken = try c.decodeIfPresent(String.self, forKey: .webhookToken) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        steps = try c.decodeIfPresent([CodeWorkflowStep].self, forKey: .steps) ?? []
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(memberId, forKey: .memberId)
        if !orgId.isEmpty { try c.encode(orgId, forKey: .orgId) }
        try c.encode(projectId, forKey: .projectId)
        try c.encode(name, forKey: .name)
        if !description.isEmpty { try c.encode(description, forKey: .description) }
        try c.encode(enabled, forKey: .enabled)
        try c.encode(triggerType, forKey: .triggerType)
        if !webhookToken.isEmpty { try c.encode(webhookToken, forKey: .webhookToken) }
        if !tags.isEmpty { try c.encode(tags, forKey: .tags) }
        try c.encode(steps, forKey: .steps)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    /// The public URL a sender posts to start this workflow (`/v1/hooks/code/{orgId}/{token}`), or nil when the
    /// workflow is not webhook-triggered or has no token yet.
    public func webhookURL(serverOrigin: String) -> String? {
        guard triggerType == .webhook else { return nil }
        let token = webhookToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        let ownOrg = orgId.trimmingCharacters(in: .whitespacesAndNewlines)
        let org = ownOrg.isEmpty ? Self.defaultWebhookOrgId : ownOrg
        guard !org.isEmpty else { return nil }
        var origin = serverOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        while origin.hasSuffix("/") {
            origin.removeLast()
        }
        guard !origin.isEmpty else { return nil }
        return "\(origin)/v1/hooks/code/\(Self.pathSegment(org))/\(Self.pathSegment(token))"
    }

    private static func pathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// The question a run is waiting on at an ask step.
public struct CodeWorkflowPendingAsk: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(stepIndex):\(stepId)" }
    public var stepId: String
    public var stepIndex: Int
    public var title: String
    public var detail: String
    public var choices: [String]
    public var requireReason: Bool
    public var askedAt: String

    public init(
        stepId: String,
        stepIndex: Int,
        title: String,
        detail: String = "",
        choices: [String] = [],
        requireReason: Bool = false,
        askedAt: String = ""
    ) {
        self.stepId = stepId
        self.stepIndex = stepIndex
        self.title = title
        self.detail = detail
        self.choices = choices
        self.requireReason = requireReason
        self.askedAt = askedAt
    }

    private enum CodingKeys: String, CodingKey {
        case stepId, stepIndex, title, detail, choices, requireReason, askedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stepId = try c.decodeIfPresent(String.self, forKey: .stepId) ?? ""
        stepIndex = try c.decodeIfPresent(Int.self, forKey: .stepIndex) ?? 0
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        choices = try c.decodeIfPresent([String].self, forKey: .choices) ?? []
        requireReason = try c.decodeIfPresent(Bool.self, forKey: .requireReason) ?? false
        askedAt = try c.decodeIfPresent(String.self, forKey: .askedAt) ?? ""
    }
}

/// The checkpointed result of one step in a run.
public struct CodeWorkflowStepState: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(stepIndex):\(stepId)" }
    public var stepId: String
    public var stepIndex: Int
    public var kind: CodeWorkflowStepKind
    public var name: String
    public var status: String
    public var output: String
    public var signalChoice: String
    public var signalReason: String
    public var error: String
    public var startedAt: String
    public var completedAt: String

    public init(
        stepId: String,
        stepIndex: Int,
        kind: CodeWorkflowStepKind,
        name: String = "",
        status: String,
        output: String = "",
        signalChoice: String = "",
        signalReason: String = "",
        error: String = "",
        startedAt: String = "",
        completedAt: String = ""
    ) {
        self.stepId = stepId
        self.stepIndex = stepIndex
        self.kind = kind
        self.name = name
        self.status = status
        self.output = output
        self.signalChoice = signalChoice
        self.signalReason = signalReason
        self.error = error
        self.startedAt = startedAt
        self.completedAt = completedAt
    }

    private enum CodingKeys: String, CodingKey {
        case stepId, stepIndex, kind, name, status, output, signalChoice, signalReason, error, startedAt, completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stepId = try c.decodeIfPresent(String.self, forKey: .stepId) ?? ""
        stepIndex = try c.decodeIfPresent(Int.self, forKey: .stepIndex) ?? 0
        kind = try c.decode(CodeWorkflowStepKind.self, forKey: .kind)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        signalChoice = try c.decodeIfPresent(String.self, forKey: .signalChoice) ?? ""
        signalReason = try c.decodeIfPresent(String.self, forKey: .signalReason) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt) ?? ""
    }
}

/// One checkpointed execution of a workflow definition.
public struct CodeWorkflowRun: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var workflowId: String
    public var memberId: String
    public var orgId: String
    public var projectId: String
    /// `manual` or `webhook`; kept as text so a new trigger source never breaks decoding.
    public var trigger: String
    public var status: CodeWorkflowRunStatus
    public var currentStepIndex: Int
    public var stepStates: [CodeWorkflowStepState]
    public var threadId: String
    public var subjectUrl: String
    public var tags: [String]
    public var deliveryKey: String
    public var payloadJson: String
    public var pendingAsk: CodeWorkflowPendingAsk?
    public var error: String
    public var createdAt: String
    public var updatedAt: String
    public var completedAt: String

    public init(
        id: String,
        workflowId: String,
        memberId: String = "",
        orgId: String = "",
        projectId: String = "",
        trigger: String = CodeWorkflowTriggerType.manual.rawValue,
        status: CodeWorkflowRunStatus = .queued,
        currentStepIndex: Int = 0,
        stepStates: [CodeWorkflowStepState] = [],
        threadId: String = "",
        subjectUrl: String = "",
        tags: [String] = [],
        deliveryKey: String = "",
        payloadJson: String = "",
        pendingAsk: CodeWorkflowPendingAsk? = nil,
        error: String = "",
        createdAt: String = "",
        updatedAt: String = "",
        completedAt: String = ""
    ) {
        self.id = id
        self.workflowId = workflowId
        self.memberId = memberId
        self.orgId = orgId
        self.projectId = projectId
        self.trigger = trigger
        self.status = status
        self.currentStepIndex = currentStepIndex
        self.stepStates = stepStates
        self.threadId = threadId
        self.subjectUrl = subjectUrl
        self.tags = tags
        self.deliveryKey = deliveryKey
        self.payloadJson = payloadJson
        self.pendingAsk = pendingAsk
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, workflowId, memberId, orgId, projectId, trigger, status, currentStepIndex, stepStates, threadId
        case subjectUrl, tags, deliveryKey, payloadJson, pendingAsk, error, createdAt, updatedAt, completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        workflowId = try c.decodeIfPresent(String.self, forKey: .workflowId) ?? ""
        memberId = try c.decodeIfPresent(String.self, forKey: .memberId) ?? ""
        orgId = try c.decodeIfPresent(String.self, forKey: .orgId) ?? ""
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger) ?? ""
        status = try c.decode(CodeWorkflowRunStatus.self, forKey: .status)
        currentStepIndex = try c.decodeIfPresent(Int.self, forKey: .currentStepIndex) ?? 0
        stepStates = try c.decodeIfPresent([CodeWorkflowStepState].self, forKey: .stepStates) ?? []
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId) ?? ""
        subjectUrl = try c.decodeIfPresent(String.self, forKey: .subjectUrl) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        deliveryKey = try c.decodeIfPresent(String.self, forKey: .deliveryKey) ?? ""
        payloadJson = try c.decodeIfPresent(String.self, forKey: .payloadJson) ?? ""
        pendingAsk = try c.decodeIfPresent(CodeWorkflowPendingAsk.self, forKey: .pendingAsk)
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt) ?? ""
    }

    /// Whether this run is stopped at an ask step until the member answers.
    public var needsInput: Bool {
        status == .waitingInput && pendingAsk != nil
    }
}

// MARK: - Requests and responses (`/v1/code/workflows`, `/v1/code/workflow-runs`)

/// The body of `POST /v1/code/workflows` and `PATCH /v1/code/workflows/{id}`. A nil field is left out, so a PATCH
/// keeps the saved value.
public struct CodeWorkflowUpsertRequest: Codable, Hashable, Sendable {
    public var projectId: String?
    public var name: String?
    public var description: String?
    public var enabled: Bool?
    public var triggerType: CodeWorkflowTriggerType?
    public var tags: [String]?
    public var steps: [CodeWorkflowStep]?

    public init(
        projectId: String? = nil,
        name: String? = nil,
        description: String? = nil,
        enabled: Bool? = nil,
        triggerType: CodeWorkflowTriggerType? = nil,
        tags: [String]? = nil,
        steps: [CodeWorkflowStep]? = nil
    ) {
        self.projectId = projectId
        self.name = name
        self.description = description
        self.enabled = enabled
        self.triggerType = triggerType
        self.tags = tags
        self.steps = steps
    }
}

/// `GET /v1/code/workflows`.
public struct CodeWorkflowListResponse: Codable, Hashable, Sendable {
    public var workflows: [CodeWorkflowDefinition]

    public init(workflows: [CodeWorkflowDefinition] = []) {
        self.workflows = workflows
    }

    private enum CodingKeys: String, CodingKey { case workflows }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workflows = try c.decodeIfPresent([CodeWorkflowDefinition].self, forKey: .workflows) ?? []
    }
}

/// One workflow after a create, update or hook rotation.
public struct CodeWorkflowResponse: Codable, Hashable, Sendable {
    public var workflow: CodeWorkflowDefinition

    public init(workflow: CodeWorkflowDefinition) {
        self.workflow = workflow
    }
}

/// `GET /v1/code/workflows/{id}`: the workflow with its latest runs.
public struct CodeWorkflowDetailResponse: Codable, Hashable, Sendable {
    public var workflow: CodeWorkflowDefinition
    public var runs: [CodeWorkflowRun]

    public init(workflow: CodeWorkflowDefinition, runs: [CodeWorkflowRun] = []) {
        self.workflow = workflow
        self.runs = runs
    }

    private enum CodingKeys: String, CodingKey { case workflow, runs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workflow = try c.decode(CodeWorkflowDefinition.self, forKey: .workflow)
        runs = try c.decodeIfPresent([CodeWorkflowRun].self, forKey: .runs) ?? []
    }
}

/// The body of `POST /v1/code/workflows/{id}/runs`: what a manual run is about.
public struct CodeWorkflowTriggerRequest: Codable, Hashable, Sendable {
    public var input: String?
    public var subjectUrl: String?
    public var tags: [String]?
    public var deliveryKey: String?

    public init(
        input: String? = nil,
        subjectUrl: String? = nil,
        tags: [String]? = nil,
        deliveryKey: String? = nil
    ) {
        self.input = input
        self.subjectUrl = subjectUrl
        self.tags = tags
        self.deliveryKey = deliveryKey
    }
}

/// The run a trigger started, or the one an earlier delivery with the same key already started (`deduplicated`).
public struct CodeWorkflowTriggerResponse: Codable, Hashable, Sendable {
    public var run: CodeWorkflowRun
    public var deduplicated: Bool

    public init(run: CodeWorkflowRun, deduplicated: Bool = false) {
        self.run = run
        self.deduplicated = deduplicated
    }

    private enum CodingKeys: String, CodingKey { case run, deduplicated }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        run = try c.decode(CodeWorkflowRun.self, forKey: .run)
        deduplicated = try c.decodeIfPresent(Bool.self, forKey: .deduplicated) ?? false
    }
}

/// `GET /v1/code/workflow-runs`.
public struct CodeWorkflowRunListResponse: Codable, Hashable, Sendable {
    public var runs: [CodeWorkflowRun]

    public init(runs: [CodeWorkflowRun] = []) {
        self.runs = runs
    }

    private enum CodingKeys: String, CodingKey { case runs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runs = try c.decodeIfPresent([CodeWorkflowRun].self, forKey: .runs) ?? []
    }
}

/// One run after a signal, cancel or resume.
public struct CodeWorkflowRunResponse: Codable, Hashable, Sendable {
    public var run: CodeWorkflowRun

    public init(run: CodeWorkflowRun) {
        self.run = run
    }
}

/// The body of `POST /v1/code/workflow-runs/{runId}/signal`: the member's answer to the run's pending ask.
public struct CodeWorkflowSignalRequest: Codable, Hashable, Sendable {
    public var choice: String?
    public var reason: String?

    public init(choice: String? = nil, reason: String? = nil) {
        self.choice = choice
        self.reason = reason
    }
}
