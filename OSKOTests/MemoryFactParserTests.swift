//
//  MemoryFactParserTests.swift
//  OSKOTests
//
//  Pure tests for lenient parsing, hard validation, topic_key canonicalization and the extraction pre-filter.
//

import Foundation
import Testing
@testable import OSKO

@Suite("MemoryFactParser")
struct MemoryFactParserTests {
    private let marta = #"{"facts":[{"type":"profile","topic_key":"user/name","content":"El usuario se llama Marta"},{"type":"profile","topic_key":"user/location","content":"El usuario vive en Lima"},{"type":"project","topic_key":"project/piano","content":"El usuario está aprendiendo piano"}]}"#

    private func raw(_ type: String, _ key: String?, _ content: String) -> RawMemoryFact {
        RawMemoryFact(type: type, topicKey: key, content: content)
    }

    // MARK: Parsing

    @Test("Valid JSON parses to every fact")
    func validJSON() {
        guard case .facts(let facts) = MemoryFactParser.parse(marta) else { Issue.record("invalid"); return }
        #expect(facts.count == 3)
        #expect(facts[0] == raw("profile", "user/name", "El usuario se llama Marta"))
        #expect(MemoryFactParser.extract(from: marta)?.map(\.topicKey) == ["user/name", "user/location", "project/piano"])
    }

    @Test("Markdown fences and surrounding prose are tolerated")
    func fencedJSON() {
        let wrapped = "Claro, aquí está:\n```json\n\(marta)\n```\nEspero que sirva."
        #expect(MemoryFactParser.extract(from: wrapped)?.count == 3)
        #expect(MemoryFactParser.extract(from: "```\n\(marta)\n```")?.count == 3)
    }

    @Test("Empty facts is a valid, empty result (not a parse failure)")
    func emptyFacts() {
        #expect(MemoryFactParser.parse(#"{"facts":[]}"#) == .facts([]))
        #expect(MemoryFactParser.extract(from: #"  {"facts": [ ]}  "#) == [])
    }

    @Test("A missing closing quote on the last value is repaired")
    func missingQuoteRepair() {
        let broken = #"{"facts":[{"type":"profile","topic_key":"user/name","content":"El usuario se llama Marta}]}"#
        let facts = MemoryFactParser.extract(from: broken)
        #expect(facts?.count == 1)
        #expect(facts?.first?.content == "El usuario se llama Marta")
    }

    @Test("Trailing commas and missing closers are repaired")
    func trailingCommaAndTruncation() {
        let trailing = #"{"facts":[{"type":"profile","topic_key":"user/name","content":"El usuario se llama Marta"},]}"#
        #expect(MemoryFactParser.extract(from: trailing)?.count == 1)
        let noClosers = #"{"facts":[{"type":"profile","topic_key":"user/name","content":"El usuario se llama Marta"}"#
        #expect(MemoryFactParser.extract(from: noClosers)?.count == 1)
    }

    @Test("Output truncated mid-fact keeps the complete facts before it")
    func truncatedMidFact() {
        let cut = #"{"facts":[{"type":"profile","topic_key":"user/name","content":"El usuario se llama Marta"},{"type":"profile","topic_key":"user/loc"#
        let facts = MemoryFactParser.extract(from: cut)
        #expect(facts?.map(\.topicKey) == ["user/name"])
    }

    @Test("Garbage is invalid (the caller retries once)")
    func garbageIsInvalid() {
        for garbage in ["", "NO", "No hay datos personales.", "{ not json at all", "facts: none", "[1,2,3]", #"{"foo":1}"#] {
            #expect(MemoryFactParser.parse(garbage) == .invalid, "input: \(garbage)")
            #expect(MemoryFactParser.extract(from: garbage) == nil)
        }
    }

    // MARK: Validation

    @Test("Hard drops: assistant keys, absence facts, OSKO facts, too short, dangling, half facts")
    func validatorDrops() {
        let dropped: [RawMemoryFact] = [
            raw("profile", "assistant/name", "El nombre es Marta y vive aquí"),
            raw("profile", "osko/role", "Es una entidad digital curiosa"),
            raw("profile", "user/name", "El usuario no ha dicho su nombre"),
            raw("profile", "user/name", "The user has not shared their name"),
            raw("profile", "user/name", "OSKO no sabe cómo se llama el usuario"),
            raw("profile", "user/name", "El asistente se llama OSKO"),
            raw("profile", "user/name", "The assistant is called OSKO"),
            raw("profile", "user/name", "Se desconoce el nombre del usuario"),
            raw("profile", "user/name", "El nombre del usuario es unknown"),
            raw("profile", "user/name", "OSKO says hello"),
            raw("profile", "user/x", "Le gusta"),
            raw("profile", "user/name", "El usuario se llama"),
            raw("profile", "user/location", "El usuario vive en"),
            raw("preference", "user/like/x", "Al usuario le gusta"),
            raw("profile", "user/job", "El usuario trabaja con la"),
            raw("profile", "user/job", "The user works at"),
            raw("profile", "user/job", "Programador"),
            raw("profile", "user/job", "   "),
            raw("nonsense", "somewhere/else", "El usuario vive en Lima"),
            raw("", nil, "El usuario vive en Lima"),
        ]
        for fact in dropped {
            #expect(MemoryFactParser.validate([fact]).isEmpty, "should drop: \(fact.content) [\(fact.topicKey ?? "-")]")
        }
        // Absence-only phrasing is rejected, but "no ha" in a real fact is not.
        #expect(MemoryFactParser.validate([raw("event", "event/cena", "El usuario no ha cenado todavía hoy")]).count == 1)
    }

    @Test("Dislike and negative-preference facts survive every filter")
    func dislikesSurvive() {
        let contents = [
            "Al usuario no le gusta la remolacha", "Al usuario no le gustaba la remolacha", "El usuario odia el reggaetón",
            "El usuario no come carne", "The user does not like beets", "The user hates cilantro",
        ]
        for content in contents {
            #expect(!MemoryTextRules.isPollutedObservation(content), "polluted: \(content)")
            #expect(MemoryFactParser.validate([raw("preference", "user/dislike/x", content)]).count == 1, Comment(rawValue: content))
        }
        #expect(MemoryTextRules.isPollutedObservation("El usuario no ha compartido su nombre"))
        #expect(MemoryTextRules.isPollutedObservation("The user has not shared their name"))
        #expect(MemoryTextRules.isPollutedObservation("El usuario no ha dicho su nombre"))
    }

    @Test("At most 4 facts per exchange; duplicate keys and sentences are collapsed")
    func capAndDedup() {
        let many = (1...6).map { raw("profile", "user/fact\($0)", "El usuario tiene la afición número \($0) de la lista") }
        #expect(MemoryFactParser.validate(many).count == 4)
        #expect(MemoryFactParser.validate(many).map(\.topicKey) == ["user/fact1", "user/fact2", "user/fact3", "user/fact4"])

        let duplicates = [
            raw("profile", "user/location", "El usuario vive en Lima"),
            raw("profile", "user/location", "El usuario vive en Cali"),
            raw("profile", "user/city", "el usuario vive en lima."),
        ]
        #expect(MemoryFactParser.validate(duplicates).map(\.content) == ["El usuario vive en Lima"])
    }

    @Test("topic_key canonicalization: lowercase, ascii, slashes, charset, max 3 levels, derived when missing")
    func canonicalKeys() {
        func key(_ raw: String?, _ type: MemoryFactType = .profile, _ content: String = "El usuario vive en Medellín") -> String {
            MemoryFactParser.canonicalTopicKey(raw, type: type, content: content)
        }
        #expect(key("User/Ubicación Actual") == "user/ubicacion-actual")
        #expect(key("  /User//Name/ ") == "user/name")
        #expect(key("user/dislike/Remolacha!!") == "user/preference/remolacha") // likes and dislikes share one key family
        #expect(key("user/like/Café") == "user/preference/cafe")
        #expect(key("user/preference/food/tomate") == "user/preference/tomate")
        #expect(key("name") == "user/name")
        #expect(key("piano", .project) == "project/piano")
        #expect(key("piano", .preference) == "user/preference/piano")
        #expect(key(nil) == "user/vive-medellin")
        #expect(key("", .project, "Una app de notas en Swift") == "project/app-notas-swift")
        #expect(key("a b/c$d") == "a-b/c-d" || key("a b/c$d").hasPrefix("a-b/"))
        #expect(key("🙂") == "user/vive-medellin")
        for sample in ["User/Ubicación Actual", "x/y/z/w", "ÑOÑO/ñandú"] {
            #expect(key(sample).range(of: "^[a-z0-9_-]+(/[a-z0-9_-]+){0,2}$", options: .regularExpression) != nil, Comment(rawValue: sample))
        }
    }

    @Test("Type is enum-validated; unknown types are only recovered from an unambiguous topic_key")
    func typeValidation() {
        #expect(MemoryFactParser.resolveType("Preference", topicKey: nil) == .preference)
        #expect(MemoryFactParser.resolveType("dislike", topicKey: "user/dislike/x") == .preference)
        #expect(MemoryFactParser.resolveType("", topicKey: "project/piano") == .project)
        #expect(MemoryFactParser.resolveType("thing", topicKey: "user/name") == .profile)
        #expect(MemoryFactParser.resolveType("thing", topicKey: "misc/other") == nil)
        #expect(MemoryFactParser.resolveType("thing", topicKey: nil) == nil)
    }

    @Test("The few-shot extraction examples round-trip through parser and validator")
    func fewShotsRoundTrip() {
        let shots = AIModelManager.extractionFewShots
        #expect(shots.count == 6)
        for shot in shots { #expect(MemoryFactParser.extract(from: shot.assistant) != nil) }
        #expect(MemoryFactParser.extract(from: shots[0].assistant)?.map(\.topicKey) == ["user/name", "user/location", "project/tienda-ceramica"])
        #expect(MemoryFactParser.extract(from: shots[1].assistant) == [])
        let dislike = MemoryFactParser.extract(from: shots[2].assistant)
        #expect(dislike?.map(\.topicKey) == ["user/preference/pepino"])
        #expect(shots[2].user.contains("no me gustaba el pepino"))
        let person = MemoryFactParser.extract(from: shots[3].assistant)
        #expect(person?.first?.type == .person)
        #expect(person?.first?.content == "La hermana del usuario se llama Ana")
        #expect(MemoryFactParser.extract(from: shots[4].assistant)?.map(\.topicKey) == ["user/job", "user/preference/cycling"])
        #expect(shots[4].user.contains("I work at"))
        #expect(MemoryFactParser.extract(from: shots[5].assistant) == [])
        #expect(shots[5].user.contains("¿"))
    }

    // MARK: Validator drops added after the live run

    @Test("Tautologies, topic restatements and vague relations are dropped, with reasons")
    func newDrops() {
        let tautologies = ["El perro es un perro", "The dog is a dog", "La casa es la casa"]
        for content in tautologies {
            #expect(MemoryFactParser.validate([raw("profile", "user/pet", content)]).isEmpty, Comment(rawValue: content))
        }
        let topicOnly: [(String, String)] = [
            ("project/location", "project/location"), ("project/location", "Project location"),
            ("project/location", "El proyecto de ubicación"), ("user/name", "El nombre del usuario"),
        ]
        for (key, content) in topicOnly {
            #expect(MemoryFactParser.validate([raw("project", key, content)]).isEmpty, Comment(rawValue: content))
        }
        #expect(MemoryFactParser.validate([raw("profile", "user/location", "El usuario vive en Lima")]).count == 1)
        #expect(MemoryFactParser.validate([raw("profile", "user/name", "El usuario se llama Marta")]).count == 1)

        let vague = raw("person", "person/ana", "La persona se llama Ana")
        #expect(MemoryFactParser.validate([vague], userText: "mi hermana se llama Ana").isEmpty)
        #expect(MemoryFactParser.validate([vague], userText: "conocí a alguien llamada Ana").isEmpty) // not about the user
        #expect(MemoryFactParser.validate([vague]).count == 1)

        let detailed = MemoryFactParser.validateDetailed([
            raw("profile", "user/pet", "El perro es un perro"),
            vague,
            raw("profile", "user/job", "El usuario no ha dicho su trabajo"),
        ], userText: "mi hermana se llama Ana")
        #expect(detailed.accepted.isEmpty)
        #expect(detailed.dropped.map(\.reason) == [.tautology, .vagueRelation, .rejectedContent])
    }

    @Test("Facts the model invented or garbled are dropped using the user's message (live-run junk)")
    func groundingGates() {
        func reasons(_ type: String, _ key: String, _ content: String, user: String) -> [MemoryFactParser.DropReason] {
            MemoryFactParser.validateDetailed([raw(type, key, content)], userText: user).dropped.map(\.reason)
        }
        func kept(_ type: String, _ key: String, _ content: String, user: String) -> Bool {
            MemoryFactParser.validateDetailed([raw(type, key, content)], userText: user).accepted.count == 1
        }
        // vague filler and generic keys
        #expect(reasons("preference", "user/preference/thing", "Al usuario le gusta algo en particular", user: "odio los lunes") == [.vague])
        #expect(reasons("preference", "user/preference/other-thing", "Al usuario le gusta el mango", user: "me gusta el mango") == [.genericKey])
        #expect(reasons("preference", "user/preference/sushi", "Al usuario no parece que le guste el sushi", user: "me gusta el sushi") == [.vague])
        // hedged / hypothetical messages
        #expect(reasons("decision", "decision/piano", "El usuario debe aprender a tocar el piano", user: "I wonder if I should learn piano") == [.hedgedMessage])
        #expect(reasons("preference", "user/preference/tofu", "Al usuario no le gusta el tofu", user: "no sé si me gusta el tofu") == [.hedgedMessage])
        // wrong language
        #expect(reasons("preference", "user/preference/jazz", "Al usuario no le gusta la música jazz", user: "I really dislike jazz music") == [.languageMismatch])
        #expect(kept("preference", "user/preference/jazz", "The user dislikes jazz music", user: "I really dislike jazz music"))
        // task/event/decision/project need a first-person marker
        #expect(reasons("task", "task/chiste", "El usuario quiere escuchar un chiste corto", user: "cuéntame un chiste corto") == [.noFirstPerson])
        #expect(reasons("project", "project/actor", "En Swift, un actor se refiere a una clase concurrente", user: "explícame qué es un actor en Swift") == [.noFirstPerson])
        #expect(kept("project", "project/recetas", "El usuario está construyendo una app de recetas", user: "estoy construyendo una app de recetas"))
        // no word in common with what the user said
        #expect(reasons("profile", "user/job", "El usuario es un amante del fuego", user: "me encanta el ramen picante") == [.ungrounded])
        #expect(reasons("profile", "user/location", "El usuario está en una situación peligrosa", user: "me llamo Federico") == [.ungrounded])
        // embellishment: less than half of the content comes from the user's words
        #expect(reasons("event", "event/comportamiento-gato", "El gato del usuario está comportándose bien hoy", user: "mi nueva vecina se llama Pelusa") == [.ungrounded])
        #expect(reasons("event", "event/gato", "El gato del usuario está comportándose bien hoy", user: "mi gato se llama Pelusa") == [.ungrounded])
        // content that is not about the user at all
        #expect(reasons("profile", "user/estrella", "El sol es una estrella", user: "resume este texto: el sol es una estrella") == [.notAboutUser])
        // legit facts survive every gate
        #expect(kept("preference", "user/preference/remolacha", "Al usuario no le gusta la remolacha", user: "no me gustaba la remolacha"))
        #expect(kept("person", "person/hermana-ana", "La hermana del usuario se llama Ana", user: "mi hermana se llama Ana"))
        #expect(kept("profile", "user/location", "El usuario vive en Lima", user: "Vivo en Lima desde hace años"))
        #expect(kept("profile", "user/name", "El usuario se llama Marta", user: "Soy Marta"))
        // without the user message the contextual gates are skipped (unit use of the bare validator)
        #expect(MemoryFactParser.validate([raw("profile", "user/job", "El usuario es un amante del fuego")]).count == 1)
    }

    // MARK: Pre-filter

    @Test("Pre-filter lets real statements through (including negations and short first-person facts)")
    func preFilterPasses() {
        let statements = [
            "no me gustaba la remolacha", "tengo un perro", "mañana tengo examen", "mi esposa se llama Ana",
            "estoy armando una app", "soy Oscar", "me mudé a Bogotá", "I live in Berlin", "my brother Tom is a pilot",
            "Vivo en Cali, ¿y tú?", "¿sabes que me mudé a Bogotá?", "Me llamo Oscar, vivo en Medellín y trabajo como dev",
            "decidí usar SwiftData para mi app", "odio el reggaetón", "I'm Sarah and I work as a nurse",
            "en realidad no vivo en Medellín, ahora vivo en Cali",
        ]
        for statement in statements {
            #expect(MemoryExtractionPreFilter.shouldExtract(from: statement), "should extract: \(statement)")
        }
    }

    @Test("Pre-filter skips greetings, thanks, acks, laughter, emoji and pure questions")
    func preFilterSkips() {
        let skipped = [
            "hola", "Hola!", "gracias", "Muchas gracias", "ok", "dale", "jaja", "jajajaja", "listo", "thanks", "hello",
            "hola, ¿cómo estás?", "😀😀😀😀", "👍", "   ", "12345", "¿quién eres?", "who are you?", "¿qué es un actor en Swift?",
            "¿cómo me llamo?", "what is the capital of France?", "¿cuál es la capital de Francia?", "ok, gracias",
        ]
        for text in skipped {
            #expect(!MemoryExtractionPreFilter.shouldExtract(from: text), "should skip: \(text)")
        }
    }

    @Test("Pre-filter ignores private spans")
    func preFilterPrivate() {
        #expect(!MemoryExtractionPreFilter.shouldExtract(from: "<private>mi clave es 1234 y vivo en Cali</private>"))
    }
}
