//
//  VisionImageContext.swift
//  Ari
//
//  Turns an attached image into a compact *textual* description that can be
//  fed to a text-only on-device language model.
//
//  WHY THIS EXISTS
//  ---------------
//  Apple's FoundationModels framework gained true multimodal (image) prompting
//  in the OS 27 SDK via `Attachment` / `ImageAttachmentContent` / `ImageReference`
//  and the `Transcript.Segment.attachment(_:)` case. Ari currently builds
//  against the iOS/macOS 26 SDK, where `Transcript.Segment` has only `.text`
//  and `.structure` — there is no way to hand a `CGImage` to
//  `SystemLanguageModel`. See docs/APPLE_INTELLIGENCE_VISION.md for the
//  verification trail.
//
//  So rather than pretend the capability exists (or silently drop attached
//  images, which is what the `.appleIntelligence` provider did before), we do
//  the honest thing: run Apple's Vision framework on-device to extract what is
//  actually *in* the image — document structure, OCR text, tables, lists,
//  barcodes and scene labels — and hand that to the on-device language model as
//  text. Everything stays on device, which is the whole point of routing
//  through Apple Intelligence in the first place.
//
//  This is a genuine capability reduction versus a native vision model: the
//  model reasons over a Vision-derived description, not the pixels. Callers are
//  expected to disclose that to the user (see `disclosureNote`).
//
//  When Ari moves to the OS 27 SDK this file stays useful as the fallback for
//  devices still on 26, and `FoundationModelBackend` grows a native
//  `Attachment`-based path in front of it.
//

import Foundation
import ImageIO

#if canImport(Vision)
import Vision
#endif

// MARK: - Extracted context

/// What Vision was able to read out of a single attached image.
///
/// Ordering of the fields mirrors the order they are rendered into the prompt:
/// most specific/reliable signal (document text) first, fuzziest (scene
/// classification labels) last.
struct VisionImageContext: Equatable, Sendable {
    /// Detected document title, when the image looks like a document.
    var title: String?
    /// Full recognized text (OCR), newline-joined and whitespace-normalized.
    var transcript: String
    /// Tables rendered as pipe-delimited rows.
    var tables: [String]
    /// Detected list items, flattened.
    var lists: [String]
    /// Payloads of any barcodes/QR codes found.
    var barcodes: [String]
    /// Scene/object classification labels that passed the precision filter.
    var labels: [String]

    init(
        title: String? = nil,
        transcript: String = "",
        tables: [String] = [],
        lists: [String] = [],
        barcodes: [String] = [],
        labels: [String] = []
    ) {
        self.title = title
        self.transcript = transcript
        self.tables = tables
        self.lists = lists
        self.barcodes = barcodes
        self.labels = labels
    }

    /// True when Vision found nothing usable at all.
    var isEmpty: Bool {
        (title?.isEmpty ?? true)
            && transcript.isEmpty
            && tables.isEmpty
            && lists.isEmpty
            && barcodes.isEmpty
            && labels.isEmpty
    }

    /// Render this image's context as a labelled markdown block for the prompt.
    ///
    /// `index` / `total` are 1-based and only used for the heading, so a
    /// multi-image prompt reads as "Image 1 of 3".
    func renderedForPrompt(index: Int, total: Int) -> String {
        let heading = total > 1 ? "Image \(index) of \(total)" : "Attached image"
        var out = ["### \(heading)"]

        if let title, !title.isEmpty {
            out.append("Document title: \(title)")
        }
        if !labels.isEmpty {
            out.append("Visual subject matter: \(labels.joined(separator: ", "))")
        }
        if !barcodes.isEmpty {
            out.append("Barcodes/QR codes: \(barcodes.joined(separator: "; "))")
        }
        if !lists.isEmpty {
            out.append("Lists:\n" + lists.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !tables.isEmpty {
            out.append("Tables:\n" + tables.joined(separator: "\n"))
        }
        if !transcript.isEmpty {
            out.append("Text in image:\n\(transcript)")
        }

        if out.count == 1 {
            out.append("(No text or recognizable subject matter could be extracted from this image.)")
        }
        return out.joined(separator: "\n")
    }
}

// MARK: - Builder abstraction (mockable for unit tests)

/// Thin protocol over the Vision requests so unit tests never run real OCR or
/// load CoreML models — they inject a deterministic mock. Mirrors the seam
/// already used by `VisualMediaAnalyzing` in VisualMediaIndexing.swift.
protocol VisionImageContextBuilding: Sendable {
    func context(for imageData: Data) async -> VisionImageContext?
}

/// Production builder: `RecognizeDocumentsRequest` (structured OCR — title,
/// paragraphs, tables, lists, barcodes) plus `ClassifyImageRequest` (scene and
/// object labels) using Vision's modern Swift API.
///
/// `RecognizeDocumentsRequest` is preferred over the older
/// `VNRecognizeTextRequest` used by VisualMediaIndexing because it preserves
/// document *structure*. Structure matters a lot here: a language model reading
/// a flattened OCR dump of a receipt or spreadsheet loses the row/column
/// relationships that make the answer derivable at all.
struct VisionImageContextBuilder: VisionImageContextBuilding {

    /// Per-image caps. These are deliberately tight — the on-device model has a
    /// small context window shared between input and output, so one
    /// text-dense screenshot must not consume the entire budget.
    static let maxTranscriptLength = 2_000
    static let maxLabels = 8
    static let maxTables = 3
    static let maxListItems = 20

    /// Minimum classification precision to report a label, per Apple's guidance
    /// for `ClassifyImageRequest`. Low-confidence labels actively mislead a
    /// language model, so the bar is high.
    static let labelPrecision: Float = 0.9
    static let labelRecall: Float = 0.01

    func context(for imageData: Data) async -> VisionImageContext? {
        #if canImport(Vision)
        guard !imageData.isEmpty else { return nil }

        var context = VisionImageContext()

        // Structured document recognition. Failure here is non-fatal: a photo
        // of a landscape legitimately has no document structure, and we still
        // want the classification labels below.
        do {
            let request = RecognizeDocumentsRequest()
            let observations = try await request.perform(on: imageData)
            if let document = observations.first?.document {
                context.title = Self.normalize(document.title?.transcript)
                context.transcript = String(
                    Self.normalize(document.text.transcript)?.prefix(Self.maxTranscriptLength) ?? ""
                )
                context.tables = Self.renderTables(document.tables)
                context.lists = Self.renderLists(document.lists)
                context.barcodes = document.barcodes.compactMap { $0.payloadString }
            }
        } catch {
            // Intentionally swallowed — see above.
            print("⚠️ [VisionImageContext] Document recognition failed: \(error)")
        }

        // Scene/object classification.
        do {
            let request = ClassifyImageRequest()
            let observations = try await request.perform(on: imageData)
            context.labels = observations
                .filter { $0.hasMinimumRecall(Self.labelRecall, forPrecision: Self.labelPrecision) }
                .prefix(Self.maxLabels)
                .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
        } catch {
            print("⚠️ [VisionImageContext] Image classification failed: \(error)")
        }

        return context.isEmpty ? VisionImageContext() : context
        #else
        return nil
        #endif
    }

    // MARK: - Rendering helpers

    /// Collapse runs of whitespace and trim; returns nil for empty results so
    /// callers can use `if let` to skip absent sections.
    static func normalize(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    #if canImport(Vision)
    /// Render tables as pipe-delimited rows, which language models parse
    /// reliably and which costs far fewer tokens than markdown table syntax.
    private static func renderTables(_ tables: [DocumentObservation.Container.Table]) -> [String] {
        tables.prefix(maxTables).map { table in
            table.rows.map { row in
                row.map { cell in
                    normalize(cell.content.text.transcript)?
                        .replacingOccurrences(of: "\n", with: " ") ?? ""
                }
                .joined(separator: " | ")
            }
            .joined(separator: "\n")
        }
    }

    private static func renderLists(_ lists: [DocumentObservation.Container.List]) -> [String] {
        lists
            .flatMap { $0.items }
            .prefix(maxListItems)
            .compactMap { normalize($0.content.text.transcript) }
    }
    #endif
}

// MARK: - Prompt assembly

/// Assembles per-image contexts into a single prompt preamble, under a hard
/// character budget.
enum VisionImagePromptAssembler {

    /// Roughly how many characters of Vision-derived context we are willing to
    /// spend. The on-device model's window is shared between input *and*
    /// output (measured: 4,096 tokens on OS 26, 8,192 on OS 27); in
    /// Latin-alphabet languages a token is ~3–4 characters.
    /// ~2,400 characters is therefore ~700 tokens, leaving ample room for the
    /// conversation history, the user's own question and the response.
    static let defaultCharacterBudget = 2_400

    /// Sentence shown to the user (and to the model) making the capability
    /// reduction explicit. The model is told it is reading a description so it
    /// doesn't confabulate visual detail it was never given.
    static let disclosureNote = """
    The user attached one or more images. This on-device model cannot see \
    images directly, so each image was analyzed on-device with Apple's Vision \
    framework and is described below. Answer using only what the descriptions \
    actually contain. If the answer depends on visual detail that is not \
    described, say so plainly rather than guessing.
    """

    /// Build the preamble for a set of image contexts.
    ///
    /// Returns nil when there is nothing worth sending, so callers can skip the
    /// preamble entirely rather than emit an empty section.
    static func preamble(
        for contexts: [VisionImageContext],
        characterBudget: Int = defaultCharacterBudget
    ) -> String? {
        let usable = contexts.filter { !$0.isEmpty }
        guard !usable.isEmpty else { return nil }

        // Split the budget evenly so one text-dense image cannot starve the
        // others. Any unused allowance is not redistributed — keeping this
        // predictable is worth more than squeezing out the last few tokens.
        let perImage = max(160, characterBudget / usable.count)
        let blocks = usable.enumerated().map { index, context in
            truncate(
                context.renderedForPrompt(index: index + 1, total: usable.count),
                to: perImage
            )
        }

        return ([disclosureNote] + blocks).joined(separator: "\n\n")
    }

    /// Full composition: analyze `images` on-device and fold the resulting
    /// descriptions into `prompt`.
    ///
    /// Lives here rather than on a single backend because more than one
    /// text-only on-device path needs it — both the Apple Intelligence backend
    /// and the local-engine fallback it degrades to. Anything that accepts
    /// image attachments but cannot natively see them must route through this,
    /// otherwise attachments are silently discarded.
    static func compose(
        prompt: String,
        images: [Data],
        builder: VisionImageContextBuilding,
        characterBudget: Int = defaultCharacterBudget
    ) async -> String {
        guard !images.isEmpty else { return prompt }

        var contexts: [VisionImageContext] = []
        contexts.reserveCapacity(images.count)
        for image in images {
            if let context = await builder.context(for: image) {
                contexts.append(context)
            }
        }

        guard let preamble = Self.preamble(for: contexts, characterBudget: characterBudget) else {
            // Vision ran but extracted nothing usable. Still tell the model an
            // image was attached — otherwise a prompt like "what does this say?"
            // has no referent at all and the model invents one.
            return """
            \(prompt)

            (The user attached \(images.count == 1 ? "an image" : "\(images.count) images"), but on-device \
            analysis could not extract any text or recognizable subject matter from \
            \(images.count == 1 ? "it" : "them"). Say so rather than guessing at the contents.)
            """
        }

        return "\(preamble)\n\n---\n\n\(prompt)"
    }

    /// Truncate on a line boundary where possible so a table or list isn't cut
    /// mid-row, which reads as corrupted data to the model.
    static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let clipped = String(text.prefix(limit))
        if let lastNewline = clipped.lastIndex(of: "\n"), lastNewline > clipped.startIndex {
            return String(clipped[clipped.startIndex..<lastNewline]) + "\n… (truncated)"
        }
        return clipped + "… (truncated)"
    }
}
