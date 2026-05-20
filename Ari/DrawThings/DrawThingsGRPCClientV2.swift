//
//  DrawThingsGRPCClientV2.swift
//  Ari
//
//  Updated gRPC client using working approach from TestHTTP2Stream
//

import Foundation
import SwiftProtobuf
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum DrawThingsError: LocalizedError {
    case invalidServerURL
    case networkError(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "Invalid URL. Use http://<lan-ip>:7888 for a LAN server, or https:// for a public one."
        case .networkError(let detail):
            return "Couldn't reach Draw Things server: \(detail)"
        case .invalidResponse:
            return "Unexpected response from server (not a Draw Things gRPC endpoint?)"
        }
    }
}

/// Draw Things gRPC Client V2 - Updated with working implementation
class DrawThingsGRPCClientV2 {
    private let baseURL: String
    private let sharedSecret: String?

    // No hardcoded model - build config dynamically

    init(baseURL: String = "http://127.0.0.1:7888", sharedSecret: String? = nil) {
        // URL validation moved to the request path (fetchModelsThrowing) so
        // we surface a real error instead of silently overriding the URL.
        self.baseURL = baseURL
        self.sharedSecret = sharedSecret
    }
    
    /// Fetch available models using the Echo endpoint. Non-throwing convenience
    /// for background callers — swallows errors and returns an empty dict.
    /// Use `fetchModelsThrowing` for user-facing validation that needs a real
    /// reason on failure.
    func fetchModels() async -> [String:String] {
        (try? await fetchModelsThrowing()) ?? [:]
    }

    /// Throwing variant — surfaces the actual reason a fetch failed so callers
    /// can show useful UI (invalid URL, server unreachable, etc).
    func fetchModelsThrowing() async throws -> [String:String] {
        // Validate URL with the same allow-list other local services use
        // (localhost + RFC1918 + link-local + .local for HTTP, https anywhere).
        guard let validated = EndpointValidator.validateLocalServiceURL(baseURL) else {
            UserDefaults.standard.set([:], forKey: "availableDrawThingsModels")
            throw DrawThingsError.invalidServerURL
        }

        // Create Echo request
        var request = Data()
        let name = "TestClient".data(using: .utf8)!
        request.append(0x0A) // field 1, wire type 2
        request.append(UInt8(name.count))
        request.append(name)

        // Add gRPC framing
        var grpcMessage = Data()
        grpcMessage.append(0x00) // Not compressed
        grpcMessage.append(contentsOf: withUnsafeBytes(of: UInt32(request.count).bigEndian) { Array($0) })
        grpcMessage.append(request)

        guard let url = URL(string: "\(validated.absoluteString)/ImageGenerationService/Echo") else {
            throw DrawThingsError.invalidServerURL
        }

        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/grpc", forHTTPHeaderField: "Content-Type")
        httpRequest.setValue("trailers", forHTTPHeaderField: "TE")
        httpRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        httpRequest.httpBody = grpcMessage
        httpRequest.timeoutInterval = 30

        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: httpRequest)
        } catch {
            UserDefaults.standard.set([:], forKey: "availableDrawThingsModels")
            throw DrawThingsError.networkError(error.localizedDescription)
        }

        let models = parseModelsFromEchoResponse(data)
        UserDefaults.standard.set(models, forKey: "availableDrawThingsModels")
        return models
    }
    
    /// Parse models from Echo response
    private func parseModelsFromEchoResponse(_ data: Data) -> [String:String] {
        var models: [String:String] = [:]
        var uniqueModels = Set<String>()
        var offset = 5 // Skip gRPC frame header
        
        while offset + 2 <= data.count {
            let tag = data[offset]
            let wireType = tag & 0x07
            let fieldNumber = tag >> 3
            
            if fieldNumber == 2 && wireType == 2 { // Model field
                offset += 1
                if offset < data.count {
                    let length = Int(data[offset])
                    offset += 1
                    
                    if offset + length <= data.count {
                        let modelData = data[offset..<offset + length]
                        if let modelName = String(data: modelData, encoding: .utf8) {
                            // Clean up and format the model name
                            let cleanedName = formatModelName(modelName)
                            if !cleanedName.isEmpty && uniqueModels.insert(cleanedName).inserted {
                                models[modelName] = cleanedName
                                // print("DrawThingsGRPCClientV2: Found model: \(cleanedName)")
                            }
                        }
                        offset += length
                    } else {
                        break
                    }
                } else {
                    break
                }
            } else {
                // Skip unknown fields
                offset += 1
                if wireType == 2 && offset < data.count {
                    let length = Int(data[offset])
                    offset += 1 + length
                } else {
                    break
                }
            }
        }

        // Filter out Clip variants if a non-Clip version exists
        models = filterClipVariants(models)

        // Sort models alphabetically for better organization
        return models
    }

    /// Filter out all Clip models
    private func filterClipVariants(_ models: [String: String]) -> [String: String] {
        var filtered: [String: String] = [:]

        // Filter out any model that contains "clip" in its name
        for (rawName, cleanedName) in models {
            let lowercaseCleaned = cleanedName.lowercased()

            if !lowercaseCleaned.contains("clip") {
                // Not a Clip variant, include it
                filtered[rawName] = cleanedName
            }
            // Otherwise skip it (filter it out)
        }

        return filtered
    }
    
    /// Format model name to be more human-readable and remove duplicates
    private func formatModelName(_ rawName: String) -> String {
        // Filter out LoRa models
        let lowercaseName = rawName.lowercased()
        if lowercaseName.contains("lora") || lowercaseName.contains("loha") || lowercaseName.contains("lycoris") {
            return "" // Return empty string to skip LoRa models
        }
        
        // Remove file extensions
        var name = rawName.replacingOccurrences(of: ".ckpt", with: "")
                         .replacingOccurrences(of: ".safetensors", with: "")
                         .replacingOccurrences(of: ".bin", with: "")
        
        // Extract base model name (remove version numbers and variants at the end)
        // This helps deduplicate models like "model-v1.5", "model-v1.5-fp16", etc.
        if let range = name.range(of: #"-v\d+(\.\d+)?(-[a-z0-9]+)*$"#, options: .regularExpression) {
            let baseName = String(name[..<range.lowerBound])
            let variant = String(name[range.lowerBound...])
            
            // Only keep the main version, not sub-variants
            if variant.contains("-fp16") || variant.contains("-pruned") || variant.contains("-ema") {
                // Skip these variants, just use the base model
                name = baseName + String(variant.prefix(while: { $0 != "-" || $0.isNumber || $0 == "." || $0 == "v" }))
            }
        }
        
        // Clean up underscores and hyphens for readability
        name = name.replacingOccurrences(of: "_", with: " ")
                  .replacingOccurrences(of: "-", with: " ")
        
        // Capitalize first letter of each word
        name = name.split(separator: " ")
                  .map { word in
                      String(word).prefix(1).uppercased() + String(word).dropFirst()
                  }
                  .joined(separator: " ")
        
        // Clean up extra spaces
        name = name.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                  .trimmingCharacters(in: .whitespaces)
        
        return name
    }
    
    /// Create dynamic FlatBuffer configuration
    private func createDynamicFlatBufferConfig(
        width: Int,
        height: Int,
        steps: Int,
        guidanceScale: Float,
        clipSkip: Int,
        seed: Int,
        model: String?
    ) -> Data {
        print("DrawThingsGRPCClientV2: Creating config for \(width)x\(height), \(steps) steps, clip skip \(clipSkip)")
        
        let modelName = UserDefaults.standard.dictionary(forKey: "availableDrawThingsModels")?.first(where: { $0.value as? String == model })?.key as? String
        if modelName != nil {
            print("  Using model: \(String(describing: modelName))")
        }
        
        // Use ProperFlatBufferBuilder to create the configuration
        // If no model specified, use empty string (server will use default)
        let flatBufferData = ProperFlatBufferBuilder.createGenerationConfig(
            width: width,
            height: height,
            seed: seed,
            steps: steps,
            guidanceScale: guidanceScale,
            model: modelName ?? "",
            clipSkip: clipSkip
        )
        
        //print("DrawThingsGRPCClientV2: FlatBuffer userData hex: \(flatBufferData.map { String(format: "%02x", $0) }.joined())")
        
        return flatBufferData
    }
    
    /// Generate image using Draw Things server with proper gRPC streaming
    func generateImage(
        prompt: String,
        negativePrompt: String = "",
        model: String? = nil,
        steps: Int = 20,
        guidanceScale: Float = 7.0,
        width: Int = 1024,
        height: Int = 1024,
        seed: Int? = nil
    ) async throws -> Data? {
        print("DrawThingsGRPCClientV2: Starting image generation")
        print("  Prompt: \(prompt)")
        print("  Steps: \(steps)")
        print("  Size: \(width)x\(height)")
        
        // Build protobuf request manually (matching Python EXACTLY)
        var request = Data()
        
        // Field 5: prompt (string) - CRITICAL: Use field 5, not field 1!
        let promptData = Data(prompt.utf8)
        request.append(0x2A) // (5 << 3) | 2 = field 5, wire type 2 (length-delimited)
        appendVarint(&request, value: UInt64(promptData.count))
        request.append(promptData)
        
        // Field 6: negativePrompt (string) - CRITICAL: Use field 6, not field 2!
        let negativeData = Data(negativePrompt.utf8)
        request.append(0x32) // (6 << 3) | 2 = field 6, wire type 2 (length-delimited)
        appendVarint(&request, value: UInt64(negativeData.count))
        if !negativeData.isEmpty {
            request.append(negativeData)
        }
        
        // Field 7: configuration (bytes) - This is where the FlatBuffer config goes
        // Create proper FlatBuffer config with requested parameters
        let config = createDynamicFlatBufferConfig(
            width: width,
            height: height,
            steps: steps,
            guidanceScale: guidanceScale,
            clipSkip: 2,  // As requested
            seed: seed ?? Int.random(in: 0...Int(UInt32.max)),  // Generate random seed if not provided
            model: model // Use the selected model from the UI
        )
        request.append(0x3A) // (7 << 3) | 2 = field 7, wire type 2 (length-delimited)
        
        // Properly encode the length as varint for protobuf
        appendVarint(&request, value: UInt64(config.count))
        request.append(config)
        
        // Field 10: user (string) - Add user field like Python does
        let userData = Data("AriApp".utf8)
        request.append(0x52) // (10 << 3) | 2 = field 10, wire type 2
        appendVarint(&request, value: UInt64(userData.count))
        request.append(userData)
        
        // Add gRPC framing
        var grpcMessage = Data()
        grpcMessage.append(0x00) // Not compressed
        grpcMessage.append(contentsOf: withUnsafeBytes(of: UInt32(request.count).bigEndian) { Array($0) })
        grpcMessage.append(request)
        
        print("DrawThingsGRPCClientV2: FlatBuffer config size: \(config.count) bytes")
        print("DrawThingsGRPCClientV2: Request size: \(request.count) bytes")
        //print("DrawThingsGRPCClientV2: Using correct field numbers: 5 (prompt), 6 (negative), 7 (config), 10 (user)")
        
        // Create URL request
        guard let url = URL(string: "\(baseURL)/ImageGenerationService/GenerateImage") else {
            throw DrawThingsError.invalidServerURL
        }
        
        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/grpc", forHTTPHeaderField: "Content-Type")
        httpRequest.setValue("trailers", forHTTPHeaderField: "TE")
        httpRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        httpRequest.httpBody = grpcMessage
        httpRequest.timeoutInterval = 120
        
        // Use streaming delegate
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = StreamingDelegate(continuation: continuation)
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            let task = session.dataTask(with: httpRequest)
            task.resume()
        }
    }
    
    /// Parse gRPC error message from response data
    private static func parseGRPCError(from data: Data) -> String? {
        let dataString = String(data: data, encoding: .utf8) ?? ""
        
        // Look for grpc-status and grpc-message headers
        var status: String?
        var message: String?
        
        if dataString.contains("grpc-status:") {
            let lines = dataString.components(separatedBy: .newlines)
            for line in lines {
                if line.hasPrefix("grpc-status:") {
                    status = line.replacingOccurrences(of: "grpc-status:", with: "").trimmingCharacters(in: .whitespaces)
                }
                if line.hasPrefix("grpc-message:") {
                    message = line.replacingOccurrences(of: "grpc-message:", with: "").trimmingCharacters(in: .whitespaces)
                }
            }
        }
        
        if let status = status, let message = message {
            let statusName = DrawThingsGRPCClientV2.getGRPCStatusName(status)
            return "\(statusName) (\(status)): \(message)"
        }
        
        return nil
    }
    
    /// Append a varint-encoded value to data (protobuf encoding)
    private func appendVarint(_ data: inout Data, value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }
    
    /// Get human-readable gRPC status name
    private static func getGRPCStatusName(_ statusCode: String) -> String {
        switch statusCode {
        case "0": return "OK"
        case "1": return "CANCELLED"
        case "2": return "UNKNOWN"
        case "3": return "INVALID_ARGUMENT"
        case "4": return "DEADLINE_EXCEEDED"
        case "5": return "NOT_FOUND"
        case "6": return "ALREADY_EXISTS"
        case "7": return "PERMISSION_DENIED"
        case "8": return "RESOURCE_EXHAUSTED"
        case "9": return "FAILED_PRECONDITION"
        case "10": return "ABORTED"
        case "11": return "OUT_OF_RANGE"
        case "12": return "UNIMPLEMENTED"
        case "13": return "INTERNAL"
        case "14": return "UNAVAILABLE"
        case "15": return "DATA_LOSS"
        case "16": return "UNAUTHENTICATED"
        default: return "UNKNOWN_STATUS"
        }
    }
    
    /// Convert Draw Things raw image data to PNG
    func convertDrawThingsImageToPNG(_ rawData: Data) -> Data? {
        // Check for Draw Things header (68 bytes)
        guard rawData.count >= 68 else {
            print("DrawThingsGRPCClientV2: Data too small for header")
            return nil
        }
        
        let header = rawData.prefix(68).withUnsafeBytes { buffer in
            Array(buffer.bindMemory(to: UInt32.self))
        }
        
        let width = Int(header[6])
        let height = Int(header[7])
        let channels = Int(header[8])
        
        print("DrawThingsGRPCClientV2: Converting image \(width)x\(height)x\(channels)")
        
        let expectedSize = 68 + (width * height * channels * 2)
        guard rawData.count == expectedSize else {
            print("DrawThingsGRPCClientV2: Size mismatch. Expected: \(expectedSize), Got: \(rawData.count)")
            return nil
        }
        
        // Extract and convert pixel data
        let pixelData = rawData.dropFirst(68)
        
        guard let rgbData = decodeFloat16ToRGB(Data(pixelData), width: width, height: height, channels: channels) else {
            print("DrawThingsGRPCClientV2: Failed to convert float16 to RGB")
            return nil
        }
        
        // Convert to PNG
        return convertRGBToPNG(rgbData, width: width, height: height)
    }
    
    private func convertRGBToPNG(_ rgbData: Data, width: Int, height: Int) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.none.rawValue
        
        guard let provider = CGDataProvider(data: rgbData as CFData) else {
            print("DrawThingsGRPCClientV2: Failed to create data provider")
            return nil
        }
        
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 24,
            bytesPerRow: width * 3,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            print("DrawThingsGRPCClientV2: Failed to create CGImage")
            return nil
        }
        
        // Convert to PNG data
        guard let mutableData = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                mutableData,
                UTType.png.identifier as CFString,
                1,
                nil
              ) else {
            print("DrawThingsGRPCClientV2: Failed to create destination")
            return nil
        }
        
        CGImageDestinationAddImage(destination, cgImage, nil)
        
        guard CGImageDestinationFinalize(destination) else {
            print("DrawThingsGRPCClientV2: Failed to finalize PNG")
            return nil
        }
        
        return mutableData as Data
    }
    
    private func decodeFloat16ToRGB(_ data: Data, width: Int, height: Int, channels: Int) -> Data? {
        var rgbData = Data()
        rgbData.reserveCapacity(width * height * channels)
        
        for i in stride(from: 0, to: data.count, by: 2) {
            guard i + 1 < data.count else { break }
            
            let b1 = data[data.startIndex + i]
            let b2 = data[data.startIndex + i + 1]
            let uint16 = UInt16(b1) | (UInt16(b2) << 8)
            
            // Float16 to float32
            let sign = (uint16 >> 15) & 0x1
            let exp = (uint16 >> 10) & 0x1F
            let frac = uint16 & 0x3FF
            
            var f32: Float
            if exp == 0 {
                f32 = frac == 0 ? 0 : Float(frac) / 1024.0 * pow(2.0, -14.0)
            } else if exp == 31 {
                f32 = frac == 0 ? Float.infinity : 0
            } else {
                f32 = (1.0 + Float(frac) / 1024.0) * pow(2.0, Float(exp) - 15.0)
            }
            if sign == 1 { f32 = -f32 }
            
            // Convert [-1, 1] to [0, 255]
            let rgb = UInt8(min(255, max(0, Int((f32 + 1.0) * 127.5))))
            rgbData.append(rgb)
        }
        
        return rgbData
    }
    
    // Streaming delegate to handle gRPC response
    private class StreamingDelegate: NSObject, URLSessionDataDelegate {
        var accumulator = Data()
        let continuation: CheckedContinuation<Data?, Error>
        var hasResponded = false
        
        init(continuation: CheckedContinuation<Data?, Error>) {
            self.continuation = continuation
        }
        
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            accumulator.append(data)
        }
        
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard !hasResponded else { return }
            hasResponded = true
            
            if let error = error {
                continuation.resume(throwing: error)
                return
            }
            
            print("DrawThingsGRPCClientV2: Total data received: \(accumulator.count) bytes")
            
            // Check for error response
            if accumulator.count < 100 {
                print("DrawThingsGRPCClientV2: Response too small, likely an error")
                
                // Parse gRPC error message
                if let errorMessage = DrawThingsGRPCClientV2.parseGRPCError(from: accumulator) {
                    print("DrawThingsGRPCClientV2: Server error: \(errorMessage)")
                } else {
                    print("DrawThingsGRPCClientV2: Unknown error format")
                }
                
                continuation.resume(returning: nil)
                return
            }
            
            // Process gRPC frames to find image
            var offset = 0
            while offset + 5 <= accumulator.count {
                let msgLen = (UInt32(accumulator[offset + 1]) << 24) |
                             (UInt32(accumulator[offset + 2]) << 16) |
                             (UInt32(accumulator[offset + 3]) << 8) |
                             UInt32(accumulator[offset + 4])
                
                guard offset + 5 + Int(msgLen) <= accumulator.count else { break }
                
                if msgLen > 1500000 { // Looking for ~1.5MB image message
                    print("DrawThingsGRPCClientV2: Found large message: \(msgLen) bytes")
                    
                    let msgData = accumulator[(offset + 5)..<(offset + 5 + Int(msgLen))]
                    
                    // Parse protobuf to extract image
                    if msgData.count > 0 && msgData[msgData.startIndex] == 0x0A {
                        // Field 1 with tag 0x0A
                        var imgOffset = 1
                        
                        // Parse varint length
                        var imgLen = 0
                        var shift = 0
                        while imgOffset < msgData.count {
                            let b = msgData[msgData.startIndex + imgOffset]
                            imgOffset += 1
                            imgLen |= Int(b & 0x7F) << shift
                            if (b & 0x80) == 0 { break }
                            shift += 7
                        }
                        
                        print("DrawThingsGRPCClientV2: Image data length: \(imgLen)")
                        
                        // Extract image data (with Draw Things header)
                        let imageData = msgData[msgData.startIndex + imgOffset..<msgData.startIndex + imgOffset + imgLen]
                        
                        // Return the raw image data (includes 68-byte header and float16 pixels)
                        continuation.resume(returning: Data(imageData))
                        return
                    }
                }
                
                offset += 5 + Int(msgLen)
            }
            
            print("DrawThingsGRPCClientV2: No image found in response")
            continuation.resume(returning: nil)
        }
    }
}

// Use the DrawThingsError from DrawThingsGRPCClient.swift
