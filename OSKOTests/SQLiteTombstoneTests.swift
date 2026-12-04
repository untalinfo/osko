//
//  SQLiteTombstoneTests.swift
//  OSKOTests
//
//  A soft-deleted (tombstoned) fact must behave as non-existent for upsert, dedup and polarity purposes:
//  stating it again brings it back, while an explicit "forget" keeps it deleted until then.
//

import Foundation
import Testing
@testable import OSKO

@Suite("SQLiteMemoryStore tombstones")
struct SQLiteTombstoneTests {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteTombstoneTests-\(UUID().uuidString)", isDirectory: true)
    }

    private let dislike = MemoryFact(type: .preference, topicKey: "user/preference/remolacha", content: "Al usuario no le gusta la remolacha")
    private let like = MemoryFact(type: .preference, topicKey: "user/preference/remolacha", content: "Al usuario le gusta la remolacha")

    @Test("Re-stating a soft-deleted fact makes it live and retrievable again")
    func sameFactAfterSoftDelete() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(dislike)
        let first = await store.records()
        #expect(first.count == 1)
        await store.softDelete(id: first[0].id)
        #expect(await store.records().isEmpty)

        await store.saveFact(dislike)
        let live = await store.records()
        #expect(live.count == 1)
        #expect(live[0].content == dislike.content)
        #expect(live[0].topicKey == "user/preference/remolacha")
        #expect(await store.retrieveRelevantMemories(for: "¿qué comida no me gusta?").contains("remolacha"))
    }

    @Test("Same topic_key with different content after soft delete is live")
    func differentContentAfterSoftDelete() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(dislike)
        await store.softDelete(id: await store.records()[0].id)
        await store.saveFact(like)

        let live = await store.records()
        #expect(live.count == 1)
        #expect(live[0].content == like.content)
    }

    @Test("Keyless exact-hash dedup ignores soft-deleted rows")
    func hashDedupIgnoresTombstone() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        _ = await store.save(.init(content: "El usuario toca la guitarra"))
        await store.softDelete(id: await store.records()[0].id)
        let outcome = await store.save(.init(content: "El usuario toca la guitarra"))
        if case .inserted = outcome {} else if case .updated = outcome {} else { Issue.record("expected live row, got \(outcome)") }
        #expect(await store.records().count == 1)
    }

    @Test("Polarity guard and typo twins ignore soft-deleted rows")
    func guardsIgnoreTombstones() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(dislike)
        #expect(await store.contradictsStoredPreference(like))
        await store.softDelete(id: await store.records()[0].id)
        #expect(!(await store.contradictsStoredPreference(like)))

        // A deleted typo twin does not shadow or get resurrected by a new fact.
        let typo = MemoryFact(type: .preference, topicKey: "user/preference/remolacga", content: "Al usuario no le gusta la remolacga")
        await store.saveFact(typo)
        await store.softDelete(id: await store.records()[0].id)
        await store.saveFact(dislike)
        let live = await store.records()
        #expect(live.count == 1)
        #expect(live[0].topicKey == "user/preference/remolacha")
    }

    @Test("forget keeps a fact deleted until the user states it again")
    func forgetStillHolds() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(dislike)
        #expect(await store.forget(topicKey: "user/preference/remolacha") == 1)
        #expect(await store.records().isEmpty)
        #expect(!(await store.retrieveRelevantMemories(for: "remolacha")).contains("remolacha"))
        await store.saveFact(dislike)
        #expect(await store.records().count == 1)
    }
}
