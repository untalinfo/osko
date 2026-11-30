//
//  RuleBasedFactExtractorTests.swift
//  OSKOTests
//
//  The deterministic extractor carries every explicit, high-precision statement, so it is tested with large
//  positive AND negative tables. None of these phrases appear in the LLM few-shots (no fake passes by copying).
//

import Foundation
import Testing
@testable import OSKO

@Suite("RuleBasedFactExtractor")
struct RuleBasedFactExtractorTests {
    private func extract(_ text: String) -> [String] {
        RuleBasedFactExtractor.extract(from: text).map { "\($0.topicKey) | \($0.content)" }
    }

    // MARK: Positives

    private let positives: [(text: String, expected: [String])] = [
        // Spanish likes / dislikes
        ("no me gustaba la remolacha", ["user/preference/remolacha | Al usuario no le gusta la remolacha"]),
        ("No me gusta la remolacha.", ["user/preference/remolacha | Al usuario no le gusta la remolacha"]),
        ("no me gustan la remolacha ni el brócoli", [
            "user/preference/remolacha | Al usuario no le gusta la remolacha",
            "user/preference/brocoli | Al usuario no le gusta el brócoli",
        ]),
        ("Odio el cilantro", ["user/preference/cilantro | Al usuario no le gusta el cilantro"]),
        ("odio el cilantro, pero me encanta el perejil", [
            "user/preference/cilantro | Al usuario no le gusta el cilantro",
            "user/preference/perejil | Al usuario le encanta el perejil",
        ]),
        ("me encanta el café", ["user/preference/cafe | Al usuario le encanta el café"]),
        ("Me gusta mucho el té verde", ["user/preference/te-verde | Al usuario le gusta el té verde"]),
        ("me gustan los gatos", ["user/preference/gatos | Al usuario le gustan los gatos"]),
        ("ahora sí me gusta la remolacha", ["user/preference/remolacha | Al usuario le gusta la remolacha"]),
        ("ahora si me gusta la remolacha", ["user/preference/remolacha | Al usuario le gusta la remolacha"]),
        ("ya no me gusta el reggaetón", ["user/preference/reggaeton | Al usuario no le gusta el reggaetón"]),
        ("no soporto el ruido de la ciudad", ["user/preference/ruido-de-ciudad | Al usuario no le gusta el ruido de la ciudad"]),
        ("detesto madrugar", ["user/preference/madrugar | Al usuario no le gusta madrugar"]),
        ("Adoro el chocolate amargo", ["user/preference/chocolate-amargo | Al usuario le encanta el chocolate amargo"]),
        ("me da asco el hígado", ["user/preference/higado | Al usuario no le gusta el hígado"]),
        ("a mí no me gusta el picante", ["user/preference/picante | Al usuario no le gusta el picante"]),
        ("no me gusta nada el yogur", ["user/preference/yogur | Al usuario no le gusta el yogur"]),
        ("me gusta el pan y la mantequilla porque son ricos", [
            "user/preference/pan | Al usuario le gusta el pan",
            "user/preference/mantequilla | Al usuario le gusta la mantequilla",
        ]),
        ("me desagrada el mal olor del metro", ["user/preference/mal-olor-del | Al usuario no le gusta el mal olor del metro"]),
        ("no como carne", ["user/preference/carne | El usuario no come carne"]),
        ("soy alérgico a los mariscos", ["user/allergy/mariscos | El usuario es alérgico a los mariscos"]),
        ("Soy alérgica al maní", ["user/allergy/mani | El usuario es alérgico al maní"]),
        ("prefiero el té al café", ["user/preference/te | El usuario prefiere el té antes que el café"]),
        ("prefiero el mate antes que el café", ["user/preference/mate | El usuario prefiere el mate antes que el café"]),
        ("prefiero la montaña", ["user/preference/montana | El usuario prefiere la montaña"]),
        ("mi comida favorita es la lasaña", ["user/preference/favorite-comida | La comida favorita del usuario es la lasaña"]),
        ("mi color favorito es el verde", ["user/preference/favorite-color | El color favorito del usuario es el verde"]),
        // Spanish identity / location / work
        ("me llamo Bruno", ["user/name | El usuario se llama Bruno"]),
        ("Mi nombre es Camila", ["user/name | El usuario se llama Camila"]),
        ("Hola, soy Esteban", ["user/name | El usuario se llama Esteban"]),
        ("vivo en Cartagena", ["user/location | El usuario vive en Cartagena"]),
        ("vivo en bogota", ["user/location | El usuario vive en Bogota"]),
        ("me mudé a Valparaíso el año pasado", ["user/location | El usuario vive en Valparaíso"]),
        ("vivo en Ciudad de México desde hace dos años", ["user/location | El usuario vive en Ciudad de México"]),
        ("trabajo en Mercado Libre", ["user/job | El usuario trabaja en Mercado Libre"]),
        ("trabajo como diseñadora gráfica", ["user/job | El usuario trabaja como diseñadora gráfica"]),
        ("estudio arquitectura", ["user/studies | El usuario estudia arquitectura"]),
        // Spanish people
        ("mi esposa se llama Lucía", ["person/esposa-lucia | La esposa del usuario se llama Lucía"]),
        ("mi perro se llama Toby", ["person/perro-toby | El perro del usuario se llama Toby"]),
        ("mi mejor amigo se llama Andrés", ["person/mejor-amigo-andres | El mejor amigo del usuario se llama Andrés"]),
        ("tengo una gata llamada Nube", ["person/gata-nube | La gata del usuario se llama Nube"]),
        ("el nombre de mi hijo es Mateo", ["person/hijo-mateo | El hijo del usuario se llama Mateo"]),
        // English
        ("I don't like mushrooms", ["user/preference/mushrooms | The user dislikes mushrooms"]),
        ("I do not really like olives", ["user/preference/olives | The user dislikes olives"]),
        ("I can't stand loud chewing", ["user/preference/loud-chewing | The user dislikes loud chewing"]),
        ("I hate cold weather", ["user/preference/cold-weather | The user hates cold weather"]),
        ("I love hiking", ["user/preference/hiking | The user loves hiking"]),
        ("I really like spicy food", ["user/preference/spicy-food | The user likes spicy food"]),
        ("I'm allergic to peanuts", ["user/allergy/peanuts | The user is allergic to peanuts"]),
        ("I prefer tea over coffee", ["user/preference/tea | The user prefers tea over coffee"]),
        ("my favorite color is green", ["user/preference/favorite-color | The user's favorite color is green"]),
        ("my favourite food is sushi", ["user/preference/favorite-food | The user's favorite food is sushi"]),
        ("my name is Tomás", ["user/name | The user's name is Tomás"]),
        ("I live in Austin", ["user/location | The user lives in Austin"]),
        ("I moved to Toronto last year", ["user/location | The user lives in Toronto"]),
        ("I work at Spotify", ["user/job | The user works at Spotify"]),
        ("I work as a nurse", ["user/job | The user works as a nurse"]),
        ("I study biology", ["user/studies | The user studies biology"]),
        ("my wife is called Clara", ["person/wife-clara | The user's wife is called Clara"]),
        ("my dog's name is Max", ["person/dog-max | The user's dog is called Max"]),
        ("I have a cat named Luna", ["person/cat-luna | The user's cat is called Luna"]),
        // Multi-fact
        ("vivo en Lima y trabajo en Google", [
            "user/location | El usuario vive en Lima",
            "user/job | El usuario trabaja en Google",
        ]),
        ("Soy Marta, vivo en Lima y estoy aprendiendo piano", [
            "user/name | El usuario se llama Marta",
            "user/location | El usuario vive en Lima",
        ]),
        ("Me llamo Iván, vivo en Salta y no me gusta el cilantro", [
            "user/name | El usuario se llama Iván",
            "user/location | El usuario vive en Salta",
            "user/preference/cilantro | Al usuario no le gusta el cilantro",
        ]),
    ]

    @Test("Explicit statements are extracted with canonical keys and third-person content")
    func positiveTable() {
        for (text, expected) in positives {
            #expect(extract(text) == expected, "text: \(text)\n got: \(extract(text))")
        }
    }

    @Test("Accent and case insensitive")
    func accentAndCase() {
        #expect(extract("NO ME GUSTA LA REMOLACHA").first == "user/preference/remolacha | Al usuario no le gusta la remolacha")
        #expect(extract("odio el brocoli").first == "user/preference/brocoli | Al usuario no le gusta el brocoli")
        #expect(extract("Vivo EN Cali").first == "user/location | El usuario vive en Cali")
    }

    // MARK: Negatives (precision)

    private let negatives = [
        // questions
        "¿te gusta la pizza?", "¿Te gusta el café? A mi no", "do you like pizza?", "¿cómo me llamo?", "¿vivo en Lima?",
        "¿quién eres?", "who are you?", "¿dónde vivo?", "do I like olives?",
        // hedges / hypotheticals
        "no sé si me gusta el sushi", "si me gusta lo compro", "tal vez me guste el té", "imagina que odio el chocolate",
        "maybe I like jazz", "I wonder if I like olives", "what if I hate cats", "por ejemplo, me gusta el rock",
        // other people / reported speech
        "a mi hermano no le gusta el pescado", "mi mamá dice que no me gusta el café", "mi hermano odia el café",
        "my sister hates broccoli", "a mi esposa le encanta el mar", "mi esposa es muy simpática", "mi perro es grande",
        "mi jefe es estricto", "my dog is huge", "mi amigo se mudó a Madrid",
        // about the assistant / the conversation
        "me gusta tu voz", "me gusta hablar contigo", "me gusta que me hables así", "no me gusta lo que dices",
        "me gusta cómo respondes", "I like how you talk", "I love you", "I love it", "I hate that", "me gusta eso",
        "no me gusta esto", "Eres OSKO y te gusta el café", "OSKO vive en la nube", "tú trabajas en una nube",
        // wishes / episodic / noise
        "me encantaría viajar a Japón", "me gustó la película", "I would like a coffee", "quiero un café",
        "Soy muy feliz", "soy ingeniero", "soy yo", "Soy Colombiano", "I'm hungry", "estoy cansado",
        "hola", "gracias", "qué hora es", "ok", "no me gusta nada", "me llama la atención el arte", "me llamó mi mamá",
        // negated / past / noise for identity-location-work
        "no vivo en Madrid", "I don't live in Paris", "ya no vivo en Cali", "vivía en Quilmes", "no me llamo Juan",
        "vivo en una casa grande", "vivo en mi cabeza", "vivo en paz", "trabajo en mi tesis", "trabajo en casa",
        "trabajo en equipo", "trabajo mucho", "mi trabajo en Google es difícil", "estudio para el examen",
        "el estudio de mercado salió bien", "I work on my thesis", "I work at home", "I live in my head",
        "prefiero que me hables más lento", "prefiero no hablar de eso", "prefiero ir mañana",
        // childhood past (changed since)
        "de niño no me gustaba el hígado", "when I was a kid I didn't like beans", "antes me gustaba el reggaetón",
    ]

    @Test("Questions, hedges, other people, the assistant and noise never produce a user fact")
    func negativeTable() {
        for text in negatives {
            #expect(extract(text).isEmpty, "should extract nothing: \(text)\n got: \(extract(text))")
        }
    }

    @Test("<private> spans are never read")
    func privateSpans() {
        #expect(extract("<private>odio el cilantro</private>").isEmpty)
        #expect(extract("odio el cilantro <private>vivo en Cali</private>").count == 1)
    }

    @Test("Item cap and clause cut: no runaway objects")
    func capsAndCuts() {
        let many = extract("me gustan los gatos, los perros, los loros, los patos, los cerdos y las vacas")
        #expect(many.count == 4)
        #expect(extract("me gusta el café pero odio madrugar").count == 2)
        #expect(extract("me gusta el café y quiero ir a casa") == ["user/preference/cafe | Al usuario le gusta el café"])
        #expect(extract("no me gusta un lugar donde la gente fuma mucho y hace ruido todo el día y la noche").isEmpty)
    }

    @Test("Last statement wins when the same key repeats in one message")
    func repeatedKeyLastWins() {
        #expect(extract("no me gusta la remolacha. Bueno, sí me gusta la remolacha") == ["user/preference/remolacha | Al usuario le gusta la remolacha"])
    }

    // MARK: Flip (both directions) through the real store

    private func makeStore() -> (SQLiteMemoryStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuleExtractorTests-\(UUID().uuidString)", isDirectory: true)
        return (SQLiteMemoryStore(directory: directory), directory)
    }

    @Test("A changed mind replaces the old preference in BOTH directions (same topic_key)")
    func flipBothDirections() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for fact in RuleBasedFactExtractor.extract(from: "no me gusta la remolacha") { await store.saveFact(fact) }
        var records = await store.records()
        #expect(records.map(\.content) == ["Al usuario no le gusta la remolacha"])

        for fact in RuleBasedFactExtractor.extract(from: "ahora sí me gusta la remolacha") { await store.saveFact(fact) }
        records = await store.records()
        #expect(records.count == 1)
        #expect(records[0].content == "Al usuario le gusta la remolacha")
        #expect(records[0].revisionCount == 2)
        #expect(await store.history(id: records[0].id).map(\.content) == ["Al usuario no le gusta la remolacha"])

        for fact in RuleBasedFactExtractor.extract(from: "la verdad ya no me gusta la remolacha") { await store.saveFact(fact) }
        records = await store.records()
        #expect(records.count == 1)
        #expect(records[0].content == "Al usuario no le gusta la remolacha")
        #expect(records[0].revisionCount == 3)
    }

    @Test("Legacy user/dislike and user/like rows are retired when the same slug is saved under the new family")
    func legacyFamiliesRetired() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/dislike/remolacha", content: "Al usuario no le gusta la remolacha"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/like/brocoli", content: "Al usuario le gusta el brócoli"))
        for fact in RuleBasedFactExtractor.extract(from: "me gusta la remolacha y no me gusta el brócoli") { await store.saveFact(fact) }
        let live = await store.records()
        #expect(Set(live.compactMap(\.topicKey)) == ["user/preference/remolacha", "user/preference/brocoli"])
        #expect(live.first { $0.topicKey == "user/preference/remolacha" }?.content == "Al usuario le gusta la remolacha")
    }

    @Test("The LLM key families user/dislike|like canonicalize into user/preference")
    func llmKeysCanonicalize() {
        let facts = MemoryFactParser.validate([
            RawMemoryFact(type: "preference", topicKey: "user/dislike/Remolacha", content: "Al usuario no le gusta la remolacha"),
        ])
        #expect(facts.first?.topicKey == "user/preference/remolacha")
    }

    // MARK: Merge (rule wins)

    @Test("Merge drops LLM facts that duplicate or contradict rule facts, keeps unrelated ones")
    func mergeRuleWins() {
        let rules = RuleBasedFactExtractor.extractDetailed(from: "no me gusta la remolacha y vivo en Lima")
        let llm = [
            MemoryFact(type: .preference, topicKey: "user/preference/remolacha", content: "Al usuario le gusta la remolacha"),
            MemoryFact(type: .preference, topicKey: "user/preference/beets", content: "Al usuario le gusta la remolacha cocida"),
            MemoryFact(type: .profile, topicKey: "user/location", content: "El usuario vive en Cusco"),
            MemoryFact(type: .project, topicKey: "project/lima-trip", content: "El usuario planea un viaje desde Lima"),
            MemoryFact(type: .project, topicKey: "project/app-notas", content: "El usuario está armando una app de notas"),
        ]
        let kept = RuleBasedFactExtractor.merge(ruleFacts: rules, llmFacts: llm)
        #expect(kept.map(\.topicKey) == ["project/app-notas"])
        #expect(RuleBasedFactExtractor.merge(ruleFacts: [], llmFacts: llm) == llm)
    }

    @Test("Merge: a vague LLM person fact is dropped in favor of the rule relation fact")
    func mergePersonFacts() {
        let rules = RuleBasedFactExtractor.extractDetailed(from: "mi esposa se llama Lucía")
        let llm = [MemoryFact(type: .person, topicKey: "person/lucia", content: "La persona se llama Lucía")]
        #expect(RuleBasedFactExtractor.merge(ruleFacts: rules, llmFacts: llm).isEmpty)
    }

    @Test("containsRelationWord recognizes ES and EN relations")
    func relationWords() {
        #expect(RuleBasedFactExtractor.containsRelationWord("mi hermana se llama Ana"))
        #expect(RuleBasedFactExtractor.containsRelationWord("my dog is cute"))
        #expect(!RuleBasedFactExtractor.containsRelationWord("vivo en Lima"))
    }
}
