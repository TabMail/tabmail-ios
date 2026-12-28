/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// Something compose is still loading into the email, as its question names it (#2125).
enum ComposeLoadingAttachment: Equatable, Sendable {
    /// A photo or video from the photo library: it has no name of its own.
    case photo
    /// A forwarded email's attachment, by its file name.
    case file(String)
    /// The forwarded email itself, whose text and files aren't on the phone yet (#2334).
    case original
}

/// What compose asks when an attachment takes long to load, or never lands (#2125): save the draft
/// without it, or take it off the email so it can be sent. A new email's chat asks it too, on Back and before its compose card opens. The attachments of a forwarded email are
/// named, so none is left out without the user knowing which.
struct ComposeLoadingQuestion: Equatable {
    enum Purpose { case save, send, leave }

    /// How many file names are written out before "and 4 more".
    static let namesShown = 3

    let purpose: Purpose
    let loading: [ComposeLoadingAttachment]

    private var names: [String] {
        loading.compactMap { item in
            switch item {
            case .file(let name): AttachmentFilename.displayLabel(name)
            // The title names it when nothing else loads.
            case .original: isOne ? nil : "the original email"
            case .photo: nil
            }
        }
    }
    private var isOne: Bool { loading.count == 1 }

    var title: String {
        if loading.contains(.original) { return "The original email is still loading" }
        if names.isEmpty { return isOne ? "A photo is still loading" : "Photos are still loading" }
        return isOne ? "An attachment is still loading" : "Attachments are still loading"
    }

    var message: String {
        switch purpose {
        case .save, .leave:
            let now = purpose == .save ? "save" : "leave"
            guard !names.isEmpty else { return "If you \(now) now, your draft is saved without \(them)." }
            return "If you \(now) now, your draft is saved without: \(list)."
        case .send:
            guard !names.isEmpty else { return "You can keep waiting, or remove \(them) from this email." }
            return "You can keep waiting, or remove \(isOne ? "this" : "these") from this email: \(list)."
        }
    }

    var leaveOutLabel: String {
        switch purpose {
        case .save: "Save without \(them)"
        case .send: "Remove \(them)"
        case .leave: "Leave without \(them)"
        }
    }
    var stayLabel: String { purpose == .send ? "Keep waiting" : "Stay" }

    private var them: String { isOne ? "it" : "them" }

    /// "report.pdf, plan.jpg and 2 photos"; past `namesShown` names, "a.pdf, b.pdf, c.pdf and 4 more".
    private var list: String {
        var text = names.prefix(Self.namesShown).joined(separator: ", ")
        let more = names.count - Self.namesShown
        if more > 0 { text += " and \(more) more" }
        let photos = loading.count - names.count
        if photos > 0 { text += "\(more > 0 ? "," : "") and \(photos) \(photos == 1 ? "photo" : "photos")" }
        return text
    }
}

/// Asks `question`, and says when everything has settled (`outstanding` is 0) and when the question
/// has gone, whichever way. In a `ViewModifier` because the compose body's alert chain is at the
/// type-checker's budget (see `AttachmentPreparationFailureAlert`).
struct ComposeLoadingQuestionAlert: ViewModifier {
    @Binding var question: ComposeLoadingQuestion?
    let outstanding: Int
    /// With the question as it was asked: more may have landed since.
    let leaveOut: (ComposeLoadingQuestion) -> Void
    let settled: () -> Void
    let closed: () -> Void

    func body(content: Content) -> some View {
        content.alert(
            question?.title ?? "", isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
            presenting: question
        ) { asked in
            Button(asked.leaveOutLabel, role: .destructive) { leaveOut(asked) }
            Button(asked.stayLabel, role: .cancel) {}
        } message: { asked in
            Text(asked.message)
        }
        .onChange(of: outstanding) { if outstanding == 0 { settled() } }
        .onChange(of: question == nil) { if question == nil { closed() } }
    }

    /// Returns once no alert is on the screen: a question closed by the app, not by a tap, is still
    /// there for a moment after `question` is nil.
    @MainActor
    static func waitUntilOffScreen() async {
        while ReportConcernConfirmation.topmost() is UIAlertController, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(ChatViewConfig.alertClosingCheckMilliseconds))
        }
    }
}

/// Stands in place of Send while attachments load. Once they have taken
/// `ChatViewConfig.newEmailPhotoWaitSeconds` it is a button that asks whether to remove them.
struct ComposePreparingAttachments: View {
    static let id = "composePreparingAttachments"
    let ask: () -> Void
    @State private var takesLong = false

    var body: some View {
        Group {
            if takesLong {
                Button(action: ask) { label }
            } else {
                label
            }
        }
        .accessibilityIdentifier(Self.id)
        .task {
            do { try await Task.sleep(for: .seconds(ChatViewConfig.newEmailPhotoWaitSeconds)) } catch { return }
            takesLong = true
        }
    }

    private var label: some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text("Preparing attachments…")
                .font(.subheadline)
        }
    }
}
