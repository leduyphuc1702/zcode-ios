import Foundation
import UIKit
import UserNotifications

@MainActor
final class TaskAlertsState {
    var tracker = TaskAlertTracker()
    /// Last delivery per notification id; the two activity indexes can briefly disagree and replay a transition.
    var lastDelivered: [String: Date] = [:]
    let keeper = BackgroundAudioKeeper()
    let delegate = TaskNotificationDelegate()
    var keeperStopTask: Task<Void, Never>?
    var liveTicker: Task<Void, Never>?
    var lastLiveContent: String?
    var pendingOpenSessionId: String?
}

/// Routes notification callbacks to the store: foreground presentation and tap-to-open.
final class TaskNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    weak var store: AppStore?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        Task { @MainActor in
            completionHandler(self.store?.foregroundPresentation(for: info) ?? [.banner, .list, .sound])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        Task { @MainActor in
            self.store?.openFromNotification(info)
            completionHandler()
        }
    }
}

extension AppStore {
    static let liveStatusNotificationId = "zcode.live-status"
    private static let alertCooldown: TimeInterval = 20

    // MARK: Setup

    /// Must run before launch finishes so a tap that cold-launches the app still reaches the delegate.
    func installNotificationDelegate() {
        taskAlerts.delegate.store = self
        UNUserNotificationCenter.current().delegate = taskAlerts.delegate
        if notificationsEnabled { requestNotificationAuthorization() }
    }

    func requestNotificationAuthorization() {
        guard !isUITestSeededMode else { return }
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    // MARK: Task alerts

    /// Called after either activity index (controller tasks index or per-workspace sessions index) is applied.
    func observeTaskActivity() {
        guard !isUITestSeededMode else { return }
        let changes = taskAlerts.tracker.update(sessions)
        changes.alerts.forEach(deliver)
        if !changes.resolved.isEmpty {
            let ids = changes.resolved.flatMap { sessionId in
                [TaskAlert.Kind.permission, .input, .plan].map { Self.alertId($0, sessionId) }
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        openPendingNotificationTarget()
        reevaluateBackgroundStreaming()
        refreshLiveStatus()
    }

    static func alertId(_ kind: TaskAlert.Kind, _ sessionId: String) -> String {
        "zcode.task.\(kind.rawValue).\(sessionId)"
    }

    private func wants(_ kind: TaskAlert.Kind) -> Bool {
        guard notificationsEnabled else { return false }
        switch kind {
        case .completed: return notifyCompletions
        case .failed: return notifyFailures
        case .permission, .plan: return notifyApprovals
        case .input: return notifyQuestions
        }
    }

    private func deliver(_ alert: TaskAlert) {
        guard wants(alert.kind) else { return }
        let id = Self.alertId(alert.kind, alert.sessionId)
        let now = Date()
        if let last = taskAlerts.lastDelivered[id], now.timeIntervalSince(last) < Self.alertCooldown { return }
        taskAlerts.lastDelivered[id] = now

        let content = UNMutableNotificationContent()
        content.title = alert.title
        if let subtitle = alert.subtitle { content.subtitle = subtitle }
        content.body = alert.body
        content.threadIdentifier = alert.sessionId
        content.userInfo = ["sessionId": alert.sessionId, "kind": alert.kind.rawValue]
        if notificationSoundEnabled { content.sound = .default }
        switch alert.kind {
        case .permission, .input, .plan: content.interruptionLevel = .timeSensitive
        case .completed, .failed: content.interruptionLevel = .active
        }
        let center = UNUserNotificationCenter.current()
        if alert.kind == .completed || alert.kind == .failed {
            center.removeDeliveredNotifications(withIdentifiers: [
                Self.alertId(.completed, alert.sessionId), Self.alertId(.failed, alert.sessionId)
            ])
        }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))

        let category: String = {
            switch alert.kind {
            case .completed: return "completed"
            case .failed: return "error"
            case .permission, .plan: return "approval"
            case .input: return "question"
            }
        }()
        notificationInbox.insert(NotificationInboxItem(id: "\(id).\(Int(now.timeIntervalSince1970))", category: category,
                                                       title: alert.title, detail: alert.body, sessionId: alert.sessionId,
                                                       createdAt: now, isRead: false), at: 0)
        if notificationInbox.count > 100 { notificationInbox.removeLast(notificationInbox.count - 100) }
    }

    /// In the foreground the conversation on screen already shows its own outcome; everything else still banners.
    func foregroundPresentation(for info: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        if info["live"] as? Bool == true { return [] }
        let sessionId = info["sessionId"] as? String
        let onScreen = UIApplication.shared.applicationState == .active && mobilePage == .chat && sessionId == activeSessionId
        if onScreen { return [.list] }
        return notificationSoundEnabled ? [.banner, .list, .sound] : [.banner, .list]
    }

    func openFromNotification(_ info: [AnyHashable: Any]) {
        guard let sessionId = info["sessionId"] as? String, !sessionId.isEmpty else { return }
        taskAlerts.pendingOpenSessionId = sessionId
        openPendingNotificationTarget()
    }

    private func openPendingNotificationTarget() {
        guard let sessionId = taskAlerts.pendingOpenSessionId,
              let session = sessions.first(where: { $0.id == sessionId }) else { return }
        taskAlerts.pendingOpenSessionId = nil
        if let idx = notificationInbox.firstIndex(where: { $0.sessionId == sessionId && !$0.isRead }) {
            notificationInbox[idx].isRead = true
        }
        selectSession(session)
    }

    // MARK: Background streaming

    /// The socket may keep working: on screen, or hidden while the audio keep-alive holds the process.
    var canSyncLive: Bool { liveSync.isForeground || taskAlerts.keeper.isRunning }

    var isBackgroundStreaming: Bool { taskAlerts.keeper.isRunning }

    private var wantsBackgroundStreaming: Bool {
        BackgroundStreamingPolicy.shouldStream(
            mode: backgroundStreamingMode,
            hasHost: activeConnection.map { $0.transport != .enterpriseSandbox } ?? false,
            sessions: sessions,
            pendingOutbox: outbox.count
        )
    }

    /// `.background`: true when the keep-alive took over, so the bridge never goes stale.
    func beginBackgroundStreaming() -> Bool {
        guard !isUITestSeededMode, wantsBackgroundStreaming, taskAlerts.keeper.start() else { return false }
        startLiveTicker()
        refreshLiveStatus()
        if !isLiveHostConnected { verifyLiveConnection() }
        return true
    }

    /// `.active` or the work ran out: drop the keep-alive and the live status notification.
    func endBackgroundStreaming() {
        taskAlerts.keeperStopTask?.cancel()
        taskAlerts.keeperStopTask = nil
        taskAlerts.liveTicker?.cancel()
        taskAlerts.liveTicker = nil
        taskAlerts.keeper.stop()
        taskAlerts.lastLiveContent = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.liveStatusNotificationId])
    }

    func reevaluateBackgroundStreaming() {
        guard !liveSync.isForeground, !isUITestSeededMode else { return }
        if taskAlerts.keeper.isRunning {
            if wantsBackgroundStreaming {
                taskAlerts.keeperStopTask?.cancel()
                taskAlerts.keeperStopTask = nil
            } else if taskAlerts.keeperStopTask == nil {
                // Linger briefly so the final frames and their alerts arrive before iOS suspends the app.
                taskAlerts.keeperStopTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard !Task.isCancelled else { return }
                    self.taskAlerts.keeperStopTask = nil
                    guard !self.liveSync.isForeground, !self.wantsBackgroundStreaming else { return }
                    self.endBackgroundStreaming()
                    self.handOffToSuspension()
                }
            }
        } else if wantsBackgroundStreaming, beginBackgroundStreaming() {
            liveSync.backgroundedAt = nil
        }
    }

    private func startLiveTicker() {
        taskAlerts.liveTicker?.cancel()
        taskAlerts.liveTicker = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                self.reevaluateBackgroundStreaming()
                self.refreshLiveStatus()
            }
        }
    }

    func refreshLiveStatus() {
        guard !liveSync.isForeground, taskAlerts.keeper.isRunning else { return }
        let center = UNUserNotificationCenter.current()
        guard notificationsEnabled, liveStatusNotificationEnabled else {
            if taskAlerts.lastLiveContent != nil {
                taskAlerts.lastLiveContent = nil
                center.removeDeliveredNotifications(withIdentifiers: [Self.liveStatusNotificationId])
            }
            return
        }
        let status = LiveStatus.content(sessions: sessions, activeSessionId: activeSessionId,
                                        connected: isLiveHostConnected) { session in
            guard let start = Self.runningTurnStart(session) else { return nil }
            return "Working for " + Self.workDurationText(milliseconds: Date().timeIntervalSince(start) * 1000)
        }
        let signature = status.title + "\n" + status.body
        guard signature != taskAlerts.lastLiveContent else { return }
        taskAlerts.lastLiveContent = signature

        let content = UNMutableNotificationContent()
        content.title = status.title
        content.body = status.body
        content.threadIdentifier = Self.liveStatusNotificationId
        content.interruptionLevel = .passive
        content.relevanceScore = 1
        content.userInfo = ["live": true, "sessionId": activeSessionId]
        center.add(UNNotificationRequest(identifier: Self.liveStatusNotificationId, content: content, trigger: nil))
    }
}
