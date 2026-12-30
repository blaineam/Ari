//
//  PaywallContent.swift
//  Ari Helper
//
//  What Ari Helper's paywall shows. Buying stays in the app's own store.
//

import SwiftUI
import MillerSuite

extension SuiteShowcaseStyle {
    static let ariHelper = SuiteShowcaseStyle(
        light: SuiteTheme(background: ["#FFFFFF", "#FFF3EE"], surface: "#FFF1EB", surfaceStroke: "#ECD3D2", accent: ["#D93A00", "#E0203A"],
                                  textPrimary: "#24130F", textSecondary: "#75544B", titleDesign: .rounded),
        dark: SuiteTheme(background: ["#140A14", "#2A1020"], surface: "#331528", surfaceStroke: "#5A2A42", accent: ["#D93A00", "#E0203A"],
                                  textPrimary: "#FFFFFF", textSecondary: "#E6C6CF", titleDesign: .rounded))
}

extension SuiteShowcaseContent {
    /// - Parameters:
    ///   - thanks: takes the place of the "free for everyone" line, for example for someone who bought the app before it went free.
    ///   - freePick: only for an app that gives one pack away, and only until it is used.
    @MainActor static func ariHelper(thanks: String? = nil, freePick: FreePick? = nil) -> SuiteShowcaseContent {
        func picture(_ name: String, from: CGFloat = 520) -> AnyViewBox { AnyViewBox(PaywallPicture(narrow: "Paywall-\(name)", wide: "Paywall-\(name)-wide", from: from)) }
        return SuiteShowcaseContent(
            appName: "Ari Helper",
            headline: String(localized: "Every tool,\nswitched on"),
            subheadline: String(localized: "Films, music, code and any model you like, beside the private chat on your device."),
            hero: picture("hero"),
            sections: [
                .card(.init(title: String(localized: "Film Studio"),
                            detail: String(localized: "Plan, generate and cut your own short films."),
                            artHeight: 214, art: picture("film-studio"))),
                .pair(.init(title: String(localized: "Repaint a photo"), detail: String(localized: "Describe what should change."), artHeight: 168, art: picture("repaint-a-photo", from: 300)),
                      .init(title: String(localized: "Soundboard"), detail: String(localized: "Make music and arrange it."), artHeight: 168, art: picture("soundboard", from: 300))),
                .card(.init(title: String(localized: "Bring any model you like"),
                            detail: String(localized: "Cloud services, your own keys and your own servers."),
                            artHeight: 196, art: picture("bring-any-model-you-like"))),
                .pair(.init(title: String(localized: "Code Session"), detail: String(localized: "Let Ari read, edit and run code in your folders."), artHeight: 168, art: picture("code-session", from: 300)),
                      .init(title: String(localized: "Send it to another device"), detail: String(localized: "Start a prompt here and run it there."), artHeight: 168, art: picture("send-it-to-another-device", from: 300))),
                .card(.init(title: String(localized: "Keep every model"),
                            detail: String(localized: "Free keeps three installed. Unlock it and keep as many as fit."),
                            artHeight: 176, art: picture("keep-every-model"))),
            ],
            featured: ["com.blaineam.Ari.pro.monthly", "com.blaineam.Ari.pro.yearly", "com.blaineam.Ari.lifetime"],
            preselected: "com.blaineam.Ari.pro.yearly",
            bundlesTitle: String(localized: "Or unlock every app I make"),
            bundles: [
                .init(tier: .suite, title: String(localized: "Miller Suite"), detail: String(localized: "Ari Helper and every utility."),
                      art: AnyViewBox(PaywallBundles.wall(.suite, own: "com.blaineam.Ari", colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.059, green: 0.639, blue: 0.780)]))),
                .init(tier: .ultimate, title: String(localized: "Ultimate"), detail: String(localized: "Every app and every game."),
                      art: AnyViewBox(PaywallBundles.wall(.ultimate, own: "com.blaineam.Ari", colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.627, green: 0.169, blue: 0.878)]))),
            ],
            freeNote: thanks ?? String(localized: "Free for everyone: private chat on your own device, with up to three models."),
            freePick: freePick,
            termsURL: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!,
            privacyURL: URL(string: "https://wemiller.com/privacy/")!)
    }
}
