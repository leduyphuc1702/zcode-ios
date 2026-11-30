import XCTest
@testable import ZCode

@MainActor
final class LiveConfigModeTests: XCTestCase {
    func testHostConfigModeWinsOverLocalCopy() {
        let state: [String: Any] = ["config": ["mode": "yolo", "provider": "zai", "model": "glm-5", "thought": "high"]]
        let config = V4ConversationMapper.liveConfig(state)
        XCTAssertEqual(config.mode, .yolo)
        XCTAssertEqual(config.model?.providerId, "zai")
        XCTAssertEqual(config.model?.modelId, "glm-5")
        XCTAssertEqual(config.model?.reasoningLevel, "high")
    }

    func testBuildModeStaysAskBeforeChanges() {
        let config = V4ConversationMapper.liveConfig(["config": ["mode": "build"]])
        XCTAssertEqual(config.mode, .build)
        XCTAssertEqual(config.mode?.label, "Ask before changes")
    }

    func testMissingConfigLeavesSessionUntouched() {
        let config = V4ConversationMapper.liveConfig([:])
        XCTAssertNil(config.mode)
        XCTAssertNil(config.model)
    }
}

@MainActor
final class BackgroundTerminalMappingTests: XCTestCase {
    func testOnlyRunningBashWorksBecomeTerminalsOldestFirst() {
        let state: [String: Any] = ["backgroundWorks": [
            ["workId": "w2", "kind": "bash", "title": "npm run dev", "status": "running", "startedAt": 1_764_000_002_000, "anchorRowId": NSNull()],
            ["workId": "w1", "kind": "bash", "title": "tail -f log", "status": "running", "startedAt": 1_764_000_001_000, "cancellable": false, "anchorRowId": NSNull()],
            ["workId": "w3", "kind": "bash", "title": "done", "status": "failed", "startedAt": 1_764_000_003_000, "anchorRowId": NSNull()],
            ["workId": "w4", "kind": "subagent", "title": "explore", "status": "running", "startedAt": 1_764_000_004_000, "childSessionId": "c1", "anchorRowId": NSNull()]
        ]]
        let terminals = V4ConversationMapper.runningTerminals(state)
        XCTAssertEqual(terminals.map(\.id), ["w1", "w2"])
        XCTAssertEqual(terminals.first?.cancellable, false)
        XCTAssertEqual(terminals.last?.cancellable, true)
        XCTAssertEqual(terminals.last?.startedAt, Date(timeIntervalSince1970: 1_764_000_002))
    }

    func testOutputParsing() {
        let running = BackgroundTerminalOutput(json: ["kind": "output", "workId": "w", "status": "running", "output": "ok\n", "truncated": true])
        XCTAssertEqual(running?.output, "ok\n")
        XCTAssertEqual(running?.isRunning, true)
        XCTAssertEqual(running?.truncated, true)
        XCTAssertEqual(BackgroundTerminalOutput(json: ["kind": "output", "status": "completed", "output": ""])?.isRunning, false)
        XCTAssertNil(BackgroundTerminalOutput(json: ["kind": "unavailable", "workId": "w"]))
    }
}

@MainActor
final class PromptOutboxTests: XCTestCase {
    private func item(_ id: String) -> OutboxPrompt {
        OutboxPrompt(id: id, sessionId: "s1", workspacePath: "/w", text: "hello \(id)", attachments: [],
                     quotes: [], queue: false, createdAt: Date(timeIntervalSince1970: 100), failedAttempts: 2, rejection: nil)
    }

    func testOutboxSurvivesRestart() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        OutboxStore.save([item("cmd-a"), item("cmd-b")], to: url)
        XCTAssertEqual(OutboxStore.load(from: url), [item("cmd-a"), item("cmd-b")])
        OutboxStore.save([], to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(OutboxStore.load(from: url), [])
    }

    func testOnlyHostRepliesAreFinal() {
        XCTAssertTrue(AppStore.isTransientSendError(URLError(.notConnectedToInternet)))
        XCTAssertTrue(AppStore.isTransientSendError(URLError(.timedOut)))
        XCTAssertFalse(AppStore.isTransientSendError(V4CommandError(status: "rejected", reasonCode: "busy", message: nil)))
    }

    func testCommandIdsAreUnique() {
        XCTAssertNotEqual(OutboxPrompt.newCommandId(), OutboxPrompt.newCommandId())
        XCTAssertTrue(OutboxPrompt.newCommandId().hasPrefix("cmd-"))
    }
}

@MainActor
final class ResumeBridgeTests: XCTestCase {
    func testLongBackgroundOverRelayReopensBridge() {
        XCTAssertTrue(AppStore.resumeNeedsFreshBridge(isRelay: true, awaySeconds: 120))
        XCTAssertFalse(AppStore.resumeNeedsFreshBridge(isRelay: true, awaySeconds: 10))
        XCTAssertFalse(AppStore.resumeNeedsFreshBridge(isRelay: false, awaySeconds: 600))
    }
}
