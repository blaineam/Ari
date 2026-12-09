import Foundation
enum EndpointValidator { static func isLocalOrPrivateHost(_ h: String) -> Bool { true } }
enum AriScreenshotMode { static var isActive: Bool { false }; static var isRunningTests: Bool { true } }
enum DispatchDiagnosticLog { static func log(_ s: String) {} }
final class PassphraseManager { static let shared = PassphraseManager(); func clearCaches() {}
  struct PassphraseEntry: Codable { var passphraseBase64: String; var createdDate: Date; var lastUsedDate: Date; var isActive: Bool } }
