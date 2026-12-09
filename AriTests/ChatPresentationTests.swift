//
//  ChatPresentationTests.swift
//  AriTests
//
//  The wording, icons and template escaping the chat screen shows, which used
//  to live as private helpers in ChatView's body: tool icons, the escape
//  rules for pasted text that contains template syntax, model and drawer row
//  titles, and the template run's time estimate.
//

import XCTest
@testable import Ari

final class ChatPresentationTests: XCTestCase {

    func testToolIconsDifferByWhereTheyAreShown() {
        XCTAssertEqual(ChatPresentation.inlineToolIcon(for: "write_file"), "doc.text.fill")
        XCTAssertEqual(ChatPresentation.approvalToolIcon(for: "write_file"), "doc.badge.plus")
        XCTAssertEqual(ChatPresentation.inlineToolIcon(for: "web_fetch"), "globe")
        XCTAssertEqual(ChatPresentation.inlineToolIcon(for: "web_search"), "magnifyingglass")
        XCTAssertEqual(ChatPresentation.approvalToolIcon(for: "search"), "magnifyingglass")
        XCTAssertEqual(ChatPresentation.approvalToolIcon(for: "git_diff"), "arrow.left.arrow.right")
        for tool in ["read_file": "doc.text", "edit_file": "pencil", "list_files": "folder", "run_command": "terminal"] {
            XCTAssertEqual(ChatPresentation.inlineToolIcon(for: tool.key), tool.value)
            XCTAssertEqual(ChatPresentation.approvalToolIcon(for: tool.key), tool.value)
        }
        XCTAssertEqual(ChatPresentation.inlineToolIcon(for: "mystery"), "wrench")
        XCTAssertEqual(ChatPresentation.approvalToolIcon(for: "mystery"), "wrench")
        XCTAssertEqual(ChatPresentation.inlineToolIcon(for: "git_diff"), "wrench", "inline has no git_diff icon")
    }

    func testUnescapedTemplateCharactersAreFound() {
        XCTAssertFalse(ChatPresentation.containsUnescapedTemplateBrackets("plain text"))
        XCTAssertFalse(ChatPresentation.containsUnescapedTemplateBrackets(""))
        XCTAssertTrue(ChatPresentation.containsUnescapedTemplateBrackets("a, b"))
        XCTAssertTrue(ChatPresentation.containsUnescapedTemplateBrackets("{x}"))
        XCTAssertTrue(ChatPresentation.containsUnescapedTemplateBrackets("x}"))
        XCTAssertTrue(ChatPresentation.containsUnescapedTemplateBrackets(",lead"))
        XCTAssertFalse(ChatPresentation.containsUnescapedTemplateBrackets(#"a\, b \{x\}"#), "escaped characters are literal")
        XCTAssertTrue(ChatPresentation.containsUnescapedTemplateBrackets(#"a\, b, c"#), "one escaped, one not")
        XCTAssertFalse(ChatPresentation.containsUnescapedTemplateBrackets("Templated: {a,b}"), "deliberate template syntax")
    }

    func testEscapingOnlyTouchesWhatIsNotAlreadyEscaped() {
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets("a,b"), #"a\,b"#)
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets("{a}"), #"\{a\}"#)
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets(#"a\,b,c"#), #"a\,b\,c"#)
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets(",x"), #"\,x"#)
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets("nothing here"), "nothing here")
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets(""), "")
        let once = ChatPresentation.escapeTemplateBrackets("{a,b}")
        XCTAssertEqual(ChatPresentation.escapeTemplateBrackets(once), once, "escaping twice changes nothing")
        XCTAssertFalse(ChatPresentation.containsUnescapedTemplateBrackets(once))
    }

    func testPastedLinesBecomeATemplatedPromptThatExpandsToThem() throws {
        let formatted = ChatPresentation.formatAsTemplatedPrompt("red, dark\nblue\n\ngreen")
        XCTAssertEqual(formatted, #"templated: {red\, dark} {blue} {green}"#)
        XCTAssertTrue(PromptTemplateParser.isTemplatedPrompt(formatted))
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt(""), "")
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt("\n\n"), "\n\n", "no lines, nothing to wrap")
        XCTAssertEqual(ChatPresentation.formatAsTemplatedPrompt("solo"), "templated: {solo}")
    }

    func testPasteIsMoreThanOneCharacterAroundTheOldText() {
        XCTAssertFalse(ChatPresentation.isPasteOperation(newValue: "a", oldValue: ""), "typing one character")
        XCTAssertTrue(ChatPresentation.isPasteOperation(newValue: "abc", oldValue: ""))
        XCTAssertTrue(ChatPresentation.isPasteOperation(newValue: "hello world", oldValue: "hello"))
        XCTAssertTrue(ChatPresentation.isPasteOperation(newValue: "say hello", oldValue: "hello"))
        XCTAssertTrue(ChatPresentation.isPasteOperation(newValue: "say hello now", oldValue: "hello"))
        XCTAssertFalse(ChatPresentation.isPasteOperation(newValue: "completely different", oldValue: "xy"),
                       "a replacement is not a paste")
        XCTAssertFalse(ChatPresentation.isPasteOperation(newValue: "ab", oldValue: "abc"), "deleting")
    }

    func testModelDisplayNamesNameTheProvider() {
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .openai, model: "gpt-5"), "OpenAI gpt-5")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .grok, model: "g"), "Grok g")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .anthropic, model: "m"), "Claude m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .claudeAgent, model: "m"), "Claude Agent m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .gemini, model: "m"), "Gemini m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .ollama, model: "m"), "Ollama m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .drawThings, model: "m"), "Draw Things m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .bedrock, model: "m"), "Bedrock m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .local, model: "m"), "Local m")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .appleIntelligence, model: "ignored"), "Apple Intelligence")
        XCTAssertEqual(ChatPresentation.modelDisplayName(provider: .openAICompatible, model: "m"),
                       "\(CustomEndpointSettings.displayLabel) m")
    }

    func testOrdinalsAndClipLengthsAndLocalNames() {
        XCTAssertEqual([1, 2, 3, 4, 11, 21].map(ChatPresentation.ordinal), ["1st", "2nd", "3rd", "4th", "11th", "21th"])
        XCTAssertEqual(ChatPresentation.clipLength(48, fps: 24), "48 frames · 2.0s")
        XCTAssertEqual(ChatPresentation.clipLength(10, fps: 0), "10 frames · 10.0s", "fps of zero doesn't divide by zero")
        XCTAssertEqual(ChatPresentation.localModelDisplayName("gemma-4-e2b-it-4bit"), "Gemma 4 E2B")
        XCTAssertEqual(ChatPresentation.localModelDisplayName("llama.gguf"), "llama")
        XCTAssertEqual(ChatPresentation.localModelDisplayName("other"), "other")
    }

    func testDrawerTitlesBorrowTheFirstUserMessageOfANewChat() {
        var conversation = Conversation()
        XCTAssertEqual(ChatPresentation.conversationTitle(conversation), String(localized: "New Chat"),
                       "no user message yet")
        conversation.messages.append(Message(content: "What is the capital of France?", isCurrentUser: true))
        XCTAssertEqual(ChatPresentation.conversationTitle(conversation), "What is the capital of France?")

        conversation.messages = [Message(content: String(repeating: "x", count: 80), isCurrentUser: true)]
        XCTAssertEqual(ChatPresentation.conversationTitle(conversation), String(repeating: "x", count: 50) + "...")

        conversation.title = "Trip plans"
        XCTAssertEqual(ChatPresentation.conversationTitle(conversation), "Trip plans", "a real title always wins")
    }

    func testTemplateEstimateNeedsPaceAndStaysNilOtherwise() {
        let start = Date(timeIntervalSince1970: 1_000)
        let now = start.addingTimeInterval(30)
        XCTAssertEqual(ChatPresentation.templateETA(current: 3, total: 10, startedAt: start, now: now), 70)
        XCTAssertNil(ChatPresentation.templateETA(current: 0, total: 10, startedAt: start, now: now))
        XCTAssertNil(ChatPresentation.templateETA(current: 10, total: 10, startedAt: start, now: now), "finished")
        XCTAssertNil(ChatPresentation.templateETA(current: 3, total: 0, startedAt: start, now: now))
        XCTAssertNil(ChatPresentation.templateETA(current: 3, total: 10, startedAt: nil, now: now))
        XCTAssertNil(ChatPresentation.templateETA(current: 3, total: 10, startedAt: now, now: now), "no time has passed")
    }
}

extension ChatPresentationTests {

    func testExportedUserTextIsFullyEscapedWithLineBreaksKept() {
        XCTAssertEqual(
            ChatPresentation.exportedMessageContent("<b>\"hi\" & bye</b>\nnext", isUser: true),
            "&lt;b&gt;&quot;hi&quot; &amp; bye&lt;/b&gt;<br>next")
    }

    func testExportedAssistantTextKeepsMarkdownButNeverAScript() {
        let reply = "Use `a < b` and **bold**\nline two <SCRIPT>alert(1)</SCRIPT> &amp;"
        let exported = ChatPresentation.exportedMessageContent(reply, isUser: false)
        XCTAssertTrue(exported.contains("`a &lt; b` and **bold**\nline two"), "markdown and newlines survive")
        XCTAssertFalse(exported.contains("<"), "no tag survives for the page's own first HTML parse")
        XCTAssertTrue(exported.contains("&lt;SCRIPT>alert(1)&lt;/SCRIPT>"))
        XCTAssertTrue(exported.hasSuffix("&amp;amp;"), "ampersands are escaped once more")
    }

    /// Any tag left in a reply is a live element during the page's first parse, and
    /// `<details open/ontoggle=...>` / `<noscript>` / unlisted names are not on a block
    /// list. None of these may keep a `<`.
    func testExportedAssistantTextHasNoTagForAnyHandlerSpelling() {
        let replies = [
            "<img src=x onerror=alert(1)>", "<b onmouseover=\"x()\">hi</b>", "<iframe src=//e></iframe>",
            "<details open/ontoggle=alert(1)>x</details>", "<marquee/onstart=alert(1)>", "<xmp><script>x</script></xmp>",
            "<a href=\"javascript:alert(1)\">x</a>", "</head><body onload=x()>", "<noscript><p title=\"</noscript><img src=x onerror=alert(1)>\">",
        ]
        for reply in replies {
            let exported = ChatPresentation.exportedMessageContent(reply, isUser: false)
            XCTAssertFalse(exported.contains("<"), reply)
        }
        XCTAssertEqual(ChatPresentation.htmlEscaped("<i>\"x\" & y</i>"), "&lt;i&gt;&quot;x&quot; &amp; y&lt;/i&gt;")
    }

    /// A markdown link whose address spells its scheme with an entity
    /// (`&#106;avascript:`) passed the page's scheme check and was then decoded by the
    /// browser into a script URL. The renderer must write every address literally; the
    /// hostile-markdown run is in scripts/test-export-template.mjs (node, real marked).
    func testExportTemplatesWriteLinkAddressesLiterally() throws {
        let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Ari", isDirectory: true)
        for name in ["template.html", "template_online.html"] {
            let page = try String(contentsOf: appDir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(page.contains("'<a href=\"' + esc(raw) + '\"'"), "\(name): the href is escaped, not passed to marked's default renderer")
        }
    }

    /// The page reads each reply back with `textContent` (which undoes any HTML
    /// escaping done in Swift) and feeds it to marked, which passes raw HTML through.
    /// So the real defence is in the page's script: raw HTML as text, no script/data
    /// links, remote images as links. Guard that it stays there.
    func testExportTemplatesNeutraliseRawHTMLInTheMarkdownStep() throws {
        let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Ari", isDirectory: true)
        for name in ["template.html", "template_online.html"] {
            let page = try String(contentsOf: appDir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(page.contains("marked.use({ renderer: {"), name)
            XCTAssertTrue(page.contains("html: function (html) {"), "\(name): raw HTML must be escaped")
            XCTAssertTrue(page.contains("link: function (href, title, text)"), name)
            XCTAssertTrue(page.contains("image: function (href, title, text)"), name)
            let use = try XCTUnwrap(page.range(of: "marked.use({ renderer: {"))
            let parse = try XCTUnwrap(page.range(of: "marked.parse(markdown)"))
            XCTAssertLessThan(use.lowerBound, parse.lowerBound, "\(name): the hardened renderer is installed before rendering")
        }
    }
}

extension ChatPresentationTests {

    private var selections: ChatModelSelections {
        ChatModelSelections(openAI: "o", grok: "g", anthropic: "a", claudeAgent: "ca", gemini: "ge", ollama: "ol",
                            customEndpoint: "ce", drawThings: "dt-checkpoint", comfyUI: "ckpt:c",
                            localAI: "la", bedrock: "b", local: "lo")
    }

    func testEachProviderGetsItsOwnSelectedModel() {
        let expected: [ModelProvider: String] = [
            .openai: "o", .grok: "g", .anthropic: "a", .claudeAgent: "ca", .gemini: "ge", .ollama: "ol",
            .openAICompatible: "ce", .drawThings: "dt-checkpoint", .comfyUI: "ckpt:c", .localAI: "la",
            .bedrock: "b", .local: "lo",
            .appleIntelligence: "Apple Intelligence",
        ]
        XCTAssertEqual(Set(expected.keys), Set(ModelProvider.allCases), "a provider was added without a case here")
        for (provider, model) in expected {
            XCTAssertEqual(selections.model(for: provider), model, "\(provider)")
        }
    }

    func testDrawThingsIsRememberedByATagNotItsCheckpoint() {
        XCTAssertEqual(selections.lastUsedModel(for: .drawThings), "draw-things")
        XCTAssertEqual(selections.lastUsedModel(for: .openai), "o")
        XCTAssertEqual(selections.lastUsedModel(for: .appleIntelligence), "Apple Intelligence")
    }

    func testTheSendUsesTheCloudSelectionOnlyWhenAsked() {
        let cloud = ChatModelSelections.current(useSelectedModel: true, cloudProvider: .gemini, selections: selections)
        XCTAssertEqual(cloud.provider, .gemini)
        XCTAssertEqual(cloud.model, "ge")
        let local = ChatModelSelections.current(useSelectedModel: false, cloudProvider: .gemini, selections: selections)
        XCTAssertEqual(local.provider, .local)
        XCTAssertEqual(local.model, "lo")
    }
}

extension ChatPresentationTests {

    func testTokenCountPrefersWhatTheAPIReported() {
        XCTAssertEqual(ChatPresentation.tokenCount(reported: 123, text: "anything"), 123)
        XCTAssertEqual(ChatPresentation.tokenCount(reported: 0, text: String(repeating: "x", count: 40)), 10)
        XCTAssertEqual(ChatPresentation.tokenCount(reported: 0, text: ""), 1, "never zero")
        XCTAssertEqual(ChatPresentation.tokenCount(reported: 0, text: "abc"), 1)
    }

    func testRemoteCodeSessionProgressLine() {
        XCTAssertEqual(
            ChatPresentation.codeSessionProgress(step: 3, of: 25, tool: "edit_file", tokens: 850, cost: 0),
            "🔧 Running code session...\nStep 3/25 · edit_file · 850 tokens")
        XCTAssertEqual(
            ChatPresentation.codeSessionProgress(step: 4, of: 25, tool: "", tokens: 12_345, cost: 0.1234),
            "🔧 Running code session...\nStep 4/25 ·  · ~12.3k tokens · $0.123")
        XCTAssertFalse(ChatPresentation.codeSessionProgress(step: 1, of: 2, tool: "t", tokens: 1, cost: 0.0001).contains("$"),
                       "a negligible cost isn't shown")
    }
}

// MARK: - Settings a remote job borrows

final class RemoteDispatchOverridesTests: XCTestCase {

    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "RemoteDispatchOverridesTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testOnlyWhatTheSenderSetIsOverridden() {
        var draw = QueuedPrompt.DrawThingsSettings()
        XCTAssertTrue(RemoteDispatchOverrides.drawThings(draw).isEmpty)
        draw.steps = 30
        draw.guidanceScale = 6.5
        draw.negativePrompt = "blurry"
        draw.framesPerSecond = 12
        let overrides = RemoteDispatchOverrides.drawThings(draw)
        XCTAssertEqual(Set(overrides.keys),
                       ["DrawThings_Steps", "DrawThings_GuidanceScale", "DrawThings_NegativePrompt", "DrawThings_FPS"])
        XCTAssertEqual(overrides["DrawThings_Steps"] as? Int, 30)
        XCTAssertEqual(overrides["DrawThings_GuidanceScale"] as? Double, 6.5)

        var all = QueuedPrompt.DrawThingsSettings()
        all.steps = 1; all.guidanceScale = 1; all.seed = 2; all.width = 3; all.height = 4; all.sampler = 5
        all.strength = 0.5; all.numFrames = 9; all.framesPerSecond = 8; all.negativePrompt = "n"
        XCTAssertEqual(RemoteDispatchOverrides.drawThings(all).count, 10)

        XCTAssertTrue(RemoteDispatchOverrides.image(QueuedPrompt.ImageSettings()).isEmpty)
        var image = QueuedPrompt.ImageSettings()
        image.size = "1024x1024"; image.quality = "hd"; image.geminiAspectRatio = "16:9"; image.geminiImageSize = "2K"
        image.geminiPersonGeneration = "ALLOW_NONE"; image.grokAspectRatio = "auto"; image.grokResolution = "2k"
        let imageOverrides = RemoteDispatchOverrides.image(image)
        XCTAssertEqual(imageOverrides["ImageGeneration_Size"] as? String, "1024x1024")
        XCTAssertEqual(imageOverrides["GrokImage_Resolution"] as? String, "2k")
        XCTAssertEqual(imageOverrides.count, 7)
    }

    func testTheDevicesOwnSettingsComeBackAndUnsetKeysGoAway() {
        defaults.set(20, forKey: "DrawThings_Steps")
        defaults.set("mine", forKey: "DrawThings_Sampler")

        let scope = DefaultsOverrideScope.apply(
            ["DrawThings_Steps": 50, "DrawThings_Seed": 7], defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: "DrawThings_Steps"), 50)
        XCTAssertEqual(defaults.integer(forKey: "DrawThings_Seed"), 7)
        XCTAssertEqual(defaults.string(forKey: "DrawThings_Sampler"), "mine", "untouched keys are left alone")

        scope.restore(defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: "DrawThings_Steps"), 20, "the device's own value is back")
        XCTAssertNil(defaults.object(forKey: "DrawThings_Seed"), "a key that was unset is removed again")
        XCTAssertEqual(defaults.string(forKey: "DrawThings_Sampler"), "mine")
    }

    func testAnEmptyScopeChangesNothing() {
        defaults.set("x", forKey: "k")
        DefaultsOverrideScope.apply([:], defaults: defaults).restore(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "k"), "x")
    }
}

extension ChatPresentationTests {

    func testOnlyTheTrailingPictureLessMessageShowsALivePreview() {
        let id = UUID()
        let user = Message(content: "draw", isCurrentUser: true)
        let bot = Message(content: "", isCurrentUser: false)
        let messages = [user, bot]
        func preview(_ message: Message, remote: Bool = false) -> UUID? {
            ChatPresentation.livePreviewConversationID(message: message, in: messages, conversationID: id, hasRemoteProgress: remote)
        }
        XCTAssertEqual(preview(bot), id, "the assistant's placeholder bubble")
        XCTAssertNil(preview(user), "not the trailing message")

        var finished = bot
        finished.imageFilename = "done.png"
        XCTAssertNil(ChatPresentation.livePreviewConversationID(
            message: finished, in: [user, finished], conversationID: id, hasRemoteProgress: true),
                     "a message that already has its picture needs no preview")

        // The dispatching device has only the user's message.
        let dispatched = [user]
        XCTAssertNil(ChatPresentation.livePreviewConversationID(
            message: user, in: dispatched, conversationID: id, hasRemoteProgress: false))
        XCTAssertEqual(ChatPresentation.livePreviewConversationID(
            message: user, in: dispatched, conversationID: id, hasRemoteProgress: true), id)
        XCTAssertNil(ChatPresentation.livePreviewConversationID(
            message: user, in: [], conversationID: id, hasRemoteProgress: true), "no messages, no trailing one")
    }
}
