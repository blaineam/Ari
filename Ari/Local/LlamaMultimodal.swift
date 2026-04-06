//
//  LlamaMultimodal.swift
//  Ari
//
//  MLX VLM vision support - replaces llama.cpp mtmd/CLIP APIs
//  With MLX, vision models bundle their own encoder (no separate mmproj needed)
//
//  Legacy LlamaMultimodalManager is preserved for compatibility but simplified:
//  - VLM models are detected by name (contains "vl", "vlm", "smolvlm")
//  - No mmproj download/association needed - the model IS the VLM
//

import Foundation
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Vision Feature Flag

/// Global flag to enable/disable local vision features
/// With MLX, vision is always available when using a VLM model
#if os(iOS)
public let isLocalVisionEnabled = true
#else
public let isLocalVisionEnabled = true
#endif

// MARK: - MLX VLM Detection

/// Helper to detect if a model name indicates a Vision Language Model
public func isMLXVisionModel(_ modelName: String) -> Bool {
    let lower = modelName.lowercased()
    return lower.contains("-vlm") || lower.contains("vlm-") ||
           lower.contains("vl-") || lower.contains("-vl-") ||
           lower.contains("smolvlm") || lower.contains("qwen2.5-vl") ||
           lower.contains("qwen2-vl") || lower.contains("vision") ||
           lower.contains("gemma-4") || lower.contains("gemma4")
}

// MARK: - LlamaMultimodalManager (Legacy Compatibility)

/// Manages vision model support for local models
/// With MLX migration: vision support is determined by whether the model is a VLM,
/// not by a separate mmproj file. This class is kept for API compatibility with
/// ModelManagementView and ChatView, but simplified.
public class LlamaMultimodalManager: ObservableObject {
    public static let shared = LlamaMultimodalManager()
    public static let mmprojAssociationChangedNotification = Notification.Name("mmprojAssociationChanged")

    /// List of downloaded mmproj files (legacy - will be empty for MLX)
    @Published public var downloadedMmproj: [String] = []

    private init() {
        refreshMmprojList()
    }

    /// Check if a model has vision support
    /// With MLX: VLM models inherently support vision, no mmproj needed
    public func modelHasVisionSupport(_ modelName: String) -> Bool {
        return isMLXVisionModel(modelName)
    }

    /// Get associated mmproj name (legacy compatibility)
    /// Returns nil for MLX models since VLMs don't need separate mmproj
    public func getMmprojName(forModel modelName: String) -> String? {
        if isMLXVisionModel(modelName) {
            return "Built-in VLM"  // VLM models have built-in vision
        }
        return nil
    }

    /// Get mmproj path (legacy compatibility)
    /// Not needed for MLX VLM models
    public func getMmprojPath(forModel modelName: String) -> String? {
        return nil  // MLX VLM models don't use separate mmproj files
    }

    /// Set mmproj association (legacy - no-op for MLX)
    public func setMmproj(_ mmprojName: String, forModel modelName: String) {
        // No-op: MLX VLM models don't need mmproj associations
        print("ℹ️ [MLX] mmproj associations not needed - VLM models have built-in vision")
    }

    /// Remove mmproj association (legacy - no-op for MLX)
    public func removeMmprojAssociation(forModel modelName: String) {
        // No-op
    }

    /// Refresh the mmproj list (legacy compatibility)
    public func refreshMmprojList() {
        // With MLX, there are no separate mmproj files to manage
        downloadedMmproj = []
    }

    /// Get the mmproj directory (legacy compatibility)
    public func mmprojDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("mmproj")
    }
}

// MARK: - Mmproj Management UI (Legacy - Simplified)

/// Simplified mmproj section that explains VLM models don't need separate mmproj files
struct MmprojManagementSection: View {
    var body: some View {
        Section("Vision Support") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "eye.circle.fill")
                        .foregroundColor(.blue)
                    Text("MLX Vision Models")
                        .font(.headline)
                }

                Text("MLX VLM (Vision Language Model) models have built-in vision support. No separate mmproj file is needed.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Text("Download a VLM model like Qwen2.5-VL or SmolVLM from the Available Models section to use image understanding.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }
}

/// Legacy view for listing mmproj files (simplified for MLX)
struct MmprojListView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("With MLX, vision models include their own image encoder. No separate mmproj files needed!")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal)

            Text("To add vision support, download a VLM model from Available Models.")
                .font(.caption)
                .foregroundColor(.blue)
                .padding(.horizontal)
        }
    }
}

// MARK: - Available Mmproj Downloads (Legacy - Empty)

struct MmprojDownloadView: View {
    var body: some View {
        Text("mmproj files are not needed with MLX models")
            .font(.caption)
            .foregroundColor(.secondary)
    }
}
