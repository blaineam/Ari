//
//  StreamingMessageCell.swift
//  Ari
//
//  Renders an assistant bubble whose text may still be arriving, WITHOUT the
//  conversation having to change for each token.
//
//  Deltas from a remotely-executing reply used to be written straight into the
//  message, which reassigned `chatModel.current` on every one. Measured on
//  device at 3-4 republishes a second — matching the delta cadence exactly —
//  each of which rebuilt the whole chat view and the MediaStream gallery hosted
//  in it, so the gallery reloaded and lost its place for the entire duration of
//  a reply.
//
//  Live text lives in AssistantStreamSync until the final delta. Only this leaf
//  observes it, so a token costs one small view update instead of a model
//  republish.
//

import SwiftUI

struct StreamingMessageCell: View {
    let messageID: UUID
    let committedContent: String
    let isCurrentUser: Bool
    let timestamp: Date
    let onRetry: (() -> Void)?
    let onDelete: (() -> Void)?
    let onRepeat: (() -> Void)?

    @ObservedObject private var streamSync = AssistantStreamSync.shared

    /// Live text while a reply is in flight; the committed message once it
    /// lands. A user bubble is never streamed, so it always reads committed.
    private var content: String {
        guard !isCurrentUser, let live = streamSync.liveText(for: messageID) else {
            return committedContent
        }
        return MessageView.displayContent(for: live, isCurrentUser: false)
    }

    var body: some View {
        if !isCurrentUser && content.isGitDiffResult {
            GitDiffView(result: content)
                .frame(maxWidth: 700)
        } else {
            MessageCell(contentMessage: content,
                        isCurrentUser: isCurrentUser,
                        timestamp: timestamp,
                        onRetry: isCurrentUser ? onRetry : nil,
                        onDelete: onDelete,
                        onRepeat: isCurrentUser ? onRepeat : nil)
        }
    }
}
