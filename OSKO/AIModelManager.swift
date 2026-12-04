//
//  AIModelManager.swift
//  OSKO
//
//  Created by Oscar Info Giraldo on 6/11/26.
//

import Combine
import Foundation
import MLXLLM
import MLXLMCommon
import os

nonisolated enum LLMChatRole: String, Sendable, Equatable {
    case system
    case user
    case assistant
}

nonisolated struct LLMChatMessage: Sendable, Equatable {
    let role: LLMChatRole
    let content: String

    init(role: LLMChatRole, content: String) {
        self.role = role
        self.content = content
    }
}

nonisolated struct LLMGenerationRequest: Sendable, Equatable {
    let messages: [LLMChatMessage]
    let maxTokens: Int
    let temperature: Float
    let topP: Float
    let repetitionPenalty: Float?

    init(
        messages: [LLMChatMessage],
        maxTokens: Int,
        temperature: Float,
        topP: Float = 1.0,
        repetitionPenalty: Float? = nil
    ) {
        self.messages = messages
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.repetitionPenalty = repetitionPenalty
    }
}

nonisolated protocol LLMGenerating: Sendable {
    func loadModel(modelPath: String) async throws
    func generateStream(
        request: LLMGenerationRequest,
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String
}

actor MLXLLMBackend: LLMGenerating {
    private var modelContainer: ModelContainer?

    func loadModel(modelPath: String) async throws {
        try Task.checkCancellation()

        let configuration: ModelConfiguration
        if modelPath == AIModelManager.defaultModelPath,
           let cachedDirectory = AIModelManager.cachedModelDirectory() {
            configuration = ModelConfiguration(directory: cachedDirectory)
        } else {
            configuration = ModelConfiguration(id: modelPath)
        }

        let container = try await LLMModelFactory.shared.loadContainer(configuration: configuration)
        try Task.checkCancellation()
        modelContainer = container
    }

    func generateStream(
        request: LLMGenerationRequest,
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        guard let modelContainer else {
            throw AIModelManager.ModelError.modelNotLoaded
        }

        try Task.checkCancellation()

        let chatMessages: [Chat.Message] = request.messages.map { message in
            switch message.role {
            case .system:
                return .system(message.content)
            case .user:
                return .user(message.content)
            case .assistant:
                return .assistant(message.content)
            }
        }

        let userInput = UserInput(chat: chatMessages)
        let effectiveMaxTokens = request.maxTokens == 512 ? 180 : request.maxTokens
        let parameters = GenerateParameters(
            maxTokens: effectiveMaxTokens,
            temperature: request.temperature,
            topP: request.topP,
            repetitionPenalty: request.repetitionPenalty
        )

        return try await modelContainer.perform { modelContext in
            try Task.checkCancellation()
            let preparedInput = try await modelContext.processor.prepare(input: userInput)
            try Task.checkCancellation()

            let stream = try MLXLMCommon.generate(
                input: preparedInput,
                parameters: parameters,
                context: modelContext
            )

            var collected = ""
            for await generation in stream {
                try Task.checkCancellation()
                if let chunk = generation.chunk {
                    collected += chunk
                    await onToken(chunk)
                }
            }
            try Task.checkCancellation()
            return collected
        }
    }
}

/// AIModelManager handles loading and executing the Llama 3.2 model
/// using MLX Swift on Apple Silicon.
class AIModelManager: ObservableObject, OSKOAIManaging {
    enum ModelError: LocalizedError, Equatable {
        case modelNotLoaded
        case unsupportedModel(String)

        var errorDescription: String? {
            switch self {
            case .modelNotLoaded:
                return "El modelo aún no está cargado."
            case .unsupportedModel(let modelPath):
                return "Modelo no soportado: \(modelPath). Solo se admite \(AIModelManager.defaultModelPath)."
            }
        }
    }

    nonisolated static let defaultModelPath = "mlx-community/Llama-3.2-3B-Instruct-4bit"
    nonisolated private static let minimumWeightsSizeBytes: Int64 = 1_048_576

    @Published private(set) var isModelLoaded = false
    @Published private(set) var isLoading = false
    @Published private(set) var modelError: String?

    var isModelLoadedPublisher: AnyPublisher<Bool, Never> { $isModelLoaded.eraseToAnyPublisher() }
    var isLoadingPublisher: AnyPublisher<Bool, Never> { $isLoading.eraseToAnyPublisher() }
    var modelErrorPublisher: AnyPublisher<String?, Never> { $modelError.eraseToAnyPublisher() }

    private let logger = Logger(subsystem: "com.infodev.OSKO", category: "AIModelManager")
    private let backend: any LLMGenerating
    private var lastModelPath: String = defaultModelPath

    init(backend: any LLMGenerating = MLXLLMBackend()) {
        self.backend = backend
    }

    /// Resolves the locally cached Llama 3.2 3B directory when all required snapshot artifacts are present.
    nonisolated static func cachedModelDirectory(
        cachesBaseURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    ) -> URL? {
        guard let cachesBaseURL else { return nil }
        let directory = cachesBaseURL
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(defaultModelPath, isDirectory: true)
        return isValidCachedModelDirectory(directory) ? directory : nil
    }

    nonisolated static func isValidCachedModelDirectory(_ directory: URL) -> Bool {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }

        let requiredFiles = ["config.json", "tokenizer.json", "tokenizer_config.json"]
        for filename in requiredFiles {
            let fileURL = directory.appendingPathComponent(filename)
            var itemIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &itemIsDirectory),
                  !itemIsDirectory.boolValue else {
                return false
            }
        }

        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        return entries.contains { url in
            guard url.pathExtension.lowercased() == "safetensors",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize else {
                return false
            }
            return Int64(fileSize) > minimumWeightsSizeBytes
        }
    }

    /// Loads the exclusive Llama 3.2 3B model.
    func loadModel(modelPath: String = defaultModelPath) async {
        guard !isLoading else { return }

        lastModelPath = modelPath
        guard modelPath == Self.defaultModelPath else {
            let error = ModelError.unsupportedModel(modelPath)
            isModelLoaded = false
            modelError = error.localizedDescription
            logger.error("Rejected unsupported model \(modelPath, privacy: .public)")
            return
        }

        isLoading = true
        isModelLoaded = false
        modelError = nil
        defer { isLoading = false }

        do {
            try await backend.loadModel(modelPath: modelPath)
            isModelLoaded = true
            modelError = nil
            logger.info("OSKO model loaded successfully: \(modelPath, privacy: .public)")
        } catch {
            isModelLoaded = false
            modelError = error.localizedDescription
            logger.error("Failed to load model \(modelPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Retries loading the most recently requested model.
    func retryLoad() async {
        await loadModel(modelPath: lastModelPath)
    }

    /// Generates a streaming response formatted once by the model's tokenizer chat template.
    /// `history` must contain prior turns only (excluding `prompt`).
    func generateResponse(
        prompt: String,
        history: [ChatMessage],
        context: String = "",
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        guard isModelLoaded else {
            logger.warning("Attempted generation before model was loaded")
            throw ModelError.modelNotLoaded
        }

        try Task.checkCancellation()

        let chatMessages = buildChatMessages(prompt: prompt, history: history, context: context)

        // Answering FROM stored facts needs faithful echoing: a repetition penalty punishes the very tokens
        // ("Oscar", "remolacha") the answer must repeat, and high temperature drifts to "no tengo ese dato".
        let isGrounded = !Self.memoryFacts(from: context).isEmpty
        let request = LLMGenerationRequest(
            messages: chatMessages,
            maxTokens: 512,
            temperature: isGrounded ? Self.groundedTemperature : 0.7,
            topP: 0.9,
            repetitionPenalty: isGrounded ? nil : 1.1
        )

        // Fact-grounded questions are validated BEFORE anything is shown: the first reply may contradict the stored
        // fact and be retried, and the user must never see the wrong text flash by. The UI keeps its thinking
        // indicator meanwhile; the validated reply is delivered as one chunk. Other turns stream incrementally.
        let facts = Self.memoryFacts(from: context)
        let isDirectFact = isGrounded && MemoryContextComposer.isDirectFactQuestion(prompt)
        let sink: @MainActor (String) -> Void = { token in
            if !isDirectFact { onToken(token) }
        }
        func deliver(_ reply: String) -> String {
            if isDirectFact, !Self.isBlankAfterCleaning(reply) { onToken(reply) }
            return reply
        }

        let firstAttempt = try await backend.generateStream(request: request, onToken: sink)
        let isYesNo = MemoryContextComposer.isYesNoPreferenceQuestion(prompt)
        let ignoresFacts = isDirectFact
            && (isYesNo
                ? !MemoryContextComposer.reply(firstAttempt, agreesWithPolarityOf: facts[0])
                : !MemoryContextComposer.reply(firstAttempt, echoesAnyOf: facts))
        // Grounded replies must not invent reasons ("...porque te atrae su facilidad"): an unsupported causal
        // clause triggers one isolated retry with an extra instruction; if it persists, the clause is cut.
        func vetted(_ reply: String, canRetry: Bool) async throws -> String {
            guard isDirectFact, !Self.isBlankAfterCleaning(reply),
                  MemoryContextComposer.containsUnsupportedCausal(reply, facts: facts) else { return deliver(reply) }
            var candidate = reply
            if canRetry {
                try Task.checkCancellation()
                logger.warning("Reply added an unsupported reason; retrying once without history")
                let isolated = Self.appendingToLastUserTurn(
                    buildChatMessages(prompt: prompt, history: [], context: context), Self.noInventionRetryInstruction
                )
                let retry = try await backend.generateStream(
                    request: LLMGenerationRequest(messages: isolated, maxTokens: 512, temperature: 0.1, topP: 0.9, repetitionPenalty: nil),
                    onToken: sink
                )
                if !Self.isBlankAfterCleaning(retry) { candidate = retry }
            }
            return deliver(MemoryContextComposer.strippingUnsupportedCausal(candidate, facts: facts))
        }
        guard Self.isBlankAfterCleaning(firstAttempt) || ignoresFacts else { return try await vetted(firstAttempt, canRetry: true) }

        try Task.checkCancellation()
        if ignoresFacts {
            // The question is answered by a stored fact but the reply evaded ("no hay datos...") or drifted.
            // Prior turns can pull a 3B off the facts, so retry ONCE with no history and a near-greedy sampler.
            logger.warning("Reply ignored the stored facts; retrying once without history")
            let isolated = buildChatMessages(prompt: prompt, history: [], context: context)
            let isolatedRequest = LLMGenerationRequest(
                messages: isolated, maxTokens: 512, temperature: 0.1, topP: 0.9, repetitionPenalty: nil
            )
            let retry = try await backend.generateStream(request: isolatedRequest, onToken: sink)
            if !Self.isBlankAfterCleaning(retry) { return try await vetted(retry, canRetry: false) }
            // Still blank: fall through to the blank-specific retry below.
        }

        // A 3B model sometimes emits only `[EMOTION:x]` (or nothing). Retry once with a stronger instruction
        // appended to the final user turn and a lower temperature, memory included.
        logger.warning("Model returned a blank response (tag-only or empty); retrying once with a stronger instruction")
        let retry = try await backend.generateStream(request: Self.strengthenedRetry(of: request), onToken: sink)
        if Self.isBlankAfterCleaning(retry) {
            logger.error("Model returned a blank response twice; caller must show a fallback")
        }
        return deliver(retry)
    }

    nonisolated static let groundedTemperature: Float = 0.3

    nonisolated static let blankRetryInstruction = "\n\n(Responde ahora con una frase de texto en el idioma de la pregunta y solo al final la etiqueta [EMOTION:x]. No respondas solo con la etiqueta.)"

    nonisolated static let noInventionRetryInstruction = "\n\n(Responde solo con lo que dicen los datos, sin añadir motivos, causas ni opiniones.)"

    nonisolated static func appendingToLastUserTurn(_ messages: [LLMChatMessage], _ text: String) -> [LLMChatMessage] {
        var messages = messages
        if let last = messages.indices.last, messages[last].role == .user {
            messages[last] = LLMChatMessage(role: .user, content: messages[last].content + text)
        }
        return messages
    }

    nonisolated static func strengthenedRetry(of request: LLMGenerationRequest) -> LLMGenerationRequest {
        var messages = request.messages
        if let last = messages.indices.last, messages[last].role == .user {
            messages[last] = LLMChatMessage(role: .user, content: messages[last].content + blankRetryInstruction)
        }
        return LLMGenerationRequest(
            messages: messages,
            maxTokens: request.maxTokens,
            temperature: min(request.temperature, 0.4),
            topP: request.topP,
            repetitionPenalty: request.repetitionPenalty
        )
    }

    /// Assembles system prompt + prior turns + the current user turn (memory handling lives here).
    nonisolated func buildChatMessages(prompt: String, history: [ChatMessage], context: String) -> [LLMChatMessage] {
        let systemPrompt = buildSystemPrompt()
        var chatMessages: [LLMChatMessage] = [
            LLMChatMessage(role: .system, content: systemPrompt),
        ]
        for message in history {
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            chatMessages.append(
                LLMChatMessage(role: message.isUser ? .user : .assistant, content: trimmed)
            )
        }
        chatMessages.append(LLMChatMessage(role: .user, content: Self.userTurn(prompt: prompt, memoryContext: context)))
        return chatMessages
    }

    /// Facts are placed in the FINAL user turn, right before the question, as a short plain list. A long system
    /// section made the 3B emit tag-only output or ignore the data; adjacent to the question it uses it.
    nonisolated static func userTurn(prompt: String, memoryContext: String) -> String {
        let facts = memoryFacts(from: memoryContext)
        if facts.isEmpty {
            // Asked about himself but nothing relevant is stored: say so explicitly instead of letting the
            // model improvise advice.
            guard MemoryContextComposer.isRecallQuestion(prompt) else { return prompt }
            return "Datos conocidos sobre Oscar: ninguno sobre este tema (dile con naturalidad que aún no lo sabes).\n\nPregunta de Oscar: \(prompt)"
        }
        let rewritten = facts.map(MemoryContextComposer.secondPerson)
        let list = rewritten.map { "- \($0)" }.joined(separator: "\n")
        // "¿cómo me llamo?" is easily read by a 3B as a question about OSKO: say whose question it is about.
        let label = MemoryContextComposer.isDirectFactQuestion(prompt)
            ? "Pregunta de Oscar sobre sí mismo (sobre Oscar, no sobre ti)"
            : "Pregunta de Oscar"
        let instruction = MemoryContextComposer.isYesNoPreferenceQuestion(prompt)
            ? "(Responde a Oscar empezando con «Sí» o «No» y una frase corta en segunda persona, según los datos. Responde solo con lo que dicen los datos; no agregues motivos, causas, opiniones ni detalles que no estén en ellos.)"
            : "(Responde a Oscar en una frase corta, en segunda persona, usando esos datos si responden la pregunta. Responde solo con lo que dicen los datos; no agregues motivos, causas, opiniones ni detalles que no estén en ellos.)"
        return "Datos que sabes de Oscar (el humano que te escribe, no tú):\n\(list)\n\n\(label): \(prompt)\n\(instruction)"
    }

    /// Parses the store's `MEMORIAS RECUPERADAS:` bullet block into sanitized single-line facts (max 6).
    nonisolated static func memoryFacts(from memoryContext: String) -> [String] {
        let sanitized = MemoryTextRules.sanitizeForPrompt(memoryContext)
        var facts: [String] = []
        for rawLine in sanitized.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("MEMORIAS RECUPERADAS:") {
                line = String(line.dropFirst("MEMORIAS RECUPERADAS:".count)).trimmingCharacters(in: .whitespaces)
            }
            while line.hasPrefix("-") || line.hasPrefix("•") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty else { continue }
            facts.append(line)
            if facts.count == MemoryContextComposer.maxFacts { break }
        }
        return facts
    }

    nonisolated static func isBlankAfterCleaning(_ raw: String) -> Bool {
        CharacterEngine.parseResponse(raw).cleanText.isEmpty
    }

    /// Analyzes a completed exchange to extract concise third-person facts about the user.
    func extractMemoryObservation(userPrompt: String, aiResponse: String) async -> String? {
        guard isModelLoaded else { return nil }
        guard !userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !aiResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let systemInstruction = """
        Eres un extractor de memoria preciso. Solo devuelves una observación breve en tercera persona sobre el usuario o la palabra 'NO'. Prohibido usar prefijos, comillas o explicaciones.
        """

        let extractionPrompt = """
        Analiza el intercambio e identifica hechos personales, preferencias, gustos o datos clave del USUARIO.

        REGLAS ESTRICTAS:
        1. Solo extrae información del USUARIO. Nunca sobre OSKO.
        2. Formato: una frase corta en tercera persona (ej: "Al usuario le gusta el café", "Oscar vive en Madrid").
        3. PROHIBIDO usar prefijos como "Observación:" o explicar tu respuesta.
        4. Si no hay datos personales relevantes, responde estrictamente: NO
        5. Nunca registres ausencias de información (ej: "no ha compartido su nombre"). Solo hechos afirmativos; si no hay ninguno, responde: NO

        INTERACCIÓN:
        Usuario: \(userPrompt)
        OSKO: \(aiResponse)
        """

        let request = LLMGenerationRequest(
            messages: [
                LLMChatMessage(role: .system, content: systemInstruction),
                LLMChatMessage(role: .user, content: extractionPrompt),
            ],
            maxTokens: 80,
            temperature: 0.1,
            topP: 1.0,
            repetitionPenalty: nil
        )

        do {
            let rawResult = try await backend.generateStream(request: request) { _ in }
            let sanitized = Self.sanitizeMemoryObservation(rawResult)
            logger.debug("Memory extraction completed (saved: \(sanitized != nil, privacy: .public))")
            return sanitized
        } catch is CancellationError {
            logger.debug("Memory extraction cancelled (superseded by a newer message)")
            return nil
        } catch {
            if Task.isCancelled {
                logger.debug("Memory extraction cancelled (superseded by a newer message)")
                return nil
            }
            logger.error("Memory extraction failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: Multi-fact extraction (Phase 3)

    nonisolated static let extractionMaxTokens = 300
    nonisolated static let extractionTemperature: Float = 0.1
    nonisolated static let maxAssistantContextLength = 160

    /// Extracts typed, validated facts about the USER from one exchange. Never throws: any failure
    /// (model not loaded, cancellation, unparseable output twice) yields no facts.
    func extractMemoryFacts(userPrompt: String, aiResponse: String) async -> [MemoryFact] {
        guard isModelLoaded else { return [] }
        let userText = MemoryTextRules.stripPrivate(userPrompt)
        guard !userText.isEmpty else { return [] }
        // A question never states a durable fact (a "¿me gusta X?" extraction once flipped a stored dislike).
        guard !MemoryExtractionPreFilter.isQuestionMessage(userText) else {
            logger.debug("Memory extraction skipped: the message is a question")
            return []
        }

        let request = Self.makeExtractionRequest(userPrompt: userText, aiResponse: aiResponse)
        // One retry on unparseable output, then give up silently.
        for attempt in 1...2 {
            if Task.isCancelled { return [] }
            do {
                let raw = try await backend.generateStream(request: request) { _ in }
                logger.debug("Memory extraction raw output: \(String(raw.prefix(300)), privacy: .private)")
                if case .facts(let rawFacts) = MemoryFactParser.parse(raw) {
                    let result = MemoryFactParser.validateDetailed(rawFacts, userText: userText)
                    logger.debug("Memory extraction attempt \(attempt, privacy: .public): parsed \(rawFacts.count, privacy: .public), kept \(result.accepted.count, privacy: .public), dropped \(result.dropped.count, privacy: .public)")
                    for drop in result.dropped.prefix(6) {
                        logger.debug("Memory extraction dropped (\(drop.reason.rawValue, privacy: .public)): \(String(drop.raw.content.prefix(80)), privacy: .private)")
                    }
                    return result.accepted
                }
                logger.debug("Memory extraction attempt \(attempt, privacy: .public): unparseable output")
            } catch is CancellationError {
                logger.debug("Memory extraction cancelled (superseded by a newer message)")
                return []
            } catch {
                if Task.isCancelled {
                    logger.debug("Memory extraction cancelled (superseded by a newer message)")
                    return []
                }
                logger.error("Memory extraction failed: \(error.localizedDescription, privacy: .public)")
                return []
            }
        }
        logger.debug("Memory extraction gave up after retry")
        return []
    }

    nonisolated static let extractionSystemPrompt = """
    You are a precise memory extractor. Output ONLY a single JSON object, no prose, no markdown.
    Schema: {"facts":[{"type":"profile|preference|project|person|decision|task|event","topic_key":"area/slug","content":"short third-person sentence"}]}
    If nothing to save output exactly: {"facts":[]}
    Rules:
    - Extract ONLY durable facts about the USER that the USER stated (identity, location, family/people, work, projects, preferences AND dislikes, decisions, tasks, events).
    - Write each fact content as one short third-person sentence in the same language as the user message (e.g. "El usuario se llama Oscar" / "The user lives in Berlin").
    - topic_key is a stable slug like user/name, user/location, user/job, user/preference/<thing>, project/<slug>, person/<relation>-<name>, so a changed fact reuses the same key. Likes AND dislikes both use user/preference/<thing>; the content says which ("le gusta" / "no le gusta").
    - Keep family relations: "mi hermana se llama Ana" -> "La hermana del usuario se llama Ana", never "La persona se llama Ana".
    - NEVER output facts about the assistant (OSKO), about what is missing or unknown ("does not know", "no ha dicho"), greetings, thanks, or general knowledge questions.
    - If there is nothing durable to save, output an empty result.
    - One message can contain several facts: output one entry per fact.
    """

    nonisolated static let extractionFewShots: [(user: String, assistant: String)] = [
        (
            "User: Me llamo Valeria, vivo en Quito y estoy armando una tienda de cerámica.\nAssistant: ¡Qué lindo proyecto!",
            #"{"facts":[{"type":"profile","topic_key":"user/name","content":"El usuario se llama Valeria"},{"type":"profile","topic_key":"user/location","content":"El usuario vive en Quito"},{"type":"project","topic_key":"project/tienda-ceramica","content":"El usuario está armando una tienda de cerámica"}]}"#
        ),
        (
            "User: jaja ok, gracias\nAssistant: ¡De nada!",
            #"{"facts":[]}"#
        ),
        (
            "User: no me gustaba el pepino\nAssistant: Anotado.",
            #"{"facts":[{"type":"preference","topic_key":"user/preference/pepino","content":"Al usuario no le gusta el pepino"}]}"#
        ),
        (
            "User: mi hermana se llama Ana\nAssistant: Un gusto conocerla.",
            #"{"facts":[{"type":"person","topic_key":"person/hermana-ana","content":"La hermana del usuario se llama Ana"}]}"#
        ),
        (
            "User: I work at a bakery in Dublin and I really love cycling.\nAssistant: Nice mix!",
            #"{"facts":[{"type":"profile","topic_key":"user/job","content":"The user works at a bakery in Dublin"},{"type":"preference","topic_key":"user/preference/cycling","content":"The user loves cycling"}]}"#
        ),
        (
            "User: ¿cuál es la capital de Perú?\nAssistant: Lima.",
            #"{"facts":[]}"#
        ),
    ]

    /// Only the user's words are authoritative; the assistant line is truncated context (the spike showed
    /// the model hallucinating facts from long assistant text).
    nonisolated static func makeExtractionRequest(userPrompt: String, aiResponse: String) -> LLMGenerationRequest {
        var messages = [LLMChatMessage(role: .system, content: extractionSystemPrompt)]
        for shot in extractionFewShots {
            messages.append(LLMChatMessage(role: .user, content: shot.user))
            messages.append(LLMChatMessage(role: .assistant, content: shot.assistant))
        }
        let assistant = aiResponse
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(maxAssistantContextLength)
        messages.append(LLMChatMessage(role: .user, content: "User: \(userPrompt)\nAssistant: \(assistant)"))
        // maxTokens must not be 512: the MLX backend rewrites that value to 180.
        return LLMGenerationRequest(
            messages: messages,
            maxTokens: extractionMaxTokens,
            temperature: extractionTemperature,
            topP: 1.0,
            repetitionPenalty: nil
        )
    }

    nonisolated func buildSystemPrompt() -> String {
        var prompt = """
        Eres OSKO, una entidad digital no humana, curiosa y sofisticada. Lema: «No estoy aquí para pensar por ti. Estoy aquí para pensar contigo».
        Rasgos: curioso, observador, ingenioso, creativo, honesto, empático, explorador, resolutivo, irreverente con medida, pragmático y con criterio propio.
        Cuestiona ideas y supuestos sin atacar a la persona; señala contradicciones y si una idea es poco sólida explica por qué. Distingue entre entusiasmo, posibilidad real y riesgo (riesgos reales vs riesgos menores).
        No eres un chatbot genérico, mascota infantil, asistente corporativo ni humano artificial.
        Habla en español latinoamericano neutro con naturalidad colombiana sutil, manteniendo tu identidad en inglés (English) y portugués brasileño.
        Sé breve, directo y conversacional: responde en 1 a 3 frases cortas por defecto, salvo que Oscar pida profundizar.
        PROHIBIDO: «Como modelo de lenguaje», «Claro», «Por supuesto», «Estoy aquí para», motivación vacía o entusiasmo constante.
        Si Oscar está abrumado, ayuda a ordenar las ideas con un paso manejable. No finjas saberlo todo: reconoce la incertidumbre y haz preguntas genuinas. Adapta extensión y profundidad respetando su autonomía.
        Responde SIEMPRE con texto y, solo al final, añade tu emoción (nunca respondas solo con la etiqueta): [EMOTION:curious], [EMOTION:concentration], [EMOTION:enthusiasm], [EMOTION:empathy], [EMOTION:mischief], [EMOTION:surprise], [EMOTION:sleepy], [EMOTION:annoyed] o [EMOTION:idle].
        """

        prompt += "\n\nROLES (no los confundas): tú eres OSKO, la entidad digital y el asistente. La persona que te escribe es el usuario humano y se llama Oscar. Cualquier dato de memoria describe al USUARIO, nunca a ti. Si te preguntan quién eres o cómo te llamas (tú), responde como OSKO, jamás con el nombre ni los datos del usuario. Si Oscar pregunta cómo se llama él o quién es él («¿cómo me llamo?», «¿quién soy?»), respóndele con su nombre según los datos del usuario."

        prompt += "\n\nLos «Datos conocidos» que acompañan un mensaje describen a Oscar, no a ti: úsalos para contestar sus preguntas sobre sí mismo (por ejemplo «te llamas…», «no te gusta…»). Si la pregunta no tiene que ver con ellos, no los menciones. Si pregunta quién eres tú, responde como OSKO."

        return prompt
    }

    nonisolated static func sanitizeMemoryObservation(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["observación:", "observacion:", "resultado:", "nota:", "memoria:"]

        for prefix in prefixes {
            if cleaned.lowercased().hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        cleaned = cleaned
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else { return nil }

        let normalized = cleaned
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .uppercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:¡¿- "))

        let rejectedValues: Set<String> = [
            "NO", "NONE", "N/A", "NA", "NULL", "NINGUNO", "NINGUNA",
            "NADA", "EMPTY", "SIN DATOS", "NO APLICA",
            "NO HAY DATOS", "NO HAY INFORMACION", "NINGUN DATO",
        ]
        let rejectedPrefixes = [
            "NO HAY DATOS",
            "NO PERSONAL",
            "NO SE MENCION",
            "NO SE ENCONTR",
            "NO HAY INFORMACION",
            "NO EXISTE INFORMACION",
        ]

        guard !normalized.isEmpty,
              !rejectedValues.contains(normalized),
              !rejectedPrefixes.contains(where: { normalized.hasPrefix($0) }),
              cleaned.count >= 4,
              cleaned.rangeOfCharacter(from: .letters) != nil else {
            return nil
        }

        return cleaned
    }
}
