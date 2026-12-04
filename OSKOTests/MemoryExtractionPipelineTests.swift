//
//  MemoryExtractionPipelineTests.swift
//  OSKOTests
//
//  Phase 3 end to end with a scripted mock backend (deterministic, no live model): sendMessage -> pre-filter ->
//  queued async extraction -> parse/validate -> upsert into a temp-dir SQLite store.
//

import Foundation
import Testing
@testable import OSKO

private actor ScriptedBackend: LLMGenerating {
    var chatReply = "Anotado. [EMOTION:idle]"
    var extractionResponses: [String] = []
    var fallbackExtractionResponse = #"{"facts":[]}"#
    var extractionDelayNanoseconds: UInt64 = 0
    private(set) var extractionRequests: [LLMGenerationRequest] = []
    private(set) var chatRequests: [LLMGenerationRequest] = []
    private(set) var activeExtractions = 0
    private(set) var maxActiveExtractions = 0
    private(set) var cancelledExtractions = 0

    func setExtractionResponses(_ responses: [String], fallback: String? = nil) {
        extractionResponses = responses
        if let fallback { fallbackExtractionResponse = fallback }
    }

    func setExtractionDelay(_ nanoseconds: UInt64) { extractionDelayNanoseconds = nanoseconds }

    func loadModel(modelPath: String) async throws {}

    func generateStream(
        request: LLMGenerationRequest,
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        guard request.maxTokens == AIModelManager.extractionMaxTokens else {
            chatRequests.append(request)
            await onToken(chatReply)
            return chatReply
        }
        activeExtractions += 1
        maxActiveExtractions = max(maxActiveExtractions, activeExtractions)
        defer { activeExtractions -= 1 }
        do {
            if extractionDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: extractionDelayNanoseconds) }
            try Task.checkCancellation()
        } catch {
            cancelledExtractions += 1
            throw error
        }
        extractionRequests.append(request)
        return extractionResponses.isEmpty ? fallbackExtractionResponse : extractionResponses.removeFirst()
    }
}

private func factJSON(_ facts: [(type: String, key: String, content: String)]) -> String {
    let items = facts.map { #"{"type":"\#($0.type)","topic_key":"\#($0.key)","content":"\#($0.content)"}"# }
    return #"{"facts":["# + items.joined(separator: ",") + "]}"
}

@Suite("Memory extraction pipeline", .serialized)
@MainActor
struct MemoryExtractionPipelineTests {
    private struct Environment {
        let viewModel: OSKOViewModel
        let store: SQLiteMemoryStore
        let backend: ScriptedBackend
        let directory: URL
    }

    private func makeEnvironment(preFilter: Bool = true, directory: URL? = nil) async -> Environment {
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("MemoryExtractionPipelineTests-\(UUID().uuidString)", isDirectory: true)
        let backend = ScriptedBackend()
        let manager = AIModelManager(backend: backend)
        await manager.loadModel()
        let store = SQLiteMemoryStore(directory: directory)
        let viewModel = OSKOViewModel(
            aiManager: manager,
            memoryManager: store,
            autoLoad: false,
            preFilterMemoryExtraction: preFilter,
            isVoiceOutputEnabled: false
        )
        return Environment(viewModel: viewModel, store: store, backend: backend, directory: directory)
    }

    /// Sends one message and waits for the reply AND the background extraction.
    private func send(_ text: String, on viewModel: OSKOViewModel, waitForMemory: Bool = true) async {
        viewModel.userInput = text
        viewModel.sendMessage()
        await viewModel.lastResponseTask?.value
        if waitForMemory { await viewModel.lastMemoryExtractionTask?.value }
    }

    @Test("A soft-deleted dislike is revived when the user states it again, across a restart")
    func tombstonedDislikeIsRestated() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MemoryExtractionPipelineTests-tomb-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let seed = SQLiteMemoryStore(directory: directory)
            await seed.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacha", content: "Al usuario no le gusta la remolacha"))
            await seed.softDelete(id: await seed.records()[0].id)
            #expect(await seed.records().isEmpty)
        }
        let env = await makeEnvironment(directory: directory)
        await send("no me gusta la remolacha", on: env.viewModel)

        let records = await env.store.records()
        #expect(records.count == 1)
        #expect(records.first?.content == "Al usuario no le gusta la remolacha")
        let reopened = SQLiteMemoryStore(directory: directory)
        #expect(await reopened.retrieveRelevantMemories(for: "¿me gusta la remolacha?").contains("no le gusta la remolacha"))
    }

    // MARK: The reported bug

    @Test("'no me gustaba la remolacha' passes the pre-filter and is stored after sendMessage")
    func dislikeIsStored() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([factJSON([
            ("preference", "user/dislike/remolacha", "Al usuario no le gustaba la remolacha"),
        ])])

        await send("no me gustaba la remolacha", on: env.viewModel)

        let records = await env.store.records()
        #expect(records.count == 1)
        // The rule-based fact wins over the LLM's (same slug): one row, canonical key family, present tense.
        #expect(records.first?.topicKey == "user/preference/remolacha")
        #expect(records.first?.type == "preference")
        #expect(records.first?.content == "Al usuario no le gusta la remolacha")
        // "After restarting the app": a brand-new store over the same directory still finds it.
        let reopened = SQLiteMemoryStore(directory: env.directory)
        #expect(await reopened.retrieveRelevantMemories(for: "¿qué comida no me gusta? la remolacha").contains("remolacha"))

        // The extraction request follows the spike-validated shape.
        let requests = await env.backend.extractionRequests
        let request = requests.first
        #expect(requests.count == 1)
        #expect(request?.maxTokens == 300)
        #expect(request?.temperature == 0.1)
        #expect(request?.messages.count == 1 + AIModelManager.extractionFewShots.count * 2 + 1)
        #expect(request?.messages.first?.role == .system)
        #expect(request?.messages.last?.content == "User: no me gustaba la remolacha\nAssistant: Anotado.")
    }

    @Test("Rule facts are saved even when the LLM returns nothing, garbage, or the model is slow")
    func rulesIndependentOfLLM() async {
        for response in [#"{"facts":[]}"#, "¡Claro! {{{ basura ]]"] {
            let env = await makeEnvironment()
            defer { try? FileManager.default.removeItem(at: env.directory) }
            await env.backend.setExtractionResponses([], fallback: response)
            await send("no me gustaba la remolacha", on: env.viewModel)
            #expect(await env.store.records().map(\.content) == ["Al usuario no le gusta la remolacha"])
        }
        // Even with the pre-filter disabled/enabled and the LLM still busy, the rule fact is already stored
        // when the reply task finishes (it never waits for TTS or the LLM).
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionDelay(500_000_000)
        await send("odio el cilantro", on: env.viewModel, waitForMemory: false)
        #expect(await env.store.records().map(\.topicKey) == ["user/preference/cilantro"])
        env.viewModel.lastMemoryExtractionTask?.cancel()
    }

    @Test("A contradicting LLM fact never overrides the rule fact; an unrelated LLM fact is still saved")
    func ruleWinsLLMComplements() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([factJSON([
            ("preference", "user/preference/remolacha", "Al usuario le gusta la remolacha"),
            ("project", "project/app-notas", "El usuario está armando una app de notas"),
        ])])
        await send("no me gusta la remolacha, y estoy armando una app de notas", on: env.viewModel)
        let byKey = Dictionary(uniqueKeysWithValues: await env.store.records().map { ($0.topicKey ?? "", $0.content) })
        #expect(byKey["user/preference/remolacha"] == "Al usuario no le gusta la remolacha")
        // The project statement is now captured by the rules (key from the user's own words); the LLM's duplicate
        // of the same project is dropped by the anchor merge, so exactly one project row remains.
        #expect(byKey["project/app-de-notas"] == "El usuario está armando una app de notas")
        #expect(byKey["project/app-notas"] == nil)
        #expect(byKey.count == 2)
    }

    @Test("End to end flip: a later opposite statement replaces the stored preference")
    func flipEndToEnd() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await send("no me gusta la remolacha", on: env.viewModel)
        await send("ahora sí me gusta la remolacha", on: env.viewModel)
        let records = await env.store.records()
        #expect(records.count == 1)
        #expect(records[0].content == "Al usuario le gusta la remolacha")
    }

    // MARK: Questions and polarity flips (the "¿me gusta la remolacha?" bug)

    private let flippedLLM = factJSON([("preference", "user/preference/remolacha", "Al usuario le gusta la remolacha")])

    @Test("A question never produces stored facts: 'me gusta la remolacha?' leaves the stored dislike intact")
    func questionDoesNotFlipDislike() async {
        for question in ["me gusta la remolacha?", "¿me gusta la remolacha?", "do I like beets?", "¿Sabes si me gusta la remolacha?"] {
            let env = await makeEnvironment()
            defer { try? FileManager.default.removeItem(at: env.directory) }
            await send("no me gusta la remolacha", on: env.viewModel)
            await env.backend.setExtractionResponses([flippedLLM], fallback: flippedLLM)
            let before = await env.backend.extractionRequests.count
            await send(question, on: env.viewModel)
            let records = await env.store.records()
            #expect(records.map(\.content) == ["Al usuario no le gusta la remolacha"], "\(question)")
            // The LLM extractor was not even asked.
            #expect(await env.backend.extractionRequests.count == before, "\(question)")
        }
    }

    @Test("An LLM fact that flips a stored preference is dropped even from a non-question statement")
    func llmCannotFlipStoredPreference() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await send("no me gusta la remolacha", on: env.viewModel)
        await env.backend.setExtractionResponses([flippedLLM], fallback: flippedLLM)
        await send("hoy cociné algo con eso en la cena", on: env.viewModel)
        #expect(await env.store.records().map(\.content) == ["Al usuario no le gusta la remolacha"])
        let flip = MemoryFact(type: .preference, topicKey: "user/preference/remolacha", content: "Al usuario le gusta la remolacha")
        let agree = MemoryFact(type: .preference, topicKey: "user/preference/remolacha", content: "Al usuario no le gusta la remolacha")
        let other = MemoryFact(type: .preference, topicKey: "user/preference/cilantro", content: "Al usuario le gusta el cilantro")
        #expect(await env.store.contradictsStoredPreference(flip))
        #expect(await env.store.contradictsStoredPreference(agree) == false)
        #expect(await env.store.contradictsStoredPreference(other) == false)
    }

    @Test("An explicit statement through the rules still flips, and history is preserved")
    func explicitStatementFlipsWithHistory() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([], fallback: flippedLLM)
        await send("no me gusta la remolacha", on: env.viewModel)
        await send("ahora sí me gusta la remolacha", on: env.viewModel)
        let record = await env.store.records().first
        #expect(record?.content == "Al usuario le gusta la remolacha")
        let history = await env.store.history(id: record?.id ?? -1)
        #expect(history.map(\.content).contains("Al usuario no le gusta la remolacha"))
    }

    @Test("Question detection: pure questions only; 'me gusta la remolacha' is still a statement")
    func questionDetection() {
        for q in ["me gusta la remolacha?", "¿me gusta la remolacha?", "do I like beets?", "¿Cuál es mi comida favorita?",
                  "sabes si me gusta la remolacha", "Cómo me llamo", "what food do I dislike"] {
            #expect(MemoryExtractionPreFilter.isQuestionMessage(q), "\(q)")
        }
        for s in ["me gusta la remolacha", "no me gusta la remolacha", "Vivo en Quito, ¿y tú?", "ahora sí me gusta la remolacha",
                  "I love cycling", "me gusta la remolacha. ¿y a ti?"] {
            #expect(!MemoryExtractionPreFilter.isQuestionMessage(s), "\(s)")
        }
        #expect(RuleBasedFactExtractor.extract(from: "me gusta la remolacha?").isEmpty)
        #expect(RuleBasedFactExtractor.extract(from: "no me gusta la remolacha?").isEmpty)
        #expect(RuleBasedFactExtractor.extract(from: "¿me gusta la remolacha?").isEmpty)
        #expect(RuleBasedFactExtractor.extract(from: "me gusta la remolacha").map(\.content) == ["Al usuario le gusta la remolacha"])
    }

    @Test("Validator drops every fact when the user text is a question")
    func validatorDropsForQuestions() {
        let raw = [RawMemoryFact(type: "preference", topicKey: "user/preference/remolacha", content: "Al usuario le gusta la remolacha")]
        #expect(MemoryFactParser.validateDetailed(raw, userText: "¿me gusta la remolacha?").accepted.isEmpty)
        #expect(MemoryFactParser.validateDetailed(raw, userText: "¿me gusta la remolacha?").dropped.first?.reason == .questionMessage)
        #expect(MemoryFactParser.validateDetailed(raw, userText: "me gusta la remolacha").accepted.count == 1)
    }

    @Test("Projects and decisions are stored by rules even when the LLM returns nothing; questions store nothing")
    func projectsAndDecisionsByRules() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([], fallback: #"{"facts":[]}"#)
        await send("estoy construyendo una app de recetas con SwiftUI", on: env.viewModel)
        await send("decidí que voy a usar Postgres para mi backend", on: env.viewModel)
        var byKey = Dictionary(uniqueKeysWithValues: await env.store.records().map { ($0.topicKey ?? "", $0) })
        #expect(byKey["project/app-de-recetas"]?.content == "El usuario está construyendo una app de recetas con SwiftUI")
        #expect(byKey["project/app-de-recetas"]?.type == "project")
        #expect(byKey["decision/backend"]?.content == "El usuario decidió usar Postgres para su backend")
        #expect(byKey["decision/backend"]?.type == "decision")

        // Questions never store or change anything, even if the LLM invents a fact.
        let invented = factJSON([("project", "project/otra-app", "El usuario está construyendo otra app")])
        await env.backend.setExtractionResponses([invented], fallback: invented)
        let before = await env.store.records().count
        await send("¿en qué proyecto estoy trabajando?", on: env.viewModel)
        await send("what am I building?", on: env.viewModel)
        await send("¿qué decidí sobre el backend?", on: env.viewModel)
        #expect(await env.store.records().count == before)

        // The same project mentioned again updates the same row.
        await send("estoy desarrollando una app de recetas para iOS", on: env.viewModel)
        byKey = Dictionary(uniqueKeysWithValues: await env.store.records().map { ($0.topicKey ?? "", $0) })
        #expect(byKey["project/app-de-recetas"]?.content == "El usuario está desarrollando una app de recetas para iOS")
        #expect(byKey.keys.filter { $0.hasPrefix("project/") }.count == 1)
    }

    @Test("Multi-fact reply: every valid fact is stored with its type and key; junk facts are dropped")
    func multiFactWithJunk() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([factJSON([
            ("profile", "user/name", "El usuario se llama Marta"),
            ("profile", "user/location", "El usuario vive en Lima"),
            ("profile", "assistant/name", "El asistente se llama OSKO"),
            ("profile", "user/job", "El usuario no ha dicho su trabajo"),
            ("project", "project/piano", "El usuario está aprendiendo piano"),
        ])])
        await send("Soy Marta, vivo en Lima y estoy aprendiendo piano", on: env.viewModel)
        let keys = Set(await env.store.records().compactMap(\.topicKey))
        #expect(keys == ["user/name", "user/location", "project/piano"])
    }

    @Test("A changed fact replaces the old one end to end (same topic_key)")
    func changedLocationReplaces() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([
            factJSON([("profile", "user/location", "El usuario vive en Lima")]),
            factJSON([("profile", "user/location", "El usuario vive en Bogotá")]),
        ])
        await send("vivo en Lima desde hace años", on: env.viewModel)
        await send("me mudé a Bogotá la semana pasada", on: env.viewModel)

        let records = await env.store.records()
        #expect(records.count == 1)
        #expect(records[0].content == "El usuario vive en Bogotá")
        #expect(records[0].revisionCount == 2)
        #expect(await env.store.history(id: records[0].id).map(\.content) == ["El usuario vive en Lima"])
    }

    // MARK: Pre-filter

    @Test("Greetings, thanks, acks and pure questions never reach the model")
    func preFilterSkipsChitChat() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        for text in ["hola", "gracias", "ok", "jaja", "dale", "¿quién eres?", "who are you?", "hola, ¿cómo estás?"] {
            await send(text, on: env.viewModel)
        }
        #expect(await env.backend.extractionRequests.isEmpty)
        #expect(await env.backend.chatRequests.count == 8)
        #expect(await env.store.records().isEmpty)
    }

    @Test("With the pre-filter disabled every message is extracted")
    func preFilterCanBeDisabled() async {
        let env = await makeEnvironment(preFilter: false)
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await send("hola", on: env.viewModel)
        #expect(await env.backend.extractionRequests.count == 1)
    }

    // MARK: Robustness

    @Test("Malformed model output: one retry, then silence; nothing stored, nothing crashes, nothing blocks")
    func malformedOutputIsHarmless() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([], fallback: "¡Claro! Aquí tienes: {{{ no es json ]]")

        await send("tengo un perro muy grande", on: env.viewModel)

        #expect(await env.backend.extractionRequests.count == 2) // first attempt + exactly one retry
        #expect(await env.store.records().isEmpty)
        #expect(!env.viewModel.isThinking)
        // The pipeline is still alive afterwards.
        await env.backend.setExtractionResponses([factJSON([("profile", "user/pet", "El usuario tiene un perro")])], fallback: #"{"facts":[]}"#)
        await send("tengo un perro muy bueno", on: env.viewModel)
        #expect(await env.store.records().count == 1)
    }

    @Test("The retry recovers when the second attempt is valid")
    func retryRecovers() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionResponses([
            "garbage",
            factJSON([("profile", "user/pet", "El usuario tiene un perro")]),
        ])
        await send("tengo un perro grande", on: env.viewModel)
        #expect(await env.backend.extractionRequests.count == 2)
        #expect(await env.store.records().count == 1)
    }

    @Test("Extraction never blocks the reply: the answer is shown before the slow model finishes")
    func extractionDoesNotBlockReply() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionDelay(500_000_000)
        await env.backend.setExtractionResponses([factJSON([("profile", "user/pet", "El usuario tiene un perro")])])

        await send("tengo un perro grande", on: env.viewModel, waitForMemory: false)

        #expect(!env.viewModel.isThinking)
        #expect(env.viewModel.chatHistory.last?.text == "Anotado.")
        #expect(await env.store.records().isEmpty) // still extracting in the background
        await env.viewModel.lastMemoryExtractionTask?.value
        #expect(await env.store.records().count == 1)
    }

    @Test("Cancelling the extraction task saves nothing, and the queue keeps working afterwards")
    func cancellation() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionDelay(500_000_000)
        await env.backend.setExtractionResponses([factJSON([("profile", "user/pet", "El usuario tiene un perro")])])

        await send("tengo un perro grande", on: env.viewModel, waitForMemory: false)
        env.viewModel.lastMemoryExtractionTask?.cancel()
        await env.viewModel.lastMemoryExtractionTask?.value
        #expect(await env.store.records().isEmpty)

        await env.backend.setExtractionDelay(0)
        await env.backend.setExtractionResponses([factJSON([("profile", "user/job", "El usuario trabaja como médico")])])
        await send("trabajo como médico en un hospital", on: env.viewModel)
        #expect(await env.store.records().map(\.topicKey) == ["user/job"])
    }

    // MARK: Serialization

    @Test("Two quick messages: extractions never overlap and both exchanges end up stored")
    func twoQuickMessagesAreSerialized() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionDelay(400_000_000)
        await env.backend.setExtractionResponses([
            factJSON([("profile", "user/pet", "El usuario tiene un perro")]),
            factJSON([("profile", "user/job", "El usuario trabaja como médico")]),
        ])

        await send("tengo un perro grande", on: env.viewModel, waitForMemory: false)
        // Second message arrives while the first extraction is still running: the reply wins, extraction 1 is re-queued.
        env.viewModel.userInput = "trabajo como médico en un hospital"
        env.viewModel.sendMessage()
        await env.backend.setExtractionDelay(0)
        await env.viewModel.lastResponseTask?.value
        await env.viewModel.lastMemoryExtractionTask?.value

        #expect(Set(await env.store.records().compactMap(\.topicKey)) == ["user/pet", "user/job"])
        #expect(await env.backend.maxActiveExtractions == 1)
        // The first extraction really was interrupted mid-flight and re-run afterwards.
        #expect(await env.backend.cancelledExtractions == 1)
        #expect(await env.backend.extractionRequests.count == 2)
    }

    @Test("The pending queue is bounded: a burst keeps the latest exchanges and drops the oldest")
    func queueIsBounded() async {
        let env = await makeEnvironment()
        defer { try? FileManager.default.removeItem(at: env.directory) }
        await env.backend.setExtractionDelay(400_000_000)
        await env.backend.setExtractionResponses([
            factJSON([("profile", "user/second", "El usuario hizo la segunda cosa")]),
            factJSON([("profile", "user/third", "El usuario hizo la tercera cosa")]),
        ])

        for text in ["tengo la primera cosa pendiente", "tengo la segunda cosa pendiente", "tengo la tercera cosa pendiente"] {
            env.viewModel.userInput = text
            env.viewModel.sendMessage()
            await env.viewModel.lastResponseTask?.value
        }
        await env.backend.setExtractionDelay(0)
        await env.viewModel.lastMemoryExtractionTask?.value

        let requests = await env.backend.extractionRequests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { !($0.messages.last?.content.contains("primera") ?? false) })
        #expect(Set(await env.store.records().compactMap(\.topicKey)) == ["user/second", "user/third"])
        #expect(await env.backend.maxActiveExtractions == 1)
    }

    // MARK: AIModelManager.extractMemoryFacts

    @Test("extractMemoryFacts: unloaded model returns nothing and calls nothing")
    func unloadedModel() async {
        let backend = ScriptedBackend()
        let manager = AIModelManager(backend: backend)
        #expect(await manager.extractMemoryFacts(userPrompt: "tengo un perro", aiResponse: "ok").isEmpty)
        #expect(await backend.extractionRequests.isEmpty)
    }

    @Test("extractMemoryFacts never sends <private> spans to the model and truncates the assistant context")
    func privacyAndTruncation() async {
        let backend = ScriptedBackend()
        let manager = AIModelManager(backend: backend)
        await manager.loadModel()
        let longReply = String(repeating: "respuesta larga ", count: 100)
        _ = await manager.extractMemoryFacts(
            userPrompt: "mi clave es <private>zzz-secret</private> y vivo en Cali",
            aiResponse: longReply
        )
        let last = await backend.extractionRequests.first?.messages.last?.content ?? ""
        #expect(!last.contains("zzz-secret"))
        #expect(last.hasPrefix("User: mi clave es y vivo en Cali\nAssistant: respuesta larga"))
        #expect(last.count <= "User: mi clave es y vivo en Cali\nAssistant: ".count + AIModelManager.maxAssistantContextLength)
        #expect(await manager.extractMemoryFacts(userPrompt: "<private>solo secreto</private>", aiResponse: "ok").isEmpty)
        #expect(await backend.extractionRequests.count == 1)
    }

    @Test("Extraction prompt carries the spike rules and the diverse few-shots")
    func promptContent() {
        let system = AIModelManager.extractionSystemPrompt
        #expect(system.contains(#"{"facts":[]}"#))
        #expect(system.contains("PREFERENCES AND DISLIKES") || system.contains("preferences AND dislikes"))
        #expect(system.contains("user/preference/<thing>"))
        #expect(!system.contains("user/dislike/<thing>"))
        #expect(AIModelManager.extractionFewShots.count == 6)
        #expect(AIModelManager.extractionFewShots[2].user.contains("no me gustaba el pepino"))
        #expect(AIModelManager.extractionFewShots[3].assistant.contains("La hermana del usuario se llama Ana"))
        #expect(AIModelManager.extractionMaxTokens == 300 && AIModelManager.extractionMaxTokens != 512)
    }
}
