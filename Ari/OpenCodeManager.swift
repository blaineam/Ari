//
//  OpenCodeManager.swift
//  Ari
//
//  Legacy wrapper — delegates to CodeSessionManager for in-app code editing (macOS only)
//

import Foundation
#if os(macOS)
import AppKit
#endif

#if os(macOS)
@MainActor
class OpenCodeManager: ObservableObject {
    static let shared = OpenCodeManager()

    private init() {}

    /// Entry point from legacy menus — opens Code Session workspace picker for current conversation
    func selectWorkspaceAndStart() {
        let chatModel = ChatModel.shared
        guard let convID = chatModel.current?.id else { return }
        CodeSessionManager.shared.selectWorkspace(for: convID, chatModel: chatModel)
    }

    /// Whether a code session is currently active
    var isActive: Bool {
        CodeSessionManager.shared.isActive
    }
}
#endif
