//
//  LlamaMultimodal.swift
//  Ari
//
//  Native llama.cpp multimodal/vision support using mtmd APIs
//  Supports Gemma 3, LLaVA, and other vision models through CLIP encoder
//
//  This uses llama.cpp's built-in multimodal support (no MLX required)
//

import Foundation
import SwiftUI
import llama
import llama.mtmd
import llama.clip
import Accelerate
import CoreImage

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Multimodal Context

/// Wrapper for llama.cpp's multimodal context (mtmd)
/// Handles CLIP image encoding for vision language models
public class MultimodalContext: @unchecked Sendable {

    private var mtmdContext: OpaquePointer?
    private var modelContext: OpaquePointer?

    public var isLoaded: Bool { mtmdContext != nil }

    /// Initialize multimodal context from mmproj file
    /// - Parameters:
    ///   - mmprojPath: Path to the multimodal projection file (.gguf)
    ///   - model: Pointer to the loaded llama model
    ///   - useGPU: Whether to use GPU acceleration (Metal)
    ///   - threads: Number of threads for processing
    public init?(mmprojPath: String, model: OpaquePointer, useGPU: Bool = true, threads: Int32 = 4) {
        var params = mtmd_context_params_default()
        params.use_gpu = useGPU
        params.n_threads = threads

        guard let ctx = mtmd_init_from_file(mmprojPath, model, params) else {
            print("❌ Failed to load mmproj file: \(mmprojPath)")
            return nil
        }

        self.mtmdContext = ctx
        print("✅ Multimodal context loaded from: \(mmprojPath)")
    }

    deinit {
        if let ctx = mtmdContext {
            mtmd_free(ctx)
        }
    }

    // MARK: - Image Processing

    /// Create a bitmap from image data for multimodal processing
    /// - Parameter imageData: JPEG or PNG image data
    /// - Returns: Tuple of (bitmap pointer, width, height) or nil on failure
    public func createBitmap(from imageData: Data) -> (bitmap: OpaquePointer, width: Int, height: Int)? {
        guard let (bytes, width, height) = imageDataToRGBBytes(imageData: imageData) else {
            print("❌ Failed to convert image to RGB bytes")
            return nil
        }

        defer {
            bytes.deallocate()
        }

        guard let bitmap = mtmd_bitmap_init(UInt32(width), UInt32(height), bytes.assumingMemoryBound(to: UInt8.self)) else {
            print("❌ Failed to create mtmd bitmap")
            return nil
        }

        return (bitmap, width, height)
    }

    /// Tokenize text with image for multimodal processing
    /// - Parameters:
    ///   - text: The text prompt
    ///   - bitmap: The image bitmap from createBitmap
    /// - Returns: Chunks ready for processing, or nil on failure
    public func tokenize(text: String, bitmap: OpaquePointer) -> OpaquePointer? {
        guard let ctx = mtmdContext else { return nil }

        // Get the default image marker
        let marker = String(cString: mtmd_default_marker())

        // Format text with image marker
        let formattedText = "    \(marker)    \(text)"

        // Create input text struct
        var inputText = mtmd_input_text(
            text: formattedText.withCString { strdup($0) },
            add_special: true,
            parse_special: true
        )

        defer {
            free(UnsafeMutablePointer(mutating: inputText.text))
        }

        // Create chunks output
        guard let chunks = mtmd_input_chunks_init() else {
            print("❌ Failed to create input chunks")
            return nil
        }

        // Create array of bitmap pointers
        var bitmapPtr: OpaquePointer? = bitmap

        let result = withUnsafePointer(to: &inputText) { textPtr in
            withUnsafeMutablePointer(to: &bitmapPtr) { bitmapPtrPtr in
                mtmd_tokenize(ctx, chunks, textPtr, bitmapPtrPtr, 1)
            }
        }

        if result != 0 {
            print("❌ Failed to tokenize multimodal input: \(result)")
            mtmd_input_chunks_free(chunks)
            return nil
        }

        return chunks
    }

    /// Encode image chunks into embeddings (legacy method - use evalChunks instead)
    /// - Parameter chunks: The tokenized chunks from tokenize()
    /// - Returns: true on success
    public func encode(chunks: OpaquePointer) -> Bool {
        guard let ctx = mtmdContext else { return false }

        let nChunks = mtmd_input_chunks_size(chunks)

        for i in 0..<nChunks {
            let chunk = mtmd_input_chunks_get(chunks, i)
            let chunkType = mtmd_input_chunk_get_type(chunk)

            if chunkType == MTMD_INPUT_CHUNK_TYPE_IMAGE {
                let imageTokens = mtmd_input_chunk_get_tokens_image(chunk)
                if mtmd_encode(ctx, imageTokens) != 0 {
                    print("❌ Failed to encode image chunk \(i)")
                    return false
                }
            }
        }

        return true
    }

    /// Evaluate chunks by manually processing text and image chunks
    /// This is the correct way to process multimodal input - it:
    /// 1. Runs llama_decode() on text chunks
    /// 2. Runs mtmd_encode_chunk() on image chunks, then feeds embeddings to llama_decode()
    /// - Parameters:
    ///   - chunks: The tokenized chunks from tokenize()
    ///   - llamaContext: The llama context for text generation
    ///   - position: Current position in the context
    ///   - batchSize: Batch size for processing
    /// - Returns: New position after processing, or -1 on failure
    public func evalChunks(chunks: OpaquePointer, llamaContext: OpaquePointer, position: Int32, batchSize: Int32 = 512) -> Int32 {
        guard let ctx = mtmdContext else { return -1 }

        let nChunks = mtmd_input_chunks_size(chunks)
        var currentPos = position

        print("📦 Processing \(nChunks) chunks starting at position \(position)")

        for i in 0..<nChunks {
            guard let chunk = mtmd_input_chunks_get(chunks, i) else {
                print("❌ Failed to get chunk \(i)")
                return -1
            }

            let chunkType = mtmd_input_chunk_get_type(chunk)
            let nTokens = mtmd_input_chunk_get_n_tokens(chunk)

            print("  Chunk \(i): type=\(chunkType.rawValue), tokens=\(nTokens)")

            if chunkType == MTMD_INPUT_CHUNK_TYPE_TEXT {
                // Process text chunk - decode tokens directly
                var nTokensOut: Int = 0
                guard let tokensPtr = mtmd_input_chunk_get_tokens_text(chunk, &nTokensOut) else {
                    print("❌ Failed to get text tokens for chunk \(i)")
                    return -1
                }

                print("  📝 Text chunk with \(nTokensOut) tokens")

                // Process tokens in batches
                var tokenIdx = 0
                while tokenIdx < nTokensOut {
                    let batchTokens = min(Int(batchSize), nTokensOut - tokenIdx)

                    // Create batch for text tokens
                    var batch = llama_batch_init(Int32(batchTokens), 0, 1)
                    defer { llama_batch_free(batch) }

                    for j in 0..<batchTokens {
                        let token = tokensPtr[tokenIdx + j]
                        let isLast = (tokenIdx + j == nTokensOut - 1) && (i == nChunks - 1)
                        batch.token[j] = token
                        batch.pos[j] = currentPos + Int32(tokenIdx + j)
                        batch.n_seq_id[j] = 1
                        batch.seq_id[j]![0] = 0
                        batch.logits[j] = isLast ? 1 : 0
                    }
                    batch.n_tokens = Int32(batchTokens)

                    if llama_decode(llamaContext, batch) != 0 {
                        print("❌ Failed to decode text batch at position \(currentPos)")
                        return -1
                    }

                    tokenIdx += batchTokens
                }

                currentPos += Int32(nTokensOut)

            } else if chunkType == MTMD_INPUT_CHUNK_TYPE_IMAGE {
                // Process image chunk - encode through CLIP then feed embeddings
                print("  🖼️ Image chunk with \(nTokens) tokens")

                // Encode the image chunk to get embeddings
                if mtmd_encode_chunk(ctx, chunk) != 0 {
                    print("❌ Failed to encode image chunk \(i)")
                    return -1
                }

                // Get the output embeddings
                guard let embeddings = mtmd_get_output_embd(ctx) else {
                    print("❌ Failed to get embeddings for image chunk \(i)")
                    return -1
                }

                // Get embedding dimension from the model
                let nEmbd = llama_model_n_embd(llama_get_model(llamaContext))
                let numImageTokens = Int(nTokens)

                print("  📊 Got \(numImageTokens) image embeddings of dimension \(nEmbd)")

                // Process embeddings in batches
                var embIdx = 0
                while embIdx < numImageTokens {
                    let batchEmbs = min(Int(batchSize), numImageTokens - embIdx)

                    // Create batch for embeddings (with embd instead of tokens)
                    var batch = llama_batch_init(Int32(batchEmbs), Int32(nEmbd), 1)
                    defer { llama_batch_free(batch) }

                    // Copy embeddings to batch
                    for j in 0..<batchEmbs {
                        let srcOffset = (embIdx + j) * Int(nEmbd)
                        let dstOffset = j * Int(nEmbd)

                        // Copy embedding vector
                        for k in 0..<Int(nEmbd) {
                            batch.embd[dstOffset + k] = embeddings[srcOffset + k]
                        }

                        batch.pos[j] = currentPos + Int32(embIdx + j)
                        batch.n_seq_id[j] = 1
                        batch.seq_id[j]![0] = 0
                        // Set logits=1 for the last token of the last chunk
                        let isLast = (embIdx + j == numImageTokens - 1) && (i == nChunks - 1)
                        batch.logits[j] = isLast ? 1 : 0
                    }
                    batch.n_tokens = Int32(batchEmbs)

                    if llama_decode(llamaContext, batch) != 0 {
                        print("❌ Failed to decode embedding batch at position \(currentPos)")
                        return -1
                    }

                    embIdx += batchEmbs
                }

                currentPos += Int32(numImageTokens)

            } else if chunkType == MTMD_INPUT_CHUNK_TYPE_AUDIO {
                print("  🔊 Audio chunk (not supported yet)")
                // Skip audio chunks for now
                currentPos += Int32(nTokens)
            }
        }

        print("✅ Finished processing chunks, new position: \(currentPos)")
        return currentPos
    }

    /// Get the output embeddings after encoding
    /// - Returns: Pointer to float embeddings, or nil
    public func getEmbeddings() -> UnsafeMutablePointer<Float>? {
        guard let ctx = mtmdContext else { return nil }
        return mtmd_get_output_embd(ctx)
    }

    /// Free chunks after processing
    public func freeChunks(_ chunks: OpaquePointer) {
        mtmd_input_chunks_free(chunks)
    }

    /// Free a bitmap after processing
    public func freeBitmap(_ bitmap: OpaquePointer) {
        mtmd_bitmap_free(bitmap)
    }
}

// MARK: - Image Conversion Utilities

/// Convert image data to RGB bytes for llama.cpp multimodal processing
/// Uses CoreImage and Accelerate for efficient conversion
private func imageDataToRGBBytes(imageData: Data) -> (bytes: UnsafeMutableRawPointer, width: Int, height: Int)? {
    let context = CIContext()

    guard let ciImage = CIImage(data: imageData) else {
        print("❌ Failed to create CIImage from data")
        return nil
    }

    guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else {
        print("❌ Failed to create CGImage")
        return nil
    }

    let width = cgImage.width
    let height = cgImage.height

    // Create RGB format (no alpha)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
        return nil
    }

    var format = vImage_CGImageFormat(
        bitsPerComponent: 8,
        bitsPerPixel: 8 * 3,
        colorSpace: Unmanaged.passRetained(colorSpace),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
        version: 0,
        decode: nil,
        renderingIntent: .defaultIntent
    )

    var sourceBuffer = vImage_Buffer()
    let error = vImageBuffer_InitWithCGImage(
        &sourceBuffer,
        &format,
        nil,
        cgImage,
        vImage_Flags(kvImageNoFlags)
    )

    if error != kvImageNoError {
        // Fallback: Convert via RGBA then strip alpha
        return imageDataToRGBBytesFallback(cgImage: cgImage)
    }

    defer {
        free(sourceBuffer.data)
    }

    // Allocate result buffer
    let byteCount = width * height * 3
    let result = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<UInt8>.alignment)

    // Copy RGB data
    memcpy(result, sourceBuffer.data, byteCount)

    return (result, width, height)
}

/// Fallback RGB conversion using manual pixel processing
private func imageDataToRGBBytesFallback(cgImage: CGImage) -> (bytes: UnsafeMutableRawPointer, width: Int, height: Int)? {
    let width = cgImage.width
    let height = cgImage.height

    // Create RGBA buffer first
    let bytesPerPixel = 4
    let bytesPerRow = width * bytesPerPixel
    let totalBytes = bytesPerRow * height

    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
        return nil
    }

    let rgbaData = UnsafeMutablePointer<UInt8>.allocate(capacity: totalBytes)
    defer { rgbaData.deallocate() }

    guard let context = CGContext(
        data: rgbaData,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }

    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    // Convert RGBA to RGB
    let rgbByteCount = width * height * 3
    let rgbData = UnsafeMutableRawPointer.allocate(byteCount: rgbByteCount, alignment: MemoryLayout<UInt8>.alignment)
    let rgbBytes = rgbData.assumingMemoryBound(to: UInt8.self)

    var rgbIndex = 0
    for i in stride(from: 0, to: totalBytes, by: 4) {
        rgbBytes[rgbIndex] = rgbaData[i]       // R
        rgbBytes[rgbIndex + 1] = rgbaData[i + 1] // G
        rgbBytes[rgbIndex + 2] = rgbaData[i + 2] // B
        rgbIndex += 3
    }

    return (rgbData, width, height)
}

// MARK: - Multimodal Manager

/// Manager for multimodal/vision processing with llama.cpp
@MainActor
public class LlamaMultimodalManager: ObservableObject {

    public static let shared = LlamaMultimodalManager()

    @Published public var isProcessing = false
    @Published public var currentMmprojPath: String?
    @Published public var downloadedMmproj: [String] = []
    @Published public var downloadProgress: [String: Double] = [:]
    @Published public var modelMmprojAssociations: [String: String] = [:]  // modelName -> mmprojName

    private var multimodalContext: MultimodalContext?

    // UserDefaults keys
    private let selectedMmprojKey = "SelectedMmprojFile"
    private let downloadedMmprojKey = "DownloadedMmprojFiles"
    private let modelMmprojAssociationsKey = "ModelMmprojAssociations"

    private init() {
        loadDownloadedMmproj()
        loadModelAssociations()
    }

    // MARK: - Model-mmproj Association

    private func loadModelAssociations() {
        if let saved = UserDefaults.standard.dictionary(forKey: modelMmprojAssociationsKey) as? [String: String] {
            modelMmprojAssociations = saved
        }
    }

    private func saveModelAssociations() {
        UserDefaults.standard.set(modelMmprojAssociations, forKey: modelMmprojAssociationsKey)
    }

    /// Associate an mmproj with a local model
    /// - Parameters:
    ///   - mmprojName: Name of the mmproj file (without .gguf extension)
    ///   - modelName: Name of the local model (without path, e.g., "gemma-3-4b-it-Q4_K_M.gguf")
    public func associateMmproj(_ mmprojName: String, withModel modelName: String) {
        modelMmprojAssociations[modelName] = mmprojName
        saveModelAssociations()
        print("✅ Associated mmproj '\(mmprojName)' with model '\(modelName)'")

        // If this model is currently selected, immediately load the new mmproj
        let currentLocalModel = UserDefaults.standard.string(forKey: "SelectedLocalModel") ?? ""
        if currentLocalModel == modelName {
            let path = mmprojDirectory().appendingPathComponent("\(mmprojName).gguf").path
            if FileManager.default.fileExists(atPath: path) {
                selectMmproj(path)
                print("🔄 Immediately loaded mmproj '\(mmprojName)' for currently active model '\(modelName)'")
            }
        }
    }

    /// Remove mmproj association for a model
    public func removeAssociation(forModel modelName: String) {
        modelMmprojAssociations.removeValue(forKey: modelName)
        saveModelAssociations()

        // If this model is currently selected, clear the mmproj
        let currentLocalModel = UserDefaults.standard.string(forKey: "SelectedLocalModel") ?? ""
        if currentLocalModel == modelName {
            currentMmprojPath = nil
            multimodalContext = nil
            UserDefaults.standard.removeObject(forKey: selectedMmprojKey)
            print("🔄 Cleared mmproj for currently active model '\(modelName)'")
        }
    }

    /// Get the associated mmproj name for a model
    public func getAssociatedMmproj(forModel modelName: String) -> String? {
        return modelMmprojAssociations[modelName]
    }

    /// Auto-select the appropriate mmproj for a model
    /// Returns true if an mmproj was selected, false if none available
    @discardableResult
    public func autoSelectMmproj(forModel modelName: String) -> Bool {
        // First check for explicit association
        if let associatedMmproj = modelMmprojAssociations[modelName] {
            let path = mmprojDirectory().appendingPathComponent("\(associatedMmproj).gguf").path
            if FileManager.default.fileExists(atPath: path) {
                selectMmproj(path)
                print("🔄 Auto-selected associated mmproj '\(associatedMmproj)' for model '\(modelName)'")
                return true
            }
        }

        // Try to auto-detect based on model name patterns
        if let detectedMmproj = detectCompatibleMmproj(forModel: modelName) {
            let path = mmprojDirectory().appendingPathComponent("\(detectedMmproj).gguf").path
            if FileManager.default.fileExists(atPath: path) {
                selectMmproj(path)
                print("🔄 Auto-detected mmproj '\(detectedMmproj)' for model '\(modelName)'")
                return true
            }
        }

        return false
    }

    /// Detect compatible mmproj based on model name patterns
    private func detectCompatibleMmproj(forModel modelName: String) -> String? {
        let lowerName = modelName.lowercased()

        // Gemma 3 models
        if lowerName.contains("gemma-3-4b") || lowerName.contains("gemma3-4b") {
            if downloadedMmproj.contains("gemma-3-4b-mmproj") {
                return "gemma-3-4b-mmproj"
            }
        }
        if lowerName.contains("gemma-3-12b") || lowerName.contains("gemma3-12b") {
            if downloadedMmproj.contains("gemma-3-12b-mmproj") {
                return "gemma-3-12b-mmproj"
            }
        }
        if lowerName.contains("gemma-3-27b") || lowerName.contains("gemma3-27b") {
            if downloadedMmproj.contains("gemma-3-27b-mmproj") {
                return "gemma-3-27b-mmproj"
            }
        }

        // LLaVA models
        if lowerName.contains("llava") {
            if lowerName.contains("13b") && downloadedMmproj.contains("llava-v1.5-13b-mmproj") {
                return "llava-v1.5-13b-mmproj"
            }
            if downloadedMmproj.contains("llava-v1.5-7b-mmproj") {
                return "llava-v1.5-7b-mmproj"
            }
        }

        return nil
    }

    /// Get list of downloaded mmproj names suitable for a model (for UI picker)
    public func compatibleMmprojList(forModel modelName: String) -> [String] {
        let lowerName = modelName.lowercased()
        var compatible: [String] = []

        for mmproj in downloadedMmproj {
            let lowerMmproj = mmproj.lowercased()

            // Gemma 3 models work with Gemma 3 mmproj
            if (lowerName.contains("gemma-3") || lowerName.contains("gemma3")) &&
               lowerMmproj.contains("gemma-3") {
                compatible.append(mmproj)
            }
            // LLaVA models work with LLaVA mmproj
            else if lowerName.contains("llava") && lowerMmproj.contains("llava") {
                compatible.append(mmproj)
            }
        }

        // If no compatible found, return all downloaded (user might know better)
        return compatible.isEmpty ? downloadedMmproj : compatible
    }

    // MARK: - mmproj Management

    /// Available mmproj files for different vision models
    /// Using public repositories that don't require authentication (unsloth)
    public static let availableMmproj: [(name: String, url: String, modelFamily: String)] = [
        ("gemma-3-4b-mmproj", "https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/main/mmproj-F16.gguf", "Gemma 3"),
        ("gemma-3-12b-mmproj", "https://huggingface.co/unsloth/gemma-3-12b-it-GGUF/resolve/main/mmproj-F16.gguf", "Gemma 3"),
        ("gemma-3-27b-mmproj", "https://huggingface.co/unsloth/gemma-3-27b-it-GGUF/resolve/main/mmproj-BF16.gguf", "Gemma 3"),
        ("llava-v1.5-7b-mmproj", "https://huggingface.co/mys/ggml_llava-v1.5-7b/resolve/main/mmproj-model-f16.gguf", "LLaVA"),
        ("llava-v1.5-13b-mmproj", "https://huggingface.co/mys/ggml_llava-v1.5-13b/resolve/main/mmproj-model-f16.gguf", "LLaVA"),
    ]

    private func loadDownloadedMmproj() {
        if let saved = UserDefaults.standard.stringArray(forKey: downloadedMmprojKey) {
            downloadedMmproj = saved
        }
        currentMmprojPath = UserDefaults.standard.string(forKey: selectedMmprojKey)
    }

    private func saveDownloadedMmproj() {
        UserDefaults.standard.set(downloadedMmproj, forKey: downloadedMmprojKey)
    }

    public func selectMmproj(_ path: String) {
        currentMmprojPath = path
        UserDefaults.standard.set(path, forKey: selectedMmprojKey)
        // Reset context so it gets reloaded with new mmproj
        multimodalContext = nil
    }

    /// Get the documents directory path for mmproj files
    public func mmprojDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let mmprojDir = docs.appendingPathComponent("mmproj")
        try? FileManager.default.createDirectory(at: mmprojDir, withIntermediateDirectories: true)
        return mmprojDir
    }

    /// Check if an mmproj file is downloaded
    public func isMmprojDownloaded(_ name: String) -> Bool {
        let path = mmprojDirectory().appendingPathComponent("\(name).gguf")
        return FileManager.default.fileExists(atPath: path.path)
    }

    /// Download an mmproj file with progress tracking
    public func downloadMmproj(name: String, url: String) async throws {
        guard let downloadURL = URL(string: url) else {
            throw MultimodalError.invalidURL
        }

        let destinationURL = mmprojDirectory().appendingPathComponent("\(name).gguf")

        // Check if already exists and is valid
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            // Validate existing file
            if isValidGGUF(at: destinationURL) {
                if !downloadedMmproj.contains(name) {
                    downloadedMmproj.append(name)
                    saveDownloadedMmproj()
                }
                return
            } else {
                // Invalid file, delete and re-download
                print("⚠️ Existing mmproj file is invalid, re-downloading: \(name)")
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        await MainActor.run {
            downloadProgress[name] = 0
        }

        // Use URLSessionDownloadTask with delegate for progress tracking
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let delegate = MmprojDownloadDelegate(
                name: name,
                destinationURL: destinationURL,
                progressHandler: { [weak self] progress in
                    Task { @MainActor in
                        self?.downloadProgress[name] = progress
                    }
                },
                completionHandler: { [weak self] result in
                    Task { @MainActor in
                        self?.downloadProgress.removeValue(forKey: name)

                        switch result {
                        case .success:
                            if self?.downloadedMmproj.contains(name) == false {
                                self?.downloadedMmproj.append(name)
                                self?.saveDownloadedMmproj()
                            }
                            print("✅ Downloaded mmproj: \(name)")
                            continuation.resume()
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                },
                validateGGUF: { [weak self] url in
                    self?.isValidGGUF(at: url) ?? false
                }
            )

            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: downloadURL)
            delegate.session = session
            task.resume()
        }
    }

    /// Check if a file is a valid GGUF file by checking its magic bytes
    private func isValidGGUF(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }

        // Read first 4 bytes and check for GGUF magic
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else {
            return false
        }

        // GGUF magic bytes: "GGUF" (0x47 0x47 0x55 0x46)
        let magic = String(data: data, encoding: .ascii)
        return magic == "GGUF"
    }

    /// Delete an mmproj file
    public func deleteMmproj(_ name: String) {
        let path = mmprojDirectory().appendingPathComponent("\(name).gguf")
        try? FileManager.default.removeItem(at: path)
        downloadedMmproj.removeAll { $0 == name }
        saveDownloadedMmproj()

        // Remove associations from any models that had this mmproj assigned
        let modelsToUpdate = modelMmprojAssociations.filter { $0.value == name }.map { $0.key }
        for modelName in modelsToUpdate {
            modelMmprojAssociations.removeValue(forKey: modelName)
        }
        if !modelsToUpdate.isEmpty {
            saveModelAssociations()
            print("🗑️ Removed mmproj association from models: \(modelsToUpdate)")
        }

        // Always clear multimodal context if the deleted mmproj was in use
        if currentMmprojPath?.contains(name) == true {
            currentMmprojPath = nil
            UserDefaults.standard.removeObject(forKey: selectedMmprojKey)
        }
        // Always clear the loaded context to ensure vision is disabled
        multimodalContext = nil
    }

    /// Refresh the list of downloaded mmproj files by scanning the directory
    public func refreshMmprojList() {
        let dir = mmprojDirectory()
        do {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let mmprojFiles = files.filter { $0.pathExtension == "gguf" }
                .map { $0.deletingPathExtension().lastPathComponent }

            // Merge with existing list (in case UserDefaults has entries we don't have files for)
            var updated = Set(downloadedMmproj)
            for file in mmprojFiles {
                updated.insert(file)
            }
            downloadedMmproj = Array(updated).sorted()
            saveDownloadedMmproj()
            print("🔄 Refreshed mmproj list: \(downloadedMmproj)")
        } catch {
            print("❌ Failed to refresh mmproj list: \(error)")
        }
    }

    // MARK: - Context Management

    /// Initialize multimodal context for a model
    public func initializeContext(model: OpaquePointer, mmprojPath: String? = nil) -> Bool {
        let path = mmprojPath ?? currentMmprojPath

        guard let mmprojPath = path else {
            print("❌ No mmproj file selected")
            return false
        }

        multimodalContext = MultimodalContext(
            mmprojPath: mmprojPath,
            model: model,
            useGPU: true,
            threads: Int32(ProcessInfo.processInfo.activeProcessorCount)
        )

        return multimodalContext != nil
    }

    /// Check if multimodal is ready
    public var isReady: Bool {
        multimodalContext?.isLoaded ?? false
    }

    // MARK: - Image Processing

    #if os(iOS)
    /// Process an image with a text prompt
    public func processImage(_ image: UIImage, prompt: String, model: OpaquePointer, context: OpaquePointer) async throws -> String {
        guard let imageData = image.jpegData(compressionQuality: 0.9) else {
            throw MultimodalError.invalidImageData
        }
        return try await processImageData(imageData, prompt: prompt, model: model, context: context)
    }
    #endif

    #if os(macOS)
    /// Process an image with a text prompt
    public func processImage(_ image: NSImage, prompt: String, model: OpaquePointer, context: OpaquePointer) async throws -> String {
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let imageData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else {
            throw MultimodalError.invalidImageData
        }
        return try await processImageData(imageData, prompt: prompt, model: model, context: context)
    }
    #endif

    /// Process image data with prompt
    private func processImageData(_ imageData: Data, prompt: String, model: OpaquePointer, context: OpaquePointer) async throws -> String {
        guard let mmCtx = multimodalContext else {
            throw MultimodalError.contextNotInitialized
        }

        isProcessing = true
        defer { isProcessing = false }

        // Create bitmap from image
        guard let (bitmap, width, height) = mmCtx.createBitmap(from: imageData) else {
            throw MultimodalError.bitmapCreationFailed
        }
        defer { mmCtx.freeBitmap(bitmap) }

        print("📷 Created bitmap: \(width)x\(height)")

        // Tokenize with image
        guard let chunks = mmCtx.tokenize(text: prompt, bitmap: bitmap) else {
            throw MultimodalError.tokenizationFailed
        }
        defer { mmCtx.freeChunks(chunks) }

        // Encode image
        guard mmCtx.encode(chunks: chunks) else {
            throw MultimodalError.encodingFailed
        }

        // The actual LLM inference would happen here using the encoded embeddings
        // This integrates with the existing LLM.swift respond() flow

        return "Image processed successfully"
    }
}

// MARK: - Errors

public enum MultimodalError: LocalizedError {
    case invalidURL
    case invalidImageData
    case contextNotInitialized
    case bitmapCreationFailed
    case tokenizationFailed
    case encodingFailed
    case mmprojNotFound
    case downloadFailed(statusCode: Int)
    case invalidGGUFFile

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid download URL"
        case .invalidImageData:
            return "Could not convert image to valid data format"
        case .contextNotInitialized:
            return "Multimodal context not initialized. Load an mmproj file first."
        case .bitmapCreationFailed:
            return "Failed to create image bitmap for processing"
        case .tokenizationFailed:
            return "Failed to tokenize image and text"
        case .encodingFailed:
            return "Failed to encode image through CLIP"
        case .mmprojNotFound:
            return "No mmproj file found. Download one for your vision model."
        case .downloadFailed(let statusCode):
            return "Download failed with HTTP status \(statusCode). The model may require authentication."
        case .invalidGGUFFile:
            return "Downloaded file is not a valid GGUF model file. The download may have failed or the URL may be incorrect."
        }
    }
}

// MARK: - mmproj List View (macOS)

/// Inline list view for mmproj files (used in ModelManagementView on macOS)
public struct MmprojListView: View {
    @ObservedObject private var manager = LlamaMultimodalManager.shared
    @State private var showingDeleteAlert = false
    @State private var mmprojToDelete: String?
    @State private var downloadError: String?
    @State private var showingError = false

    public init() {}

    public var body: some View {
        VStack(spacing: 8) {
            // Info if empty
            if manager.downloadedMmproj.isEmpty && LlamaMultimodalManager.availableMmproj.allSatisfy({ !manager.isMmprojDownloaded($0.name) }) {
                HStack {
                    Image(systemName: "info.circle")
                        .foregroundColor(.secondary)
                    Text("Download an mmproj file to enable vision for local models")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }

            // Downloaded mmproj
            ForEach(manager.downloadedMmproj, id: \.self) { name in
                downloadedRow(name)
            }

            // Available to download
            ForEach(LlamaMultimodalManager.availableMmproj.filter { !manager.isMmprojDownloaded($0.name) }, id: \.name) { mmproj in
                availableRow(mmproj)
            }
        }
        .alert("Delete mmproj", isPresented: $showingDeleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if let name = mmprojToDelete {
                    manager.deleteMmproj(name)
                }
            }
        } message: {
            if let name = mmprojToDelete {
                Text("Delete \(name)?")
            }
        }
        .alert("Error", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            if let error = downloadError {
                Text(error)
            }
        }
    }

    private func downloadedRow(_ name: String) -> some View {
        let isSelected = manager.currentMmprojPath?.contains(name) ?? false
        let modelFamily = LlamaMultimodalManager.availableMmproj.first { $0.name == name }?.modelFamily ?? ""

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(.body, design: .default))
                        .fontWeight(.medium)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                    }
                }
                Text(modelFamily)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()

            Button(role: .destructive) {
                mmprojToDelete = name
                showingDeleteAlert = true
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.red)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.1))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture {
            let path = manager.mmprojDirectory().appendingPathComponent("\(name).gguf").path
            manager.selectMmproj(path)
        }
    }

    private func availableRow(_ mmproj: (name: String, url: String, modelFamily: String)) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(mmproj.name)
                    .font(.system(.body, design: .default))
                Text(mmproj.modelFamily)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()

            if let progress = manager.downloadProgress[mmproj.name] {
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .progressViewStyle(LinearProgressViewStyle())
                        .frame(width: 80)
                    Text("\(Int(progress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                Button {
                    Task {
                        do {
                            try await manager.downloadMmproj(name: mmproj.name, url: mmproj.url)
                        } catch {
                            downloadError = error.localizedDescription
                            showingError = true
                        }
                    }
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.1))
        .cornerRadius(8)
    }
}

// MARK: - mmproj Management View

/// View for managing mmproj files (download, delete, select)
public struct MmprojManagementSection: View {
    @ObservedObject private var manager = LlamaMultimodalManager.shared
    @State private var showingDeleteAlert = false
    @State private var mmprojToDelete: String?
    @State private var downloadError: String?
    @State private var showingError = false

    public init() {}

    public var body: some View {
        Section("Vision Model Projections (mmproj)") {
            // Info text
            if manager.downloadedMmproj.isEmpty {
                HStack {
                    Image(systemName: "info.circle")
                        .foregroundColor(.secondary)
                    Text("Download an mmproj file to enable vision for local models")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            // Downloaded mmproj files
            ForEach(manager.downloadedMmproj, id: \.self) { name in
                downloadedRow(name)
            }

            // Available mmproj files
            ForEach(LlamaMultimodalManager.availableMmproj.filter { !manager.isMmprojDownloaded($0.name) }, id: \.name) { mmproj in
                availableRow(mmproj)
            }
        }
        .alert("Delete mmproj", isPresented: $showingDeleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if let name = mmprojToDelete {
                    manager.deleteMmproj(name)
                }
            }
        } message: {
            if let name = mmprojToDelete {
                Text("Delete \(name)? You'll need to download it again to use vision.")
            }
        }
        .alert("Error", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            if let error = downloadError {
                Text(error)
            }
        }
    }

    private func downloadedRow(_ name: String) -> some View {
        let isSelected = manager.currentMmprojPath?.contains(name) ?? false
        let modelFamily = LlamaMultimodalManager.availableMmproj.first { $0.name == name }?.modelFamily ?? ""

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(name)
                        .font(.headline)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                    }
                }
                Text(modelFamily)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture {
            let path = manager.mmprojDirectory().appendingPathComponent("\(name).gguf").path
            manager.selectMmproj(path)
        }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                mmprojToDelete = name
                showingDeleteAlert = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        #endif
    }

    private func availableRow(_ mmproj: (name: String, url: String, modelFamily: String)) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(mmproj.name)
                    .font(.headline)
                Text(mmproj.modelFamily)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()

            if let progress = manager.downloadProgress[mmproj.name] {
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .progressViewStyle(LinearProgressViewStyle())
                        .frame(width: 60)
                    Text("\(Int(progress * 100))%")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } else {
                Button {
                    Task {
                        do {
                            try await manager.downloadMmproj(name: mmproj.name, url: mmproj.url)
                        } catch {
                            downloadError = error.localizedDescription
                            showingError = true
                        }
                    }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

// MARK: - Download Delegate for mmproj files

/// URLSession delegate that tracks download progress for mmproj files
private class MmprojDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let name: String
    let destinationURL: URL
    let progressHandler: (Double) -> Void
    let completionHandler: (Result<Void, Error>) -> Void
    let validateGGUF: (URL) -> Bool
    weak var session: URLSession?

    init(
        name: String,
        destinationURL: URL,
        progressHandler: @escaping (Double) -> Void,
        completionHandler: @escaping (Result<Void, Error>) -> Void,
        validateGGUF: @escaping (URL) -> Bool
    ) {
        self.name = name
        self.destinationURL = destinationURL
        self.progressHandler = progressHandler
        self.completionHandler = completionHandler
        self.validateGGUF = validateGGUF
        super.init()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        progressHandler(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Check HTTP response
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            guard httpResponse.statusCode == 200 else {
                try? FileManager.default.removeItem(at: location)
                completionHandler(.failure(MultimodalError.downloadFailed(statusCode: httpResponse.statusCode)))
                self.session?.invalidateAndCancel()
                return
            }
        }

        // Validate GGUF
        guard validateGGUF(location) else {
            try? FileManager.default.removeItem(at: location)
            completionHandler(.failure(MultimodalError.invalidGGUFFile))
            self.session?.invalidateAndCancel()
            return
        }

        // Move to destination
        do {
            // Remove existing file if present
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            completionHandler(.success(()))
        } catch {
            completionHandler(.failure(error))
        }

        self.session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            completionHandler(.failure(error))
            self.session?.invalidateAndCancel()
        }
    }
}
