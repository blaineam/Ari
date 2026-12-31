//
//  ComfyUIClient.swift
//  Ari
//
//  Pictures and clips from a ComfyUI server on the user's own network.
//
//  ComfyUI has no fixed "generate" call: it runs node graphs. Ari offers two
//  kinds of selection in the picker:
//
//    • a checkpoint, run through a built-in text-to-image graph (or an
//      image-to-image graph when a picture is attached), and
//    • a workflow the user exported from ComfyUI with "Export (API)", which is
//      how video (Wan, LTX, Hunyuan …) and anything model-specific is done.
//
//  A workflow says where the prompt goes with placeholders — {{prompt}},
//  {{negative_prompt}}, {{seed}}, {{width}}, {{height}}, {{image}} — and when
//  it has none Ari finds the sampler's positive/negative text nodes, its seed
//  and the first LoadImage node itself. See docs/COMFYUI.md.
//
//  The protocol: POST /prompt queues a graph and answers with a prompt_id,
//  /ws streams progress, /history/<id> holds the outputs once it finishes and
//  /view serves each file. ComfyUI has no authentication of its own, so a
//  token is only sent when the user put a proxy in front of it.
//

import Foundation
import ImageIO

// MARK: - Shape

/// The shape Ari asks ComfyUI for. It reaches Ari's built-in graphs and any
/// imported workflow that has {{width}} and {{height}}. Every shape keeps
/// about the same number of pixels, so changing it doesn't change how much
/// work the graphics card does.
enum ComfyUIShape: String, CaseIterable, Identifiable {
    /// An attached picture's shape, otherwise square.
    case automatic = ""
    case square = "1:1"
    case landscape = "16:9"
    case portrait = "9:16"
    case classicLandscape = "4:3"
    case classicPortrait = "3:4"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return String(localized: "Automatic")
        case .square: return String(localized: "Square (1:1)")
        case .landscape: return String(localized: "Landscape (16:9)")
        case .portrait: return String(localized: "Portrait (9:16)")
        case .classicLandscape: return String(localized: "Landscape (4:3)")
        case .classicPortrait: return String(localized: "Portrait (3:4)")
        }
    }

    static func current(_ defaults: UserDefaults = .standard) -> ComfyUIShape {
        defaults.string(forKey: ComfyUISettings.shapeKey).flatMap(ComfyUIShape.init(rawValue:)) ?? .automatic
    }

    /// Width over height; `photo` only matters to `.automatic`.
    private func ratio(photo: CGSize?) -> Double {
        switch self {
        case .automatic:
            guard let photo, photo.width > 0, photo.height > 0 else { return 1 }
            // A panorama would otherwise ask for a sliver.
            return min(max(Double(photo.width / photo.height), 1.0 / 3), 3)
        case .square: return 1
        case .landscape: return 16.0 / 9
        case .portrait: return 9.0 / 16
        case .classicLandscape: return 4.0 / 3
        case .classicPortrait: return 3.0 / 4
        }
    }

    /// About `base` × `base` pixels in this shape, in the multiples of 64
    /// that image and video models are trained on.
    func size(base: Int, photo: CGSize? = nil) -> (width: Int, height: Int) {
        let root = ratio(photo: photo).squareRoot()
        func snapped(_ value: Double) -> Int { max(64, Int((value / 64).rounded()) * 64) }
        return (snapped(Double(base) * root), snapped(Double(base) / root))
    }

    /// A picture's size as it is displayed, with its EXIF rotation applied.
    static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }
}

// MARK: - Settings

enum ComfyUISettings {
    static let serverURLKey = "ComfyUI_Server_URL"
    static let selectedModelKey = "SelectedComfyUIModel"
    static let checkpointsKey = "ComfyUI_Cached_Checkpoints"
    static let workflowsKey = "ComfyUI_Workflows"
    static let stepsKey = "ComfyUI_Steps"
    static let guidanceKey = "ComfyUI_Guidance"
    static let shapeKey = "ComfyUI_Shape"
    static let freeAfterRunKey = "ComfyUI_Free_After_Run"
    static let tokenKeychainKey = "ari-comfyui-token"

    static let defaultServerURL = "http://127.0.0.1:8188"

    /// Selections are stored with a prefix so a checkpoint and a workflow
    /// that happen to share a name can't be confused.
    static let checkpointPrefix = "ckpt:"
    static let workflowPrefix = "wf:"

    static var serverURL: String {
        get { UserDefaults.standard.string(forKey: serverURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: serverURLKey) }
    }

    static var isConfigured: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static var selectedModel: String {
        get { UserDefaults.standard.string(forKey: selectedModelKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: selectedModelKey) }
    }

    static var checkpoints: [String] {
        get { UserDefaults.standard.stringArray(forKey: checkpointsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: checkpointsKey) }
    }

    static var workflows: [ComfyUIWorkflow] {
        get {
            guard let data = UserDefaults.standard.data(forKey: workflowsKey),
                  let decoded = try? JSONDecoder().decode([ComfyUIWorkflow].self, from: data) else { return [] }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: workflowsKey)
            }
        }
    }

    static var token: String? {
        let value = KeychainManager.shared.getString(forKey: tokenKeychainKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    /// Fortress Mode: private only while the server is on the user's own network.
    static var isPrivateEndpoint: Bool {
        guard let host = ComfyUIURL.root(from: serverURL)?.host?.lowercased() else { return false }
        return EndpointValidator.isLocalOrPrivateHost(host)
    }

    /// Every selectable entry, in picker order: workflows first (they are what
    /// the user set up deliberately), then the bare checkpoints.
    static var allSelections: [String] {
        workflows.map { workflowPrefix + $0.id } + checkpoints.map { checkpointPrefix + $0 }
    }

    /// Name for pickers and the "made with" line under a result.
    static func displayName(for selection: String) -> String {
        if selection.hasPrefix(workflowPrefix) {
            let id = String(selection.dropFirst(workflowPrefix.count))
            return workflows.first { $0.id == id }?.name ?? "Workflow"
        }
        if selection.hasPrefix(checkpointPrefix) {
            return ComfyUIURL.prettyFileName(String(selection.dropFirst(checkpointPrefix.count)))
        }
        return selection.isEmpty ? "ComfyUI" : ComfyUIURL.prettyFileName(selection)
    }

    /// True when the selection is expected to produce a clip, for the status
    /// line while it runs. The output file decides what is actually saved.
    static func selectionLooksLikeVideo(_ selection: String) -> Bool {
        guard selection.hasPrefix(workflowPrefix) else { return false }
        let id = String(selection.dropFirst(workflowPrefix.count))
        return workflows.first { $0.id == id }?.producesVideo ?? false
    }
}

/// One workflow exported from ComfyUI in API format.
struct ComfyUIWorkflow: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    /// The graph exactly as exported: `{ "<node id>": { "class_type": …, "inputs": {…} } }`.
    var json: String

    /// A graph that ends in a video node.
    var producesVideo: Bool {
        guard let graph = try? ComfyUIGraph.parse(json) else { return false }
        return ComfyUIGraph.containsVideoOutput(graph)
    }
}

enum ComfyUIURL {
    /// Normalises what the user typed to the server root: assumes http:// for
    /// a bare host:port and refuses plaintext to anything off their network.
    static func root(from raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let lower = s.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return EndpointValidator.validateLocalServiceURL(s)
    }

    /// `/ws?clientId=…` on the same host, plain or TLS to match the root.
    static func webSocket(root: URL, clientID: String) -> URL? {
        guard var components = URLComponents(url: root.appendingPathComponent("ws"), resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = root.scheme?.lowercased() == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "clientId", value: clientID)]
        return components.url
    }

    static func view(root: URL, file: ComfyUIOutputFile) -> URL? {
        guard var components = URLComponents(url: root.appendingPathComponent("view"), resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "filename", value: file.filename),
            URLQueryItem(name: "subfolder", value: file.subfolder),
            URLQueryItem(name: "type", value: file.type)
        ]
        return components.url
    }

    /// "sd_xl_base_1.0.safetensors" → "sd_xl_base_1.0"; keeps any folder.
    static func prettyFileName(_ name: String) -> String {
        for ext in [".safetensors", ".ckpt", ".gguf", ".pt", ".pth", ".bin"] where name.lowercased().hasSuffix(ext) {
            return String(name.dropLast(ext.count))
        }
        return name
    }
}

// MARK: - Graphs

/// Building and filling ComfyUI API-format graphs. Pure functions so they can
/// be tested without a server.
enum ComfyUIGraph {
    typealias Graph = [String: Any]

    struct Parameters: Equatable {
        var prompt: String
        var negativePrompt: String = ""
        var seed: Int
        var steps: Int = 25
        var guidance: Double = 7
        var width: Int = 1024
        var height: Int = 1024
        /// Name ComfyUI gave an uploaded input picture, when there is one.
        var imageName: String?
        /// How much of the input picture to repaint (image-to-image only).
        var denoise: Double = 0.7
    }

    enum GraphError: LocalizedError, Equatable {
        case notJSON
        case notAPIFormat
        case noPromptSlot

        var errorDescription: String? {
            switch self {
            case .notJSON:
                return String(localized: "That isn't a JSON workflow.")
            case .notAPIFormat:
                return String(localized: "This looks like a regular ComfyUI save. In ComfyUI, use Workflow › Export (API) and import that file instead.")
            case .noPromptSlot:
                return String(localized: "Ari couldn't find where the prompt goes in this workflow. Put {{prompt}} in the text box of the node that should receive it, then export it again.")
            }
        }
    }

    static func parse(_ json: String) throws -> Graph {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            throw GraphError.notJSON
        }
        guard let graph = object as? Graph else { throw GraphError.notJSON }
        // The UI format is `{ "nodes": [...], "links": [...] }`; the API format
        // is a map of node id → { class_type, inputs }.
        if graph["nodes"] is [Any] || graph["links"] is [Any] { throw GraphError.notAPIFormat }
        let isAPI = !graph.isEmpty && graph.values.allSatisfy { ($0 as? [String: Any])?["class_type"] is String }
        guard isAPI else { throw GraphError.notAPIFormat }
        return graph
    }

    /// Checks a workflow the user is importing: API format, and somewhere for
    /// the prompt to go.
    static func validateImport(_ json: String) throws {
        let json = restoringStrippedPlaceholders(json)
        let graph = try parse(json)
        if json.contains(Placeholder.prompt) { return }
        guard !positiveTextTargets(in: graph).isEmpty else { throw GraphError.noPromptSlot }
    }

    enum Placeholder {
        static let prompt = "{{prompt}}"
        static let negative = "{{negative_prompt}}"
        static let seed = "{{seed}}"
        static let width = "{{width}}"
        static let height = "{{height}}"
        static let image = "{{image}}"
    }

    /// ComfyUI reads `{…}` in a text box as "pick one of these" when it queues
    /// or exports a workflow, so `{{prompt}}` typed there arrives here as the
    /// bare word `prompt`. A text input holding exactly that word (or
    /// `negative_prompt`) is put back into its placeholder form.
    static func restoringStrippedPlaceholders(_ json: String) -> String {
        guard var graph = try? parse(json) else { return json }
        let stripped = ["prompt": Placeholder.prompt, "negative_prompt": Placeholder.negative]
        var changed = false
        for id in graph.keys {
            for (key, value) in inputs(of: graph, node: id) where textInputKeys.contains(key) {
                guard let word = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let placeholder = stripped[word] else { continue }
                setInput(&graph, node: id, key: key, value: placeholder)
                changed = true
            }
        }
        guard changed,
              let data = try? JSONSerialization.data(withJSONObject: graph),
              let restored = String(data: data, encoding: .utf8) else { return json }
        return restored
    }

    private static let textInputKeys: Set<String> = ["text", "value", "string", "prompt", "text_g", "text_l"]

    // MARK: Built-in graphs

    /// Sensible settings for a checkpoint ComfyUI lists, read from its name:
    /// FLUX and other distilled models want guidance near 1, SD 1.5 was
    /// trained at 512.
    static func defaults(forCheckpoint name: String) -> (steps: Int, guidance: Double, size: Int, sampler: String, scheduler: String) {
        let lower = name.lowercased()
        if lower.contains("flux") || lower.contains("schnell") {
            return (lower.contains("schnell") ? 4 : 20, 1.0, 1024, "euler", "simple")
        }
        if lower.contains("turbo") || lower.contains("lightning") || lower.contains("hyper") {
            return (6, 1.5, 1024, "euler_ancestral", "sgm_uniform")
        }
        if lower.contains("sd15") || lower.contains("sd_1.5") || lower.contains("v1-5") || lower.contains("1.5") {
            return (25, 7.0, 512, "dpmpp_2m", "karras")
        }
        return (25, 6.0, 1024, "dpmpp_2m", "karras")
    }

    /// Checkpoint → prompt → sampler → decode → save. With `imageName`, the
    /// latent comes from the uploaded picture instead of an empty one.
    static func checkpointGraph(checkpoint: String, parameters p: Parameters) -> Graph {
        let d = defaults(forCheckpoint: checkpoint)
        var graph: Graph = [
            "1": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": checkpoint]],
            "2": ["class_type": "CLIPTextEncode", "inputs": ["text": p.prompt, "clip": ["1", 1]]],
            "3": ["class_type": "CLIPTextEncode", "inputs": ["text": p.negativePrompt, "clip": ["1", 1]]],
            "6": ["class_type": "VAEDecode", "inputs": ["samples": ["5", 0], "vae": ["1", 2]]],
            "7": ["class_type": "SaveImage", "inputs": ["filename_prefix": "Ari", "images": ["6", 0]]]
        ]
        var sampler: [String: Any] = [
            "model": ["1", 0],
            "positive": ["2", 0],
            "negative": ["3", 0],
            "seed": p.seed,
            "steps": p.steps,
            "cfg": p.guidance,
            "sampler_name": d.sampler,
            "scheduler": d.scheduler,
            "denoise": 1.0
        ]
        if let imageName = p.imageName {
            graph["8"] = ["class_type": "LoadImage", "inputs": ["image": imageName]]
            graph["4"] = ["class_type": "VAEEncode", "inputs": ["pixels": ["8", 0], "vae": ["1", 2]]]
            sampler["denoise"] = p.denoise
        } else {
            graph["4"] = ["class_type": "EmptyLatentImage",
                          "inputs": ["width": p.width, "height": p.height, "batch_size": 1]]
        }
        sampler["latent_image"] = ["4", 0]
        graph["5"] = ["class_type": "KSampler", "inputs": sampler]
        return graph
    }

    // MARK: Filling a user's workflow

    /// Puts this request's prompt, seed, size and picture into an exported
    /// workflow. Placeholders win; without them Ari follows the sampler's
    /// wiring to the text nodes.
    static func fill(workflowJSON: String, parameters p: Parameters) throws -> Graph {
        // Placeholders are replaced on the JSON text so they work in any node,
        // custom ones included. A placeholder that IS the whole value (e.g.
        // "{{seed}}") becomes a number; inside a longer string it is spliced.
        let workflowJSON = restoringStrippedPlaceholders(workflowJSON)
        var text = workflowJSON
        let numeric: [(String, String)] = [
            (Placeholder.seed, String(p.seed)),
            (Placeholder.width, String(p.width)),
            (Placeholder.height, String(p.height))
        ]
        for (token, value) in numeric {
            text = text.replacingOccurrences(of: "\"\(token)\"", with: value)
            text = text.replacingOccurrences(of: token, with: value)
        }
        let strings: [(String, String)] = [
            (Placeholder.prompt, jsonEscaped(p.prompt)),
            (Placeholder.negative, jsonEscaped(p.negativePrompt)),
            (Placeholder.image, jsonEscaped(p.imageName ?? ""))
        ]
        let hadPromptPlaceholder = text.contains(Placeholder.prompt)
        let hadImagePlaceholder = text.contains(Placeholder.image)
        for (token, value) in strings {
            text = text.replacingOccurrences(of: token, with: value)
        }

        var graph = try parse(text)

        if !hadPromptPlaceholder {
            let positive = positiveTextTargets(in: graph)
            guard !positive.isEmpty else { throw GraphError.noPromptSlot }
            let negative = negativeTextTargets(in: graph).filter { !positive.contains($0) }
            for target in positive {
                setInput(&graph, node: target.node, key: target.key, value: p.prompt)
            }
            if !p.negativePrompt.isEmpty {
                for target in negative {
                    setInput(&graph, node: target.node, key: target.key, value: p.negativePrompt)
                }
            }
        }

        // A fresh seed every run unless the user pinned one with {{seed}}:
        // an exported workflow carries whatever seed it last ran with, and
        // ComfyUI caches an identical graph, so re-asking would return the
        // same picture without running anything.
        if !workflowJSON.contains(Placeholder.seed) {
            for (id, node) in graph {
                guard let inputs = (node as? [String: Any])?["inputs"] as? [String: Any] else { continue }
                for key in ["seed", "noise_seed"] where inputs[key] is NSNumber {
                    setInput(&graph, node: id, key: key, value: p.seed)
                }
            }
        }

        if !hadImagePlaceholder, let imageName = p.imageName {
            if let loader = graph.keys.sorted(by: nodeOrder).first(where: { classType(of: graph, node: $0) == "LoadImage" }) {
                setInput(&graph, node: loader, key: "image", value: imageName)
            }
        }
        return graph
    }

    /// Whether a graph has a node that writes video.
    static func containsVideoOutput(_ graph: Graph) -> Bool {
        graph.keys.contains { id in
            let type = classType(of: graph, node: id).lowercased()
            return type.contains("savevideo") || type.contains("videocombine")
                || type.contains("savewebm") || type == "createvideo" || type.contains("saveanimated")
        }
    }

    /// Whether a graph takes a picture in.
    static func takesImage(_ json: String) -> Bool {
        if json.contains(Placeholder.image) { return true }
        guard let graph = try? parse(json) else { return false }
        return graph.keys.contains { classType(of: graph, node: $0) == "LoadImage" }
    }

    // MARK: Wiring

    private static let samplerTypes: Set<String> = [
        "KSampler", "KSamplerAdvanced", "SamplerCustom", "SamplerCustomAdvanced", "CFGGuider", "BasicGuider"
    ]

    /// One string input that a prompt can be written into.
    struct TextTarget: Equatable {
        var node: String
        var key: String
    }

    private enum Role: String {
        case positive, negative
        var opposite: Role { self == .positive ? .negative : .positive }
    }

    /// Where the prompt goes: for every sampler, the string behind its
    /// `positive` (or a guider's `conditioning`) link. A workflow with more
    /// than one stage — a picture that is then animated, say — has several.
    static func positiveTextTargets(in graph: Graph) -> [TextTarget] {
        let wired = textTargets(in: graph, role: .positive, samplerKeys: ["positive", "conditioning"])
        if !wired.isEmpty { return wired }
        // No recognised sampler (custom pipelines): the first text encoder
        // that isn't the negative one.
        let negative = negativeTextTargets(in: graph)
        let fallback = graph.keys.sorted(by: nodeOrder).lazy
            .filter { isTextEncoder(graph, $0) }
            .compactMap { encoderTarget($0, in: graph) }
            .first { !negative.contains($0) }
        return fallback.map { [$0] } ?? []
    }

    static func negativeTextTargets(in graph: Graph) -> [TextTarget] {
        textTargets(in: graph, role: .negative, samplerKeys: ["negative"])
    }

    private static func textTargets(in graph: Graph, role: Role, samplerKeys: [String]) -> [TextTarget] {
        var found: [TextTarget] = []
        for id in graph.keys.sorted(by: nodeOrder) where isSampler(classType(of: graph, node: id)) {
            let inputs = inputs(of: graph, node: id)
            for key in samplerKeys {
                guard let source = linkSource(inputs[key]),
                      let target = conditioningTarget(source, role: role, in: graph, depth: 0) else { continue }
                if !found.contains(target) { found.append(target) }
                break
            }
        }
        return found
    }

    private static func isSampler(_ type: String) -> Bool {
        // "KSampler (Efficient)" and the like are named after what they wrap.
        samplerTypes.contains(type) || type.contains("KSampler")
    }

    private static func linkSource(_ value: Any?) -> String? {
        (value as? [Any])?.first.map { "\($0)" }
    }

    /// Walks conditioning nodes upstream to the text encoder. A node that
    /// passes both prompts through (WanImageToVideo, ControlNet …) is followed
    /// only along the side being looked for, never into the other one.
    private static func conditioningTarget(_ id: String, role: Role, in graph: Graph, depth: Int) -> TextTarget? {
        guard depth < 8, graph[id] != nil else { return nil }
        if isTextEncoder(graph, id) { return encoderTarget(id, in: graph) }
        let inputs = inputs(of: graph, node: id)
        if let source = linkSource(inputs[role.rawValue]) {
            return conditioningTarget(source, role: role, in: graph, depth: depth + 1)
        }
        for key in inputs.keys.sorted() where key != role.opposite.rawValue {
            if let source = linkSource(inputs[key]),
               let found = conditioningTarget(source, role: role, in: graph, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func encoderTarget(_ id: String, in graph: Graph) -> TextTarget? {
        let inputs = inputs(of: graph, node: id)
        for key in ["text", "prompt"] {
            if inputs[key] is String { return TextTarget(node: id, key: key) }
            if let source = linkSource(inputs[key]) { return stringTarget(source, in: graph, depth: 0) }
        }
        return nil
    }

    /// An encoder's text can come from a separate string node, or a chain of them.
    private static func stringTarget(_ id: String, in graph: Graph, depth: Int) -> TextTarget? {
        guard depth < 8, graph[id] != nil else { return nil }
        let inputs = inputs(of: graph, node: id)
        for key in ["text", "value", "string", "prompt"] {
            if inputs[key] is String { return TextTarget(node: id, key: key) }
            if let source = linkSource(inputs[key]) { return stringTarget(source, in: graph, depth: depth + 1) }
        }
        return nil
    }

    private static func isTextEncoder(_ graph: Graph, _ id: String) -> Bool {
        let type = classType(of: graph, node: id)
        guard type.contains("TextEncode") || type.contains("TextEncoder") else { return false }
        let inputs = inputs(of: graph, node: id)
        return ["text", "prompt"].contains { inputs[$0] is String || inputs[$0] is [Any] }
    }

    static func classType(of graph: Graph, node: String) -> String {
        (graph[node] as? [String: Any])?["class_type"] as? String ?? ""
    }

    private static func inputs(of graph: Graph, node: String) -> [String: Any] {
        (graph[node] as? [String: Any])?["inputs"] as? [String: Any] ?? [:]
    }

    private static func setInput(_ graph: inout Graph, node: String, key: String, value: Any) {
        guard var entry = graph[node] as? [String: Any] else { return }
        var inputs = entry["inputs"] as? [String: Any] ?? [:]
        inputs[key] = value
        entry["inputs"] = inputs
        graph[node] = entry
    }

    /// Numeric node ids in numeric order, others after.
    private static func nodeOrder(_ a: String, _ b: String) -> Bool {
        switch (Int(a), Int(b)) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a < b
        }
    }

    private static func jsonEscaped(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let encoded = String(data: data, encoding: .utf8) else { return "" }
        // ["…"] → …
        return String(encoded.dropFirst(2).dropLast(2))
    }
}

// MARK: - Results

struct ComfyUIOutputFile: Equatable {
    var filename: String
    var subfolder: String
    var type: String

    var fileExtension: String { (filename as NSString).pathExtension.lowercased() }
    var isVideo: Bool { ["mp4", "m4v", "mov", "webm", "mkv"].contains(fileExtension) }
    var isPlayableVideo: Bool { ["mp4", "m4v", "mov"].contains(fileExtension) }
    var isImage: Bool { ["png", "jpg", "jpeg", "webp", "gif"].contains(fileExtension) }
}

enum ComfyUIHistory {
    enum State: Equatable {
        case pending
        case finished([ComfyUIOutputFile])
        case failed(String)
    }

    /// Reads `/history/<id>`: `{ "<id>": { "outputs": { "<node>": { "images": [{filename, subfolder, type}], … } }, "status": {…} } }`.
    /// Every output key is scanned, because video nodes don't agree on one
    /// (`images` + `animated`, `gifs`, `videos`).
    static func state(from data: Data, promptID: String) -> State {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = root[promptID] as? [String: Any] else { return .pending }

        let status = entry["status"] as? [String: Any]
        if (status?["status_str"] as? String) == "error" {
            return .failed(errorMessage(from: status) ?? String(localized: "ComfyUI stopped with an error."))
        }

        var files: [ComfyUIOutputFile] = []
        let outputs = entry["outputs"] as? [String: Any] ?? [:]
        for nodeID in outputs.keys.sorted() {
            guard let node = outputs[nodeID] as? [String: Any] else { continue }
            for key in node.keys.sorted() {
                guard let items = node[key] as? [[String: Any]] else { continue }
                for item in items {
                    guard let name = item["filename"] as? String else { continue }
                    files.append(ComfyUIOutputFile(
                        filename: name,
                        subfolder: item["subfolder"] as? String ?? "",
                        type: item["type"] as? String ?? "output"))
                }
            }
        }

        let completed = (status?["completed"] as? Bool) ?? !outputs.isEmpty
        guard completed else { return .pending }
        return .finished(files)
    }

    /// The file worth keeping: a saved (not preview) clip, else a saved
    /// picture, else whatever there is.
    static func bestFile(in files: [ComfyUIOutputFile]) -> ComfyUIOutputFile? {
        let saved = files.filter { $0.type == "output" }
        let pool = saved.isEmpty ? files : saved
        return pool.last(where: { $0.isVideo }) ?? pool.last(where: { $0.isImage }) ?? pool.last
    }

    static func errorMessage(from status: [String: Any]?) -> String? {
        guard let messages = status?["messages"] as? [[Any]] else { return nil }
        for message in messages where (message.first as? String) == "execution_error" {
            if let detail = message.dropFirst().first as? [String: Any] {
                let text = detail["exception_message"] as? String ?? ""
                let node = detail["node_type"] as? String
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let node, !trimmed.isEmpty { return "\(node): \(trimmed)" }
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    /// The 400 a rejected graph comes back with:
    /// `{ "error": { "message": …, "details": … }, "node_errors": { "<id>": { "errors": [{ "message", "details" }], "class_type" } } }`.
    static func rejectionMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var parts: [String] = []
        if let nodeErrors = root["node_errors"] as? [String: Any] {
            for (_, value) in nodeErrors.sorted(by: { $0.key < $1.key }) {
                guard let node = value as? [String: Any] else { continue }
                let type = node["class_type"] as? String ?? "node"
                for error in node["errors"] as? [[String: Any]] ?? [] {
                    let message = error["message"] as? String ?? ""
                    let details = error["details"] as? String ?? ""
                    parts.append("\(type): \(message)\(details.isEmpty ? "" : " — \(details)")")
                }
            }
        }
        if parts.isEmpty, let error = root["error"] as? [String: Any] {
            let message = error["message"] as? String ?? ""
            let details = error["details"] as? String ?? ""
            parts.append(details.isEmpty ? message : "\(message) — \(details)")
        }
        let joined = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

// MARK: - Client

enum ComfyUIError: LocalizedError {
    case notConfigured
    case invalidURL
    case server(String)
    case http(Int)
    case noOutput
    case unplayableVideo(String)
    case lostContact
    case jobGone

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "Add your ComfyUI server in Settings › Self-Hosted.")
        case .invalidURL:
            return String(localized: "The ComfyUI address isn't valid. Plain http:// only works for servers on your own network.")
        case .server(let message):
            return message
        case .http(let code):
            return String(localized: "ComfyUI answered with HTTP \(code).")
        case .noOutput:
            return String(localized: "ComfyUI finished without saving a picture or clip. Make sure the workflow ends in a Save Image or Save Video node.")
        case .lostContact:
            return String(localized: "Ari lost contact with ComfyUI. The job may still finish there. Check that the computer is awake and on the network.")
        case .jobGone:
            return String(localized: "ComfyUI no longer has this job. It may have restarted. Try again.")
        case .unplayableVideo(let ext):
            return String(localized: "ComfyUI saved a .\(ext) clip, which Apple devices can't play. Set the workflow's video node to save MP4 (H.264).")
        }
    }
}

struct ComfyUIClient {
    let root: URL
    let token: String?
    var session: URLSession = UnpinnedSession.shared
    /// How long the server may stay silent during a job before Ari gives up.
    /// Loading a large video model can stall ComfyUI's web server well past
    /// one request's timeout while the job itself carries on.
    var outageTolerance: TimeInterval = 600
    var retryDelay: TimeInterval = 5
    /// Called when a status check goes unanswered mid-job: the computer may
    /// have gone back to sleep. Does nothing unless wake is set up (Mac only),
    /// and sends nothing if the machine still answers.
    var rewake: (URL) async throws -> Void = { _ = try await ServerWake().wakeIfAsleep($0) }

    init?(serverURL: String = ComfyUISettings.serverURL, token: String? = ComfyUISettings.token) {
        guard let root = ComfyUIURL.root(from: serverURL) else { return nil }
        self.root = root
        self.token = token
    }

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: root.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func checked(_ data: Data, _ response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse else { throw ComfyUIError.http(0) }
        guard (200..<300).contains(http.statusCode) else {
            if let message = ComfyUIHistory.rejectionMessage(from: data) { throw ComfyUIError.server(message) }
            throw ComfyUIError.http(http.statusCode)
        }
        return data
    }

    // MARK: Discovery

    /// The checkpoints ComfyUI can load: `/object_info/CheckpointLoaderSimple`
    /// → `input.required.ckpt_name[0]`.
    func fetchCheckpoints() async throws -> [String] {
        let (data, response) = try await session.data(for: request("object_info/CheckpointLoaderSimple"))
        return Self.parseCheckpoints(try checked(data, response))
    }

    static func parseCheckpoints(_ data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let node = root["CheckpointLoaderSimple"] as? [String: Any],
              let input = node["input"] as? [String: Any],
              let required = input["required"] as? [String: Any],
              let ckpt = required["ckpt_name"] as? [Any],
              let names = ckpt.first as? [String] else { return [] }
        return names
    }

    /// `/system_stats` → the GPU name and free memory, for the settings check.
    func fetchSystemSummary() async throws -> String {
        let (data, response) = try await session.data(for: request("system_stats"))
        let body = try checked(data, response)
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "ComfyUI" }
        let version = (root["system"] as? [String: Any])?["comfyui_version"] as? String
        let device = (root["devices"] as? [[String: Any]])?.first
        let name = (device?["name"] as? String).map { $0.replacingOccurrences(of: #"^cuda:\d+\s*"#, with: "", options: .regularExpression) }
        let vram = (device?["vram_total"] as? NSNumber).map { String(format: "%.0f GB", $0.doubleValue / 1_073_741_824) }
        return [version.map { "ComfyUI \($0)" }, name, vram].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Running

    func uploadImage(_ data: Data) async throws -> String {
        let boundary = "AriBoundary\(UUID().uuidString)"
        var request = request("upload/image", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let filename = "ari-\(UUID().uuidString.prefix(8)).png"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"\(filename)\"\r\nContent-Type: image/png\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n".data(using: .utf8)!)
        field("type", "input")
        field("overwrite", "true")
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body
        request.timeoutInterval = 120

        let (responseData, response) = try await session.data(for: request)
        let checkedData = try checked(responseData, response)
        guard let json = try? JSONSerialization.jsonObject(with: checkedData) as? [String: Any],
              let name = json["name"] as? String else { throw ComfyUIError.server("ComfyUI didn't accept the picture.") }
        if let subfolder = json["subfolder"] as? String, !subfolder.isEmpty { return "\(subfolder)/\(name)" }
        return name
    }

    func queue(_ graph: ComfyUIGraph.Graph, clientID: String) async throws -> String {
        var request = request("prompt", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["prompt": graph, "client_id": clientID])
        // Not retried: a lost reply may still have queued the job.
        request.timeoutInterval = 120
        let (data, response) = try await session.data(for: request)
        let body = try checked(data, response)
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let promptID = json["prompt_id"] as? String else {
            throw ComfyUIError.server(ComfyUIHistory.rejectionMessage(from: body) ?? "ComfyUI didn't queue the workflow.")
        }
        return promptID
    }

    func history(promptID: String) async throws -> ComfyUIHistory.State {
        let (data, response) = try await session.data(for: request("history/\(promptID)"))
        return ComfyUIHistory.state(from: try checked(data, response), promptID: promptID)
    }

    func download(_ file: ComfyUIOutputFile) async throws -> Data {
        guard let url = ComfyUIURL.view(root: root, file: file) else { throw ComfyUIError.invalidURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        var attempt = 1
        while true {
            do {
                let (data, response) = try await session.data(for: request)
                return try checked(data, response)
            } catch where attempt < 4 && !Task.isCancelled && Self.isTransient(error) {
                attempt += 1
                try await pause(retryDelay)
            }
        }
    }

    /// A failure that says nothing about the job: the server or the network
    /// didn't answer this once.
    static func isTransient(_ error: Error) -> Bool {
        if let error = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                    .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
        }
        if case ComfyUIError.http(let code) = error { return [502, 503, 504].contains(code) }
        return false
    }

    private func pause(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    /// Whether the job is still running or waiting (`/queue` entries are
    /// `[number, prompt_id, …]`).
    private func isQueued(promptID: String) async throws -> Bool {
        let (data, response) = try await session.data(for: request("queue"))
        let body = try checked(data, response)
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let running = json["queue_running"] as? [[Any]],
              let waiting = json["queue_pending"] as? [[Any]] else { return true }
        return (running + waiting).contains { $0.count > 1 && $0[1] as? String == promptID }
    }

    /// One look at the job. After an outage, also makes sure a pending job
    /// still exists: a restarted server forgets it and would be polled forever.
    private func check(promptID: String, afterOutage: Bool) async throws -> ComfyUIHistory.State {
        let state = try await history(promptID: promptID)
        guard afterOutage, state == .pending, try await !isQueued(promptID: promptID) else { return state }
        // It may have finished between the two requests.
        let latest = try await history(promptID: promptID)
        if latest == .pending { throw ComfyUIError.jobGone }
        return latest
    }

    func interrupt() async {
        _ = try? await session.data(for: request("interrupt", method: "POST"))
    }

    /// Asks ComfyUI to drop its models from GPU memory — the box is shared
    /// with games and with Ollama, and a video model can hold most of a card.
    func freeMemory() async {
        var request = request("free", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["unload_models": true, "free_memory": true])
        _ = try? await session.data(for: request)
    }

    /// Queues the graph and waits for it, reporting step progress from the
    /// WebSocket while polling history for the result. Polling is what
    /// decides completion, so a socket a proxy won't upgrade costs only the
    /// progress bar.
    func run(_ graph: ComfyUIGraph.Graph, isVideo: Bool, progress: ((DrawThingsProgress) -> Void)?) async throws -> [ComfyUIOutputFile] {
        let clientID = UUID().uuidString
        var socket: URLSessionWebSocketTask?
        if let wsURL = ComfyUIURL.webSocket(root: root, clientID: clientID) {
            var wsRequest = URLRequest(url: wsURL)
            if let token { wsRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let task = session.webSocketTask(with: wsRequest)
            task.resume()
            socket = task
        }
        defer { socket?.cancel(with: .goingAway, reason: nil) }

        var initial = DrawThingsProgress()
        initial.stage = .connecting
        initial.isVideo = isVideo
        progress?(initial)

        let promptID = try await queue(graph, clientID: clientID)

        let listener: Task<Void, Never>? = socket.map { socket in
            Task {
                var tracker = ComfyUIProgressTracker(promptID: promptID, isVideo: isVideo)
                while !Task.isCancelled {
                    guard let message = try? await socket.receive() else { return }
                    if case .string(let text) = message, let update = tracker.consume(text) {
                        progress?(update)
                    }
                }
            }
        }
        defer { listener?.cancel() }

        let started = Date()
        var silentSince: Date?
        while true {
            if Task.isCancelled {
                // A cancelled task cancels its own requests, so send the
                // interrupt from a fresh one.
                await Task { await interrupt() }.value
                throw CancellationError()
            }
            do {
                switch try await check(promptID: promptID, afterOutage: silentSince != nil) {
                case .finished(let files):
                    var done = DrawThingsProgress()
                    done.stage = .receiving
                    done.fractionCompleted = 1
                    done.isVideo = isVideo
                    progress?(done)
                    return files
                case .failed(let message):
                    throw ComfyUIError.server(message)
                case .pending:
                    silentSince = nil
                }
            } catch {
                if Task.isCancelled { continue }
                guard Self.isTransient(error) else { throw error }
                let since = silentSince ?? Date()
                silentSince = since
                if Date().timeIntervalSince(since) >= outageTolerance { throw ComfyUIError.lostContact }
                // A cancellation here is picked up at the top of the loop.
                try? await rewake(root)
                try? await pause(retryDelay)
                continue
            }
            // Pictures take seconds, clips can take many minutes; ease off.
            let waited = Date().timeIntervalSince(started)
            let interval: UInt64 = waited < 20 ? 750_000_000 : 2_000_000_000
            try? await Task.sleep(nanoseconds: interval)
        }
    }
}

/// Turns ComfyUI's WebSocket chatter into the progress row Ari already shows
/// for Draw Things.
struct ComfyUIProgressTracker {
    let promptID: String
    let isVideo: Bool
    private var lastStepAt: Date?
    private var stepDuration: TimeInterval?

    init(promptID: String, isVideo: Bool) {
        self.promptID = promptID
        self.isVideo = isVideo
    }

    mutating func consume(_ text: String, now: Date = Date()) -> DrawThingsProgress? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String,
              let body = json["data"] as? [String: Any] else { return nil }
        if let id = body["prompt_id"] as? String, id != promptID { return nil }

        var progress = DrawThingsProgress()
        progress.isVideo = isVideo
        switch type {
        case "execution_start":
            progress.stage = .encodingText
            return progress
        case "progress":
            let value = (body["value"] as? NSNumber)?.intValue ?? 0
            let max = (body["max"] as? NSNumber)?.intValue ?? 0
            if let last = lastStepAt {
                let elapsed = now.timeIntervalSince(last)
                stepDuration = stepDuration.map { $0 * 0.7 + elapsed * 0.3 } ?? elapsed
            }
            lastStepAt = now
            progress.stage = .sampling
            progress.step = value
            progress.totalSteps = max
            progress.fractionCompleted = max > 0 ? Double(value) / Double(max) : 0
            progress.stepDuration = stepDuration
            if let stepDuration, max > value {
                progress.estimatedTimeRemaining = stepDuration * Double(max - value)
            }
            return progress
        case "executing":
            // node == null means the whole prompt finished; polling picks it up.
            guard body["node"] is String else { return nil }
            if lastStepAt != nil {
                progress.stage = .decoding
                progress.fractionCompleted = 0.95
                return progress
            }
            return nil
        default:
            return nil
        }
    }
}

// MARK: - Generation entry point

extension CloudModelClient {

    /// Makes a picture or clip with the selected ComfyUI checkpoint or
    /// workflow. Returns a temp file: `.mp4` for a clip (which the chat stores
    /// as video), otherwise the picture.
    func generateComfyUIMedia(
        prompt: String,
        selection: String? = nil,
        inputImage: Data? = nil,
        negativePrompt: String? = nil
    ) async -> URL? {
        let selection = selection ?? ComfyUISettings.selectedModel
        guard ComfyUISettings.isConfigured else {
            lastImageGenerationError = ComfyUIError.notConfigured.localizedDescription
            return nil
        }
        guard let client = ComfyUIClient() else {
            lastImageGenerationError = ComfyUIError.invalidURL.localizedDescription
            return nil
        }
        let defaults = UserDefaults.standard
        // Everything this run reports, from the client or its socket, is ComfyUI's.
        let handler = drawThingsProgressHandler.map { forward -> (DrawThingsProgress) -> Void in
            { update in
                var update = update
                update.engineName = "ComfyUI"
                forward(update)
            }
        }

        do {
            // Before anything is sent: the upload and the queue request both
            // need the server up.
            try await ServerWake().prepare(client.root) {
                var waking = DrawThingsProgress()
                waking.stage = .waking
                waking.engineName = "ComfyUI"
                handler?(waking)
            }
            var parameters = ComfyUIGraph.Parameters(
                prompt: prompt,
                negativePrompt: negativePrompt ?? "",
                seed: Int.random(in: 0..<Int(Int32.max))
            )
            if let imageData = inputImage {
                parameters.imageName = try await client.uploadImage(imageData)
            }
            let shape = ComfyUIShape.current(defaults)
            let photoSize = inputImage.flatMap(ComfyUIShape.pixelSize(of:))

            let graph: ComfyUIGraph.Graph
            let isVideo: Bool
            if selection.hasPrefix(ComfyUISettings.workflowPrefix) {
                let id = String(selection.dropFirst(ComfyUISettings.workflowPrefix.count))
                guard let workflow = ComfyUISettings.workflows.first(where: { $0.id == id }) else {
                    throw ComfyUIError.server(String(localized: "That ComfyUI workflow was removed. Pick another in the model menu."))
                }
                (parameters.width, parameters.height) = shape.size(base: 1024, photo: photoSize)
                graph = try ComfyUIGraph.fill(workflowJSON: workflow.json, parameters: parameters)
                isVideo = workflow.producesVideo
            } else {
                var checkpoint = selection.hasPrefix(ComfyUISettings.checkpointPrefix)
                    ? String(selection.dropFirst(ComfyUISettings.checkpointPrefix.count)) : selection
                if checkpoint.isEmpty || checkpoint == "comfyui" {
                    checkpoint = ComfyUISettings.checkpoints.first ?? ""
                }
                guard !checkpoint.isEmpty else {
                    throw ComfyUIError.server(String(localized: "ComfyUI has no checkpoints yet. Put a model in ComfyUI's models/checkpoints folder, then validate the connection again."))
                }
                let d = ComfyUIGraph.defaults(forCheckpoint: checkpoint)
                parameters.steps = defaults.object(forKey: ComfyUISettings.stepsKey) as? Int ?? d.steps
                parameters.guidance = defaults.object(forKey: ComfyUISettings.guidanceKey) as? Double ?? d.guidance
                (parameters.width, parameters.height) = shape.size(base: d.size, photo: photoSize)
                graph = ComfyUIGraph.checkpointGraph(checkpoint: checkpoint, parameters: parameters)
                isVideo = false
            }

            let files = try await client.run(graph, isVideo: isVideo, progress: handler)
            if defaults.bool(forKey: ComfyUISettings.freeAfterRunKey) {
                Task.detached { await client.freeMemory() }
            }
            guard let file = ComfyUIHistory.bestFile(in: files) else { throw ComfyUIError.noOutput }
            if file.isVideo && !file.isPlayableVideo { throw ComfyUIError.unplayableVideo(file.fileExtension) }

            let data = try await client.download(file)
            if file.isVideo {
                // MP4 and MOV share a container; the chat routes clips by the
                // .mp4 extension.
                let url = TempFileManager.shared.createTempURL(filename: "comfyui_video", ext: "mp4")
                return try TempFileManager.shared.write(data, to: url, options: [.atomic, .completeFileProtection])
            }
            let ext = file.fileExtension.isEmpty ? "png" : file.fileExtension
            let url = TempFileManager.shared.createTempURL(filename: "comfyui_image", ext: ext)
            return try TempFileManager.shared.write(
                InvisibleWatermark.markIfEnabled(data), to: url, options: [.atomic, .completeFileProtection])
        } catch is CancellationError {
            return nil
        } catch {
            print("ComfyUI generation error: \(error)")
            lastImageGenerationError = error.localizedDescription
            return nil
        }
    }
}
