//
//  LlamaMultimodal.swift
//  Ari
//
//  Native llama.cpp multimodal/vision support using mtmd APIs
//  Supports Gemma 3, LLaVA, and other vision models through CLIP encoder
//
//  This uses llama.cpp's built-in multimodal support (no MLX required)
//
//  NOTE: mtmd functionality is currently stubbed out pending proper C++ integration

import Foundation
import SwiftUI
import llama
import Accelerate
import CoreImage

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Multimodal Context (Stubbed)

/// Wrapper for llama.cpp's multimodal context (mtmd)
/// Handles CLIP image encoding for vision language models
/// NOTE: Currently stubbed - mtmd integration pending
public class MultimodalContext: @unchecked Sendable {

    private var mtmdContext: OpaquePointer?
    private var modelContext: OpaquePointer?

    public var isLoaded: Bool { mtmdContext != nil }

    /// Initialize multimodal context from mmproj file
    /// NOTE: Currently stubbed - always fails until mtmd is properly integrated
    public init?(mmprojPath: String, model: OpaquePointer, useGPU: Bool = true, threads: Int32 = 4) {
        // STUB: mtmd integration pending
        print("⚠️ Multimodal context initialization stubbed - mtmd integration pending")
        return nil
    }

    deinit {
        // STUB: mtmd_free would be called here
    }

    // MARK: - Image Processing (Stubbed)

    public func createBitmap(from imageData: Data) -> (bitmap: OpaquePointer, width: Int, height: Int)? {
        // STUB: mtmd_bitmap_init would be called here
        return nil
    }

    public func tokenize(text: String, bitmap: OpaquePointer) -> OpaquePointer? {
        // STUB: mtmd_tokenize would be called here
        return nil
    }

    public func encode(chunks: OpaquePointer) -> Bool {
        // STUB: mtmd_encode would be called here
        return false
    }

    public func evalChunks(chunks: OpaquePointer, llamaContext: OpaquePointer, position: Int32, batchSize: Int32 = 512) -> Int32 {
        // STUB: would process chunks here
        return -1
    }

    public func getEmbeddings() -> UnsafeMutablePointer<Float>? {
        // STUB: mtmd_get_output_embd would be called here
        return nil
    }

    public func freeChunks(_ chunks: OpaquePointer) {
        // STUB: mtmd_input_chunks_free would be called here
    }

    public func freeBitmap(_ bitmap: OpaquePointer) {
        // STUB: mtmd_bitmap_free would be called here
    }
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
    public func associateMmproj(_ mmprojName: String, withModel modelName: String) {
        modelMmprojAssociations[modelName] = mmprojName
        saveModelAssociations()
        print("✅ Associated mmproj '\(mmprojName)' with model '\(modelName)'")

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
    @discardableResult
    public func autoSelectMmproj(forModel modelName: String) -> Bool {
        if let associatedMmproj = modelMmprojAssociations[modelName] {
            let path = mmprojDirectory().appendingPathComponent("\(associatedMmproj).gguf").path
            if FileManager.default.fileExists(atPath: path) {
                selectMmproj(path)
                print("🔄 Auto-selected associated mmproj '\(associatedMmproj)' for model '\(modelName)'")
                return true
            }
        }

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

    /// Get list of downloaded mmproj names suitable for a model
    public func compatibleMmprojList(forModel modelName: String) -> [String] {
        let lowerName = modelName.lowercased()
        var compatible: [String] = []

        for mmproj in downloadedMmproj {
            let lowerMmproj = mmproj.lowercased()

            if (lowerName.contains("gemma-3") || lowerName.contains("gemma3")) &&
               lowerMmproj.contains("gemma-3") {
                compatible.append(mmproj)
            }
            else if lowerName.contains("llava") && lowerMmproj.contains("llava") {
                compatible.append(mmproj)
            }
        }

        return compatible.isEmpty ? downloadedMmproj : compatible
    }

    // MARK: - mmproj Management

    /// Available mmproj files for different vision models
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

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            if isValidGGUF(at: destinationURL) {
                if !downloadedMmproj.contains(name) {
                    downloadedMmproj.append(name)
                    saveDownloadedMmproj()
                }
                return
            } else {
                print("⚠️ Existing mmproj file is invalid, re-downloading: \(name)")
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        await MainActor.run {
            downloadProgress[name] = 0
        }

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

    /// Check if a file is a valid GGUF file
    private func isValidGGUF(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }

        guard let data = try? handle.read(upToCount: 4), data.count == 4 else {
            return false
        }

        let magic = String(data: data, encoding: .ascii)
        return magic == "GGUF"
    }

    /// Delete an mmproj file
    public func deleteMmproj(_ name: String) {
        let path = mmprojDirectory().appendingPathComponent("\(name).gguf")
        try? FileManager.default.removeItem(at: path)
        downloadedMmproj.removeAll { $0 == name }
        saveDownloadedMmproj()

        let modelsToUpdate = modelMmprojAssociations.filter { $0.value == name }.map { $0.key }
        for modelName in modelsToUpdate {
            modelMmprojAssociations.removeValue(forKey: modelName)
        }
        if !modelsToUpdate.isEmpty {
            saveModelAssociations()
            print("🗑️ Removed mmproj association from models: \(modelsToUpdate)")
        }

        if currentMmprojPath?.contains(name) == true {
            currentMmprojPath = nil
            UserDefaults.standard.removeObject(forKey: selectedMmprojKey)
        }
        multimodalContext = nil
    }

    /// Refresh the list of downloaded mmproj files
    public func refreshMmprojList() {
        let dir = mmprojDirectory()
        do {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let mmprojFiles = files.filter { $0.pathExtension == "gguf" }
                .map { $0.deletingPathExtension().lastPathComponent }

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
    /// NOTE: Currently stubbed - always returns false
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
    /// NOTE: Currently stubbed
    public func processImage(_ image: UIImage, prompt: String, model: OpaquePointer, context: OpaquePointer) async throws -> String {
        throw MultimodalError.contextNotInitialized
    }
    #endif

    #if os(macOS)
    /// Process an image with a text prompt
    /// NOTE: Currently stubbed
    public func processImage(_ image: NSImage, prompt: String, model: OpaquePointer, context: OpaquePointer) async throws -> String {
        throw MultimodalError.contextNotInitialized
    }
    #endif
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
            return "Multimodal context not initialized. Vision support is currently not available."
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

/// Inline list view for mmproj files
public struct MmprojListView: View {
    @ObservedObject private var manager = LlamaMultimodalManager.shared
    @State private var showingDeleteAlert = false
    @State private var mmprojToDelete: String?
    @State private var downloadError: String?
    @State private var showingError = false

    public init() {}

    public var body: some View {
        VStack(spacing: 8) {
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

            ForEach(manager.downloadedMmproj, id: \.self) { name in
                downloadedRow(name)
            }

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

/// View for managing mmproj files
public struct MmprojManagementSection: View {
    @ObservedObject private var manager = LlamaMultimodalManager.shared
    @State private var showingDeleteAlert = false
    @State private var mmprojToDelete: String?
    @State private var downloadError: String?
    @State private var showingError = false

    public init() {}

    public var body: some View {
        Section("Vision Model Projections (mmproj)") {
            if manager.downloadedMmproj.isEmpty {
                HStack {
                    Image(systemName: "info.circle")
                        .foregroundColor(.secondary)
                    Text("Download an mmproj file to enable vision for local models")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            ForEach(manager.downloadedMmproj, id: \.self) { name in
                downloadedRow(name)
            }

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
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            guard httpResponse.statusCode == 200 else {
                try? FileManager.default.removeItem(at: location)
                completionHandler(.failure(MultimodalError.downloadFailed(statusCode: httpResponse.statusCode)))
                self.session?.invalidateAndCancel()
                return
            }
        }

        guard validateGGUF(location) else {
            try? FileManager.default.removeItem(at: location)
            completionHandler(.failure(MultimodalError.invalidGGUFFile))
            self.session?.invalidateAndCancel()
            return
        }

        do {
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
