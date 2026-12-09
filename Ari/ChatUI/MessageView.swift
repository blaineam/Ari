import SwiftUI
import MediaStream
import AVKit
#if os(iOS)
import UIKit
import QuickLook
#else
import AppKit
#endif

// Make URL Identifiable for sheet(item:) usage
extension URL: @retroactive Identifiable {
    public var id: String { self.absoluteString }
}

// Helper view for loading images from local files (including iCloud).
//
// Performance notes:
//   • Uses ImageIO downsampling so only the pixels needed for display are decoded
//     into memory, regardless of the source image resolution.
//   • Shares an NSCache across all instances so LazyVStack cell recycling returns
//     instantly from memory instead of re-hitting disk.
struct LocalImageView: View {
    let url: URL
    let width: CGFloat
    let height: CGFloat
    let strokeColor: Color
    let isPrivate: Bool

    @State private var loadedImage: Image?
    @State private var isLoading = true

    // Shared in-memory cache — survives LazyVStack cell recycling within a session.
    #if os(macOS)
    static let imageCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 200
        return c
    }()
    private static let screenScale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0
    #else
    static let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 200
        return c
    }()
    private static let screenScale: CGFloat = UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 2.0
    #endif

    /// Cache key encodes path, display-pixel size, and encryption status so
    /// the same file shown at different sizes is cached independently.
    var cacheKey: NSString {
        let maxPx = Int(max(width, height) * Self.screenScale)
        return "\(url.path)_\(maxPx)\(isPrivate ? "_enc" : "")" as NSString
    }

    var body: some View {
        Group {
            if let image = loadedImage {
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .clipped()
                    .cornerRadius(20)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(strokeColor, lineWidth: 1)
                    )
                    // Sensitive-content guard: every locally stored chat image
                    // (attached, generated, incoming) is checked before display.
                    // Private media is decrypted in memory only for analysis.
                    .sensitiveContentShield(key: url.absoluteString) { [url, isPrivate] in
                        LocalImageView.plaintextData(url: url, isPrivate: isPrivate)
                    }
            } else if isLoading {
                ProgressView()
                    .frame(width: width, height: height)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(20)
            } else {
                Image(systemName: "photo")
                    .foregroundColor(.secondary)
                    .frame(width: width, height: height)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(20)
            }
        }
        .onAppear {
            // Screenshot demo data: resolve `screenshot-asset://<name>` to a bundled
            // asset-catalog image so canned image/vision scenes render real artwork.
            if url.scheme == ariScreenshotAssetScheme {
                let name = url.host ?? url.lastPathComponent
                #if os(macOS)
                if let img = NSImage(named: name) { self.loadedImage = Image(nsImage: img) }
                #else
                if let img = UIImage(named: name) { self.loadedImage = Image(uiImage: img) }
                #endif
                self.isLoading = false
                return
            }
            // Fast path: serve from cache with no loading flash.
            if let cached = Self.imageCache.object(forKey: cacheKey) {
                #if os(macOS)
                self.loadedImage = Image(nsImage: cached)
                #else
                self.loadedImage = Image(uiImage: cached)
                #endif
                self.isLoading = false
            } else {
                loadImage()
            }
        }
    }

    private func loadImage() {
        let fileURL = url
        let privateConversation = isPrivate
        let maxPixels = max(width, height) * Self.screenScale
        let key = cacheKey

        DispatchQueue.global(qos: .userInitiated).async {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                // File may be an iCloud placeholder — try to trigger a download.
                self.startICloudDownloadIfNeeded()
                return
            }

            // Read raw bytes.
            let rawData: Data
            do {
                rawData = try Data(contentsOf: fileURL)
            } catch {
                self.startICloudDownloadIfNeeded()
                return
            }

            // Decrypt if needed.
            let imageData: Data
            if privateConversation {
                do {
                    imageData = try EncryptionManager.shared.decrypt(rawData)
                } catch {
                    print("LocalImageView: failed to decrypt image: \(error)")
                    DispatchQueue.main.async { self.isLoading = false }
                    return
                }
            } else {
                imageData = rawData
            }

            // Downsample via ImageIO — decodes only the pixels needed for display,
            // keeping memory and CPU usage proportional to the display frame size,
            // not the source image resolution.
            #if os(macOS)
            guard let img = LocalImageView.downsampleNS(data: imageData, maxPixelSize: maxPixels) else {
                DispatchQueue.main.async { self.isLoading = false }
                return
            }
            LocalImageView.imageCache.setObject(img, forKey: key)
            DispatchQueue.main.async {
                self.loadedImage = Image(nsImage: img)
                self.isLoading = false
            }
            #else
            guard let img = LocalImageView.downsampleUI(data: imageData, maxPixelSize: maxPixels) else {
                DispatchQueue.main.async { self.isLoading = false }
                return
            }
            LocalImageView.imageCache.setObject(img, forKey: key)
            DispatchQueue.main.async {
                self.loadedImage = Image(uiImage: img)
                self.isLoading = false
            }
            #endif
        }
    }

    /// Triggers an iCloud download for placeholder files and retries loading after a delay.
    private func startICloudDownloadIfNeeded() {
        var isUbiquitous = false
        if let rv = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]) {
            isUbiquitous = rv.isUbiquitousItem ?? false
        }
        guard isUbiquitous else {
            DispatchQueue.main.async { self.isLoading = false }
            return
        }

        var isDownloaded = false
        if let rv = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]) {
            let status = rv.ubiquitousItemDownloadingStatus
            isDownloaded = (status == .current || status == .downloaded)
        }

        if !isDownloaded {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                print("LocalImageView: started iCloud download for \(url.lastPathComponent)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.loadImage()
                }
            } catch {
                print("LocalImageView: failed to start iCloud download: \(error)")
                DispatchQueue.main.async { self.isLoading = false }
            }
        } else {
            DispatchQueue.main.async { self.isLoading = false }
        }
    }

    // MARK: - Sensitive-content analysis support

    /// Plaintext bytes for the sensitive-content analyzer. Private media is
    /// decrypted IN MEMORY only — nothing derived from it is persisted (the
    /// guard's verdict cache is session-only). Non-file URLs (screenshot demo
    /// assets) return nil, so they are never analyzed or shielded.
    nonisolated static func plaintextData(url: URL, isPrivate: Bool) -> Data? {
        guard url.isFileURL, let raw = try? Data(contentsOf: url) else { return nil }
        if isPrivate {
            return try? EncryptionManager.shared.decrypt(raw)
        }
        return raw
    }

    // MARK: - ImageIO downsampling

    #if os(macOS)
    private static func downsampleNS(data: Data, maxPixelSize: CGFloat) -> NSImage? {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
    #else
    static func downsampleUI(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    #endif
}

// Helper view for loading videos from local files (including encrypted)
struct LocalVideoView: View {
    let url: URL
    let isPrivate: Bool

    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var loadError = false

    var body: some View {
        Group {
            if let player = player {
                PlatformVideoPlayer(player: player)
                    .onAppear {
                        // Configure audio session for playback
                        #if os(iOS)
                        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                        try? AVAudioSession.sharedInstance().setActive(true)
                        #endif
                        player.isMuted = false
                        player.volume = 1.0
                        player.play()
                    }
                    .onDisappear {
                        player.pause()
                    }
            } else if isLoading {
                ZStack {
                    Color.black.opacity(0.1)
                    ProgressView()
                }
            } else {
                ZStack {
                    Color.black.opacity(0.1)
                    VStack {
                        Image(systemName: "video.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("Video unavailable")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .onAppear {
            loadVideo()
        }
    }

    private func loadVideo() {
        Task {
            await loadVideoAsync()
        }
    }

    private func loadVideoAsync() async {
        guard FileManager.default.fileExists(atPath: url.path) else {
            DispatchQueue.main.async {
                self.isLoading = false
                self.loadError = true
            }
            return
        }

        if isPrivate {
            // Decrypt video to temporary file
            do {
                let encryptedData = try Data(contentsOf: url)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)

                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("video_\(UUID().uuidString).mp4")
                try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])

                DispatchQueue.main.async {
                    self.player = AVPlayer(url: tempURL)
                    self.isLoading = false
                }
            } catch {
                print("Failed to decrypt video: \(error)")
                DispatchQueue.main.async {
                    self.isLoading = false
                    self.loadError = true
                }
            }
        } else {
            DispatchQueue.main.async {
                self.player = AVPlayer(url: self.url)
                self.isLoading = false
            }
        }
    }
}

// Video thumbnail view with play button overlay (for gallery tap).
//
// Performance note: thumbnail generation via AVAssetImageGenerator is expensive.
// A shared NSCache prevents regenerating the same thumbnail on LazyVStack recycles.
struct VideoThumbnailView: View {
    let url: URL
    let isPrivate: Bool

    @State private var thumbnail: Image?
    @State private var isLoading = true
    @State private var loadError = false

    // Shared thumbnail cache — keyed on the source video path.
    #if os(macOS)
    static let thumbCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 50
        return c
    }()
    #else
    static let thumbCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 50
        return c
    }()
    #endif

    var cacheKey: NSString { url.path as NSString }

    var body: some View {
        ZStack {
            if let thumbnail = thumbnail {
                thumbnail
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if isLoading {
                Color.black.opacity(0.1)
                ProgressView()
            } else {
                Color.black.opacity(0.1)
                VStack {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("Video unavailable")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            // Play button overlay
            if thumbnail != nil || !isLoading {
                Circle()
                    .fill(Color.black.opacity(0.5))
                    .frame(width: 50, height: 50)
                    .overlay(
                        Image(systemName: "play.fill")
                            .foregroundColor(.white)
                            .font(.title2)
                            .offset(x: 2)
                    )
            }
        }
        .clipped()
        .onAppear {
            // Serve from cache synchronously if available.
            if let cached = Self.thumbCache.object(forKey: cacheKey) {
                #if os(macOS)
                self.thumbnail = Image(nsImage: cached)
                #else
                self.thumbnail = Image(uiImage: cached)
                #endif
                self.isLoading = false
            } else {
                loadThumbnail()
            }
        }
    }

    private func loadThumbnail() {
        Task {
            await loadThumbnailAsync()
        }
    }

    private func loadThumbnailAsync() async {
        guard FileManager.default.fileExists(atPath: url.path) else {
            await MainActor.run {
                self.isLoading = false
                self.loadError = true
            }
            return
        }

        var videoURL = url
        // The decrypted copy exists only long enough to read one frame.
        defer { if videoURL != url { try? FileManager.default.removeItem(at: videoURL) } }

        if isPrivate {
            do {
                let encryptedData = try Data(contentsOf: url)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("thumb_\(UUID().uuidString).mp4")
                try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
                videoURL = tempURL
            } catch {
                await MainActor.run {
                    self.isLoading = false
                    self.loadError = true
                }
                return
            }
        }

        let asset = AVURLAsset(url: videoURL)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true

        do {
            let cgImage = try await imageGenerator.image(at: .zero).image
            let key = cacheKey
            await MainActor.run {
                #if os(iOS)
                let img = UIImage(cgImage: cgImage)
                Self.thumbCache.setObject(img, forKey: key)
                self.thumbnail = Image(uiImage: img)
                #else
                let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                Self.thumbCache.setObject(img, forKey: key)
                self.thumbnail = Image(nsImage: img)
                #endif
                self.isLoading = false
            }
        } catch {
            await MainActor.run {
                self.isLoading = false
                self.loadError = true
            }
        }
    }
}

struct MessageView: View {
    var currentMessage: Message
    var isPrivate: Bool = false
    var onRetry: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onRepeat: (() -> Void)? = nil
    var onSwitchModel: ((ModelProvider, String) -> Void)? = nil
    var onOpenInGallery: ((String) -> Void)? = nil  // Takes image filename
    var onOpenVideoInGallery: ((String) -> Void)? = nil  // Takes video filename
    /// Conversation whose in-flight Draw Things preview belongs to this message.
    /// Set only for the trailing assistant message; this view subscribes to the
    /// progress store itself so a new preview repaints one bubble rather than
    /// the whole chat.
    var livePreviewConversationID: UUID? = nil

    /// Surfaced when an upscale can't run — a model that won't download, an
    /// image past the processor's limit — so the menu item doesn't just do
    /// nothing.
    @State private var upscaleError: String?

    /// Whether this message's negative prompt is expanded. Collapsed by
    /// default: it is there to be checked, not read every time.
    @State private var showNegativePrompt = false

    /// The clip a processing sheet is open for.
    @State private var pipelineSource: URL?
    @State private var editingPicture: EditablePicture?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif


    /// The in-flight preview for this message — from this device when it's the
    /// one generating, or from the executing device on a remote dispatch. Both
    /// render in the bubble; a remote run shouldn't look different from a local
    /// one just because the pixels arrived over the network.
    #if os(iOS)
    @State private var previewURL: URL?
    @State private var showShareSheet = false
    @State private var shareItem: Any?
    #elseif os(macOS)
    @State private var showShareSheet = false
    @State private var shareItem: Any?
    @State private var showingTurnDiffSheet = false
    @State private var turnDiffContent: String = ""
    @State private var loadingTurnDiff = false
    @ObservedObject private var snapshotManager = ConversationSnapshotManager.shared
    #endif

    // Note: downloadFromiCloudIfNeeded is no longer needed as LocalImageView handles this

    /// Returns human-readable content for display:
    /// - Bot messages: strips raw tool call JSON blocks
    /// - User messages containing tool results: converts to readable summary
    private var displayContent: String {
        Self.displayContent(for: currentMessage.content,
                            isCurrentUser: currentMessage.isCurrentUser)
    }

    /// Memoized because this is read from `body`, and SwiftUI re-evaluates a
    /// body far more often than the text changes. `stripToolCalls` runs several
    /// NSRegularExpression passes over the WHOLE message; on long conversations
    /// that showed up on device as repeated 0.4-0.5s main-thread stalls with
    /// `ToolCallParser.extractBareToolJSON` sitting under `MessageView.body`.
    ///
    /// Message text is immutable for a given render, so the content string is a
    /// sound cache key. Bounded so a long session cannot grow it without limit.
    private static let displayCacheLock = NSLock()
    nonisolated(unsafe) private static var displayCache: [String: String] = [:]
    private static let displayCacheLimit = 400

    static func displayContent(for content: String, isCurrentUser: Bool) -> String {
        let key = (isCurrentUser ? "u\u{1}" : "b\u{1}") + content

        displayCacheLock.lock()
        if let hit = displayCache[key] {
            displayCacheLock.unlock()
            return hit
        }
        displayCacheLock.unlock()

        let computed: String
        if !isCurrentUser && content == defaultMessage.content {
            // The welcome line is stored in English on purpose — it is the
            // sentinel every "is this conversation still empty?" check compares
            // against, and conversations on disk already carry it. Translate at
            // display time so the greeting matches the user's locale while the
            // stored value stays comparable.
            computed = String(localized: "How can I help?")
        } else if !isCurrentUser {
            let stripped = ToolCallParser.stripToolCalls(from: content)
            computed = stripped.isEmpty ? content : stripped
        } else if ToolCallParser.isToolResultMessage(content) {
            computed = ToolCallParser.humanReadableFromRawResult(content)
        } else {
            computed = content
        }

        displayCacheLock.lock()
        // Crude eviction: a chat view only ever shows a screenful, so dropping
        // everything when the cap is hit costs one recompute per visible row.
        if displayCache.count >= displayCacheLimit { displayCache.removeAll(keepingCapacity: true) }
        displayCache[key] = computed
        displayCacheLock.unlock()
        return computed
    }

    @ViewBuilder
    private func negativePromptDisclosure(_ negative: String) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showNegativePrompt.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showNegativePrompt ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Image(systemName: "minus.circle")
                        .font(.caption2)
                    Text("Negative prompt")
                        .font(.caption2)
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.12))
                .cornerRadius(8)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("message.negativePrompt.toggle")

            if showNegativePrompt {
                Text(verbatim: negative)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.secondary.opacity(0.08))
                    .cornerRadius(8)
                    .accessibilityIdentifier("message.negativePrompt.body")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 50)
    }

    /// The shield's key and poster bytes for this message's video.
    private var videoShieldItem: ChatViewVideoMediaItem {
        ChatViewVideoMediaItem(filename: currentMessage.videoFilename ?? "", isPrivate: isPrivate)
    }

    var body: some View {
        VStack(alignment: currentMessage.isCurrentUser ? .trailing : .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 10) {
                if !currentMessage.isCurrentUser {
    //                Image(systemName: "person.circle.fill")
    //                    .resizable()
    //                    .frame(width: 40, height: 40, alignment: .center)
    //                    .cornerRadius(20)
                } else {
                    Spacer()
                }
                VStack(alignment: currentMessage.isCurrentUser ? .trailing : .leading, spacing: 4) {
                    // Streaming text is read inside this leaf, so an arriving
                    // token redraws one bubble instead of republishing the
                    // conversation and rebuilding the whole chat view.
                    StreamingMessageCell(
                        messageID: currentMessage.id,
                        committedContent: displayContent,
                        isCurrentUser: currentMessage.isCurrentUser,
                        timestamp: currentMessage.timestamp,
                        onRetry: onRetry,
                        onDelete: onDelete,
                        onRepeat: onRepeat
                    )

                    #if os(macOS)
                    // "Diff since here" — only on user messages, only when we
                    // have a snapshot AND that snapshot would produce a
                    // non-empty diff right now (i.e. something actually
                    // changed since this turn was sent). Without the
                    // hasChanges gate the button was permanently visible
                    // on every user message that had a snapshot, including
                    // ones the bot never modified anything for.
                    if currentMessage.isCurrentUser,
                       snapshotManager.hasSnapshot(forMessageID: currentMessage.id),
                       snapshotManager.hasChanges(forMessageID: currentMessage.id) {
                        Button {
                            loadingTurnDiff = true
                            Task {
                                let diff = await snapshotManager.diffSinceMessage(currentMessage.id) ?? "No snapshot found for this turn."
                                await MainActor.run {
                                    turnDiffContent = diff
                                    loadingTurnDiff = false
                                    showingTurnDiffSheet = true
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if loadingTurnDiff {
                                    ProgressView().scaleEffect(0.5)
                                        .frame(width: 10, height: 10)
                                } else {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.caption2)
                                }
                                Text("Diff since here")
                                    .font(.caption2)
                            }
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.12))
                            .cornerRadius(8)
                        }
                        .buttonStyle(.plain)
                        .help("Show every workspace change since this message was sent")
                    }
                    #endif
                }
            }
            
            // What this prompt was steered AWAY from. Collapsed under the
            // message so the conversation shows, at a glance, that a negative
            // prompt was in force — and what it was, in one tap.
            if currentMessage.isCurrentUser,
               let negative = currentMessage.negativePrompt,
               !negative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                negativePromptDisclosure(negative)
            }

            // Live preview of an in-flight Draw Things generation, in its own
            // view so sampling progress redraws only the preview — see
            // LiveGenerationPreview. MessageView must NOT observe the progress
            // stores, or every message in the list (and the media gallery with
            // them) rebuilds on every sampling step.
            LiveGenerationPreview(
                conversationID: livePreviewConversationID,
                anchoredToUserMessage: currentMessage.isCurrentUser
            )
            .sheet(item: $editingPicture) { picture in
                PhotoStudioView(image: picture.image, onSave: picture.onSave)
            }
            .sheet(item: $pipelineSource) { source in
                VideoPipelineSheet(source: source) { finished in
                    #if os(macOS)
                    _ = NSWorkspace.shared.open(finished)
                    #else
                    previewURL = finished
                    #endif
                }
            }

            // Display user-provided images if present
            if currentMessage.isCurrentUser, let userImageURLs = currentMessage.getUserImageURLs(isPrivate: isPrivate), !userImageURLs.isEmpty {
                if userImageURLs.count == 1 {
                    // Single image - use existing layout
                    let userImageURL = userImageURLs[0]
                    if userImageURL.isFileURL || userImageURL.scheme == ariScreenshotAssetScheme {
                        LocalImageView(
                            url: userImageURL,
                            width: 200,
                            height: 200,
                            strokeColor: Color.blue.opacity(0.3),
                            isPrivate: isPrivate
                        )
                        .onTapGesture {
                            Task {
                                await openImagePreview(url: userImageURL)
                            }
                        }
                        #if os(macOS)
                        .onDrag {
                            if isPrivate {
                                if let encryptedData = try? Data(contentsOf: userImageURL),
                                   let decryptedData = try? EncryptionManager.shared.decrypt(encryptedData) {
                                    let tempURL = FileManager.default.temporaryDirectory
                                        .appendingPathComponent("drag_\(UUID().uuidString).png")
                                    try? decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
                                    return NSItemProvider(object: tempURL as NSURL)
                                }
                                return NSItemProvider()
                            } else {
                                return NSItemProvider(object: userImageURL as NSURL)
                            }
                        }
                        #endif
                        .padding(.horizontal, currentMessage.isCurrentUser ? 0 : 50)
                    } else {
                        // Remote URL - use AsyncImage
                        AsyncImage(url: userImageURL) { image in
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 200, height: 200)
                            .clipped()
                            .cornerRadius(20)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(Color.blue.opacity(0.3), lineWidth: 1)
                            )
                            .sensitiveContentShield(key: userImageURL.absoluteString) { [userImageURL] in
                                try? await URLSession.shared.data(from: userImageURL).0
                            }
                    } placeholder: {
                        ProgressView()
                            .frame(width: 200, height: 200)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(20)
                        }
                        .onTapGesture {
                            Task { await openRemotePreviewIfAllowed(url: userImageURL) }
                        }
                        .padding(.horizontal, currentMessage.isCurrentUser ? 0 : 50)
                    }
                } else {
                    // Multiple images - use horizontal scroll
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(userImageURLs.enumerated()), id: \.offset) { index, userImageURL in
                                if userImageURL.isFileURL || userImageURL.scheme == ariScreenshotAssetScheme {
                                    LocalImageView(
                                        url: userImageURL,
                                        width: 120,
                                        height: 120,
                                        strokeColor: Color.blue.opacity(0.3),
                                        isPrivate: isPrivate
                                    )
                                    .onTapGesture {
                                        Task {
                                            await openImagePreview(url: userImageURL)
                                        }
                                    }
                                    #if os(macOS)
                                    .onDrag {
                                        if isPrivate {
                                            if let encryptedData = try? Data(contentsOf: userImageURL),
                                               let decryptedData = try? EncryptionManager.shared.decrypt(encryptedData) {
                                                let tempURL = FileManager.default.temporaryDirectory
                                                    .appendingPathComponent("drag_\(UUID().uuidString).png")
                                                try? decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
                                                return NSItemProvider(object: tempURL as NSURL)
                                            }
                                            return NSItemProvider()
                                        } else {
                                            return NSItemProvider(object: userImageURL as NSURL)
                                        }
                                    }
                                    #endif
                                } else {
                                    // Remote URL - use AsyncImage
                                    AsyncImage(url: userImageURL) { image in
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 120, height: 120)
                                        .clipped()
                                        .cornerRadius(15)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 15)
                                                .stroke(Color.blue.opacity(0.3), lineWidth: 1)
                                        )
                                        .sensitiveContentShield(key: userImageURL.absoluteString,
                                                                cornerRadius: 15) { [userImageURL] in
                                            try? await URLSession.shared.data(from: userImageURL).0
                                        }
                                } placeholder: {
                                    ProgressView()
                                        .frame(width: 120, height: 120)
                                        .background(Color.secondary.opacity(0.1))
                                        .cornerRadius(15)
                                    }
                                    .onTapGesture {
                                        Task { await openRemotePreviewIfAllowed(url: userImageURL) }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                    .padding(.horizontal, currentMessage.isCurrentUser ? 0 : 50)
                }
            }
            
            // Display attached documents if present  
            if currentMessage.isCurrentUser, let documentURLs = currentMessage.attachedDocumentURLs, !documentURLs.isEmpty {
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(documentURLs, id: \.self) { url in
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text.fill")
                                .foregroundColor(.blue)
                                .font(.system(size: 12))
                            Text(url.lastPathComponent)
                                .font(.caption)
                                .foregroundColor(.blue)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.blue.opacity(0.1))
                        .cornerRadius(20)
                    }
                }
                .padding(.trailing, currentMessage.isCurrentUser ? 0 : 50)
            }
            
            // Display AI-generated image if present
            if let imageURL = currentMessage.getImageURL(isPrivate: isPrivate) {
                VStack(alignment: .leading, spacing: 8) {
                    // Its own leaf view — see MediaEnhancementStatusView for why
                    // this message must not observe the service directly.
                    MediaEnhancementStatusView()
                    if let upscaleError {
                        Text(upscaleError)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    // For local files, use LocalImageView for proper iCloud handling
                    if imageURL.isFileURL || imageURL.scheme == ariScreenshotAssetScheme {
                        LocalImageView(
                            url: imageURL,
                            width: 250,
                            height: 250,
                            strokeColor: Color.secondary.opacity(0.2),
                            isPrivate: isPrivate
                        )
                        .onTapGesture {
                            // For bot-generated images, open in media gallery; for user images, use QuickLook
                            if !currentMessage.isCurrentUser, let filename = currentMessage.imageFilename {
                                onOpenInGallery?(filename)
                            } else {
                                Task {
                                    await openImagePreview(url: imageURL)
                                }
                            }
                        }
                        #if os(macOS)
                        .onDrag {
                            // Prepare the image for dragging
                            if isPrivate {
                                // For private images, create a temporary decrypted file
                                if let encryptedData = try? Data(contentsOf: imageURL),
                                   let decryptedData = try? EncryptionManager.shared.decrypt(encryptedData) {
                                    let tempURL = FileManager.default.temporaryDirectory
                                        .appendingPathComponent("drag_\(UUID().uuidString).png")
                                    try? InvisibleWatermark.markIfEnabled(decryptedData)
                                        .write(to: tempURL, options: [.atomic, .completeFileProtection])
                                    return NSItemProvider(object: tempURL as NSURL)
                                }
                                return NSItemProvider()
                            } else {
                                // Dragged out of the app is an export like any
                                // other, so the copy that leaves carries the mark.
                                let dragged = InvisibleWatermark.markedCopyForExport(of: imageURL) ?? imageURL
                                return NSItemProvider(object: dragged as NSURL)
                            }
                        }
                        #endif
                        .contextMenu {
                            // Timestamp label at the top
                            Label(formatTimestamp(currentMessage.timestamp), systemImage: "clock")

                            Divider()

                            Button(action: { edit(imageURL) }) {
                                Label("Edit…", systemImage: "slider.horizontal.below.square.filled.and.square")
                            }

                            Button(action: { checkWatermark(imageURL) }) {
                                Label("Check for Ari's mark", systemImage: "checkmark.seal")
                            }

                            Divider()

                            ForEach(MediaModelCatalog.offeredRoles, id: \.rawValue) { role in
                                let models = MediaModelCatalog.models(for: role)
                                if models.count == 1, let model = models.first {
                                    Button(action: { enhance(imageURL, with: model) }) {
                                        Label(role.label, systemImage: role.symbol)
                                    }
                                } else {
                                    Menu {
                                        ForEach(models) { model in
                                            Button(action: { enhance(imageURL, with: model) }) {
                                                Text(model.displayName)
                                            }
                                        }
                                    } label: {
                                        Label(role.label, systemImage: role.symbol)
                                    }
                                }
                            }

                            Divider()

                            Button(action: {
                                if let filename = currentMessage.imageFilename {
                                    onOpenInGallery?(filename)
                                }
                            }) {
                                Label("Open in Media Gallery", systemImage: "photo.on.rectangle.angled")
                            }

                            Button(action: {
                                Task {
                                    await prepareAndShareBotImage(imageURL: imageURL)
                                }
                            }) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }

                            if let provider = currentMessage.generatedByProvider,
                               let model = currentMessage.generatedByModel {
                                Button(action: {
                                    onSwitchModel?(provider, model)
                                }) {
                                    Label("Switch to \(model)", systemImage: "arrow.triangle.2.circlepath")
                                }
                            }

                            Button(action: {
                                #if os(iOS)
                                UIPasteboard.general.string = currentMessage.content
                                #elseif os(macOS)
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(currentMessage.content, forType: .string)
                                #endif
                            }) {
                                Label("Copy Message", systemImage: "doc.on.doc")
                            }

                            Button(action: {
                                onDelete?()
                            }) {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .padding(.horizontal, !currentMessage.isCurrentUser ? 0 : 50)
                    } else {
                        // Remote URL - use AsyncImage
                        AsyncImage(url: imageURL) { image in
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 250, height: 250)
                            .clipped()
                            .cornerRadius(20)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                            .sensitiveContentShield(key: imageURL.absoluteString) { [imageURL] in
                                try? await URLSession.shared.data(from: imageURL).0
                            }
                    } placeholder: {
                        ProgressView()
                            .frame(width: 250, height: 250)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(20)
                        }
                        .onTapGesture {
                            Task { await openRemotePreviewIfAllowed(url: imageURL) }
                        }
                    }

                    // Display model information below the image for AI-generated images
                    if !currentMessage.isCurrentUser,
                       let provider = currentMessage.generatedByProvider,
                       let model = currentMessage.generatedByModel {
                        Button(action: {
                            onSwitchModel?(provider, model)
                        }) {
                            Text(getModelDisplayName(provider: provider, model: model))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.15))
                                .cornerRadius(8)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .padding(.horizontal, !currentMessage.isCurrentUser ? 0 : 50)
                    }
                }
            } else {
                // Display model information for non-image AI-generated messages
                if !currentMessage.isCurrentUser,
                   let provider = currentMessage.generatedByProvider,
                   let model = currentMessage.generatedByModel {
                    Button(action: {
                        onSwitchModel?(provider, model)
                    }) {
                        Text(getModelDisplayName(provider: provider, model: model))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.15))
                            .cornerRadius(8)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }

            // Display AI-generated video if present
            if let videoURL = currentMessage.getVideoURL(isPrivate: isPrivate) {
                VStack(alignment: .leading, spacing: 8) {
                    VideoThumbnailView(
                        url: videoURL,
                        isPrivate: isPrivate
                    )
                    .frame(width: 300, height: 170)
                    .cornerRadius(15)
                    .overlay(
                        RoundedRectangle(cornerRadius: 15)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
                    .onTapGesture {
                        // Open in media gallery
                        if let filename = currentMessage.videoFilename {
                            onOpenVideoInGallery?(filename)
                        }
                    }
                    // Same shield, and same verdict key as the gallery: the
                    // poster frame stands in for the clip.
                    .sensitiveContentShield(key: videoShieldItem.sensitiveShieldKey) { [videoShieldItem] in
                        await videoShieldItem.sensitivePlaintextData()
                    }
                    .contextMenu {
                        Label(formatTimestamp(currentMessage.timestamp), systemImage: "clock")
                        Divider()

                        // A generated clip is short and steps visibly; filling
                        // in the frames between the ones a model produced is
                        // the cheapest thing that makes it watchable.
                        Button(action: { pipelineSource = videoURL }) {
                            Label("Process video…", systemImage: "slider.horizontal.3")
                        }

                        Button(action: { smooth(videoURL, multiplier: 2) }) {
                            Label("Smooth — twice the frames", systemImage: "wand.and.rays")
                        }
                        Button(action: { smooth(videoURL, multiplier: 4) }) {
                            Label("Smooth — four times the frames", systemImage: "wand.and.rays")
                        }

                        Divider()

                        Button(action: {
                            if let filename = currentMessage.videoFilename {
                                onOpenVideoInGallery?(filename)
                            }
                        }) {
                            Label("Open in Media Gallery", systemImage: "play.rectangle.on.rectangle")
                        }

                        Button(action: {
                            Task {
                                await prepareAndShareVideo(videoURL: videoURL)
                            }
                        }) {
                            Label("Share Video", systemImage: "square.and.arrow.up")
                        }

                        #if os(macOS)
                        Button(action: {
                            NSWorkspace.shared.activateFileViewerSelecting([videoURL])
                        }) {
                            Label("Show in Finder", systemImage: "folder")
                        }
                        #endif

                        Divider()

                        // This menu replaces the message's own on the video,
                        // so it has to offer Delete itself.
                        Button(role: .destructive, action: {
                            onDelete?()
                        }) {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .accessibilityIdentifier("chat.message.video")

                    // Display model information below the video
                    if !currentMessage.isCurrentUser,
                       let provider = currentMessage.generatedByProvider,
                       let model = currentMessage.generatedByModel {
                        Button(action: {
                            onSwitchModel?(provider, model)
                        }) {
                            Text(getModelDisplayName(provider: provider, model: model))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.15))
                                .cornerRadius(8)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, currentMessage.isCurrentUser ? 50 : 0)
            }

            // Display video generation progress if in progress
            if let status = currentMessage.videoGenerationStatus,
               status == .queued || status == .inProgress {
                HStack(spacing: 10) {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Generating video...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let progress = currentMessage.videoGenerationProgress {
                            ProgressView(value: Double(progress) / 100.0)
                                .progressViewStyle(LinearProgressViewStyle())
                                .frame(width: 100)
                            Text("\(progress)%")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 50)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        #if os(iOS)
        .sheet(item: $previewURL) { url in
            QuickLookImageView(url: url)
                .onAppear {
                    print("📱 Sheet: Creating QuickLookImageView with URL: \(url.path)")
                }
        }
        .sheet(isPresented: $showShareSheet) {
            if let item = shareItem {
                ShareSheet(items: [item])
            }
        }
        #elseif os(macOS)
        .background(
            Group {
                if showShareSheet, let item = shareItem {
                    ShareSheetMac(items: [item], isPresented: $showShareSheet)
                }
            }
        )
        .sheet(isPresented: $showingTurnDiffSheet) {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "arrow.triangle.branch")
                        .foregroundColor(.orange)
                    Text("Changes Since Your Message")
                        .font(.headline)
                    Spacer()
                    Button("Done") { showingTurnDiffSheet = false }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .padding()
                Divider()
                ScrollView {
                    if turnDiffContent.hasPrefix("No changes") {
                        Text(turnDiffContent)
                            .font(.body)
                            .foregroundColor(.secondary)
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        GitDiffView(result: turnDiffContent)
                            .padding()
                    }
                }
            }
            .frame(minWidth: 600, idealWidth: 850, minHeight: 400, idealHeight: 650)
        }
        #endif
    }

    // Helper function to get model display name
    private func getModelDisplayName(provider: ModelProvider, model: String) -> String {
        return ModelSelectionHelper.getDisplayName(for: model, provider: provider)
    }

    // Helper function to prepare bot image for sharing
    @MainActor
    private func prepareAndShareBotImage(imageURL: URL) async {
        if isPrivate {
            // Decrypt and save to temporary file for sharing
            do {
                let encryptedData = try Data(contentsOf: imageURL)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)

                // Save to temporary file
                let tempDir = FileManager.default.temporaryDirectory
                let tempURL = tempDir.appendingPathComponent("share_\(UUID().uuidString).png")
                try InvisibleWatermark.markIfEnabled(decryptedData)
                    .write(to: tempURL, options: [.atomic, .completeFileProtection])

                shareItem = tempURL
                showShareSheet = true
            } catch {
                print("❌ Failed to decrypt image for sharing: \(error)")
            }
        } else {
            // Not encrypted, check if file exists
            if FileManager.default.fileExists(atPath: imageURL.path) {
                // A marked copy when the stored one carries no mark, which is
                // every picture generated before the feature shipped.
                shareItem = InvisibleWatermark.markedCopyForExport(of: imageURL) ?? imageURL
                showShareSheet = true
            } else {
                // Try to download from iCloud first
                do {
                    try FileManager.default.startDownloadingUbiquitousItem(at: imageURL)

                    // Wait a bit for download to start
                    try await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds

                    if FileManager.default.fileExists(atPath: imageURL.path) {
                        shareItem = InvisibleWatermark.markedCopyForExport(of: imageURL) ?? imageURL
                        showShareSheet = true
                    } else {
                        print("⚠️ Image file not available for sharing after iCloud download attempt")
                    }
                } catch {
                    print("❌ Failed to prepare image for sharing: \(error)")
                }
            }
        }
    }

    // Helper function to prepare video for sharing
    @MainActor
    private func prepareAndShareVideo(videoURL: URL) async {
        if isPrivate {
            // Decrypt and save to temporary file for sharing
            do {
                let encryptedData = try Data(contentsOf: videoURL)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)

                // Save to temporary file
                let tempDir = FileManager.default.temporaryDirectory
                let tempURL = tempDir.appendingPathComponent("share_\(UUID().uuidString).mp4")
                try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])

                shareItem = tempURL
                showShareSheet = true
            } catch {
                print("❌ Failed to decrypt video for sharing: \(error)")
            }
        } else {
            // Not encrypted, share directly
            if FileManager.default.fileExists(atPath: videoURL.path) {
                shareItem = videoURL
                showShareSheet = true
            } else {
                print("⚠️ Video file not available for sharing")
            }
        }
    }

    /// Opens the fullscreen preview for a REMOTE image only after the
    /// sensitive-content guard clears it (fail closed — USER QA build 554:
    /// every fullscreen viewer goes through the guard pipeline).
    @MainActor
    private func openRemotePreviewIfAllowed(url: URL) async {
        let allowed = await SensitiveMediaGuard.shared.allowsUnshieldedDisplay(
            forKey: url.absoluteString,
            dataProvider: { [url] in try? await URLSession.shared.data(from: url).0 }
        )
        guard allowed else {
            print("🛡️ Remote preview blocked by sensitive-content guard")
            return
        }
        #if os(iOS)
        previewURL = url
        #else
        if AttachmentReferences.isMediaFileForSystemOpen(url) { NSWorkspace.shared.open(url) }
        #endif
    }

    // Helper function to prepare image for preview (with decryption if needed)
    @MainActor
    /// Runs one of the catalogued models over a generated image and opens the
    /// result.
    ///
    /// The work happens off the main actor; only the decrypt and the preview
    /// touch it. A private image is decrypted through the same path the view
    /// uses, so nothing writes plaintext anywhere the original wasn't already.
    /// Opens the picture in the canvas editor.
    ///
    /// A window on the Mac, where an editor wants the screen and wants to stay
    /// open next to the conversation it came from; a sheet on iOS, where it
    /// takes the screen anyway.
    private func edit(_ url: URL) {
        guard let data = LocalImageView.plaintextData(url: url, isPrivate: isPrivate),
              let image = PhotoLoader.image(from: data) else {
            upscaleError = "Couldn't read that image."
            return
        }
        let keep: (CGImage) -> Void = { edited in save(edited, basedOn: url) }
        #if os(macOS)
        PhotoStudioCoordinator.shared.open(image, onSave: keep)
        openWindow(id: PhotoStudioWindow.windowID)
        #else
        editingPicture = EditablePicture(image: image, onSave: keep)
        #endif
    }

    /// Writes an edited picture out beside the original and shows it.
    ///
    /// Beside, never over: the conversation's copy is the record of what the
    /// model produced, and an editor that silently rewrote it would make that
    /// record unreliable for the one thing it is for.
    private func save(_ image: CGImage, basedOn url: URL) {
        Task {
            do {
                let destination = TempFileManager.shared.createTempURL(
                    filename: "edited", ext: "png"
                )
                guard let png = image.drawThingsPNGData() else {
                    throw MediaEnhancementError.processingFailed("couldn't encode the result")
                }
                // Same rule as the enhancement path: a private conversation's
                // images are encrypted at rest, and every reader decrypts based
                // on `isPrivate` rather than on what the file turns out to hold.
                let payload = isPrivate ? try EncryptionManager.shared.encrypt(png) : png
                _ = try TempFileManager.shared.write(
                    payload, to: destination, options: [.atomic, .completeFileProtection]
                )
                await openImagePreview(url: destination)
            } catch {
                await MainActor.run { upscaleError = error.localizedDescription }
            }
        }
    }

    private func enhance(_ url: URL, with model: MediaModel) {
        Task {
            guard let data = LocalImageView.plaintextData(url: url, isPrivate: isPrivate),
                  let image = PhotoLoader.image(from: data) else {
                await MainActor.run { upscaleError = "Couldn't read that image." }
                return
            }
            do {
                let result: CGImage
                if model.role == .upscale, model.id == MediaModelCatalog.realESRGANx4.id {
                    // Apple's processor first for the default upscale, since it
                    // needs no download when its model is present.
                    result = try await MediaEnhancementService.shared
                        .upscaleUsingBestAvailable(image: image, preferring: model)
                } else {
                    result = try await MediaEnhancementService.shared.run(model, on: image)
                }
                let destination = TempFileManager.shared.createTempURL(
                    filename: model.id, ext: "png"
                )
                guard let png = result.drawThingsPNGData() else {
                    throw MediaEnhancementError.processingFailed("couldn't encode the result")
                }
                // A private conversation's images are encrypted at rest, and
                // every reader here — the preview, the sensitive-content guard
                // — decrypts based on `isPrivate` rather than on what the file
                // turns out to hold. Writing the upscale as plaintext both
                // broke the preview and left a clear copy of a private image
                // sitting in the temporary directory.
                let payload = isPrivate ? try EncryptionManager.shared.encrypt(png) : png
                _ = try TempFileManager.shared.write(
                    payload, to: destination, options: [.atomic, .completeFileProtection]
                )
                await openImagePreview(url: destination)
            } catch {
                await MainActor.run { upscaleError = error.localizedDescription }
            }
        }
    }

    /// Reports whether a picture carries Ari's invisible mark.
    ///
    /// Deliberately says what a negative means: a picture that has been both
    /// cropped and resized, or shrunk very far, loses the mark, so "not found"
    /// is not the same as "definitely not generated", and a tool that blurred
    /// those two would be worse than none.
    ///
    /// Which of the two marks answered is worth showing rather than hiding: it
    /// says what has been done to the picture since Ari made it.
    private func checkWatermark(_ url: URL) {
        Task {
            guard let data = LocalImageView.plaintextData(url: url, isPrivate: isPrivate),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                await MainActor.run { upscaleError = "Couldn't read that image." }
                return
            }
            let found = InvisibleWatermark.detect(in: image)
            await MainActor.run {
                if let found {
                    let history: String
                    switch found.kind {
                    case .tiled:
                        history = found.wasRealigned
                            ? " It has been cropped since it was made." : ""
                    case .legacyScale:
                        history = " It has been resized, and was marked by an earlier "
                            + "version of Ari."
                    case .legacyBlock, .legacyRaster:
                        history = " It was marked by an earlier version of Ari."
                    }
                    // Coverage is only worth mentioning when it was thin: it is
                    // how much of the picture had enough detail to carry the
                    // mark at all, and a low number is the honest reason a
                    // reading is less certain than usual.
                    let thin = found.coverage < 0.9
                        ? String(format: " Only %.0f%% of the mark had enough detail to "
                                 + "carry it.", found.coverage * 100)
                        : ""
                    // %04X is a minimum width, not a maximum: a current
                    // 16-bit identifier prints as four digits and an older
                    // 32-bit one prints in full, which is what both want.
                    upscaleError = String(
                        format: "Ari's mark is present (id %04X, %.0f%% agreement).",
                        found.payload.identifier, found.confidence * 100
                    ) + history + thin
                } else {
                    upscaleError = "No mark found. Resizing removes it, and a picture with "
                        + "large areas of flat colour may never have carried one, so this "
                        + "doesn't prove the picture wasn't generated."
                }
            }
        }
    }

    /// Interpolates a generated clip up to a higher frame rate and reveals it.
    private func smooth(_ url: URL, multiplier: Int) {
        Task {
            let source: URL
            if isPrivate {
                // The processor reads the file with AVFoundation, which can't
                // see through the encryption, so a private clip is decrypted to
                // a temporary file for the duration.
                guard let data = LocalImageView.plaintextData(url: url, isPrivate: true) else {
                    await MainActor.run { upscaleError = "Couldn't read that clip." }
                    return
                }
                let clear = TempFileManager.shared.createTempURL(filename: "clip", ext: "mp4")
                do {
                    _ = try TempFileManager.shared.write(
                        data, to: clear, options: [.atomic, .completeFileProtection]
                    )
                } catch {
                    await MainActor.run { upscaleError = error.localizedDescription }
                    return
                }
                source = clear
            } else {
                source = url
            }

            let destination = TempFileManager.shared.createTempURL(
                filename: "smoothed", ext: "mp4"
            )
            do {
                try await MediaEnhancementService.shared.interpolate(
                    videoAt: source, to: destination, multiplier: multiplier
                )
                if isPrivate { try? FileManager.default.removeItem(at: source) }
                await MainActor.run {
                    #if os(macOS)
                    _ = NSWorkspace.shared.open(destination)
                    #else
                    previewURL = destination
                    #endif
                }
            } catch {
                if isPrivate { try? FileManager.default.removeItem(at: source) }
                await MainActor.run { upscaleError = error.localizedDescription }
            }
        }
    }

    private func openImagePreview(url: URL) async {
        // Sensitive-content guard (USER QA, build 554): the fullscreen
        // QuickLook preview / NSWorkspace open is a media display surface
        // too — never present raw pixels for an image the guard hasn't
        // cleared. Fail closed; verdicts come from the shared session cache
        // so an already-analyzed bubble image costs nothing here.
        let allowed = await SensitiveMediaGuard.shared.allowsUnshieldedDisplay(
            forKey: url.absoluteString,
            dataProvider: { [url, isPrivate] in
                LocalImageView.plaintextData(url: url, isPrivate: isPrivate)
            }
        )
        guard allowed else {
            print("🛡️ openImagePreview blocked by sensitive-content guard")
            return
        }
        if isPrivate {
            // Decrypt and save to temporary file for preview
            do {
                let encryptedData = try Data(contentsOf: url)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)

                // Save to temporary file
                let tempDir = FileManager.default.temporaryDirectory
                let tempURL = tempDir.appendingPathComponent("preview_\(UUID().uuidString).png")
                try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])

                #if os(iOS)
                print("📸 Setting previewURL (private) to show QuickLook sheet")
                self.previewURL = tempURL
                #else
                // For macOS, open with NSWorkspace
                if AttachmentReferences.isMediaFileForSystemOpen(tempURL) { NSWorkspace.shared.open(tempURL) }
                #endif
            } catch {
                print("Failed to decrypt image for preview: \(error)")
            }
        } else {
            // Not encrypted, use directly
            print("📸 Opening preview for non-private image at: \(url.path)")

            // Check if file exists
            if !FileManager.default.fileExists(atPath: url.path) {
                print("⚠️ Image file does not exist at path: \(url.path)")
                // Try to download from iCloud
                do {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                    print("📥 Started iCloud download for image")
                } catch {
                    print("❌ Failed to start iCloud download: \(error)")
                }
            }

            #if os(iOS)
            print("📸 Setting previewURL to: \(url.path)")
            self.previewURL = url
            #else
            if AttachmentReferences.isMediaFileForSystemOpen(url) { NSWorkspace.shared.open(url) }
            #endif
        }
    }

    func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        let calendar = Calendar.current

        if calendar.isDateInToday(date) {
            formatter.dateFormat = "h:mm a"
            return "Today at \(formatter.string(from: date))"
        } else if calendar.isDateInYesterday(date) {
            formatter.dateFormat = "h:mm a"
            return "Yesterday at \(formatter.string(from: date))"
        } else {
            formatter.dateFormat = "MMM d, h:mm a"
            return formatter.string(from: date)
        }
    }
}

#if os(iOS)
struct QuickLookImageView: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UINavigationController {
        print("🎬 QuickLookImageView: makeUIViewController called for URL: \(url.path)")
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator

        // Wrap in navigation controller to ensure share button is visible
        let navController = UINavigationController(rootViewController: controller)
        navController.navigationBar.isTranslucent = true

        // Check if file exists for local URLs
        if url.isFileURL {
            print("🔍 QuickLook: Checking file at path: \(url.path)")

            // Use NSFileCoordinator for iCloud files
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinatorError: NSError?

            coordinator.coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinatorError) { coordURL in
                print("🔍 QuickLook: Coordinated URL: \(coordURL.path)")

                // Check if file is actually available
                if FileManager.default.fileExists(atPath: coordURL.path) {
                    print("✅ QuickLook: File exists and is ready")
                    context.coordinator.localURL = coordURL
                    DispatchQueue.main.async {
                        controller.reloadData()
                    }
                } else {
                    print("⚠️ QuickLook: File not available, checking iCloud status")

                    // Check if it's an iCloud file that needs downloading
                    do {
                        let resourceValues = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])

                        if resourceValues.isUbiquitousItem == true {
                            print("☁️ QuickLook: File is in iCloud")
                            let status = resourceValues.ubiquitousItemDownloadingStatus
                            print("☁️ QuickLook: Download status: \(String(describing: status))")

                            if status != .current && status != .downloaded {
                                // Start downloading
                                do {
                                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                                    print("📥 QuickLook: Started downloading from iCloud")

                                    // Wait and retry
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                        if FileManager.default.fileExists(atPath: url.path) {
                                            print("✅ QuickLook: File downloaded successfully")
                                            context.coordinator.localURL = url
                                            controller.reloadData()
                                        } else {
                                            print("⚠️ QuickLook: File still not available after download attempt")
                                        }
                                    }
                                } catch {
                                    print("❌ QuickLook: Failed to start download: \(error)")
                                }
                            }
                        }
                    } catch {
                        print("❌ QuickLook: Failed to check iCloud status: \(error)")
                    }
                }
            }

            if let error = coordinatorError {
                print("❌ QuickLook: Coordinator error: \(error)")
            }
        } else if url.scheme == "http" || url.scheme == "https" {
            // Download remote image
            Task {
                do {
                    let (data, _) = try await PinnedSession.shared.data(from: url)
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
                    try data.write(to: tempURL, options: [.atomic, .completeFileProtection])
                    await MainActor.run {
                        context.coordinator.localURL = tempURL
                        controller.reloadData()
                    }
                } catch {
                    print("Failed to download image: \(error)")
                }
            }
        } else {
            context.coordinator.localURL = url
        }

        return navController
    }
    
    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let parent: QuickLookImageView
        var localURL: URL?
        
        init(_ parent: QuickLookImageView) {
            self.parent = parent
        }
        
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            return localURL != nil ? 1 : 0
        }
        
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            return (localURL ?? parent.url) as QLPreviewItem
        }
        
        // Enable editing/sharing
        func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode {
            return .createCopy
        }
    }
}
#endif

#Preview {
    MessageView(currentMessage: Message(content: "This is a single message cell with avatar. If user is current user, we won't display the avatar.", isCurrentUser: false))
    MessageView(currentMessage: Message(content: "This is a single message cell with avatar. If user is current user, we won't display the avatar.", isCurrentUser: false, remoteImageUrl: URL(string: "https://wemiller.com/slides/bmp-115.jpg")!))
    MessageView(currentMessage: Message(content: "This is a single message cell with avatar. If user is current user, we won't display the avatar.", isCurrentUser: true))
    MessageView(currentMessage: Message(content: "This is a single message cell with avatar. If user is current user, we won't display the avatar.", isCurrentUser: true, remoteImageUrl: URL(string: "https://wemiller.com/slides/bmp-114.jpg")!))
}
