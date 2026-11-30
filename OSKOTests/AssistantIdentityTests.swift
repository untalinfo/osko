//
//  AssistantIdentityTests.swift
//  OSKOTests
//
//  "¿Quién eres?" asks about OSKO, not about the user: it must never surface or boost user-identity facts.
//

import Foundation
import Testing
@testable import OSKO

@Suite("Assistant identity vs user identity")
struct AssistantIdentityTests {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AssistantIdentityTests-\(UUID().uuidString)", isDirectory: true)
    }

    private static let assistantQueries = [
        "¿Quién eres?", "quién eres tú", "quien eres tu", "¿Cómo te llamas?", "como te llamas", "¿Qué eres?",
        "cuál es tu nombre", "¿Quién es OSKO?", "¿eres OSKO?", "who are you", "Who are you?", "what's your name",
        "What is your name?", "what are you", "who is OSKO", "are you OSKO?", "introduce yourself",
    ]

    private static let userQueries = [
        "quién soy", "¿Quién soy yo?", "¿Cómo me llamo?", "cuál es mi nombre", "who am I", "What's my name?",
        "what is my name",
    ]

    private func seededStore(_ dir: URL) async -> SQLiteMemoryStore {
        let store = SQLiteMemoryStore(directory: dir)
        await store.saveObservation(content: "El usuario se llama Oscar.")
        await store.saveObservation(content: "El usuario vive en Lima.")
        await store.saveObservation(content: "Al usuario le gusta el café.")
        return store
    }

    @Test("Assistant-identity questions (ES+EN) retrieve nothing and trigger no identity/name boost")
    func assistantQueriesRetrieveNothing() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = await seededStore(dir)

        for query in Self.assistantQueries {
            #expect(await store.retrieveRelevantMemories(for: query) == "", "query: \(query)")
            let built = MemoryQueryBuilder.build(prompt: query)
            #expect(built.isAssistantIdentity, "query: \(query)")
            #expect(!built.isIdentity && !built.isName, "query: \(query)")
            #expect(built.match.isEmpty, "query: \(query)")
        }
    }

    @Test("The legacy JSON manager also ignores assistant-identity questions")
    func jsonManagerIgnoresAssistantQueries() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = OSKOMemoryManager(storageURL: dir.appendingPathComponent("osko_memory.json"))
        await manager.saveObservation(content: "El usuario se llama Oscar.")
        for query in Self.assistantQueries {
            #expect(await manager.retrieveRelevantMemories(for: query) == "", "query: \(query)")
        }
        #expect(await manager.retrieveRelevantMemories(for: "cómo me llamo").contains("se llama Oscar"))
    }

    @Test("User-identity questions still surface the name fact first")
    func userQueriesStillWork() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = await seededStore(dir)

        for query in Self.userQueries {
            let result = await store.retrieveRelevantMemories(for: query)
            #expect(result.components(separatedBy: "\n").dropFirst().first == "- El usuario se llama Oscar.", "query: \(query)")
            #expect(!MemoryQueryBuilder.build(prompt: query).isAssistantIdentity, "query: \(query)")
        }
    }

    @Test("A mixed question that also asks about the user is treated as a user-identity query")
    func mixedQuestionIsUserQuery() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = await seededStore(dir)
        let result = await store.retrieveRelevantMemories(for: "¿quién eres tú y cómo me llamo?")
        #expect(result.contains("se llama Oscar"))
    }

    @Test("Bare 'quien'/'who' no longer make a query an identity query")
    func bareInterrogativesAreNotIdentity() {
        #expect(!MemoryTextRules.identityQueryTerms.contains("quien"))
        #expect(!MemoryTextRules.identityQueryTerms.contains("who"))
        #expect(!MemoryTextRules.isIdentityQuery(collapsedQuery: "quien es osko", queryTokens: ["quien", "osko"]))
        #expect(!MemoryTextRules.isIdentityQuery(collapsedQuery: "who invented swift", queryTokens: ["who", "invented", "swift"]))
        #expect(MemoryTextRules.isIdentityQuery(collapsedQuery: "quien soy", queryTokens: ["quien", "soy"]))
        #expect(MemoryTextRules.isIdentityQuery(collapsedQuery: "who am i", queryTokens: ["who", "am"]))
    }

    @Test("System prompt separates the assistant (OSKO) from the user (Oscar); memory is labelled as user facts in the user turn")
    @MainActor
    func promptRoles() {
        let manager = AIModelManager(backend: NeverCalledBackend())
        let prompt = manager.buildSystemPrompt()
        #expect(prompt.contains("tú eres OSKO"))
        #expect(prompt.contains("la persona que te escribe") || prompt.contains("La persona que te escribe"))
        #expect(prompt.contains("se llama Oscar"))
        #expect(prompt.contains("Cualquier dato de memoria describe al USUARIO, nunca a ti"))
        #expect(prompt.contains("Si te preguntan quién eres"))
        #expect(prompt.contains("ROLES"))

        let turn = AIModelManager.userTurn(prompt: "¿cómo me llamo?", memoryContext: "MEMORIAS RECUPERADAS:\n- El usuario se llama Oscar.")
        #expect(turn.contains("Datos que sabes de Oscar (el humano que te escribe, no tú)"))
        #expect(turn.contains("- Te llamas Oscar."))
        #expect(!turn.contains("MEMORIAS RECUPERADAS:"))
        #expect(turn.contains("Pregunta de Oscar sobre sí mismo (sobre Oscar, no sobre ti): ¿cómo me llamo?"))
        // A general question is not labelled as self-recall.
        #expect(AIModelManager.userTurn(prompt: "¿quién inventó Swift?", memoryContext: "MEMORIAS RECUPERADAS:\n- Al usuario le gusta Swift")
            .contains("Pregunta de Oscar: ¿quién inventó Swift?"))
    }
}

private struct NeverCalledBackend: LLMGenerating {
    func loadModel(modelPath: String) async throws {}
    func generateStream(request: LLMGenerationRequest, onToken: @escaping @MainActor (String) -> Void) async throws -> String { "" }
}
