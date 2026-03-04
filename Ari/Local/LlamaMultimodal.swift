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

// MARK: - Vision Feature Flag

/// Global flag to enable/disable local vision features
/// Set to false on iOS until a viable vision model is available
/// To re-enable: change this to true
#if os(iOS)
public let isLocalVisionEnabled = true
#else
public let isLocalVisionEnabled = true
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
        // Check available memory before loading mmproj
        let availableMemory = Self.getAvailableMemoryMB()
        let mmprojSizeMB = Self.getFileSizeMB(path: mmprojPath)

        print("📊 Memory check: Available \(availableMemory)MB, mmproj size \(mmprojSizeMB)MB")

        // Require at least 1.5x the mmproj size as headroom
        let requiredMemory = Int(Double(mmprojSizeMB) * 1.5)
        guard availableMemory > requiredMemory else {
            print("❌ Insufficient memory to load mmproj. Available: \(availableMemory)MB, Required: ~\(requiredMemory)MB")
            print("💡 Try closing other apps or using a smaller model")
            return nil
        }

        var params = mtmd_context_params_default()

        // Use GPU (Metal) on all Apple platforms - unified memory means
        // CPU and GPU share the same memory pool, so GPU is just faster
        params.use_gpu = useGPU
        if useGPU {
            print("🚀 Using Metal GPU for mmproj image processing")
        }

        params.n_threads = threads

        guard let ctx = mtmd_init_from_file(mmprojPath, model, params) else {
            print("❌ Failed to load mmproj file: \(mmprojPath)")
            print("   This usually means the mmproj is incompatible with the loaded model.")
            print("   Each model variant (1B, 4B, etc.) typically needs a matching mmproj file.")
            return nil
        }

        self.mtmdContext = ctx
        print("✅ Multimodal context loaded from: \(mmprojPath)")
    }

    /// Get available system memory in MB
    private static func getAvailableMemoryMB() -> Int {
        #if os(iOS)
        // Use the proper iOS API for available memory
        // os_proc_available_memory() returns the amount of memory available to the process
        let available = os_proc_available_memory()
        if available > 0 {
            return Int(available) / 1024 / 1024
        }
        // Fallback: assume we have enough (let it fail gracefully if not)
        return 4096
        #else
        // On macOS, use vm_statistics
        var vmStats = vm_statistics64()
        var vmStatsCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let hostPort = mach_host_self()
        let vmResult = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmStatsCount)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &vmStatsCount)
            }
        }

        if vmResult == KERN_SUCCESS {
            let pageSize = vm_kernel_page_size
            let freePages = UInt64(vmStats.free_count) + UInt64(vmStats.inactive_count)
            return Int(freePages * UInt64(pageSize)) / 1024 / 1024
        }

        // Fallback
        return 4096
        #endif
    }

    /// Get file size in MB
    private static func getFileSizeMB(path: String) -> Int {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            if let size = attrs[.size] as? Int64 {
                return Int(size / 1024 / 1024)
            }
        } catch {
            print("⚠️ Could not get file size for \(path): \(error)")
        }
        return 500 // Assume 500MB if we can't determine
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

    /// Get the default media marker for embedding images in prompts
    public static var defaultMarker: String {
        String(cString: mtmd_default_marker())
    }

    /// Tokenize a full prompt containing the image marker
    /// - Parameters:
    ///   - fullPrompt: The complete prompt text with <__media__> marker where image should appear
    ///   - bitmap: The image bitmap from createBitmap
    /// - Returns: Chunks ready for processing, or nil on failure
    /// Note: The prompt MUST contain the <__media__> marker (from defaultMarker)
    public func tokenize(fullPrompt: String, bitmap: OpaquePointer) -> OpaquePointer? {
        guard let ctx = mtmdContext else { return nil }

        let marker = MultimodalContext.defaultMarker
        guard fullPrompt.contains(marker) else {
            print("❌ Prompt must contain \(marker) marker")
            return nil
        }

        print("📷 Tokenizing prompt with marker: \(fullPrompt.prefix(100))...")

        // Create input text struct
        var inputText = mtmd_input_text(
            text: fullPrompt.withCString { strdup($0) },
            add_special: true,  // Add BOS/EOS tokens
            parse_special: true  // Parse special tokens like <__media__>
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

        let nChunks = mtmd_input_chunks_size(chunks)
        print("📷 Created \(nChunks) chunks from prompt")

        return chunks
    }

    /// Encode image chunks into embeddings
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

    /// Get the output embeddings after encoding
    /// - Returns: Pointer to float embeddings, or nil
    public func getEmbeddings() -> UnsafeMutablePointer<Float>? {
        guard let ctx = mtmdContext else { return nil }
        return mtmd_get_output_embd(ctx)
    }

    /// Decode image chunk into llama context
    /// This encodes the image and injects embeddings into the llama context for generation
    /// Following LocalLLMClient/mtmd-helper.cpp implementation closely
    /// - Parameters:
    ///   - chunks: The tokenized chunks containing the image
    ///   - llamaContext: The llama context to inject embeddings into
    ///   - model: The llama model pointer
    ///   - position: Current position in the context
    ///   - batchSize: Batch size for decoding
    /// - Returns: New position after decoding, or nil on failure
    public func decodeImageChunk(chunks: OpaquePointer, llamaContext: OpaquePointer, model: OpaquePointer, position: Int32, batchSize: Int32 = 512) -> Int32? {
        guard let ctx = mtmdContext else {
            print("❌ Multimodal context not initialized")
            return nil
        }

        // Get the image chunk (index 1 for pattern: <space><img><space>)
        let nChunks = mtmd_input_chunks_size(chunks)
        guard nChunks > 1 else {
            print("❌ No image chunk found in chunks (got \(nChunks) chunks)")
            return nil
        }

        let chunk = mtmd_input_chunks_get(chunks, 1)
        let chunkType = mtmd_input_chunk_get_type(chunk)

        guard chunkType == MTMD_INPUT_CHUNK_TYPE_IMAGE else {
            print("❌ Chunk at index 1 is not an image chunk (type: \(chunkType))")
            return nil
        }

        // Get image tokens and encode through CLIP
        let imageTokens = mtmd_input_chunk_get_tokens_image(chunk)

        print("📷 Encoding image through CLIP...")
        guard mtmd_encode(ctx, imageTokens) == 0 else {
            print("❌ Failed to encode image tokens")
            return nil
        }

        // Get embeddings output
        guard let embd = mtmd_get_output_embd(ctx) else {
            print("❌ Failed to get image embeddings")
            return nil
        }

        // Get number of image tokens and embedding dimension
        // CRITICAL: Use llama_model_n_embd_inp for input embeddings from vision encoder
        let nTokensSize = mtmd_input_chunk_get_n_tokens(chunk)
        let nTokens = Int32(nTokensSize)
        let nEmbd = llama_model_n_embd_inp(model)

        print("📷 Decoding \(nTokens) image embeddings (dim: \(nEmbd)) into context at position \(position)...")

        // Decode image embeddings into llama context in batches
        // Following mtmd-helper.cpp decode_embd_batch implementation
        var currentPos = position
        var tokenOffset: Int32 = 0
        let nImageBatches = (nTokens + batchSize - 1) / batchSize

        for batchIdx in 0..<nImageBatches {
            let posOffset = batchIdx * batchSize
            let nTokensBatch = min(batchSize, nTokens - posOffset)

            // Allocate arrays for this batch - must stay alive during llama_decode
            let posArray = UnsafeMutablePointer<llama_pos>.allocate(capacity: Int(nTokensBatch))
            let nSeqIdArray = UnsafeMutablePointer<Int32>.allocate(capacity: Int(nTokensBatch))
            let seqIdPtrArray = UnsafeMutablePointer<UnsafeMutablePointer<llama_seq_id>?>.allocate(capacity: Int(nTokensBatch))
            let logitsArray = UnsafeMutablePointer<Int8>.allocate(capacity: Int(nTokensBatch))
            // Single seq_id storage - all batch entries point to this (like C++ seq_id_0)
            let seqIdValue = UnsafeMutablePointer<llama_seq_id>.allocate(capacity: 1)
            seqIdValue.pointee = 0  // seq_id = 0

            defer {
                posArray.deallocate()
                nSeqIdArray.deallocate()
                seqIdPtrArray.deallocate()
                logitsArray.deallocate()
                seqIdValue.deallocate()
            }

            // Set position for each token in batch (following set_position_normal)
            for i in 0..<Int(nTokensBatch) {
                posArray[i] = currentPos + Int32(i)
                nSeqIdArray[i] = 1
                seqIdPtrArray[i] = seqIdValue  // All point to same seq_id (like C++)
                logitsArray[i] = 0  // No logits except last token of last batch
            }
            // Only enable logits on the very last token
            if batchIdx == nImageBatches - 1 {
                logitsArray[Int(nTokensBatch) - 1] = 1
            }

            // Create the embedding batch
            var batch = llama_batch()
            batch.n_tokens = nTokensBatch
            batch.token = nil  // Using embeddings, not tokens
            batch.embd = embd.advanced(by: Int(posOffset) * Int(nEmbd))
            batch.pos = posArray
            batch.n_seq_id = nSeqIdArray
            batch.seq_id = seqIdPtrArray
            batch.logits = logitsArray

            print("📷 Decoding image batch \(batchIdx + 1)/\(nImageBatches), tokens: \(nTokensBatch)")

            // Decode this batch
            let result = llama_decode(llamaContext, batch)
            if result != 0 {
                print("❌ Failed to decode image embedding batch \(batchIdx): error \(result)")
                return nil
            }

            currentPos += nTokensBatch
            tokenOffset += nTokensBatch
        }

        // Return new position (position + n_pos from chunk)
        let nPos = mtmd_input_chunk_get_n_pos(chunk)
        let newPosition = position + Int32(nPos)
        print("✅ Image decoded successfully, new position: \(newPosition)")
        return newPosition
    }

    /// Decode ALL chunks (text and image) into llama context in order
    /// This properly handles the full prompt with embedded images
    /// - Parameters:
    ///   - chunks: The tokenized chunks from tokenize(fullPrompt:bitmap:)
    ///   - llamaContext: The llama context to decode into
    ///   - model: The llama model pointer
    ///   - batchSize: Batch size for decoding
    /// - Returns: Final position after decoding all chunks, or nil on failure
    public func decodeAllChunks(chunks: OpaquePointer, llamaContext: OpaquePointer, model: OpaquePointer, batchSize: Int32 = 512) -> Int32? {
        guard let ctx = mtmdContext else {
            print("❌ Multimodal context not initialized")
            return nil
        }

        let nChunks = mtmd_input_chunks_size(chunks)
        print("📷 Decoding \(nChunks) chunks into context...")

        var currentPosition: Int32 = 0
        let nEmbd = llama_model_n_embd_inp(model)

        for chunkIdx in 0..<nChunks {
            let chunk = mtmd_input_chunks_get(chunks, chunkIdx)
            let chunkType = mtmd_input_chunk_get_type(chunk)

            if chunkType == MTMD_INPUT_CHUNK_TYPE_TEXT {
                // Text chunk - decode as tokens
                var nTokensOutput: Int = 0
                let tokensPtr = mtmd_input_chunk_get_tokens_text(chunk, &nTokensOutput)
                let nTokens = nTokensOutput

                if nTokens > 0, let tokens = tokensPtr {
                    print("📷 Chunk \(chunkIdx): Decoding \(nTokens) text tokens at position \(currentPosition)")

                    var textBatch = llama_batch_init(Int32(nTokens), 0, 1)
                    defer { llama_batch_free(textBatch) }

                    for i in 0..<Int(nTokens) {
                        let isLast = (i == Int(nTokens) - 1) && (chunkIdx == nChunks - 1)
                        textBatch.add(tokens[i], currentPosition + Int32(i), [0], isLast)
                    }

                    guard llama_decode(llamaContext, textBatch) == 0 else {
                        print("❌ Failed to decode text chunk \(chunkIdx)")
                        return nil
                    }

                    currentPosition += Int32(nTokens)
                }

            } else if chunkType == MTMD_INPUT_CHUNK_TYPE_IMAGE {
                // Image chunk - encode through CLIP and decode embeddings
                let imageTokens = mtmd_input_chunk_get_tokens_image(chunk)

                print("📷 Chunk \(chunkIdx): Encoding image through CLIP...")
                guard mtmd_encode(ctx, imageTokens) == 0 else {
                    print("❌ Failed to encode image tokens for chunk \(chunkIdx)")
                    return nil
                }

                guard let embd = mtmd_get_output_embd(ctx) else {
                    print("❌ Failed to get image embeddings for chunk \(chunkIdx)")
                    return nil
                }

                let nTokens = Int32(mtmd_input_chunk_get_n_tokens(chunk))
                print("📷 Chunk \(chunkIdx): Decoding \(nTokens) image embeddings at position \(currentPosition)")

                // Decode image embeddings in batches
                let nImageBatches = (nTokens + batchSize - 1) / batchSize

                for batchIdx in 0..<nImageBatches {
                    let posOffset = batchIdx * batchSize
                    let nTokensBatch = min(batchSize, nTokens - posOffset)

                    let posArray = UnsafeMutablePointer<llama_pos>.allocate(capacity: Int(nTokensBatch))
                    let nSeqIdArray = UnsafeMutablePointer<Int32>.allocate(capacity: Int(nTokensBatch))
                    let seqIdPtrArray = UnsafeMutablePointer<UnsafeMutablePointer<llama_seq_id>?>.allocate(capacity: Int(nTokensBatch))
                    let logitsArray = UnsafeMutablePointer<Int8>.allocate(capacity: Int(nTokensBatch))
                    let seqIdValue = UnsafeMutablePointer<llama_seq_id>.allocate(capacity: 1)
                    seqIdValue.pointee = 0

                    defer {
                        posArray.deallocate()
                        nSeqIdArray.deallocate()
                        seqIdPtrArray.deallocate()
                        logitsArray.deallocate()
                        seqIdValue.deallocate()
                    }

                    for i in 0..<Int(nTokensBatch) {
                        posArray[i] = currentPosition + Int32(posOffset) + Int32(i)
                        nSeqIdArray[i] = 1
                        seqIdPtrArray[i] = seqIdValue
                        // Enable logits only on very last token of very last chunk
                        let isVeryLast = (chunkIdx == nChunks - 1) && (batchIdx == nImageBatches - 1) && (i == Int(nTokensBatch) - 1)
                        logitsArray[i] = isVeryLast ? 1 : 0
                    }

                    var batch = llama_batch()
                    batch.n_tokens = nTokensBatch
                    batch.token = nil
                    batch.embd = embd.advanced(by: Int(posOffset) * Int(nEmbd))
                    batch.pos = posArray
                    batch.n_seq_id = nSeqIdArray
                    batch.seq_id = seqIdPtrArray
                    batch.logits = logitsArray

                    let result = llama_decode(llamaContext, batch)
                    if result != 0 {
                        print("❌ Failed to decode image embedding batch \(batchIdx) for chunk \(chunkIdx): error \(result)")
                        return nil
                    }
                }

                let nPos = mtmd_input_chunk_get_n_pos(chunk)
                currentPosition += Int32(nPos)

            } else {
                print("⚠️ Unknown chunk type \(chunkType) at index \(chunkIdx), skipping")
            }
        }

        print("✅ All chunks decoded, final position: \(currentPosition)")
        return currentPosition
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

    // Check if there's row padding - vImage buffers may have rowBytes > width * bytesPerPixel
    let expectedRowBytes = width * 3
    let actualRowBytes = sourceBuffer.rowBytes

    if actualRowBytes == expectedRowBytes {
        // No padding, direct copy
        memcpy(result, sourceBuffer.data, byteCount)
    } else {
        // Has padding - copy row by row, skipping padding bytes
        // This fixes the "Saturn's rings" bug where misaligned scanlines caused banding
        print("📷 Image has row padding: \(actualRowBytes) vs expected \(expectedRowBytes), copying row-by-row")
        let srcPtr = sourceBuffer.data.assumingMemoryBound(to: UInt8.self)
        let dstPtr = result.assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            let srcOffset = row * actualRowBytes
            let dstOffset = row * expectedRowBytes
            memcpy(dstPtr.advanced(by: dstOffset), srcPtr.advanced(by: srcOffset), expectedRowBytes)
        }
    }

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

    /// Notification posted when mmproj associations change (for model reload)
    public static let mmprojAssociationChangedNotification = Notification.Name("MmprojAssociationChanged")

    @Published public var isProcessing = false
    @Published public var downloadedMmproj: [String] = []
    @Published public var downloadProgress: [String: Double] = [:]
    @Published public var modelMmprojAssociations: [String: String] = [:] // modelName -> mmprojName

    private var multimodalContext: MultimodalContext?

    // UserDefaults keys
    private let downloadedMmprojKey = "DownloadedMmprojFiles"
    private let modelMmprojAssociationsKey = "ModelMmprojAssociations"

    private init() {
        loadDownloadedMmproj()
        loadModelMmprojAssociations()
    }

    // MARK: - Model-Mmproj Association

    private func loadModelMmprojAssociations() {
        if let saved = UserDefaults.standard.dictionary(forKey: modelMmprojAssociationsKey) as? [String: String] {
            modelMmprojAssociations = saved
        }
    }

    private func saveModelMmprojAssociations() {
        UserDefaults.standard.set(modelMmprojAssociations, forKey: modelMmprojAssociationsKey)
    }

    /// Get the mmproj path associated with a specific model
    public func getMmprojPath(forModel modelName: String) -> String? {
        guard let mmprojName = modelMmprojAssociations[modelName] else {
            return nil
        }
        let path = mmprojDirectory().appendingPathComponent("\(mmprojName).gguf").path
        // Verify the file still exists
        if FileManager.default.fileExists(atPath: path) {
            return path
        }
        return nil
    }

    /// Get the mmproj name associated with a specific model
    public func getMmprojName(forModel modelName: String) -> String? {
        return modelMmprojAssociations[modelName]
    }

    /// Associate an mmproj with a specific model
    public func setMmproj(_ mmprojName: String, forModel modelName: String) {
        modelMmprojAssociations[modelName] = mmprojName
        saveModelMmprojAssociations()
        // Reset context so it gets reloaded with new mmproj
        multimodalContext = nil
        // Notify observers that vision capability changed for this model
        NotificationCenter.default.post(
            name: Self.mmprojAssociationChangedNotification,
            object: nil,
            userInfo: ["modelName": modelName, "mmprojName": mmprojName]
        )
    }

    /// Remove mmproj association for a model
    public func removeMmprojAssociation(forModel modelName: String) {
        modelMmprojAssociations.removeValue(forKey: modelName)
        saveModelMmprojAssociations()
        multimodalContext = nil
        // Notify observers that vision capability changed for this model
        NotificationCenter.default.post(
            name: Self.mmprojAssociationChangedNotification,
            object: nil,
            userInfo: ["modelName": modelName, "mmprojName": NSNull()]
        )
    }

    /// Check if a model has vision support (has an mmproj associated)
    public func modelHasVisionSupport(_ modelName: String) -> Bool {
        return getMmprojPath(forModel: modelName) != nil
    }

    /// Get the current mmproj path for a model (for compatibility)
    public var currentMmprojPath: String? {
        // This is deprecated - use getMmprojPath(forModel:) instead
        // Kept for backward compatibility during transition
        return nil
    }

    // MARK: - mmproj Management

    /// Available mmproj files for different vision models
    /// isMobileCompatible: true if can run on iPhone
    public static let availableMmproj: [(name: String, url: String, modelFamily: String, isMobileCompatible: Bool)] = [
        // Gemma 3 4B - works on both iOS and macOS
        ("gemma-3-4b-mmproj", "https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/main/mmproj-F16.gguf?download=true", "Gemma 3 4B", true),
        // Desktop-only (large) mmproj files
        ("gemma-3-12b-mmproj", "https://huggingface.co/ggml-org/gemma-3-12b-it-mmproj/resolve/main/mmproj-model-f16.gguf", "Gemma 3 12B", false),
        ("gemma-3-27b-mmproj", "https://huggingface.co/ggml-org/gemma-3-27b-it-mmproj/resolve/main/mmproj-model-f16.gguf", "Gemma 3 27B", false),
        // Qwen 3.5 9B - desktop-only (model is 5.68GB, mmproj ~922MB)
        ("qwen3.5-9b-mmproj", "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/resolve/main/mmproj-BF16.gguf?download=true", "Qwen 3.5 9B", false),
        ("llava-v1.5-7b-mmproj", "https://huggingface.co/mys/ggml_llava-v1.5-7b/resolve/main/mmproj-model-f16.gguf", "LLaVA 7B", false),
        ("llava-v1.5-13b-mmproj", "https://huggingface.co/mys/ggml_llava-v1.5-13b/resolve/main/mmproj-model-f16.gguf", "LLaVA 13B", false),
    ]

    /// Get available mmproj files filtered for current platform
    public static var platformAvailableMmproj: [(name: String, url: String, modelFamily: String, isMobileCompatible: Bool)] {
        #if os(iOS)
        // On iOS, only show mobile-compatible mmproj files
        return availableMmproj.filter { $0.isMobileCompatible }
        #else
        // On macOS, show all mmproj files
        return availableMmproj
        #endif
    }

    private func loadDownloadedMmproj() {
        if let saved = UserDefaults.standard.stringArray(forKey: downloadedMmprojKey) {
            downloadedMmproj = saved
        }
        // Also refresh from disk to catch any manually added files
        refreshMmprojList()
    }

    private func saveDownloadedMmproj() {
        UserDefaults.standard.set(downloadedMmproj, forKey: downloadedMmprojKey)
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
            // Verify existing file is valid GGUF
            if isValidGGUF(at: destinationURL) {
                if !downloadedMmproj.contains(name) {
                    downloadedMmproj.append(name)
                    saveDownloadedMmproj()
                }
                return
            } else {
                // Remove corrupted file
                try? FileManager.default.removeItem(at: destinationURL)
                print("⚠️ Removed corrupted mmproj file: \(name)")
            }
        }

        await MainActor.run {
            downloadProgress[name] = 0
        }

        // Use delegate-based download for progress tracking
        let delegate = MmprojDownloadDelegate(name: name) { [weak self] progress in
            Task { @MainActor in
                self?.downloadProgress[name] = Double(progress)
            }
        }

        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (tempURL, response) = try await session.download(from: downloadURL)

        // Check HTTP response
        if let httpResponse = response as? HTTPURLResponse {
            guard (200...299).contains(httpResponse.statusCode) else {
                try? FileManager.default.removeItem(at: tempURL)
                await MainActor.run { _ = downloadProgress.removeValue(forKey: name) }
                throw MultimodalError.downloadFailed("HTTP error: \(httpResponse.statusCode)")
            }
        }

        // Validate downloaded file is a valid GGUF before moving
        guard isValidGGUF(at: tempURL) else {
            try? FileManager.default.removeItem(at: tempURL)
            await MainActor.run { _ = downloadProgress.removeValue(forKey: name) }
            throw MultimodalError.downloadFailed("Downloaded file is not a valid GGUF file - may be corrupted or incomplete")
        }

        // Check minimum file size (mmproj files should be at least a few MB)
        let attrs = try? FileManager.default.attributesOfItem(atPath: tempURL.path)
        let fileSize: Int64 = (attrs?[FileAttributeKey.size] as? Int64) ?? 0
        guard fileSize > 1_000_000 else {  // At least 1MB
            try? FileManager.default.removeItem(at: tempURL)
            await MainActor.run { _ = downloadProgress.removeValue(forKey: name) }
            throw MultimodalError.downloadFailed("Downloaded file is too small (\(fileSize) bytes) - download may have failed")
        }

        // Remove any existing file before moving
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)

        await MainActor.run {
            downloadProgress.removeValue(forKey: name)
            if !downloadedMmproj.contains(name) {
                downloadedMmproj.append(name)
                saveDownloadedMmproj()
            }
        }

        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        print("✅ Downloaded mmproj: \(name) (\(formatter.string(fromByteCount: fileSize)))")
    }

    /// Check if a file is a valid GGUF file by checking magic bytes
    private func isValidGGUF(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }

        // GGUF magic: "GGUF" = 0x46554747 (little-endian)
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else {
            return false
        }

        // Check for "GGUF" magic bytes
        return data[0] == 0x47 && data[1] == 0x47 && data[2] == 0x55 && data[3] == 0x46
    }
}

/// Download delegate for mmproj progress tracking
private class MmprojDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let name: String
    let progressHandler: (Float) -> Void

    init(name: String, progressHandler: @escaping (Float) -> Void) {
        self.name = name
        self.progressHandler = progressHandler
        super.init()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Float(totalBytesWritten) / Float(totalBytesExpectedToWrite)
        progressHandler(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // File handling is done in the async download function
    }
}

// MARK: - LlamaMultimodalManager continued

extension LlamaMultimodalManager {
    /// Delete an mmproj file
    public func deleteMmproj(_ name: String) {
        let path = mmprojDirectory().appendingPathComponent("\(name).gguf")
        try? FileManager.default.removeItem(at: path)
        downloadedMmproj.removeAll { $0 == name }
        saveDownloadedMmproj()

        // Remove any model associations that used this mmproj and notify for each
        let modelsUsingThis = Array(modelMmprojAssociations.filter { $0.value == name }.keys)
        for modelName in modelsUsingThis {
            modelMmprojAssociations.removeValue(forKey: modelName)
            // Notify that this model lost vision support
            NotificationCenter.default.post(
                name: Self.mmprojAssociationChangedNotification,
                object: nil,
                userInfo: ["modelName": modelName, "mmprojName": NSNull(), "deleted": true]
            )
        }
        saveModelMmprojAssociations()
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
    /// - Parameters:
    ///   - model: The llama model pointer
    ///   - modelName: The name of the model file (used to look up associated mmproj)
    ///   - mmprojPath: Optional explicit mmproj path (overrides association lookup)
    public func initializeContext(model: OpaquePointer, modelName: String, mmprojPath: String? = nil) -> Bool {
        let path = mmprojPath ?? getMmprojPath(forModel: modelName)

        guard let mmprojPath = path else {
            print("❌ No mmproj associated with model: \(modelName)")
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

        // Build prompt with marker
        let marker = MultimodalContext.defaultMarker
        let fullPrompt = "\(marker)\n\(prompt)"

        // Tokenize with image
        guard let chunks = mmCtx.tokenize(fullPrompt: fullPrompt, bitmap: bitmap) else {
            throw MultimodalError.tokenizationFailed
        }
        defer { mmCtx.freeChunks(chunks) }

        // Decode all chunks (the actual decoding would use decodeAllChunks in a real implementation)
        // For now this just validates the pipeline works
        print("📷 Tokenization successful, chunks created")

        // The actual LLM inference would happen here using decodeAllChunks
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
    case downloadFailed(String)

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
        case .downloadFailed(let reason):
            return "Download failed: \(reason)"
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
            if manager.downloadedMmproj.isEmpty && LlamaMultimodalManager.platformAvailableMmproj.allSatisfy({ !manager.isMmprojDownloaded($0.name) }) {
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
            ForEach(LlamaMultimodalManager.platformAvailableMmproj.filter { !manager.isMmprojDownloaded($0.name) }, id: \.name) { mmproj in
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
        let modelFamily = LlamaMultimodalManager.platformAvailableMmproj.first { $0.name == name }?.modelFamily ?? ""
        // Count how many models use this mmproj
        let usageCount = manager.modelMmprojAssociations.values.filter { $0 == name }.count

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(.body, design: .default))
                        .fontWeight(.medium)
                    if usageCount > 0 {
                        Text("\(usageCount) model\(usageCount > 1 ? "s" : "")")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.2))
                            .foregroundColor(.green)
                            .cornerRadius(4)
                    }
                }
                Text(modelFamily)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.1))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .contextMenu {
            Button(role: .destructive) {
                mmprojToDelete = name
                showingDeleteAlert = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func availableRow(_ mmproj: (name: String, url: String, modelFamily: String, isMobileCompatible: Bool)) -> some View {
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
            ForEach(LlamaMultimodalManager.platformAvailableMmproj.filter { !manager.isMmprojDownloaded($0.name) }, id: \.name) { mmproj in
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
        let modelFamily = LlamaMultimodalManager.platformAvailableMmproj.first { $0.name == name }?.modelFamily ?? ""
        // Count how many models use this mmproj
        let usageCount = manager.modelMmprojAssociations.values.filter { $0 == name }.count

        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.headline)
                    if usageCount > 0 {
                        Text("\(usageCount) model\(usageCount > 1 ? "s" : "")")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.2))
                            .foregroundColor(.green)
                            .cornerRadius(4)
                    }
                }
                Text(modelFamily)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button(role: .destructive) {
                mmprojToDelete = name
                showingDeleteAlert = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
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

    private func availableRow(_ mmproj: (name: String, url: String, modelFamily: String, isMobileCompatible: Bool)) -> some View {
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
