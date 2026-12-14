//
//  AriPaywall.swift
//  Ari
//
//  Ari's face of the Miller Suite: the themed paywall, the lock chip and lock
//  panel shown at gated entry points, the Settings page, and the view modifiers
//  that gate a surface. Prices never appear here; StoreKit supplies them.
//

import SwiftUI
import MillerSuite

// MARK: - Theme and content

enum AriPaywall {
    /// Derived from Ari's look: the red-orange AccentColor (#FF6300, hue 23 degrees), warm near-black
    /// surfaces and glass. Every colour sits outside hue 32-68 (no yellow, gold or amber).
    static let theme = SuiteTheme(
        background: ["#150A08", "#2B1310"],
        surface: "#32191A",
        surfaceStroke: "#552B2A",
        accent: ["#FF6300", "#FF3B30"],
        textPrimary: "#FFF4F1",
        textSecondary: "#D9B8B0",
        onAccent: "#1A0A06",
        cornerRadius: 20,
        surfaceStyle: .glass,
        motion: .full,
        haptics: true,
        titleDesign: .rounded,
        bodyDesign: .standard)

    @MainActor
    static var content: SuitePaywallContent {
        SuitePaywallContent(
            appName: "Ari",
            headline: String(localized: "Ari, with every tool switched on"),
            covers: String(localized: "Included in Ultimate and Miller Suite"),
            features: [
                .init(title: String(localized: "MCP servers"),
                      detail: String(localized: "Connect your own tools and apps to Ari through the Model Context Protocol."),
                      symbol: AriFeature.mcpClient.symbol),
                .init(title: String(localized: "Remote Dispatch"),
                      detail: String(localized: "Send a prompt to your other devices and watch it run there."),
                      symbol: AriFeature.remoteDispatch.symbol),
                .init(title: String(localized: "Film Studio and Soundboard"),
                      detail: String(localized: "Plan, generate and cut short films, and make and arrange music."),
                      symbol: AriFeature.filmStudio.symbol),
                .init(title: String(localized: "Code Session"),
                      detail: String(localized: "Let Ari read, edit and run code in your project folders."),
                      symbol: AriFeature.codeSession.symbol),
                .init(title: String(localized: "Self-hosted pictures"),
                      detail: String(localized: "Use your own Draw Things, ComfyUI or LocalAI servers."),
                      symbol: AriFeature.selfHostedMedia.symbol),
                .init(title: String(localized: "Generative infill"),
                      detail: String(localized: "Repaint part of a photo in Photo Studio from a description."),
                      symbol: AriFeature.photoInfill.symbol),
            ],
            hero: AnyViewBox(AriPaywallHero()),
            termsURL: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"),
            privacyURL: AriSuiteConfig.privacyURL)
    }
}

/// Ari's own artwork: the mark on a warm glass disc with the paid tools orbiting it.
struct AriPaywallHero: View {
    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            ZStack {
                RadialGradient(colors: [Color(red: 1, green: 0.388, blue: 0).opacity(0.55), Color(red: 0.2, green: 0.05, blue: 0.04).opacity(0)],
                               center: .center, startRadius: 4, endRadius: size * 0.75)
                Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1).frame(width: size * 0.86, height: size * 0.86)
                let symbols = AriFeature.allCases.map(\.symbol)
                ForEach(Array(symbols.enumerated()), id: \.offset) { index, symbol in
                    let angle = Double(index) / Double(symbols.count) * 2 * .pi - .pi / 2
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.09, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: size * 0.17, height: size * 0.17)
                        .background(Circle().fill(.white.opacity(0.12)))
                        .offset(x: cos(angle) * size * 0.43, y: sin(angle) * size * 0.43)
                }
                Image("Ari-logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.42, height: size * 0.42)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.1, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Paywall sheet

/// The themed paywall as a sheet. Purchases refresh the entitlement and close it.
@MainActor
struct AriPaywallSheet: View {
    @State private var model = SuitePaywallModel(bundleID: AriSuiteConfig.bundleID, family: .utility,
                                                 lifetimeProductID: AriSuiteConfig.lifetimeProductID)
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SuitePaywallView(model: model, content: AriPaywall.content, theme: AriPaywall.theme)
            .task {
                model.onPurchased = {
                    await AriSuite.shared.refresh()
                    if AriSuite.shared.isPro { dismiss() }
                }
            }
            #if os(macOS)
            .frame(minWidth: 560, idealWidth: 640, minHeight: 640, idealHeight: 760)
            #endif
    }
}

// MARK: - Lock chip and panel

/// The small "Miller Suite" lock chip shown where a locked feature would be.
@MainActor
struct AriLockChip: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
            Text(String(localized: "Miller Suite"))
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
        .foregroundStyle(Color.accentColor)
        .accessibilityElement(children: .combine)
    }
}

/// What a locked surface shows in place of the feature.
@MainActor
struct AriLockedPanel: View {
    let feature: AriFeature
    var fillsSpace = false
    @State private var showingPaywall = false

    var body: some View {
        VStack(spacing: 10) {
            AriLockChip()
            Image(systemName: feature.symbol)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(String(localized: "\(feature.title) is included with Miller Suite"))
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(String(localized: "Subscribe once for every Miller app, or unlock Ari on its own with a one-time purchase."))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "See options")) { showingPaywall = true }
                .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: fillsSpace ? .infinity : nil)
        .sheet(isPresented: $showingPaywall) { AriPaywallSheet() }
    }
}

// MARK: - Modifiers

@MainActor
private struct AriProGate: ViewModifier {
    let feature: AriFeature
    let fillsSpace: Bool
    @ObservedObject private var suite = AriSuite.shared

    func body(content: Content) -> some View {
        if suite.isPro {
            content
        } else {
            AriLockedPanel(feature: feature, fillsSpace: fillsSpace)
        }
    }
}

@MainActor
private struct AriPaywallHost: ViewModifier {
    @ObservedObject private var suite = AriSuite.shared

    func body(content: Content) -> some View {
        content.sheet(item: $suite.paywallRequestedFor) { _ in AriPaywallSheet() }
    }
}

extension View {
    /// Replaces this surface with the lock panel until the person is entitled. Existing buyers see no change.
    func requiresAriPro(_ feature: AriFeature, fillsSpace: Bool = false) -> some View {
        modifier(AriProGate(feature: feature, fillsSpace: fillsSpace))
    }

    /// Presents the paywall when `AriSuite.shared.require(_:)` fails. Apply once near the root of a screen.
    func ariSuitePaywallHost() -> some View {
        modifier(AriPaywallHost())
    }
}

extension AriSuite {
    /// A menu or button label that swaps its icon for a lock while the feature is locked (never hides it).
    func gatedLabel(_ title: LocalizedStringKey, _ systemImage: String) -> some View {
        Label(title, systemImage: isPro ? systemImage : "lock.fill")
    }
}

// MARK: - Settings page

/// Settings, "Miller Suite": the status when entitled, otherwise what it unlocks and how to get it.
@MainActor
struct AriSuiteSettingsPage: View {
    @ObservedObject private var suite = AriSuite.shared
    @State private var showingPaywall = false
    private let content = AriPaywall.content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if suite.isPro {
                Label(String(localized: "You have Ari Pro"), systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(Color.accentColor)
                Text(String(localized: "Every Ari feature is unlocked on this device."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Link(destination: AriSuiteConfig.manageSubscriptionsURL) {
                    Label(String(localized: "Manage subscription"), systemImage: "creditcard")
                }
            } else {
                AriPaywallHero().frame(height: 150)
                Text(content.headline).font(.headline)
                Text(content.covers).font(.subheadline).foregroundStyle(.secondary)
                ForEach(content.features) { feature in
                    Label(feature.title, systemImage: feature.symbol).font(.subheadline)
                }
                Button(String(localized: "See options")) { showingPaywall = true }
                    .buttonStyle(.borderedProminent)
            }
            Text(SuiteCopy.supportNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(SuiteCopy.accessibilityID)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showingPaywall) { AriPaywallSheet() }
        .task { await suite.refresh() }
    }
}
