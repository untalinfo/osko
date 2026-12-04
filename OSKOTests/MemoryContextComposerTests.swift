//
//  MemoryContextComposerTests.swift
//  OSKOTests
//
//  The short, query-ordered fact list shown to the 3B model (junk, duplicates, intent, caps).
//

import Foundation
import Testing
@testable import OSKO

@Suite("MemoryContextComposer")
struct MemoryContextComposerTests {
    private func compose(_ prompt: String, ranked: [String] = [], profile: [String] = []) -> [String] {
        let query = MemoryQueryBuilder.build(prompt: prompt)
        let intent = MemoryContextComposer.intent(for: prompt, isName: query.isName, isIdentity: query.isIdentity)
        return MemoryContextComposer.compose(prompt: prompt, intent: intent, ranked: ranked, profile: profile)
    }

    private let userDB = [
        "Al usuario no le gusta la remolacha",
        "Al usuario no le gusta la remolacga",
        "El usuario es un usuario humano",
        "El usuario se llama Oscar.",
        "Al usuario le gusta la colaboración.",
        "Al usuario le gusta el diseño minimalista.",
        "A Oscar le gusta el diseño minimalista.",
    ]

    @Test("Dislike question: only dislikes, typo twin merged, likes and junk dropped")
    func dislikeQuestion() {
        for prompt in ["¿qué comida no me gusta?", "¿qué alimento no me gusta?", "what food do I dislike?"] {
            #expect(compose(prompt, ranked: userDB) == ["Al usuario no le gusta la remolacha"], "\(prompt)")
        }
    }

    @Test("Like question: only positive preferences, deduplicated across subject wording")
    func likeQuestion() {
        let facts = compose("¿qué me gusta?", ranked: userDB)
        #expect(!facts.contains { $0.contains("remolacha") })
        #expect(facts.filter { $0.contains("diseño minimalista") }.count == 1)
    }

    @Test("Name question: the single name fact")
    func nameQuestion() {
        #expect(compose("¿cómo me llamo?", ranked: userDB) == ["El usuario se llama Oscar."])
    }

    @Test("Junk tautologies are dropped, real facts are kept")
    func junk() {
        #expect(MemoryContextComposer.isJunk("El usuario es un usuario humano"))
        #expect(MemoryContextComposer.isJunk("El usuario es hombre."))
        #expect(!MemoryContextComposer.isJunk("El usuario es ingeniero"))
        #expect(!MemoryContextComposer.isJunk("Al usuario no le gusta la remolacha"))
    }

    @Test("Unrelated chatter gets no profile facts; a job question with no job fact gets none")
    func unrelatedGetsNothing() {
        #expect(compose("cuéntame un chiste", ranked: [], profile: userDB).isEmpty)
        #expect(compose("¿a qué me dedico?", ranked: [], profile: userDB).isEmpty)
    }

    @Test("Result is capped")
    func capped() {
        let many = (0..<20).map { "Al usuario le gusta la cosa\($0) distinta" }
        #expect(compose("¿qué me gusta?", ranked: many).count <= MemoryContextComposer.maxFacts)
        #expect(compose("qué sabes de mí", ranked: many, profile: many).count <= MemoryContextComposer.maxFacts)
    }

    @Test("Recall questions are detected; small talk and general questions are not")
    func recallDetection() {
        #expect(MemoryContextComposer.isRecallQuestion("¿a qué me dedico?"))
        #expect(MemoryContextComposer.isRecallQuestion("¿dónde vivo?"))
        #expect(MemoryContextComposer.isRecallQuestion("¿cómo me llamo?"))
        #expect(!MemoryContextComposer.isRecallQuestion("hola, ¿cómo estás?"))
        #expect(!MemoryContextComposer.isRecallQuestion("cuéntame un chiste"))
        #expect(!MemoryContextComposer.isRecallQuestion("¿quién eres?"))
    }

    @Test("Second-person rewrite covers known shapes and leaves others untouched")
    func secondPerson() {
        #expect(MemoryContextComposer.secondPerson("El usuario se llama Oscar.") == "Te llamas Oscar.")
        #expect(MemoryContextComposer.secondPerson("Al usuario no le gusta la remolacha") == "No te gusta la remolacha")
        #expect(MemoryContextComposer.secondPerson("Al usuario le gustan los gatos") == "Te gustan los gatos")
        #expect(MemoryContextComposer.secondPerson("El usuario vive en Quito") == "Vives en Quito")
        #expect(MemoryContextComposer.secondPerson("The user lives in Berlin") == "The user lives in Berlin")
    }

    @Test("Store end to end: the real-world DB shape yields remolacha for a dislike query and nothing for small talk")
    func storeEndToEnd() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MCC-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        for text in ["A Oscar le gusta el diseño minimalista.", "Al usuario le gusta el diseño minimalista.",
                     "Al usuario le gusta la colaboración.", "Al usuario le gusta explorar ideas y resolver problemas."] {
            await store.saveObservation(content: text)
        }
        await store.saveFact(MemoryFact(type: .profile, topicKey: "user/name", content: "El usuario se llama Oscar."))
        await store.saveFact(MemoryFact(type: .profile, topicKey: "user/job", content: "El usuario es un usuario humano"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacha",
                                        content: "Al usuario no le gusta la remolacha"))

        let dislike = await store.retrieveRelevantMemories(for: "¿qué comida no me gusta?")
        #expect(dislike == "MEMORIAS RECUPERADAS:\n- Al usuario no le gusta la remolacha")
        let name = await store.retrieveRelevantMemories(for: "¿cómo me llamo?")
        #expect(name == "MEMORIAS RECUPERADAS:\n- El usuario se llama Oscar.")
        #expect(await store.retrieveRelevantMemories(for: "cuéntame un chiste").isEmpty)
        #expect(await store.retrieveRelevantMemories(for: "hola, ¿cómo estás?").isEmpty)
        #expect(await store.retrieveRelevantMemories(for: "¿a qué me dedico?").isEmpty)
    }

    @Test("Intent tolerates a missing opening question mark and accents")
    func intentWithoutPunctuation() {
        for prompt in ["que comida no me gusta?", "que alimento no me gusta", "QUÉ COMIDA NO ME GUSTA"] {
            #expect(compose(prompt, ranked: userDB) == ["Al usuario no le gusta la remolacha"], "\(prompt)")
            #expect(MemoryContextComposer.isDirectFactQuestion(prompt))
        }
    }

    @Test("Echo check: reply must mention the payload of a stored fact")
    func echoCheck() {
        let facts = ["Al usuario no le gusta la remolacha"]
        #expect(MemoryContextComposer.reply("La remolacha. [EMOTION:idle]", echoesAnyOf: facts))
        #expect(MemoryContextComposer.reply("No te gustan las remolachas", echoesAnyOf: facts))
        #expect(!MemoryContextComposer.reply("No hay datos sobre tus gustos alimenticios, Oscar.", echoesAnyOf: facts))
        #expect(MemoryContextComposer.reply("lo que sea", echoesAnyOf: ["Al usuario le gusta"])) // nothing checkable
    }

    @Test("Yes/no preference question: the item's preference first, whatever its polarity")
    func yesNoPreference() {
        for prompt in ["me gusta la remolacha?", "¿me gusta la remolacha?", "do I like remolacha?"] {
            #expect(MemoryContextComposer.isYesNoPreferenceQuestion(prompt), "\(prompt)")
            #expect(compose(prompt, ranked: userDB) == ["Al usuario no le gusta la remolacha"], "\(prompt)")
        }
        // Open questions are not yes/no; an unknown item yields no facts.
        #expect(!MemoryContextComposer.isYesNoPreferenceQuestion("¿qué comida no me gusta?"))
        #expect(!MemoryContextComposer.isYesNoPreferenceQuestion("me gusta la remolacha"))
        #expect(compose("¿me gusta el cilantro?", ranked: userDB).isEmpty)
    }

    @Test("Polarity guard: a yes to a stored dislike (or a no to a like) is rejected")
    func polarityGuard() {
        let dislike = "Al usuario no le gusta la remolacha"
        let like = "Al usuario le gusta la remolacha"
        #expect(MemoryContextComposer.reply("No, no te gusta la remolacha.", agreesWithPolarityOf: dislike))
        #expect(MemoryContextComposer.reply("No te gusta la remolacha. [EMOTION:idle]", agreesWithPolarityOf: dislike))
        #expect(!MemoryContextComposer.reply("Sí, te gusta la remolacha.", agreesWithPolarityOf: dislike))
        #expect(!MemoryContextComposer.reply("Te gusta la remolacha, ¿verdad?", agreesWithPolarityOf: dislike))
        #expect(!MemoryContextComposer.reply("No hay datos.", agreesWithPolarityOf: like))
        #expect(!MemoryContextComposer.reply("No hay datos sobre tus gustos alimenticios.", agreesWithPolarityOf: dislike))
        #expect(MemoryContextComposer.reply("Sí, te gusta la remolacha.", agreesWithPolarityOf: like))
        #expect(!MemoryContextComposer.reply("No, no te gusta.", agreesWithPolarityOf: like))
    }

    @Test("Project and decision questions retrieve stored projects/decisions first")
    func projectDecisionRetrieval() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MCC-pd-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        for text in ["Al usuario le gusta la colaboración.", "Al usuario le gusta el diseño minimalista."] { await store.saveObservation(content: text) }
        await store.saveFact(MemoryFact(type: .profile, topicKey: "user/name", content: "El usuario se llama Oscar"))
        await store.saveFact(MemoryFact(type: .project, topicKey: "project/app-de-recetas", content: "El usuario está construyendo una app de recetas con SwiftUI"))
        await store.saveFact(MemoryFact(type: .decision, topicKey: "decision/backend", content: "El usuario decidió usar Postgres para su backend"))
        await store.saveFact(MemoryFact(type: .decision, topicKey: "decision/cli", content: "El usuario decidió usar Rust para el CLI"))

        for q in ["¿en qué proyecto estoy trabajando?", "¿qué estoy construyendo?", "what am I building?"] {
            let r = await store.retrieveRelevantMemories(for: q)
            #expect(r == "MEMORIAS RECUPERADAS:\n- El usuario está construyendo una app de recetas con SwiftUI", "\(q) -> \(r)")
        }
        let backend = await store.retrieveRelevantMemories(for: "¿qué decidí sobre el backend?")
        #expect(backend.hasPrefix("MEMORIAS RECUPERADAS:\n- El usuario decidió usar Postgres para su backend"), "\(backend)")
        let english = await store.retrieveRelevantMemories(for: "what did I decide about the backend?")
        #expect(english.contains("Postgres"), "\(english)")
        #expect(!(await store.retrieveRelevantMemories(for: "cuéntame un chiste")).contains("recetas"))
        #expect(MemoryContextComposer.isDirectFactQuestion("¿en qué proyecto estoy trabajando?"))
        #expect(MemoryContextComposer.isDirectFactQuestion("¿qué decidí sobre el backend?"))
    }

    @Test("Second-person rewrite for projects and decisions")
    func projectSecondPerson() {
        #expect(MemoryContextComposer.secondPerson("El usuario está construyendo una app de recetas con SwiftUI") == "Estás construyendo una app de recetas con SwiftUI")
        #expect(MemoryContextComposer.secondPerson("El usuario decidió usar Postgres para su backend") == "Decidiste usar Postgres para tu backend")
        #expect(MemoryContextComposer.secondPerson("El proyecto del usuario se llama Atlas") == "Tu proyecto se llama Atlas")
        #expect(MemoryContextComposer.secondPerson("The user is building a recipe app") == "You are building a recipe app")
    }
}
