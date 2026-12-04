//
//  RuleBasedFactExtractor.swift
//  OSKO
//
//  Deterministic, high-precision fact extraction from the USER's own words (ES + EN). A 3B model is unreliable
//  for explicit statements ("no me gustaba la remolacha"), so those never depend on it. Pure functions only.
//
//  Like/dislike flip design: every food/thing preference lives under ONE key family `user/preference/<slug>`;
//  the polarity is carried by `content` ("Al usuario le gusta X" vs "Al usuario no le gusta X"). A later opposite
//  statement therefore hits the same topic_key and the store's upsert REPLACES the old fact (history keeps the
//  previous version). `MemoryFactParser.canonicalTopicKey` maps the legacy `user/dislike|like/<slug>` keys the
//  LLM may emit into the same family, and `SQLiteMemoryStore.saveFact` retires legacy rows of the old families.
//
//  Precision beats recall: questions, hypotheticals, hedges, reported speech, negated identity and statements
//  about other people never produce a user fact.
//

import Foundation

/// A rule-extracted fact plus the folded phrases it is "about" (used to drop conflicting LLM facts).
nonisolated struct RuleFact: Sendable, Equatable {
    let fact: MemoryFact
    let anchors: [String]
}

nonisolated enum RuleBasedFactExtractor {
    static let maxFacts = 8

    // MARK: Public API

    static func extract(from text: String) -> [MemoryFact] {
        extractDetailed(from: text).map(\.fact)
    }

    static func extractDetailed(from text: String) -> [RuleFact] {
        let clean = MemoryTextRules.stripPrivate(text)
        guard !clean.isEmpty else { return [] }
        var found: [RuleFact] = []
        for sentence in sentences(of: clean) where !sentence.isQuestion {
            let tokens = tokenize(sentence.text)
            guard !tokens.isEmpty else { continue }
            found += scan(tokens)
        }
        // Last statement wins when the same key appears twice in one message.
        var ordered: [RuleFact] = []
        for fact in found {
            ordered.removeAll { $0.fact.topicKey == fact.fact.topicKey }
            ordered.append(fact)
        }
        return Array(ordered.prefix(maxFacts))
    }

    /// True when any statement in the message is hedged/hypothetical/reported ("no sé si", "tal vez", "I wonder if").
    static func containsHedge(_ text: String) -> Bool {
        for sentence in sentences(of: MemoryTextRules.stripPrivate(text)) {
            let t = tokenize(sentence.text)
            for k in t.indices {
                if hedgeWords.contains(t[k].folded) { return true }
                if t[k].folded == "tal", f(t, k + 1) == "vez" { return true }
                if t[k].text.lowercased() == "si" {
                    var start = k
                    while start > 0 && !t[start - 1].breakAfter { start -= 1 }
                    if k == start || siPrecedents.contains(f(t, k - 1)) { return true }
                }
            }
        }
        return false
    }

    /// True when the message names a relation (wife, hermana, dog...). Used to drop vague "La persona se llama X" facts.
    static func containsRelationWord(_ text: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(text)
        let words = folded.split(whereSeparator: { !$0.isLetter }).map(String.init)
        return words.contains { relationsES[$0] != nil || relationsEN[$0] != nil }
    }

    /// LLM facts that survive after the rule facts win every overlap: same topic_key, same leaf slug, or the LLM
    /// fact mentions an object the rules already captured (which also drops polarity contradictions).
    static func merge(ruleFacts: [RuleFact], llmFacts: [MemoryFact]) -> [MemoryFact] {
        guard !ruleFacts.isEmpty else { return llmFacts }
        let keys = Set(ruleFacts.map { $0.fact.topicKey })
        let leaves = Set(ruleFacts.compactMap { rule -> String? in
            rule.fact.topicKey.hasPrefix("user/preference/") ? rule.fact.topicKey.split(separator: "/").last.map(String.init) : nil
        })
        let anchors = ruleFacts.flatMap(\.anchors)
        return llmFacts.filter { fact in
            if keys.contains(fact.topicKey) { return false }
            if let leaf = fact.topicKey.split(separator: "/").last, fact.topicKey.hasPrefix("user/"), leaves.contains(String(leaf)) {
                return false
            }
            let content = " " + MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(fact.content)) + " "
            return !anchors.contains { content.contains(" \($0) ") }
        }
    }

    // MARK: Tokens and sentences

    private struct Tok {
        let text: String
        let folded: String
        var breakAfter: Bool

        var isCapitalized: Bool {
            guard let first = text.first, first.isUppercase else { return false }
            return text.dropFirst().contains { $0.isLowercase }
        }
    }

    private static func sentences(of text: String) -> [(text: String, isQuestion: Bool)] {
        var result: [(String, Bool)] = []
        var current = ""
        let chars = Array(text)
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.append((trimmed, trimmed.contains("?") || trimmed.contains("¿"))) }
            current = ""
        }
        for (index, char) in chars.enumerated() {
            current.append(char)
            guard ".!?;\n…".contains(char) else { continue }
            let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil
            if next == nil || next!.isWhitespace || "¿¡\"”".contains(next!) || char == "\n" { flush() }
        }
        flush()
        return result
    }

    private static func tokenize(_ sentence: String) -> [Tok] {
        var out: [Tok] = []
        let leading: Set<Character> = ["\"", "“", "”", "‘", "'", "(", "¿", "¡", "[", "«", "»", "*", "_"]
        let trailingQuote: Set<Character> = ["\"", "”", "’", "'", "»", "*", "_"]
        let trailingBreak: Set<Character> = [",", ";", ":", "!", "?", ".", "…", ")", "]", "—", "–", "-"]
        for chunk in sentence.split(whereSeparator: { $0.isWhitespace }) {
            var s = String(chunk).replacingOccurrences(of: "’", with: "'")
            while let first = s.first, leading.contains(first) { s.removeFirst() }
            var brk = false
            while let last = s.last, trailingQuote.contains(last) || trailingBreak.contains(last) {
                if trailingBreak.contains(last) { brk = true }
                s.removeLast()
            }
            if s.isEmpty {
                if brk, var previous = out.popLast() { previous.breakAfter = true; out.append(previous) }
                continue
            }
            out.append(Tok(text: s, folded: MemoryTextRules.normalizeFolded(s), breakAfter: brk))
        }
        return out
    }

    // MARK: Vocabulary

    private static let negations: Set<String> = ["no", "nunca", "tampoco", "not", "never", "jamas", "dont", "don't", "cant", "can't"]
    private static let determiners: Set<String> = [
        "el", "la", "los", "las", "un", "una", "mi", "mis", "tu", "su", "este", "ese", "esta", "esa", "del", "al", "en",
        "de", "por", "con", "sin", "mucho", "buen", "nuevo", "the", "a", "an", "my", "your", "this", "that", "of", "in",
    ]
    private static let hedgeWords: Set<String> = [
        "quiza", "quizas", "imagina", "imaginate", "imagine", "supon", "suponte", "supongamos", "suppose", "wonder",
        "maybe", "perhaps", "whether", "dice", "dijo", "dicen", "dijeron", "says", "said", "pregunto", "wondering",
        "ojala", "wish", "finge", "pretend", "ejemplo", "example", "if", "hypothetically", "digamos", "fuera", "fuese",
    ]
    private static let siPrecedents: Set<String> = [
        "se", "sabes", "sabe", "ver", "pregunto", "dime", "mira", "fijate", "dudo", "duda", "pregunta", "saber", "avisame",
    ]
    private static let pastMarkers: Set<String> = [
        "antes", "ninez", "nino", "nina", "chico", "chica", "pequeno", "pequena", "joven", "before", "used", "kid", "child",
    ]

    private static let rejectFirst: Set<String> = [
        "que", "como", "cuando", "si", "tu", "tus", "su", "sus", "mi", "mis", "nuestro", "nuestra", "este", "esta", "esto",
        "ese", "esa", "eso", "aquel", "aquello", "lo", "nada", "nadie", "todo", "algo", "tambien", "tampoco", "ni", "en",
        "con", "a", "al", "de", "del", "por", "para", "desde", "hasta", "sobre", "sin", "muy", "mas", "menos", "mucho", "poco",
        "bien", "mal", "asi", "ya", "solo", "sino", "pero", "it", "that", "this", "those", "these", "you", "your", "him",
        "her", "them", "me", "my", "his", "their", "our", "how", "when", "if", "what", "who", "not", "nothing", "anything",
        "everything", "something", "so", "too", "the", "of", "for",
    ]
    private static let clauseStarters: Set<String> = [
        "es", "son", "era", "fue", "tiene", "hace", "hay", "te", "se", "yo", "quiero", "tengo", "voy", "estoy", "soy",
        "siempre", "nunca", "ahora", "hoy", "ademas", "no", "i", "it", "its", "he", "she", "we", "they", "is", "are", "was",
        "have", "has", "do", "don't", "can't", "there", "pero", "porque",
    ]
    private static let rejectAny: Set<String> = [
        "contigo", "osko", "vos", "ti", "you", "your", "yourself", "tuyo", "tuya", "usted", "ustedes",
    ]
    private static let stopTokens: Set<String> = [
        "pero", "porque", "aunque", "mientras", "pues", "sino", "cuando", "donde", "si", "entonces", "excepto", "que",
        "but", "because", "although", "though", "while", "so", "when", "since", "except", "unless",
        "por", "desde", "hasta", "durante", "siempre", "nunca", "ahora", "hoy", "ayer", "todos", "todas", "cada", "for",
        "every", "always", "now", "today", "tambien", "ya", "mas", "tanto", "demasiado", "mucho", "muchisimo", "bastante",
        "also", "too", "very", "really", "much", "anymore", "actualmente", "currently", "mismo", "misma",
    ]
    private static let itemSeparators: Set<String> = ["y", "e", "ni", "o", "u", "and", "or", "nor"]
    private static let intensifiers: Set<String> = [
        "mucho", "muchisimo", "nada", "tanto", "bastante", "demasiado", "realmente", "verdaderamente", "super", "tambien",
        "mas", "siempre", "really", "truly", "very", "much", "so", "also", "just", "absolutely", "totally", "honestly",
        "still", "actually", "even", "completely", "simply", "ya",
    ]
    private static let intensifierPairs: [[String]] = [["para", "nada"], ["en", "absoluto"], ["de", "verdad"], ["un", "monton"]]
    private static let genericObjects: Set<String> = [
        "lugar", "cosa", "cosas", "gente", "persona", "personas", "momento", "tipo", "forma", "manera", "thing", "things",
        "people", "person", "place", "way", "stuff", "todo", "nada",
    ]
    private static let articles: Set<String> = ["el", "la", "los", "las", "un", "una", "unos", "unas", "the", "a", "an", "some"]
    private static let danglingTail: Set<String> = [
        "de", "del", "en", "con", "a", "la", "el", "los", "las", "un", "una", "y", "e", "o", "the", "of", "in", "and", "or", "to",
    ]
    private static let nameStop: Set<String> = [
        "el", "la", "los", "las", "un", "una", "y", "e", "o", "que", "de", "del", "no", "si", "muy", "asi", "bien", "mal", "tu",
        "su", "mi", "yo", "nada", "nadie", "osko", "the", "a", "an", "and", "or", "not", "so", "very", "well", "dios", "feliz",
        "nuevo", "nueva", "mas", "es", "esta", "is",
    ]
    private static let placeBlocklist: Set<String> = [
        "casa", "apartamento", "departamento", "piso", "campo", "ciudad", "pueblo", "barrio", "zona", "lugar", "afueras",
        "centro", "paz", "serio", "pena", "duda", "silencio", "negacion", "house", "apartment", "flat", "city", "town",
        "village", "countryside", "suburbs", "home", "peace", "fear", "denial", "equipo", "remoto", "linea", "general",
        "parte", "algo", "ello", "vez", "proyecto", "project", "tesis", "esto", "eso", "mundo", "futuro", "pasado",
    ]
    private static let placeStop: Set<String> = [
        "y", "e", "pero", "porque", "desde", "hace", "hasta", "con", "cuando", "aunque", "and", "but", "because", "since",
        "for", "with", "until", "now", "hoy", "ahora", "ayer", "siempre", "actualmente", "currently", "tambien", "donde",
        "mientras", "so", "while", "where", "que", "pues", "ya", "mas", "tengo", "tenemos", "estoy",
    ]
    private static let placeConnectors: Set<String> = ["de", "del", "la", "el", "los", "las", "of", "the"]
    private static let studyReject: Set<String> = [
        "para", "de", "del", "por", "con", "sobre", "mucho", "poco", "mas", "menos", "bastante", "bien", "mal", "hoy", "ahora",
        "ya", "solo", "tambien", "siempre", "todo", "todos", "todas", "toda", "manana", "noche", "tarde", "esto", "eso",
        "for", "about", "hard", "a", "lot", "much", "little", "now", "today", "tonight", "tomorrow", "it", "this", "that",
    ]
    private static let vagueJobStart: Set<String> = [
        "mi", "mis", "tu", "el", "la", "los", "las", "un", "una", "casa", "home", "proyecto", "project", "tesis", "esto", "eso",
        "equipo", "serio", "mucho", "poco", "the", "my", "your", "a", "an", "this", "that", "it", "loco", "loca", "bestia",
        "burro", "mula", "esclavo", "ello", "ti", "ellos", "ella", "el", "mas",
    ]

    /// folded key -> (display, feminine)
    private static let relationsES: [String: (String, Bool)] = [
        "esposa": ("esposa", true), "esposo": ("esposo", false), "pareja": ("pareja", true), "novia": ("novia", true),
        "novio": ("novio", false), "hermano": ("hermano", false), "hermana": ("hermana", true), "mama": ("mamá", true),
        "papa": ("papá", false), "madre": ("madre", true), "padre": ("padre", false), "hijo": ("hijo", false),
        "hija": ("hija", true), "perro": ("perro", false), "perra": ("perra", true), "gato": ("gato", false),
        "gata": ("gata", true), "jefe": ("jefe", false), "jefa": ("jefa", true), "amigo": ("amigo", false),
        "amiga": ("amiga", true), "abuela": ("abuela", true), "abuelo": ("abuelo", false), "tio": ("tío", false),
        "tia": ("tía", true), "primo": ("primo", false), "prima": ("prima", true), "companero": ("compañero", false),
        "companera": ("compañera", true), "marido": ("marido", false), "suegra": ("suegra", true), "suegro": ("suegro", false),
        "cunado": ("cuñado", false), "cunada": ("cuñada", true),
    ]
    private static let relationsEN: [String: String] = [
        "wife": "wife", "husband": "husband", "partner": "partner", "girlfriend": "girlfriend", "boyfriend": "boyfriend",
        "brother": "brother", "sister": "sister", "mom": "mom", "mother": "mother", "dad": "dad", "father": "father",
        "son": "son", "daughter": "daughter", "dog": "dog", "cat": "cat", "boss": "boss", "friend": "friend",
        "grandma": "grandma", "grandpa": "grandpa", "uncle": "uncle", "aunt": "aunt", "cousin": "cousin",
        "roommate": "roommate", "colleague": "colleague", "coworker": "coworker",
    ]

    // MARK: Hedging

    private static func f(_ t: [Tok], _ k: Int) -> String { k >= 0 && k < t.count ? t[k].folded : "" }

    private static func isHedged(_ t: [Tok], before i: Int) -> Bool {
        if t[..<i].contains(where: { ["ejemplo", "example"].contains($0.folded) }) { return true }
        var start = i
        while start > 0 && !t[start - 1].breakAfter { start -= 1 }
        guard start < i else { return false }
        for k in start..<i {
            let w = t[k].folded
            if hedgeWords.contains(w) { return true }
            if w == "tal", f(t, k + 1) == "vez" { return true }
            // Unaccented/lowercase "si" starting a clause or after "no sé" is a conditional; "ahora sí" is not.
            if t[k].text.lowercased() == "si", k == start || siPrecedents.contains(f(t, k - 1)) { return true }
        }
        return false
    }

    private static func hasPastMarker(_ t: [Tok]) -> Bool { t.contains { pastMarkers.contains($0.folded) } }

    private static func isNegated(_ t: [Tok], _ i: Int) -> Bool { negations.contains(f(t, i - 1)) }

    // MARK: Item parsing

    private struct Item {
        let text: String
        let folded: String
    }

    private static func looksLikeInfinitive(_ folded: String) -> Bool {
        guard folded.count >= 2, folded.rangeOfCharacter(from: CharacterSet(charactersIn: " ")) == nil else { return false }
        return ["ar", "er", "ir", "arse", "erse", "irse"].contains { folded.hasSuffix($0) }
    }

    private static func displayText(_ tokens: [Tok]) -> String {
        tokens.map { token in
            token.text.count > 1 && token.text == token.text.uppercased() ? token.text.lowercased() : token.text
        }.joined(separator: " ")
    }

    private static func items(
        _ t: [Tok], from start: Int, allowInfinitive: Bool, maxItems: Int = 4, maxTokens: Int = 5
    ) -> [Item] {
        var i = start
        // Leading intensifiers ("no me gusta nada el café", "me encanta mucho el mate").
        var progressed = true
        while progressed, i < t.count {
            progressed = false
            if let pair = intensifierPairs.first(where: { f(t, i) == $0[0] && f(t, i + 1) == $0[1] }) {
                i += pair.count
                progressed = true
            } else if intensifiers.contains(f(t, i)) {
                i += 1
                progressed = true
            }
        }
        // "no me gusta ni el café ni el té"
        if f(t, i) == "ni" { i += 1 }

        var result: [Item] = []
        var current: [Tok] = []
        var stopped = false

        func flush() {
            defer { current = [] }
            guard !current.isEmpty else { return }
            while let last = current.last, danglingTail.contains(last.folded) { current.removeLast() }
            guard let first = current.first else { stopped = true; return }
            let folded = first.folded
            if rejectFirst.contains(folded) || clauseStarters.contains(folded) { stopped = true; return }
            if current.count > maxTokens { stopped = true; return }
            if current.contains(where: { rejectAny.contains($0.folded) }) { stopped = true; return }
            if !current.contains(where: { $0.text.rangeOfCharacter(from: .letters) != nil }) { return }
            if articles.contains(folded) && current.count == 1 { return }
            if looksLikeInfinitive(folded) && !allowInfinitive { return }
            if folded == "to" { return }
            let nouns = current.map(\.folded).filter { !articles.contains($0) }
            if nouns.count == 1, genericObjects.contains(nouns[0]) { stopped = true; return }
            let phrase = displayText(current)
            guard phrase.count >= 2 else { return }
            result.append(Item(text: phrase, folded: MemoryTextRules.collapseWords(current.map(\.folded).joined(separator: " "))))
        }

        while i < t.count, !stopped, result.count < maxItems {
            let token = t[i]
            if stopTokens.contains(token.folded) { break }
            if itemSeparators.contains(token.folded) {
                flush()
                i += 1
                continue
            }
            current.append(token)
            if token.breakAfter {
                flush()
                // a comma list continues only if the next token is not a stop word.
            }
            i += 1
        }
        if !stopped, result.count < maxItems { flush() }
        return result
    }

    // MARK: Fact builders

    private static func slug(_ phrase: String, maxTokens: Int = 3) -> String {
        let tokens = MemoryTextRules.normalizeFolded(phrase)
            .split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
            .map(String.init)
            .filter { !articles.contains($0) }
        return String(tokens.prefix(maxTokens).joined(separator: "-").prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func anchor(of item: Item) -> String? {
        let words = item.folded.split(separator: " ").map(String.init).filter { !articles.contains($0) }
        let phrase = words.joined(separator: " ")
        return phrase.count >= 3 ? phrase : nil
    }

    private enum Polarity { case like, love, dislike, hate, notEat, prefer }

    private static func preferenceFacts(_ polarity: Polarity, items: [Item], english: Bool, plural: Bool) -> [RuleFact] {
        items.compactMap { item in
            let key = slug(item.text)
            guard !key.isEmpty else { return nil }
            let content: String
            if english {
                switch polarity {
                case .like: content = "The user likes \(item.text)"
                case .love: content = "The user loves \(item.text)"
                case .dislike: content = "The user dislikes \(item.text)"
                case .hate: content = "The user hates \(item.text)"
                case .notEat: content = "The user does not eat \(item.text)"
                case .prefer: content = "The user prefers \(item.text)"
                }
            } else {
                let firstWord = item.folded.split(separator: " ").first.map(String.init) ?? ""
                let isPlural = plural || ["los", "las", "unos", "unas"].contains(firstWord)
                let gusta = isPlural ? "gustan" : "gusta"
                switch polarity {
                case .like: content = "Al usuario le \(gusta) \(item.text)"
                case .love: content = "Al usuario le \(isPlural ? "encantan" : "encanta") \(item.text)"
                case .dislike, .hate: content = "Al usuario no le \(gusta) \(item.text)"
                case .notEat: content = "El usuario no come \(item.text)"
                case .prefer: content = "El usuario prefiere \(item.text)"
                }
            }
            return RuleFact(
                fact: MemoryFact(type: .preference, topicKey: "user/preference/\(key)", content: content),
                anchors: anchor(of: item).map { [$0] } ?? []
            )
        }
    }

    private static func profileFact(_ key: String, _ content: String, anchors: [String] = []) -> RuleFact {
        RuleFact(fact: MemoryFact(type: .profile, topicKey: key, content: content), anchors: anchors)
    }

    // MARK: Name / place capture

    private static let demonyms: Set<String> = [
        "colombiano", "colombiana", "mexicano", "mexicana", "argentino", "argentina", "chileno", "chilena", "peruano",
        "peruana", "venezolano", "venezolana", "ecuatoriano", "ecuatoriana", "uruguayo", "uruguaya", "paraguayo",
        "paraguaya", "boliviano", "boliviana", "espanol", "espanola", "americano", "americana", "latino", "latina",
        "cubano", "cubana", "brasileno", "brasilena", "paisa", "ingles", "inglesa", "frances", "francesa",
    ]

    private static func nameToken(_ token: Tok) -> Bool {
        let folded = token.folded
        guard folded.count >= 2, !nameStop.contains(folded), !demonyms.contains(folded) else { return false }
        return token.text.range(of: #"^[\p{L}][\p{L}'-]*$"#, options: .regularExpression) != nil
    }

    /// One lowercase token, or a chain of up to 3 capitalized tokens ("Oscar Info Giraldo").
    private static func captureName(_ t: [Tok], from i: Int) -> String? {
        guard i < t.count, nameToken(t[i]) else { return nil }
        var parts = [t[i]]
        if t[i].isCapitalized {
            var k = i + 1
            while k < t.count, !t[k - 1].breakAfter, parts.count < 3, t[k].isCapitalized, nameToken(t[k]) {
                parts.append(t[k])
                k += 1
            }
        }
        return parts.map { $0.text.prefix(1).uppercased() + $0.text.dropFirst() }.joined(separator: " ")
    }

    private static func titleCased(_ text: String) -> String {
        text.split(separator: " ").map { word -> String in
            placeConnectors.contains(MemoryTextRules.normalizeFolded(String(word))) ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    private static func capturePlace(_ t: [Tok], from i: Int) -> (text: String, folded: String)? {
        guard i < t.count else { return nil }
        let first = t[i]
        if !first.isCapitalized {
            if rejectFirst.contains(first.folded) || determiners.contains(first.folded) || placeBlocklist.contains(first.folded) { return nil }
            if clauseStarters.contains(first.folded) { return nil }
        }
        if placeBlocklist.contains(first.folded) && !first.isCapitalized { return nil }
        var parts: [Tok] = []
        var k = i
        var lowercaseCount = 0
        while k < t.count, parts.count < 4 {
            let token = t[k]
            if placeStop.contains(token.folded) && !token.isCapitalized { break }
            if placeConnectors.contains(token.folded) && !token.isCapitalized {
                // only inside a capitalized name: "Ciudad de México", "Santiago de Chile"
                guard !parts.isEmpty, !t[k - 1].breakAfter, k + 1 < t.count, t[k + 1].isCapitalized else { break }
            } else if token.isCapitalized {
                // fine
            } else {
                if parts.contains(where: { $0.isCapitalized }) { break }
                lowercaseCount += 1
                if lowercaseCount > 2 { break }
            }
            guard token.text.range(of: #"^[\p{L}][\p{L}'.-]*$"#, options: .regularExpression) != nil else { break }
            parts.append(token)
            k += 1
            if token.breakAfter { break }
        }
        while let last = parts.last, placeConnectors.contains(last.folded) { parts.removeLast() }
        guard !parts.isEmpty else { return nil }
        if parts.allSatisfy({ !$0.isCapitalized }) && parts.count > 2 { return nil }
        let text = displayText(parts)
        let display = parts.allSatisfy({ !$0.isCapitalized }) ? titleCased(text) : text
        guard display.count >= 2 else { return nil }
        return (display, MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(display)))
    }

    /// Free-text capture for jobs/studies: up to `maxTokens`, stops at conjunctions, breaks and time words.
    private static func capturePhrase(
        _ t: [Tok], from i: Int, maxTokens: Int, rejectStart: Set<String>
    ) -> (text: String, folded: String)? {
        guard i < t.count, !rejectStart.contains(t[i].folded) else { return nil }
        var parts: [Tok] = []
        var k = i
        let stops: Set<String> = placeStop.union(["pues", "mientras", "aunque", "so", "while", "pero", "por", "durante", "ayer"])
        while k < t.count, parts.count < maxTokens {
            let token = t[k]
            if !parts.isEmpty, stops.contains(token.folded), !token.isCapitalized { break }
            if parts.isEmpty, stops.contains(token.folded) { return nil }
            if rejectAny.contains(token.folded) { return nil }
            guard token.text.range(of: #"^[\p{L}\p{N}][\p{L}\p{N}'.&+-]*$"#, options: .regularExpression) != nil else { break }
            parts.append(token)
            k += 1
            if token.breakAfter { break }
        }
        while let last = parts.last, danglingTail.contains(last.folded) { parts.removeLast() }
        guard !parts.isEmpty else { return nil }
        let text = displayText(parts)
        return (text, MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(text)))
    }

    // MARK: Scanner

    private static func scan(_ t: [Tok]) -> [RuleFact] {
        var out: [RuleFact] = []
        let pastSentence = hasPastMarker(t)
        for i in t.indices {
            let w = t[i].folded
            guard !isHedged(t, before: i) else { continue }
            let neg = isNegated(t, i)

            switch w {
            // ---- Spanish likes / dislikes with "me"
            case "me":
                let verb = f(t, i + 1)
                let negated = negations.contains(f(t, i - 1))
                let plain: Set<String> = ["gusta", "gustan"]
                let imperfect: Set<String> = ["gustaba", "gustaban"]
                let strong: Set<String> = ["encanta", "encantan", "fascina", "fascinan", "apasiona", "apasionan", "chifla", "chiflan"]
                if plain.contains(verb) || imperfect.contains(verb) {
                    if imperfect.contains(verb) && pastSentence { continue }
                    let list = items(t, from: i + 2, allowInfinitive: true)
                    out += preferenceFacts(negated ? .dislike : .like, items: list, english: false, plural: false)
                } else if strong.contains(verb), !negated {
                    let list = items(t, from: i + 2, allowInfinitive: true)
                    out += preferenceFacts(.love, items: list, english: false, plural: false)
                } else if (verb == "ha" || verb == "han"), f(t, i + 2) == "gustado", ["nunca", "siempre"].contains(f(t, i - 1)) {
                    // "nunca me ha gustado X" / "siempre me ha gustado X" (plain "no me ha gustado" is episodic: skipped)
                    out += preferenceFacts(f(t, i - 1) == "nunca" ? .dislike : .like, items: items(t, from: i + 3, allowInfinitive: true), english: false, plural: false)
                } else if ["desagrada", "desagradan", "molesta", "molestan"].contains(verb), !negated {
                    out += preferenceFacts(.dislike, items: items(t, from: i + 2, allowInfinitive: true), english: false, plural: false)
                } else if (verb == "da" || verb == "dan"), f(t, i + 2) == "asco", !negated {
                    out += preferenceFacts(.dislike, items: items(t, from: i + 3, allowInfinitive: true), english: false, plural: false)
                } else if verb == "mude", f(t, i + 2) == "a", !negated, f(t, i - 1) != "no" {
                    if let place = capturePlace(t, from: i + 3) {
                        out.append(profileFact("user/location", "El usuario vive en \(place.text)", anchors: [place.folded]))
                    }
                }
            // ---- Spanish direct verbs
            case "odio", "detesto", "aborrezco":
                guard !neg, !determiners.contains(f(t, i - 1)), i + 1 < t.count else { continue }
                out += preferenceFacts(.hate, items: items(t, from: i + 1, allowInfinitive: true), english: false, plural: false)
            case "soporto", "aguanto", "tolero":
                guard f(t, i - 1) == "no" else { continue }
                out += preferenceFacts(.dislike, items: items(t, from: i + 1, allowInfinitive: true), english: false, plural: false)
            case "amo", "adoro":
                guard !neg, !determiners.contains(f(t, i - 1)) else { continue }
                out += preferenceFacts(.love, items: items(t, from: i + 1, allowInfinitive: true), english: false, plural: false)
            case "como":
                guard f(t, i - 1) == "no" else { continue }
                out += preferenceFacts(.notEat, items: items(t, from: i + 1, allowInfinitive: false), english: false, plural: false)
            case "prefiero":
                guard !neg else { continue }
                out += preferFacts(t, from: i + 1, english: false)

            // ---- Spanish identity
            case "llamo":
                guard f(t, i - 1) == "me", f(t, i - 2) != "no", let name = captureName(t, from: i + 1) else { continue }
                out.append(profileFact("user/name", "El usuario se llama \(name)"))
            case "nombre":
                guard f(t, i - 1) == "mi", f(t, i + 1) == "es", f(t, i - 2) != "no", let name = captureName(t, from: i + 2) else { continue }
                out.append(profileFact("user/name", "El usuario se llama \(name)"))
            case "soy":
                guard !neg, i + 1 < t.count else { continue }
                let next = f(t, i + 1)
                if t[i + 1].isCapitalized, let name = captureName(t, from: i + 1) {
                    out.append(profileFact("user/name", "El usuario se llama \(name)"))
                } else if next.hasPrefix("vegetarian") || next.hasPrefix("vegan") {
                    out.append(profileFact("user/diet", "El usuario es \(t[i + 1].text.lowercased())"))
                } else if next == "alergico" || next == "alergica", ["a", "al"].contains(f(t, i + 2)) {
                    out += allergyFacts(t, from: i + 3, contracted: f(t, i + 2) == "al", english: false)
                }
            case "alergia":
                guard f(t, i - 1) == "tengo", ["a", "al"].contains(f(t, i + 1)) else { continue }
                out += allergyFacts(t, from: i + 2, contracted: f(t, i + 1) == "al", english: false)

            // ---- Spanish location / job / study
            case "vivo", "resido":
                guard !neg, !determiners.contains(f(t, i - 1)), f(t, i + 1) == "en", let place = capturePlace(t, from: i + 2) else { continue }
                out.append(profileFact("user/location", "El usuario vive en \(place.text)", anchors: [place.folded]))
            case "trabajo":
                guard !neg, !determiners.contains(f(t, i - 1)), ["en", "como", "para"].contains(f(t, i + 1)) else { continue }
                let connector = f(t, i + 1)
                if let job = jobPhrase(t, from: i + 2, connector: connector) {
                    out.append(profileFact("user/job", "El usuario trabaja \(connector) \(job.text)", anchors: [job.folded]))
                }
            case "estudio", "estudiando":
                guard !neg, !determiners.contains(f(t, i - 1)), w == "estudio" || f(t, i - 1) == "estoy" else { continue }
                if let study = capturePhrase(t, from: i + 1, maxTokens: 4, rejectStart: studyReject) {
                    out.append(profileFact("user/studies", "El usuario estudia \(study.text)", anchors: [study.folded]))
                }

            // ---- Projects and decisions
            case "estoy":
                guard !neg, !pastSentence, !hasRelationBefore(t, i) else { continue }
                out += projectFacts(t, at: i, english: false)
            case "decidi", "decidimos":
                guard !neg, !hasRelationBefore(t, i) else { continue }
                out += decisionFacts(t, at: i, english: false)
            case "voy", "vamos":
                guard !neg, !hasRelationBefore(t, i), f(t, i + 1) == "a" else { continue }
                // "decidí que voy a usar ..." is already handled from "decidí".
                if f(t, i - 1) == "que", f(t, i - 2).hasPrefix("decid") { continue }
                out += decisionFacts(t, at: i, english: false)
            case "we":
                guard !neg, f(t, i + 1) == "decided", !hasRelationBefore(t, i) else { continue }
                out += decisionFacts(t, at: i, english: true)

            // ---- Favorites
            case "mi", "mis", "my":
                if let fact = favoriteFact(t, at: i) { out.append(fact) }
                out += projectNameFacts(t, at: i)
                out += relationFacts(t, at: i)
            case "tengo", "have":
                out += relationFacts(t, at: i)

            // ---- English
            case "i":
                out += englishFacts(t, at: i)
            case "i'm", "im":
                out += englishFacts(t, at: i)
            case "name":
                if f(t, i - 1) == "my", f(t, i + 1) == "is", let name = captureName(t, from: i + 2) {
                    out.append(profileFact("user/name", "The user's name is \(name)"))
                }
            case "name's":
                if f(t, i - 1) == "my", let name = captureName(t, from: i + 1) {
                    out.append(profileFact("user/name", "The user's name is \(name)"))
                }
            case "el":
                // "el nombre de mi perro es Rex"
                if f(t, i + 1) == "nombre", f(t, i + 2) == "de", f(t, i + 3) == "mi" {
                    out += relationFacts(t, at: i + 3, nameFirst: true)
                }
            default:
                continue
            }
        }
        return out
    }


    // MARK: Projects and decisions

    private static let projectNouns: Set<String> = [
        "app", "apps", "aplicacion", "aplicaciones", "proyecto", "proyectos", "sitio", "sitios", "web", "pagina", "juego",
        "videojuego", "sistema", "bot", "libreria", "herramienta", "plataforma", "api", "backend", "frontend", "tienda",
        "startup", "negocio", "programa", "script", "extension", "plugin", "tesis", "website", "site", "game", "tool",
        "library", "platform", "store", "shop", "business", "program", "framework", "cli", "servicio", "microservicio",
        "dashboard", "blog", "portafolio", "portfolio", "empresa", "producto", "product", "engine", "motor", "compilador",
        "compiler", "clone", "clon", "modelo", "model", "pipeline", "sdk", "app's", "newsletter", "podcast", "canal",
    ]
    private static let projectAdverbs: Set<String> = [
        "ahora", "actualmente", "ya", "justo", "aun", "todavia", "tambien", "currently", "now", "still", "just", "also", "really",
    ]
    private static let projectObjectStops: Set<String> = [
        "pero", "porque", "aunque", "mientras", "pues", "cuando", "donde", "y", "e", "o", "hoy", "ahora", "ayer", "actualmente",
        "desde", "hasta", "durante", "but", "because", "although", "while", "and", "or", "so", "since", "when", "where",
        "today", "now", "currently", "until",
    ]
    private static let projectRejectStart: Set<String> = [
        "esto", "eso", "ello", "nada", "algo", "todo", "mucho", "poco", "ti", "contigo", "osko", "this", "that", "it", "nothing",
        "something", "anything", "everything", "much", "equipo", "team", "casa", "home", "oficina", "office", "tarea", "tareas",
    ]

    private static func hasRelationBefore(_ t: [Tok], _ i: Int) -> Bool {
        t[..<i].contains { relationsES[$0.folded] != nil || relationsEN[$0.folded] != nil }
    }

    /// Free-text object of a project/decision phrase: up to `maxTokens`, ends at a comma, a conjunction or a time word.
    private static func captureObject(
        _ t: [Tok], from start: Int, maxTokens: Int, extraStops: Set<String> = []
    ) -> (tokens: [Tok], end: Int)? {
        guard start < t.count, !projectRejectStart.contains(t[start].folded) else { return nil }
        var parts: [Tok] = []
        var k = start
        let stops = projectObjectStops.union(extraStops)
        while k < t.count, parts.count < maxTokens {
            let token = t[k]
            if stops.contains(token.folded), !token.isCapitalized || !parts.isEmpty { break }
            if rejectAny.contains(token.folded) || negations.contains(token.folded) { return nil }
            guard token.text.range(of: #"^[\p{L}\p{N}][\p{L}\p{N}'.&+#-]*$"#, options: .regularExpression) != nil else { break }
            parts.append(token)
            k += 1
            if token.breakAfter { break }
        }
        while let last = parts.last, danglingTail.contains(last.folded) { parts.removeLast() }
        guard !parts.isEmpty else { return nil }
        return (parts, start + parts.count)
    }

    private static func isProjectLike(_ tokens: [Tok]) -> Bool {
        tokens.contains { projectNouns.contains($0.folded) } || tokens.dropFirst().contains { $0.isCapitalized }
            || (tokens.first?.isCapitalized == true && tokens.count >= 1 && tokens.first.map { !articles.contains($0.folded) } == true)
    }

    private static func projectFacts(_ t: [Tok], at i: Int, english: Bool) -> [RuleFact] {
        var j = i + 1
        if english, f(t, i) == "i", f(t, j) == "am" { j += 1 }
        var skipped = 0
        while projectAdverbs.contains(f(t, j)), skipped < 2 { j += 1; skipped += 1 }
        let verbToken = f(t, j)
        let gerunds: Set<String> = english
            ? ["building", "developing", "creating", "making", "designing", "programming", "working"]
            : ["construyendo", "desarrollando", "armando", "creando", "haciendo", "disenando", "programando", "montando", "lanzando", "trabajando"]
        guard gerunds.contains(verbToken) else { return [] }
        var objectStart = j + 1
        let isWorking = verbToken == "trabajando" || verbToken == "working"
        if isWorking {
            guard f(t, objectStart) == (english ? "on" : "en") else { return [] }
            objectStart += 1
        }
        guard let (object, _) = captureObject(t, from: objectStart, maxTokens: 8) else { return [] }
        // Precision: "estoy haciendo la cena" / "I'm working on it" are not projects.
        guard isProjectLike(object) else { return [] }
        let objectText = object.map(\.text).joined(separator: " ")
        let key = slug(objectText, maxTokens: 3)
        guard !key.isEmpty else { return [] }
        let verb = t[j].text.lowercased()
        let prefix = english ? "The user is" : "El usuario está"
        let content = isWorking
            ? "\(prefix) \(verb) \(english ? "on" : "en") \(objectText)"
            : "\(prefix) \(verb) \(objectText)"
        let folded = MemoryTextRules.collapseWords(object.map(\.folded).filter { !articles.contains($0) }.joined(separator: " "))
        return [RuleFact(
            fact: MemoryFact(type: .project, topicKey: "project/\(key)", content: content),
            anchors: folded.count >= 4 ? [folded] : []
        )]
    }

    private static func possessiveToThird(_ text: String, english: Bool) -> String {
        text.split(separator: " ").map { word -> String in
            switch word.lowercased() {
            case "mi": return "su"
            case "mis": return "sus"
            case "my": return "their"
            default: return String(word)
            }
        }.joined(separator: " ")
    }

    /// "decidí (que) voy a usar X para Y", "voy a usar X para Y", "I decided to use X for Y".
    private static func decisionFacts(_ t: [Tok], at i: Int, english: Bool) -> [RuleFact] {
        var j = i + 1
        let trigger = f(t, i)
        let explicitDecision = trigger.hasPrefix("decid") || trigger == "we" || trigger == "decided"
        if trigger == "we" { j += 1 } // we decided
        if english {
            guard f(t, j) == "to" else { return [] }
            j += 1
        } else {
            if f(t, j) == "que" { j += 1 }
            if ["voy", "vamos"].contains(f(t, j)), f(t, j + 1) == "a" { j += 2 }
            else if trigger == "voy" || trigger == "vamos" { j = i + 2 }
            else if f(t, j) == "a" { return [] }
        }
        let usage: Set<String> = english ? ["use", "go", "adopt", "switch", "pick", "choose"] : ["usar", "utilizar", "emplear"]
        guard usage.contains(f(t, j)) else { return [] }
        var k = j + 1
        if english, f(t, j) == "go" || f(t, j) == "switch" {
            guard ["with", "to"].contains(f(t, k)) else { return [] }
            k += 1
        }
        let purposeWords: Set<String> = english ? ["for"] : ["para"]
        guard let (what, end) = captureObject(t, from: k, maxTokens: 4, extraStops: purposeWords) else { return [] }
        var purpose: [Tok] = []
        if purposeWords.contains(f(t, end)), let (p, _) = captureObject(t, from: end + 1, maxTokens: 6) {
            purpose = p
        }
        if !explicitDecision {
            // A bare "voy a usar X para Y" is only a decision when X is a named tool and the purpose is stated.
            guard !purpose.isEmpty, what.contains(where: { $0.isCapitalized }) else { return [] }
        } else {
            guard what.contains(where: { $0.isCapitalized }) || !purpose.isEmpty else { return [] }
        }
        let whatText = what.map(\.text).joined(separator: " ")
        let purposeText = possessiveToThird(purpose.map(\.text).joined(separator: " "), english: english)
        let keySource = purpose.isEmpty ? whatText : purpose.filter { !["mi", "mis", "su", "sus", "my", "the", "el", "la", "los", "las"].contains($0.folded) }.map(\.text).joined(separator: " ")
        let key = slug(keySource, maxTokens: 2)
        guard !key.isEmpty else { return [] }
        let content: String
        if english {
            content = "The user decided to use \(whatText)" + (purpose.isEmpty ? "" : " for \(purposeText)")
        } else {
            content = "El usuario decidió usar \(whatText)" + (purpose.isEmpty ? "" : " para \(purposeText)")
        }
        let folded = MemoryTextRules.collapseWords(what.map(\.folded).joined(separator: " "))
        return [RuleFact(
            fact: MemoryFact(type: .decision, topicKey: "decision/\(key)", content: content),
            anchors: folded.count >= 3 ? [folded] : []
        )]
    }

    /// "mi proyecto se llama X" / "my project is called X".
    private static func projectNameFacts(_ t: [Tok], at i: Int) -> [RuleFact] {
        let english = f(t, i) == "my"
        let noun = f(t, i + 1)
        if english {
            guard ["project", "app", "startup", "game", "bot"].contains(noun), f(t, i + 2) == "is",
                  ["called", "named"].contains(f(t, i + 3)), let name = captureName(t, from: i + 4) else { return [] }
            return [projectNameFact(name: name, content: "The user's \(noun) is called \(name)")]
        }
        guard ["proyecto", "app", "aplicacion", "startup", "juego", "bot"].contains(noun), f(t, i + 2) == "se", f(t, i + 3) == "llama",
              let name = captureName(t, from: i + 4) else { return [] }
        let display = t[i + 1].text.lowercased()
        let article = ["proyecto", "juego", "bot"].contains(noun) ? "El" : "La"
        return [projectNameFact(name: name, content: "\(article) \(display) del usuario se llama \(name)")]
    }

    private static func projectNameFact(name: String, content: String) -> RuleFact {
        let key = slug(name, maxTokens: 3)
        return RuleFact(
            fact: MemoryFact(type: .project, topicKey: "project/\(key)", content: content),
            anchors: MemoryTextRules.normalizeFolded(name).count >= 3 ? [MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(name))] : []
        )
    }

    private static func jobPhrase(_ t: [Tok], from i: Int, connector: String) -> (text: String, folded: String)? {
        guard i < t.count else { return nil }
        // English "as a nurse": judge the noun after the article.
        var head = i
        if connector == "as", ["a", "an"].contains(f(t, i)) { head = i + 1 }
        guard head < t.count else { return nil }
        if vagueJobStart.contains(f(t, head)) && !t[head].isCapitalized { return nil }
        if connector != "como", connector != "as", !t[i].isCapitalized, determiners.contains(f(t, i)) || placeBlocklist.contains(f(t, i)) { return nil }
        return capturePhrase(t, from: i, maxTokens: 5, rejectStart: [])
    }

    private static func allergyFacts(_ t: [Tok], from i: Int, contracted: Bool, english: Bool) -> [RuleFact] {
        let list = items(t, from: i, allowInfinitive: false)
        return list.compactMap { item in
            let key = slug(item.text)
            guard !key.isEmpty else { return nil }
            let content = english
                ? "The user is allergic to \(item.text)"
                : "El usuario es alérgico \(contracted ? "al" : "a") \(item.text)"
            return RuleFact(
                fact: MemoryFact(type: .profile, topicKey: "user/allergy/\(key)", content: content),
                anchors: anchor(of: item).map { [$0] } ?? []
            )
        }
    }

    // MARK: Prefer

    private static func preferFacts(_ t: [Tok], from start: Int, english: Bool) -> [RuleFact] {
        // Split "X a/que/antes que/sobre Y" ("to/over/rather than/than" in English).
        let comparators: Set<String> = english ? ["to", "over", "than", "above", "instead"] : ["a", "al", "que", "sobre", "antes"]
        var end = start
        while end < t.count, !comparators.contains(f(t, end)), !stopTokens.subtracting(["que"]).contains(f(t, end)) { end += 1 }
        let head = Array(t[start..<min(end, t.count)])
        guard let item = items(head, from: 0, allowInfinitive: false, maxItems: 1).first, !head.isEmpty else { return [] }
        var comparison: String?
        if end < t.count, comparators.contains(f(t, end)) {
            var k = end + 1
            if f(t, end) == "antes", f(t, k) == "que" { k += 1 }
            if f(t, end) == "rather" { k += 1 }
            if f(t, end) == "instead", f(t, k) == "of" { k += 1 }
            if let other = items(t, from: k, allowInfinitive: false, maxItems: 1, maxTokens: 4).first {
                comparison = f(t, end) == "al" ? "el \(other.text)" : other.text
            }
        }
        let key = slug(item.text)
        guard !key.isEmpty else { return [] }
        let content: String
        if english {
            content = "The user prefers \(item.text)" + (comparison.map { " over \($0)" } ?? "")
        } else {
            content = "El usuario prefiere \(item.text)" + (comparison.map { " antes que \($0)" } ?? "")
        }
        return [RuleFact(
            fact: MemoryFact(type: .preference, topicKey: "user/preference/\(key)", content: content),
            anchors: anchor(of: item).map { [$0] } ?? []
        )]
    }

    // MARK: Favorites

    private static func favoriteFact(_ t: [Tok], at i: Int) -> RuleFact? {
        let english = f(t, i) == "my"
        let isMi = f(t, i) == "mi"
        guard english || isMi else { return nil }
        // "mi comida favorita es X" / "my favorite color is X"
        var j = i + 1
        var kind: [Tok] = []
        var adjective: Tok?
        while j < t.count, j <= i + 3 {
            if f(t, j).hasPrefix("favorit") || f(t, j).hasPrefix("favourit") { adjective = t[j]; break }
            if t[j].breakAfter { return nil }
            kind.append(t[j])
            j += 1
        }
        guard let adjective else { return nil }
        // Spanish: "mi X favorito"; English: "my favorite X" -> kind follows the adjective.
        var kindTokens = kind
        var copulaIndex = j + 1
        if english {
            kindTokens = []
            var k = j + 1
            while k < t.count, k <= j + 2, !["is", "are"].contains(f(t, k)) { kindTokens.append(t[k]); k += 1 }
            copulaIndex = k
            guard ["is", "are"].contains(f(t, copulaIndex)), !kindTokens.isEmpty else { return nil }
        } else {
            guard f(t, copulaIndex) == "es" else { return nil }
            guard !kindTokens.isEmpty, kindTokens.count <= 2 else { return nil }
        }
        guard kindTokens.allSatisfy({ !stopTokens.contains($0.folded) && !rejectFirst.contains($0.folded) }) else { return nil }
        let objects = items(t, from: copulaIndex + 1, allowInfinitive: true, maxItems: 3)
        guard !objects.isEmpty else { return nil }
        let kindText = kindTokens.map(\.text).joined(separator: " ").lowercased()
        let kindSlug = slug(kindText, maxTokens: 2)
        guard !kindSlug.isEmpty else { return nil }
        let what = objects.map(\.text).joined(separator: english ? " and " : " y ")
        let content: String
        if english {
            content = "The user's favorite \(kindText) is \(what)"
        } else {
            let masculine = adjective.folded.hasSuffix("o")
            content = "\(masculine ? "El" : "La") \(kindText) \(adjective.text.lowercased()) del usuario es \(what)"
        }
        return RuleFact(
            fact: MemoryFact(type: .preference, topicKey: "user/preference/favorite-\(kindSlug)", content: content),
            anchors: objects.compactMap(anchor(of:))
        )
    }

    // MARK: Relations

    private static func relationFacts(_ t: [Tok], at i: Int, nameFirst: Bool = false) -> [RuleFact] {
        var out: [RuleFact] = []
        let head = f(t, i)

        // ES/EN "tengo un/una REL llamado/llamada/que se llama X" and "I have a REL named X"
        if head == "tengo" || head == "have" {
            guard f(t, i + 1) == "un" || f(t, i + 1) == "una" || f(t, i + 1) == "a" || f(t, i + 1) == "an" else { return [] }
            var r = i + 2
            var best = false
            if f(t, r) == "mejor" || f(t, r) == "best" { best = true; r += 1 }
            guard let relation = relation(f(t, r), best: best) else { return [] }
            var n: Int?
            if ["llamado", "llamada", "named", "called"].contains(f(t, r + 1)) { n = r + 2 }
            else if f(t, r + 1) == "que", f(t, r + 2) == "se", f(t, r + 3) == "llama" { n = r + 4 }
            if let n, let name = captureName(t, from: n) { out.append(personFact(relation, name: name)) }
            return out
        }

        // "mi/my [mejor|best] REL ..."
        var r = i + 1
        var best = false
        if f(t, r) == "mejor" || f(t, r) == "best" { best = true; r += 1 }
        var possessive = false
        var relWord = f(t, r)
        if relWord.hasSuffix("'s") { relWord = String(relWord.dropLast(2)); possessive = true }
        guard let rel = relation(relWord, best: best) else { return [] }

        if nameFirst {
            // "el nombre de mi perro es Rex"
            if f(t, r + 1) == "es", let name = captureName(t, from: r + 2) { out.append(personFact(rel, name: name)) }
            return out
        }
        if rel.english {
            if possessive, f(t, r + 1) == "name", f(t, r + 2) == "is", let name = captureName(t, from: r + 3) {
                out.append(personFact(rel, name: name))
            } else if f(t, r + 1) == "is", ["called", "named"].contains(f(t, r + 2)), let name = captureName(t, from: r + 3) {
                out.append(personFact(rel, name: name))
            } else if f(t, r + 1) == "is", t.indices.contains(r + 2), t[r + 2].isCapitalized, let name = captureName(t, from: r + 2) {
                out.append(personFact(rel, name: name))
            }
        } else {
            if f(t, r + 1) == "se", f(t, r + 2) == "llama", let name = captureName(t, from: r + 3) {
                out.append(personFact(rel, name: name))
            } else if f(t, r + 1) == "es", t.indices.contains(r + 2), t[r + 2].isCapitalized, let name = captureName(t, from: r + 2) {
                out.append(personFact(rel, name: name))
            }
        }
        return out
    }

    private struct Relation {
        let display: String
        let feminine: Bool
        let english: Bool
        let best: Bool
    }

    private static func relation(_ folded: String, best: Bool) -> Relation? {
        if let (display, feminine) = relationsES[folded] { return Relation(display: display, feminine: feminine, english: false, best: best) }
        if let display = relationsEN[folded] { return Relation(display: display, feminine: false, english: true, best: best) }
        return nil
    }

    private static func personFact(_ relation: Relation, name: String) -> RuleFact {
        let relationText = (relation.best ? (relation.english ? "best " : "mejor ") : "") + relation.display
        let content: String
        if relation.english {
            content = "The user's \(relationText) is called \(name)"
        } else {
            let article = relation.feminine ? "La" : "El"
            content = relation.best
                ? "\(article) mejor \(relation.display) del usuario se llama \(name)"
                : "\(article) \(relation.display) del usuario se llama \(name)"
        }
        let relSlug = slug(relationText, maxTokens: 2)
        let nameSlug = slug(name, maxTokens: 2)
        return RuleFact(
            fact: MemoryFact(type: .person, topicKey: "person/\(relSlug)-\(nameSlug)", content: content),
            anchors: MemoryTextRules.normalizeFolded(name).count >= 3 ? [MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(name))] : []
        )
    }

    // MARK: English

    private static func englishFacts(_ t: [Tok], at i: Int) -> [RuleFact] {
        let adverbs: Set<String> = ["really", "truly", "absolutely", "totally", "just", "honestly", "also", "still", "always", "actually", "simply", "definitely", "now", "currently"]
        var j = i + 1
        // "I'm"/"I am"
        var imForm = f(t, i) == "i'm" || f(t, i) == "im"
        if f(t, i) == "i", f(t, i + 1) == "am" { imForm = true; j = i + 2 }
        var skipped = 0
        while adverbs.contains(f(t, j)), skipped < 2 { j += 1; skipped += 1 }
        let w = f(t, j)
        var out: [RuleFact] = []

        if imForm {
            switch w {
            case "allergic":
                if f(t, j + 1) == "to" { out += allergyFacts(t, from: j + 2, contracted: false, english: true) }
            case "vegetarian", "vegan":
                out.append(profileFact("user/diet", "The user is \(w)"))
            case "living", "based":
                if f(t, j + 1) == "in", let place = capturePlace(t, from: j + 2) {
                    out.append(profileFact("user/location", "The user lives in \(place.text)", anchors: [place.folded]))
                }
            case "building", "developing", "creating", "making", "designing", "programming", "working":
                if !hasRelationBefore(t, i), !hasPastMarker(t), !isNegated(t, i) {
                    out += projectFacts(t, at: i, english: true)
                }
            case "studying":
                if let study = capturePhrase(t, from: j + 1, maxTokens: 4, rejectStart: studyReject) {
                    out.append(profileFact("user/studies", "The user studies \(study.text)", anchors: [study.folded]))
                }
            case "not":
                if f(t, j + 1) == "a", f(t, j + 2) == "fan", f(t, j + 3) == "of" {
                    out += preferenceFacts(.dislike, items: items(t, from: j + 4, allowInfinitive: true), english: true, plural: false)
                }
            default: break
            }
            return out
        }

        // Negated auxiliaries: "I don't like X", "I do not like X", "I can't stand X", "I don't eat X"
        var negated = false
        var k = j
        if ["dont", "don't", "doesnt"].contains(f(t, k)) { negated = true; k += 1 }
        else if f(t, k) == "do", f(t, k + 1) == "not" { negated = true; k += 2 }
        else if ["cant", "can't"].contains(f(t, k)) { k += 1; if f(t, k) == "stand" || f(t, k) == "bear" { return preferenceFacts(.dislike, items: items(t, from: k + 1, allowInfinitive: true), english: true, plural: false) }; return [] }
        else if f(t, k) == "cannot" || (f(t, k) == "can" && f(t, k + 1) == "not") {
            k += f(t, k) == "cannot" ? 1 : 2
            if f(t, k) == "stand" || f(t, k) == "bear" { return preferenceFacts(.dislike, items: items(t, from: k + 1, allowInfinitive: true), english: true, plural: false) }
            return []
        }
        if negated {
            var s = 0
            while ["really", "much", "particularly", "actually", "even"].contains(f(t, k)), s < 2 { k += 1; s += 1 }
            if f(t, k) == "like" {
                return preferenceFacts(.dislike, items: items(t, from: k + 1, allowInfinitive: true), english: true, plural: false)
            }
            if f(t, k) == "eat" {
                return preferenceFacts(.notEat, items: items(t, from: k + 1, allowInfinitive: false), english: true, plural: false)
            }
            return []
        }
        if f(t, i - 1) == "not" || f(t, i - 1) == "never" { return [] }

        switch w {
        case "like", "enjoy":
            return preferenceFacts(.like, items: items(t, from: j + 1, allowInfinitive: true), english: true, plural: false)
        case "love", "adore":
            return preferenceFacts(.love, items: items(t, from: j + 1, allowInfinitive: true), english: true, plural: false)
        case "hate", "dislike", "detest", "despise", "loathe":
            return preferenceFacts(.hate, items: items(t, from: j + 1, allowInfinitive: true), english: true, plural: false)
        case "prefer":
            return preferFacts(t, from: j + 1, english: true)
        case "live", "reside":
            guard f(t, j + 1) == "in", let place = capturePlace(t, from: j + 2) else { return [] }
            return [profileFact("user/location", "The user lives in \(place.text)", anchors: [place.folded])]
        case "moved":
            guard f(t, j + 1) == "to", let place = capturePlace(t, from: j + 2) else { return [] }
            return [profileFact("user/location", "The user lives in \(place.text)", anchors: [place.folded])]
        case "work":
            let connector = f(t, j + 1)
            guard ["at", "for", "as", "in"].contains(connector), let job = jobPhrase(t, from: j + 2, connector: connector) else { return [] }
            return [profileFact("user/job", "The user works \(connector) \(job.text)", anchors: [job.folded])]
        case "decided":
            guard !hasRelationBefore(t, j) else { return [] }
            return decisionFacts(t, at: j, english: true)
        case "study":
            guard let study = capturePhrase(t, from: j + 1, maxTokens: 4, rejectStart: studyReject) else { return [] }
            return [profileFact("user/studies", "The user studies \(study.text)", anchors: [study.folded])]
        default:
            return []
        }
    }
}
