//
//  SQLiteMemoryProfileTests.swift
//  OSKOTests
//
//  Always-on profile retrieval and the preference typo-twin guard.
//

import Foundation
import Testing
@testable import OSKO

@Suite("SQLiteMemoryStore profile retrieval")
struct SQLiteMemoryProfileTests {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLiteMemoryProfileTests-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("A dislike survives 30 noisy 'le gusta' rows for a generic food query")
    func dislikeSurvivesNoise() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        for i in 0..<30 {
            await store.saveObservation(content: "Al usuario le gusta la comida numero\(i) con mucho gusto")
        }
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacha",
                                        content: "Al usuario no le gusta la remolacha"))

        let result = await store.retrieveRelevantMemories(for: "¿qué comida no me gusta?")
        #expect(result.hasPrefix("MEMORIAS RECUPERADAS:\n- "))
        #expect(result.contains("remolacha"))
    }

    @Test("Profile section respects the item cap and the total cap")
    func profileCaps() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        for i in 0..<30 {
            await store.save(.init(content: "Dato \(i) del usuario sobre cosas", topicKey: "user/thing/item\(i)"))
            await store.saveObservation(content: "cosas distintas numero\(i) sobre cosas")
        }
        let result = await store.retrieveRelevantMemories(for: "cosas")
        let lines = result.split(separator: "\n").dropFirst()
        #expect(lines.count <= SQLiteMemoryStore.maxTotalRetrievedItems)
        #expect(lines.filter { $0.contains("del usuario") }.count <= SQLiteMemoryStore.maxProfileItems)
    }

    @Test("Profile section respects the character budget")
    func profileCharacterBudget() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        let filler = String(repeating: "x", count: 200)
        for i in 0..<10 {
            await store.save(.init(content: "Hecho\(i) \(filler)", topicKey: "user/long/item\(i)"))
        }
        let result = await store.retrieveRelevantMemories(for: "hecho0")
        // The 900-char budget fits 4 of the ~207-char rows; BM25 may add at most `maxRetrievedItems` others.
        let lines = result.split(separator: "\n").dropFirst().filter { $0.contains(filler) }
        #expect(lines.count <= 4 + SQLiteMemoryStore.maxRetrievedItems)
        #expect(lines.count < 10)
        #expect(lines.prefix(4).allSatisfy { $0.contains("Hecho9") || $0.contains("Hecho8") || $0.contains("Hecho7") || $0.contains("Hecho6") })
    }

    @Test("Rows with an empty topic_key are not forced into the profile")
    func emptyTopicKeyNotForced() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveObservation(content: "Basura legacy sobre zanahorias")
        await store.save(.init(content: "El usuario se llama Oscar", topicKey: "user/name"))

        let unrelated = await store.retrieveRelevantMemories(for: "háblame de kubernetes y oscar")
        #expect(unrelated.contains("se llama Oscar"))
        #expect(!unrelated.contains("zanahorias"))
        // Still reachable through BM25.
        #expect(await store.retrieveRelevantMemories(for: "zanahorias").contains("zanahorias"))
    }

    @Test("A typo twin of a preference slug with the same polarity is superseded")
    func typoTwinSupersedes() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacga",
                                        content: "Al usuario no le gusta la remolacga"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacha",
                                        content: "Al usuario no le gusta la remolacha"))

        let keys = await store.records().compactMap(\.topicKey)
        #expect(keys == ["user/preference/remolacha"])
    }

    @Test("Opposite polarity or distant slugs are left alone")
    func typoGuardIsConservative() async {
        let dir = makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SQLiteMemoryStore(directory: dir)

        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacga",
                                        content: "Al usuario le gusta la remolacga"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/remolacha",
                                        content: "Al usuario no le gusta la remolacha"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/pera",
                                        content: "Al usuario no le gusta la pera"))
        await store.saveFact(MemoryFact(type: .preference, topicKey: "user/preference/pina",
                                        content: "Al usuario no le gusta la pina"))
        #expect(await store.records().count == 4)
    }
}
