import Foundation

/// One system notification about a task, in the desktop's vocabulary (`Avn` / `Pvn`).
struct TaskAlert: Equatable {
    enum Kind: String {
        case completed, failed, permission, input, plan
    }

    let kind: Kind
    let sessionId: String
    let title: String
    let subtitle: String?
    let body: String
}

/// Desktop `jvn` + `Fvn`: a session whose phase moves into `completedSuccess`/`completedInterrupted` or `error`
/// raises "Task completed" / "Task error occurred"; a new pending interaction raises a request for the user.
/// The first observation of a session only records a baseline, so launching or reconnecting never replays alerts.
struct TaskAlertTracker {
    enum Outcome: Equatable { case completed, failed }

    struct Observed: Equatable {
        var outcome: Outcome?
        var pending: Int
    }

    struct Changes: Equatable {
        var alerts: [TaskAlert] = []
        /// Sessions whose pending requests were all answered (here or on the computer).
        var resolved: [String] = []
    }

    private(set) var observed: [String: Observed] = [:]

    static func outcome(_ phase: String?) -> Outcome? {
        switch phase {
        case "completedSuccess", "completedInterrupted": return .completed
        case "error": return .failed
        default: return nil
        }
    }

    mutating func update(_ sessions: [AgentTaskSession]) -> Changes {
        var changes = Changes()
        for session in sessions {
            guard let phase = session.activityPhase else { continue }
            let now = Observed(outcome: Self.outcome(phase), pending: session.pendingInteractionCount)
            defer { observed[session.id] = now }
            guard let before = observed[session.id], before != now else { continue }
            if let outcome = now.outcome, outcome != before.outcome {
                changes.alerts.append(Self.outcomeAlert(outcome, session: session))
            }
            if now.pending > before.pending {
                changes.alerts.append(Self.interactionAlert(session))
            } else if now.pending == 0, before.pending > 0 {
                changes.resolved.append(session.id)
            }
        }
        return changes
    }

    // MARK: Content

    /// `J2`: "Task: {title}", or the fallback when the task has no title.
    static func taskLine(_ title: String, fallback: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : "Task: \(trimmed)"
    }

    static func outcomeAlert(_ outcome: Outcome, session: AgentTaskSession) -> TaskAlert {
        switch outcome {
        case .completed:
            // The phone adds what the desktop can't fit: the reply itself, under the task name.
            if let reply = replyPreview(session) {
                let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return TaskAlert(kind: .completed, sessionId: session.id, title: "Task completed",
                                 subtitle: title.isEmpty ? nil : title, body: reply)
            }
            return TaskAlert(kind: .completed, sessionId: session.id, title: "Task completed", subtitle: nil,
                             body: taskLine(session.title, fallback: "Task completed"))
        case .failed:
            return TaskAlert(kind: .failed, sessionId: session.id, title: "Task error occurred", subtitle: nil,
                             body: taskLine(session.title, fallback: "Task error occurred"))
        }
    }

    static func interactionAlert(_ session: AgentTaskSession) -> TaskAlert {
        if session.pendingPlan != nil {
            return TaskAlert(kind: .plan, sessionId: session.id, title: "Plan awaiting approval", subtitle: nil,
                             body: "Review the plan to continue.")
        }
        if session.pendingInteractionIsUserInput {
            let prompt = session.pendingQuestion?.question.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return TaskAlert(kind: .input, sessionId: session.id, title: "Your response is needed", subtitle: nil,
                             body: prompt.isEmpty ? taskLine(session.title, fallback: "Your response is needed") : prompt)
        }
        let summary = session.pendingPermission?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return TaskAlert(kind: .permission, sessionId: session.id, title: "Your confirmation is needed", subtitle: nil,
                         body: summary.isEmpty ? taskLine(session.title, fallback: "Your confirmation is needed") : summary)
    }

    /// The last assistant text of the conversation as one plain line, if this phone has the conversation loaded.
    static func replyPreview(_ session: AgentTaskSession, limit: Int = 220) -> String? {
        guard let last = session.messages.last(where: { $0.role == "assistant" && !$0.content.isEmpty }),
              let lastUser = session.messages.lastIndex(where: { $0.role == "user" }),
              let lastAssistant = session.messages.lastIndex(where: { $0.id == last.id }),
              lastAssistant > lastUser else { return nil }
        let plain = plainText(last.content)
        guard !plain.isEmpty else { return nil }
        return plain.count > limit ? String(plain.prefix(limit - 1)) + "…" : plain
    }

    static func plainText(_ markdown: String) -> String {
        var lines: [String] = []
        var inFence = false
        for raw in markdown.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence.toggle(); continue }
            if inFence || line.isEmpty { continue }
            if line.hasPrefix("|"), line.replacingOccurrences(of: " ", with: "").allSatisfy({ "|-:".contains($0) }) { continue }
            var text = line
            while let first = text.first, "#>".contains(first) { text.removeFirst() }
            text = text.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            text = text.replacingOccurrences(of: #"\*\*|__|`"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "|", with: " ")
            text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { lines.append(text) }
        }
        return lines.joined(separator: " ")
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
    }
}

/// The single, silently replaced notification that mirrors what is streaming while the app is hidden.
enum LiveStatus {
    static func content(sessions: [AgentTaskSession], activeSessionId: String, connected: Bool,
                        workingFor: (AgentTaskSession) -> String?, maxTasks: Int = 3) -> (title: String, body: String) {
        let running = sessions
            .filter { !$0.archived && BackgroundStreamingPolicy.isActiveWork($0) }
            .sorted { ($0.id == activeSessionId ? 1 : 0, $0.updatedAt) > ($1.id == activeSessionId ? 1 : 0, $1.updatedAt) }
        let waiting = sessions.filter { !$0.archived && $0.pendingInteractionCount > 0 }

        let title: String
        if !connected {
            title = "Reconnecting to your computer…"
        } else if running.isEmpty {
            title = waiting.isEmpty ? "Connected · listening for tasks" : "Waiting for you"
        } else {
            title = running.count == 1 ? "1 task running" : "\(running.count) tasks running"
        }

        var lines: [String] = []
        for session in running.prefix(maxTasks) {
            var line = session.displayTitle
            if let duration = workingFor(session) { line += " · \(duration)" }
            lines.append(line)
            if session.id == activeSessionId, let tail = streamingTail(session) { lines.append(tail) }
        }
        if running.count > maxTasks { lines.append("+\(running.count - maxTasks) more") }
        for session in waiting.prefix(maxTasks) where !running.contains(where: { $0.id == session.id }) {
            lines.append("\(session.displayTitle) · waiting for you")
        }
        if lines.isEmpty { lines.append("ZCode keeps streaming in the background.") }
        return (title, lines.joined(separator: "\n"))
    }

    /// The end of the reply being written right now, so the lock screen shows the stream move.
    static func streamingTail(_ session: AgentTaskSession, limit: Int = 140) -> String? {
        guard let last = session.messages.last, last.role == "assistant" else { return nil }
        let plain = TaskAlertTracker.plainText(last.content)
        guard !plain.isEmpty else { return nil }
        return plain.count > limit ? "…" + String(plain.suffix(limit - 1)) : plain
    }
}

/// When the app keeps streaming after it leaves the screen.
public enum BackgroundStreamingMode: String, Codable, CaseIterable {
    case off
    case whileRunning
    case always

    var label: String {
        switch self {
        case .off: return "Off"
        case .whileRunning: return "While tasks run"
        case .always: return "Always"
        }
    }
}

enum BackgroundStreamingPolicy {
    /// Work that is still producing output the phone should hear about.
    static func isActiveWork(_ session: AgentTaskSession) -> Bool {
        if session.status == .running || session.hasBackgroundWork { return true }
        return session.activityPhase == "running" || session.activityPhase == "prewarming"
    }

    static func shouldStream(mode: BackgroundStreamingMode, hasHost: Bool, sessions: [AgentTaskSession], pendingOutbox: Int) -> Bool {
        guard hasHost else { return false }
        switch mode {
        case .off: return false
        case .always: return true
        case .whileRunning: return pendingOutbox > 0 || sessions.contains(where: isActiveWork)
        }
    }
}
