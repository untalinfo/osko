//
//  OSKOViewModel.swift
//  OSKO
//
//  Created by Oscar Info Giraldo on 6/11/26.
//

import AppKit
import Combine
import Foundation
import os

@MainActor
protocol OSKOAIManaging: AnyObject {
    var isModelLoaded: Bool { get }
    var isLoading: Bool { get }
    var modelError: String? { get }

    var isModelLoadedPublisher: AnyPublisher<Bool, Never> { get }
    var isLoadingPublisher: AnyPublisher<Bool, Never> { get }
    var modelErrorPublisher: AnyPublisher<String?, Never> { get }

    func loadModel(modelPath: String) async
    func retryLoad() async
    func generateResponse(
        prompt: String,
        history: [ChatMessage],
        context: String,
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String
    func extractMemoryFacts(userPrompt: String, aiResponse: String) async -> [MemoryFact]
}

extension OSKOAIManaging {
    func loadModel() async {
        await loadModel(modelPath: AIModelManager.defaultModelPath)
    }
}

struct ChatMessage: Identifiable, Equatable {
    let id: UUID
    var text: String
    let isUser: Bool
    let isError: Bool

    init(id: UUID = UUID(), text: String, isUser: Bool, isError: Bool = false) {
        self.id = id
        self.text = text
        self.isUser = isUser
        self.isError = isError
    }
}

/// OSKOViewModel is the central coordinator between the AI Engine, Memory, Panel Presence, Gaze, and Voice Senses.
class OSKOViewModel: ObservableObject {
    @Published var userInput: String = "" {
        didSet { if inputStatus != nil, userInput != oldValue { clearInputStatus() } }
    }
    /// Short status line shown when a send is rejected (model still loading / reply in flight). The typed text is kept.
    @Published private(set) var inputStatus: String?
    nonisolated static let maxVoiceSendWaitTicks = 240
    nonisolated static let voiceSendPollNanoseconds: UInt64 = 250_000_000
    nonisolated static let modelLoadingStatus = "Still loading the model…"
    nonisolated static let replyInFlightStatus = "Wait for the current reply…"
    private var inputStatusTask: Task<Void, Never>?
    @Published private(set) var chatHistory: [ChatMessage] = []
    @Published private(set) var currentEmotion: OSKOEmotion = .idle
    @Published private(set) var isThinking: Bool = false
    @Published private(set) var isModelLoaded: Bool = false
    @Published private(set) var isModelLoading: Bool = false
    @Published private(set) var modelError: String?

    // Panel expansion & gaze tracking state
    @Published private(set) var isPanelExpanded: Bool = false
    /// Updated by global cursor gaze tracking without firing `objectWillChange` on `OSKOViewModel`.
    private(set) var eyeGazeOffset: CGSize = .zero

    // Voice senses state (STT & TTS)
    @Published var isVoiceOutputEnabled: Bool = true {
        didSet {
            if !isVoiceOutputEnabled {
                voiceSynthesizer.stopSpeaking()
            } else if !oldValue && !isThinking {
                speakLastAssistantMessage()
            }
        }
    }
    @Published private(set) var isListening: Bool = false
    @Published private(set) var speechPermissionState: OSKOSpeechPermissionState = .notDetermined
    @Published private(set) var speechStatusMessage: String?
    @Published private(set) var activeSpeechLocale: String = "es-MX"

    var enableAutoSendOnSilence: Bool
    var speechSilenceAutoSendDelay: TimeInterval

    var onPanelExpandedChanged: ((Bool) -> Void)?
    var bodyScreenCenterProvider: (() -> NSPoint)?

    private let logger = Logger(subsystem: "com.infodev.OSKO", category: "ViewModel")
    private let aiManager: any OSKOAIManaging
    private let memoryManager: any OSKOMemoryManaging
    /// True for the real app (autoLoad): longer waits, shorter history, extraction waits for TTS to finish.
    private let isLiveSession: Bool
    /// Cheap pre-filter that skips obvious non-content (greetings, thanks, pure questions). Not a keyword gate.
    private let preFilterMemoryExtraction: Bool
    let voiceSynthesizer: any OSKOVoiceSynthesizing
    let speechRecognizer: any OSKOSpeechRecognizing

    nonisolated static let blankResponseFallback = "Me quedé en blanco un segundo. ¿Me lo repites?"

    private(set) var lastResponseTask: Task<Void, Never>?
    private(set) var lastMemoryExtractionTask: Task<Void, Never>?

    /// Exchanges waiting for memory extraction. One worker drains them serially; the queue is bounded so a
    /// burst of messages never piles up model calls (oldest is dropped, with a log).
    private struct MemoryExchange: Sendable {
        let user: String
        let assistant: String
        /// Facts the deterministic extractor already saved for this message; they win over the LLM's.
        var ruleFacts: [RuleFact] = []
    }
    nonisolated private static let maxPendingExtractions = 2
    private var pendingExtractions: [MemoryExchange] = []
    private var inFlightExtraction: MemoryExchange?
    private var isExtractionRunning = false
    private var extractionGeneration = 0
    private(set) var silenceAutoSendTask: Task<Void, Never>?

    init(
        aiManager: (any OSKOAIManaging)? = nil,
        memoryManager: (any OSKOMemoryManaging)? = nil,
        voiceSynthesizer: (any OSKOVoiceSynthesizing)? = nil,
        speechRecognizer: (any OSKOSpeechRecognizing)? = nil,
        autoLoad: Bool = true,
        preFilterMemoryExtraction: Bool = true,
        isVoiceOutputEnabled: Bool = true,
        enableAutoSendOnSilence: Bool? = nil,
        speechSilenceAutoSendDelay: TimeInterval = 1.0
    ) {
        let resolvedAI = aiManager ?? AIModelManager()
        let resolvedMemory = memoryManager ?? SQLiteMemoryStore()
        let resolvedSynthesizer = voiceSynthesizer ?? OSKOVoiceSynthesizer(enableAudioPlayback: autoLoad)
        let resolvedRecognizer = speechRecognizer ?? OSKOSpeechRecognizer()

        self.aiManager = resolvedAI
        self.memoryManager = resolvedMemory
        self.isLiveSession = autoLoad
        self.preFilterMemoryExtraction = preFilterMemoryExtraction
        self.voiceSynthesizer = resolvedSynthesizer
        self.speechRecognizer = resolvedRecognizer
        self.isVoiceOutputEnabled = isVoiceOutputEnabled
        self.enableAutoSendOnSilence = enableAutoSendOnSilence ?? autoLoad
        self.speechSilenceAutoSendDelay = speechSilenceAutoSendDelay

        self.isModelLoaded = resolvedAI.isModelLoaded
        self.isModelLoading = resolvedAI.isLoading
        self.modelError = resolvedAI.modelError
        self.isListening = resolvedRecognizer.isListening
        self.speechPermissionState = resolvedRecognizer.permissionState
        self.speechStatusMessage = resolvedRecognizer.statusMessage
        self.activeSpeechLocale = resolvedRecognizer.activeLocaleIdentifier

        resolvedAI.isModelLoadedPublisher.assign(to: &$isModelLoaded)
        resolvedAI.isLoadingPublisher.assign(to: &$isModelLoading)
        resolvedAI.modelErrorPublisher.assign(to: &$modelError)

        resolvedRecognizer.onTranscriptUpdate = { [weak self] transcript, isFinal in
            guard let self else { return }
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.userInput = trimmed
            self.syncSpeechRecognizerState()
            self.scheduleAutoSendAfterSilence(isFinal: isFinal)
        }

        if autoLoad {
            Task {
                await resolvedMemory.warmUp()
                await resolvedAI.loadModel()
            }
        }
    }

    private func rejectSend(_ status: String) {
        inputStatusTask?.cancel()
        inputStatus = status
        inputStatusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.inputStatus = nil
        }
    }

    private func clearInputStatus() {
        inputStatusTask?.cancel()
        inputStatusTask = nil
        inputStatus = nil
    }

    private func scheduleAutoSendAfterSilence(isFinal: Bool) {
        guard enableAutoSendOnSilence else { return }
        silenceAutoSendTask?.cancel()
        let waitDuration = isFinal ? min(0.25, speechSilenceAutoSendDelay) : speechSilenceAutoSendDelay

        silenceAutoSendTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, waitDuration) * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let currentText = self.userInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !currentText.isEmpty else { return }
            // A voice message finalized while the model loads or a reply is in flight is kept and sent as soon
            // as OSKO is ready (typing or a newer transcript cancels this task), never silently dropped.
            var waited = 0
            while !(self.isModelLoaded && !self.isThinking) {
                guard waited < Self.maxVoiceSendWaitTicks else { return }
                waited += 1
                try? await Task.sleep(nanoseconds: Self.voiceSendPollNanoseconds)
                guard !Task.isCancelled,
                      !self.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            }
            if self.speechRecognizer.isListening {
                self.speechRecognizer.stopListening()
                self.syncSpeechRecognizerState()
            }
            self.sendMessage()
        }
    }

    func retryModelLoad() {
        Task {
            await aiManager.retryLoad()
        }
    }

    func setPanelExpanded(_ expanded: Bool) {
        guard isPanelExpanded != expanded else { return }
        isPanelExpanded = expanded
        onPanelExpandedChanged?(expanded)

        if !expanded {
            silenceAutoSendTask?.cancel()
            silenceAutoSendTask = nil
            speechRecognizer.stopListening()
            voiceSynthesizer.stopSpeaking()
            syncSpeechRecognizerState()
        } else {
            Task { [weak self] in
                guard let self else { return }
                await self.speechRecognizer.handlePanelExpansionChanged(isExpanded: true)
                self.syncSpeechRecognizerState()
            }
        }
    }

    func togglePanelExpanded() {
        setPanelExpanded(!isPanelExpanded)
    }

    func toggleVoiceListening() {
        Task { [weak self] in
            guard let self else { return }
            if !self.speechRecognizer.isListening {
                self.voiceSynthesizer.stopSpeaking()
            }
            await self.speechRecognizer.toggleListening()
            self.syncSpeechRecognizerState()
        }
    }

    func switchSpeechLocale(_ localeIdentifier: String) {
        Task { [weak self] in
            guard let self else { return }
            await self.speechRecognizer.switchLocale(localeIdentifier)
            self.syncSpeechRecognizerState()
        }
    }

    func toggleSpeechLocaleBetweenSpanishAndEnglish() {
        let isSpanish = activeSpeechLocale.lowercased().hasPrefix("es")
        switchSpeechLocale(isSpanish ? "en-US" : "es-CO")
    }

    func speakMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if speechRecognizer.isListening {
            speechRecognizer.stopListening()
            syncSpeechRecognizerState()
        }
        if !isVoiceOutputEnabled {
            isVoiceOutputEnabled = true
        }
        _ = voiceSynthesizer.speak(text: trimmed, emotion: currentEmotion, preferredLanguage: nil)
    }

    func speakLastAssistantMessage() {
        guard let lastAssistant = chatHistory.last(where: { !$0.isUser && !$0.isError }) else {
            return
        }
        speakMessage(lastAssistant.text)
    }

    func handleSpeakerButtonTapped() {
        if voiceSynthesizer.isSpeaking {
            voiceSynthesizer.stopSpeaking()
            return
        }
        if !isVoiceOutputEnabled {
            isVoiceOutputEnabled = true
            return
        }
        if chatHistory.contains(where: { !$0.isUser && !$0.isError }) {
            speakLastAssistantMessage()
        } else {
            isVoiceOutputEnabled.toggle()
        }
    }

    @discardableResult
    func updateGaze(forCursorScreenPoint cursorPoint: NSPoint, bodyCenterOverride: NSPoint? = nil) -> CGSize {
        let bodyCenter = bodyCenterOverride
            ?? bodyScreenCenterProvider?()
            ?? NSPoint(x: 720, y: 880)
        let target = OSKOGazeMath.targetEyeOffset(
            cursorScreenPoint: cursorPoint,
            bodyScreenCenter: bodyCenter,
            emotion: currentEmotion,
            isThinking: isThinking
        )
        let nextOffset = OSKOGazeMath.interpolateOffset(
            current: eyeGazeOffset,
            target: target
        )
        if abs(nextOffset.width - eyeGazeOffset.width) > 0.015
            || abs(nextOffset.height - eyeGazeOffset.height) > 0.015 {
            eyeGazeOffset = nextOffset
        }
        return eyeGazeOffset
    }

    private func syncSpeechRecognizerState() {
        isListening = speechRecognizer.isListening
        speechPermissionState = speechRecognizer.permissionState
        speechStatusMessage = speechRecognizer.statusMessage
        activeSpeechLocale = speechRecognizer.activeLocaleIdentifier
    }

    func sendMessage() {
        silenceAutoSendTask?.cancel()
        silenceAutoSendTask = nil
        // The reply has priority over memory work: pause extraction (its exchange is re-queued) so the model is free.
        interruptMemoryExtraction()

        let trimmedInput = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return }
        // A rejected message is NOT processed: the text stays in the input field, a status line explains why, and
        // nothing is stored (not even the rule-based facts, which only run for messages that are actually sent).
        guard isModelLoaded else { rejectSend(Self.modelLoadingStatus); return }
        guard !isThinking else { rejectSend(Self.replyInFlightStatus); return }
        clearInputStatus()

        if speechRecognizer.isListening {
            speechRecognizer.stopListening()
            syncSpeechRecognizerState()
        }
        voiceSynthesizer.stopSpeaking()

        let historyLimit = isLiveSession ? 6 : 16
        let priorHistory = Array(chatHistory.filter { !$0.isError }.suffix(historyLimit))
        chatHistory.append(ChatMessage(text: trimmedInput, isUser: true))
        userInput = ""

        isThinking = true
        currentEmotion = .concentration

        // Deterministic extraction first: explicit statements are saved right away, independent of the model,
        // the pre-filter, TTS and the LLM extraction that may follow.
        let ruleFacts = RuleBasedFactExtractor.extractDetailed(from: trimmedInput)

        lastResponseTask = Task { [weak self] in
            guard let self else { return }
            for ruleFact in ruleFacts {
                await self.memoryManager.saveFact(ruleFact.fact)
            }
            if !ruleFacts.isEmpty {
                self.logger.debug("Rule-based memory extraction saved \(ruleFacts.count, privacy: .public) fact(s)")
            }
            let context = await self.memoryManager.retrieveRelevantMemories(for: trimmedInput)
            var rawResponse = ""
            var assistantMessageID: UUID?

            do {
                try Task.checkCancellation()
                let fullResponse = try await self.aiManager.generateResponse(
                    prompt: trimmedInput,
                    history: priorHistory,
                    context: context
                ) { token in
                    rawResponse += token
                    let visibleText = CharacterEngine.stripStreamingTags(from: rawResponse)
                    guard !visibleText.isEmpty else { return }

                    if let existingID = assistantMessageID,
                       let index = self.chatHistory.firstIndex(where: { $0.id == existingID }) {
                        self.chatHistory[index].text = visibleText
                    } else {
                        let newMessage = ChatMessage(text: visibleText, isUser: false)
                        assistantMessageID = newMessage.id
                        self.chatHistory.append(newMessage)
                    }
                }

                var parsed = CharacterEngine.parseResponse(fullResponse)
                var usedBlankFallback = false
                if parsed.cleanText.isEmpty {
                    // Never leave the user staring at nothing (tag-only/empty model output).
                    self.logger.error("Blank model response after retry; showing fallback line")
                    parsed = CharacterEngine.ParsedResponse(cleanText: Self.blankResponseFallback, emotion: parsed.emotion)
                    usedBlankFallback = true
                }
                if !parsed.cleanText.isEmpty {
                    if let existingID = assistantMessageID,
                       let index = self.chatHistory.firstIndex(where: { $0.id == existingID }) {
                        self.chatHistory[index].text = parsed.cleanText
                    } else {
                        self.chatHistory.append(ChatMessage(text: parsed.cleanText, isUser: false, isError: usedBlankFallback))
                    }
                } else if let existingID = assistantMessageID,
                          let index = self.chatHistory.firstIndex(where: { $0.id == existingID }) {
                    self.chatHistory.remove(at: index)
                }

                self.currentEmotion = parsed.emotion
                self.isThinking = false

                if usedBlankFallback { return }
                guard !parsed.cleanText.isEmpty else { return }
                let assistantOutput = parsed.cleanText
                if self.isVoiceOutputEnabled {
                    _ = self.voiceSynthesizer.speak(
                        text: assistantOutput,
                        emotion: parsed.emotion,
                        preferredLanguage: nil
                    )
                }

                // The pre-filter only gates the LLM call; the rule facts were already saved above.
                if MemoryExtractionPreFilter.isQuestionMessage(trimmedInput) {
                    self.logger.debug("Memory extraction skipped: the message is a question")
                    return
                }
                if self.preFilterMemoryExtraction && !MemoryExtractionPreFilter.shouldExtract(from: trimmedInput) {
                    self.logger.debug("Memory extraction skipped by pre-filter")
                    return
                }
                self.enqueueMemoryExtraction(MemoryExchange(user: trimmedInput, assistant: assistantOutput, ruleFacts: ruleFacts))
            } catch is CancellationError {
                self.isThinking = false
                self.currentEmotion = .idle
                if let existingID = assistantMessageID,
                   let index = self.chatHistory.firstIndex(where: { $0.id == existingID }),
                   self.chatHistory[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.chatHistory.remove(at: index)
                }
            } catch {
                self.logger.error("Failed to generate response: \(error.localizedDescription, privacy: .public)")
                self.isThinking = false
                self.currentEmotion = .empathy

                let fallback = "Hubo un problema en mi procesamiento. ¿Intentamos de nuevo?"
                if let existingID = assistantMessageID,
                   let index = self.chatHistory.firstIndex(where: { $0.id == existingID }) {
                    self.chatHistory[index] = ChatMessage(
                        id: existingID,
                        text: fallback,
                        isUser: false,
                        isError: true
                    )
                } else {
                    self.chatHistory.append(ChatMessage(text: fallback, isUser: false, isError: true))
                }
            }
        }
    }

    // MARK: Memory extraction queue

    private func enqueueMemoryExtraction(_ exchange: MemoryExchange) {
        pendingExtractions.append(exchange)
        while pendingExtractions.count > Self.maxPendingExtractions {
            pendingExtractions.removeFirst()
            logger.debug("Memory extraction queue full: dropped the oldest pending exchange")
        }
        startMemoryExtractionWorkerIfNeeded()
    }

    /// Cancels the running worker and puts its in-flight exchange back at the head of the queue.
    private func interruptMemoryExtraction() {
        guard isExtractionRunning else { return }
        lastMemoryExtractionTask?.cancel()
        extractionGeneration += 1 // anything the cancelled worker still tries to do is ignored
        isExtractionRunning = false
        if let inFlight = inFlightExtraction {
            pendingExtractions.insert(inFlight, at: 0)
            inFlightExtraction = nil
            while pendingExtractions.count > Self.maxPendingExtractions {
                pendingExtractions.removeFirst()
                logger.debug("Memory extraction queue full: dropped the oldest pending exchange")
            }
        }
    }

    private func startMemoryExtractionWorkerIfNeeded() {
        guard !isExtractionRunning, !pendingExtractions.isEmpty else { return }
        isExtractionRunning = true
        extractionGeneration += 1
        let generation = extractionGeneration
        lastMemoryExtractionTask = Task { [weak self] in
            await self?.drainMemoryExtractions(generation: generation)
        }
    }

    private func drainMemoryExtractions(generation: Int) async {
        let aiManager = self.aiManager
        let memoryManager = self.memoryManager
        let synthesizer = self.voiceSynthesizer
        defer {
            // Only the current worker may release the slot (an interrupted one was already released).
            if generation == extractionGeneration {
                isExtractionRunning = false
                inFlightExtraction = nil
            }
        }

        while generation == extractionGeneration, !Task.isCancelled, !pendingExtractions.isEmpty {
            if isLiveSession {
                // Never compete with speech playback.
                while synthesizer.isSpeaking && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            guard generation == extractionGeneration, !Task.isCancelled, !pendingExtractions.isEmpty else { break }

            let exchange = pendingExtractions.removeFirst()
            inFlightExtraction = exchange
            let llmFacts = await aiManager.extractMemoryFacts(userPrompt: exchange.user, aiResponse: exchange.assistant)
            let merged = RuleBasedFactExtractor.merge(ruleFacts: exchange.ruleFacts, llmFacts: llmFacts)
            // LLM facts may add or confirm, never flip a stored like/dislike (only explicit statements do).
            var facts: [MemoryFact] = []
            for fact in merged {
                if await memoryManager.contradictsStoredPreference(fact) {
                    logger.debug("Memory extraction dropped an LLM fact that contradicts a stored preference (reason: polarityFlip)")
                } else {
                    facts.append(fact)
                }
            }
            if facts.count != llmFacts.count {
                logger.debug("Memory merge: \(llmFacts.count - facts.count, privacy: .public) LLM fact(s) dropped in favor of rule facts")
            }
            // Interrupted or cancelled while the model ran: the interrupter already re-queued the exchange.
            guard generation == extractionGeneration, !Task.isCancelled else { return }
            inFlightExtraction = nil

            for fact in facts {
                guard generation == extractionGeneration, !Task.isCancelled else { return }
                await memoryManager.saveFact(fact)
            }
            logger.debug("Memory extraction saved \(facts.count, privacy: .public) fact(s)")
        }
    }
}
