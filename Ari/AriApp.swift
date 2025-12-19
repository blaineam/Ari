//
//  AriApp.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI
import StoreKit

@main
struct AriApp: App {
    init() {
        // Track app launch for rating prompt
        AppStoreRatingManager.shared.incrementLaunchCount()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
