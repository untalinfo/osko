//
//  OSKOMemoryManager.swift
//  OSKO
//
//  Created by Oscar Info Giraldo on 6/11/26.
//

import Foundation
import os

protocol OSKOMemoryManaging: Actor {
    func warmUp()
    func saveObservation(content: String, tags: [String])
    /// Saves a validated, typed fact. Backends with `topic_key` upsert semantics replace an older fact with the
    /// same key; the default implementation stores the sentence as a plain observation.
    func saveFact(_ fact: MemoryFact)
    func retrieveRelevantMemories(for prompt: String) -> String
    /// True when `fact` is a like/dislike whose opposite polarity is already stored for the same item.
    /// LLM-sourced facts that conflict are dropped: only explicit user statements (rule extractor) may flip.
    func contradictsStoredPreference(_ fact: MemoryFact) -> Bool
}

extension OSKOMemoryManaging {
    func warmUp() {}

    func saveObservation(content: String) {
        saveObservation(content: content, tags: [])
    }

    func saveFact(_ fact: MemoryFact) {
        saveObservation(content: fact.content, tags: [fact.type.rawValue])
    }

    func contradictsStoredPreference(_ fact: MemoryFact) -> Bool { false }
}

/// OSKOMemoryManager implements a persistent observation store for OSKO.
/// Isolated to its own actor so JSON disk I/O never blocks the main actor.
actor OSKOMemoryManager: OSKOMemoryManaging {
    nonisolated struct Observation: Codable, Sendable {
        let id: UUID
        let content: String
        let timestamp: Date
        let tags: [String]

        init(id: UUID = UUID(), content: String, timestamp: Date = Date(), tags: [String] = []) {
            self.id = id
            self.content = content
            self.timestamp = timestamp
            self.tags = tags
        }

        private enum CodingKeys: String, CodingKey {
            case id
            case content
            case timestamp
            case tags
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
            self.content = try container.decode(String.self, forKey: .content)
            self.tags = (try? container.decode([String].self, forKey: .tags)) ?? []

            if let date = try? container.decode(Date.self, forKey: .timestamp) {
                self.timestamp = date
            } else if let isoString = try? container.decode(String.self, forKey: .timestamp),
                      let parsedDate = ISO8601DateFormatter().date(from: isoString) {
                self.timestamp = parsedDate
            } else {
                self.timestamp = Date()
            }
        }
    }

    nonisolated private static let maxObservations = 100
    private let logger = Logger(subsystem: "com.infodev.OSKO", category: "Memory")
    private let storageURL: URL
    private var cachedMemories: [Observation]?

    /// `~/Library/Application Support/OSKO` (shared by every memory backend).
    nonisolated static func defaultStorageDirectory() -> URL {
        let baseDir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return baseDir.appendingPathComponent("OSKO", isDirectory: true)
    }

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            self.storageURL = Self.defaultStorageDirectory().appendingPathComponent("osko_memory.json")
        }
    }

    /// Preloads observations from disk and triggers corrupt-file backup recovery immediately if needed.
    func warmUp() {
        let memories = loadMemories()
        let cleaned = memories.filter { !MemoryTextRules.isPollutedObservation($0.content) }
        if cleaned.count != memories.count {
            cachedMemories = cleaned
            saveToDisk(cleaned)
        }
    }

    /// Saves a new observation if it is non-empty, unpolluted, and not a duplicate, capping total stored entries.
    func saveObservation(content: String, tags: [String] = []) {
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty, !MemoryTextRules.isPollutedObservation(trimmedContent) else { return }

        var memories = loadMemories()
        let normalizedCandidate = MemoryTextRules.normalizeForComparison(trimmedContent)

        if memories.contains(where: { MemoryTextRules.normalizeForComparison($0.content) == normalizedCandidate }) {
            logger.debug("Skipping duplicate memory observation")
            return
        }

        let observation = Observation(
            id: UUID(),
            content: trimmedContent,
            timestamp: Date(),
            tags: tags
        )
        memories.append(observation)

        if memories.count > Self.maxObservations {
            memories.sort { $0.timestamp < $1.timestamp }
            memories = Array(memories.suffix(Self.maxObservations))
        }

        cachedMemories = memories
        saveToDisk(memories)
    }

    /// Retrieves up to 5 relevant observations for `prompt`.
    func retrieveRelevantMemories(for prompt: String) -> String {
        let memories = loadMemories()
        guard !memories.isEmpty else { return "" }

        let normalizedQuery = MemoryTextRules.normalizeFolded(prompt)
        let collapsedQuery = MemoryTextRules.collapseWords(normalizedQuery)
        let queryTokens = MemoryTextRules.tokenize(normalizedQuery)
        // "¿Quién eres?" asks about OSKO, never about the user: no identity boost, no user facts.
        if MemoryTextRules.isAssistantIdentityQuery(collapsedQuery: collapsedQuery) { return "" }
        let isIdentityQuery = MemoryTextRules.identityPhrases.contains(where: {
            MemoryTextRules.containsWholePhrase(collapsedQuery, phrase: $0)
        }) || queryTokens.contains(where: { MemoryTextRules.identityQueryTerms.contains($0) })
        let isNameQuery = queryTokens.contains(where: { MemoryTextRules.nameQueryTerms.contains($0) })

        var scoredObservations: [(observation: Observation, score: Int)] = []

        for obs in memories {
            let normalizedContent = MemoryTextRules.normalizeFolded(obs.content)
            let normalizedTags = obs.tags.map { MemoryTextRules.normalizeFolded($0) }
            let contentTokens = Set(MemoryTextRules.tokenize(normalizedContent))
            let tagTokens = Set(normalizedTags.flatMap { MemoryTextRules.tokenize($0) })
            var score = 0

            for token in queryTokens {
                if contentTokens.contains(token) || tagTokens.contains(token) {
                    score += 5
                }
            }

            if isIdentityQuery && MemoryTextRules.identityContentTerms.contains(where: {
                contentTokens.contains($0) || tagTokens.contains($0)
            }) {
                score += 5
            }

            // Name questions must surface the observation that actually states the name, ahead of
            // generically "identity-ish" facts that merely share "usuario"/"oscar"/"gusta".
            if (isNameQuery || isIdentityQuery) && MemoryTextRules.nameContentTerms.contains(where: {
                contentTokens.contains($0) || tagTokens.contains($0)
            }) {
                score += isNameQuery ? 20 : 10
            }

            if score > 0 {
                scoredObservations.append((obs, score))
            }
        }

        let topMemories = scoredObservations
            .sorted {
                if $0.score != $1.score {
                    return $0.score > $1.score
                }
                return $0.observation.timestamp > $1.observation.timestamp
            }
            .prefix(5)
            .map(\.observation.content)

        if topMemories.isEmpty {
            logger.debug("No relevant memories found for query")
            return ""
        }

        logger.debug("Retrieved \(topMemories.count, privacy: .public) relevant memories")
        return "MEMORIAS RECUPERADAS:\n- " + topMemories.joined(separator: "\n- ")
    }

    private func loadMemories() -> [Observation] {
        if let cachedMemories {
            return cachedMemories
        }

        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            cachedMemories = []
            return []
        }

        do {
            let data = try Data(contentsOf: storageURL)
            let decoded = try JSONDecoder().decode([Observation].self, from: data)
            cachedMemories = decoded
            return decoded
        } catch {
            logger.error("Failed to decode memory store: \(error.localizedDescription, privacy: .public)")
            let backupURL = storageURL.deletingLastPathComponent()
                .appendingPathComponent("osko_memory.corrupt.json")
            try? FileManager.default.removeItem(at: backupURL)
            try? FileManager.default.moveItem(at: storageURL, to: backupURL)
            cachedMemories = []
            return []
        }
    }

    private func saveToDisk(_ memories: [Observation]) {
        do {
            let directory = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(memories)
            try data.write(to: storageURL, options: .atomic)
            logger.debug("Saved \(memories.count, privacy: .public) memories atomically")
        } catch {
            logger.error("Failed to save memory store: \(error.localizedDescription, privacy: .public)")
        }
    }
}
