import XCTest
@testable import MorphCore

/// Serves canned answers for the workflow calls and records each request's method, full URL and body.
private final class WorkflowStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]
    nonisolated(unsafe) static var requests: [(method: String, url: URL, body: Data?)] = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "workflows.morph.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        var body = request.httpBody
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            body = data
        }
        Self.requests.append((request.httpMethod ?? "GET", request.url!, body))
        let canned = Self.responses[request.url?.path ?? ""] ?? (404, #"{"error":"not_found"}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: canned.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(canned.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Workflow definitions, runs and their requests decode the daemon's `omitempty` JSON, build webhook URLs, and reach
/// `/v1/code/workflows` and `/v1/code/workflow-runs` with the right methods, queries and bodies.
final class CodeWorkflowTests: XCTestCase {
    private let workflowJSON = #"{"id":"wf1","memberId":"aaron","orgId":"org-1","projectId":"p1","name":"Triage","enabled":true,"triggerType":"webhook","webhookToken":"mwh_abc","steps":[{"id":"s1","kind":"prompt","prompt":"Summarize"}],"createdAt":"x","updatedAt":"y"}"#
    private let runJSON = #"{"id":"run1","workflowId":"wf1","memberId":"aaron","projectId":"p1","trigger":"manual","status":"waiting_input","currentStepIndex":1,"pendingAsk":{"stepId":"s2","stepIndex":1,"title":"Ship it?","choices":["yes","no"],"requireReason":true}}"#
    private var transport: URLSessionMorphTransport!

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(WorkflowStubURLProtocol.self)
        WorkflowStubURLProtocol.responses = [:]
        WorkflowStubURLProtocol.requests = []
        transport = URLSessionMorphTransport(baseURL: URL(string: "https://workflows.morph.test")!, token: "t", memberId: "aaron")
    }

    override func tearDown() {
        URLProtocol.unregisterClass(WorkflowStubURLProtocol.self)
        super.tearDown()
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private var last: (method: String, url: URL, body: Data?) {
        get throws { try XCTUnwrap(WorkflowStubURLProtocol.requests.last) }
    }

    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func lastBody() throws -> [String: Any] {
        let data = try XCTUnwrap(last.body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Definition

    func testMinimalDefinitionDecodesDefaultsAndEncodesWithoutOmitemptyFields() throws {
        let workflow = try decode(CodeWorkflowDefinition.self, #"{"id":"wf1","projectId":"p1","name":"Triage"}"#)

        XCTAssertEqual(workflow.id, "wf1")
        XCTAssertEqual(workflow.memberId, "")
        XCTAssertEqual(workflow.orgId, "")
        XCTAssertEqual(workflow.description, "")
        XCTAssertFalse(workflow.enabled)
        XCTAssertEqual(workflow.triggerType, .manual)
        XCTAssertEqual(workflow.webhookToken, "")
        XCTAssertEqual(workflow.tags, [])
        XCTAssertEqual(workflow.steps, [])

        let object = try jsonObject(workflow)
        XCTAssertEqual(
            Set(object.keys),
            ["id", "memberId", "projectId", "name", "enabled", "triggerType", "steps", "createdAt", "updatedAt"]
        )
        XCTAssertEqual(object["triggerType"] as? String, "manual")

        let step = CodeWorkflowStep(id: "s1", kind: .prompt)
        XCTAssertEqual(Set(try jsonObject(step).keys), ["id", "kind"])
    }

    func testFullDefinitionDecodesPromptAndAskStepsAndRoundTrips() throws {
        let workflow = try decode(CodeWorkflowDefinition.self, #"""
        {"id":"wf1","memberId":"aaron","orgId":"org-1","projectId":"p1","name":"Release","description":"Ship weekly",
         "enabled":true,"triggerType":"webhook","webhookToken":"mwh_abc","tags":["release","ci"],
         "steps":[
           {"id":"s1","name":"Draft","kind":"prompt","prompt":"Draft release notes","model":"codex/gpt",
            "accessMode":"full_access","reasoningEffort":"high"},
           {"id":"s2","name":"Approve","kind":"ask","questionTitle":"Ship it?","questionDetail":"Check notes",
            "choices":["yes","no"],"requireReason":true}
         ],
         "createdAt":"2026-12-01T00:00:00Z","updatedAt":"2026-12-02T00:00:00Z"}
        """#)

        XCTAssertEqual(workflow.orgId, "org-1")
        XCTAssertEqual(workflow.description, "Ship weekly")
        XCTAssertTrue(workflow.enabled)
        XCTAssertEqual(workflow.triggerType, .webhook)
        XCTAssertEqual(workflow.webhookToken, "mwh_abc")
        XCTAssertEqual(workflow.tags, ["release", "ci"])
        XCTAssertEqual(workflow.steps.count, 2)

        let prompt = workflow.steps[0]
        XCTAssertEqual(prompt.kind, .prompt)
        XCTAssertEqual(prompt.name, "Draft")
        XCTAssertEqual(prompt.prompt, "Draft release notes")
        XCTAssertEqual(prompt.model, "codex/gpt")
        XCTAssertEqual(prompt.accessMode, .fullAccess)
        XCTAssertEqual(prompt.reasoningEffort, .high)
        XCTAssertEqual(prompt.choices, [])
        XCTAssertFalse(prompt.requireReason)

        let ask = workflow.steps[1]
        XCTAssertEqual(ask.kind, .ask)
        XCTAssertEqual(ask.prompt, "")
        XCTAssertNil(ask.model)
        XCTAssertNil(ask.accessMode)
        XCTAssertEqual(ask.questionTitle, "Ship it?")
        XCTAssertEqual(ask.questionDetail, "Check notes")
        XCTAssertEqual(ask.choices, ["yes", "no"])
        XCTAssertTrue(ask.requireReason)

        let roundTripped = try JSONDecoder().decode(CodeWorkflowDefinition.self, from: JSONEncoder().encode(workflow))
        XCTAssertEqual(roundTripped, workflow)

        let object = try jsonObject(workflow)
        XCTAssertEqual(object["orgId"] as? String, "org-1")
        XCTAssertEqual(object["webhookToken"] as? String, "mwh_abc")
        XCTAssertEqual(object["tags"] as? [String], ["release", "ci"])
        let steps = try XCTUnwrap(object["steps"] as? [[String: Any]])
        XCTAssertEqual(steps[0]["accessMode"] as? String, "full_access")
        XCTAssertEqual(steps[0]["reasoningEffort"] as? String, "high")
        XCTAssertNil(steps[0]["requireReason"])
        XCTAssertEqual(steps[1]["requireReason"] as? Bool, true)
        XCTAssertNil(steps[1]["prompt"])
    }

    func testStepWithUnknownEffortAndEmptyModelDecodesToNil() throws {
        let step = try decode(CodeWorkflowStep.self, #"{"id":"s1","kind":"prompt","model":"","reasoningEffort":"ultra"}"#)
        XCTAssertNil(step.model)
        XCTAssertNil(step.reasoningEffort)
    }

    // MARK: Webhook URL

    func testWebhookURLTrimsOriginAndFallsBackToDefaultOrg() {
        let workflow = CodeWorkflowDefinition(
            id: "wf1",
            orgId: "org-1",
            projectId: "p1",
            name: "Triage",
            triggerType: .webhook,
            webhookToken: "mwh_abc"
        )
        XCTAssertEqual(
            workflow.webhookURL(serverOrigin: "https://morph.example.com"),
            "https://morph.example.com/v1/hooks/code/org-1/mwh_abc"
        )
        XCTAssertEqual(
            workflow.webhookURL(serverOrigin: "https://morph.example.com/"),
            "https://morph.example.com/v1/hooks/code/org-1/mwh_abc"
        )

        var noOrg = workflow
        noOrg.orgId = ""
        XCTAssertEqual(CodeWorkflowDefinition.defaultWebhookOrgId, "default")
        XCTAssertEqual(
            noOrg.webhookURL(serverOrigin: "https://morph.example.com/"),
            "https://morph.example.com/v1/hooks/code/default/mwh_abc"
        )
    }

    func testWebhookURLIsNilForManualTriggerOrMissingToken() {
        let manual = CodeWorkflowDefinition(
            id: "wf1",
            orgId: "org-1",
            projectId: "p1",
            name: "Triage",
            triggerType: .manual,
            webhookToken: "mwh_abc"
        )
        XCTAssertNil(manual.webhookURL(serverOrigin: "https://morph.example.com"))

        let noToken = CodeWorkflowDefinition(id: "wf1", orgId: "org-1", projectId: "p1", name: "Triage", triggerType: .webhook)
        XCTAssertNil(noToken.webhookURL(serverOrigin: "https://morph.example.com"))

        var blankToken = noToken
        blankToken.webhookToken = "   "
        XCTAssertNil(blankToken.webhookURL(serverOrigin: "https://morph.example.com"))
    }

    // MARK: Runs

    func testRunStatusTerminality() {
        XCTAssertFalse(CodeWorkflowRunStatus.queued.isTerminal)
        XCTAssertFalse(CodeWorkflowRunStatus.running.isTerminal)
        XCTAssertFalse(CodeWorkflowRunStatus.waitingInput.isTerminal)
        XCTAssertTrue(CodeWorkflowRunStatus.completed.isTerminal)
        XCTAssertTrue(CodeWorkflowRunStatus.failed.isTerminal)
        XCTAssertTrue(CodeWorkflowRunStatus.cancelled.isTerminal)
        XCTAssertEqual(CodeWorkflowRunStatus.waitingInput.rawValue, "waiting_input")
    }

    func testRunNeedsInputOnlyWhenWaitingWithPendingAsk() throws {
        let ask = CodeWorkflowPendingAsk(stepId: "s2", stepIndex: 1, title: "Ship it?")

        XCTAssertTrue(CodeWorkflowRun(id: "r", workflowId: "wf1", status: .waitingInput, pendingAsk: ask).needsInput)
        XCTAssertFalse(CodeWorkflowRun(id: "r", workflowId: "wf1", status: .waitingInput).needsInput)
        XCTAssertFalse(CodeWorkflowRun(id: "r", workflowId: "wf1", status: .running, pendingAsk: ask).needsInput)
        XCTAssertFalse(CodeWorkflowRun(id: "r", workflowId: "wf1", status: .completed, pendingAsk: ask).needsInput)

        let decoded = try decode(CodeWorkflowRun.self, runJSON)
        XCTAssertEqual(decoded.status, .waitingInput)
        XCTAssertEqual(decoded.pendingAsk?.title, "Ship it?")
        XCTAssertEqual(decoded.pendingAsk?.choices, ["yes", "no"])
        XCTAssertEqual(decoded.pendingAsk?.requireReason, true)
        XCTAssertEqual(decoded.stepStates, [])
        XCTAssertTrue(decoded.needsInput)
    }

    // MARK: Trigger request & response

    func testTriggerRequestRoundTripsAndOmitsNilFields() throws {
        let request = CodeWorkflowTriggerRequest(
            input: "Investigate the failing build",
            subjectUrl: "https://github.com/o/r/pull/12",
            tags: ["ci"],
            deliveryKey: "delivery-1"
        )
        let object = try jsonObject(request)
        XCTAssertEqual(object["input"] as? String, "Investigate the failing build")
        XCTAssertEqual(object["subjectUrl"] as? String, "https://github.com/o/r/pull/12")
        XCTAssertEqual(object["tags"] as? [String], ["ci"])
        XCTAssertEqual(object["deliveryKey"] as? String, "delivery-1")

        let roundTripped = try JSONDecoder().decode(CodeWorkflowTriggerRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(roundTripped, request)

        XCTAssertTrue(try jsonObject(CodeWorkflowTriggerRequest()).isEmpty)
    }

    func testTriggerResponseDecodesDeduplicatedAndRoundTrips() throws {
        let response = try decode(CodeWorkflowTriggerResponse.self, #"{"run":\#(runJSON),"deduplicated":true}"#)
        XCTAssertTrue(response.deduplicated)
        XCTAssertEqual(response.run.id, "run1")

        let fresh = try decode(CodeWorkflowTriggerResponse.self, #"{"run":\#(runJSON)}"#)
        XCTAssertFalse(fresh.deduplicated)

        let roundTripped = try JSONDecoder().decode(CodeWorkflowTriggerResponse.self, from: JSONEncoder().encode(response))
        XCTAssertEqual(roundTripped, response)
    }

    // MARK: Capability

    func testTakesWorkflowsFollowsDaemonCapability() throws {
        let json = #"{"memberId":"aaron","projects":[],"threads":[],"approvals":[],"artifacts":[],"plugins":[],"accounts":[],"capabilities":["quotes","workflows"]}"#
        let snapshot = try decode(MorphCodeStateSnapshot.self, json)
        XCTAssertTrue(snapshot.takesWorkflows)
        let older = MorphCodeStateSnapshot(memberId: "aaron", projects: [], threads: [], approvals: [], artifacts: [], plugins: [], accounts: [])
        XCTAssertFalse(older.takesWorkflows)

        let health = try decode(CodeDaemonHealth.self, #"{"status":"ok","capabilities":["workflows"]}"#)
        XCTAssertTrue(health.takesWorkflows)
        let olderHealth = try decode(CodeDaemonHealth.self, #"{"status":"ok","capabilities":["references"]}"#)
        XCTAssertFalse(olderHealth.takesWorkflows)
        let noCapabilities = try decode(CodeDaemonHealth.self, #"{"status":"ok"}"#)
        XCTAssertFalse(noCapabilities.takesWorkflows)
    }

    // MARK: Transport

    func testWorkflowCRUDAndHookRotationReachTheirRoutes() async throws {
        WorkflowStubURLProtocol.responses["/v1/code/workflows"] = (200, #"{"workflows":[\#(workflowJSON)]}"#)
        let workflows = try await transport.fetchCodeWorkflows()
        XCTAssertEqual(workflows.map(\.id), ["wf1"])
        XCTAssertEqual(try last.method, "GET")
        XCTAssertEqual(try last.url.path, "/v1/code/workflows")
        XCTAssertNil(try last.url.query)

        WorkflowStubURLProtocol.responses["/v1/code/workflows"] = (201, #"{"workflow":\#(workflowJSON)}"#)
        let created = try await transport.createCodeWorkflow(
            CodeWorkflowUpsertRequest(
                projectId: "p1",
                name: "Triage",
                triggerType: .webhook,
                steps: [CodeWorkflowStep(id: "s1", kind: .prompt, prompt: "Summarize")]
            )
        )
        XCTAssertEqual(created.id, "wf1")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try last.url.path, "/v1/code/workflows")
        let createBody = try lastBody()
        XCTAssertEqual(createBody["projectId"] as? String, "p1")
        XCTAssertEqual(createBody["name"] as? String, "Triage")
        XCTAssertEqual(createBody["triggerType"] as? String, "webhook")
        XCTAssertNil(createBody["description"])
        XCTAssertNil(createBody["enabled"])
        let steps = try XCTUnwrap(createBody["steps"] as? [[String: Any]])
        XCTAssertEqual(steps.first?["kind"] as? String, "prompt")
        XCTAssertEqual(steps.first?["prompt"] as? String, "Summarize")

        WorkflowStubURLProtocol.responses["/v1/code/workflows/wf1/rotate-hook"] = (200, #"{"workflow":\#(workflowJSON)}"#)
        let rotated = try await transport.rotateCodeWorkflowHook(id: "wf1")
        XCTAssertEqual(rotated.webhookToken, "mwh_abc")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try last.url.path, "/v1/code/workflows/wf1/rotate-hook")

        WorkflowStubURLProtocol.responses["/v1/code/workflows/wf1"] = (200, #"{"ok":true}"#)
        try await transport.deleteCodeWorkflow(id: "wf1")
        XCTAssertEqual(try last.method, "DELETE")
        XCTAssertEqual(try last.url.path, "/v1/code/workflows/wf1")
    }

    func testTriggerPostsRunInputAndDecodesDeduplicatedRun() async throws {
        WorkflowStubURLProtocol.responses["/v1/code/workflows/wf1/runs"] = (200, #"{"run":\#(runJSON),"deduplicated":true}"#)

        let response = try await transport.triggerCodeWorkflow(
            id: "wf1",
            CodeWorkflowTriggerRequest(input: "Go", subjectUrl: "https://example.com/issue/1", tags: ["ops"], deliveryKey: "d-1")
        )

        XCTAssertTrue(response.deduplicated)
        XCTAssertEqual(response.run.id, "run1")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try last.url.path, "/v1/code/workflows/wf1/runs")
        let body = try lastBody()
        XCTAssertEqual(body["input"] as? String, "Go")
        XCTAssertEqual(body["subjectUrl"] as? String, "https://example.com/issue/1")
        XCTAssertEqual(body["tags"] as? [String], ["ops"])
        XCTAssertEqual(body["deliveryKey"] as? String, "d-1")
    }

    func testFetchRunsSendsOnlySetFilters() async throws {
        WorkflowStubURLProtocol.responses["/v1/code/workflow-runs"] = (200, #"{"runs":[\#(runJSON)]}"#)

        let runs = try await transport.fetchCodeWorkflowRuns(workflowId: "wf1", status: "waiting_input", needsInput: true, limit: 20)
        XCTAssertEqual(runs.map(\.id), ["run1"])
        XCTAssertEqual(try last.method, "GET")
        XCTAssertEqual(try last.url.path, "/v1/code/workflow-runs")
        XCTAssertEqual(
            query(try last.url),
            ["workflowId": "wf1", "status": "waiting_input", "needsInput": "true", "limit": "20"]
        )

        _ = try await transport.fetchCodeWorkflowRuns(workflowId: "  ", status: nil, needsInput: false, limit: nil)
        XCTAssertEqual(try last.url.path, "/v1/code/workflow-runs")
        XCTAssertEqual(query(try last.url), [:])
    }

    func testSignalCancelAndResumePostToRunRoutes() async throws {
        WorkflowStubURLProtocol.responses["/v1/code/workflow-runs/run1/signal"] = (200, #"{"run":\#(runJSON)}"#)
        let signalled = try await transport.signalCodeWorkflowRun(runId: "run1", choice: "yes", reason: "Notes look good")
        XCTAssertEqual(signalled.id, "run1")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try last.url.path, "/v1/code/workflow-runs/run1/signal")
        let body = try lastBody()
        XCTAssertEqual(body["choice"] as? String, "yes")
        XCTAssertEqual(body["reason"] as? String, "Notes look good")

        _ = try await transport.signalCodeWorkflowRun(runId: "run1", choice: "no", reason: "  ")
        let trimmedBody = try lastBody()
        XCTAssertEqual(trimmedBody["choice"] as? String, "no")
        XCTAssertNil(trimmedBody["reason"])

        WorkflowStubURLProtocol.responses["/v1/code/workflow-runs/run1/cancel"] = (200, #"{"run":\#(runJSON)}"#)
        _ = try await transport.cancelCodeWorkflowRun(runId: "run1")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try last.url.path, "/v1/code/workflow-runs/run1/cancel")

        WorkflowStubURLProtocol.responses["/v1/code/workflow-runs/run1/resume"] = (200, #"{"run":\#(runJSON)}"#)
        _ = try await transport.resumeCodeWorkflowRun(runId: "run1")
        XCTAssertEqual(try last.method, "POST")
        XCTAssertEqual(try last.url.path, "/v1/code/workflow-runs/run1/resume")
    }
}
