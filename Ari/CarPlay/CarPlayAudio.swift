//
//  CarPlayAudio.swift
//  Ari
//
//  The real microphone, voice and sound cues for the CarPlay loop.
//
//  Audio session: .playAndRecord, mode .default, NO mixing options — a
//  conversational app owns the car's audio while it talks, which is what
//  Apple's voice-based conversational category expects. The session is held
//  only while a conversation is running and released (notifying other apps so
//  music resumes) when it ends.
//
//  Listening uses its own SFSpeechRecognizer/AVAudioEngine rather than
//  VoiceManager.shared: that object drives the on-phone chat UI, and borrowing
//  its callbacks from the car would submit car speech into whatever chat is
//  open. Voice selection is shared though — replies use the voice picked in
//  Ari's settings (SpeechManager.preferredVoice()).
//

#if os(iOS)
import AVFoundation
import Foundation
import Speech

// MARK: - Audio session

@MainActor
enum CarPlayAudioSession {
    private static var holders = 0

    /// Reference-counted so listener, voice and cues can overlap safely.
    static func acquire() throws {
        if holders == 0 {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [])
            try session.setActive(true)
        }
        holders += 1
    }

    static func release() {
        holders = max(0, holders - 1)
        if holders == 0 {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

// MARK: - Listener

@MainActor
final class CarPlaySpeechListener: CarPlayListening {
    /// Quiet after the last recognized word that ends the driver's turn.
    static let endOfSpeechSilence: TimeInterval = 1.3
    /// Nothing said at all for this long ends the listen as "silent".
    static let noSpeechTimeout: TimeInterval = 8

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var noSpeechTimer: Timer?
    private var holdsSession = false
    private var latest = ""

    func start(
        onUtterance: @escaping @MainActor @Sendable (String) -> Void,
        onFailure: @escaping @MainActor @Sendable (CarPlayListenFailure) -> Void
    ) {
        stop()
        guard !VoiceManager.shared.isListening else {
            onFailure(.micBusy)
            return
        }
        Task { @MainActor [weak self] in
            guard await Self.authorize() else {
                onFailure(.permissionDenied)
                return
            }
            self?.begin(onUtterance: onUtterance, onFailure: onFailure)
        }
    }

    private func begin(
        onUtterance: @escaping @MainActor @Sendable (String) -> Void,
        onFailure: @escaping @MainActor @Sendable (CarPlayListenFailure) -> Void
    ) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else {
            onFailure(.recognizerUnavailable)
            return
        }
        do {
            try CarPlayAudioSession.acquire()
            holdsSession = true
        } catch {
            onFailure(.other("Ari couldn't use the car's audio."))
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // On-device where supported: lower latency, works in a tunnel, and the
        // driver's voice stays on the phone.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        self.request = request
        latest = ""

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            onFailure(.other("Ari couldn't start the microphone."))
            return
        }

        noSpeechTimer = Timer.scheduledTimer(withTimeInterval: Self.noSpeechTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finish(onUtterance) }
        }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            // Recognition callbacks arrive on an arbitrary queue.
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.request === request else { return }
                if let text, !text.isEmpty {
                    self.latest = text
                    self.noSpeechTimer?.invalidate()
                    self.noSpeechTimer = nil
                    self.silenceTimer?.invalidate()
                    self.silenceTimer = Timer.scheduledTimer(withTimeInterval: Self.endOfSpeechSilence, repeats: false) { [weak self] _ in
                        Task { @MainActor in self?.finish(onUtterance) }
                    }
                }
                if isFinal || failed {
                    self.finish(onUtterance)
                }
            }
        }
    }

    private func finish(_ onUtterance: @MainActor (String) -> Void) {
        guard request != nil else { return }
        let text = latest
        stop()
        onUtterance(text)
    }

    func stop() {
        silenceTimer?.invalidate(); silenceTimer = nil
        noSpeechTimer?.invalidate(); noSpeechTimer = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        latest = ""
        if holdsSession {
            holdsSession = false
            CarPlayAudioSession.release()
        }
    }

    /// Speech + microphone permission. Prompts (on the iPhone) the first time.
    private static func authorize() async -> Bool {
        let speech: SFSpeechRecognizerAuthorizationStatus
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        } else {
            speech = SFSpeechRecognizer.authorizationStatus()
        }
        guard speech == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}

// MARK: - Voice

@MainActor
final class CarPlaySynthesizer: NSObject, CarPlaySpeaking, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var completion: (@MainActor () -> Void)?
    private var holdsSession = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, completion: @escaping @MainActor @Sendable () -> Void) {
        stop()
        do {
            try CarPlayAudioSession.acquire()
            holdsSession = true
        } catch {
            completion()
            return
        }
        self.completion = completion
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = SpeechManager.preferredVoice()
        synthesizer.speak(utterance)
    }

    func stop() {
        completion = nil
        synthesizer.stopSpeaking(at: .immediate)
        releaseSession()
    }

    private func releaseSession() {
        if holdsSession {
            holdsSession = false
            CarPlayAudioSession.release()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            let done = completion
            completion = nil
            releaseSession()
            done?()
        }
    }
}

// MARK: - Cues

/// Short synthesized tones (no bundled assets): a rising pair when Ari starts
/// listening, a soft tick every 1.5 s while it thinks, a falling pair on
/// error. Quiet on purpose — they signal state, they are not music.
@MainActor
final class CarPlayCuePlayer: CarPlayCuePlaying {
    private var players: [CarPlayCue: AVAudioPlayer] = [:]
    private var thinkingTask: Task<Void, Never>?
    private var holdsSession = false

    func conversationDidStart() {
        guard !holdsSession, (try? CarPlayAudioSession.acquire()) != nil else { return }
        holdsSession = true
    }

    func conversationDidEnd() {
        stopThinking()
        guard holdsSession else { return }
        holdsSession = false
        CarPlayAudioSession.release()
    }

    func play(_ cue: CarPlayCue) {
        guard let player = player(for: cue) else { return }
        player.currentTime = 0
        player.play()
    }

    func startThinking() {
        stopThinking()
        thinkingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.play(.thinkingTick)
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    func stopThinking() {
        thinkingTask?.cancel()
        thinkingTask = nil
    }

    private func player(for cue: CarPlayCue) -> AVAudioPlayer? {
        if let existing = players[cue] { return existing }
        let notes: [(hz: Double, seconds: Double)]
        let volume: Float
        switch cue {
        case .listening: notes = [(660, 0.09), (880, 0.12)]; volume = 0.5
        case .thinkingTick: notes = [(520, 0.07)]; volume = 0.25
        case .failure: notes = [(440, 0.12), (330, 0.2)]; volume = 0.5
        }
        guard let player = try? AVAudioPlayer(data: Self.wav(notes: notes)) else { return nil }
        player.volume = volume
        player.prepareToPlay()
        players[cue] = player
        return player
    }

    /// 16-bit mono PCM WAV of consecutive sine notes with a short fade in/out.
    nonisolated static func wav(notes: [(hz: Double, seconds: Double)], sampleRate: Double = 44100) -> Data {
        var samples: [Int16] = []
        for note in notes {
            let count = Int(note.seconds * sampleRate)
            let fade = max(1, Int(0.012 * sampleRate))
            for i in 0..<count {
                let envelope = min(1, Double(i) / Double(fade), Double(count - i) / Double(fade))
                let value = sin(2 * .pi * note.hz * Double(i) / sampleRate) * envelope * 0.6
                samples.append(Int16(value * Double(Int16.max)))
            }
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(36 + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate) * 2)
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        for sample in samples { append(sample) }
        return data
    }
}
#endif
