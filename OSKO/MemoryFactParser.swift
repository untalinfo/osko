//
//  MemoryFactParser.swift
//  OSKO
//
//  Phase 3 of the memory redesign: a 3B model is unreliable, so everything it emits is parsed leniently
//  and validated hard in Swift. Pure functions only (no I/O, no model), fully unit-tested.
//

import Foundation

// MARK: - Types

/// Memory observation types (the "companion-oriented" subset the extractor may emit).
nonisolated enum MemoryFactType: String, CaseIterable, Sendable {
    case profile, preference, project, person, decision, task, event

    /// Storage scope for the SQLite store (`profile|project|episodic`).
    var scope: String {
        switch self {
        case .profile, .preference, .person: return "profile"
        case .project, .decision, .task: return "project"
        case .event: return "episodic"
        }
    }

    /// Prefix used when a topic_key has to be derived or completed.
    fileprivate var keyRoot: [String] {
        switch self {
        case .profile: return ["user"]
        case .preference: return ["user", "preference"]
        case .project: return ["project"]
        case .person: return ["person"]
        case .decision: return ["decision"]
        case .task: return ["task"]
        case .event: return ["event"]
        }
    }
}

/// A validated fact, ready for `saveFact`.
nonisolated struct MemoryFact: Sendable, Equatable {
    let type: MemoryFactType
    let topicKey: String
    let content: String
}

/// A fact exactly as the model wrote it (unvalidated).
nonisolated struct RawMemoryFact: Sendable, Equatable {
    var type: String
    var topicKey: String?
    var content: String
}

nonisolated enum MemoryFactParseResult: Equatable, Sendable {
    /// Parsed. May be empty (`{"facts":[]}`).
    case facts([RawMemoryFact])
    /// Not parseable even after repair: the caller may retry the model once.
    case invalid
}

// MARK: - Parser + validator

nonisolated enum MemoryFactParser {
    static let maxFactsPerExchange = 4
    static let minimumContentLength = 12
    static let maximumContentLength = 200

    // MARK: Lenient JSON parsing

    static func parse(_ raw: String) -> MemoryFactParseResult {
        let cleaned = raw.replacingOccurrences(of: "```json", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "```", with: "")
        guard let start = cleaned.firstIndex(of: "{") else { return .invalid }

        var candidates: [String] = []
        if let end = cleaned.lastIndex(of: "}"), end > start {
            candidates.append(String(cleaned[start...end]))
        }
        candidates += repairCandidates(String(cleaned[start...]))

        for candidate in candidates {
            if let facts = decode(candidate) { return .facts(facts) }
        }
        return .invalid
    }

    private static func decode(_ json: String) -> [RawMemoryFact]? {
        guard let data = json.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let array = object["facts"] as? [Any] else { return nil }
        var facts: [RawMemoryFact] = []
        for item in array {
            guard let dictionary = item as? [String: Any],
                  let content = dictionary["content"] as? String else { continue }
            facts.append(RawMemoryFact(
                type: (dictionary["type"] as? String) ?? "",
                topicKey: (dictionary["topic_key"] as? String) ?? (dictionary["topicKey"] as? String),
                content: content
            ))
        }
        return facts
    }

    /// Repairs the typical 3B failures: truncation at the token limit, a missing closing quote, trailing commas
    /// and unbalanced brackets. Returns up to two candidates: fully closed, and cut at the last complete fact.
    static func repairCandidates(_ text: String) -> [String] {
        var output = ""
        var stack: [Character] = []
        var inString = false
        var escaped = false
        var lastCompleteFact: String?

        for character in text {
            if inString {
                output.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }
            switch character {
            case "\"":
                inString = true
                output.append(character)
            case "{":
                stack.append("}")
                output.append(character)
            case "[":
                stack.append("]")
                output.append(character)
            case "}", "]":
                guard stack.last == character else { continue } // stray closer: drop it
                stack.removeLast()
                output.append(character)
                if character == "}" && stack == ["}", "]"] { lastCompleteFact = output }
            default:
                output.append(character)
            }
        }

        var candidates: [String] = []
        var closed = output
        if inString {
            // The unterminated string swallowed the structural closers that followed it.
            while let last = closed.last, "}], \n\t\r".contains(last) { closed.removeLast() }
            closed.append("\"")
        }
        closed = closed.trimmingCharacters(in: .whitespacesAndNewlines)
        while closed.hasSuffix(",") { closed.removeLast() }
        if closed.hasSuffix(":") { closed += "null" }
        closed += String(stack.reversed())
        candidates.append(removeTrailingCommas(closed))

        if let lastCompleteFact {
            candidates.append(removeTrailingCommas(lastCompleteFact + "]}"))
        }
        return candidates
    }

    private static func removeTrailingCommas(_ json: String) -> String {
        json.replacingOccurrences(of: #",\s*([}\]])"#, with: "$1", options: .regularExpression)
    }

    // MARK: Validation

    /// Convenience: parse + validate. `nil` means the model output was unparseable (retry candidate).
    /// `userText` (the user's message) enables checks that need it, e.g. dropping "La persona se llama X"
    /// when the message names a relation.
    static func extract(from raw: String, userText: String? = nil) -> [MemoryFact]? {
        switch parse(raw) {
        case .invalid: return nil
        case .facts(let facts): return validateDetailed(facts, userText: userText).accepted
        }
    }

    /// Why a raw fact was discarded (logged so extraction failures are diagnosable).
    enum DropReason: String, Sendable, Error {
        case tooShort, rejectedContent, dangling, badType, assistantKey
        case tautology, restatesTopic, vagueRelation, duplicate, overCap
        // Gates that need the user's message (the model invented or garbled the fact):
        case vague, genericKey, hedgedMessage, languageMismatch, noFirstPerson, notAboutUser, ungrounded
        /// The user's message is a pure question: it can never state a durable fact.
        case questionMessage
    }

    static func validate(_ rawFacts: [RawMemoryFact], userText: String? = nil) -> [MemoryFact] {
        validateDetailed(rawFacts, userText: userText).accepted
    }

    static func validateDetailed(
        _ rawFacts: [RawMemoryFact], userText: String? = nil
    ) -> (accepted: [MemoryFact], dropped: [(raw: RawMemoryFact, reason: DropReason)]) {
        var accepted: [MemoryFact] = []
        var dropped: [(RawMemoryFact, DropReason)] = []
        var seenKeys = Set<String>()
        var seenContent = Set<String>()

        for raw in rawFacts {
            switch check(raw, userText: userText) {
            case .failure(let reason):
                dropped.append((raw, reason))
            case .success(let fact):
                guard seenKeys.insert(fact.topicKey).inserted,
                      seenContent.insert(MemoryTextRules.normalizeForComparison(fact.content)).inserted else {
                    dropped.append((raw, .duplicate))
                    continue
                }
                if accepted.count == maxFactsPerExchange {
                    dropped.append((raw, .overCap))
                    continue
                }
                accepted.append(fact)
            }
        }
        return (accepted, dropped)
    }

    static func validate(_ raw: RawMemoryFact, userText: String? = nil) -> MemoryFact? {
        if case .success(let fact) = check(raw, userText: userText) { return fact }
        return nil
    }

    private static func check(_ raw: RawMemoryFact, userText: String?) -> Result<MemoryFact, DropReason> {
        if let userText, MemoryExtractionPreFilter.isQuestionMessage(userText) { return .failure(.questionMessage) }
        let content = cleanContent(raw.content)
        guard content.count >= minimumContentLength,
              content.split(whereSeparator: \.isWhitespace).count >= 2 else { return .failure(.tooShort) }
        guard !isRejectedContent(content) else { return .failure(.rejectedContent) }
        guard !endsDangling(content) else { return .failure(.dangling) }
        guard !isTautology(content) else { return .failure(.tautology) }
        guard let type = resolveType(raw.type, topicKey: raw.topicKey) else { return .failure(.badType) }
        let key = canonicalTopicKey(raw.topicKey, type: type, content: content)
        guard !isAssistantKey(key) else { return .failure(.assistantKey) }
        guard !restatesOnlyTopic(content, key: key) else { return .failure(.restatesTopic) }
        if let userText, isVagueRelation(content), RuleBasedFactExtractor.containsRelationWord(userText) {
            return .failure(.vagueRelation)
        }
        if isVagueContent(content) { return .failure(.vague) }
        if isGenericKey(key) { return .failure(.genericKey) }
        if let userText, let reason = groundingFailure(content: content, type: type, userText: userText) {
            return .failure(reason)
        }
        return .success(MemoryFact(type: type, topicKey: key, content: content))
    }

    // MARK: Junk detectors

    private static let fillerWords: Set<String> = [
        "el", "la", "los", "las", "un", "una", "de", "del", "en", "al", "le", "se", "su", "sus", "es", "son", "usuario",
        "the", "a", "an", "of", "in", "is", "are", "user", "to",
    ]

    private static func contentWords(_ content: String) -> [String] {
        MemoryTextRules.normalizeFolded(content)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// "El perro es un perro": both sides of the copula say the same thing, or the content repeats one word.
    static func isTautology(_ content: String) -> Bool {
        let words = contentWords(content)
        for copula in ["es", "son", "is", "are"] {
            guard let at = words.firstIndex(of: copula) else { continue }
            let left = words[..<at].filter { !fillerWords.contains($0) }
            let right = words[(at + 1)...].filter { !fillerWords.contains($0) }
            if !left.isEmpty, left == right { return true }
        }
        let meaningful = words.filter { !fillerWords.contains($0) }
        return meaningful.count >= 2 && Set(meaningful).count == 1
    }

    private static let topicSynonyms: [String: Set<String>] = [
        "location": ["ubicacion", "lugar", "ciudad", "location"],
        "ubicacion": ["location", "lugar", "ubicacion"],
        "name": ["nombre", "name"], "nombre": ["name", "nombre"],
        "job": ["trabajo", "empleo", "work", "job"], "trabajo": ["job", "work", "empleo", "trabajo"],
        "project": ["proyecto", "project"], "proyecto": ["project", "proyecto"],
    ]

    /// Content that only restates its own topic_key ("project/location" -> "Project location").
    static func restatesOnlyTopic(_ content: String, key: String) -> Bool {
        if content.range(of: #"\b[A-Za-z]+/[A-Za-z]+\b"#, options: .regularExpression) != nil { return true }
        let keyWords = Set(key.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let expanded = keyWords.union(keyWords.flatMap { topicSynonyms[$0] ?? [] })
        let meaningful = contentWords(content).filter { !fillerWords.contains($0) }
        return !meaningful.isEmpty && meaningful.allSatisfy { expanded.contains($0) }
    }

    // MARK: Vague / ungrounded detectors

    private static let vagueContentPatterns = [
        #"\balgo\b"#, #"\balgun[ao]s?\b"#, "en particular", #"\bsomething\b"#, #"\bsomewhere\b"#,
        "no especifica", "no especific", "not specify", "does not specify", "doesn t specify",
        #"\bparece(n)?\b"#, #"\b(seems?|appears?)\b"#, #"\bprobablemente\b"#, #"\bprobably\b"#,
    ]

    /// "Al usuario le gusta algo en particular", "no parece que le gusta...": hedged filler, never a fact.
    static func isVagueContent(_ content: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(content)
        return vagueContentPatterns.contains { folded.range(of: $0, options: .regularExpression) != nil }
    }

    private static let genericKeyLeaves: Set<String> = [
        "thing", "things", "other-thing", "something", "stuff", "cosa", "cosas", "algo", "fact", "info", "information",
        "general", "other", "otro", "otra", "user", "usuario",
    ]

    static func isGenericKey(_ key: String) -> Bool {
        guard let leaf = key.split(separator: "/").last.map(String.init) else { return true }
        return genericKeyLeaves.contains(leaf) || leaf.hasPrefix("thing-") || leaf.hasPrefix("other-thing")
    }

    private static let spanishMarkers: Set<String> = [
        "el", "la", "los", "las", "un", "una", "de", "del", "que", "y", "en", "es", "soy", "me", "mi", "mis", "te", "tu", "no",
        "con", "por", "para", "como", "pero", "vivo", "trabajo", "tengo", "gusta", "gustan", "quiero", "porque", "muy", "mas",
        "hola", "gracias", "llamo", "odio", "amo", "este", "esta", "esto", "estoy", "usuario", "vive", "trabaja", "llama",
        "al", "le", "se", "su", "sus", "hay", "tiene", "prefiero", "encanta", "cuando", "donde", "sobre",
    ]
    private static let englishMarkers: Set<String> = [
        "the", "an", "of", "to", "is", "are", "am", "i", "im", "my", "me", "you", "your", "in", "on", "at", "with", "for",
        "but", "not", "do", "dont", "like", "love", "hate", "live", "work", "have", "has", "this", "that", "it", "what",
        "was", "were", "and", "user", "lives", "works", "likes", "loves", "prefers", "his", "her", "their", "name", "called",
        "really", "very", "can", "cant",
    ]

    private enum Language { case spanish, english }

    private static func guessLanguage(_ text: String) -> Language? {
        let words = MemoryTextRules.normalizeFolded(text).replacingOccurrences(of: "'", with: "")
            .split(whereSeparator: { !$0.isLetter }).map(String.init)
        let es = words.filter { spanishMarkers.contains($0) && !englishMarkers.contains($0) }.count
        let en = words.filter { englishMarkers.contains($0) && !spanishMarkers.contains($0) }.count
        if es >= en + 1 && es >= 1 && en == 0 { return .spanish }
        if en >= es + 1 && en >= 1 && es == 0 { return .english }
        return nil
    }

    private static let groundingStopwords: Set<String> = [
        "el", "la", "los", "las", "un", "una", "unos", "unas", "de", "del", "al", "en", "y", "o", "e", "u", "que", "se", "le",
        "les", "lo", "su", "sus", "mi", "mis", "es", "son", "esta", "estan", "ser", "fue", "era", "ha", "han", "tiene", "tienen",
        "usuario", "usuaria", "con", "por", "para", "sin", "sobre", "como", "mas", "muy", "the", "an", "of", "in", "on", "at",
        "to", "for", "with", "and", "or", "is", "are", "was", "has", "have", "his", "her", "their", "my", "user", "that", "this",
        "it", "its", "as", "by", "from", "gusta", "gustan", "encanta", "encantan", "vive", "viven", "trabaja", "trabajan",
        "llama", "llaman", "prefiere", "odia", "quiere", "likes", "loves", "lives", "works", "named", "called", "prefers",
        "hates", "dislikes", "does", "not", "estudia", "como", "come", "eats",
    ]

    private static func significantWords(_ text: String) -> [String] {
        MemoryTextRules.normalizeFolded(text)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 3 && !groundingStopwords.contains($0) }
    }

    /// Facts must come from the USER's message: reject hedged messages, wrong-language facts, non-identity facts
    /// from messages without any first-person marker, and facts sharing no content word with what the user said.
    private static func groundingFailure(content: String, type: MemoryFactType, userText: String) -> DropReason? {
        if RuleBasedFactExtractor.containsHedge(userText) { return .hedgedMessage }
        if let userLanguage = guessLanguage(userText), let contentLanguage = guessLanguage(content), userLanguage != contentLanguage {
            return .languageMismatch
        }
        if [.task, .event, .decision, .project].contains(type), !MemoryExtractionPreFilter.hasFirstPersonMarker(userText) {
            return .noFirstPerson
        }
        let contentFolded = MemoryTextRules.normalizeFolded(content)
        if contentFolded.range(of: #"\b(usuario|usuaria|user)\b"#, options: .regularExpression) == nil { return .notAboutUser }
        // At least half of the content words must come from what the user said (stem-tolerant); the rest is the
        // model's embellishment ("... está comportándose bien hoy").
        let userWords = significantWords(userText)
        let words = significantWords(content)
        guard !words.isEmpty else { return .ungrounded }
        let groundedCount = words.filter { word in
            userWords.contains { other in
                let shortest = min(word.count, other.count)
                if shortest <= 3 { return word == other }
                let length = min(5, shortest - 1)
                return word.prefix(length) == other.prefix(length)
            }
        }.count
        return groundedCount * 2 >= words.count ? nil : .ungrounded
    }

    /// "La persona se llama X" / "The person is called X": the relation was lost.
    static func isVagueRelation(_ content: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(content)
        return folded.range(of: #"^(la|una|el|un) persona (se llama|llamada|llamado|de nombre)\b"#, options: .regularExpression) != nil
            || folded.range(of: #"^(the|a) person (is )?(called|named)\b"#, options: .regularExpression) != nil
    }

    static func cleanContent(_ text: String) -> String {
        var cleaned = MemoryTextRules.stripPrivate(text)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’«» ").union(.whitespacesAndNewlines))
        if cleaned.count > maximumContentLength {
            cleaned = String(cleaned.prefix(maximumContentLength)).trimmingCharacters(in: .whitespaces)
        }
        return cleaned
    }

    private static let rejectedContentPatterns = [
        #"\bosko\b"#, "asistente", "assistant",
        #"\bno ha (dicho|compartido|mencionado|proporcionado|revelado|indicado|dado|contado|expresado|especificado|informado|aclarado)\b"#,
        #"\bno (sabe|sabemos|se sabe)\b"#, #"\bno conoce su\b"#, "desconoc", #"\bunknown\b"#, #"\bnot told\b"#,
        #"\b(has|have) not (said|told|shared|mentioned|provided|revealed)\b"#,
        #"\b(hasn|haven)'?t (said|told|shared|mentioned|provided)\b"#,
        #"\bdoes not know\b"#, #"\bdoesn'?t know\b"#,
    ]

    static func isRejectedContent(_ content: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(content)
        if rejectedContentPatterns.contains(where: { folded.range(of: $0, options: .regularExpression) != nil }) {
            return true
        }
        return MemoryTextRules.isPollutedObservation(content)
    }

    private static let danglingWords: Set<String> = [
        // Spanish articles, prepositions, conjunctions, clitics and incomplete verbs
        "el", "la", "los", "las", "un", "una", "unos", "unas", "de", "del", "al", "a", "en", "con", "por", "para",
        "y", "o", "e", "u", "que", "se", "le", "les", "me", "su", "sus", "mi", "es", "son", "era", "fue", "esta",
        "estan", "ha", "han", "ser", "tiene", "tienen", "vive", "viven", "trabaja", "trabajan", "llama", "llaman",
        "gusta", "gustan", "gusto", "odia", "ama", "prefiere", "quiere", "usa", "estudia", "habla", "toca", "juega",
        "como", "sobre", "desde", "hacia", "entre", "sin", "no",
        // English
        "the", "an", "of", "in", "on", "at", "to", "for", "with", "and", "or", "is", "are", "was", "has", "have",
        "his", "her", "their", "my", "lives", "works", "likes", "named", "called", "from", "by", "as", "that",
    ]

    static func endsDangling(_ content: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(content)
        let trimmed = folded.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        guard let last = trimmed.split(whereSeparator: { $0.isWhitespace }).last else { return true }
        return danglingWords.contains(String(last))
    }

    // MARK: Type + topic_key

    static func resolveType(_ rawType: String, topicKey: String?) -> MemoryFactType? {
        let normalized = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let type = MemoryFactType(rawValue: normalized) { return type }

        // Unknown/missing type: only recover when the topic_key makes the type unambiguous.
        let key = (topicKey ?? "").lowercased()
        if key.hasPrefix("user/preference") || key.hasPrefix("user/dislike") || key.hasPrefix("user/like") {
            return .preference
        }
        if key.hasPrefix("project/") { return .project }
        if key.hasPrefix("person/") { return .person }
        if key.hasPrefix("decision/") { return .decision }
        if key.hasPrefix("task/") { return .task }
        if key.hasPrefix("event/") { return .event }
        if key.hasPrefix("user/") { return .profile }
        return nil
    }

    private static let assistantRoots: Set<String> = ["assistant", "osko", "asistente"]

    static func isAssistantKey(_ key: String) -> Bool {
        guard let root = key.split(separator: "/").first else { return false }
        return assistantRoots.contains(String(root))
    }

    /// lowercase, ascii-folded, `[a-z0-9/_-]` only, at most 3 levels (first two + last when longer).
    /// Missing or empty keys are derived from the type and a slug of the content.
    static func canonicalTopicKey(_ raw: String?, type: MemoryFactType, content: String) -> String {
        var segments = (raw ?? "")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { sanitizeSegment(String($0)) }
            .filter { !$0.isEmpty }

        if segments.isEmpty {
            let slug = slug(from: content)
            segments = type.keyRoot + [slug.isEmpty ? "fact" : slug]
        } else if segments.count == 1 {
            segments = type.keyRoot + segments
        }
        if segments.count > 3 {
            segments = [segments[0], segments[1], segments[segments.count - 1]]
        }
        // One key family for likes AND dislikes: polarity lives in the content, so a changed mind upserts.
        if segments.count == 3, segments[0] == "user", ["dislike", "dislikes", "like", "likes"].contains(segments[1]) {
            segments[1] = "preference"
        }
        return segments.joined(separator: "/")
    }

    private static func sanitizeSegment(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let replaced = String(folded.map { character -> Character in
            (character.isASCII && (character.isLetter || character.isNumber)) || character == "_" || character == "-"
                ? character : "-"
        })
        let collapsed = replaced.replacingOccurrences(of: "-{2,}", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return String(collapsed.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    }

    private static let slugStopwords: Set<String> = [
        "el", "la", "los", "las", "un", "una", "de", "del", "al", "en", "y", "o", "que", "se", "su", "le", "usuario",
        "esta", "es", "the", "of", "and", "to", "is", "user", "a", "an", "in", "his", "her", "lives", "has", "have",
    ]

    static func slug(from content: String) -> String {
        let folded = MemoryTextRules.normalizeFolded(content)
        let tokens = folded
            .split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
            .map(String.init)
            .filter { !slugStopwords.contains($0) }
        return tokens.prefix(3).joined(separator: "-")
    }
}

// MARK: - Cheap pre-filter

/// Decides whether an exchange is worth a model call. It only skips OBVIOUS non-content; when in doubt it extracts.
nonisolated enum MemoryExtractionPreFilter {
    static let minimumLength = 12

    /// First-person markers (folded, apostrophes removed). Any hit means the user may be stating something.
    private static let firstPersonMarkers: Set<String> = [
        "yo", "me", "mi", "mis", "mio", "mia", "soy", "estoy", "tengo", "tuve", "tenia", "voy", "vivo", "trabajo",
        "hago", "hice", "uso", "quiero", "quisiera", "prefiero", "odio", "amo", "adoro", "detesto", "necesito",
        "estudio", "nos", "nuestro", "nuestra", "nuestros", "nuestras", "vamos", "estamos", "tenemos", "somos",
        "vivimos", "naci", "mude", "encanta", "creo", "pienso", "juego", "toco", "aprendo", "programo",
        "i", "im", "ive", "id", "my", "mine", "we", "our", "ours", "myself",
    ]

    private static let interrogatives: Set<String> = [
        "que", "quien", "quienes", "como", "cual", "cuales", "cuando", "donde", "cuanto", "cuanta", "cuantos",
        "who", "what", "how", "which", "when", "where", "why", "whose",
    ]

    private static let acknowledgements: Set<String> = [
        "hola", "holi", "buenas", "buenos", "dias", "tardes", "noches", "hey", "hi", "hello", "gracias", "thanks",
        "thank", "you", "ok", "okay", "okey", "vale", "dale", "listo", "si", "no", "bien", "genial", "perfecto",
        "claro", "entiendo", "bueno", "chao", "adios", "bye", "hasta", "luego", "pronto", "muchas", "mil", "por",
        "favor", "que", "tal", "como", "estas", "estás", "todo", "va", "cool", "nice", "great", "sure", "yes", "yeah",
        "xd", "lol", "wow", "uf", "ah", "oh", "mmm", "hm", "hmm", "igualmente", "de", "nada", "ya", "see", "later",
        "good", "morning", "night", "afternoon", "evening", "are", "how", "is", "it", "going", "up", "whats",
    ]

    /// True when the text contains a first-person marker (yo, me, mi, soy, tengo, I, my...).
    static func hasFirstPersonMarker(_ userText: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(MemoryTextRules.stripPrivate(userText))
            .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        return folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { firstPersonMarkers.contains(String($0)) }
    }

    private static let englishQuestionStarts = [
        "what", "who", "whom", "whose", "where", "when", "why", "how", "which", "do i", "does", "did i", "am i",
        "is it true", "can i", "will i", "have i", "would i", "should i", "are my", "is my",
    ]
    private static let spanishQuestionStarts = [
        "qué", "quién", "quiénes", "cuál", "cuáles", "cómo", "dónde", "cuándo", "cuánto", "cuánta", "cuántos",
        "por qué", "sabes si", "dime si", "es verdad que", "es cierto que", "será que",
    ]

    /// True when EVERY sentence of the message is a question (contains "?"/"¿", or starts with an interrogative or
    /// an "is it true / do I" pattern). A question never states a durable fact, so the LLM extractor must not run on
    /// it: "¿me gusta la remolacha?" once flipped a stored dislike. Mixed messages ("Vivo en Quito, ¿y tú?")
    /// are NOT pure questions. "me gusta la remolacha" without a question mark stays a statement.
    static func isQuestionMessage(_ userText: String) -> Bool {
        let text = MemoryTextRules.stripPrivate(userText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .letters) != nil else { return false }
        var segments: [String] = []
        var current = ""
        for character in text {
            if character == "¿", current.rangeOfCharacter(from: .letters) != nil {
                segments.append(current) // "Vivo en Quito, ¿y tú?": the statement part is not a question
                current = ""
            }
            current.append(character)
            if ".!?;\n…".contains(character) {
                segments.append(current)
                current = ""
            }
        }
        segments.append(current)
        var sawLetters = false
        for raw in segments {
            let segment = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard segment.rangeOfCharacter(from: .letters) != nil else { continue }
            sawLetters = true
            if segment.contains("?") || segment.contains("¿") { continue }
            let lowered = segment.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "¡\"'“«( "))
            let words = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).count
            guard words <= 10 else { return false }
            let starts = (englishQuestionStarts + spanishQuestionStarts).contains { start in
                lowered == start || lowered.hasPrefix(start + " ")
            }
            if !starts { return false }
        }
        return sawLetters
    }

    static func shouldExtract(from userText: String) -> Bool {
        let text = MemoryTextRules.stripPrivate(userText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .letters) != nil else { return false } // empty, emoji-only, digits

        let folded = MemoryTextRules.normalizeFolded(text).replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
        let tokens = folded
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !tokens.isEmpty else { return false }
        let hasMarker = tokens.contains(where: firstPersonMarkers.contains)

        if text.count < minimumLength && !(hasMarker && tokens.count >= 2) { return false }

        // Greetings / thanks / acknowledgements / laughter only.
        if tokens.allSatisfy({ acknowledgements.contains($0) || isLaughter($0) }) { return false }

        // Pure questions to the assistant: skip unless they also state something about the user.
        let startsWithInvertedQuestion = text.hasPrefix("¿")
        let hasInnerInvertedQuestion = text.dropFirst().contains("¿")
        let isQuestion = text.hasSuffix("?") || startsWithInvertedQuestion
        if isQuestion && !hasInnerInvertedQuestion {
            if !hasMarker { return false }
            if let first = tokens.first, interrogatives.contains(first), tokens.count <= 8 { return false }
        }
        return true
    }

    private static func isLaughter(_ token: String) -> Bool {
        token.range(of: #"^((ja|je|ji|jo|ha|he|hi)+|k{2,}|x+d+)$"#, options: .regularExpression) != nil
    }
}
