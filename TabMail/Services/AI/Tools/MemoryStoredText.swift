import Foundation

/// A memory row is stored AI text read back: the memory index holds a chat turn's text as stored (each hidden value its
/// token), and the row's entries are its turn's (`ChatHistoryTurn.privacyValues`), which the row lives and dies with
/// (`chatHistoryId` is the turn's primary key). `memory_read` and `memory_search` hand each row to the round's recorder
/// with those entries, so the row's own ids are carried and an answer naming one restores it. A row whose turn is gone
/// has no entries: its ids go as literals, visible, and the request still goes.
enum MemoryStoredText {
    /// The entries of each hit's turn, by `chatHistoryId`; a turn with none, or gone, is left out. A failed read leaves
    /// every row without entries (literals), and is logged.
    static func values(for hits: [MemoryHit]) async -> [String: PrivacyValues] {
        let ids = Array(Set(hits.map(\.chatHistoryId).filter { !$0.isEmpty }))
        guard !ids.isEmpty else { return [:] }
        do {
            var found: [String: PrivacyValues] = [:]
            for turn in try await ChatStore.shared.loadHistoryTurns(ids: ids) {
                let values = PrivacyValues(json: turn.privacyValues)
                if !values.isEmpty { found[turn.id] = values }
            }
            return found
        } catch {
            BackgroundSyncLogger.logDebug("[MemoryStoredText] turn entries unread: \(type(of: error))")
            return [:]
        }
    }

    /// A whole row as a tool writes it: an encoded text with its entries through the recorder when it has any, else the
    /// text as it is (fresh).
    static func piece(_ content: String, values: PrivacyValues, recorder: PrivacyToolRound) -> String {
        values.isEmpty ? content : recorder.encoded(content, values: values)
    }

    /// The keyed ids a person's search of `query` stands under, for the signed-in account's key: the whole query and
    /// each word, under every kind, each once. A turn keeps a value the agent hid as its id, so the search also finds
    /// it there. None with no key (signed out).
    static func searchIds(_ query: String) -> [String] {
        guard let key = try? PrivacyKeyStore.current(), case .success(let config) = PrivacyFilterConfig.bundled else { return [] }
        let whole = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var values: [String] = []
        for value in [whole] + whole.split(whereSeparator: \.isWhitespace).map(String.init) where !value.isEmpty && !values.contains(value) {
            values.append(value)
        }
        var seen: Set<String> = []
        return values.flatMap { value in config.kinds.map { key.id(kind: $0, value: Array(value.utf16)) } }
            .filter { seen.insert($0).inserted }
    }

    /// Each hit with its text as a person reads it: each token whose entry its turn holds decoded.
    static func shown(_ hits: [MemoryHit]) async -> [MemoryHit] {
        let stored = await values(for: hits)
        guard !stored.isEmpty else { return hits }
        return hits.map { hit in
            guard let values = stored[hit.chatHistoryId] else { return hit }
            return MemoryHit(chatHistoryId: hit.chatHistoryId, sessionId: hit.sessionId, role: hit.role, dateMs: hit.dateMs,
                             content: PrivacyStoredText.decode(hit.content, values: values), snippet: hit.snippet,
                             textScore: hit.textScore, vectorScore: hit.vectorScore, finalScore: hit.finalScore)
        }
    }

    /// A search's keyed ids, from the model's form of its query (`ToolInvocation.forwardedArguments`): each token's id,
    /// lower-cased, once, in order. A turn keeps a hidden value as its id (or plain, where the user typed it), so the
    /// search looks for both.
    static func modelFormIds(_ query: String, patterns: PrivacyPlaceholderPatterns) -> [String] {
        var seen: Set<String> = []
        return patterns.tokens(in: query).compactMap { token in
            let id = token.placeholder.id.lowercased()
            return seen.insert(id).inserted ? id : nil
        }
    }
}
