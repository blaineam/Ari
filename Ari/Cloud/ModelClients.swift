import Foundation
import SwiftUI
import SwiftProtobuf

// MARK: - Model Selection State
enum ModelProvider: String, CaseIterable, Codable {
    case local = "Local"
    case openai = "OpenAI"
    case anthropic = "Anthropic"
    case grok = "Grok"
    case ollama = "Ollama"
    case drawThings = "Draw Things"
}

// MARK: - Shared Error Types
enum ModelError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case invalidResponse
    case missingAPIKey
    case invalidRequest(String)
    case apiError(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid API URL"
        case .httpError(let code):
            return "HTTP Error: \(code)"
        case .invalidResponse:
            return "Invalid API response"
        case .missingAPIKey:
            return "API key not configured"
        case .invalidRequest(let message):
            return message
        case .apiError(let message):
            return message
        }
    }
}

// MARK: - Base Cloud Model Client
class CloudModelClient: ObservableObject {
    @Published private(set) var output = ""
    @Published var isLoading = false
    
    func setOutput(to newOutput: String) async {
        await MainActor.run {
            self.output = newOutput
        }
    }
    
    func clearOutput() async {
        await setOutput(to: "")
    }
}

// MARK: - OpenAI Client Extension
extension CloudModelClient {
    func makeOpenAIRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = []
    ) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw ModelError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        var messages: [[String: Any]] = [
            ["role": "system", "content": "You are a helpful assistant named Ari."]
        ]
        
        for chat in history.suffix(20) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }
        
        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty &&
           ["gpt-5.2", "gpt-5.2-pro", "gpt-5.1", "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-4.1", "gpt-image-1.5", "gpt-image-1", "gpt-4o", "gpt-4o-mini", "gpt-4-turbo", "gpt-4-vision-preview"].contains(model) {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64Image)"]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }
        
        // GPT-5 models have specific requirements
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages
        ]
        
        if ["gpt-5.2", "gpt-5.2-pro", "gpt-5.1", "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-4.1"].contains(model) {
            // GPT-5 family models only support temperature=1
            requestBody["temperature"] = 1.0
        } else {
            // Other models support custom temperature
            requestBody["temperature"] = 0.7
        }
        
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // Log error details for debugging and provide detailed error message
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                let errorType = error["type"] as? String ?? "Unknown"
                let errorCode = error["code"] as? String ?? "Unknown"
                
                print("OpenAI API Error \(httpResponse.statusCode) for model \(model):")
                print("  Message: \(errorMessage)")
                print("  Type: \(errorType)")
                print("  Code: \(errorCode)")
                
                // Throw a more descriptive error
                throw ModelError.apiError("OpenAI API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("🚨 OpenAI API Error: Failed to parse JSON response for model \(model)")
            throw ModelError.invalidResponse
        }


        guard let choices = json["choices"] as? [[String: Any]] else {
            print("🚨 OpenAI API Error: No 'choices' array found for model \(model)")
            throw ModelError.invalidResponse
        }

        guard let firstChoice = choices.first else {
            print("🚨 OpenAI API Error: Empty 'choices' array for model \(model)")
            throw ModelError.invalidResponse
        }

        guard let message = firstChoice["message"] as? [String: Any] else {
            print("🚨 OpenAI API Error: No 'message' object in first choice for model \(model)")
            print("🚨 First choice structure: \(firstChoice)")
            throw ModelError.invalidResponse
        }

        guard let content = message["content"] as? String else {
            print("🚨 OpenAI API Error: No 'content' string in message for model \(model)")
            print("🚨 Message structure: \(message)")
            // Check if content is null
            if message["content"] == nil {
                print("🚨 Content is null for model \(model)")
            } else {
                print("🚨 Content exists but is not a string: \(String(describing: message["content"]))")
            }
            throw ModelError.invalidResponse
        }

        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)


        return trimmedContent
    }
}

// MARK: - Anthropic Client Extension
extension CloudModelClient {
    func makeAnthropicRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = []
    ) async throws -> String {
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw ModelError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        var messages: [[String: Any]] = []
        
        for chat in history.suffix(20) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }
        
        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image", "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": base64Image
                ]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }
        
        // Sonnet 4.5 requires using EITHER temperature OR top_p, not both
        // We'll use temperature for all models
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "max_tokens": 4096  // Add reasonable default for all models
        ]

        // Only add temperature for Sonnet 4.5 and other newer models
        // Sonnet 4.5 uses temperature, not top_p
        requestBody["temperature"] = 0.7
        
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let firstContent = content.first,
              let text = firstContent["text"] as? String else {
            throw ModelError.invalidResponse
        }
        
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Grok Client Extension
extension CloudModelClient {
    func makeGrokRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        enableWebSearch: Bool = false,
        maxSearchResults: Int = 10
    ) async throws -> (content: String, citations: [String]?) {
        guard let url = URL(string: "https://api.x.ai/v1/chat/completions") else {
            throw ModelError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        var messages: [[String: Any]] = [
            ["role": "system", "content": "You are Grok, a helpful AI assistant."]
        ]
        
        for chat in history.suffix(20) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }
        
        // Add current prompt with optional images for vision models
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty &&
           ["grok-2-image", "grok-4", "grok-4-fast", "grok-4-1-fast-reasoning", "grok-4-1-fast-non-reasoning"].contains(model) {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64Image)"]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }
        
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.7
        ]
        
        // Add web search support for Grok models with user-configurable limit
        if enableWebSearch {
            requestBody["search_parameters"] = [
                "mode": "auto",  // Let model decide when to search automatically
                "return_citations": true,
                "max_search_results": maxSearchResults,  // User-configurable limit (default 10)
                "sources": [
                    ["type": "web"],
                    ["type": "x"],
                    ["type": "news"]
                ]  // Enable web, X (Twitter), and news search
            ]
        }
        
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await URLSession.shared.data(for: request)
        
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ModelError.invalidResponse
        }
        
        // Extract citations if web search was used
        var citations: [String]? = nil
        if enableWebSearch {
            if let citationsList = firstChoice["citations"] as? [String] {
                citations = citationsList
            }
        }
        
        return (content: content.trimmingCharacters(in: .whitespacesAndNewlines), citations: citations)
    }
}

// MARK: - Ollama Client Extension
extension CloudModelClient {
    func makeOllamaRequest(
        prompt: String,
        model: String,
        baseURL: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = []
    ) async throws -> String {
        guard let url = URL(string: "\(baseURL)/api/chat") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build messages array for chat endpoint
        var messages: [[String: Any]] = []

        // Add conversation history
        for chat in history.suffix(20) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }

        // Add current user message with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        var userMessage: [String: Any] = ["role": "user", "content": prompt]

        // Add images as base64-encoded strings if provided
        if !imagesToProcess.isEmpty {
            let base64Images = imagesToProcess.map { $0.base64EncodedString() }
            userMessage["images"] = base64Images
        }

        messages.append(userMessage)

        let requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": false
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await URLSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // If chat endpoint fails, try the older generate endpoint
            return try await makeOllamaGenerateRequest(
                prompt: prompt,
                model: model,
                baseURL: baseURL,
                history: history,
                imageData: imageData,
                imageDataArray: imageDataArray
            )
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ModelError.invalidResponse
        }

        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    // Fallback to older generate endpoint for compatibility
    private func makeOllamaGenerateRequest(
        prompt: String,
        model: String,
        baseURL: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = []
    ) async throws -> String {
        guard let url = URL(string: "\(baseURL)/api/generate") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build conversation context
        var contextPrompt = ""
        for chat in history.suffix(20) {
            let role = chat.role == .user ? "User" : "Assistant"
            contextPrompt += "\(role): \(chat.content)\n"
        }
        contextPrompt += "User: \(prompt)\nAssistant: "

        var requestBody: [String: Any] = [
            "model": model,
            "prompt": contextPrompt,
            "stream": false
        ]

        // Add images as base64-encoded strings if provided
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray
        if !imagesToProcess.isEmpty {
            let base64Images = imagesToProcess.map { $0.base64EncodedString() }
            requestBody["images"] = base64Images
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await URLSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseText = json["response"] as? String else {
            throw ModelError.invalidResponse
        }

        return responseText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    func fetchOllamaModels(baseURL: String) async -> [String] {
        guard let url = URL(string: "\(baseURL)/api/tags") else { return [] }
        
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let models = json["models"] as? [[String: Any]] {
                return models.compactMap { $0["name"] as? String }
            }
        } catch {
            //print("Failed to fetch Ollama models: \(error)")
        }
        return []
    }
}

// MARK: - Video Generation
extension CloudModelClient {
    func generateVideo(from prompt: String, apiKey: String, duration: Int = 5, provider: ModelProvider = .openai) async -> URL? {
        // Currently only Runway is supported for video generation
        guard provider == .openai else { // We'll use OpenAI provider for now, can add Runway later
            return nil
        }
        
        // Runway API endpoint
        guard let url = URL(string: "https://api.runway.ml/v1/video/generate") else {
            return nil
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        let requestBody: [String: Any] = [
            "model": "gen-3-turbo",  // Using Gen-3 Turbo for faster generation
            "prompt": prompt,
            "duration": duration,  // Video duration in seconds
            "resolution": "1280x720",
            "aspect_ratio": "16:9"
        ]
        
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
            let (data, response) = try await URLSession.shared.data(for: request)
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    print("Video generation error: \(errorJson)")
                }
                return nil
            }
            
            // Runway typically returns a task ID that needs to be polled
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let taskId = json["task_id"] as? String else {
                return nil
            }
            
            // Poll for video completion
            return await pollVideoGeneration(taskId: taskId, apiKey: apiKey)
        } catch {
            print("Video generation error: \(error)")
            return nil
        }
    }
    
    private func pollVideoGeneration(taskId: String, apiKey: String, maxAttempts: Int = 60) async -> URL? {
        guard let url = URL(string: "https://api.runway.ml/v1/tasks/\(taskId)") else {
            return nil
        }
        
        for _ in 0..<maxAttempts {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 600  // 10 minutes timeout
            
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                
                if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200,
                   let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let status = json["status"] as? String {
                    
                    if status == "completed" {
                        if let videoUrlString = json["video_url"] as? String,
                           let videoURL = URL(string: videoUrlString) {
                            return videoURL
                        }
                    } else if status == "failed" {
                        print("Video generation failed")
                        return nil
                    }
                }
                
                // Wait 2 seconds before next poll
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                print("Polling error: \(error)")
                return nil
            }
        }
        
        return nil
    }
}

// MARK: - Image Generation
extension CloudModelClient {
    func generateImage(from prompt: String, apiKey: String, provider: ModelProvider = .openai) async -> URL? {
        // Handle Draw Things separately as it doesn't require an API key
        if provider == .drawThings {
            let selectedModel = UserDefaults.standard.string(forKey: "SelectedDrawThingsModel")
            return await generateDrawThingsImage(from: prompt, model: selectedModel)
        }
        
        // Determine URL and model based on provider
        let urlString: String
        let model: String
        
        switch provider {
        case .grok:
            urlString = "https://api.x.ai/v1/images/generations"
            model = "grok-imagine"  // Grok's image generation model
        case .openai:
            urlString = "https://api.openai.com/v1/images/generations"
            // Use the selected OpenAI model for image generation
            let selectedModel = UserDefaults.standard.string(forKey: "SelectedOpenAIModel") ?? "gpt-image-1.5"
            // Check if an image generation model is selected
            if selectedModel == "gpt-image-1.5" {
                model = "gpt-image-1.5"
            } else if selectedModel == "dall-e-3" {
                model = "dall-e-3"
            } else if selectedModel == "gpt-image-1" {
                model = "gpt-image-1"
            } else {
                // If a non-image model is selected (like gpt-4o), default to gpt-image-1.5
                model = "gpt-image-1.5"
            }
        default:
            // Other providers don't support image generation yet
            return nil
        }
        
        guard let url = URL(string: urlString) else {
            return nil
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        // Different parameters based on provider
        var requestBody: [String: Any] = [
            "prompt": prompt,
            "n": 1
        ]
        
        if provider == .grok {
            // Grok uses grok-2-image model for image generation
            requestBody["model"] = "grok-2-image"
            requestBody["response_format"] = "url"
            // Note: quality, size, style are not supported by xAI API
        } else {
            // OpenAI uses model and size
            requestBody["model"] = model
            requestBody["size"] = "1024x1024"
            
            // gpt-image-1.5 and gpt-image-1 only support b64_json format
            // dall-e-2 and dall-e-3 support both url (default) and b64_json
            if model != "gpt-image-1" && model != "gpt-image-1.5" {
                // Use URL format for DALL-E models (faster and simpler)
                requestBody["response_format"] = "url"
            }
        }
        
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
            let (data, response) = try await URLSession.shared.data(for: request)
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    print("\(provider) image generation error (status \(httpResponse.statusCode)):")
                    if let error = errorJson["error"] as? [String: Any] {
                        print("  Model: \(model)")
                        print("  Message: \(error["message"] ?? "Unknown")")
                        print("  Type: \(error["type"] ?? "Unknown")")
                        print("  Code: \(error["code"] ?? "Unknown")")
                    } else {
                        print("  Full response: \(errorJson)")
                    }
                }
                return nil
            }
            
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("Failed to parse JSON response for model \(model)")
                return nil
            }
            
            guard let dataArray = json["data"] as? [[String: Any]],
                  let firstImage = dataArray.first else {
                print("No data array in response for model \(model)")
                return nil
            }
            
            // Check for both 'url' and 'b64_json' formats
            // gpt-image-1 uses b64_json, dall-e models typically use url
            if let urlString = firstImage["url"] as? String,
               let imageURL = URL(string: urlString) {
                return imageURL
            } else if let b64String = firstImage["b64_json"] as? String {
                guard let imageData = Data(base64Encoded: b64String) else {
                    print("Failed to decode base64 image data for model \(model)")
                    return nil
                }
                // Save base64 image to temporary file
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
                try imageData.write(to: tempURL)
                return tempURL
            } else {
                print("No valid image URL or base64 data in response for model \(model)")
                print("Available keys: \(firstImage.keys)")
                return nil
            }
        } catch {
            print("\(provider) image generation error: \(error)")
            return nil
        }
    }
    
    // MARK: - Draw Things Support
    func fetchDrawThingsModels() async -> [String:String] {
        let serverURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "http://127.0.0.1:7888"
        let sharedSecret = UserDefaults.standard.string(forKey: "DrawThings_SharedSecret")
        
        // print("ModelClients: Fetching Draw Things models from \(serverURL)")
        let client = DrawThingsGRPCClientV2(baseURL: serverURL, sharedSecret: sharedSecret)
        let models = await client.fetchModels()
        // print("ModelClients: Received \(models.count) models from Draw Things")
        return models
    }
    
    // MARK: - Draw Things Image Generation
    private func generateDrawThingsImage(from prompt: String, model: String? = nil) async -> URL? {
        // Get Draw Things server URL from UserDefaults
        let serverURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "http://127.0.0.1:7888"
        let sharedSecret = UserDefaults.standard.string(forKey: "DrawThings_SharedSecret")
        
        let client = DrawThingsGRPCClientV2(baseURL: serverURL, sharedSecret: sharedSecret)
        
        do {
            // Generate image using the gRPC client (returns raw Draw Things data)
            guard let rawImageData = try await client.generateImage(
                prompt: prompt,
                negativePrompt: "",
                model: model,
                steps: 20,  // Use 20 steps as requested
                guidanceScale: 7.0,
                width: 1024,  // Use 1024x1024 as requested
                height: 1024
            ) else {
                print("Failed to generate image via Draw Things")
                return nil
            }
            
            // Convert Draw Things format to PNG
            guard let pngData = client.convertDrawThingsImageToPNG(rawImageData) else {
                print("Failed to convert Draw Things image to PNG")
                return nil
            }
            
            // Save the PNG to a temporary file
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
            try pngData.write(to: tempURL)
            return tempURL
        } catch {
            print("Draw Things generation error: \(error)")
            return nil
        }
    }
}
