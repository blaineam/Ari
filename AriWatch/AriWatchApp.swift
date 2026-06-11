//
//  AriWatchApp.swift
//  AriWatch
//
//  Apple Watch remote for Ari. The watch runs NO model — every question
//  is relayed to the paired iPhone over WCSession and answered by
//  whichever model is selected in the iOS app.
//

import SwiftUI

@main
struct AriWatchApp: App {
    @StateObject private var client = WatchSessionClient()

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                WatchChatView()
            }
            .environmentObject(client)
        }
    }
}
