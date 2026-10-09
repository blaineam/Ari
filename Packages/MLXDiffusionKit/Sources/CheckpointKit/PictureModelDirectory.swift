//
//  PictureModelDirectory.swift
//  CheckpointKit
//
//  The curated list of picture models Ari offers to download: Apple's Core ML
//  conversions and official single-file checkpoints, each with a licence that
//  allows redistribution and use. It ships in the app as JSON
//  (Resources/picture-model-directory.json) so it can later be refreshed from
//  a URL without a code change; descriptions carry their own translations.
//

import Foundation

public struct PictureModelDirectory: Decodable, Sendable, Equatable {

    public enum Kind: String, Decodable, Sendable {
        /// A folder of compiled Core ML resources.
        case coreML
        /// A single-file `.safetensors` checkpoint, run with MLX.
        case checkpoint
    }

    public enum Platform: String, Decodable, Sendable {
        case ios
        case macos
    }

    public struct Entry: Decodable, Identifiable, Sendable, Equatable {
        public var id: String
        public var kind: Kind
        public var name: String
        /// Description by language code ("en", "de", "pt-BR", …).
        public var summary: [String: String]
        public var family: CheckpointFamily
        public var repository: String
        public var resourcePath: String?
        public var resources: [String]?
        public var file: String?
        public var prefersNeuralEngine: Bool?
        public var bytes: Int64
        public var minimumMemoryGB: Double
        public var platforms: [Platform]
        public var nativeSize: Int
        public var licence: String
        /// A short machine-readable licence id, checked against the allowlist.
        public var licenceKind: String
        public var licenceURL: URL
        /// Entries flagged as adult-oriented are never shown.
        public var nsfw: Bool?

        public var sourceURL: URL? { URL(string: "https://huggingface.co/\(repository)") }

        /// For a checkpoint: where the file downloads from.
        public var downloadURL: URL? {
            guard kind == .checkpoint, let file else { return nil }
            return URL(string: "https://huggingface.co/\(repository)/resolve/main/\(file)")
        }

        /// The description in the first of `languages` it has, else English.
        public func localizedSummary(languages: [String] = Locale.preferredLanguages) -> String {
            for language in languages {
                if let exact = summary[language] { return exact }
                let base = String(language.split(separator: "-").first ?? "")
                if let match = summary.first(where: { $0.key == base || $0.key.hasPrefix(base + "-") })?.value {
                    // "zh-Hans-US" → "zh-Hans", "pt-PT" → "pt-BR" rather than English.
                    if language.hasPrefix("zh") {
                        if let hans = summary["zh-Hans"] { return hans }
                    }
                    return match
                }
            }
            return summary["en"] ?? summary.values.first ?? ""
        }
    }

    public var version: Int
    public var models: [Entry]

    public init(version: Int, models: [Entry]) {
        self.version = version
        self.models = models
    }

    /// Licences under which a model may be redistributed and used, including
    /// in a paid app. Non-commercial and research-only licences are not here.
    public static let allowedLicences: Set<String> = ["openrail-m", "openrail++", "apache-2.0", "mit"]

    public static func parse(_ data: Data) throws -> PictureModelDirectory {
        var directory = try JSONDecoder().decode(PictureModelDirectory.self, from: data)
        // Whatever a refreshed catalog says, these are never offered.
        directory.models = directory.models.filter {
            $0.nsfw != true && allowedLicences.contains($0.licenceKind) && !$0.platforms.isEmpty
        }
        return directory
    }

    /// The directory shipped in the app.
    public static func bundled() throws -> PictureModelDirectory {
        guard let url = Bundle.module.url(forResource: "picture-model-directory", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try parse(Data(contentsOf: url))
    }

    // MARK: What this device can run

    public struct Device: Sendable, Equatable {
        public var platform: Platform
        public var memoryGB: Double
        /// MLX is available (not the Simulator).
        public var runsMLX: Bool

        public init(platform: Platform, memoryGB: Double, runsMLX: Bool) {
            self.platform = platform
            self.memoryGB = memoryGB
            self.runsMLX = runsMLX
        }
    }

    public enum Availability: Equatable, Sendable {
        case available
        /// Built for the other kind of device.
        case otherPlatform(Platform)
        /// Not enough memory: (needed, has) in gigabytes, rounded.
        case needsMemory(Int, Int)
        /// A checkpoint where MLX can't run.
        case needsMLX
    }

    public static func availability(of entry: Entry, on device: Device) -> Availability {
        guard entry.platforms.contains(device.platform) else {
            return .otherPlatform(entry.platforms.first ?? .macos)
        }
        if entry.kind == .checkpoint && !device.runsMLX { return .needsMLX }
        if device.memoryGB + 0.25 < entry.minimumMemoryGB {
            return .needsMemory(Int(entry.minimumMemoryGB.rounded(.up)), Int(device.memoryGB.rounded()))
        }
        return .available
    }

    /// The entries for this device: what it can run first, then what it
    /// can't (shown disabled, with the reason), each in catalog order.
    public func entries(for device: Device) -> [(entry: Entry, availability: Availability)] {
        let all = models.map { ($0, Self.availability(of: $0, on: device)) }
        return all.filter { $0.1 == .available } + all.filter { $0.1 != .available }
    }
}
