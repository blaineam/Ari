//
//  RemoteDispatchCommand.swift
//  Ari
//
//  Command structure for remote dispatch
//

import Foundation

enum CommandStatus: String, Codable {
    case pending
    case processing
    case completed
    case failed
    case cancelled
}

enum CommandType: String, Codable {
    case singlePrompt
    case templateExecution
    case repeatExecution
}

struct RemoteDispatchCommand: Identifiable, Codable {
    var id: UUID
    var senderDeviceID: String
    var senderDeviceName: String
    var targetDeviceID: String
    var createdAt: Date
    var status: CommandStatus

    // Command configuration
    var commandType: CommandType
    var prompt: String?
    var templatePrompts: [String]?
    var repeatCount: Int?

    // Model selection
    var targetProvider: String
    var targetModel: String

    // Progress tracking
    var startedAt: Date?
    var completedAt: Date?
    var currentProgress: Int?
    var totalProgress: Int?
    var errorMessage: String?

    init(
        id: UUID = UUID(),
        senderDeviceID: String = DeviceIdentification.currentDeviceID,
        senderDeviceName: String = DeviceIdentification.currentDeviceName,
        targetDeviceID: String,
        createdAt: Date = Date(),
        status: CommandStatus = .pending,
        commandType: CommandType,
        prompt: String? = nil,
        templatePrompts: [String]? = nil,
        repeatCount: Int? = nil,
        targetProvider: String,
        targetModel: String
    ) {
        self.id = id
        self.senderDeviceID = senderDeviceID
        self.senderDeviceName = senderDeviceName
        self.targetDeviceID = targetDeviceID
        self.createdAt = createdAt
        self.status = status
        self.commandType = commandType
        self.prompt = prompt
        self.templatePrompts = templatePrompts
        self.repeatCount = repeatCount
        self.targetProvider = targetProvider
        self.targetModel = targetModel
    }
}
