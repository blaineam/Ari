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

/// What the button runs. A control handed a bare `OpenURLIntent` does nothing from the Lock Screen on a
/// custom scheme: the system has no intent of Ari's to launch the app for. Wrapping it in an intent that
/// asks for the app to come forward (`openAppWhenRun`) and then returns the URL to open gives it one.
/// Still no code shared with the app: the URL is the whole message.
struct OpenLookIntent: AppIntent {
    static let title: LocalizedStringResource = "Look at Something"
    static let description = IntentDescription("Opens Ari's camera so you can ask about whatever is in front of it.")
    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "ari://look")!))
    }
}
