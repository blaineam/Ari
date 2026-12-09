// Stubs for the app types the REAL ToolCallParser.swift / ShellExecutor.swift reference but the harness
// does not need. CodeSessionManager.isExecutableToolConfig and SubAgentMode are extracted from the real
// sources by run_verifier.sh (see generated_real.swift).
import Foundation

struct Chat { enum Role { case user, assistant, system, bot }; var role: Role; var content: String }
enum ModelProvider { case grok, openai, openAICompatible, other, local, appleIntelligence, drawThings, comfyUI, localAI, ollama, anthropic, gemini, bedrock, claudeAgent }
enum LLM { static let codeSessionToolsBeginMarker = "<<tools>>" }
enum CustomEndpointSettings { static var nativeToolsEnabled: Bool { true } }
struct Message { var id = UUID(); var content: String; var isCurrentUser: Bool; var timestamp = Date() }
final class MCPManager {
    static let shared = MCPManager()
    struct Prop { var type: String?; var description: String? }
    struct Schema { var properties: [String: Prop]?; var required: [String]? }
    struct T { var name: String; var description: String?; var inputSchema: Schema? }
    struct D { var tool: T; var serverName: String }
    var allTools: [D] { [] }
    static func sanitizedForPrompt(_ t: String, limit: Int) -> String { String(t.prefix(limit)) }
    static let maxToolsInPrompt = 100
    static let maxPropertiesInPrompt = 30
}
enum LoopbackPorts { static func setServed(_ p: Int) {}; static func isTrusted(_ u: URL) -> Bool { false }; static func port(of u: URL) -> Int { u.port ?? 0 } }
enum SandboxedBrowserManager {
    static func isLoopback(_ u: URL) -> Bool { ["127.0.0.1", "localhost", "::1"].contains(u.host ?? "") }
    static func isPrivateOrLocalNetworkHost(_ h: String) -> Bool { h.hasPrefix("10.") || h.hasPrefix("192.168.") || h.hasSuffix(".ts.net") }
    static func isSafePublicHTTPSURL(_ u: URL) -> Bool { u.scheme == "https" }
    static func isTrustedCDN(_ u: URL) -> Bool { false }
    static func rejectionReason(for s: String, openWebEnabled: Bool) -> String { "rejected" }
}
