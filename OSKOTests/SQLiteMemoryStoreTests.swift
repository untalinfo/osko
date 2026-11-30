//
//  SQLiteMemoryStoreTests.swift
//  OSKOTests
//

import Foundation
import Testing
@testable import OSKO

@Suite("SQLiteMemoryStore")
struct SQLiteMemoryStoreTests {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteMemoryStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    // MARK: Persistence & schema

    @Test("Observations persist across reopen and schema version is recorded")
    func persistenceAcrossReopen() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = SQLiteMemoryStore(directory: dir)
        await writer.saveObservation(content: "El usuario vive en Madrid y programa en Swift", tags: ["ubicacion"])

        let reader = SQLiteMemoryStore(directory: dir)
        let result = await reader.retrieveRelevantMemories(for: "programa en Swift")
        #expect(result.hasPrefix("MEMORIAS RECUPERADAS:\n- "))
        #expect(result.contains("vive en Madrid"))
        #expect(await reader.userVersion() == 2)
        #expect(names(in: dir).contains("osko_memory.sqlite"))
    }

    @Test("Empty store and unrelated queries return an empty string")
    func emptyAndUnrelated() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        #expect(await store.retrieveRelevantMemories(for: "cualquier consulta") == "")
        await store.saveObservation(content: "Me gusta el café con leche")
        #expect(await store.retrieveRelevantMemories(for: "astronomía avanzada") == "")
        #expect(await store.retrieveRelevantMemories(for: "") == "")
        #expect(await store.retrieveRelevantMemories(for: "el la de y a") == "")
    }

    // MARK: Ranking

    @Test("bm25 weights: a title/topic_key hit outranks a content-only hit")
    func bm25Weighting() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        // A reasonably large corpus so term idf is meaningful (FTS5 clamps idf to ~0 for tiny corpora).
        for index in 0..<30 {
            await store.saveObservation(content: "Dato aleatorio número \(index) sobre jardinería y cocina \(index * 7)")
        }
        await store.save(.init(content: "Descripción larga del proyecto de robots", title: "Zephyrion plan"))
        try await Task.sleep(for: .milliseconds(5))
        await store.save(.init(content: "Hoy hablé de zephyrion con un amigo del barrio"))
        await store.save(.init(content: "Notas sueltas", topicKey: "project/zephyrion"))

        let lines = await store.retrieveRelevantMemories(for: "zephyrion").components(separatedBy: "\n")
        #expect(lines.count == 4)
        // title (x5) and topic_key (x3) both beat the content-only mention, even though it is newer.
        #expect(lines.dropFirst().first == "- Descripción larga del proyecto de robots")
        #expect(lines.last == "- Hoy hablé de zephyrion con un amigo del barrio")
    }

    @Test("Accent-insensitive: 'cafe' finds 'café' and vice versa")
    func accentInsensitivity() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        await store.saveObservation(content: "Al usuario le encanta el café de Colombia")
        await store.saveObservation(content: "Planea una excursión a la montaña")
        #expect(await store.retrieveRelevantMemories(for: "cafe").contains("café de Colombia"))
        #expect(await store.retrieveRelevantMemories(for: "CAFÉ").contains("café de Colombia"))
        #expect(await store.retrieveRelevantMemories(for: "excursion").contains("excursión"))
    }

    @Test("Retrieval returns at most 5 items")
    func capsRetrievalAtFive() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        for index in 0..<12 {
            await store.saveObservation(content: "Proyecto numero \(index) usa Swift con tests")
        }
        let lines = await store.retrieveRelevantMemories(for: "proyecto swift").components(separatedBy: "\n")
        #expect(lines.count == 6) // header + 5
    }

    // MARK: Query builder

    @Test("Query builder: fold, stopwords, short tokens, 4-char prefix, OR, quoting")
    func queryBuilder() {
        #expect(MemoryQueryBuilder.ftsQuery(for: "Café con LECHE") == "\"cafe\"* OR \"lech\"*")
        #expect(MemoryQueryBuilder.ftsQuery(for: "the quick brown fox") == "\"quic\"* OR \"brow\"* OR \"fox\"*")
        #expect(MemoryQueryBuilder.ftsQuery(for: "programando programador") == "\"prog\"*")
        #expect(MemoryQueryBuilder.ftsQuery(for: "a de el la en") == "")
        #expect(MemoryQueryBuilder.ftsQuery(for: "") == "")
        #expect(MemoryQueryBuilder.ftsQuery(for: "   ¿?!   ") == "")
        // Digits and punctuation split tokens; only letters survive.
        #expect(MemoryQueryBuilder.ftsQuery(for: "swift-ui, 2024 macOS") == "\"swif\"* OR \"maco\"*")
    }

    @Test("Name/identity queries bridge to name vocabulary")
    func queryBuilderBridges() {
        let name = MemoryQueryBuilder.build(prompt: "como me llamo")
        #expect(name.isName)
        #expect(name.match.contains("\"llam\"*"))
        #expect(name.match.contains("\"nomb\"*"))
        let whoAmI = MemoryQueryBuilder.build(prompt: "who am I")
        #expect(whoAmI.isIdentity)
        #expect(!whoAmI.match.isEmpty)
        let plain = MemoryQueryBuilder.build(prompt: "recomiéndame una receta")
        #expect(!plain.isIdentity && !plain.isName)
    }

    @Test("FTS special characters and operators never throw or error")
    func hostileQueriesNeverFail() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        await store.saveObservation(content: "Near the office there is a nice park")
        let hostile = [
            "\"", "*", "(", ")", "-", ":", "NEAR", "OR", "AND", "NOT", "\"unbalanced",
            "NEAR(a b, 2)", "col:content", "a OR b AND c", "(((", "\"\"\"", "foo*bar", "^start", "+plus -minus",
            "office AND (park OR", "title:office", "{content}: park", "'; DROP TABLE observations; --",
        ]
        for query in hostile {
            let expression = MemoryQueryBuilder.ftsQuery(for: query)
            #expect(!expression.contains("(") && !expression.contains(":"), "query: \(query)")
            _ = await store.retrieveRelevantMemories(for: query)
        }
        // Store still healthy afterwards.
        #expect(await store.retrieveRelevantMemories(for: "office park").contains("nice park"))
        #expect(await store.records().count == 1)
    }

    // MARK: Identity / name

    @Test("Name questions in ES and EN surface the name fact among newer generic facts")
    func nameQuestionsSurfaceNameFact() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveObservation(content: "El usuario se llama Oscar.")
        let fillers = [
            "A Oscar le gusta el diseño minimalista.",
            "Al usuario le gusta explorar ideas.",
            "Oscar prefiere la playa.",
            "Al usuario le gusta la colaboración.",
            "El usuario prefiere despertar y tomar un café.",
            "Al usuario le gusta la exploración de ideas.",
        ]
        for filler in fillers {
            try await Task.sleep(for: .milliseconds(5))
            await store.saveObservation(content: filler)
        }
        await store.saveObservation(content: "El usuario no ha compartido su nombre.")
        await store.saveObservation(content: "The user has not shared their name.")

        let queries = [
            "como me llamo", "¿Cómo me llamo?", "cual es mi nombre", "cuál es mi nombre?",
            "what's my name", "What is my name?", "who am I",
        ]
        for query in queries {
            let result = await store.retrieveRelevantMemories(for: query)
            let lines = result.components(separatedBy: "\n")
            #expect(lines.dropFirst().first == "- El usuario se llama Oscar.", "query: \(query)")
            #expect(!result.contains("no ha compartido"), "query: \(query)")
            #expect(!result.contains("has not shared"), "query: \(query)")
        }
    }

    @Test("English name fact ranks first for English name query")
    func englishNameFact() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        await store.saveObservation(content: "User's name is Oscar")
        try await Task.sleep(for: .milliseconds(5))
        await store.saveObservation(content: "User likes strong coffee")
        let result = await store.retrieveRelevantMemories(for: "What's my name?")
        #expect(result.components(separatedBy: "\n").dropFirst().first == "- User's name is Oscar")
    }

    // MARK: Filters, dedup, delete

    @Test("Polluted and absence facts are rejected")
    func pollutedRejected() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        let bad = [
            "El usuario no ha compartido su nombre.", "The user has not shared their name.",
            "MEMORIAS RECUPERADAS: algo", "[EMOTION: happy] hola", "Como modelo de lenguaje no puedo",
            "Al usuario le gusta conversar", "   ", "",
        ]
        for content in bad {
            #expect(await store.save(.init(content: content)) == .rejected, "content: \(content)")
        }
        #expect(await store.records().isEmpty)
        #expect(await store.save(.init(content: "El usuario se llama Oscar")) != .rejected)
    }

    @Test("Exact normalized duplicates bump duplicate_count instead of inserting")
    func exactHashDedup() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        guard case .inserted(let id) = await store.save(.init(content: "Mi café favorito es el ¡Cortado!")) else {
            Issue.record("expected insert"); return
        }
        #expect(await store.save(.init(content: "  mi CAFE favorito es el cortado ")) == .duplicate(id: id))
        #expect(await store.save(.init(content: "“Mi cafe favorito” es el cortado.")) == .duplicate(id: id))
        let records = await store.records()
        #expect(records.count == 1)
        #expect(records[0].duplicateCount == 3)
        #expect(records[0].content == "Mi café favorito es el ¡Cortado!")
        #expect(await store.save(.init(content: "Mi café favorito es el americano")) != .duplicate(id: id))
        #expect(await store.records().count == 2)
    }

    @Test("Soft-deleted rows are never returned and never deduplicated against")
    func softDelete() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        guard case .inserted(let id) = await store.save(.init(content: "El usuario programa en Rust")) else {
            Issue.record("expected insert"); return
        }
        #expect(await store.retrieveRelevantMemories(for: "rust").contains("Rust"))
        await store.softDelete(id: id)
        #expect(await store.retrieveRelevantMemories(for: "rust") == "")
        #expect(await store.records().isEmpty)
        #expect(await store.records(includeDeleted: true).count == 1)
        // The same fact can be saved again as a fresh live row.
        #expect(await store.save(.init(content: "El usuario programa en Rust")) != .duplicate(id: id))
        #expect(await store.retrieveRelevantMemories(for: "rust").contains("Rust"))
    }

    // MARK: Cap & eviction

    @Test("Cap is enforced; eviction drops low importance / oldest and keeps pinned and important rows")
    func evictionPolicy() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir, maxObservations: 5)

        await store.save(.init(content: "Hecho fijado antiguo uno", pinned: true))
        await store.save(.init(content: "Hecho importante antiguo dos", importance: 5))
        for index in 0..<10 {
            try await Task.sleep(for: .milliseconds(2))
            await store.save(.init(content: "Hecho trivial número \(index) alfa"))
        }
        let records = await store.records()
        let nonPinned = records.filter { !$0.pinned }
        #expect(nonPinned.count == 5)
        #expect(records.contains { $0.content == "Hecho fijado antiguo uno" })
        #expect(records.contains { $0.content == "Hecho importante antiguo dos" })
        // Of the trivial ones, only the 4 most recent survive next to the important one.
        let trivial = records.filter { $0.content.contains("trivial") }.map(\.content)
        #expect(trivial.count == 4)
        #expect(!trivial.contains("Hecho trivial número 0 alfa"))
        #expect(trivial.contains("Hecho trivial número 9 alfa"))
        // Evicted rows are gone from the FTS index too.
        #expect(!(await store.retrieveRelevantMemories(for: "número alfa")).contains("número 0 alfa"))
    }

    @Test("Default cap is 500 live non-pinned observations")
    func defaultCapIsFiveHundred() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        await store.save(.init(content: "Siempre fijado", pinned: true))
        for index in 0..<505 {
            await store.save(.init(content: "Observación única \(index) \(UUID().uuidString)"))
        }
        let records = await store.records()
        #expect(records.filter { !$0.pinned }.count == 500)
        #expect(records.contains { $0.pinned })
        #expect(records.count == 501)
    }

    // MARK: Migration

    private func writeLegacy(_ observations: [OSKOMemoryManager.Observation], in dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(observations).write(to: dir.appendingPathComponent("osko_memory.json"))
    }

    @Test("Legacy JSON is imported once, filtered, renamed to .migrated and idempotent")
    func legacyMigration() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try writeLegacy([
            .init(content: "El usuario se llama Oscar.", timestamp: old, tags: ["nombre"]),
            .init(content: "El usuario no ha compartido su nombre.", timestamp: old.addingTimeInterval(5)),
            .init(content: "Vive en Medellín", timestamp: old.addingTimeInterval(10)),
            .init(content: "vive en medellin!", timestamp: old.addingTimeInterval(20)),
        ], in: dir)

        let store = SQLiteMemoryStore(directory: dir)
        await store.warmUp()

        let records = await store.records()
        #expect(records.map(\.content) == ["El usuario se llama Oscar.", "Vive en Medellín"])
        #expect(records[0].tags == ["nombre"])
        #expect(records[0].createdAt == old)
        #expect(records[0].lastSeenAt == old)
        #expect(records[1].duplicateCount == 2)
        #expect(await store.retrieveRelevantMemories(for: "como me llamo").contains("se llama Oscar"))

        let files = names(in: dir)
        #expect(!files.contains("osko_memory.json"))
        #expect(files.contains("osko_memory.json.migrated"))

        // Second launch: nothing to import, data intact, nothing duplicated.
        let second = SQLiteMemoryStore(directory: dir)
        await second.warmUp()
        #expect(await second.records().count == 2)
        #expect(names(in: dir).filter { $0.hasPrefix("osko_memory.json") } == ["osko_memory.json.migrated"])
    }

    @Test("Existing .migrated file is never overwritten; a timestamped name is used")
    func migratedNameCollision() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeLegacy([.init(content: "Trabaja como ingeniero")], in: dir)
        let marker = Data("previous".utf8)
        try marker.write(to: dir.appendingPathComponent("osko_memory.json.migrated"))

        await SQLiteMemoryStore(directory: dir).warmUp()

        #expect(try Data(contentsOf: dir.appendingPathComponent("osko_memory.json.migrated")) == marker)
        let migrated = names(in: dir).filter { $0.hasPrefix("osko_memory.json.migrated.") }
        #expect(migrated.count == 1)
        #expect(!names(in: dir).contains("osko_memory.json"))
    }

    @Test("A non-empty database is not overwritten by a legacy file")
    func legacyIgnoredWhenDatabaseHasData() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = SQLiteMemoryStore(directory: dir)
        await first.saveObservation(content: "Hecho ya presente en la base")
        try writeLegacy([.init(content: "Hecho legado distinto")], in: dir)

        let second = SQLiteMemoryStore(directory: dir)
        await second.warmUp()
        #expect(await second.records().map(\.content) == ["Hecho ya presente en la base"])
        #expect(names(in: dir).contains("osko_memory.json"))
    }

    @Test("Corrupt legacy JSON is backed up, store starts empty and keeps working")
    func corruptLegacyJSON() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ this is not json".utf8).write(to: dir.appendingPathComponent("osko_memory.json"))

        let store = SQLiteMemoryStore(directory: dir)
        await store.warmUp()
        #expect(await store.records().isEmpty)
        let files = names(in: dir)
        #expect(!files.contains("osko_memory.json"))
        #expect(files.contains("osko_memory.corrupt.json"))

        await store.saveObservation(content: "Nuevo hecho tras la recuperación")
        #expect(await store.retrieveRelevantMemories(for: "recuperación").contains("Nuevo hecho"))
    }

    @Test("Corrupt database file is moved aside, recreated, and never crashes")
    func corruptDatabaseRecovery() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let garbage = Data(String(repeating: "definitely not a sqlite database ", count: 200).utf8)
        try garbage.write(to: dir.appendingPathComponent("osko_memory.sqlite"))

        let store = SQLiteMemoryStore(directory: dir)
        await store.warmUp()
        await store.saveObservation(content: "El usuario trabaja en una startup")
        #expect(await store.retrieveRelevantMemories(for: "startup").contains("startup"))

        #expect(try Data(contentsOf: dir.appendingPathComponent("osko_memory.sqlite.corrupt")) == garbage)

        // A second corruption must not clobber the first backup.
        let reopened = SQLiteMemoryStore(directory: dir)
        #expect(await reopened.records().count == 1)
        await store.softDelete(id: 0) // harmless no-op on a healthy store
        try garbage.write(to: dir.appendingPathComponent("osko_memory.sqlite"), options: .atomic)
        for sidecar in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("osko_memory.sqlite" + sidecar))
        }
        let third = SQLiteMemoryStore(directory: dir)
        await third.warmUp()
        #expect(names(in: dir).filter { $0.hasPrefix("osko_memory.sqlite.corrupt") }.count >= 2)
        await third.saveObservation(content: "Sigue funcionando")
        #expect(await third.records().count == 1)
    }

    // MARK: Concurrency

    @Test("Concurrent saves from many tasks do not corrupt the store")
    func concurrentSaves() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for index in 0..<20 {
                        await store.saveObservation(content: "Hecho concurrente \(worker) item \(index) zafiro")
                        _ = await store.retrieveRelevantMemories(for: "zafiro concurrente")
                    }
                }
            }
        }
        #expect(await store.records().count == 160)

        // Also from a second connection (fresh instance) reading the same file.
        let reader = SQLiteMemoryStore(directory: dir)
        #expect(await reader.records().count == 160)
        #expect(await reader.retrieveRelevantMemories(for: "zafiro").hasPrefix("MEMORIAS RECUPERADAS:"))
    }
}
