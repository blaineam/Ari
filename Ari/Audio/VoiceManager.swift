//
//  VoiceManager.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import Foundation
import SwiftUI
import Speech
import AVFoundation

@MainActor
class VoiceManager: NSObject, ObservableObject {

    /// The one microphone.
    ///
    /// A second instance is a second thing installing a tap on the input node
    /// and a second speech recognition task competing for the same words. That
    /// stayed theoretical while everything lived inside one view; the camera
    /// window on macOS is a separate scene, and it needs to reach the same
    /// object the chat is using rather than make its own.
    static let shared = VoiceManager()

    @Published var isListening = false
    @Published var isRecording = false
    @Published var transcribedText = ""
    @Published var conversationMode = false
    @Published var hasMicrophonePermission = false

    /// One finished utterance, published exactly once.
    ///
    /// `transcribedText` changes on every partial recognition result — a dozen
    /// times while a single sentence is being spoken — so anything that submits
    /// on a change to it submits a dozen half-sentences. Observers that want a
    /// *turn* want this instead: a fresh identity only when the speaker has
    /// actually stopped talking.
    struct Utterance: Identifiable, Equatable {
        let id = UUID()
        let text: String
    }
    @Published private(set) var completedUtterance: Utterance?
    private var hasCompletedFirstInteraction = false

    private var audioEngine = AVAudioEngine()
    private lazy var speechRecognizer = SFSpeechRecognizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private var silenceTimer: Timer?
    var pauseThreshold: TimeInterval = 2.5  // 2-3 seconds as requested
    var conversationTimeoutThreshold: TimeInterval = 25.0  // 20-30 seconds as requested
    private var conversationTimeoutTimer: Timer?
    private var lastSpeechTime = Date()

    private var audioLevelTimer: Timer?
    private(set) var currentAudioLevel: Float = 0.0
    private let silenceThreshold: Float = -40.0

    var onTranscriptionComplete: ((String) -> Void)?
    var onConversationModeToggle: ((Bool) -> Void)?
    var onRealTimeTranscription: ((String) -> Void)?

    // Check if running in preview environment
    private static var isPreview: Bool {
        return ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    override init() {
        super.init()
        // Skip audio setup in preview environment to prevent initialization failures
        guard !Self.isPreview else {
            print("VoiceManager: Running in preview mode, skipping audio setup")
            return
        }
        setupAudioSession()
        // Speech recognition permissions are requested lazily on first use
        // to avoid TCC crashes on macOS 26.4 during app launch.
        // See requestPermissionsIfNeeded().
    }

    private var hasRequestedPermissions = false

    /// Request speech and microphone permissions. Safe to call multiple times;
    /// only the first call actually triggers the system prompts.
    func requestPermissionsIfNeeded() {
        guard !hasRequestedPermissions else { return }
        hasRequestedPermissions = true
        requestPermissions()
    }
    
    private func setupAudioSession() {
        #if os(iOS)
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try audioSession.setActive(true)
        } catch {
            print("Failed to setup audio session: \(error)")
        }
        #else
        // macOS doesn't need AVAudioSession setup
        // Audio input/output is handled differently on macOS
        #endif
    }
    
    private func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                switch status {
                case .authorized:
                    print("Speech recognition authorized")
                case .denied, .restricted, .notDetermined:
                    print("Speech recognition not authorized")
                @unknown default:
                    print("Unknown speech recognition authorization status")
                }
            }
        }
        
        #if os(macOS)
        // On macOS, request microphone permission using AVCaptureDevice
        // Defer permission updates to avoid publishing changes during view updates
        // Explicit `[self]` on the outer Task + `weak self` on the OUTER
        // permission callback: a permission callback can fire long after this
        // object is gone, and Swift 6 rejects a weak capture nested inside a
        // scope that IMPLICITLY holds self strongly (#ImplicitStrongCapture).
        Task { @MainActor [self] in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                print("Microphone permission already granted")
                self.hasMicrophonePermission = true
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    Task { @MainActor in
                        print("Microphone permission: \(granted ? "granted" : "denied")")
                        self?.hasMicrophonePermission = granted
                    }
                }
            case .denied, .restricted:
                print("Microphone permission denied or restricted")
                self.hasMicrophonePermission = false
            @unknown default:
                print("Unknown microphone authorization status")
            }
        }
        #else
        if #available(iOS 17.0, *) {
            // `weak self` moves to the OUTER closure: a permission callback can
            // fire long after this object is gone, and Swift 6 rejects an inner
            // weak capture inside a scope that holds self strongly.
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                Task { @MainActor in
                    print("Microphone permission: \(granted ? "granted" : "denied")")
                    self?.hasMicrophonePermission = granted
                }
            }
        } else {
            // `weak self` moves to the OUTER closure: a permission callback can
            // fire long after this object is gone, and Swift 6 rejects an inner
            // weak capture inside a scope that holds self strongly.
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                Task { @MainActor in
                    print("Microphone permission: \(granted ? "granted" : "denied")")
                    self?.hasMicrophonePermission = granted
                }
            }
        }
        #endif
    }
    
    func startConversationMode() {
        guard !conversationMode else { return }
        
        #if os(macOS)
        // Check microphone permissions first on macOS
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .notDetermined {
            // Request permission first
            // `weak self` moves to the OUTER closure: a permission callback can
            // fire long after this object is gone, and Swift 6 rejects an inner
            // weak capture inside a scope that holds self strongly.
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                if granted {
                    Task { @MainActor in
                        self?.startConversationMode()
                    }
                } else {
                    print("Microphone permission denied - cannot start conversation mode")
                }
            }
            return
        } else if authStatus != .authorized {
            print("Microphone permission not authorized - cannot start conversation mode")
            return
        }
        #endif
        
        conversationMode = true
        hasCompletedFirstInteraction = false
        onConversationModeToggle?(conversationMode)
        startListening()
        // Don't start the timeout timer immediately - wait until after the first AI response
    }
    
    func stopConversationMode() {
        guard conversationMode else { return }
        conversationMode = false
        onConversationModeToggle?(conversationMode)
        stopListening()
        conversationTimeoutTimer?.invalidate()
        conversationTimeoutTimer = nil
    }
    
    func startConversationTimeoutTimer() {
        conversationTimeoutTimer?.invalidate()
        conversationTimeoutTimer = Timer.scheduledTimer(withTimeInterval: conversationTimeoutThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopConversationMode()
            }
        }
    }
    
    func resetConversationTimeoutTimer() {
        guard conversationMode else { return }
        startConversationTimeoutTimer()
    }
    
    func startSingleRecording() {
        guard !conversationMode else { return }
        startListening()
    }
    
    /// Test seam: replaces the microphone/recognizer startup so conversation
    /// flow can be driven without touching audio hardware or the permission
    /// prompts. Nil in the app.
    var captureStartOverride: (() -> Void)?

    nonisolated static func mayListen(onDevice: Bool, fortress: Bool) -> Bool { onDevice || !fortress }

    func startListening() {
        if let captureStartOverride {
            guard !isListening else { return }
            transcribedText = ""
            isListening = true
            isRecording = true
            captureStartOverride()
            return
        }
        requestPermissionsIfNeeded()
        guard !isListening else {
            return
        }
        
        #if os(macOS)
        // Check microphone permissions on macOS before starting
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        guard authStatus == .authorized else {
            print("Microphone permission not granted. Status: \(authStatus)")
            if authStatus == .notDetermined {
                // Request permission
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    if granted {
                        Task { @MainActor [weak self] in
                            self?.hasMicrophonePermission = true
                            self?.startListening()
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            self?.hasMicrophonePermission = false
                            print("Microphone permission denied by user")
                        }
                    }
                }
            }
            return
        }
        Task { @MainActor [weak self] in
            self?.hasMicrophonePermission = true
        }
        #endif

        // Ensure audio engine is fully stopped before starting
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        
        // Left alone, the system may send the recording to Apple. Ask for the device wherever it can do it.
        // Fortress Mode sends nothing out, so there voice input needs a device and language that can.
        let onDevice = speechRecognizer?.supportsOnDeviceRecognition == true
        guard Self.mayListen(onDevice: onDevice, fortress: FortressMode.shared.isEnabled) else {
            print("Voice input needs on-device speech recognition while Fortress Mode is on")
            return
        }

        transcribedText = ""
        isListening = true
        isRecording = true
        
        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let recognitionRequest = recognitionRequest else { return }
        
        recognitionRequest.shouldReportPartialResults = true
        recognitionRequest.requiresOnDeviceRecognition = onDevice
        
        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
            self?.updateAudioLevel(buffer: buffer)
        }
        
        audioEngine.prepare()
        
        do {
            try audioEngine.start()
            
            recognitionTask = speechRecognizer?.recognitionTask(with: recognitionRequest) { [weak self] result, error in
                guard let self = self else { return }
                
                if let result = result {
                    self.transcribedText = result.bestTranscription.formattedString
                    self.lastSpeechTime = Date()
                    
                    // Send real-time transcription to text field in conversation mode
                    if self.conversationMode {
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            self.onRealTimeTranscription?(self.transcribedText)
                        }
                        // Cancel the idle timeout since user is speaking
                        self.conversationTimeoutTimer?.invalidate()
                        self.conversationTimeoutTimer = nil
                        self.resetSilenceTimer()  // Start pause timer in conversation mode too
                    } else {
                        self.resetSilenceTimer()
                    }
                }
                
                if error != nil || result?.isFinal == true {
                    if !self.conversationMode {
                        self.stopListening()
                    }
                }
            }
        } catch {
            print("Failed to start audio engine: \(error)")
            stopListening()
        }
    }
    
    /// Throttle for the published meter level. The audio tap fires ~43x/second
    /// (1024 frames at 44.1kHz); the UI cannot use anything like that rate.
    nonisolated(unsafe) private var lastLevelPublish = Date.distantPast

    /// `now` is the buffer's arrival time; tests pass it so the 80 ms throttle
    /// is measured on their clock, not on how long a loaded host took between calls.
    func updateAudioLevel(buffer: AVAudioPCMBuffer, now: Date = Date()) {
        guard let channelData = buffer.floatChannelData else { return }

        // Sum in place. The previous version built TWO arrays per buffer — one
        // from stride().map and another from .map { $0 * $0 } — and then spawned
        // a main-actor Task per buffer to republish the level. At tap rate that
        // is ~86 heap allocations and ~43 SwiftUI invalidations every second,
        // competing with speech recognition for exactly the moments the user is
        // talking.
        let samples = channelData.pointee
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let step = max(1, buffer.stride)
        var sumOfSquares: Float = 0
        var counted = 0
        var index = 0
        while index < frames {
            let sample = samples[index]
            sumOfSquares += sample * sample
            counted += 1
            index += step
        }
        guard counted > 0 else { return }
        let rms = sqrt(sumOfSquares / Float(counted))
        // log10(0) is -inf; clamp so the meter never publishes a NaN/-inf.
        let avgPower = rms > 0 ? 20 * log10(rms) : -160

        // ~12 updates/second is smooth to the eye and 3-4x less main-actor work.
        guard now.timeIntervalSince(lastLevelPublish) >= 0.08 else { return }
        lastLevelPublish = now

        Task { @MainActor [weak self] in
            self?.currentAudioLevel = avgPower
        }
    }
    
    func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.conversationMode {
                    self.pauseForAIResponse()
                } else {
                    self.completeRecording()
                }
            }
        }
    }
    
    func pauseForAIResponse() {
        guard conversationMode && !transcribedText.isEmpty else { return }
        conversationTimeoutTimer?.invalidate() // Stop timeout while AI is responding
        conversationTimeoutTimer = nil // Make sure it's really gone
        stopListening()
        let finished = transcribedText
        completedUtterance = Utterance(text: finished)
        onTranscriptionComplete?(finished)
        transcribedText = ""
    }
    
    func stopListening() {
        guard isListening else { return }
        
        isListening = false
        isRecording = false
        
        if captureStartOverride == nil {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        
        recognitionTask?.cancel()
        recognitionTask = nil
        
        silenceTimer?.invalidate()
        silenceTimer = nil
        
        audioLevelTimer?.invalidate()
        audioLevelTimer = nil
    }
    
    func completeRecording() {
        stopListening()
        if !transcribedText.isEmpty {
            completedUtterance = Utterance(text: transcribedText)
            onTranscriptionComplete?(transcribedText)
        }
    }
    
    func resumeListeningInConversationMode() {
        guard conversationMode else {
            return
        }
        hasCompletedFirstInteraction = true // Mark that we've completed at least one interaction
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            guard let self = self else {
                return
            }
            if self.conversationMode {
                // Force stop first to ensure clean state
                if self.isListening {
                    self.stopListening()
                }
                // Now start fresh
                self.startListening()
                // Start the conversation timeout timer for idle detection
                // This will be cancelled if user starts speaking
                self.startConversationTimeoutTimer()
            }
        }
    }
}
