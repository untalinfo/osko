//
//  MemoryTextRules.swift
//  OSKO
//
//  Text normalization, pollution filtering and identity vocabulary shared by every memory backend.
//

import Foundation

/// Pure, stateless text rules shared by `OSKOMemoryManager` (JSON) and `SQLiteMemoryStore`.
nonisolated enum MemoryTextRules {
    static let identityQueryTerms: Set<String> = [
        // Spanish
        "nombre", "llamo", "llama", "soy", "identidad",
        "oscar", "usuario", "recuerdas", "gusto", "gustos",
        "preferencia", "preferencias", "prefiero", "vivo", "vive",
        "trabajo", "trabaja",
        // English
        "user", "name", "identity", "remember", "preference",
        "preferences", "prefer", "like", "likes", "live", "lives",
        "work", "works", "myself", "favorite", "favourite", "called",
    ]
    static let identityPhrases = [
        // Spanish
        "sobre mi", "sabes de mi", "quien soy", "como me llamo",
        "que recuerdas de mi", "acerca de mi",
        // English
        "about me", "know about me", "who am i", "what is my name",
        "whats my name", "what s my name", "do you remember me",
        "remember about me", "tell me about myself",
    ]
    /// Phrases (folded, punctuation-collapsed) where the user asks about OSKO itself ("quién eres",
    /// "how are you called", "what's your name"). These are NOT questions about the user's memory.
    static let assistantIdentityPhrases = [
        // Spanish
        "quien eres", "quien eres tu", "quien es osko", "quien sos", "quien sos vos", "que eres", "que sos",
        "que es osko", "como te llamas", "como te dicen", "como te llaman", "cual es tu nombre",
        "cual es tu nombre osko", "tu nombre", "eres osko", "sos osko", "presentate", "preséntate",
        "presentarte", "hablame de ti", "cuentame sobre ti", "cuentame de ti", "que eres tu",
        // English
        "who are you", "who r you", "who is osko", "what are you", "what is osko", "whats osko",
        "what s osko", "whats your name", "what s your name", "what is your name", "your name",
        "are you osko", "introduce yourself", "tell me about yourself", "what do they call you",
        "how are you called", "what should i call you",
    ]
    /// Phrases that explicitly ask about the USER (they win over assistant phrases in mixed questions).
    static let userIdentityPhrases = [
        "quien soy", "como me llamo", "cual es mi nombre", "mi nombre", "me llamo",
        "who am i", "my name", "what is my name", "whats my name", "what s my name",
    ]

    /// True when the prompt asks who/what OSKO is and does not also ask about the user.
    static func isAssistantIdentityQuery(collapsedQuery: String) -> Bool {
        guard assistantIdentityPhrases.contains(where: { containsWholePhrase(collapsedQuery, phrase: collapseWords(normalizeFolded($0))) }) else {
            return false
        }
        return !userIdentityPhrases.contains(where: { containsWholePhrase(collapsedQuery, phrase: $0) })
            && !identityPhrases.contains(where: { containsWholePhrase(collapsedQuery, phrase: $0) })
    }

    static let identityContentTerms: Set<String> = [
        // Spanish
        "nombre", "llama", "soy", "identidad", "usuario", "oscar",
        "preferencia", "prefiere", "gusta", "vive", "trabaja",
        // English
        "name", "called", "identity", "user", "prefer", "prefers",
        "preference", "preferences", "like", "likes", "love", "loves",
        "live", "lives", "work", "works", "favorite", "favourite",
    ]

    /// Query tokens that ask for the user's name ("como me llamo", "cual es mi nombre", "what's my name").
    static let nameQueryTerms: Set<String> = [
        "nombre", "llamo", "llamas", "llamar", "name", "called", "apodo", "nickname",
    ]
    /// Content tokens that state a name ("se llama Oscar", "name is Oscar"). Spanish verb forms
    /// ("llama") never overlap the query form ("llamo"), so this is a deliberate concept bridge.
    static let nameContentTerms: Set<String> = [
        "nombre", "llama", "llamo", "llaman", "llamar", "name", "named", "called", "apodo", "nickname",
    ]

    static func isPollutedObservation(_ content: String) -> Bool {
        let folded = normalizeFolded(content)
        let pollutedMarkers = [
            "contexto de memoria",
            "emotion:",
            "[emotion",
            "como modelo de lenguaje",
            "no estoy aqui para pensar por ti",
            "memorias recuperadas",
            "extractor de memoria",
            "extractor de datos",
            "el usuario se dirige a osko",
            "a osko no le gusta",
            "al usuario le gusta la ayuda",
            "al usuario le parece interesante la conversacion",
            "al usuario le gusta conversar",
            "el usuario esta hablando con una persona",
            "ansioso por compartir informacion",
            "parece estar en buen estado de animo",
            "prefiere la conversacion",
        ]
        return pollutedMarkers.contains { folded.contains($0) } || isNegativeKnowledge(folded)
    }

    /// "Absence" facts ("El usuario no ha compartido su nombre") are artifacts of the model answering
    /// "I don't know". Stored, they outrank the real fact on name queries and poison later answers.
    static func isNegativeKnowledge(_ folded: String) -> Bool {
        let markers = [
            "no ha compartido", "no ha dicho", "no ha mencionado", "no ha proporcionado",
            "no ha revelado", "no ha indicado", "no ha dado", "no comparte su", "no sabemos",
            "no se sabe", "se desconoce", "desconoce su", "no conoce su", "nombre desconocido",
            "has not shared", "hasn t shared", "hasnt shared", "has not mentioned",
            "has not said", "has not provided", "did not share", "didn t share",
            "unknown name", "name is unknown", "name unknown", "does not know",
        ]
        let collapsed = collapseWords(folded)
        return markers.contains { collapsed.contains($0) || folded.contains($0) }
    }

    /// Removes `<private>...</private>` spans (and an unclosed `<private>` through the end) so secrets are never persisted.
    static func stripPrivate(_ text: String) -> String {
        var result = text.replacingOccurrences(
            of: #"<private>[\s\S]*?</private>"#, with: " ", options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: #"<private>[\s\S]*$"#, with: " ", options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(of: "</private>", with: " ", options: .caseInsensitive)
        result = result.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeFolded(_ text: String) -> String {
        text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
    }

    static func normalizeForComparison(_ text: String) -> String {
        normalizeFolded(text)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"'¡¿“”‘’«»"))
    }

    static func collapseWords(_ normalizedText: String) -> String {
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return normalizedText
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func containsWholePhrase(_ collapsedQuery: String, phrase: String) -> Bool {
        guard !collapsedQuery.isEmpty else { return false }
        return " \(collapsedQuery) ".contains(" \(phrase) ")
    }

    static func tokenize(_ normalizedText: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var seen = Set<String>()
        var tokens: [String] = []
        for token in normalizedText.components(separatedBy: separators) {
            guard token.count > 2, seen.insert(token).inserted else { continue }
            tokens.append(token)
        }
        return tokens
    }

    /// True when `prompt` asks about the user's identity (name, preferences, "about me"...).
    static func isIdentityQuery(collapsedQuery: String, queryTokens: [String]) -> Bool {
        identityPhrases.contains(where: { containsWholePhrase(collapsedQuery, phrase: $0) })
            || queryTokens.contains(where: { identityQueryTerms.contains($0) })
    }

    static func isNameQuery(queryTokens: [String]) -> Bool {
        queryTokens.contains(where: { nameQueryTerms.contains($0) })
    }

    static let maxPromptContextLength = 1_500
    static let maxPromptLineLength = 300

    /// Makes retrieved memory text safe to splice into a chat-template system prompt: removes chat-template
    /// control tokens (`<|eot_id|>`, `<|start_header_id|>`...), `[EMOTION:...]` tags and control characters,
    /// collapses blank lines, and bounds line and total length.
    static func sanitizeForPrompt(_ text: String) -> String {
        var cleaned = text
            .replacingOccurrences(of: #"<\|[^|>\n]{0,64}\|>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[EMOTION:[^\]\n]*\]"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<|", with: " ")
            .replacingOccurrences(of: "|>", with: " ")
        cleaned = String(String.UnicodeScalarView(cleaned.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))

        var lines: [String] = []
        for rawLine in cleaned.components(separatedBy: .newlines) {
            let line = rawLine
                .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            lines.append(line.count > maxPromptLineLength ? String(line.prefix(maxPromptLineLength)) + "…" : line)
        }
        let joined = lines.joined(separator: "\n")
        let bounded = joined.count > maxPromptContextLength ? String(joined.prefix(maxPromptContextLength)) : joined
        return bounded.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
