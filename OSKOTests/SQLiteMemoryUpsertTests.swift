//
//  SQLiteMemoryUpsertTests.swift
//  OSKOTests
//
//  Phase 2: topic_key upsert, history snapshots, private tags, review_after, v1 -> v2 migration, forget helpers.
//

import Foundation
import Testing
@testable import OSKO

@Suite("SQLiteMemoryStore save semantics")
struct SQLiteMemoryUpsertTests {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteMemoryUpsertTests-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Same topic_key replaces the fact in place instead of coexisting")
    func upsertReplaces() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        guard case .inserted(let id) = await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/location")) else {
            Issue.record("expected insert"); return
        }
        let outcome = await store.save(.init(content: "El usuario vive en Bogotá", topicKey: "user/location"))
        #expect(outcome == .updated(id: id, revision: 2))

        let records = await store.records()
        #expect(records.count == 1)
        #expect(records[0].content == "El usuario vive en Bogotá")
        #expect(records[0].revisionCount == 2)
        #expect(records[0].updatedAt >= records[0].createdAt)

        let bogota = await store.retrieveRelevantMemories(for: "Bogotá")
        #expect(bogota.contains("Bogotá"))
        // Intentional change: the always-on profile still returns the live fact, but the superseded value is gone.
        #expect(!(await store.retrieveRelevantMemories(for: "Lima")).contains("Lima"))
    }

    @Test("revision_count increments on every change and the previous content is snapshotted")
    func revisionsAndHistory() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        guard case .inserted(let id) = await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/location")) else {
            Issue.record("expected insert"); return
        }
        #expect(await store.history(id: id).isEmpty)

        _ = await store.save(.init(content: "El usuario vive en Bogotá", topicKey: "user/location"))
        _ = await store.save(.init(content: "El usuario vive en Cali", topicKey: "user/location"))

        let record = await store.records()[0]
        #expect(record.revisionCount == 3)
        #expect(record.content == "El usuario vive en Cali")
        let history = await store.history(id: id)
        #expect(history.map(\.content) == ["El usuario vive en Lima", "El usuario vive en Bogotá"])
    }

    @Test("Re-saving identical content under the same key is a duplicate, not a revision")
    func sameContentSameKeyIsDuplicate() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        guard case .inserted(let id) = await store.save(.init(content: "El usuario se llama Oscar", topicKey: "user/name")) else {
            Issue.record("expected insert"); return
        }
        #expect(await store.save(.init(content: " el usuario se LLAMA oscar. ", topicKey: "user/name")) == .duplicate(id: id))
        let record = await store.records()[0]
        #expect(record.revisionCount == 1)
        #expect(record.duplicateCount == 2)
        #expect(await store.history(id: id).isEmpty)
    }

    @Test("Different topic_keys coexist; same key in another scope coexists too")
    func differentKeysCoexist() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        _ = await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/location"))
        _ = await store.save(.init(content: "El usuario trabaja como médico", topicKey: "user/job"))
        _ = await store.save(.init(content: "El usuario se llama Marta", topicKey: "user/name"))
        _ = await store.save(.init(content: "Reunión en Cali", topicKey: "user/location", scope: "episodic"))
        let records = await store.records()
        #expect(records.count == 4)
        #expect(Set(records.compactMap(\.topicKey)) == ["user/location", "user/job", "user/name"])
    }

    @Test("Same content under a different key is deduplicated by hash; a keyless row adopts the key")
    func sameContentDifferentKey() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        guard case .inserted(let id) = await store.save(.init(content: "El usuario vive en Lima")) else {
            Issue.record("expected insert"); return
        }
        #expect(await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/location")) == .duplicate(id: id))
        var records = await store.records()
        #expect(records.count == 1)
        #expect(records[0].topicKey == "user/location")

        // Now keyed: the same sentence under another key stays one row.
        #expect(await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/city")) == .duplicate(id: id))
        records = await store.records()
        #expect(records.count == 1)
        #expect(records[0].topicKey == "user/location")
    }

    @Test("Upsert keeps pinned/importance at the maximum and refreshes type and review_after")
    func upsertMergesFlags() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        _ = await store.save(.init(content: "Proyecto: app de notas", type: "project", topicKey: "project/notas", pinned: true, importance: 3))
        _ = await store.save(.init(content: "Proyecto: app de notas en Swift", type: "decision", topicKey: "project/notas", importance: 1))
        let record = await store.records()[0]
        #expect(record.pinned)
        #expect(record.importance == 3)
        #expect(record.type == "decision")
        #expect(record.revisionCount == 2)
    }

    @Test("A soft-deleted topic row is not resurrected: the next save inserts a fresh row")
    func softDeletedKeyIsNotUpserted() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        guard case .inserted(let first) = await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/location")) else {
            Issue.record("expected insert"); return
        }
        await store.softDelete(id: first)
        guard case .inserted(let second) = await store.save(.init(content: "El usuario vive en Cali", topicKey: "user/location")) else {
            Issue.record("expected a fresh insert"); return
        }
        #expect(second != first)
        #expect(await store.records().map(\.content) == ["El usuario vive en Cali"])
    }

    @Test("<private> spans are stripped before persistence (closed, unclosed, and entirely private)")
    func privateTagsStripped() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        _ = await store.save(.init(content: "Mi clave es <private>hunter2</private> y vivo en Cali"))
        _ = await store.save(.init(content: "Me gusta el té <PRIVATE>token-abc"))
        #expect(await store.save(.init(content: "<private>solo secreto</private>")) == .rejected)

        let contents = await store.records().map(\.content)
        #expect(contents.count == 2)
        for content in contents {
            #expect(!content.contains("hunter2") && !content.contains("token-abc") && !content.lowercased().contains("private"))
        }
        #expect(contents.contains("Mi clave es y vivo en Cali"))
        #expect(contents.contains("Me gusta el té"))
        #expect(await store.retrieveRelevantMemories(for: "hunter2") == "")
    }

    @Test("review_after defaults by type (informational) and can be overridden")
    func reviewAfterDefaults() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        _ = await store.save(.init(content: "El usuario vive en Lima", type: "profile", topicKey: "user/location"))
        _ = await store.save(.init(content: "Entregar el informe mañana", type: "task", topicKey: "task/informe"))
        _ = await store.save(.init(content: "Cumpleaños de Pedro el sábado", type: "event", topicKey: "event/pedro"))
        let override = Date(timeIntervalSinceNow: 1_000)
        _ = await store.save(.init(content: "Prefiere el café sin azúcar", type: "preference", reviewAfter: override))

        let byType = Dictionary(uniqueKeysWithValues: await store.records().map { ($0.type, $0) })
        func days(_ record: SQLiteMemoryStore.Record?) -> Double {
            guard let record, let review = record.reviewAfter else { return -1 }
            return review.timeIntervalSince(record.createdAt) / 86_400
        }
        #expect(abs(days(byType["profile"]) - 180) < 0.01)
        #expect(abs(days(byType["task"]) - 14) < 0.01)
        #expect(abs(days(byType["event"]) - 30) < 0.01)
        #expect(abs((byType["preference"]?.reviewAfter?.timeIntervalSince1970 ?? 0) - override.timeIntervalSince1970) < 0.01)
        #expect(SQLiteMemoryStore.defaultReviewInterval(forType: "project") < SQLiteMemoryStore.defaultReviewInterval(forType: "profile"))
        // Stale rows are flagged, never hidden: even a past review_after stays retrievable.
        _ = await store.save(.init(content: "Dato viejo sobre ukelele", reviewAfter: Date(timeIntervalSinceNow: -86_400)))
        #expect(await store.retrieveRelevantMemories(for: "ukelele").contains("ukelele"))
    }

    @Test("saveFact stores typed facts with scope and upserts by key")
    func saveFactUpserts() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/dislike/remolacha", content: "Al usuario no le gusta la remolacha"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/dislike/remolacha", content: "Al usuario le gusta la remolacha"))
        await store.saveFact(MemoryFact(type: .event, topicKey: "event/examen", content: "El usuario tiene examen mañana"))
        let records = await store.records()
        #expect(records.count == 2)
        let beet = records.first { $0.topicKey == "user/dislike/remolacha" }
        #expect(beet?.type == "preference" && beet?.scope == "profile" && beet?.revisionCount == 2)
        #expect(records.first { $0.topicKey == "event/examen" }?.scope == "episodic")
    }

    @Test("forget(matching:) and forget(topicKey:) soft-delete; short queries are ignored")
    func forgetHelpers() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        _ = await store.save(.init(content: "El usuario vive en Lima", topicKey: "user/location"))
        _ = await store.save(.init(content: "Al usuario no le gusta la remolacha", topicKey: "user/dislike/remolacha"))
        _ = await store.save(.init(content: "El usuario toca la guitarra", topicKey: "user/hobby"))

        #expect(await store.forget(matching: "ab") == 0)
        #expect(await store.forget(matching: "REMOLACHA") == 1)
        #expect(await store.forget(topicKey: "user/location") == 1)
        #expect(await store.forget(matching: "nada que coincida") == 0)
        #expect(await store.records().map(\.content) == ["El usuario toca la guitarra"])
        #expect(await store.records(includeDeleted: true).count == 3)
    }

    @Test("Migration from user_version 1 to 2 preserves rows, FTS, and enables upsert history")
    func migrationV1ToV2() async throws {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Hand-build a v1 database exactly as Phase 1 shipped it.
        let path = dir.appendingPathComponent(SQLiteMemoryStore.databaseFileName).path
        do {
            let connection = try SQLiteConnection(path: path)
            for statement in SQLiteMemoryStore.schemaV1 { try connection.exec(statement) }
            let now = Date().timeIntervalSince1970
            for (content, key) in [("El usuario se llama Oscar", "user/name"), ("El usuario vive en Lima", "")] {
                try connection.run(
                    """
                    INSERT INTO observations (type, title, content, topic_key, scope, normalized_hash, last_seen_at, created_at, updated_at)
                    VALUES ('profile', '', ?1, ?2, 'profile', ?3, ?4, ?4, ?4)
                    """,
                    [.text(content), key.isEmpty ? .null : .text(key), .text(SQLiteMemoryStore.normalizedHash(content)), .double(now)]
                )
            }
            try connection.exec("PRAGMA user_version = 1")
        }

        let store = SQLiteMemoryStore(directory: dir)
        #expect(await store.userVersion() == 2)
        let records = await store.records()
        #expect(records.map(\.content) == ["El usuario se llama Oscar", "El usuario vive en Lima"])
        #expect(await store.retrieveRelevantMemories(for: "como me llamo").contains("se llama Oscar"))
        #expect(await store.retrieveRelevantMemories(for: "Lima").contains("Lima"))

        // New features work on the migrated data.
        let id = try #require(records.first { $0.topicKey == "user/name" }?.id)
        #expect(await store.save(.init(content: "El usuario se llama Marta", topicKey: "user/name")) == .updated(id: id, revision: 2))
        #expect(await store.history(id: id).map(\.content) == ["El usuario se llama Oscar"])

        // Reopening a v2 database is a no-op.
        let reopened = SQLiteMemoryStore(directory: dir)
        #expect(await reopened.userVersion() == 2)
        #expect(await reopened.records().count == 2)
    }

    @Test("Exact-hash dedup still works for keyless saves after the upsert changes")
    func hashDedupStillWorks() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)
        guard case .inserted(let id) = await store.save(.init(content: "Mi café favorito es el ¡Cortado!")) else {
            Issue.record("expected insert"); return
        }
        #expect(await store.save(.init(content: "  mi CAFE favorito es el cortado ")) == .duplicate(id: id))
        #expect(await store.records().count == 1)
    }
}
