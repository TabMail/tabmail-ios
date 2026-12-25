/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import AVFoundation
import Foundation
import GRDB
import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// THE SYSTEM PROPERTIES pinned here (ios#1752), in every pill (the chat view's and the email
/// screen's):
///  1. A dictation that is listening ends when its host's card or sheet comes up over the pill
///     (`composeHostCovered`). Its words would still land in the input (`DictationController.finish`).
///  2. An automatic start still in its wait never fires under a card or sheet that came up during
///     it (on the email screen's pill, with a control that the same opening starts once).
///
/// The pill is hosted on an email with a test database, its dictation made by
/// `DynamicIslandChat._makeDictation`: a real `DictationController` whose microphone access the
/// test answers only at its end, so the dictation listens from the mic's tap and no microphone
/// opens. The mic is tapped as VoiceOver does; the cover comes as the host passes it.
@Suite("A card or sheet over a pill ends its live dictation", .serialized, .processGlobalState)
@MainActor
struct PillCoverStopsDictationTests {
    private static let account = "acc-cover-dictate"

    /// Never started: the dictation is still waiting for microphone access when the cover comes.
    final class UnusedCapture: AudioCapturing, @unchecked Sendable {
        func start(
            onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
            completion: @escaping @Sendable ((any Error)?) -> Void
        ) {}
        func stop() {}
    }

    /// The microphone access requests, answered (refused) when the test ends.
    @MainActor
    final class MicrophoneAccess {
        private var waiting: [CheckedContinuation<Bool, Never>] = []

        func request() async -> Bool {
            await withCheckedContinuation { waiting.append($0) }
        }

        func answer() {
            let all = waiting
            waiting = []
            for request in all { request.resume(returning: false) }
        }
    }

    /// Every dictation the pill made (SwiftUI may make its state's first value more than once).
    @MainActor
    final class Made {
        var dictations: [DictationController] = []
        var anyListening: Bool { dictations.contains { $0.isActive } }
    }

    @MainActor @Observable
    final class Model {
        var expanded = true
        var covered = false
        var holdsCard = false
    }

    struct Host: View {
        @Bindable var model: Model
        let message: MessageHeader
        let inChat: Bool

        var body: some View {
            VStack {
                Spacer()
                DynamicIslandChat(
                    message: message, isExpanded: $model.expanded,
                    replyField: inChat ? ChatReplyField() : nil, composeHostCovered: model.covered,
                    composeHostHoldsCard: model.holdsCard)
            }
            .environment(\.hasTabMailSession, true)
        }
    }

    private static func insertEmail(pool: DatabasePool) throws -> MessageHeader {
        _ = try FolderEpochTestFixture.makeAccount(id: account, provider: .gmail, pool: pool)
        try FolderEpochTestFixture.insertFolder(accountId: account, path: "INBOX", role: .inbox, pool: pool)
        let message = MessageHeader(
            messageId: "cover1", subject: "Lunch", from: "Alex Example", fromAddress: "alex@example.com",
            to: "\(account)@example.com", date: Date().addingTimeInterval(-600), snippet: "Noon?",
            folderId: MessageIdentity.folderId(accountId: account, folderPath: "INBOX"),
            accountId: account, folderPath: "INBOX", isInInbox: true)
        try pool.write { db in try message.insert(db) }
        return message
    }

    /// Hosts the pill (the chat view's or the email screen's) on an email with a test database,
    /// its dictation made by `_makeDictation`, and runs `body` with its model, its view and the
    /// dictations it made; every process-global setting is put back after.
    private func hosted<T>(
        inChat: Bool, autoDictation: Bool, expanded: Bool,
        _ body: (Model, UIView, Made) async throws -> T
    ) async throws -> T {
        let defaults = UserDefaults.standard
        let savedAuto = defaults.object(forKey: ChatPillState.autoDictationKey)
        let savedPrompt = defaults.object(forKey: ChatPillState.dictationPromptShownKey)
        let optOutStore = AIService.optOutStore
        let savedOptOut = optOutStore.object(forKey: AIService.optOutAllAIKey)
        let savedTips = OnboardingTipGate.onboardingComplete
        let gate = AISubscriptionGate.shared
        let gateWasActive = gate.isActive
        let (pool, directory, previous) = try FolderEpochTestFixture.makeAppDB()
        let access = MicrophoneAccess()
        let made = Made()
        DynamicIslandChat._makeDictation = {
            let dictation = DictationController(
                capture: UnusedCapture(),
                requestMicrophoneAccess: { await access.request() },
                isOnline: { true },
                isOptedOutOfAI: { false },
                wordFrequencies: { _ in [:] },
                emailBody: { _ in nil },
                corrections: nil,
                warmUp: {})
            made.dictations.append(dictation)
            return dictation
        }
        defer {
            DynamicIslandChat._makeDictation = nil
            access.answer()
            defaults.set(savedAuto, forKey: ChatPillState.autoDictationKey)
            defaults.set(savedPrompt, forKey: ChatPillState.dictationPromptShownKey)
            optOutStore.set(savedOptOut, forKey: AIService.optOutAllAIKey)
            OnboardingTipGate.onboardingComplete = savedTips
            if gateWasActive { gate.openGate() } else { gate.closeGate() }
            InstalledTestDatabaseLifetime.finish(previous: previous, pool: pool, directory: directory)
        }
        defaults.set(autoDictation, forKey: ChatPillState.autoDictationKey)
        defaults.set(true, forKey: ChatPillState.dictationPromptShownKey)
        optOutStore.set(false, forKey: AIService.optOutAllAIKey)
        OnboardingTipGate.onboardingComplete = false
        gate.openGate()
        let message = try Self.insertEmail(pool: pool)

        let model = Model()
        model.expanded = expanded
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: Host(model: model, message: message, inChat: inChat))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(500))

        return try await HostedAccessibility.withAutomation {
            let view = try #require(window.rootViewController?.view)
            return try await body(model, view, made)
        }
    }

    /// Hosts the open pill with no automatic start, taps its mic, then brings the host's cover up
    /// (`change`). Returns whether the pill's dictation was listening after the tap, and after that.
    private func listening(
        inChat: Bool, then change: @escaping (Model) -> Void = { $0.covered = true }
    ) async throws -> (afterTap: Bool, afterCover: Bool) {
        try await hosted(inChat: inChat, autoDictation: false, expanded: true) { model, view, made in
            let mic = HostedAccessibility.elements(under: view).first { $0.accessibilityLabel == "Dictate" }
            let labels = HostedAccessibility.labels(in: view)
            let tapped = mic?.accessibilityActivate() ?? false
            try #require(tapped, "the open pill's mic is on screen and takes the tap: \(labels.prefix(24))")
            try await Task.sleep(for: .milliseconds(300))
            let afterTap = made.anyListening

            // The host's card or sheet comes up over the pill.
            change(model)
            try await Task.sleep(for: .milliseconds(300))
            return (afterTap, made.anyListening)
        }
    }

    @MainActor
    final class Starts { var count = 0 }

    /// Opens the email screen's pill with Auto-Enable Dictation on and, when `cover`, brings the
    /// host's cover up 300 ms into the on-open start's 800 ms wait. Returns how many automatic
    /// starts fired, counted through `_autoStartHook` (no microphone).
    private func onOpenStarts(cover: Bool) async throws -> Int {
        let starts = Starts()
        DynamicIslandChat._autoStartHook = { starts.count += 1 }
        defer { DynamicIslandChat._autoStartHook = nil }
        return try await hosted(inChat: false, autoDictation: true, expanded: false) { model, _, _ in
            model.expanded = true
            if cover {
                try await Task.sleep(for: .milliseconds(300))
                model.covered = true
            }
            // Past the start's wait, with room for a late start to show.
            try await Task.sleep(for: .milliseconds(1500))
            return starts.count
        }
    }

    @Test("In the chat view, a card or sheet coming up ends the pill's live dictation")
    func chatPill() async throws {
        let result = try await listening(inChat: true)
        #expect(result.afterTap, "the mic's tap starts the dictation")
        #expect(!result.afterCover, "the cover ends it")
    }

    /// A new email's chat holds its card back while a picked photo loads (#2181).
    @Test("In the chat view, a host that only holds its card back leaves the pill's dictation running")
    func holdingTheCardKeepsDictating() async throws {
        let result = try await listening(inChat: true, then: { $0.holdsCard = true })
        #expect(result.afterTap, "the mic's tap starts the dictation")
        #expect(result.afterCover, "nothing covers the pill, so it goes on")
    }

    @Test("On the email screen, a card or sheet coming up ends the pill's live dictation")
    func emailScreenPill() async throws {
        let result = try await listening(inChat: false)
        #expect(result.afterTap, "the mic's tap starts the dictation")
        #expect(!result.afterCover, "the cover ends it")
    }

    @Test("Control: on the email screen, opening the pill with Auto-Enable Dictation on starts dictation once")
    func emailScreenOpenStarts() async throws {
        let count = try await onOpenStarts(cover: false)
        #expect(count == 1, "the start on open fires once (\(count))")
    }

    @Test("On the email screen, a card or sheet coming up during the start on open's wait cancels it")
    func emailScreenCoverDuringTheOpenWait() async throws {
        let count = try await onOpenStarts(cover: true)
        #expect(count == 0, "the waiting start never fires under the cover (\(count))")
    }
}
