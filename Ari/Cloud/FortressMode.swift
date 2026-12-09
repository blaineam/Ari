//
//  FortressMode.swift
//  Ari
//
//  Fortress Mode prevents the app from communicating with third-party cloud AI providers.
//  When enabled, only privacy-preserving providers are allowed:
//  - Local (on-device MLX models)
//  - Apple Intelligence (on-device system foundation model)
//  - Ollama (self-hosted)
//  - A custom OpenAI-compatible endpoint, but ONLY while it points at the
//    user's own network (LM Studio / vLLM / llama.cpp on loopback, the LAN,
//    or a tailnet). The same provider aimed at a public host is a third party
//    and stays blocked.
//  - Draw Things (self-hosted)
//  - AWS Bedrock (user's own AWS account, including GovCloud)
//
//  A system administrator can lock Fortress Mode via MDM configuration profile
//  to prevent users from disabling it, ensuring strict data compliance.
//

import Foundation
import SwiftUI

// MARK: - Fortress Mode Manager

final class FortressMode: ObservableObject {
    static let shared = FortressMode()

    /// UserDefaults key for user-toggled fortress mode
    private static let userEnabledKey = "FortressMode_Enabled"

    /// MDM/admin configuration key (set via managed app configuration or config profile).
    /// When this is true, fortress mode cannot be disabled by the user.
    private static let adminLockedKey = "FortressMode_AdminLocked"

    /// Whether fortress mode restricts to GovCloud-only Bedrock (no commercial regions)
    private static let govCloudOnlyKey = "FortressMode_GovCloudOnly"

    private init() {}

    /// Whether fortress mode is currently active (either user-enabled or admin-locked)
    var isEnabled: Bool {
        return isAdminLocked || UserDefaults.standard.bool(forKey: FortressMode.userEnabledKey)
    }

    /// Whether an admin has locked fortress mode (cannot be disabled by user)
    var isAdminLocked: Bool {
        // Check managed app configuration (MDM) first
        if let managed = UserDefaults.standard.dictionary(forKey: "com.apple.configuration.managed"),
           let locked = managed["FortressMode_AdminLocked"] as? Bool {
            return locked
        }
        // Fall back to standard UserDefaults (can be set via defaults write for testing)
        return UserDefaults.standard.bool(forKey: FortressMode.adminLockedKey)
    }

    /// Whether fortress mode restricts Bedrock to GovCloud regions only
    var isGovCloudOnly: Bool {
        if let managed = UserDefaults.standard.dictionary(forKey: "com.apple.configuration.managed"),
           let govOnly = managed["FortressMode_GovCloudOnly"] as? Bool {
            return govOnly
        }
        return UserDefaults.standard.bool(forKey: FortressMode.govCloudOnlyKey)
    }

    /// Toggle fortress mode (only works if not admin-locked)
    func setEnabled(_ enabled: Bool) {
        guard !isAdminLocked else {
            print("[FortressMode] Cannot change - admin locked")
            return
        }
        objectWillChange.send()
        UserDefaults.standard.set(enabled, forKey: FortressMode.userEnabledKey)

        // Spotlight interplay (documented decision): Fortress Mode is Ari's
        // maximal-privacy / MDM-enforceable compliance stance, so while it is
        // active ALL conversation Spotlight indexing is suspended and existing
        // items are PURGED — the OS-wide Spotlight index lives outside the
        // app's control, which is inconsistent with a strict-compliance
        // posture. Disabling Fortress Mode rebuilds the index from current
        // non-private conversations. The admin-locked (MDM) case is handled
        // every launch by ConversationSpotlightIndexer.performLaunchMaintenance.
        Task { @MainActor in
            ConversationSpotlightIndexer.shared.fortressModeDidChange(enabled: enabled)
        }
    }

    /// Toggle GovCloud-only restriction (only works if not admin-locked)
    func setGovCloudOnly(_ govCloudOnly: Bool) {
        guard !isAdminLocked else {
            print("[FortressMode] Cannot change GovCloud setting - admin locked")
            return
        }
        objectWillChange.send()
        UserDefaults.standard.set(govCloudOnly, forKey: FortressMode.govCloudOnlyKey)
    }

    /// Check if a provider is allowed under current fortress mode settings
    func isProviderAllowed(_ provider: ModelProvider) -> Bool {
        guard isEnabled else { return true }
        // Ollama counts as private only while its base URL really is: the URL is a plain
        // preference (settings import, MDM, a Shortcut) and may name a public host.
        if provider == .ollama {
            let raw = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
            guard let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host else { return false }
            return EndpointValidator.isLocalOrPrivateHost(host)
        }
        return provider.isPrivateProvider
    }

    /// Check if a Bedrock region is allowed under current settings
    func isRegionAllowed(_ region: AWSBedrockRegion) -> Bool {
        guard isEnabled && isGovCloudOnly else { return true }
        return region.isGovCloud
    }

    /// Plain-English list of what survives Fortress Mode, including the reason
    /// a custom endpoint may or may not be on it right now.
    static var allowedSummary: String {
        var allowed = "Only local models, Apple Intelligence, Ollama, Draw Things, and AWS Bedrock are allowed"
        if CustomEndpointSettings.isConfigured {
            allowed += CustomEndpointSettings.isPrivateEndpoint
                ? ", plus your OpenAI-compatible endpoint (it is on your own network)"
                : ". Your OpenAI-compatible endpoint is blocked too, because \(CustomEndpointSettings.displayLabel) is not on your own network"
        }
        return allowed + "."
    }

    /// Get a user-facing message explaining why a provider is blocked
    func blockedMessage(for provider: ModelProvider) -> String {
        if isAdminLocked {
            return "**Fortress Mode is active (admin-enforced).**\n\n\(provider.rawValue) is blocked because it sends data to third-party cloud services. \(Self.allowedSummary)\n\nContact your system administrator to change this setting."
        }
        return "**Fortress Mode is active.**\n\n\(provider.rawValue) is blocked because it sends data to third-party cloud services. \(Self.allowedSummary)\n\nYou can disable Fortress Mode in Settings → Privacy & Security."
    }

    /// Get the list of allowed providers in fortress mode.
    /// Computed rather than constant: the custom OpenAI-compatible provider
    /// earns its place only while its configured URL is local.
    static var allowedProviders: [ModelProvider] {
        ModelProvider.allCases.filter { $0.isPrivateProvider }
    }

    /// Filters available Bedrock regions based on fortress mode settings
    func allowedBedrockRegions() -> [AWSBedrockRegion] {
        if isEnabled && isGovCloudOnly {
            return AWSBedrockRegion.allCases.filter { $0.isGovCloud }
        }
        return AWSBedrockRegion.allCases
    }
}
