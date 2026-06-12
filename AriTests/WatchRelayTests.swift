//
//  WatchRelayTests.swift
//  AriTests
//
//  Hermetic tests for the Apple Watch remote-control relay: wire framing,
//  chunk sequencing/reassembly, the phone-side router (mocked backend +
//  mocked conversation writer — no WCSession, no MLX, no network),
//  privacy/Fortress refusals, conversation choice policy, and the
//  watch-side queue-drain state machine.
//

import XCTest
@testable import Ari

final class WatchRelayFramingTests: XCTestCase {

    func testRequestRoundTrip() {
        let request = WatchRelayRequest(prompt: "What's the weather on Mars?")
        let decoded = WatchRelayRequest(dictionary: request.dictionary)
        XCTAssertEqual(decoded, request)
    }

    func testRequestRejectsMalformedDictionaries() {
        XCTAssertNil(WatchRelayRequest(dictionary: [:]))
        XCTAssertNil(WatchRelayRequest(dictionary: ["t": "ask"]))
        XCTAssertNil(WatchRelayRequest(dictionary: ["t": "ask", "id": "not-a-uuid", "p": "hi"]))
        XCTAssertNil(WatchRelayRequest(dictionary: ["t": "ask", "id": UUID().uuidString, "p": "   "]))
        XCTAssertNil(WatchRelayRequest(dictionary: ["t": "chunk", "id": UUID().uuidString, "p": "hi"]))
    }

    func testChunkRoundTripIncludingFinalMetadata() {
        let conversationID = UUID()
        let chunk = WatchRelayChunk(
            requestID: UUID(),
            sequence: 3,
            text: "tail",
            isFinal: true,
            isError: false,
            conversationID: conversationID,
            modelName: "Apple Intelligence"
        )
        let decoded = WatchRelayChunk(dictionary: chunk.dictionary)
        XCTAssertEqual(decoded, chunk)
        XCTAssertEqual(decoded?.conversationID, conversationID)
        XCTAssertEqual(decoded?.modelName, "Apple Intelligence")
    }

    func testChunkerSplitsSequencesAndMarksOnlyLastChunkFinal() {
        let id = UUID()
        let text = String(repeating: "a", count: 2_500)
        let chunks = WatchRelayChunker.chunks(
            requestID: id,
            responseText: text,
            conversationID: UUID(),
            modelName: "Model",
            maxChunkLength: 1_000
        )
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.map(\.sequence), [0, 1, 2])
        XCTAssertEqual(chunks.map(\.isFinal), [false, false, true])
        // Conversation/model metadata rides only on the final chunk.
        XCTAssertNil(chunks[0].conversationID)
        XCTAssertNil(chunks[1].modelName)
        XCTAssertNotNil(chunks[2].conversationID)
        XCTAssertEqual(chunks.map(\.text).joined(), text)
    }

    func testChunkerEmitsSingleFinalChunkForShortAndEmptyText() {
        let short = WatchRelayChunker.chunks(requestID: UUID(), responseText: "hi")
        XCTAssertEqual(short.count, 1)
        XCTAssertTrue(short[0].isFinal)

        let empty = WatchRelayChunker.chunks(requestID: UUID(), responseText: "")
        XCTAssertEqual(empty.count, 1)
        XCTAssertTrue(empty[0].isFinal)
        XCTAssertEqual(empty[0].text, "")
    }

    func testChunkerPreservesMultibyteCharacters() {
        let text = String(repeating: "🛰émoji‼️", count: 400)
        let chunks = WatchRelayChunker.chunks(requestID: UUID(), responseText: text, maxChunkLength: 64)
        XCTAssertEqual(chunks.map(\.text).joined(), text)
    }
}

final class WatchChunkAssemblerTests: XCTestCase {

    private func makeChunks(_ id: UUID, _ text: String, chunkLength: Int) -> [WatchRelayChunk] {
        WatchRelayChunker.chunks(
            requestID: id,
            responseText: text,
            conversationID: UUID(),
            modelName: "Model",
            maxChunkLength: chunkLength
        )
    }

    func testAssemblesInOrderChunks() {
        var assembler = WatchChunkAssembler()
        let id = UUID()
        let chunks = makeChunks(id, "hello watch world", chunkLength: 5)

        var result: WatchChunkAssembler.AssembledResponse?
        for chunk in chunks {
            result = assembler.ingest(chunk)
        }
        XCTAssertEqual(result?.text, "hello watch world")
        XCTAssertEqual(result?.requestID, id)
        XCTAssertFalse(result?.isError ?? true)
        XCTAssertNotNil(result?.conversationID)
    }

    func testAssemblesOutOfOrderAndIgnoresDuplicates() {
        var assembler = WatchChunkAssembler()
        let id = UUID()
        let chunks = makeChunks(id, "0123456789ABCDEF", chunkLength: 4)
        XCTAssertEqual(chunks.count, 4)

        XCTAssertNil(assembler.ingest(chunks[3])) // final first
        XCTAssertNil(assembler.ingest(chunks[1]))
        XCTAssertNil(assembler.ingest(chunks[1])) // duplicate
        XCTAssertNil(assembler.ingest(chunks[0]))
        let result = assembler.ingest(chunks[2])
        XCTAssertEqual(result?.text, "0123456789ABCDEF")
    }

    func testPartialTextRendersProgressively() {
        var assembler = WatchChunkAssembler()
        let id = UUID()
        let chunks = makeChunks(id, "streaming reply", chunkLength: 6)

        XCTAssertNil(assembler.ingest(chunks[0]))
        XCTAssertEqual(assembler.partialText(for: id), "stream")
        XCTAssertNil(assembler.ingest(chunks[1]))
        XCTAssertEqual(assembler.partialText(for: id), "streaming re")
    }

    func testConcurrentRequestsAreIsolated() {
        var assembler = WatchChunkAssembler()
        let idA = UUID()
        let idB = UUID()
        let chunksA = makeChunks(idA, "answer A", chunkLength: 3)
        let chunksB = makeChunks(idB, "answer B", chunkLength: 3)

        for chunk in chunksA.dropLast() { XCTAssertNil(assembler.ingest(chunk)) }
        for chunk in chunksB.dropLast() { XCTAssertNil(assembler.ingest(chunk)) }
        XCTAssertEqual(assembler.ingest(chunksB.last!)?.text, "answer B")
        XCTAssertEqual(assembler.ingest(chunksA.last!)?.text, "answer A")
    }
}

// MARK: - Router tests (mocked backend + writer)

/// Scriptable backend state. Conformance to the @MainActor protocols is
/// provided by the AnyWatch… closure adapters (declared in the app module)
/// to avoid cross-module async-witness mismatches between the app's and
/// the test target's concurrency defaults.
@MainActor
private final class MockWatchBackend {
    var responseText = "mock answer"
    var errorToThrow: Error?
    private(set) var receivedPrompts: [String] = []
    private(set) var receivedHistories: [[Ari.Chat]] = []
    /// Fired at the very start of respond() — used by the ACK-BEFORE-WORK
    /// ordering regression test.
    var onInferenceStart: (@MainActor () -> Void)?

    var backend: AnyWatchInferenceBackend {
        AnyWatchInferenceBackend { [self] prompt, history in
            onInferenceStart?()
            receivedPrompts.append(prompt)
            receivedHistories.append(history)
            if let errorToThrow { throw errorToThrow }
            return (responseText, ModelProvider.local.rawValue, "mock-model", "Mock Model")
        }
    }
}

@MainActor
private final class MockWatchWriter {
    var conversationID: UUID? = UUID()
    var history: [Ari.Chat] = []
    private(set) var appendedExchanges: [(question: String, response: String)] = []

    var writer: AnyWatchConversationWriter {
        AnyWatchConversationWriter(
            appendHandler: { [self] question, response, _, _ in
                appendedExchanges.append((question, response))
                return conversationID
            },
            historyHandler: { [self] in history }
        )
    }
}

@MainActor
final class WatchRelayRouterTests: XCTestCase {

    private func makeRouter(
        backend: MockWatchBackend,
        writer: MockWatchWriter,
        fortress: Bool = false,
        chunkLength: Int = 1_000
    ) -> WatchRelayRouter {
        WatchRelayRouter(
            backend: backend.backend,
            writer: writer.writer,
            isFortressModeEnabled: { fortress },
            maxChunkLength: chunkLength
        )
    }

    func testSuccessfulRequestStreamsResponseAndPersistsExchange() async {
        let backend = MockWatchBackend()
        backend.responseText = String(repeating: "wrist answer ", count: 100)
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer, chunkLength: 200)

        let request = WatchRelayRequest(prompt: "How tall is Olympus Mons?")
        let chunks = await router.handle(request: request)

        XCTAssertGreaterThan(chunks.count, 1, "long answers must be chunked")
        XCTAssertEqual(chunks.map(\.text).joined(), backend.responseText)
        XCTAssertEqual(chunks.last?.isFinal, true)
        XCTAssertEqual(chunks.last?.isError, false)
        XCTAssertEqual(chunks.last?.conversationID, writer.conversationID)
        XCTAssertEqual(chunks.last?.modelName, "Mock Model")
        XCTAssertTrue(chunks.dropLast().allSatisfy { !$0.isFinal })
        // Sequences are contiguous from 0.
        XCTAssertEqual(chunks.map(\.sequence), Array(0..<chunks.count))

        // Exchange persisted once, with the UNdecorated question.
        XCTAssertEqual(writer.appendedExchanges.count, 1)
        XCTAssertEqual(writer.appendedExchanges.first?.question, "How tall is Olympus Mons?")
        XCTAssertEqual(writer.appendedExchanges.first?.response, backend.responseText)
    }

    func testPromptCarriesWristBrevityInstructionAndHistory() async {
        let backend = MockWatchBackend()
        let writer = MockWatchWriter()
        writer.history = [Ari.Chat(role: .user, content: "earlier"), Ari.Chat(role: .bot, content: "context")]
        let router = makeRouter(backend: backend, writer: writer)

        _ = await router.handle(request: WatchRelayRequest(prompt: "follow-up"))

        XCTAssertEqual(backend.receivedPrompts.count, 1)
        XCTAssertEqual(backend.receivedPrompts.first, WatchPromptDecorator.decorate("follow-up"))
        XCTAssertTrue(backend.receivedPrompts.first?.hasPrefix("follow-up") ?? false)
        XCTAssertEqual(backend.receivedHistories.first?.count, 2)
    }

    func testFortressModeRefusesWithoutRunningInferenceOrPersisting() async {
        let backend = MockWatchBackend()
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer, fortress: true)

        let chunks = await router.handle(request: WatchRelayRequest(prompt: "hello"))

        XCTAssertEqual(chunks.last?.isFinal, true)
        XCTAssertEqual(chunks.last?.isError, true)
        XCTAssertEqual(chunks.map(\.text).joined(), WatchRelayRouter.fortressRefusal)
        XCTAssertTrue(chunks.map(\.text).joined().contains("Fortress Mode"))
        XCTAssertTrue(backend.receivedPrompts.isEmpty, "no inference may run under Fortress Mode")
        XCTAssertTrue(writer.appendedExchanges.isEmpty, "nothing may be persisted under Fortress Mode")
    }

    func testBackendErrorBecomesErrorChunkAndIsNotPersisted() async {
        let backend = MockWatchBackend()
        backend.errorToThrow = AriIntentError.message("Please set your OpenAI API key in Ari's settings.")
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer)

        let chunks = await router.handle(request: WatchRelayRequest(prompt: "hi"))

        XCTAssertEqual(chunks.last?.isError, true)
        XCTAssertEqual(chunks.map(\.text).joined(), "Please set your OpenAI API key in Ari's settings.")
        XCTAssertTrue(writer.appendedExchanges.isEmpty)
    }

    func testMalformedMessageProducesErrorChunk() async {
        let backend = MockWatchBackend()
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer)

        let chunks = await router.handle(messageDictionary: ["t": "ask"]) // no id/prompt

        XCTAssertEqual(chunks.last?.isError, true)
        XCTAssertEqual(chunks.map(\.text).joined(), WatchRelayRouter.malformedMessage)
        XCTAssertTrue(backend.receivedPrompts.isEmpty)
    }

    // MARK: ACK-BEFORE-WORK (USER QA: watch froze iPhone / request unanswered)

    func testAckFrameRoundTripAndMalformedTolerance() {
        let request = WatchRelayRequest(prompt: "hello")
        let frame = WatchRelayAckFrame.frame(for: request.dictionary)
        XCTAssertEqual(frame[WatchRelayKey.type] as? String, WatchRelayMessageType.ack)
        XCTAssertEqual(WatchRelayAckFrame.requestID(fromReply: frame), request.id)

        // Malformed asks still produce a frame (reply handlers must always
        // be satisfied) — just without a parseable ID.
        let malformed = WatchRelayAckFrame.frame(for: ["t": "ask"])
        XCTAssertEqual(malformed[WatchRelayKey.type] as? String, WatchRelayMessageType.ack)
        XCTAssertNil(WatchRelayAckFrame.requestID(fromReply: malformed))

        // Chunk dictionaries are never mistaken for acks.
        let chunk = WatchRelayChunk(requestID: UUID(), sequence: 0, text: "x", isFinal: true)
        XCTAssertNil(WatchRelayAckFrame.requestID(fromReply: chunk.dictionary))
    }

    func testAckPrecedesInferenceStart() async {
        let backend = MockWatchBackend()
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer)

        var events: [String] = []
        backend.onInferenceStart = { events.append("inference-start") }

        let allChunksSent = expectation(description: "final chunk sent")
        let request = WatchRelayRequest(prompt: "ordering check")

        router.handleLive(
            messageDictionary: request.dictionary,
            ack: { frame in
                // Fires synchronously, on the calling (delegate) thread,
                // before handleLive returns — i.e. before ANY model work.
                events.append("ack")
                XCTAssertEqual(WatchRelayAckFrame.requestID(fromReply: frame), request.id)
            },
            send: { chunk in
                events.append("chunk-\(chunk.sequence)")
                if chunk.isFinal { allChunksSent.fulfill() }
            }
        )
        // The ack must already be recorded — handleLive acks before its
        // async work is even scheduled.
        XCTAssertEqual(events.first, "ack",
                       "ACK-BEFORE-WORK: the reply handler must fire before inference starts")

        await fulfillment(of: [allChunksSent], timeout: 5)
        XCTAssertEqual(events.firstIndex(of: "ack"), 0)
        XCTAssertTrue(events.contains("inference-start"))
        XCTAssertLessThan(events.firstIndex(of: "ack")!,
                          events.firstIndex(of: "inference-start")!,
                          "inference may only start after the ack was sent")
        XCTAssertEqual(writer.appendedExchanges.count, 1, "exchange still persisted after ack")
    }

    func testHandleLiveAcksEvenForMalformedMessages() async {
        let backend = MockWatchBackend()
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer)

        var acked = false
        let errorChunkSent = expectation(description: "error chunk sent")
        router.handleLive(
            messageDictionary: ["t": "ask"], // no id / prompt
            ack: { _ in acked = true },
            send: { chunk in
                XCTAssertTrue(chunk.isError)
                if chunk.isFinal { errorChunkSent.fulfill() }
            }
        )
        XCTAssertTrue(acked, "malformed messages must still satisfy the reply handler")
        await fulfillment(of: [errorChunkSent], timeout: 5)
        XCTAssertTrue(backend.receivedPrompts.isEmpty)
    }

    // MARK: Main-thread audit (USER QA: iPhone froze during watch request)

    func testLocalInferenceSeamRunsOffMainActor() async throws {
        // The heavy local-engine path (LLM(from:) + generation) goes
        // through IntentModelRouter.offMainActor — assert that seam can
        // never execute on the main thread, without loading any model.
        let ranOnMainThread = try await IntentModelRouter.offMainActor {
            Thread.isMainThread
        }
        XCTAssertFalse(ranOnMainThread,
                       "local model load/inference must never run on the main thread")
    }

    func testRoundTripThroughWireFormatAndAssembler() async {
        // End-to-end framing: router output → dictionaries → assembler.
        let backend = MockWatchBackend()
        backend.responseText = String(repeating: "0123456789", count: 600)
        let writer = MockWatchWriter()
        let router = makeRouter(backend: backend, writer: writer, chunkLength: 512)

        let request = WatchRelayRequest(prompt: "stream me")
        let chunks = await router.handle(messageDictionary: request.dictionary)

        var assembler = WatchChunkAssembler()
        var assembled: WatchChunkAssembler.AssembledResponse?
        for dictionary in chunks.map(\.dictionary).shuffled() {
            if let chunk = WatchRelayChunk(dictionary: dictionary),
               let result = assembler.ingest(chunk) {
                assembled = result
            }
        }
        XCTAssertEqual(assembled?.text, backend.responseText)
        XCTAssertEqual(assembled?.requestID, request.id)
        XCTAssertEqual(assembled?.conversationID, writer.conversationID)
    }
}

// MARK: - Conversation choice policy (privacy)

final class WatchConversationPolicyTests: XCTestCase {

    func testReusesStoredRegularConversation() {
        let stored = UUID()
        let choice = WatchConversationPolicy.choose(
            storedID: stored,
            conversations: [(id: stored, title: "Apple Watch", isPrivate: false)]
        )
        XCTAssertEqual(choice, .use(stored))
    }

    func testStoredIDPointingAtPrivateConversationIsRejected() {
        let stored = UUID()
        let choice = WatchConversationPolicy.choose(
            storedID: stored,
            conversations: [(id: stored, title: "Secrets", isPrivate: true)]
        )
        XCTAssertEqual(choice, .createNew, "the watch must never target a private conversation")
    }

    func testFallsBackToRegularWatchTitledConversation() {
        let regular = UUID()
        let privateConvo = UUID()
        let choice = WatchConversationPolicy.choose(
            storedID: nil,
            conversations: [
                (id: privateConvo, title: WatchConversationPolicy.title, isPrivate: true),
                (id: regular, title: WatchConversationPolicy.title, isPrivate: false)
            ]
        )
        XCTAssertEqual(choice, .use(regular), "private conversations are skipped even on title match")
    }

    func testCreatesNewWhenNothingSuitableExists() {
        let choice = WatchConversationPolicy.choose(
            storedID: UUID(),
            conversations: [(id: UUID(), title: "Other chat", isPrivate: false)]
        )
        XCTAssertEqual(choice, .createNew)
    }
}

// MARK: - Queue drain (watch side)

final class WatchPendingQuestionQueueTests: XCTestCase {

    func testResolvesPendingQuestionsByIDInAnyOrder() {
        var queue = WatchPendingQuestionQueue()
        let first = WatchRelayRequest(prompt: "first")
        let second = WatchRelayRequest(prompt: "second")
        queue.enqueue(first, sentLive: false)
        queue.enqueue(second, sentLive: false)
        XCTAssertFalse(queue.isEmpty)

        XCTAssertEqual(queue.resolve(requestID: second.id), second)
        XCTAssertEqual(queue.resolve(requestID: first.id), first)
        XCTAssertTrue(queue.isEmpty)
    }

    func testUnknownOrDuplicateAnswersAreDropped() {
        var queue = WatchPendingQuestionQueue()
        let request = WatchRelayRequest(prompt: "only")
        queue.enqueue(request, sentLive: true)

        XCTAssertNil(queue.resolve(requestID: UUID()), "answers for unknown requests are ignored")
        XCTAssertEqual(queue.resolve(requestID: request.id), request)
        XCTAssertNil(queue.resolve(requestID: request.id), "second answer for the same request is ignored")
    }

    func testDuplicateEnqueueIsIgnoredAndQueuedRequestsAreTracked() {
        var queue = WatchPendingQuestionQueue()
        let live = WatchRelayRequest(prompt: "live")
        let queued = WatchRelayRequest(prompt: "queued")
        queue.enqueue(live, sentLive: true)
        queue.enqueue(live, sentLive: true)
        queue.enqueue(queued, sentLive: false)

        XCTAssertEqual(queue.pending.count, 2)
        XCTAssertEqual(queue.queuedRequests, [queued])
    }
}
