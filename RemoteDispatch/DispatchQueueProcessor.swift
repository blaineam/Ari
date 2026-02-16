//
//  DispatchQueueProcessor.swift
//  Ari
//
//  Processes queued prompts assigned to this device via iCloud KVS
//

import Foundation
import Combine

@MainActor
class DispatchQueueProcessor: ObservableObject {
    static let shared = DispatchQueueProcessor()

    @Published var isProcessing: Bool = false
    @Published var currentConversationID: UUID?
    @Published var currentPrompt: QueuedPrompt?

    private var monitorTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    // Reference to KVS manager
    private let queueManager = DispatchQueueKVSManager.shared

    // Callback for executing prompts (set by ChatView)
    var onExecutePrompt: ((String, UUID, ModelProvider?, String?) async -> Void)?

    private init() {}

    // MARK: - Public Methods

    /// Start monitoring queues for work
    func startMonitoring() {
        guard monitorTimer == nil else { return }

        // Check for work every 2 seconds (fast polling for responsive queue processing)
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForWork()
            }
        }

        // Also listen for KVS changes for immediate response
        queueManager.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in
                await self?.checkForWork()
            }
        }
        .store(in: &cancellables)

        print("🟢 DispatchQueueProcessor: Started monitoring")
        print("   This device ID: \(DeviceIdentification.currentDeviceID)")

        // Immediately check for work
        Task { @MainActor in
            await checkForWork()
        }
    }

    /// Stop monitoring
    func stopMonitoring() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        cancellables.removeAll()
        print("🔴 DispatchQueueProcessor: Stopped monitoring")
    }

    /// Cancel current processing
    func cancelCurrentWork() {
        guard let conversationID = currentConversationID,
              let promptID = currentPrompt?.id else { return }

        queueManager.updatePrompt(
            conversationID: conversationID,
            promptID: promptID,
            status: .cancelled
        )

        // Clear state
        isProcessing = false
        currentConversationID = nil
        currentPrompt = nil
    }

    // MARK: - Private Methods

    /// Check queues for work assigned to this device
    func checkForWork() async {
        // Don't check if already processing
        guard !isProcessing else {
            print("⏸️ Already processing, skipping check")
            return
        }

        let currentDeviceID = DeviceIdentification.currentDeviceID

        // Get pending prompts from KVS
        let pendingWork = queueManager.getPendingPrompts(for: currentDeviceID)

        if pendingWork.isEmpty {
            // Only log occasionally to avoid spam (1 in 50 chance)
            if Int.random(in: 0..<50) == 0 {
                print("📭 No pending work for device \(currentDeviceID)")
            }
            return
        }

        guard let (conversationID, prompt) = pendingWork.first else {
            return
        }

        print("✅ Found pending work! Processing prompt \(prompt.id)")
        // Found work! Process it
        await processPrompt(prompt, conversationID: conversationID)
    }

    /// Process a queued prompt
    private func processPrompt(_ prompt: QueuedPrompt, conversationID: UUID) async {
        isProcessing = true
        currentConversationID = conversationID
        currentPrompt = prompt

        print("🚀 Processing prompt \(prompt.id) in conversation \(conversationID)")

        // Mark as processing
        queueManager.updatePrompt(
            conversationID: conversationID,
            promptID: prompt.id,
            status: .processing,
            assignedDeviceID: DeviceIdentification.currentDeviceID
        )

        // Get target model if specified
        var targetProvider: ModelProvider?
        var targetModel: String?

        if let providerString = prompt.targetProvider,
           let provider = ModelProvider(rawValue: providerString) {
            targetProvider = provider
            targetModel = prompt.targetModel
            print("📋 Target model: \(providerString)/\(prompt.targetModel ?? "default")")
        }

        // Process based on type
        switch prompt.type {
        case .single:
            await processSinglePrompt(prompt, conversationID: conversationID, provider: targetProvider, model: targetModel)
        case .template:
            await processTemplatePrompt(prompt, conversationID: conversationID, provider: targetProvider, model: targetModel)
        case .retry:
            await processRetryPrompt(prompt, conversationID: conversationID, provider: targetProvider, model: targetModel)
        case .repeated:
            await processRepeatedPrompt(prompt, conversationID: conversationID, provider: targetProvider, model: targetModel)
        }

        // Mark as completed
        if let currentPrompt = currentPrompt, !currentPrompt.cancelRequested {
            queueManager.updatePrompt(
                conversationID: conversationID,
                promptID: prompt.id,
                status: .completed,
                completedAt: Date()
            )
        }

        // Clean up old completed prompts
        queueManager.cleanupOldPrompts(conversationID: conversationID)

        // Clear state
        isProcessing = false
        currentConversationID = nil
        currentPrompt = nil
    }

    /// Process a single prompt
    private func processSinglePrompt(
        _ prompt: QueuedPrompt,
        conversationID: UUID,
        provider: ModelProvider?,
        model: String?
    ) async {
        guard let executePrompt = onExecutePrompt else {
            print("❌ No execute prompt callback set")
            queueManager.updatePrompt(
                conversationID: conversationID,
                promptID: prompt.id,
                status: .failed,
                errorMessage: "Execution callback not configured"
            )
            return
        }

        // Execute the prompt
        await executePrompt(prompt.prompt, conversationID, provider, model)
    }

    /// Process template prompts
    private func processTemplatePrompt(
        _ prompt: QueuedPrompt,
        conversationID: UUID,
        provider: ModelProvider?,
        model: String?
    ) async {
        guard let variables = prompt.templateVariables,
              let values = prompt.templateValues else {
            queueManager.updatePrompt(
                conversationID: conversationID,
                promptID: prompt.id,
                status: .failed,
                errorMessage: "Missing template configuration"
            )
            return
        }

        guard let executePrompt = onExecutePrompt else {
            print("❌ No execute prompt callback set")
            return
        }

        let totalPermutations = values.count
        queueManager.updatePrompt(
            conversationID: conversationID,
            promptID: prompt.id,
            totalProgress: totalPermutations
        )

        // Process each permutation
        for (index, valueSet) in values.enumerated() {
            // Check for cancellation
            let currentState = queueManager.getQueue(for: conversationID)
                .first(where: { $0.id == prompt.id })

            if currentState?.cancelRequested == true {
                print("⏹️ Template processing cancelled")
                return
            }

            // Substitute variables
            var processedPrompt = prompt.prompt
            for (varIndex, variable) in variables.enumerated() {
                let value = valueSet[varIndex]
                processedPrompt = processedPrompt.replacingOccurrences(of: "{{\(variable)}}", with: value)
            }

            // Execute
            await executePrompt(processedPrompt, conversationID, provider, model)

            // Update progress
            queueManager.updatePrompt(
                conversationID: conversationID,
                promptID: prompt.id,
                currentProgress: index + 1
            )
        }
    }

    /// Process retry prompts
    private func processRetryPrompt(
        _ prompt: QueuedPrompt,
        conversationID: UUID,
        provider: ModelProvider?,
        model: String?
    ) async {
        let retries = prompt.retryCount ?? 1
        guard let executePrompt = onExecutePrompt else { return }

        queueManager.updatePrompt(
            conversationID: conversationID,
            promptID: prompt.id,
            totalProgress: retries
        )

        for attempt in 1...retries {
            // Check for cancellation
            let currentState = queueManager.getQueue(for: conversationID)
                .first(where: { $0.id == prompt.id })

            if currentState?.cancelRequested == true {
                return
            }

            await executePrompt(prompt.prompt, conversationID, provider, model)

            queueManager.updatePrompt(
                conversationID: conversationID,
                promptID: prompt.id,
                currentProgress: attempt
            )
        }
    }

    /// Process repeated prompts
    private func processRepeatedPrompt(
        _ prompt: QueuedPrompt,
        conversationID: UUID,
        provider: ModelProvider?,
        model: String?
    ) async {
        let repeats = prompt.repeatCount ?? 1
        guard let executePrompt = onExecutePrompt else { return }

        queueManager.updatePrompt(
            conversationID: conversationID,
            promptID: prompt.id,
            totalProgress: repeats
        )

        for iteration in 1...repeats {
            // Check for cancellation
            let currentState = queueManager.getQueue(for: conversationID)
                .first(where: { $0.id == prompt.id })

            if currentState?.cancelRequested == true {
                return
            }

            await executePrompt(prompt.prompt, conversationID, provider, model)

            queueManager.updatePrompt(
                conversationID: conversationID,
                promptID: prompt.id,
                currentProgress: iteration
            )
        }
    }
}
