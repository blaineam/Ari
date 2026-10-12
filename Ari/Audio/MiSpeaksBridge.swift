//
//  MiSpeaksBridge.swift
//  Ari
//
//  Borrowing Mi Speaks' voices.
//
//  Ari narrates with `AVSpeechSynthesizer`, which is free, offline and instantly
//  recognisable as a computer reading aloud. Mi Speaks already carries a neural
//  engine — Kokoro, with its own phoneme supplement and render-ahead buffer —
//  and someone who has paid for that should not have to listen to the system
//  voice reading their film because the words happen to be in a different app.
//
//  So this is a borrowing, not a copy. Ari ships no weights, no licence and no
//  second copy of a G2P pipeline; it asks the app that already has them, and
//  falls back to the system voice the moment any part of that is unavailable.
//  The fallback is the normal case, not the error case: most people will not
//  have Mi Speaks, and nothing here should make their narration worse.
//

import Foundation
import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class MiSpeaksBridge: ObservableObject {

    static let shared = MiSpeaksBridge()
    private convenience init() { self.init(environment: .live) }

    /// Everything the bridge asks of the device. Production uses `.live`; a
    /// test supplies a temp container and a fake "Mi Speaks" so the handoff
    /// can be driven end to end without the other app.
    struct Environment {
        var isInstalled: @MainActor () -> Bool
        var sharedContainer: @MainActor () -> URL?
        var defaults: @MainActor () -> UserDefaults?
        /// Wakes the other app with the given URL.
        var open: @MainActor (URL) -> Void

        @MainActor static var live: Environment {
            Environment(
                isInstalled: { MiSpeaksBridge.isInstalled },
                sharedContainer: { MiSpeaksBridge.sharedContainer },
                defaults: { MiSpeaksBridge.defaults },
                open: { MiSpeaksBridge.openLive($0) }
            )
        }
    }

    private let environment: Environment

    init(environment: Environment) {
        self.environment = environment
        refresh()
    }

    /// The group Mi Speaks keeps its entitlement and its shared files in.
    static let appGroup = "group.com.blaineam.Mi-Speaks"
    static let urlScheme = "mispeaks"

    /// Why Mi Speaks narration is or isn't available, in terms someone can act
    /// on. Every case that isn't `.ready` falls back to the system voice.
    enum Availability: Equatable {
        case ready
        /// Mi Speaks isn't on this device.
        case notInstalled
        /// Installed, but Ari can't see into the shared container — the App
        /// Group is not enabled on this build.
        case noSharedContainer
        /// Installed and reachable, but the neural voices are a paid feature and
        /// this copy isn't subscribed.
        case notSubscribed

        var explanation: String {
            switch self {
            case .ready:
                return "Mi Speaks will read the narration in its neural voices."
            case .notInstalled:
                return "Mi Speaks isn't installed. Ari will use a system voice."
            case .noSharedContainer:
                return "Mi Speaks is installed, but this build of Ari can't reach its shared container, so the two can't pass audio between them. Ari will use a system voice."
            case .notSubscribed:
                return "Mi Speaks is installed but its neural voices need a subscription. Ari will use a system voice."
            }
        }

        var isReady: Bool { self == .ready }
    }

    @Published private(set) var availability: Availability = .notInstalled
    @Published private(set) var voices: [Voice] = []

    /// One of Mi Speaks' voices, as it advertises itself.
    struct Voice: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let name: String
        var language: String?
    }

    // MARK: Looking

    func refresh() {
        guard environment.isInstalled() else {
            availability = .notInstalled
            voices = []
            return
        }
        guard let container = environment.sharedContainer() else {
            availability = .noSharedContainer
            voices = []
            return
        }
        guard environment.defaults()?.bool(forKey: "hasPremium") == true else {
            availability = .notSubscribed
            voices = []
            return
        }
        availability = .ready
        voices = Self.publishedVoices(in: container)
    }

    static var isInstalled: Bool {
        guard let url = URL(string: "\(urlScheme)://") else { return false }
        #if os(macOS)
        return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        #else
        return UIApplication.shared.canOpenURL(url)
        #endif
    }

    /// Nil unless this build of Ari carries the App Group entitlement.
    ///
    /// Checked at runtime rather than assumed: adding the group to the
    /// entitlements file requires it to exist on the App ID first, so a build
    /// without it must degrade rather than crash or lie.
    static var sharedContainer: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    /// The voice list Mi Speaks writes into the shared container.
    static func publishedVoices(in container: URL) -> [Voice] {
        let url = container.appendingPathComponent("Ari/voices.json")
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Voice].self, from: data) else { return [] }
        return list
    }

    // MARK: Asking

    /// A request left for Mi Speaks, and the answer it leaves back.
    struct Job: Codable {
        var id: String
        var text: String
        var voiceID: String?
        var rate: Double
        /// Written by Mi Speaks: the finished audio, relative to the shared
        /// container.
        var resultFilename: String?
        var failure: String?
    }

    /// Speaks a line in a Mi Speaks voice, returning where the audio landed.
    ///
    /// The handoff is a file in the shared container plus a URL to wake the
    /// other app, because there is no way for one sandboxed app to call into
    /// another's engine directly. Ari waits for the answer rather than blocking
    /// the interface, and gives up rather than hanging if Mi Speaks never gets
    /// to it — a narration that is late is a narration that failed.
    func speak(
        _ line: String,
        voiceID: String?,
        rate: Double,
        timeout: TimeInterval = 90
    ) async throws -> URL {
        guard availability.isReady, let container = environment.sharedContainer() else {
            throw Failure.unavailable(availability)
        }

        let inbox = container.appendingPathComponent("Ari/jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

        let job = Job(id: UUID().uuidString, text: line, voiceID: voiceID, rate: rate)
        let request = inbox.appendingPathComponent("\(job.id).json")
        try JSONEncoder().encode(job).write(to: request, options: .atomic)

        environment.open(URL(string: "\(Self.urlScheme)://render?job=\(job.id)")!)

        let answer = inbox.appendingPathComponent("\(job.id).done.json")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: answer),
               let finished = try? JSONDecoder().decode(Job.self, from: data) {
                try? FileManager.default.removeItem(at: request)
                try? FileManager.default.removeItem(at: answer)
                if let failure = finished.failure {
                    throw Failure.refused(failure)
                }
                guard let name = finished.resultFilename else {
                    throw Failure.refused("Mi Speaks returned no audio.")
                }
                return container.appendingPathComponent(name)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        try? FileManager.default.removeItem(at: request)
        throw Failure.timedOut
    }

    fileprivate static func openLive(_ url: URL) {
        #if os(macOS)
        // Opened without activating: waking Mi Speaks in front of the studio
        // every time a line is narrated would make a six-shot film a six-app
        // switch.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.open(url, configuration: configuration, completionHandler: nil)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    enum Failure: LocalizedError {
        case unavailable(Availability)
        case refused(String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return why.explanation
            case .refused(let why): return why
            case .timedOut: return "Mi Speaks didn't answer in time."
            }
        }
    }
}
