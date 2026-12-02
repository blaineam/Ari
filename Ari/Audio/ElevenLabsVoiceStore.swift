//
//  ElevenLabsVoiceStore.swift
//  Ari
//
//  Spoken replies in an ElevenLabs voice, with the person's own API key.
//
//  This is the one voice in Ari that leaves the device, so every request goes
//  through `render`, which refuses unless the person switched it on (after
//  being told what is sent), saved a key, picked a voice and is not in
//  Fortress Mode. Private conversations never reach it: SpeechManager keeps
//  those on the device.
//

import Combine
import ElevenLabsVoice
import Foundation

/// What SpeechManager needs from a cloud voice. Tests supply their own.
@MainActor
protocol CloudVoiceRendering: AnyObject {
    var isReadyForReplies: Bool { get }
    /// The spoken text as an MP3 file's bytes.
    func render(_ text: String, rate: Double) async throws -> Data
}

@MainActor
final class ElevenLabsVoiceStore: ObservableObject, CloudVoiceRendering {

    static let shared = ElevenLabsVoiceStore()

    nonisolated static let keychainKey = "elevenlabs_api_key"
    nonisolated static let enabledKey = "Speech_ElevenLabsReplies"
    nonisolated static let voiceIDKey = "Speech_ElevenLabsVoiceID"
    nonisolated static let voiceNameKey = "Speech_ElevenLabsVoiceName"
    nonisolated static let modelKey = "Speech_ElevenLabsModel"

    struct Environment {
        var defaults: UserDefaults
        var readKey: () -> String?
        var writeKey: (String) -> Bool
        var deleteKey: () -> Void
        var isFortressEnabled: () -> Bool
        var makeClient: (String) -> ElevenLabsClient

        static var live: Environment {
            Environment(
                defaults: .standard,
                readKey: { KeychainManager.shared.getString(forKey: ElevenLabsVoiceStore.keychainKey) },
                writeKey: { KeychainManager.shared.setString($0, forKey: ElevenLabsVoiceStore.keychainKey) },
                deleteKey: { _ = KeychainManager.shared.delete(forKey: ElevenLabsVoiceStore.keychainKey) },
                isFortressEnabled: { FortressMode.shared.isEnabled },
                makeClient: { ElevenLabsClient(apiKey: $0) }
            )
        }
    }

    enum Unavailable: Error, Equatable {
        case fortressMode
        case notSetUp
    }

    @Published private(set) var voices: [ElevenLabsVoice] = []
    @Published private(set) var isLoadingVoices = false
    /// The last thing that went wrong, in words for the settings screen.
    @Published var problem: String?

    private let environment: Environment
    /// Every keychain read is a round trip to another process, and replies ask
    /// once a sentence. Only a found key is remembered, so one that arrives
    /// through iCloud Keychain later is still picked up.
    private var cachedKey: String?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    // MARK: Settings

    private var apiKey: String? {
        if let cachedKey { return cachedKey }
        let stored = environment.readKey()
        if let stored, !stored.isEmpty { cachedKey = stored }
        return cachedKey
    }

    var hasKey: Bool { apiKey != nil }

    /// For Soundboard's music, which goes through the same key.
    var currentKey: String? { apiKey }

    /// On means the person agreed, on this device, to what it sends.
    var repliesEnabled: Bool {
        get { environment.defaults.bool(forKey: Self.enabledKey) }
        set {
            objectWillChange.send()
            environment.defaults.set(newValue, forKey: Self.enabledKey)
        }
    }

    var selectedVoiceID: String {
        environment.defaults.string(forKey: Self.voiceIDKey) ?? ""
    }

    var selectedVoiceName: String? {
        environment.defaults.string(forKey: Self.voiceNameKey)
    }

    func select(_ voice: ElevenLabsVoice) {
        objectWillChange.send()
        environment.defaults.set(voice.id, forKey: Self.voiceIDKey)
        environment.defaults.set(voice.name, forKey: Self.voiceNameKey)
    }

    var model: ElevenLabsModel {
        get { environment.defaults.string(forKey: Self.modelKey).flatMap(ElevenLabsModel.init) ?? .flash }
        set {
            objectWillChange.send()
            environment.defaults.set(newValue.rawValue, forKey: Self.modelKey)
        }
    }

    var isBlockedByFortressMode: Bool { environment.isFortressEnabled() }

    @discardableResult
    func saveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard environment.writeKey(trimmed) else {
            problem = String(localized: "The API key could not be saved to the Keychain.")
            return false
        }
        objectWillChange.send()
        cachedKey = trimmed
        voices = []
        problem = nil
        return true
    }

    /// Removing the key also withdraws the permission: a new key asks again.
    func removeKey() {
        environment.deleteKey()
        cachedKey = nil
        voices = []
        problem = nil
        repliesEnabled = false
        environment.defaults.removeObject(forKey: Self.voiceIDKey)
        environment.defaults.removeObject(forKey: Self.voiceNameKey)
    }

    func loadVoices() async {
        guard !isLoadingVoices, !isBlockedByFortressMode, let key = apiKey else { return }
        isLoadingVoices = true
        defer { isLoadingVoices = false }
        do {
            let loaded = try await environment.makeClient(key).voices()
            // The key may have been removed or replaced while this was away.
            guard cachedKey == key else { return }
            voices = loaded.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if !voices.contains(where: { $0.id == selectedVoiceID }), let first = voices.first {
                select(first)
            }
            problem = nil
        } catch {
            problem = Self.message(for: error)
        }
    }

    // MARK: Speaking

    var isReadyForReplies: Bool {
        // Cheapest first, so the keychain is only read once this is switched on.
        repliesEnabled && !isBlockedByFortressMode && !selectedVoiceID.isEmpty && hasKey
    }

    func render(_ text: String, rate: Double) async throws -> Data {
        guard !isBlockedByFortressMode else { throw Unavailable.fortressMode }
        guard repliesEnabled else { throw Unavailable.notSetUp }
        do {
            let audio = try await synthesize(text, voiceID: selectedVoiceID, rate: rate)
            problem = nil
            return audio
        } catch {
            if !(error is CancellationError) { problem = Self.message(for: error) }
            throw error
        }
    }

    /// A sample sentence in one voice. It sends only that sentence, so it works
    /// before replies are switched on.
    func preview(_ text: String, voiceID: String, rate: Double) async throws -> Data {
        guard !isBlockedByFortressMode else { throw Unavailable.fortressMode }
        do {
            return try await synthesize(text, voiceID: voiceID, rate: rate)
        } catch {
            if !(error is CancellationError) { problem = Self.message(for: error) }
            throw error
        }
    }

    private func synthesize(_ text: String, voiceID: String, rate: Double) async throws -> Data {
        guard let key = apiKey, !voiceID.isEmpty else { throw Unavailable.notSetUp }
        // Ari's speed slider treats 0.5 as normal.
        return try await environment.makeClient(key).speech(
            ElevenLabsSpeechRequest(text: text, voiceID: voiceID, model: model, speed: rate / 0.5)
        )
    }

    // MARK: Words

    static func message(for error: Error) -> String {
        if let unavailable = error as? Unavailable {
            switch unavailable {
            case .fortressMode:
                return String(localized: "Fortress Mode is on, so ElevenLabs voices are off.")
            case .notSetUp:
                return String(localized: "Save an API key and choose a voice first.")
            }
        }
        guard let error = error as? ElevenLabsError else { return error.localizedDescription }
        switch error {
        case .missingKey, .invalidKey:
            return String(localized: "ElevenLabs did not accept this API key.")
        case .forbidden:
            return String(localized: "This API key does not have permission for that. It needs access to Text to Speech and to read Voices.")
        case .quotaExceeded:
            return String(localized: "Your ElevenLabs credits, or this key's credit limit, have run out.")
        case .rateLimited:
            return String(localized: "ElevenLabs is receiving too many requests. Try again shortly.")
        case .voiceNotFound:
            return String(localized: "That ElevenLabs voice is no longer available. Choose another.")
        case .textTooLong:
            return String(localized: "That passage is too long for this ElevenLabs model.")
        case .emptyText:
            return String(localized: "There was nothing to read.")
        case .invalidResponse:
            return String(localized: "ElevenLabs sent a response Ari could not read.")
        case .network(let detail):
            return String(localized: "Could not reach ElevenLabs: \(detail)")
        case .server(let status, _):
            return String(localized: "ElevenLabs returned an error (\(status)).")
        }
    }
}
