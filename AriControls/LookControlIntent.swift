//
//  LookControlIntent.swift
//
//  Compiled into BOTH the app and the AriControls extension, on purpose. A control whose intent only exists
//  in the extension runs it there: the button vibrates and nothing else happens, because an intent that must
//  bring the app forward (`openAppWhenRun`) is performed by the app process, and the system can only do that
//  for an intent the app itself contains.
//
//  The file shares one line of behaviour with the app and nothing else: `LookLaunchBridge`, defined separately
//  by each target (the app asks its chat to open the camera; the extension never performs it).
//

import AppIntents

struct OpenLookIntent: AppIntent {
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let title: LocalizedStringResource = "Look at Something"
    static let description = IntentDescription("Opens Ari's camera so you can ask about whatever is in front of it.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        LookLaunchBridge.perform()
        return .result()
    }
}
