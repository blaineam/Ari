//
//  PictureModelSelection.swift
//  Ari
//
//  Picture models and text models share one menu (Select Model) and, until
//  7.1.0 build 733, they effectively shared one namespace: a picture model's
//  id or name could end up as the conversation's TEXT model, and Ari then
//  tried to load an SDXL checkpoint as a language model ("Local Model is not
//  available. The model files are not downloaded.").
//
//  The rules this file enforces:
//  - A conversation has a text model (the global Select Model choice) and,
//    separately, may be a PICTURE conversation (`Conversation.picturesOnlyModelID`):
//    every send then makes a picture with that model, here or on the device
//    that has it. No language model is involved.
//  - The per-conversation picture model (`Conversation.pictureModelID`) is
//    still only the model a TEXT conversation draws with when asked to.
//  - Nothing that names a picture model is ever resolved as a language model.
//

import Foundation

// MARK: - Telling picture models from text models

enum PictureModelGuard {
    /// What picture models exist, by id and by display name.
    struct Catalog: Sendable, Equatable {
        var ids: Set<String>
        var names: Set<String>

        static let empty = Catalog(ids: [], names: [])

        init(ids: Set<String>, names: Set<String>) {
            self.ids = ids
            self.names = names
        }

        init(models: [LocalDiffusionModel]) {
            ids = Set(models.map(\.id))
            names = Set(models.map(\.displayName))
        }
    }

    /// Whether `name` names a picture model rather than a language model.
    ///
    /// A remote picture tag or a picture model's id always does. A picture
    /// model's display name does only when no language model of that name is
    /// on disk — a real LLM that happens to share a name keeps working.
    static func isPictureModel(_ name: String, catalog: Catalog, resolvesAsTextModel: Bool) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if RemotePictureModel.parse(tag: trimmed) != nil { return true }
        if catalog.ids.contains(trimmed) { return true }
        if resolvesAsTextModel { return false }
        return catalog.names.contains(trimmed)
    }

    /// The live answer: every listed picture model, and what is on disk.
    @MainActor
    static func isPictureModel(_ name: String) -> Bool {
        isPictureModel(
            name,
            catalog: Catalog(models: LocalDiffusion.shared.listedModels()),
            resolvesAsTextModel: MLXModelDownloader.resolveModelDirectory(name) != nil
        )
    }

    /// The picture model `name` refers to, as an id the picture paths accept:
    /// a remote tag or a local id as is, a display name mapped to its id.
    @MainActor
    static func pictureModelID(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if RemotePictureModel.parse(tag: trimmed) != nil { return trimmed }
        let models = LocalDiffusion.shared.listedModels()
        if let byID = models.first(where: { $0.id == trimmed }) { return byID.id }
        return models.first(where: { $0.displayName == trimmed })?.id
    }
}

// MARK: - The language-model resolver

/// Where a local TEXT model's files are. The only way a model name reaches
/// the LLM loader from the chat.
enum LocalTextModelResolver {
    enum Resolution: Equatable {
        case found(URL)
        /// A language model that isn't downloaded (or is only partly).
        case notDownloaded(String)
        /// A picture model: never loaded as a language model.
        case pictureModel(String)
    }

    static func resolve(
        _ name: String,
        isPictureModel: (String) -> Bool,
        directory: (String) -> URL?
    ) -> Resolution {
        // A real language model on disk wins outright; the picture check
        // already lets a same-named LLM through, but don't even ask.
        if let url = directory(name) { return .found(url) }
        if isPictureModel(name) { return .pictureModel(name) }
        return .notDownloaded(name)
    }

    @MainActor
    static func resolve(_ name: String) -> Resolution {
        resolve(name, isPictureModel: { PictureModelGuard.isPictureModel($0) },
                directory: { MLXModelDownloader.resolveModelDirectory($0) })
    }

    /// The chat's reply when a picture model was asked to write text.
    static func pictureModelMessage(_ name: String) -> String {
        String(localized: "**\(name) is a picture model.** It makes pictures, not replies. To make pictures with it, choose it under **Select Model › Picture Models**; to chat, choose a text model.")
    }

    /// A stored text-model choice that names a picture model (what build 732
    /// could leave behind) goes back to `fallback`. Returns true if it did.
    @discardableResult
    static func healStoredTextModel(
        defaults: UserDefaults = .standard,
        key: String = "SelectedLocalModel",
        fallback: String,
        isPictureModel: (String) -> Bool,
        directory: (String) -> URL?
    ) -> Bool {
        guard let stored = defaults.string(forKey: key),
              directory(stored) == nil,
              isPictureModel(stored)
        else { return false }
        defaults.set(fallback, forKey: key)
        return true
    }
}

// MARK: - Where a send goes

/// What a send in a conversation does.
enum PictureSendRoute: Equatable {
    /// A text conversation: the normal text path (which may still draw when
    /// asked to, with `pictureModelID`).
    case text
    /// A picture conversation whose model is on this device.
    case onDevice(modelID: String)
    /// A picture conversation whose model is on another device: dispatch.
    case remote(deviceID: String, modelID: String)
    /// A picture conversation whose model can't be reached right now.
    case unavailable(modelID: String)
    /// A picture conversation with a picture attached: these models make new
    /// pictures from a prompt and can't edit one.
    case cannotEdit
}

enum PictureConversationRouter {
    static func route(
        for conversation: Conversation,
        hasAttachments: Bool,
        currentDeviceID: String,
        isAvailableHere: (String) -> Bool,
        onlineRemote: [RemotePictureModel]
    ) -> PictureSendRoute {
        guard let chosen = conversation.picturesOnlyModelID else { return .text }
        if hasAttachments { return .cannotEdit }
        if let remote = RemotePictureModel.parse(tag: chosen) {
            if remote.deviceID == currentDeviceID {
                return isAvailableHere(remote.modelID) ? .onDevice(modelID: remote.modelID) : .unavailable(modelID: chosen)
            }
            if onlineRemote.contains(where: { $0.deviceID == remote.deviceID && $0.modelID == remote.modelID }) {
                return .remote(deviceID: remote.deviceID, modelID: remote.modelID)
            }
            return .unavailable(modelID: chosen)
        }
        return isAvailableHere(chosen) ? .onDevice(modelID: chosen) : .unavailable(modelID: chosen)
    }

    @MainActor
    static func route(for conversation: Conversation, hasAttachments: Bool) -> PictureSendRoute {
        route(
            for: conversation,
            hasAttachments: hasAttachments,
            currentDeviceID: DeviceIdentification.deviceID,
            isAvailableHere: { id in LocalDiffusion.shared.selectableModels().contains { $0.id == id } },
            onlineRemote: RemotePictureModel.available(
                on: AriHelpersRegistry.shared.registeredDevices, excluding: DeviceIdentification.deviceID
            )
        )
    }

    /// The pill's name for a picture conversation's model.
    @MainActor
    static func displayName(for tag: String) -> String {
        if let remote = RemotePictureModel.parse(tag: tag) {
            if remote.deviceID == DeviceIdentification.deviceID,
               let here = LocalDiffusion.shared.listedModels().first(where: { $0.id == remote.modelID }) {
                return here.displayName
            }
            if let online = RemotePictureModel.available(
                on: AriHelpersRegistry.shared.registeredDevices, excluding: DeviceIdentification.deviceID
            ).first(where: { $0.deviceID == remote.deviceID && $0.modelID == remote.modelID }) {
                return String(localized: "\(online.name) on \(online.deviceName)")
            }
            return remote.modelID
        }
        return LocalDiffusion.shared.listedModels().first(where: { $0.id == tag })?.displayName ?? tag
    }

    static func unavailableMessage(_ name: String) -> String {
        String(localized: "**\(name) isn't available right now.** It may have been removed, or the device that has it is offline. Choose another picture model under **Select Model › Picture Models**.")
    }

    static var cannotEditMessage: String {
        String(localized: "Picture models make new pictures from a prompt; they can't change an attached picture. Remove the attachment and send the prompt again, or use Photo Studio to edit the picture.")
    }
}
