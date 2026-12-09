//
//  LumaRecipeBridge.swift
//  Ari
//
//  Ari drives a look in Luma: a sentence in, Luma's sliders out.
//
//  Luma is a parametric editor — every edit is a recipe of sliders, and it
//  now takes one in over `luma://apply-recipe` (its docs-recipe-intent.md
//  is the contract; docs-recipe-prompt.md is the text below). Ari's part is
//  honest and small: ask the active model to write the sliders a
//  description usually means, check every number is inside its range, and
//  open Luma with the result. Luma renders, and every slider the model set
//  stays live for the person to finish.
//
//  Ari does NOT look at the photo here. The model is told so, and the
//  intents say so. A vision model handed the frame would be a different
//  feature with a different claim.
//
//  The validator mirrors Luma's ranges rather than sharing code with it:
//  the two apps share nothing but a URL, and Luma refuses a bad recipe with
//  the field named anyway. Checking here first means the model gets its
//  refusal and one retry before Luma is ever opened.
//

import Foundation
import AppIntents
import os
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.blaineam.Ari", category: "LumaRecipe")

enum LumaRecipeBridge {

    // MARK: - The schema, as told to the model

    /// Luma's `docs-recipe-prompt.md`, verbatim. Change the two together.
    static let schemaPrompt = """
    You write photo-editing recipes for Luma, a parametric photo editor. The person describes a look in words; you answer with ONE JSON object of Luma sliders and nothing else — no prose, no code fence. You do not see the photo: write the sliders the words usually mean, and keep moves moderate (most sliders between -0.4 and 0.4) because the person will fine-tune in Luma's editor, where every slider you set stays live. Leave out any slider you would set to 0. Include a short "name" for the look.

    Fields and ranges (0 = untouched; every value must be inside its range):

    - Light, each -1…1: exposure (±1 = ±3 EV), brilliance, highlights, shadows, contrast, brightness, blackPoint, whitePoint.
    - Color, each -1…1: saturation, vibrance, warmth (+ warmer, - cooler), tint (+ magenta, - green).
    - Detail: sharpness 0…1, definition 0…1, noiseReduction 0…1, chromaticAberration -1…1, defringe 0…1.
    - Effects: vignette -1…1 (+ darkens corners), grain 0…1, blackAndWhite true/false.
    - curves: object with any of master, red, green, blue; each is five numbers 0…1 = the output at input 0, 1/4, 1/2, 3/4, 1. Identity is [0, 0.25, 0.5, 0.75, 1]. Raise the first for faded/matte blacks, lower the last for soft highlights, raise the middle to brighten.
    - colorMixer: object keyed by band — red, orange, yellow, green, aqua, blue, purple, magenta — each with any of hue, saturation, luminance, all -1…1.
    - splitToning: shadowHue 0…360, shadowStrength 0…1, highlightHue 0…360, highlightStrength 0…1, balance -1…1. Hue degrees: 0 red, 40 orange, 60 yellow, 120 green, 180 cyan, 210 blue, 270 purple, 300 magenta.
    - name: a short title for the look. intensity: 0…100, optional.

    No other keys exist. Do not invent fields such as temperature, clarity, fade, hsl or texture; map them onto the fields above (clarity → definition, fade → raise curves.master[0], temperature → warmth, texture → sharpness).

    Example — "moody film, cool shadows, a little grain":

    {"name":"Moody Film","exposure":-0.1,"contrast":0.25,"highlights":-0.2,"shadows":0.1,"saturation":-0.2,"grain":0.3,"vignette":0.15,"splitToning":{"shadowHue":210,"shadowStrength":0.25,"highlightHue":40,"highlightStrength":0.1},"curves":{"master":[0.04,0.25,0.5,0.75,0.97]}}

    If Luma refuses a recipe, the message names the field and its range; fix that field and answer again with the whole object.
    """

    /// The whole prompt for one description. Ari's intent router takes a
    /// single prompt string (no separate system turn on every backend), so
    /// the schema rides in front of the request.
    static func prompt(for look: String, refusal: String? = nil) -> String {
        var text = schemaPrompt + "\n\nThe look: " + look.trimmingCharacters(in: .whitespacesAndNewlines)
        if let refusal {
            text += "\n\nYour previous answer was refused: \(refusal) Answer again with the whole corrected JSON object and nothing else."
        }
        return text
    }

    // MARK: - Reading the answer

    /// The JSON object in a model's reply: tolerates a code fence and prose
    /// around it, takes the outermost braces.
    static func extractJSON(from response: String) -> String? {
        guard let open = response.firstIndex(of: "{"),
              let close = response.lastIndex(of: "}"),
              open < close else { return nil }
        return String(response[open...close])
    }

    /// A recipe that passed validation.
    struct Recipe: Equatable {
        /// Compact JSON, keys sorted, ready for the URL.
        let json: String
        let name: String?
        /// How many sliders and sections the recipe sets.
        let fieldCount: Int
    }

    enum RecipeError: Error, Equatable, LocalizedError {
        case notJSON
        case notAnObject
        case unknownKeys([String])
        case wrongType(field: String, expected: String)
        case outOfRange(field: String, value: Double, range: String)
        case wrongCount(field: String, expected: Int, actual: Int)
        case nothingToApply

        var errorDescription: String? {
            switch self {
            case .notJSON: return "The answer wasn't valid JSON."
            case .notAnObject: return "The recipe must be a JSON object of Luma adjustments."
            case .unknownKeys(let keys):
                return "Unknown recipe field\(keys.count == 1 ? "" : "s"): \(keys.joined(separator: ", ")). Luma's sliders are \(LumaRecipeBridge.sliderKeys.joined(separator: ", ")); plus blackAndWhite, curves, colorMixer, splitToning."
            case .wrongType(let field, let expected): return "\(field) must be \(expected)."
            case .outOfRange(let field, let value, let range):
                return "\(field) is \(LumaRecipeBridge.format(value)), outside its range of \(range)."
            case .wrongCount(let field, let expected, let actual): return "\(field) needs \(expected) values, not \(actual)."
            case .nothingToApply: return "The recipe doesn't change anything — every value is at its default."
            }
        }
    }

    // MARK: - Luma's ranges, mirrored

    static let bipolarKeys = ["exposure", "brilliance", "highlights", "shadows", "contrast", "brightness",
                              "blackPoint", "whitePoint", "saturation", "vibrance", "warmth", "tint",
                              "chromaticAberration", "vignette"]
    static let unipolarKeys = ["sharpness", "definition", "noiseReduction", "defringe", "grain"]
    static let sliderKeys = ["exposure", "brilliance", "highlights", "shadows", "contrast", "brightness",
                             "blackPoint", "whitePoint", "saturation", "vibrance", "warmth", "tint",
                             "sharpness", "definition", "noiseReduction", "chromaticAberration", "defringe",
                             "vignette", "grain"]
    static let bandNames = ["red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"]
    static let curveNames = ["master", "red", "green", "blue"]
    static let envelopeKeys: Set<String> = ["name", "intensity", "source", "notes", "description", "$schema", "version"]
    static let adjustmentKeys: Set<String> = Set(sliderKeys).union(["blackAndWhite", "curves", "colorMixer", "splitToning"])

    /// Checks a model's JSON against Luma's schema and returns it compact.
    /// Throws the refusal Luma itself would give, so the retry prompt and
    /// the shortcut error read the same as Luma's alert.
    static func validate(_ text: String) throws -> Recipe {
        guard let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw RecipeError.notJSON
        }
        guard var object = parsed as? [String: Any] else { throw RecipeError.notAnObject }

        var name: String?
        if let raw = object["name"] {
            guard let string = raw as? String else { throw RecipeError.wrongType(field: "name", expected: "text") }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            name = trimmed.isEmpty ? nil : trimmed
            object["name"] = name
        }
        if let raw = object["intensity"] {
            try check(try number(raw, field: "intensity"), field: "intensity", in: 0...100)
        }

        let keys = Set(object.keys).subtracting(envelopeKeys)
        let fieldCount: Int
        if let base = object["base"] {
            // Luma's full exported shape; the sliders live under `base`.
            let unknown = keys.subtracting(["base", "geometry", "layers", "retouch"]).sorted()
            guard unknown.isEmpty else { throw RecipeError.unknownKeys(unknown) }
            guard let baseObject = base as? [String: Any] else {
                throw RecipeError.wrongType(field: "base", expected: "an object of adjustments")
            }
            fieldCount = try validateAdjustments(baseObject)
        } else {
            fieldCount = try validateAdjustments(object.filter { !envelopeKeys.contains($0.key) })
        }
        guard fieldCount > 0 else { throw RecipeError.nothingToApply }

        let compact = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let json = String(data: compact, encoding: .utf8) else { throw RecipeError.notJSON }
        return Recipe(json: json, name: name, fieldCount: fieldCount)
    }

    /// Returns how many fields do something.
    private static func validateAdjustments(_ object: [String: Any]) throws -> Int {
        let unknown = Set(object.keys).subtracting(adjustmentKeys).sorted()
        guard unknown.isEmpty else { throw RecipeError.unknownKeys(unknown) }
        var count = 0

        for key in bipolarKeys {
            guard let raw = object[key] else { continue }
            let value = try number(raw, field: key)
            try check(value, field: key, in: -1...1)
            if value != 0 { count += 1 }
        }
        for key in unipolarKeys {
            guard let raw = object[key] else { continue }
            let value = try number(raw, field: key)
            try check(value, field: key, in: 0...1)
            if value != 0 { count += 1 }
        }
        if let raw = object["blackAndWhite"] {
            guard let flag = raw as? Bool, CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID() else {
                throw RecipeError.wrongType(field: "blackAndWhite", expected: "true or false")
            }
            if flag { count += 1 }
        }
        if let raw = object["curves"] {
            guard let curves = raw as? [String: Any] else {
                throw RecipeError.wrongType(field: "curves", expected: "an object with master, red, green or blue")
            }
            let unknown = Set(curves.keys).subtracting(curveNames).sorted()
            guard unknown.isEmpty else { throw RecipeError.unknownKeys(unknown.map { "curves.\($0)" }) }
            for (curveName, value) in curves {
                let field = "curves.\(curveName)"
                let values: [Any]
                if let array = value as? [Any] {
                    values = array
                } else if let wrapped = value as? [String: Any], let array = wrapped["values"] as? [Any] {
                    values = array
                } else {
                    throw RecipeError.wrongType(field: field, expected: "five numbers")
                }
                guard values.count == 5 else { throw RecipeError.wrongCount(field: field, expected: 5, actual: values.count) }
                let numbers = try values.map { try number($0, field: field) }
                for number in numbers { try check(number, field: field, in: 0...1) }
                if numbers != [0, 0.25, 0.5, 0.75, 1] { count += 1 }
            }
        }
        if let raw = object["colorMixer"] {
            count += try validateColorMixer(raw)
        }
        if let raw = object["splitToning"] {
            guard let toning = raw as? [String: Any] else {
                throw RecipeError.wrongType(field: "splitToning", expected: "an object")
            }
            let ranges: [String: ClosedRange<Double>] = ["shadowHue": 0...360, "shadowStrength": 0...1,
                                                         "highlightHue": 0...360, "highlightStrength": 0...1,
                                                         "balance": -1...1]
            let unknown = Set(toning.keys).subtracting(ranges.keys).sorted()
            guard unknown.isEmpty else { throw RecipeError.unknownKeys(unknown.map { "splitToning.\($0)" }) }
            var strength = 0.0
            for (key, value) in toning {
                let field = "splitToning.\(key)"
                let number = try number(value, field: field)
                try check(number, field: field, in: ranges[key] ?? -1...1)
                if key.hasSuffix("Strength") { strength += number }
            }
            if strength > 0 { count += 1 }
        }
        return count
    }

    private static func validateColorMixer(_ raw: Any) throws -> Int {
        func band(_ value: Any, field: String) throws -> Int {
            guard let object = value as? [String: Any] else {
                throw RecipeError.wrongType(field: field, expected: "an object with hue, saturation and luminance")
            }
            let unknown = Set(object.keys).subtracting(["hue", "saturation", "luminance"]).sorted()
            guard unknown.isEmpty else { throw RecipeError.unknownKeys(unknown.map { "\(field).\($0)" }) }
            var changed = 0
            for (key, value) in object {
                let number = try number(value, field: "\(field).\(key)")
                try check(number, field: "\(field).\(key)", in: -1...1)
                if number != 0 { changed = 1 }
            }
            return changed
        }
        if let array = raw as? [Any] {
            guard array.count == bandNames.count else {
                throw RecipeError.wrongCount(field: "colorMixer", expected: bandNames.count, actual: array.count)
            }
            return try zip(array, bandNames).reduce(0) { $0 + (try band($1.0, field: "colorMixer.\($1.1)")) }
        }
        guard let object = raw as? [String: Any] else {
            throw RecipeError.wrongType(field: "colorMixer", expected: "an object keyed by band name")
        }
        if let bands = object["bands"], object.count == 1 { return try validateColorMixer(bands) }
        let unknown = Set(object.keys).subtracting(bandNames).sorted()
        guard unknown.isEmpty else { throw RecipeError.unknownKeys(unknown.map { "colorMixer.\($0)" }) }
        return try object.reduce(0) { $0 + (try band($1.value, field: "colorMixer.\($1.key)")) }
    }

    private static func number(_ raw: Any, field: String) throws -> Double {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
            throw RecipeError.wrongType(field: field, expected: "a number")
        }
        guard value.doubleValue.isFinite else { throw RecipeError.wrongType(field: field, expected: "a finite number") }
        return value.doubleValue
    }

    private static func check(_ value: Double, field: String, in range: ClosedRange<Double>) throws {
        guard range.contains(value) else {
            throw RecipeError.outOfRange(field: field, value: value, range: "\(format(range.lowerBound))…\(format(range.upperBound))")
        }
    }

    static func format(_ value: Double) -> String {
        if value == value.rounded() && abs(value) < 1_000_000 { return String(Int(value)) }
        return String(format: "%.3g", value)
    }

    // MARK: - Luma

    /// Luma's door. `source=Ari` is what the editor's title says when the
    /// recipe has no name.
    static func url(for recipe: Recipe, name: String? = nil, intensity: Double? = nil, keepAsPreset: Bool = false) -> URL? {
        var components = URLComponents()
        components.scheme = "luma"
        components.host = "apply-recipe"
        var items = [URLQueryItem(name: "recipe", value: recipe.json)]
        if let intensity { items.append(URLQueryItem(name: "intensity", value: format(intensity))) }
        let title = (name ?? recipe.name)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { items.append(URLQueryItem(name: "name", value: title)) }
        items.append(URLQueryItem(name: "source", value: "Ari"))
        // `preset=1`: Luma keeps the recipe under its name in Presets.
        if keepAsPreset { items.append(URLQueryItem(name: "preset", value: "1")) }
        components.queryItems = items
        return components.url
    }

    /// Whether Luma is here to open. iOS answers through `canOpenURL`, which
    /// needs `luma` in `LSApplicationQueriesSchemes`; the Mac asks Launch
    /// Services directly.
    @MainActor
    static var isLumaInstalled: Bool {
        guard let probe = URL(string: "luma://apply-recipe") else { return false }
        #if os(macOS)
        return NSWorkspace.shared.urlForApplication(toOpen: probe) != nil
        #else
        return UIApplication.shared.canOpenURL(probe)
        #endif
    }

    @MainActor
    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// The route's failure path has no dialog to speak through; the log is
    /// where an automation's author looks.
    static func report(_ error: Error, for look: String) {
        logger.error("luma-look for \"\(look, privacy: .public)\" failed: \(error.localizedDescription, privacy: .public)")
    }

    // MARK: - Writing one

    /// Asks the model for the recipe and checks it; one retry carrying the
    /// refusal back, the way Luma's own error would.
    static func write(look: String, model: IntentModelRouter.ResolvedModel) async throws -> Recipe {
        let trimmed = look.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AriIntentError.message("Describe the look you want first.") }

        var refusal: String?
        for attempt in 1...2 {
            let response = try await IntentModelRouter.respond(to: prompt(for: trimmed, refusal: refusal),
                                                               model: model, maxTokens: 1200)
            do {
                guard let json = extractJSON(from: response) else { throw RecipeError.notJSON }
                let recipe = try validate(json)
                logger.info("\(model.displayName, privacy: .public) wrote a \(recipe.fieldCount)-field recipe on attempt \(attempt)")
                return recipe
            } catch let error as RecipeError {
                logger.notice("attempt \(attempt) refused: \(error.localizedDescription, privacy: .public)")
                refusal = error.localizedDescription
            }
        }
        throw AriIntentError.message("\(model.displayName) couldn't write a valid Luma recipe: \(refusal ?? "no recipe came back"). Try describing the look differently, or pick another model.")
    }
}

// MARK: - Intents

/// Describe a look; Ari writes the sliders; Luma opens with them live.
struct DescribeLookForLuma: AppIntent {
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let title: LocalizedStringResource = "Describe a Look for Luma"
    static let description = IntentDescription(
        "Describe a look in words — \"moody film, cool shadows, a little grain\" — and Ari writes it as Luma sliders and opens Luma's editor with every slider set. Ari writes the sliders from your words; it does not look at the photo. Luma renders them, and they stay editable. Returns the recipe JSON too, for Luma's Apply Recipe action.",
        categoryName: "Photos",
        resultValueName: "Luma Recipe"
    )

    @Parameter(title: "Look", description: "The look, in words.", requestValueDialog: "What look do you want?")
    var look: String

    @Parameter(title: "Model", description: "The model that writes the sliders. Leave empty for Ari's current model.")
    var model: ModelEntity?

    @Parameter(title: "Name", description: "What Luma calls the look. Leave empty to let the model name it.")
    var name: String?

    @Parameter(title: "Intensity", description: "How much of the recipe Luma applies, 0 to 100. Leave empty for all of it.", inclusiveRange: (0, 100))
    var intensity: Double?

    @Parameter(title: "Keep as Luma Preset", description: "Also keep the recipe under its name in Luma's Presets.", default: false)
    var keepAsPreset: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Grade in Luma: \(\.$look)") {
            \.$model
            \.$name
            \.$intensity
            \.$keepAsPreset
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & OpensIntent & ProvidesDialog {
        guard LumaRecipeBridge.isLumaInstalled else {
            throw AriIntentError.message("Luma isn't installed on this device. Install Luma, or use \"Write a Luma Recipe\" to get the JSON.")
        }
        let resolved = IntentModelRouter.resolve(model)
        let recipe = try await LumaRecipeBridge.write(look: look, model: resolved)
        guard let url = LumaRecipeBridge.url(for: recipe, name: name, intensity: intensity, keepAsPreset: keepAsPreset) else {
            throw AriIntentError.message("Couldn't build the Luma link.")
        }
        let title = name ?? recipe.name ?? "the look"
        let dialog = "\(resolved.displayName) wrote \(title) as \(recipe.fieldCount) Luma adjustments. Opening Luma."
        return .result(value: recipe.json, opensIntent: OpenURLIntent(url), dialog: IntentDialog(stringLiteral: dialog))
    }
}

/// The same, as text: for a Shortcut that feeds Luma's Apply Recipe action
/// itself, or saves the JSON somewhere.
struct WriteLumaRecipe: AppIntent {
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let title: LocalizedStringResource = "Write a Luma Recipe"
    static let description = IntentDescription(
        "Describe a look in words and get it back as Luma recipe JSON — the sliders — for Luma's Apply Recipe or Save Recipe as Preset actions. Ari writes the sliders from your words; it does not look at the photo.",
        categoryName: "Photos",
        resultValueName: "Luma Recipe"
    )

    @Parameter(title: "Look", description: "The look, in words.", requestValueDialog: "What look do you want?")
    var look: String

    @Parameter(title: "Model", description: "The model that writes the sliders. Leave empty for Ari's current model.")
    var model: ModelEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Write a Luma recipe for \(\.$look)") {
            \.$model
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let resolved = IntentModelRouter.resolve(model)
        let recipe = try await LumaRecipeBridge.write(look: look, model: resolved)
        let dialog = "\(resolved.displayName) wrote \(recipe.name ?? "the look") as \(recipe.fieldCount) Luma adjustments."
        return .result(value: recipe.json, dialog: IntentDialog(stringLiteral: dialog))
    }
}
