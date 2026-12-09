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
import CryptoKit
import AppKit

extension Notification.Name {
    /// Posted when the user taps an "approval needed" notification; payload is nil.
    static let openCodeSessionViewForApproval = Notification.Name("Ari.openCodeSessionViewForApproval")
}

class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private static let approvalCategoryID = "IARI_TOOL_APPROVAL"
    /// Several calls, or one whose full text does not fit in the banner: Reject / open only, no Approve button.
    private static let reviewCategoryID = "IARI_TOOL_REVIEW"

    /// Digest of everything the pending calls will do (tool and every parameter in full). An Approve
    /// tap applies only while the pending set still has the digest the banner was posted for.
    nonisolated static func fingerprint(_ calls: [ToolCall]) -> String {
        var h = SHA256()
        for line in calls.map({ c in c.tool + "\u{1F}" + c.parameters.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1E}") }).sorted() {
            h.update(data: Data(line.utf8)); h.update(data: Data([0]))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// One-tap approval is offered only for a single call whose whole command fits the banner.
    nonisolated static func offersOneTapApprove(_ calls: [ToolCall]) -> Bool {
        guard calls.count == 1, let call = calls.first, call.tool == "run_command",
              let cmd = call.parameters["command"], cmd.count <= 200, call.parameters.count <= 2,
              !cmd.contains("\n") else { return false }
        return true
    }

    private override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        // "Approve" needs the user to authenticate (a banner tap must not run code unlocked), and exists only
        // for one short command shown in full. There is no "Always Approve" here: a lasting escalation
        // does not belong behind a banner button.
        let approveAction = UNNotificationAction(
            identifier: "APPROVE_ALL",
            title: "Approve",
            options: [.authenticationRequired, .foreground]
        )
        let cancelAction = UNNotificationAction(
            identifier: "CANCEL_ALL",
            title: "Cancel",
            options: [.destructive]  // red label, background
        )
        let category = UNNotificationCategory(
            identifier: Self.approvalCategoryID,
            actions: [approveAction, cancelAction],
            intentIdentifiers: [],
            options: []
        )
        let reviewCategory = UNNotificationCategory(
            identifier: Self.reviewCategoryID,
            actions: [cancelAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category, reviewCategory])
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
        content.categoryIdentifier = Self.offersOneTapApprove(toolCalls) ? Self.approvalCategoryID : Self.reviewCategoryID
        content.userInfo = ["fingerprint": Self.fingerprint(toolCalls)]

        if toolCalls.count == 1 {
            let call = toolCalls[0]
            var detail = call.tool
            if let path = call.parameters["path"] {
                let filename = URL(fileURLWithPath: path).lastPathComponent
                detail = "\(call.tool): \(filename)"
            } else if let cmd = call.parameters["command"] {
                detail = "\(call.tool): \(String(cmd.prefix(200)))"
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
        let category = response.notification.request.content.categoryIdentifier
        guard category == Self.approvalCategoryID || category == Self.reviewCategoryID else {
            completionHandler()
            return
        }
        let postedFingerprint = response.notification.request.content.userInfo["fingerprint"] as? String

        DispatchQueue.main.async {
            let pending = CodeSessionManager.shared.pendingToolCalls.filter { $0.status == .pending }
            let unchanged = postedFingerprint != nil && postedFingerprint == Self.fingerprint(pending)
            switch response.actionIdentifier {
            case "APPROVE_ALL" where category == Self.approvalCategoryID && unchanged:
                // The user authenticated and the pending set is exactly what the banner showed.
                CodeSessionManager.shared.approveAllPendingCalls(alwaysAllow: false)

            case "CANCEL_ALL":
                // Reject all pending calls and stop the agentic loop.
                CodeSessionManager.shared.rejectAllPendingCalls()

            default:
                // Default tap, a stale Approve, or an old "Always Approve" button: review in the app.
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: .openCodeSessionViewForApproval, object: nil)
            }
        }
        completionHandler()
    }
}

#endif
