//
//  SQLiteMemoryStore.swift
//  OSKO
//
//  SQLite + FTS5 backed memory store (Phase 1 of the memory redesign).
//

import CryptoKit
import Foundation
import os
import SQLite3

// MARK: - Query builder

nonisolated struct MemoryQuery: Equatable, Sendable {
    /// FTS5 MATCH expression (every token quoted). Empty when nothing searchable remains.
    let match: String
    let isIdentity: Bool
    let isName: Bool
    /// The user asks who/what OSKO is. Never matches user facts: the answer comes from the character, not memory.
    var isAssistantIdentity: Bool = false
}

/// Turns free user text into a safe FTS5 expression:
/// fold accents/case -> split on non-letters -> drop ES+EN stopwords and tokens < 3 chars ->
/// keep the first 4 characters -> `"pref"*` -> join with OR.
nonisolated enum MemoryQueryBuilder {
    static let prefixLength = 4
    static let minimumTokenLength = 3

    static let stopwords: Set<String> = [
        // Spanish
        "para", "por", "con", "una", "uno", "unos", "unas", "los", "las", "del", "que", "como",
        "cual", "cuales", "donde", "cuando", "quien", "quienes", "cuanto", "cuantos", "esto", "esta",
        "este", "estos", "estas", "esos", "esas", "eso", "mis", "tus", "sus", "nos", "les", "pero",
        "sobre", "muy", "mas", "sin", "hay", "fue", "son", "soy", "eres", "estoy", "tengo", "tienes",
        "puedes", "puedo", "sabes", "dime", "dices", "hola", "favor", "tambien", "ser", "tiene",
        "ese", "mio", "mia", "tuyo", "tuya", "algo", "todo", "todos", "nada", "cada", "entre",
        // English
        "the", "and", "for", "with", "what", "whats", "who", "whom", "how", "why", "when", "where",
        "which", "are", "was", "were", "you", "your", "yours", "can", "could", "would", "should",
        "did", "does", "this", "that", "these", "those", "have", "has", "had", "not", "about",
        "from", "into", "tell", "know", "any", "all", "but", "its", "our", "his", "her", "they",
        "them", "there", "here", "just", "been", "will", "also", "than", "then", "some", "mine",
    ]

    static func build(prompt: String) -> MemoryQuery {
        let folded = MemoryTextRules.normalizeFolded(prompt)
        let collapsed = MemoryTextRules.collapseWords(folded)
        if MemoryTextRules.isAssistantIdentityQuery(collapsedQuery: collapsed) {
            return MemoryQuery(match: "", isIdentity: false, isName: false, isAssistantIdentity: true)
        }
        let identityTokens = MemoryTextRules.tokenize(folded)
        let isIdentity = MemoryTextRules.isIdentityQuery(collapsedQuery: collapsed, queryTokens: identityTokens)
        let isName = MemoryTextRules.isNameQuery(queryTokens: identityTokens)

        var prefixes = prefixes(from: folded)
        var seen = Set(prefixes)

        // Concept bridges: "como me llamo" must reach "se llama Oscar"; "who am I" has no content words at all.
        var bridge: [String] = []
        // "¿en qué proyecto estoy trabajando?" must reach "está construyendo una app...": add the verb stems.
        let pd = MemoryContextComposer.projectDecisionIntent(collapsed: collapsed)
        if pd.project { bridge += ["construyendo", "desarrollando", "armando", "creando", "haciendo", "trabajando", "programando", "disenando", "building", "developing", "working", "creating", "making", "proyecto", "project"] }
        if pd.decision { bridge += ["decidio", "decided"] }
        if isName || isIdentity { bridge += MemoryTextRules.nameContentTerms.sorted() }
        if isIdentity { bridge += MemoryTextRules.identityContentTerms.sorted() }
        for term in bridge {
            let prefix = String(term.prefix(prefixLength))
            if seen.insert(prefix).inserted { prefixes.append(prefix) }
        }

        return MemoryQuery(match: matchExpression(prefixes), isIdentity: isIdentity, isName: isName)
    }

    /// Searchable 4-char prefixes of `text` (already folded), order-preserving and de-duplicated.
    static func prefixes(from foldedText: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        var current = ""
        func flush() {
            defer { current = "" }
            guard current.count >= minimumTokenLength, !stopwords.contains(current) else { return }
            let prefix = String(current.prefix(prefixLength))
            if seen.insert(prefix).inserted { result.append(prefix) }
        }
        for character in foldedText {
            if character.isLetter {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return result
    }

    static func matchExpression(_ prefixes: [String]) -> String {
        prefixes
            .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
            .joined(separator: " OR ")
    }

    /// Convenience used by tests: the FTS expression for a prompt.
    static func ftsQuery(for prompt: String) -> String {
        build(prompt: prompt).match
    }
}

// MARK: - Thin SQLite wrapper

nonisolated struct SQLiteFailure: Error, CustomStringConvertible {
    let code: Int32
    let message: String
    var description: String { "SQLite error \(code): \(message)" }

    /// Errors that mean the file itself is unusable (as opposed to busy/locked/readonly).
    var indicatesCorruption: Bool {
        let primary = code & 0xFF
        return primary == SQLITE_NOTADB || primary == SQLITE_CORRUPT
    }
}

nonisolated enum SQLiteValue {
    case int(Int64)
    case double(Double)
    case text(String)
    case null
}

nonisolated struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    func text(_ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: pointer)
    }
    func optionalDouble(_ column: Int32) -> Double? { isNull(column) ? nil : double(column) }
    func optionalText(_ column: Int32) -> String? { isNull(column) ? nil : text(column) }
}

/// Owns one `sqlite3*`. Not thread-safe by itself: only used from inside `SQLiteMemoryStore`'s actor.
nonisolated final class SQLiteConnection {
    private var handle: OpaquePointer?

    init(path: String) throws {
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let opened { sqlite3_close(opened) }
            throw SQLiteFailure(code: result, message: message)
        }
        handle = opened
        sqlite3_busy_timeout(opened, 5000)
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        if result != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(errorPointer)
            throw SQLiteFailure(code: result, message: message)
        }
    }

    func run(_ sql: String, _ binds: [SQLiteValue] = []) throws {
        _ = try rows(sql, binds) { _ in () }
    }

    @discardableResult
    func rows<T>(_ sql: String, _ binds: [SQLiteValue] = [], map: (SQLiteRow) -> T) throws -> [T] {
        var statement: OpaquePointer?
        var result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw failure(result)
        }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in binds.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let number): result = sqlite3_bind_int64(statement, index, number)
            case .double(let number): result = sqlite3_bind_double(statement, index, number)
            case .text(let string): result = sqlite3_bind_text(statement, index, string, -1, transient)
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw failure(result) }
        }

        var output: [T] = []
        while true {
            result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                output.append(map(SQLiteRow(statement: statement)))
            } else if result == SQLITE_DONE {
                return output
            } else {
                throw failure(result)
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func failure(_ code: Int32) -> SQLiteFailure {
        SQLiteFailure(code: sqlite3_extended_errcode(handle) == 0 ? code : sqlite3_extended_errcode(handle),
                      message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "no handle")
    }
}

// MARK: - Store

/// Persistent observation store backed by system SQLite (WAL) with an FTS5 external-content index.
/// Isolated to its own actor so disk I/O never blocks the main actor. Construction does no I/O;
/// the database is opened lazily on first use (or `warmUp()`).
actor SQLiteMemoryStore: OSKOMemoryManaging {
    nonisolated struct Draft: Sendable {
        var content: String
        var tags: [String] = []
        var type: String = "profile"
        var title: String = ""
        var topicKey: String?
        var scope: String = "profile"
        var pinned: Bool = false
        var importance: Int = 0
        /// Informational only: when the fact should be re-confirmed. Defaults by type (see `defaultReviewInterval`).
        var reviewAfter: Date?
    }

    nonisolated enum SaveOutcome: Equatable, Sendable {
        case inserted(id: Int64)
        /// Same `topic_key` (+scope) already existed: the row was rewritten in place; `revision` is the new count.
        case updated(id: Int64, revision: Int)
        case duplicate(id: Int64)
        case rejected
    }

    /// A previous content of an observation, snapshotted right before an upsert overwrote it.
    nonisolated struct Version: Sendable, Equatable {
        let content: String
        let title: String
        let revisedAt: Date
    }

    nonisolated struct Record: Sendable, Equatable {
        let id: Int64
        let type: String
        let title: String
        let content: String
        let topicKey: String?
        let scope: String
        let pinned: Bool
        let importance: Int
        let revisionCount: Int
        let duplicateCount: Int
        let tags: [String]
        let createdAt: Date
        let updatedAt: Date
        let lastSeenAt: Date?
        let deletedAt: Date?
        let reviewAfter: Date?
    }

    nonisolated static let defaultMaxObservations = 500
    nonisolated static let databaseFileName = "osko_memory.sqlite"
    nonisolated static let legacyFileName = "osko_memory.json"
    nonisolated static let maxRetrievedItems = 5
    /// Always-on profile section: durable `user/` and `person/` facts (plus pinned) injected regardless of FTS rank.
    nonisolated static let maxProfileItems = 12
    nonisolated static let maxProfileCharacters = 900
    nonisolated static let maxTotalRetrievedItems = 14
    nonisolated private static let schemaVersion: Int32 = 2
    nonisolated private static let candidateLimit = 200

    private let logger = Logger(subsystem: "com.infodev.OSKO", category: "SQLiteMemory")
    private let directory: URL
    private let maxObservations: Int
    private var connection: SQLiteConnection?
    private var isPrepared = false

    init(directory: URL? = nil, maxObservations: Int = SQLiteMemoryStore.defaultMaxObservations) {
        self.directory = directory ?? OSKOMemoryManager.defaultStorageDirectory()
        self.maxObservations = max(1, maxObservations)
    }

    nonisolated var databaseURL: URL { directory.appendingPathComponent(Self.databaseFileName) }
    nonisolated var legacyURL: URL { directory.appendingPathComponent(Self.legacyFileName) }

    // MARK: OSKOMemoryManaging

    func warmUp() {
        ensureReady()
    }

    func saveObservation(content: String, tags: [String] = []) {
        _ = save(Draft(content: content, tags: tags))
    }

    func saveFact(_ fact: MemoryFact) {
        // Likes and dislikes share ONE key family (`user/preference/<slug>`, polarity in the content) so a changed
        // mind upserts. Rows saved under the legacy `user/dislike|like/<slug>` families are retired here.
        if fact.topicKey.hasPrefix("user/preference/"), let slug = fact.topicKey.split(separator: "/").last {
            for legacy in ["user/dislike/", "user/like/"] { _ = forget(topicKey: legacy + slug) }
            retireTypoTwins(of: fact, slug: String(slug))
        }
        let leaf = fact.topicKey.split(separator: "/").suffix(2).joined(separator: " ")
        save(Draft(
            content: fact.content,
            type: fact.type.rawValue,
            title: leaf.replacingOccurrences(of: "-", with: " "),
            topicKey: fact.topicKey,
            scope: fact.type.scope
        ))
    }

    func contradictsStoredPreference(_ fact: MemoryFact) -> Bool {
        ensureReady()
        guard let connection, fact.topicKey.hasPrefix("user/preference/"),
              let slug = fact.topicKey.split(separator: "/").last.map(String.init) else { return false }
        let incomingNegative = MemoryContextComposer.isNegativePreference(fact.content)
        guard incomingNegative || MemoryContextComposer.isPositivePreference(fact.content) else { return false }
        let rows = (try? connection.rows(
            "SELECT topic_key, content FROM observations WHERE deleted_at IS NULL AND (substr(topic_key, 1, 16) = 'user/preference/' OR substr(topic_key, 1, 13) = 'user/dislike/' OR substr(topic_key, 1, 10) = 'user/like/')"
        ) { (key: $0.text(0), content: $0.text(1)) }) ?? []
        for row in rows {
            guard let other = row.key.split(separator: "/").last.map(String.init),
                  other == slug || (slug.count >= 5 && other.count >= 5 && Self.withinEditDistanceOne(other, slug)) else { continue }
            let storedNegative = MemoryContextComposer.isNegativePreference(row.content) || row.key.hasPrefix("user/dislike/")
            let storedPositive = MemoryContextComposer.isPositivePreference(row.content) || row.key.hasPrefix("user/like/")
            if (incomingNegative && storedPositive && !storedNegative) || (!incomingNegative && storedNegative && !storedPositive) {
                return true
            }
        }
        return false
    }

    /// Conservative near-duplicate guard: a live `user/preference/<other>` row whose slug is within edit distance 1
    /// of `slug` (both >= 5 chars) and has the same polarity is a typo twin of the incoming fact; it is retired
    /// so the new row supersedes it.
    private func retireTypoTwins(of fact: MemoryFact, slug: String) {
        guard slug.count >= 5, let connection else { return }
        let prefix = "user/preference/"
        let rows = (try? connection.rows(
            "SELECT id, topic_key, content FROM observations WHERE deleted_at IS NULL AND substr(topic_key, 1, ?1) = ?2",
            [.int(Int64(prefix.count)), .text(prefix)]
        ) { (id: $0.int(0), key: $0.text(1), content: $0.text(2)) }) ?? []
        let polarity = Self.isNegative(fact.content)
        for row in rows where row.key != fact.topicKey {
            let other = String(row.key.dropFirst(prefix.count))
            guard other.count >= 5, !other.contains("/"),
                  Self.isNegative(row.content) == polarity,
                  Self.withinEditDistanceOne(other, slug) else { continue }
            softDelete(id: row.id)
        }
    }

    nonisolated private static func isNegative(_ content: String) -> Bool {
        let folded = MemoryTextRules.normalizeFolded(content)
        return folded.contains("no le ") || folded.contains("odia") || folded.contains("detesta")
    }

    nonisolated static func withinEditDistanceOne(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= 1, x != y else { return false }
        var i = 0
        while i < x.count, i < y.count, x[i] == y[i] { i += 1 }
        if x.count == y.count { return Array(x[(i + 1)...]) == Array(y[(i + 1)...]) } // substitution
        let (long, short) = x.count > y.count ? (x, y) : (y, x)
        return Array(long[(i + 1)...]) == Array(short[i...]) // insertion / deletion
    }

    /// Live durable facts (`user/`, `person/`, or pinned) with a non-empty topic_key, newest first, under the caps.
    private func profileFacts(connection: SQLiteConnection) -> [String] {
        let rows = (try? connection.rows("""
            SELECT content FROM observations
            WHERE deleted_at IS NULL AND topic_key IS NOT NULL AND topic_key != ''
              AND (substr(topic_key, 1, 5) = 'user/' OR substr(topic_key, 1, 7) = 'person/' OR pinned != 0)
            ORDER BY updated_at DESC, id DESC
            LIMIT ?1
            """, [.int(Int64(Self.maxProfileItems))]) { $0.text(0) }) ?? []
        var result: [String] = []
        var used = 0
        for content in rows {
            if used + content.count > Self.maxProfileCharacters, !result.isEmpty { break }
            result.append(content)
            used += content.count
        }
        return result
    }

    func retrieveRelevantMemories(for prompt: String) -> String {
        ensureReady()
        guard let connection else { return "" }

        let query = MemoryQueryBuilder.build(prompt: prompt)
        guard !query.match.isEmpty else { return "" }

        struct Candidate {
            let content: String
            let score: Double
            let lastSeen: Double
        }

        let now = Date().timeIntervalSince1970
        let sql = """
            SELECT o.content, o.tags, o.pinned, o.importance,
                   COALESCE(o.last_seen_at, o.created_at),
                   bm25(observations_fts, 3.0, 5.0, 1.0, 1.0)
            FROM observations_fts
            JOIN observations o ON o.id = observations_fts.rowid
            WHERE observations_fts MATCH ?1 AND o.deleted_at IS NULL
            ORDER BY bm25(observations_fts, 3.0, 5.0, 1.0, 1.0)
            LIMIT ?2
            """

        let candidates: [Candidate]
        do {
            candidates = try connection.rows(sql, [.text(query.match), .int(Int64(Self.candidateLimit))]) { row in
                let content = row.text(0)
                let tags = row.text(1)
                let pinned = row.int(2) != 0
                let importance = Double(row.int(3))
                let lastSeen = row.double(4)
                let relevance = -row.double(5) // bm25() is negative; larger is better after negation

                let ageDays = max(0, now - lastSeen) / 86_400
                var score = relevance
                score += pinned ? 2.0 : 0
                score += importance * 0.5
                score += pow(0.5, ageDays / 30) // recency in (0, 1]

                let tokens = Set(MemoryTextRules.tokenize(MemoryTextRules.normalizeFolded(content + " " + tags)))
                if tokens.contains(where: { MemoryTextRules.nameContentTerms.contains($0) }) {
                    if query.isName {
                        score += 100
                    } else if query.isIdentity {
                        score += 50
                    }
                }
                return Candidate(content: content, score: score, lastSeen: lastSeen)
            }
        } catch {
            logger.error("Retrieval failed: \(String(describing: error), privacy: .public)")
            return ""
        }

        let profile = profileFacts(connection: connection)
        let ranked = candidates
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.lastSeen > $1.lastSeen }
            .map(\.content)
        let intent = MemoryContextComposer.intent(for: prompt, isName: query.isName, isIdentity: query.isIdentity)
        let top = MemoryContextComposer.compose(prompt: prompt, intent: intent, ranked: ranked, profile: profile)

        guard !top.isEmpty else { return "" }
        logger.debug("Retrieved \(top.count, privacy: .public) relevant memories")
        return "MEMORIAS RECUPERADAS:\n- " + top.joined(separator: "\n- ")
    }

    // MARK: Rich API (used by later phases and tests)

    @discardableResult
    func save(_ draft: Draft) -> SaveOutcome {
        ensureReady()
        guard let connection else { return .rejected }
        do {
            return try connection.transaction {
                try insertLocked(draft, now: Date(), connection: connection)
            }
        } catch {
            logger.error("Save failed: \(String(describing: error), privacy: .public)")
            return .rejected
        }
    }

    /// Soft delete: the row stays in the table but is invisible to every read.
    func softDelete(id: Int64) {
        ensureReady()
        let now = Date().timeIntervalSince1970
        try? connection?.run(
            "UPDATE observations SET deleted_at = ?1, updated_at = ?1 WHERE id = ?2 AND deleted_at IS NULL",
            [.double(now), .int(id)]
        )
    }

    /// Soft-deletes every live observation whose content or topic_key contains `text` (accent/case-insensitive).
    /// Returns how many rows were hidden. Queries shorter than 3 characters are ignored (too destructive).
    @discardableResult
    func forget(matching text: String) -> Int {
        ensureReady()
        let needle = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(text))
        guard needle.count >= 3, let connection else { return 0 }
        let candidates = (try? connection.rows(
            "SELECT id, content, COALESCE(topic_key, '') FROM observations WHERE deleted_at IS NULL"
        ) { ($0.int(0), $0.text(1), $0.text(2)) }) ?? []
        var forgotten = 0
        for (id, content, topicKey) in candidates {
            let haystack = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content + " " + topicKey))
            if haystack.contains(needle) {
                softDelete(id: id)
                forgotten += 1
            }
        }
        return forgotten
    }

    /// Soft-deletes the live observation stored under `topicKey` (any scope). Returns how many rows were hidden.
    @discardableResult
    func forget(topicKey: String) -> Int {
        ensureReady()
        guard let connection else { return 0 }
        let ids = (try? connection.rows(
            "SELECT id FROM observations WHERE topic_key = ?1 AND deleted_at IS NULL", [.text(topicKey)]
        ) { $0.int(0) }) ?? []
        ids.forEach { softDelete(id: $0) }
        return ids.count
    }

    /// Previous contents of an observation, oldest first.
    func history(id: Int64) -> [Version] {
        ensureReady()
        guard let connection else { return [] }
        return (try? connection.rows(
            "SELECT content, title, revised_at FROM observation_versions WHERE observation_id = ?1 ORDER BY id",
            [.int(id)]
        ) { Version(content: $0.text(0), title: $0.text(1), revisedAt: Date(timeIntervalSince1970: $0.double(2))) }) ?? []
    }

    func setPinned(id: Int64, pinned: Bool) {
        ensureReady()
        try? connection?.run(
            "UPDATE observations SET pinned = ?1, updated_at = ?2 WHERE id = ?3",
            [.int(pinned ? 1 : 0), .double(Date().timeIntervalSince1970), .int(id)]
        )
    }

    func records(includeDeleted: Bool = false) -> [Record] {
        ensureReady()
        guard let connection else { return [] }
        let filter = includeDeleted ? "" : "WHERE deleted_at IS NULL"
        let sql = """
            SELECT id, type, title, content, topic_key, scope, pinned, importance, revision_count,
                   duplicate_count, tags, last_seen_at, created_at, updated_at, deleted_at, review_after
            FROM observations \(filter) ORDER BY id
            """
        let rows = try? connection.rows(sql) { row in
            Record(
                id: row.int(0), type: row.text(1), title: row.text(2), content: row.text(3),
                topicKey: row.optionalText(4), scope: row.text(5), pinned: row.int(6) != 0,
                importance: Int(row.int(7)), revisionCount: Int(row.int(8)), duplicateCount: Int(row.int(9)),
                tags: row.text(10).split(separator: ",").map(String.init),
                createdAt: Date(timeIntervalSince1970: row.double(12)),
                updatedAt: Date(timeIntervalSince1970: row.double(13)),
                lastSeenAt: row.optionalDouble(11).map { Date(timeIntervalSince1970: $0) },
                deletedAt: row.optionalDouble(14).map { Date(timeIntervalSince1970: $0) },
                reviewAfter: row.optionalDouble(15).map { Date(timeIntervalSince1970: $0) }
            )
        }
        return rows ?? []
    }

    func userVersion() -> Int {
        ensureReady()
        let rows = try? connection?.rows("PRAGMA user_version") { Int($0.int(0)) }
        return rows?.first ?? 0
    }

    // MARK: Opening / recovery

    private func ensureReady() {
        guard !isPrepared else { return }
        isPrepared = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        connection = openRecovering()
        migrateLegacyIfNeeded()
    }

    private func openRecovering() -> SQLiteConnection? {
        let path = databaseURL.path
        do {
            return try openAndPrepare(path: path)
        } catch let failure as SQLiteFailure where failure.indicatesCorruption {
            logger.error("Memory database is corrupt, moving aside: \(failure.description, privacy: .public)")
            moveAside(databaseURL, baseSuffix: "corrupt")
            for sidecar in ["-wal", "-shm"] {
                moveAside(URL(fileURLWithPath: path + sidecar), baseSuffix: "corrupt")
            }
            if let fresh = try? openAndPrepare(path: path) { return fresh }
        } catch {
            logger.error("Memory database unavailable: \(String(describing: error), privacy: .public)")
        }
        // Last resort: never crash, keep the app usable for this session without persistence.
        logger.error("Falling back to an in-memory memory database")
        return try? openAndPrepare(path: ":memory:")
    }

    private func openAndPrepare(path: String) throws -> SQLiteConnection {
        let connection = try SQLiteConnection(path: path)
        let check = try connection.rows("PRAGMA quick_check") { $0.text(0) }
        guard check.first == "ok" else {
            throw SQLiteFailure(code: SQLITE_CORRUPT, message: "quick_check: \(check.first ?? "no result")")
        }
        _ = try connection.rows("PRAGMA journal_mode = WAL") { $0.text(0) }
        try connection.exec("PRAGMA foreign_keys = ON")
        try migrate(connection)
        return connection
    }

    private func migrate(_ connection: SQLiteConnection) throws {
        let current = try connection.rows("PRAGMA user_version") { Int32($0.int(0)) }.first ?? 0
        guard current < Self.schemaVersion else { return }
        try connection.transaction {
            if current < 1 {
                for statement in Self.schemaV1 { try connection.exec(statement) }
            }
            if current < 2 {
                for statement in Self.schemaV2 { try connection.exec(statement) }
            }
            try connection.exec("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    /// v2: snapshot history for topic_key upserts + a lookup index for (topic_key, scope). Additive only.
    nonisolated static let schemaV2: [String] = [
        """
        CREATE TABLE IF NOT EXISTS observation_versions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            observation_id INTEGER NOT NULL,
            content TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            revised_at REAL NOT NULL
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_versions_observation ON observation_versions(observation_id)",
        "CREATE INDEX IF NOT EXISTS idx_observations_topic_scope ON observations(topic_key, scope)",
    ]

    nonisolated static let schemaV1: [String] = [
        """
        CREATE TABLE IF NOT EXISTS observations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            type TEXT NOT NULL DEFAULT 'profile',
            title TEXT NOT NULL DEFAULT '',
            content TEXT NOT NULL,
            topic_key TEXT,
            scope TEXT NOT NULL DEFAULT 'profile',
            pinned INTEGER NOT NULL DEFAULT 0,
            importance INTEGER NOT NULL DEFAULT 0,
            normalized_hash TEXT NOT NULL,
            revision_count INTEGER NOT NULL DEFAULT 1,
            duplicate_count INTEGER NOT NULL DEFAULT 1,
            tags TEXT NOT NULL DEFAULT '',
            last_seen_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            deleted_at REAL,
            review_after REAL
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_observations_hash ON observations(normalized_hash)",
        "CREATE INDEX IF NOT EXISTS idx_observations_topic ON observations(topic_key)",
        "CREATE INDEX IF NOT EXISTS idx_observations_live ON observations(deleted_at, pinned, importance)",
        """
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY,
            started_at REAL,
            ended_at REAL,
            summary TEXT
        )
        """,
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS observations_fts USING fts5(
            topic_key, title, content, tags,
            content='observations', content_rowid='id',
            tokenize='unicode61 remove_diacritics 2'
        )
        """,
        """
        CREATE TRIGGER IF NOT EXISTS observations_ai AFTER INSERT ON observations BEGIN
            INSERT INTO observations_fts(rowid, topic_key, title, content, tags)
            VALUES (new.id, new.topic_key, new.title, new.content, new.tags);
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS observations_ad AFTER DELETE ON observations BEGIN
            INSERT INTO observations_fts(observations_fts, rowid, topic_key, title, content, tags)
            VALUES ('delete', old.id, old.topic_key, old.title, old.content, old.tags);
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS observations_au AFTER UPDATE OF topic_key, title, content, tags ON observations BEGIN
            INSERT INTO observations_fts(observations_fts, rowid, topic_key, title, content, tags)
            VALUES ('delete', old.id, old.topic_key, old.title, old.content, old.tags);
            INSERT INTO observations_fts(rowid, topic_key, title, content, tags)
            VALUES (new.id, new.topic_key, new.title, new.content, new.tags);
        END
        """,
    ]

    // MARK: Insert / dedup / eviction

    /// Default `review_after` horizon by type. Informational: stale rows are flagged, never hidden.
    nonisolated static func defaultReviewInterval(forType type: String) -> TimeInterval {
        let day: TimeInterval = 86_400
        switch type {
        case "profile", "preference", "person": return 180 * day
        case "project", "decision": return 90 * day
        case "event", "session_summary": return 30 * day
        case "task": return 14 * day
        default: return 180 * day
        }
    }

    private func insertLocked(_ draft: Draft, now: Date, connection: SQLiteConnection) throws -> SaveOutcome {
        let content = MemoryTextRules.stripPrivate(draft.content)
        guard !content.isEmpty, !MemoryTextRules.isPollutedObservation(content) else { return .rejected }
        let title = MemoryTextRules.stripPrivate(draft.title)
        let topicKey = draft.topicKey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        let hash = Self.normalizedHash(content)
        let stamp = now.timeIntervalSince1970
        let reviewAfter = (draft.reviewAfter ?? now.addingTimeInterval(Self.defaultReviewInterval(forType: draft.type)))
            .timeIntervalSince1970
        let tags = draft.tags.joined(separator: ",")
        let pinned = Int64(draft.pinned ? 1 : 0)
        let importance = Int64(draft.importance)

        func bumpDuplicate(id: Int64) throws {
            try connection.run(
                """
                UPDATE observations
                SET duplicate_count = duplicate_count + 1, last_seen_at = MAX(COALESCE(last_seen_at, 0), ?1),
                    pinned = MAX(pinned, ?2), importance = MAX(importance, ?3)
                WHERE id = ?4
                """,
                [.double(stamp), .int(pinned), .int(importance), .int(id)]
            )
        }

        // 1. topic_key upsert: same key + scope -> rewrite in place, keeping the old content as history.
        if let topicKey {
            let live = try connection.rows(
                """
                SELECT id, normalized_hash, content, title, revision_count FROM observations
                WHERE topic_key = ?1 AND scope = ?2 AND deleted_at IS NULL ORDER BY id DESC LIMIT 1
                """,
                [.text(topicKey), .text(draft.scope)]
            ) { (id: $0.int(0), hash: $0.text(1), content: $0.text(2), title: $0.text(3), revisions: Int($0.int(4))) }
            if let current = live.first {
                if current.hash == hash {
                    try bumpDuplicate(id: current.id)
                    return .duplicate(id: current.id)
                }
                try connection.run(
                    "INSERT INTO observation_versions (observation_id, content, title, revised_at) VALUES (?1, ?2, ?3, ?4)",
                    [.int(current.id), .text(current.content), .text(current.title), .double(stamp)]
                )
                try connection.run(
                    """
                    UPDATE observations
                    SET type = ?1, title = CASE WHEN ?2 = '' THEN title ELSE ?2 END, content = ?3,
                        normalized_hash = ?4, tags = CASE WHEN ?5 = '' THEN tags ELSE ?5 END,
                        revision_count = revision_count + 1, last_seen_at = ?6, updated_at = ?6,
                        pinned = MAX(pinned, ?7), importance = MAX(importance, ?8), review_after = ?9
                    WHERE id = ?10
                    """,
                    [
                        .text(draft.type), .text(title), .text(content), .text(hash), .text(tags),
                        .double(stamp), .int(pinned), .int(importance), .double(reviewAfter), .int(current.id),
                    ]
                )
                return .updated(id: current.id, revision: current.revisions + 1)
            }
        }

        // 2. exact normalized-hash dedup (keyless rows adopt the incoming topic_key).
        let existing = try connection.rows(
            "SELECT id, topic_key FROM observations WHERE normalized_hash = ?1 AND deleted_at IS NULL LIMIT 1",
            [.text(hash)]
        ) { (id: $0.int(0), topicKey: $0.optionalText(1)) }
        if let match = existing.first {
            try bumpDuplicate(id: match.id)
            if let topicKey, match.topicKey == nil {
                try connection.run(
                    "UPDATE observations SET topic_key = ?1, scope = ?2, type = ?3 WHERE id = ?4",
                    [.text(topicKey), .text(draft.scope), .text(draft.type), .int(match.id)]
                )
            }
            return .duplicate(id: match.id)
        }

        // 3. brand new row.
        try connection.run(
            """
            INSERT INTO observations
                (type, title, content, topic_key, scope, pinned, importance, normalized_hash,
                 tags, last_seen_at, created_at, updated_at, review_after)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?10, ?10, ?11)
            """,
            [
                .text(draft.type), .text(title), .text(content),
                topicKey.map(SQLiteValue.text) ?? .null,
                .text(draft.scope), .int(pinned), .int(importance),
                .text(hash), .text(tags), .double(stamp), .double(reviewAfter),
            ]
        )
        let id = connection.lastInsertRowID
        try evictIfNeeded(connection)
        return .inserted(id: id)
    }

    /// Keeps at most `maxObservations` live non-pinned rows, evicting lowest importance first,
    /// then least recently seen. Pinned rows are never evicted.
    private func evictIfNeeded(_ connection: SQLiteConnection) throws {
        let count = try connection.rows(
            "SELECT COUNT(*) FROM observations WHERE deleted_at IS NULL AND pinned = 0"
        ) { $0.int(0) }.first ?? 0
        let excess = Int(count) - maxObservations
        guard excess > 0 else { return }
        try connection.run(
            """
            DELETE FROM observations WHERE id IN (
                SELECT id FROM observations WHERE deleted_at IS NULL AND pinned = 0
                ORDER BY importance ASC, COALESCE(last_seen_at, created_at) ASC, id ASC
                LIMIT ?1
            )
            """,
            [.int(Int64(excess))]
        )
        logger.debug("Evicted \(excess, privacy: .public) observations")
    }

    nonisolated static func normalizedHash(_ content: String) -> String {
        let normalized = MemoryTextRules.collapseWords(MemoryTextRules.normalizeFolded(content))
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Legacy JSON migration

    private func migrateLegacyIfNeeded() {
        guard let connection else { return }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: legacyURL.path) else { return }

        let total = (try? connection.rows("SELECT COUNT(*) FROM observations") { $0.int(0) }.first) ?? 0
        guard total == 0 else { return }

        let legacy: [OSKOMemoryManager.Observation]
        do {
            let data = try Data(contentsOf: legacyURL)
            legacy = try JSONDecoder().decode([OSKOMemoryManager.Observation].self, from: data)
        } catch {
            logger.error("Legacy memory file unreadable, backing up: \(error.localizedDescription, privacy: .public)")
            moveAside(legacyURL, baseSuffix: "corrupt", replacingExtension: true)
            return
        }

        do {
            try connection.transaction {
                for observation in legacy.sorted(by: { $0.timestamp < $1.timestamp }) {
                    _ = try insertLocked(
                        Draft(content: observation.content, tags: observation.tags),
                        now: observation.timestamp,
                        connection: connection
                    )
                }
            }
        } catch {
            // Transaction rolled back: keep the legacy file so the next launch can retry.
            logger.error("Legacy migration failed: \(String(describing: error), privacy: .public)")
            return
        }

        moveAside(legacyURL, baseSuffix: "migrated")
        logger.debug("Migrated \(legacy.count, privacy: .public) legacy observations")
    }

    /// Renames `url` to `<name>.<suffix>`; if that exists, to `<name>.<suffix>.<timestamp>`. Never deletes.
    /// With `replacingExtension`, `osko_memory.json` becomes `osko_memory.corrupt.json` (the legacy manager's name).
    private func moveAside(_ url: URL, baseSuffix: String, replacingExtension: Bool = false) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return }

        func target(_ extra: String?) -> URL {
            let folder = url.deletingLastPathComponent()
            if replacingExtension {
                let stem = url.deletingPathExtension().lastPathComponent
                let tail = extra.map { ".\($0)" } ?? ""
                return folder.appendingPathComponent("\(stem).\(baseSuffix)\(tail).\(url.pathExtension)")
            }
            let tail = extra.map { ".\($0)" } ?? ""
            return folder.appendingPathComponent("\(url.lastPathComponent).\(baseSuffix)\(tail)")
        }

        var destination = target(nil)
        if fileManager.fileExists(atPath: destination.path) {
            var stamp = Int(Date().timeIntervalSince1970 * 1000)
            destination = target(String(stamp))
            while fileManager.fileExists(atPath: destination.path) {
                stamp += 1
                destination = target(String(stamp))
            }
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            logger.error("Could not move \(url.lastPathComponent, privacy: .public) aside: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private extension String {
    nonisolated var nilIfEmpty: String? { isEmpty ? nil : self }
}
