//
//  MemoryContextComposer.swift
//  OSKO
//
//  Turns retrieved memory rows into the SHORT, query-ordered fact list shown to the 3B model.
//  A 3B model collapses (tag-only output, "I don't know", role confusion) when it is flooded with
//  loosely related facts, so this stage drops junk, merges near-duplicates, orders by what the
//  question is actually about and caps the list.
//

import Foundation

nonisolated enum MemoryContextComposer {
    /// Hard cap on facts shown to the model.
    static let maxFacts = 6

    struct Intent: Equatable {
        var dislike = false
        var like = false
        var name = false
        var identity = false
        /// The user talks about themselves ("me", "mi", "I", "my"...).
        var personal = false
        /// "what do you know about me" style: show the profile.
        var aboutMe = false
        /// "¿me gusta la remolacha?" / "do I like X?": a yes/no question about ONE specific item.
        var yesNoPreference = false
        /// Content words of the question that name the item ("remolacha").
        var itemTerms: [String] = []
        /// "¿en qué proyecto estoy trabajando?", "what am I building?"
        var project = false
        /// "¿qué decidí sobre el backend?", "what did I decide?"
        var decision = false
        /// Content words of a project/decision question ("backend") used to order matching facts first.
        var topicTerms: [String] = []
    }

    private static let projectQueryWords: Set<String> = [
        "proyecto", "proyectos", "construyendo", "trabajando", "desarrollando", "armando", "building", "project", "projects",
        "developing", "creating",
    ]
    private static let decisionQueryWords: Set<String> = [
        "decidi", "decidimos", "decision", "decisiones", "decisions", "decide", "decided", "elegi", "elegimos",
    ]
    private static let projectQueryPhrases = ["working on", "estoy haciendo", "estoy creando", "estoy programando"]

    /// (isProject, isDecision) for a folded, punctuation-collapsed question. Shared with the FTS query builder.
    static func projectDecisionIntent(collapsed: String) -> (project: Bool, decision: Bool) {
        let words = Set(collapsed.split(separator: " ").map(String.init))
        let project = !words.isDisjoint(with: projectQueryWords)
            || projectQueryPhrases.contains { MemoryTextRules.containsWholePhrase(collapsed, phrase: $0) }
        let decision = !words.isDisjoint(with: decisionQueryWords)
        return (project, decision)
    }

    /// Words that never name a specific item in a preference question.
    private static let genericPreferenceWords: Set<String> = [
        "gusta", "gustan", "gusto", "gustos", "gustaba", "agrada", "encanta", "encantan", "odio", "detesto", "prefiero",
        "favorito", "favorita", "comida", "comidas", "alimento", "alimentos", "cosa", "cosas", "algo", "mucho", "nada",
        "like", "likes", "love", "dislike", "hate", "food", "foods", "thing", "things", "favorite", "favourite",
        "prefer", "really", "don", "dont", "does", "doesn",
    ]

    // MARK: Intent

    static func intent(for prompt: String, isName: Bool, isIdentity: Bool) -> Intent {
        let collapsed = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(prompt))
        let words = Set(collapsed.split(separator: " ").map(String.init))
        func has(_ phrases: [String]) -> Bool {
            phrases.contains { MemoryTextRules.containsWholePhrase(collapsed, phrase: $0) }
        }

        var intent = Intent()
        intent.name = isName
        intent.identity = isIdentity
        intent.personal = !words.isDisjoint(with: ["me", "mi", "mis", "mio", "mia", "yo", "soy", "i", "my", "mine", "myself"])
        intent.dislike = has([
            "no me gusta", "no me gustan", "no me gustaba", "odio", "detesto", "no soporto", "no me agrada",
            "i dislike", "i hate", "i don t like", "i do not like", "i dont like", "don t i like", "do i dislike",
            "do i hate", "do i not like", "dont like", "dislike",
        ]) || words.contains("dislike") || words.contains("dislikes") || words.contains("odio")
        if !intent.dislike {
            intent.like = has([
                "me gusta", "me gustan", "me encanta", "me encantan", "mi favorito", "mi favorita", "prefiero",
                "i like", "i love", "do i like", "do i love", "my favorite", "my favourite", "i prefer",
            ])
        }
        if intent.like || intent.dislike {
            let terms = collapsed.split(separator: " ").map(String.init).filter {
                $0.count >= 4 && !MemoryQueryBuilder.stopwords.contains($0) && !genericPreferenceWords.contains($0)
            }
            intent.itemTerms = terms
            intent.yesNoPreference = !terms.isEmpty && MemoryExtractionPreFilter.isQuestionMessage(prompt)
        }
        let pd = projectDecisionIntent(collapsed: collapsed)
        // Only a QUESTION about projects/decisions retrieves them as an intent (statements fall back to FTS ranking).
        if MemoryExtractionPreFilter.isQuestionMessage(prompt) {
            intent.project = pd.project
            intent.decision = pd.decision
            if intent.project || intent.decision {
                intent.topicTerms = collapsed.split(separator: " ").map(String.init).filter {
                    $0.count >= 4 && !MemoryQueryBuilder.stopwords.contains($0) && !projectQueryWords.contains($0)
                        && !decisionQueryWords.contains($0) && !genericPreferenceWords.contains($0)
                        && !["sobre", "about", "estoy", "estoy", "proyecto", "decidi"].contains($0)
                }
            }
        }
        intent.aboutMe = has([
            "sobre mi", "de mi", "acerca de mi", "sabes de mi", "que sabes", "que recuerdas",
            "about me", "know about me", "remember about me", "tell me about myself", "what do you know",
        ])
        return intent
    }

    /// The user asks the assistant to recall something about himself ("¿a qué me dedico?", "where do I live?").
    /// Small talk and general questions are NOT recall questions.
    static func isRecallQuestion(_ prompt: String) -> Bool {
        let intent = intent(for: prompt, isName: false, isIdentity: false)
        if intent.dislike || intent.like || intent.aboutMe || intent.project || intent.decision { return true }
        let collapsed = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(prompt))
        let words = Set(collapsed.split(separator: " ").map(String.init))
        let nameAsk = !words.isDisjoint(with: ["llamo", "nombre", "name"]) && intent.personal
        let selfRecall = !words.isDisjoint(with: ["dedico", "vivo", "trabajo", "estudio", "naci", "tengo", "work", "live", "age", "old"])
        let isQuestion = prompt.contains("?") || prompt.contains("¿")
            || !words.isDisjoint(with: ["que", "cual", "donde", "cuando", "cuantos", "quien", "what", "where", "who", "when", "how"])
        return (intent.personal || selfRecall) && isQuestion && (nameAsk || selfRecall)
    }

    // MARK: Second-person rendering

    private static let secondPersonRules: [(pattern: String, template: String)] = [
        (#"^(?:el usuario|oscar) se llama (.+)$"#, "Te llamas $1"),
        (#"^(?:al usuario|a oscar) no le (gusta|gustan|agrada|agradan|encanta|encantan) (.+)$"#, "No te $1 $2"),
        (#"^(?:al usuario|a oscar) le (gusta|gustan|encanta|encantan|agrada|agradan) (.+)$"#, "Te $1 $2"),
        (#"^(?:el usuario|oscar) odia (.+)$"#, "Odias $1"),
        (#"^(?:el usuario|oscar) vive en (.+)$"#, "Vives en $1"),
        (#"^(?:el usuario|oscar) trabaja (.+)$"#, "Trabajas $1"),
        (#"^(?:el usuario|oscar) estudia (.+)$"#, "Estudias $1"),
        (#"^(?:el usuario|oscar) prefiere (.+)$"#, "Prefieres $1"),
        (#"^(?:el usuario|oscar) tiene (.+)$"#, "Tienes $1"),
        (#"^(?:el usuario|oscar) es (.+)$"#, "Eres $1"),
        (#"^el usuario está (construyendo|desarrollando|armando|creando|haciendo|diseñando|programando|montando|lanzando|trabajando) (.+)$"#, "Estás $1 $2"),
        (#"^el usuario decidió usar (.+)$"#, "Decidiste usar $1"),
        (#"^el (proyecto|juego|bot) del usuario se llama (.+)$"#, "Tu $1 se llama $2"),
        (#"^la (app|aplicación|startup) del usuario se llama (.+)$"#, "Tu $1 se llama $2"),
        (#"^the user is (building|developing|creating|making|designing|programming|working) (.+)$"#, "You are $1 $2"),
        (#"^the user decided to use (.+)$"#, "You decided to use $1"),
    ]

    /// Rewrites well-known third-person fact shapes to the second person ("El usuario se llama Oscar." ->
    /// "Te llamas Oscar."). A 3B model answers "¿cómo me llamo?" correctly when the fact already addresses the
    /// user; unknown shapes are returned unchanged.
    static func secondPerson(_ fact: String) -> String {
        let trimmed = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        for rule in secondPersonRules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                let rewritten = regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: rule.template)
                return secondPersonPossessives(rewritten)
            }
        }
        return trimmed
    }

    /// Yes/no question about one item ("¿me gusta la remolacha?", "do I like X?").
    static func isYesNoPreferenceQuestion(_ prompt: String) -> Bool {
        intent(for: prompt, isName: false, isIdentity: false).yesNoPreference
    }

    private static func foldedReply(_ reply: String) -> String {
        MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(CharacterEngine.parseResponse(reply).cleanText))
    }

    /// Does a yes/no reply agree with the polarity of the stored preference? A dislike answered with "sí / te gusta"
    /// (or a like answered with "no / no te gusta") is a contradiction; an answer with neither is also rejected.
    static func reply(_ reply: String, agreesWithPolarityOf fact: String) -> Bool {
        let text = foldedReply(reply)
        let words = text.split(separator: " ").map(String.init)
        guard let first = words.first else { return false }
        let evasive = ["no hay datos", "no hay informacion", "no tengo", "no se ", "no sabes", "no hay nada", "i don t know", "no data"]
            .contains { text.contains($0) }
        if evasive && !(text.contains("no te gust") || text.contains("no le gust")) { return false }
        let saysNo = first == "no" || text.contains("no te gust") || text.contains("no le gust") || text.contains("no es de tu agrado")
            || text.contains("don t like") || text.contains("do not like") || text.contains("you dislike")
        let saysYes = ["si", "yes", "claro", "efectivamente"].contains(first)
            || ((text.contains("te gusta") || text.contains("te gustan") || text.contains("te encanta") || text.contains("you like")) && !saysNo)
        if isNegativePreference(fact) { return saysNo && !saysYes }
        if isPositivePreference(fact) { return saysYes && !saysNo }
        return true
    }

    /// The question is answered by restating one stored fact (name, a like/dislike, a recall question).
    static func isDirectFactQuestion(_ prompt: String) -> Bool {
        let query = MemoryQueryBuilder.build(prompt: prompt)
        let intent = intent(for: prompt, isName: query.isName, isIdentity: query.isIdentity)
        return intent.name || intent.dislike || intent.like || intent.project || intent.decision || isRecallQuestion(prompt)
    }

    /// Words that carry the payload of a fact (not subject/verb scaffolding): folded, >= 5 letters.
    static func keyTerms(of fact: String) -> Set<String> {
        let scaffolding: Set<String> = ["construyendo", "desarrollando", "armando", "creando", "haciendo", "trabajando", "programando",
                                        "disenando", "montando", "lanzando", "decidio", "building", "developing", "creating", "making",
                                        "working", "designing", "decided", "proyecto", "usuario", "gusta", "gustan", "llama", "llamas", "llamo", "agrada", "encanta",
                                        "prefiere", "prefieres", "vive", "vives", "trabaja", "trabajas", "estudia"]
        let words = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(fact)).split(separator: " ").map(String.init)
        return Set(words.filter { $0.count >= 5 && !scaffolding.contains($0) })
    }

    /// True when `reply` mentions the payload of at least one fact (prefix match tolerates plurals/typos),
    /// or when no fact has a checkable payload.
    static func reply(_ reply: String, echoesAnyOf facts: [String]) -> Bool {
        let text = MemoryTextRules.normalizeFolded(CharacterEngine.parseResponse(reply).cleanText)
        let terms = facts.flatMap { keyTerms(of: $0) }
        guard !terms.isEmpty else { return true }
        return terms.contains { text.contains(String($0.prefix(max(5, $0.count - 2)))) }
    }

    // MARK: Unsupported elaboration guard

    /// Causal / elaboration markers (ES + EN) a 3B model uses to invent reasons the stored facts never state.
    static let causalMarkers: [String] = [
        "porque", "ya que", "debido a", "puesto que", "dado que", "gracias a", "asi que", "por lo que",
        "lo cual", "para que", "lo que te", ", lo que",
        "because", "since", "so that", "which is why", "due to", "which means", "as it ",
    ]

    /// Range of `marker` in `text` (case/diacritic-insensitive, whole-word at letter edges), starting at `from`.
    private static func markerRange(_ marker: String, in text: String, from: String.Index) -> Range<String.Index>? {
        var cursor = from
        while cursor < text.endIndex,
              let found = text.range(of: marker, options: [.caseInsensitive, .diacriticInsensitive], range: cursor..<text.endIndex) {
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : nil
            let after = found.upperBound < text.endIndex ? text[found.upperBound] : nil
            let startsWithLetter = marker.first?.isLetter ?? false
            let endsWithLetter = marker.last?.isLetter ?? false
            let startOK = !startsWithLetter || before == nil || !before!.isLetter
            let endOK = !endsWithLetter || after == nil || !after!.isLetter
            if startOK && endOK { return found }
            cursor = found.upperBound
        }
        return nil
    }

    /// Earliest causal marker in `reply` that the stored `facts` do not themselves contain.
    private static func firstUnsupportedMarker(in reply: String, facts: [String]) -> Range<String.Index>? {
        let factsText = facts.joined(separator: " ")
        var best: Range<String.Index>?
        for marker in causalMarkers {
            if markerRange(marker, in: factsText, from: factsText.startIndex) != nil { continue }
            guard let found = markerRange(marker, in: reply, from: reply.startIndex) else { continue }
            if best == nil || found.lowerBound < best!.lowerBound { best = found }
        }
        return best
    }

    /// True when the reply gives a reason / elaboration marker that is not in the stored facts.
    static func containsUnsupportedCausal(_ reply: String, facts: [String]) -> Bool {
        firstUnsupportedMarker(in: CharacterEngine.parseResponse(reply).cleanText, facts: facts) != nil
    }

    /// Deterministically removes every unsupported causal clause: cut from the marker to the end of its sentence.
    /// An `[EMOTION:x]` tag is preserved. If nothing is left, falls back to the first stored fact in second person.
    static func strippingUnsupportedCausal(_ reply: String, facts: [String]) -> String {
        var text = reply
        var guardCount = 0
        while guardCount < 8, let found = firstUnsupportedMarker(in: text, facts: facts) {
            guardCount += 1
            let stops: Set<Character> = [".", "!", "?", "\n", "["]
            let end = text[found.upperBound...].firstIndex(where: { stops.contains($0) }) ?? text.endIndex
            var prefix = String(text[..<found.lowerBound])
            while let last = prefix.last, last == " " || last == "," || last == ";" { prefix.removeLast() }
            var rest = String(text[end...])
            if !prefix.isEmpty, let last = prefix.last, !".!?".contains(last) {
                if let first = rest.first, ".!?".contains(first) { /* keep the sentence's own punctuation */ } else { prefix += "." }
            }
            if prefix.isEmpty, let first = rest.first, ".!?".contains(first) { rest.removeFirst() }
            text = prefix + (rest.first == "[" && !prefix.isEmpty ? " " : "") + rest
        }
        let cleaned = CharacterEngine.parseResponse(text).cleanText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty, let first = facts.first {
            let tag = text.range(of: "[EMOTION:").map { " " + String(text[$0.lowerBound...]) } ?? ""
            return secondPerson(first) + (secondPerson(first).hasSuffix(".") ? "" : ".") + tag
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "para su backend" / "para mi hermano" inside a rewritten fact now addresses the user: "tu".
    private static func secondPersonPossessives(_ text: String) -> String {
        var out = " " + text + " "
        for (from, to) in [(" su ", " tu "), (" sus ", " tus "), (" mi ", " tu "), (" mis ", " tus "), (" their ", " your "), (" my ", " your ")] {
            out = out.replacingOccurrences(of: from, with: to)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Fact classification

    /// Subject-free canonical form used for junk detection and near-duplicate merging.
    static func canonical(_ content: String) -> String {
        var text = " " + MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content)) + " "
        for subject in [" al usuario ", " del usuario ", " el usuario ", " the user s ", " the user ", " a oscar ", " de oscar ", " oscar "] {
            text = text.replacingOccurrences(of: subject, with: " ")
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Tautologies and non-facts that only add noise ("El usuario es un usuario humano", "es hombre").
    static func isJunk(_ content: String) -> Bool {
        let canon = canonical(content)
        if canon.isEmpty || canon.split(separator: " ").count < 2 { return true }
        let junkPhrases = [
            "es un usuario", "es una persona", "es humano", "es un humano", "es un ser humano", "es hombre",
            "es mujer", "is a user", "is a human", "is a person", "is human",
        ]
        return junkPhrases.contains { canon == $0 || canon.hasPrefix($0 + " ") || canon.hasSuffix(" " + $0) || canon.contains(" " + $0 + " ") }
    }

    static func isNegativePreference(_ content: String) -> Bool {
        let folded = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content))
        return ["no le gusta", "no le gustan", "no le agrada", "odia", "detesta", "no soporta", "no le gustaba",
                "does not like", "doesn t like", "dislikes", "hates", "don t like", "do not like"]
            .contains { folded.contains($0) }
    }

    static func isPositivePreference(_ content: String) -> Bool {
        guard !isNegativePreference(content) else { return false }
        let folded = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content))
        return ["le gusta", "le gustan", "le encanta", "le encantan", "ama ", "adora", "prefiere", "es fan de",
                " likes ", " loves ", " prefers ", "favorite", "favourite", "enjoys"]
            .contains { (" " + folded + " ").contains($0) }
    }

    static func isProjectFact(_ content: String) -> Bool {
        let folded = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content))
        return ["esta construyendo", "esta desarrollando", "esta armando", "esta creando", "esta haciendo", "esta trabajando en",
                "esta programando", "esta disenando", "esta montando", "esta lanzando", "proyecto del usuario se llama",
                "app del usuario se llama", "is building", "is developing", "is creating", "is making", "is designing",
                "is working on", "is programming", "s project is called", "s app is called"]
            .contains { folded.contains($0) }
    }

    static func isDecisionFact(_ content: String) -> Bool {
        let folded = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content))
        return folded.contains("decidio usar") || folded.contains("decided to use") || folded.contains("decidio ")
    }

    static func isNameFact(_ content: String) -> Bool {
        let tokens = Set(MemoryTextRules.tokenize(MemoryTextRules.normalizeFolded(content)))
        return !tokens.isDisjoint(with: MemoryTextRules.nameContentTerms)
    }

    /// Same fact modulo subject wording or a one-character typo ("remolacha" / "remolacga").
    static func isNearDuplicate(_ a: String, _ b: String) -> Bool {
        let x = canonical(a), y = canonical(b)
        if x == y { return true }
        // Typo twin: identical word by word except ONE long (>= 6 chars) word that is one edit away
        // ("remolacha" / "remolacga"). Short words and numbers ("numero 1" / "numero 2") are never merged.
        let xs = x.split(separator: " ").map(String.init), ys = y.split(separator: " ").map(String.init)
        guard xs.count == ys.count else { return false }
        let diffs = zip(xs, ys).filter { $0 != $1 }
        guard diffs.count == 1, let (a, b) = diffs.first else { return false }
        return a.count >= 6 && b.count >= 6 && SQLiteMemoryStore.withinEditDistanceOne(a, b)
    }

    // MARK: Compose

    /// - Parameters:
    ///   - ranked: FTS-matched facts, best first (may include profile facts).
    ///   - profile: always-on profile facts, newest first.
    static func compose(prompt: String, intent: Intent, ranked: [String], profile: [String]) -> [String] {
        func clean(_ facts: [String]) -> [String] {
            var out: [String] = []
            for fact in facts where !isJunk(fact) && !out.contains(where: { isNearDuplicate($0, fact) }) {
                out.append(fact)
            }
            return out
        }
        let rankedFacts = clean(ranked)
        let profileFacts = clean(profile)
        var pool = clean(profileFacts + rankedFacts)

        if intent.project || intent.decision {
            // Stored projects / decisions first; the ones that mention the asked topic ("backend") lead.
            let matching: [String] = pool.filter { intent.decision ? isDecisionFact($0) : isProjectFact($0) }
            func overlap(_ fact: String) -> Int {
                let folded = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(fact))
                var count = 0
                for term in intent.topicTerms where folded.contains(String(term.prefix(max(4, term.count - 2)))) { count += 1 }
                return count
            }
            let scored: [(offset: Int, element: String, score: Int)] = matching.enumerated().map { ($0.offset, $0.element, overlap($0.element)) }
            let ordered = scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }.map { $0.element }
            return Array(ordered.prefix(3))
        }
        if intent.yesNoPreference {
            // A yes/no question about one item: the stored preference for THAT item, whatever its polarity,
            // goes first (and alone); without one the honest answer is "I don't know".
            let matches = pool.filter { fact in
                let folded = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(fact))
                return (isNegativePreference(fact) || isPositivePreference(fact))
                    && intent.itemTerms.contains { folded.contains(String($0.prefix(max(4, $0.count - 2)))) }
            }
            return Array(matches.prefix(2))
        }
        if intent.dislike {
            // Only dislikes answer a dislike question; showing likes makes a 3B model answer wrongly.
            return Array(pool.filter(isNegativePreference).prefix(maxFacts))
        }
        if intent.like {
            return Array(pool.filter(isPositivePreference).prefix(maxFacts))
        }
        if intent.name {
            let names = pool.filter(isNameFact)
            if !names.isEmpty { return Array(names.prefix(1)) }
        }
        if intent.identity || intent.aboutMe {
            // Profile first (names before the rest), then whatever else matched.
            let names = pool.filter(isNameFact)
            pool = names + pool.filter { !isNameFact($0) }
            return Array(pool.prefix(maxFacts))
        }

        // Generic: only facts that actually matched the question. Profile facts that did not match are
        // NOT injected for unrelated chatter (they get regurgitated).
        return Array(rankedFacts.prefix(intent.personal ? maxFacts : SQLiteMemoryStore.maxRetrievedItems))
    }
}
