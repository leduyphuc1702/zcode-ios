import XCTest
@testable import ZCode

final class TaskAlertsTests: XCTestCase {
    private func session(_ id: String, title: String = "Fix gateway", phase: String?, pending: Int = 0,
                         userInput: Bool = false, messages: [ChatTurnMessage] = []) -> AgentTaskSession {
        var s = AgentTaskSession(
            id: id, traceId: "trace", projectId: "p1", workspacePath: "/w/a", title: title,
            status: .idle, mode: .build, modelId: "", effort: .high, pinned: false, archived: false,
            unread: false, offPeakEnabled: false, createdAt: Date(), updatedAt: Date(),
            contextUsedPercent: 0, totalTokensIn: 0, totalTokensOut: 0, cachedTokens: 0, costUSD: 0,
            messages: messages, todos: [], pendingPermission: nil, pendingQuestion: nil, pendingPlan: nil,
            queuedPrompts: [], checkpoints: []
        )
        s.activityPhase = phase
        s.pendingInteractionCount = pending
        s.pendingInteractionIsUserInput = userInput
        return s
    }

    private func msg(_ id: String, _ role: String, _ content: String) -> ChatTurnMessage {
        ChatTurnMessage(id: id, role: role, content: content, thought: nil, thoughtDurationMs: 0, tools: [], attachments: [],
                        timestamp: Date(), modelLabel: nil, tokensIn: 0, tokensOut: 0, durationMs: 0, feedback: 0)
    }

    func testFirstObservationOnlySeedsTheBaseline() {
        var tracker = TaskAlertTracker()
        let changes = tracker.update([session("a", phase: "completedSuccess"), session("b", phase: "error", pending: 1)])
        XCTAssertEqual(changes.alerts.count, 0)
    }

    func testRunningToCompletedAlertsOnceWithTaskLine() {
        var tracker = TaskAlertTracker()
        _ = tracker.update([session("a", phase: "running")])
        let done = tracker.update([session("a", phase: "completedSuccess")])
        XCTAssertEqual(done.alerts, [TaskAlert(kind: .completed, sessionId: "a", title: "Task completed", subtitle: nil, body: "Task: Fix gateway")])
        XCTAssertEqual(tracker.update([session("a", phase: "completedSuccess")]).alerts.count, 0)
        XCTAssertEqual(tracker.update([session("a", phase: "completedInterrupted")]).alerts.count, 0)
    }

    func testErrorAndUntitledFallbacks() {
        var tracker = TaskAlertTracker()
        _ = tracker.update([session("a", title: " ", phase: "running")])
        let failed = tracker.update([session("a", title: " ", phase: "error")])
        XCTAssertEqual(failed.alerts.first?.title, "Task error occurred")
        XCTAssertEqual(failed.alerts.first?.body, "Task error occurred")
    }

    func testCompletedAlertCarriesTheReplyWhenLoaded() {
        var tracker = TaskAlertTracker()
        let messages = [msg("u", "user", "hi"), msg("r", "assistant", "## Done\n\nAll **tests** pass.\n```\ncode\n```\n| a | b |\n|---|---|\n| 1 | 2 |")]
        _ = tracker.update([session("a", phase: "running", messages: messages)])
        let alert = tracker.update([session("a", phase: "completedSuccess", messages: messages)]).alerts.first
        XCTAssertEqual(alert?.subtitle, "Fix gateway")
        XCTAssertEqual(alert?.body, "Done All tests pass. a b 1 2")
    }

    func testStaleReplyFromAnEarlierTurnIsNotUsed() {
        let messages = [msg("r0", "assistant", "old"), msg("u", "user", "again")]
        XCTAssertNil(TaskAlertTracker.replyPreview(session("a", phase: nil, messages: messages)))
    }

    func testNewPendingInteractionKindsAndResolution() {
        var tracker = TaskAlertTracker()
        _ = tracker.update([session("a", phase: "running"), session("b", phase: "running"), session("c", phase: "running")])
        var a = session("a", phase: "running", pending: 1)
        a.pendingPermission = PermissionPrompt(id: "p", toolName: "Bash", summary: "Run npm test", commandOrPath: "npm test",
                                               previewDiffOrCommand: "", riskLevel: "LOW")
        let b = session("b", phase: "running", pending: 1, userInput: true)
        var c = session("c", phase: "running", pending: 1)
        c.pendingPlan = PlanReviewPrompt(id: "plan", title: "Plan", summary: "", steps: [], verification: "")
        let alerts = tracker.update([a, b, c]).alerts
        XCTAssertEqual(alerts.map(\.kind), [.permission, .input, .plan])
        XCTAssertEqual(alerts[0].body, "Run npm test")
        XCTAssertEqual(alerts[1].title, "Your response is needed")
        XCTAssertEqual(alerts[1].body, "Task: Fix gateway")
        XCTAssertEqual(alerts[2].body, "Review the plan to continue.")

        let resolved = tracker.update([session("a", phase: "running"), b, c])
        XCTAssertEqual(resolved.resolved, ["a"])
        XCTAssertEqual(resolved.alerts.count, 0)
    }

    func testCompletionWithAPendingRequestRaisesBoth() {
        var tracker = TaskAlertTracker()
        _ = tracker.update([session("a", phase: "running")])
        let changes = tracker.update([session("a", phase: "completedSuccess", pending: 1, userInput: true)])
        XCTAssertEqual(changes.alerts.map(\.kind), [.completed, .input])
    }

    func testBackgroundStreamingPolicy() {
        let idle = session("a", phase: "completedSuccess")
        let running = session("b", phase: "running")
        XCTAssertTrue(BackgroundStreamingPolicy.shouldStream(mode: .whileRunning, hasHost: true, sessions: [idle, running], pendingOutbox: 0))
        XCTAssertTrue(!BackgroundStreamingPolicy.shouldStream(mode: .whileRunning, hasHost: true, sessions: [idle], pendingOutbox: 0))
        XCTAssertTrue(BackgroundStreamingPolicy.shouldStream(mode: .whileRunning, hasHost: true, sessions: [idle], pendingOutbox: 1))
        XCTAssertTrue(BackgroundStreamingPolicy.shouldStream(mode: .always, hasHost: true, sessions: [], pendingOutbox: 0))
        XCTAssertTrue(!BackgroundStreamingPolicy.shouldStream(mode: .always, hasHost: false, sessions: [running], pendingOutbox: 0))
        XCTAssertTrue(!BackgroundStreamingPolicy.shouldStream(mode: .off, hasHost: true, sessions: [running], pendingOutbox: 0))
    }

    func testLiveStatusListsRunningTasksAndTheStreamingTail() {
        let active = session("a", title: "Refactor", phase: "running",
                             messages: [msg("u", "user", "go"), msg("r", "assistant", "Writing the **parser** now")])
        let other = session("b", title: "Docs", phase: "prewarming")
        let waiting = session("c", title: "Deploy", phase: "running", pending: 1)
        var done = session("d", title: "Old", phase: "completedSuccess")
        done.pendingInteractionCount = 0
        let status = LiveStatus.content(sessions: [other, done, active, waiting], activeSessionId: "a", connected: true,
                                        workingFor: { $0.id == "a" ? "Working for 2m 5s" : nil })
        XCTAssertEqual(status.title, "3 tasks running")
        XCTAssertEqual(status.body.components(separatedBy: "\n").first, "Refactor · Working for 2m 5s")
        XCTAssertTrue(status.body.contains("Writing the parser now"))
        XCTAssertTrue(status.body.contains("Deploy"))
        XCTAssertTrue(!status.body.contains("Old"))

        let offline = LiveStatus.content(sessions: [], activeSessionId: "", connected: false, workingFor: { _ in nil })
        XCTAssertEqual(offline.title, "Reconnecting to your computer…")
        let quiet = LiveStatus.content(sessions: [done], activeSessionId: "", connected: true, workingFor: { _ in nil })
        XCTAssertEqual(quiet.title, "Connected · listening for tasks")
    }

    func testSilentClipIsAValidWave() {
        let clip = BackgroundAudioKeeper.silentClip
        XCTAssertEqual(String(decoding: clip.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(clip.count, 44 + 16000)
    }
}
