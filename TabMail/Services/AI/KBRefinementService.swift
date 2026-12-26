/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Manages post-chat KB refinement, matching TB's `knowledgebase.js`.
/// When a chat session ends (idle > 30s), session turns are sent to the backend
/// with `system_prompt_kb_refine` to extract useful facts into the KB.
///
/// ADR-IOS-008: AI processing MUST exactly replicate TB addon architecture.
actor KBRefinementService {
    static let shared = KBRefinementService()

    private let backendClient: BackendClient

    /// Test seam, as `AIService.init(backendClient:)`: a client over a mock session.
    init(backendClient: BackendClient = BackendClient()) {
        self.backendClient = backendClient
    }

    /// Minimum exchanges (user+assistant pairs) before triggering refinement.
    /// Matches TB's `KB_PERIODIC.minPendingExchanges`.
    private static let minExchanges = 3

    /// Whether a refinement is currently in progress (serialized execution).
    private var isRunning = false

    // MARK: - Public API

    /// Refine the KB with turns from a completed chat session. A refine whose event came before a reset still
    /// runs after it (DS-REFINE-QUEUE).
    /// Matches TB's `kbUpdate(conversationHistory)`.
    /// Throws when the request failed, so the queued job is tried again; every other end is logged and returns.
    func refineKB(sessionTurns: [ChatTurn]) async throws {
        // Respect the AI setting (matches AIService.disableLLMCalls check)
        guard !AIService.isAIOff else {
            BackgroundSyncLogger.logDebug("[KBRefine] Skipped — AI calls disabled (privacy opt-out)")
            return
        }

        // Filter to meaningful messages (user + assistant only, skip structural turns)
        let meaningful = sessionTurns.filter { turn in
            (turn.role == "user" || turn.role == "assistant") && turn.type == "normal"
        }

        // Count exchanges (user+assistant pairs)
        let exchangeCount = meaningful.filter { $0.role == "user" }.count
        guard exchangeCount >= Self.minExchanges else {
            BackgroundSyncLogger.logDebug("[KBRefine] Only \(exchangeCount) exchanges (min \(Self.minExchanges)), skipping")
            return
        }

        // Serialize: skip if already running
        guard !isRunning else {
            BackgroundSyncLogger.logDebug("[KBRefine] Already running, skipping")
            return
        }
        isRunning = true
        defer { isRunning = false }

        BackgroundSyncLogger.logDebug("[KBRefine] Starting KB refinement (\(meaningful.count) messages, \(exchangeCount) exchanges)")

        // Build chat history text from session turns (matches TB's format)
        let chatHistory = Self.buildChatHistory(from: meaningful)

        // Current KB text, and the labels it shows, read in one brief hold of the prompt store: the
        // refine deletes only those whose text it drops, never a bullet that arrives while it runs
        // (DS-CAPTURE, DS-REFINE). Refused while the KB's upgrade is unsaved (DS-UNSAVED-UPGRADE) or while busy:
        // this pass is skipped, and the next refine runs as usual.
        guard case .read(let capture) = await PromptStore.shared.readBeforeAI(.kb, "KB refine") else {
            BackgroundSyncLogger.logDebug("[KBRefine] Skipped: the KB could not be read for editing")
            return
        }
        // Stored AI text: sent with its ids carried.
        let currentKB = PrivacyEncodedText(text: capture.text, values: capture.values)

        // Build system message matching TB's system_prompt_kb_refine format
        let currentTime = AIService.formatTimestampForAgent(Date())
        let systemMessage = CompletionsMessage(
            role: "system",
            content: "system_prompt_kb_refine",
            vars: [
                "current_user_kb_md": .encoded(currentKB),
                // Each answer in its stored form, carried with its own entries; the user's words are fresh (TB:
                // knowledgebase.js, `EncodedText.joined`).
                "chat_history": .request(chatHistory),
                "current_time": .string(currentTime),
                "reminder_retention_days": .int(14),
                "max_bullets": .int(200),
            ]
        )

        let request = CompletionsRequest(
            messages: [systemMessage],
            client_timezone: TimeZone.current.identifier,
            disable_tools: true
        )

        // Send to backend (BackendClient.sendCompletions has its own 120s timeout)
        let startTime = Date()
        do {
            let response = try await backendClient.sendCompletionsDirect(request, privacy: try PrivacyExchange.fresh(.text))

            let duration = Date().timeIntervalSince(startTime)
            BackgroundSyncLogger.logDebug("[KBRefine] Backend responded in \(String(format: "%.1f", duration))s")

            if let error = response.error, !error.isEmpty {
                BackgroundSyncLogger.logDebug("[KBRefine] Backend error: \(error)")
                throw response.ownKeyRefusal ?? BackendError.requestFailed(statusCode: 0)
            }

            guard let refinedKB = response.refined_kb else {
                BackgroundSyncLogger.logDebug("[KBRefine] No refined_kb in response")
                return
            }

            // The refined KB written in a second hold, refused with nothing written when the store
            // moved since the read (any edit, synced change, reset or restore) or demo
            // mode started or ended (DS-DEMO): the refine result is expendable. A saved write sends it
            // (Device Sync) and updates rawKB, which re-parses reminders via .onChange(of: rawKB) in
            // DynamicIslandChat.
            // Stored in its stored form, each hidden value its id, with its entries; an answer with nothing hidden
            // has none.
            let stored = response.privacyEncoded?.refinedKB ?? PrivacyEncodedText(text: refinedKB, values: .empty)
            let outcome = await PromptStore.shared.writeAfterRead(capture, text: stored.text, values: stored.values, "KB refine")

            BackgroundSyncLogger.logDebug("[KBRefine] KB refinement complete (\(outcome))")
        } catch where error is AIOffError || error is PrivacyFilterError {
            // Not a failure another try can mend: the job ends here.
            BackgroundSyncLogger.logDebug("[KBRefine] Ended: \(error)")
        } catch {
            let duration = Date().timeIntervalSince(startTime)
            BackgroundSyncLogger.logDebug("[KBRefine] Failed after \(String(format: "%.1f", duration))s: \(error)")
            throw error
        }
    }

    // MARK: - Private

    /// `[USER]:` or `[AGENT]:` as a reader could take it: any case, with anything between its characters that is no
    /// visible ASCII one: white space, characters that show nothing, letters of other scripts. Same rule on TB: `CHAT_MARK` in `knowledgebase.js`.
    private static let chatMark: NSRegularExpression = {
        // One set with a plain star: on a long run, a repeated group and `*+` overflow the matcher's stack, and it finds nothing.
        // U+017F and U+212A are an s and a k in any case, so they are not in the set, named or not.
        let gap = #"[^\x21-\x7E\u017F\u212A]*"#
        let words = ["USER", "AGENT"].map { $0.map(String.init).joined(separator: gap) }.joined(separator: "|")
        // Built once from a constant pattern; it cannot fail.
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: #"\[(\#(gap)(?:\#(words))\#(gap))\](?=\#(gap):)"#, options: .caseInsensitive)
    }()

    /// One turn of the chat the refine reads. The backend and the model tell the turns apart by the mark in front of each,
    /// so inside a turn that mark is written with round brackets. Only this copy changes, never the stored or shown chat.
    private static func chatTurn(_ role: String, _ text: String) -> String {
        "[\(role)]: " + chatMark.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "($1)")
    }

    /// Build [USER]/[AGENT] chat history text from session turns.
    /// Matches TB's format in `_kbUpdateImpl`.
    /// The turns as the refine's chat history: a user's words fresh, each answer an encoded part with its own entries,
    /// so only an answer's region vouches for its ids. An answer stored before entries were kept is left out.
    static func buildChatHistory(from turns: [ChatTurn]) -> PrivacyRequestText {
        var parts: [PrivacyRequestText] = []

        for turn in turns {
            switch turn.role {
            case "user":
                if let userMessage = turn.userMessage, !userMessage.isEmpty {
                    parts.append(.fresh(chatTurn("USER", userMessage)))
                }
            case "assistant":
                if turn.isSentToModel, !turn.content.isEmpty {
                    parts.append(.encoded(PrivacyEncodedText(text: chatTurn("AGENT", turn.content), values: PrivacyValues(json: turn.privacyValues))))
                }
            default:
                break
            }
        }

        return PrivacyEncodedText.joined(parts.enumerated().flatMap { index, part in index == 0 ? [part] : [.fresh("\n\n"), part] })
    }
}
