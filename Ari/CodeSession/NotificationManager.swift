//
//  NotificationManager.swift
//  Ari
//
//  Manages local push notifications for code session events — primarily tool approval requests.
//  When the agentic loop needs user approval and Ari is not in the foreground, a notification
//  banner appears so the user can quickly come back and approve/reject the pending tool calls.
//  macOS only.
//

#if os(macOS)

import Foundation
import UserNotifications
import AppKit

extension Notification.Name {
    /// Posted when the user taps an "approval needed" notification; payload is nil.
    static let openCodeSessionViewForApproval = Notification.Name("Ari.openCodeSessionViewForApproval")
}

class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private static let approvalCategoryID = "IARI_TOOL_APPROVAL"

    private override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        // Register notification action buttons for the approval category.
        // "Approve" and "Always Approve" run in background (no .foreground) so the user can
        // action pending tool calls without switching back to Ari.
        let approveAction = UNNotificationAction(
            identifier: "APPROVE_ALL",
            title: "Approve",
            options: []          // background — no app switch needed
        )
        let alwaysApproveAction = UNNotificationAction(
            identifier: "ALWAYS_APPROVE",
            title: "Always Approve",
            options: []          // background — enables all auto-approve settings
        )
        let cancelAction = UNNotificationAction(
            identifier: "CANCEL_ALL",
            title: "Cancel",
            options: [.destructive]  // red label, background
        )
        let category = UNNotificationCategory(
            identifier: Self.approvalCategoryID,
            actions: [approveAction, alwaysApproveAction, cancelAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    // MARK: - Authorization

    /// Request notification permission. Should be called once when code sessions are first used.
    func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                print("🔔 Notification auth error: \(error.localizedDescription)")
            } else {
                print("🔔 Notification authorization granted: \(granted)")
            }
        }
    }

    // MARK: - Posting Notifications

    /// Post a notification telling the user tool calls are waiting for approval.
    func postToolApprovalNotification(toolCalls: [ToolCall]) {
        let content = UNMutableNotificationContent()
        content.title = "Ari Code Session"
        content.sound = .default
        content.categoryIdentifier = Self.approvalCategoryID

        if toolCalls.count == 1 {
            let call = toolCalls[0]
            var detail = call.tool
            if let path = call.parameters["path"] {
                let filename = URL(fileURLWithPath: path).lastPathComponent
                detail = "\(call.tool): \(filename)"
            } else if let cmd = call.parameters["command"] {
                detail = "\(call.tool): \(String(cmd.prefix(60)))"
            }
            content.body = "Waiting for approval — \(detail)"
        } else {
            content.body = "\(toolCalls.count) tool calls waiting for your approval"
        }

        // Cancel any previous unanswered approval notification before posting a new one
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["ari-tool-approval"])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["ari-tool-approval"])

        let request = UNNotificationRequest(
            identifier: "ari-tool-approval",
            content: content,
            trigger: nil // deliver immediately
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("🔔 Failed to post approval notification: \(error.localizedDescription)")
            } else {
                print("🔔 Posted tool approval notification for \(toolCalls.count) call(s)")
            }
        }
    }

    /// Dismiss any pending tool-approval notification (called when session ends or calls are approved).
    func dismissApprovalNotification() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["ari-tool-approval"])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["ari-tool-approval"])
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Deliver notifications even when the app is in the foreground.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Only show the banner/sound if the user is NOT already looking at CodeSessionView
        // For simplicity, always show it — the user can see the in-app UI too
        completionHandler([.banner, .sound])
    }

    /// Handle the user tapping the notification or one of the action buttons.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.notification.request.content.categoryIdentifier == Self.approvalCategoryID else {
            completionHandler()
            return
        }

        DispatchQueue.main.async {
            switch response.actionIdentifier {
            case "APPROVE_ALL":
                // Approve all pending calls without bringing the app to foreground.
                // The toolCallsApprovedNotification will resume the agentic loop automatically.
                CodeSessionManager.shared.approveAllPendingCalls(alwaysAllow: false)

            case "ALWAYS_APPROVE":
                // Approve all pending calls AND enable all auto-approve settings.
                CodeSessionManager.shared.approveAllPendingCalls(alwaysAllow: true)

            case "CANCEL_ALL":
                // Reject all pending calls and stop the agentic loop.
                CodeSessionManager.shared.rejectAllPendingCalls()

            default:
                // Default tap (no action button) — bring Ari to foreground to review in UI.
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: .openCodeSessionViewForApproval, object: nil)
            }
        }
        completionHandler()
    }
}

#endif
