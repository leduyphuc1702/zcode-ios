import Foundation

/// A prompt the host has not acknowledged yet. Its id is the V4 `sendText` command id, so a retry after a lost
/// ack is deduplicated by the host (`duplicate`) instead of running the prompt twice.
public struct OutboxPrompt: Codable, Identifiable, Equatable {
    public var id: String
    public var sessionId: String
    public var workspacePath: String
    public var text: String
    public var attachments: [ComposerAttachment]
    public var quotes: [ConversationQuote]
    public var queue: Bool
    public var createdAt: Date
    public var failedAttempts: Int
    /// Set when the host rejected the prompt; such items wait for an explicit retry.
    public var rejection: String?

    public static func newCommandId() -> String { "cmd-\(UUID().uuidString.lowercased())" }
}

enum OutboxStore {
    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("prompt-outbox-v1.json")
    }

    static func load(from url: URL = fileURL) -> [OutboxPrompt] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([OutboxPrompt].self, from: data)) ?? []
    }

    static func save(_ items: [OutboxPrompt], to url: URL = fileURL) {
        if items.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension AppStore {
    /// A host reply (`V4CommandError`) is final; anything else — no socket, timeout, dead bridge — may succeed later.
    nonisolated static func isTransientSendError(_ error: Error) -> Bool {
        !(error is V4CommandError)
    }

    var activeSessionOutbox: [OutboxPrompt] {
        outbox.filter { $0.sessionId == activeSessionId }
    }

    func enqueueOutboxPrompt(_ item: OutboxPrompt) {
        if let idx = outbox.firstIndex(where: { $0.id == item.id }) {
            outbox[idx] = item
        } else {
            outbox.append(item)
        }
        scheduleOutboxDrain(after: 2)
    }

    func removeOutboxPrompt(_ id: String) {
        outbox.removeAll { $0.id == id }
    }

    func retryOutboxPrompt(_ id: String) {
        guard let idx = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[idx].rejection = nil
        outbox[idx].failedAttempts = 0
        scheduleOutboxDrain(after: 0)
    }

    /// Moves an unsent prompt back into the composer so it can be changed before sending again.
    func editOutboxPrompt(_ id: String) {
        guard let item = outbox.first(where: { $0.id == id }) else { return }
        removeOutboxPrompt(id)
        composerText = item.text
        composerAttachments = item.attachments
        composerQuotes = item.quotes
    }

    /// Sessions renamed from a local draft id to the host id keep their unsent prompts.
    func retargetOutbox(from oldId: String, to newId: String) {
        for idx in outbox.indices where outbox[idx].sessionId == oldId {
            outbox[idx].sessionId = newId
        }
    }

    /// Sends queued prompts oldest first. A transient failure stops the pass so later prompts never overtake it.
    func scheduleOutboxDrain(after seconds: Double) {
        guard !isUITestSeededMode, outbox.contains(where: { $0.rejection == nil }) else { return }
        liveSync.outboxDrainTask?.cancel()
        liveSync.outboxDrainTask = Task { @MainActor in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await self.drainOutbox()
        }
    }

    private func drainOutbox() async {
        var deferredSessions = Set<String>()
        while let item = outbox.sorted(by: { $0.createdAt < $1.createdAt })
            .first(where: { $0.rejection == nil && !deferredSessions.contains($0.sessionId) }) {
            guard !Task.isCancelled, isLiveHostConnected, liveSync.isForeground else { return }
            guard let session = sessions.first(where: { $0.id == item.sessionId }) else {
                markOutboxRejected(item.id, reason: "The task for this prompt is no longer open.")
                continue
            }
            // The relay reaches one workspace at a time; the rest wait until that workspace is opened again
            // rather than having the bridge switched away from what the user is looking at.
            if await rpcClient.isRelay {
                let key = ZCodeRPCClient.resolveWorkspaceKey(
                    workspacePath: session.workspacePath,
                    workspaceIdentity: workspaceIdentityByPath[session.workspacePath]
                )
                if await rpcClient.currentBridge()?.workspaceKey != key {
                    deferredSessions.insert(item.sessionId)
                    continue
                }
            }
            let outcome = await v4DeliverPrompt(item)
            switch outcome {
            case .sent:
                removeOutboxPrompt(item.id)
            case .rejected(let reason):
                markOutboxRejected(item.id, reason: reason)
            case .unsupported:
                markOutboxRejected(item.id, reason: "This computer's ZCode does not accept prompts from the phone.")
            case .transient(let targetId):
                retargetOutbox(from: item.sessionId, to: targetId)
                guard let idx = outbox.firstIndex(where: { $0.id == item.id }) else { return }
                outbox[idx].failedAttempts += 1
                let attempts = outbox[idx].failedAttempts
                scheduleOutboxDrain(after: min(30, pow(2, Double(min(attempts, 5)))))
                return
            }
        }
    }

    private func markOutboxRejected(_ id: String, reason: String) {
        guard let idx = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[idx].rejection = reason
    }
}
