import Foundation
import UserNotifications

/// Notification replies are bound to the live approval UUID, never to a saved task.
@MainActor final class TaskNotices: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private var approvalID: UUID?
    private var statusID: UUID?
    var onApproval: ((UUID, Bool) -> Void)?
    var onStop: (() -> Void)?
    var onNextTask: ((String) -> Void)?

    override init() {
        super.init()
        center.delegate = self
        let allow = UNNotificationAction(identifier: "allow-once", title: "この一回を許可", options: [.authenticationRequired])
        let refuse = UNNotificationAction(identifier: "refuse", title: "実行せず停止", options: [.destructive])
        let stop = UNNotificationAction(identifier: "stop", title: "依頼を停止", options: [.destructive])
        let next = UNTextInputNotificationAction(identifier: "next-task", title: "続けて依頼する", options: [.authenticationRequired], textInputButtonTitle: "開始", textInputPlaceholder: "やってほしいこと")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "approval", actions: [allow, refuse], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "running", actions: [stop], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "finished", actions: [next], intentIdentifiers: [], options: [])
        ])
        clearApproval()
    }

    func requestPermission() async { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }

    func approval(_ request: ApprovalRequest) {
        clearApproval()
        approvalID = request.id
        let content = UNMutableNotificationContent()
        content.title = "この操作を許可しますか？"
        content.body = request.message
        content.categoryIdentifier = "approval"
        content.userInfo = ["approval": request.id.uuidString]
        content.sound = .default
        center.add(UNNotificationRequest(identifier: "local.approval", content: content, trigger: nil))
    }

    func clearApproval() {
        approvalID = nil
        center.removePendingNotificationRequests(withIdentifiers: ["local.approval"])
        center.removeDeliveredNotifications(withIdentifiers: ["local.approval"])
    }

    func status(_ text: String, running: Bool, nextTask: Bool = true) {
        let id = UUID(); statusID = id
        let content = UNMutableNotificationContent()
        content.title = running ? "MuseDive が操作しています" : "MuseDive の結果"
        content.body = String(text.prefix(300))
        content.categoryIdentifier = running ? "running" : nextTask ? "finished" : ""
        content.userInfo = ["status": id.uuidString]
        if !running { content.sound = .default }
        center.add(UNNotificationRequest(identifier: "local.task", content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                           withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let value = response.notification.request.content.userInfo["approval"] as? String
        let status = response.notification.request.content.userInfo["status"] as? String
        let nextText = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor [weak self] in
            defer { completionHandler() }
            guard let self else { return }
            if action == "stop", status == self.statusID?.uuidString { self.onStop?(); return }
            if action == "next-task", status == self.statusID?.uuidString, let nextText, !nextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.statusID = nil
                self.onNextTask?(nextText)
                return
            }
            guard let value, let id = UUID(uuidString: value), id == self.approvalID,
                  action == "allow-once" || action == "refuse" else { return }
            self.onApproval?(id, action == "allow-once")
            self.clearApproval()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                           withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([]) // The foreground app already shows the same state and buttons.
    }
}
