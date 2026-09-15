//
//  MediaEnhancementStatusView.swift
//  Ari
//
//  The status line for an upscale or interpolation in flight.
//
//  Its own leaf view for the same reason `LiveGenerationPreview` is: the
//  service publishes on every tile, and a message view that observed it would
//  rebuild the whole conversation — and the media gallery with it — several
//  times a second. Only this line redraws.
//

import SwiftUI

struct MediaEnhancementStatusView: View {

    @ObservedObject private var service = MediaEnhancementService.shared
    @ObservedObject private var models = MediaModelStore.shared

    var body: some View {
        if let line {
            HStack(spacing: 6) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text(line)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            .transition(.opacity)
        }
    }

    private var line: String? {
        // A model coming down is the slow part on first use, and saying so
        // beats a spinner that looks stuck for thirty megabytes.
        if let download = models.downloadProgress.first {
            let name = MediaModelCatalog.model(id: download.key)?.displayName ?? "model"
            return "Downloading \(name) — \(Int(download.value * 100))%"
        }
        guard let stage = service.stage else { return nil }
        guard let progress = service.progress, progress > 0, progress < 1 else { return stage }
        return "\(stage) — \(Int(progress * 100))%"
    }
}
