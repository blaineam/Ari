//
//  RemoteDispatchCommand.swift
//  Ari
//
//  Legacy command model for backward compatibility
//

import Foundation

struct RemoteDispatchCommand: Codable, Identifiable {
    var id: UUID = UUID()
    var prompt: String
    var targetDeviceID: String?
    var status: String = "pending"
    var createdAt: Date = Date()

    /// Convert to QueuedPrompt
    func toQueuedPrompt(conversationID: UUID? = nil) -> QueuedPrompt {
        var qp = QueuedPrompt(prompt: prompt)
        qp.targetDeviceID = targetDeviceID
        qp.conversationID = conversationID
        qp.createdAt = createdAt
        return qp
    }
}
