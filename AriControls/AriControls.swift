//
//  AriControls.swift
//  AriControls
//
//  One button, on the Lock Screen.
//
//  The camera is the fastest thing in Ari to use and was the slowest to reach:
//  unlock, find the app, open a menu. A control puts it one press away from a
//  locked screen, which is where you are standing when there is something in
//  front of you worth asking about.
//
//  It talks to the app through a URL and nothing else. A control that shared
//  code with the app would drag the app's world into an extension that has no
//  business holding any of it — models, keychain, conversation store — to
//  deliver a single instruction: open the camera.
//

import AppIntents
import SwiftUI
import WidgetKit

@main
struct AriControls: WidgetBundle {
    var body: some Widget {
        LookAtSomethingControl()
    }
}

struct LookAtSomethingControl: ControlWidget {

    static let kind = "com.blaineam.Ari.LookAtSomething"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenLookIntent()) {
                Label("Look at Something", systemImage: "camera.viewfinder")
            }
        }
        .displayName("Look at Something")
        .description("Opens Ari's camera so you can ask about whatever is in front of it.")
    }
}

/// The extension never performs the intent (the app does, once `openAppWhenRun` has brought it forward), so
/// its half of the bridge is empty.
enum LookLaunchBridge {
    @MainActor static func perform() {}
}
