/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import TipKit

/// One section's frame in window space: a `List` row does not see a coordinate space named
/// on the `List`, so each row reads `.global` and the list's band is taken in the window too.
struct SectionVisibility: Equatable {
    let id: String
    let minY: CGFloat
    let maxY: CGFloat
}

private struct SectionVisibilityKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: [SectionVisibility] = []
    static func reduce(value: inout [SectionVisibility], nextValue: () -> [SectionVisibility]) {
        value.append(contentsOf: nextValue())
    }
}

private struct SectionInfo {
    let id: String
    let title: String
    let subtitle: String
    let color: Color
}

/// Compaction state that survives navigation. The underlying AIService task
/// keeps running when the user leaves the page; view-local @State would reset
/// the button and lose the result on re-entry, falsely suggesting failure.
@MainActor
@Observable
final class ActionCompactionMonitor {
    static let shared = ActionCompactionMonitor()

    private(set) var isRunning = false
    private(set) var statusMessage: String? = nil

    func start() {
        guard !isRunning else { return }
        isRunning = true
        statusMessage = nil
        // The tap, not the task's first turn, is where the action starts (DS-DEMO).
        let entered = PromptStore.switchesSeen
        Task {
            let result = await AIService.shared.compactActionRulesNow(entered: entered)
            switch result {
            case .applied(let opsCount):
                statusMessage = "Merged \(opsCount) rule\(opsCount == 1 ? "" : "s")"
            case .nothingToCompact:
                statusMessage = "Nothing to compact"
            case .skipped(let reason):
                statusMessage = reason
            case .failed(let message):
                statusMessage = "Error: \(message)"
            }
            isRunning = false
        }
    }
}

struct ActionRulesView: View {
    /// The guided tutorial's sample delete rule ("See rule"): the rules alone,
    /// with its coach card and the rule ringed.
    var tutorialRule: String?

    @State private var store = PromptStore.shared
    @State private var syncService = DeviceSyncService.shared
    @State private var showResetConfirmation = false
    @State private var activeSectionId: String = "settings"
    /// The list's visible band in the window, below the navigation bar (and the tutorial's
    /// coach card) and above the bottom safe area.
    @State private var listBand = MessageDetailView.ListBand(top: 0, bottom: 600)
    @AppStorage(PromptStore.actionCompactThresholdKey) private var actionCompactThreshold = PromptStore.defaultActionCompactThreshold
    @AppStorage(PromptStore.actionCompactThresholdCharsKey) private var actionCompactThresholdChars = PromptStore.defaultActionCompactThresholdChars
    @AppStorage(ActionCompactConfig.updatedAtKey) private var actionConfigUpdatedAt = ""

    /// What the backend receives: stored values with the legacy-default migration and range clamp.
    private var effectiveActionConfig: (rules: Int, chars: Int) {
        ActionCompactConfig.resolve(
            rules: actionCompactThreshold,
            chars: actionCompactThresholdChars,
            updatedAt: actionConfigUpdatedAt
        )
    }

    // Compaction state lives in the monitor so it survives navigation
    @State private var compaction = ActionCompactionMonitor.shared

    /// A user slider edit is the only local edit of the thresholds; values applied by
    /// Device Sync write UserDefaults directly and so never echo back. Demo mode keeps
    /// Device Sync timestamps untouched (ADR-IOS-038).
    private func broadcastActionConfigEdit() {
        guard !DemoModeStore.isDemoActive else { return }
        syncService.debouncedBroadcast(fields: [.actionConfig])
    }

    /// Persist BOTH effective values: the edit stamps the timestamp, after which stored
    /// values are read literally.
    private func setActionConfig(rules: Int, chars: Int) {
        actionCompactThreshold = rules
        actionCompactThresholdChars = chars
        broadcastActionConfigEdit()
    }

    private let syncTip = DeviceSyncTip()

    private let sections: [SectionInfo] = [
        SectionInfo(id: "delete", title: "Emails to Delete", subtitle: "Emails matching these rules will be suggested for deletion. Swipe to delete.", color: Theme.tagColor(.delete)),
        SectionInfo(id: "archive", title: "Emails to Archive", subtitle: "Emails matching these rules will be suggested for archiving.", color: Theme.tagColor(.archive)),
        SectionInfo(id: "reply", title: "Emails to Reply", subtitle: "Emails matching these rules will be flagged as needing a reply.", color: Theme.tagColor(.reply)),
        SectionInfo(id: "none", title: "Emails to Mark as None", subtitle: "Emails that don't fit other categories.", color: Theme.tagColor(.none)),
    ]

    /// Pseudo-section for the threshold-settings area at the top of the form —
    /// the nav title reads "Action Classification" until a rule section
    /// dominates the viewport.
    private let settingsSection = SectionInfo(
        id: "settings",
        title: "Action Classification",
        subtitle: "",
        color: .clear
    )

    private var activeSection: SectionInfo {
        if activeSectionId == settingsSection.id { return settingsSection }
        return sections.first { $0.id == activeSectionId } ?? settingsSection
    }

    var body: some View {
        rulesForm
            .safeAreaInset(edge: .top) {
                if tutorialRule != nil {
                    TutorialCoachView(host: .actionRules)
                        .padding(.vertical, 8)
                }
            }
    }

    private var rulesForm: some View {
        Form {
            TipView(syncTip)
                .listRowBackground(Color.clear)

            // The tutorial shows the rules only: the thresholds and Compact now
            // write real settings and call the AI.
            if tutorialRule == nil {
            Section {
                Group {
                    Label {
                        Text("Rules threshold: \(effectiveActionConfig.rules)")
                    } icon: {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(.primary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(effectiveActionConfig.rules) },
                            set: { setActionConfig(rules: Int($0), chars: effectiveActionConfig.chars) }
                        ),
                        in: Double(PromptStore.actionCompactThresholdRange.lowerBound)...Double(PromptStore.actionCompactThresholdRange.upperBound),
                        step: Double(PromptStore.actionCompactThresholdStep)
                    )

                    Label {
                        Text("Size threshold: \(effectiveActionConfig.chars) chars")
                    } icon: {
                        Image(systemName: "text.alignleft")
                            .foregroundStyle(.primary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(effectiveActionConfig.chars) },
                            set: { setActionConfig(rules: effectiveActionConfig.rules, chars: Int($0)) }
                        ),
                        in: Double(PromptStore.actionCompactThresholdCharsRange.lowerBound)...Double(PromptStore.actionCompactThresholdCharsRange.upperBound),
                        step: Double(PromptStore.actionCompactThresholdCharsStep)
                    )

                    Button {
                        compaction.start()
                    } label: {
                        HStack {
                            if compaction.isRunning {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Compacting…")
                            } else {
                                Label("Compact now", systemImage: "arrow.triangle.merge")
                            }
                        }
                    }
                    .disabled(compaction.isRunning)

                    if let msg = compaction.statusMessage {
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .background(sectionTracker("settings"))
            } header: {
                Text("Rules are automatically merged during refinement when either limit is exceeded.")
                    .textCase(nil)
            }
            .listRowBackground(Palette.boxBg)
            }

            Group {
            Section {
                BulletListEditor(store: store, section: .deleteRules, highlightedItem: tutorialRule)
                    .background(sectionTracker("delete"))
            } header: {
                sectionHeader(title: "Emails to Delete", count: store.bullets(.deleteRules).count, subtitle: "Emails matching these rules will be suggested for deletion. Swipe to delete.", color: Theme.tagColor(.delete))
            }

            Section {
                BulletListEditor(store: store, section: .archiveRules)
                    .background(sectionTracker("archive"))
            } header: {
                sectionHeader(title: "Emails to Archive", count: store.bullets(.archiveRules).count, subtitle: "Emails matching these rules will be suggested for archiving.", color: Theme.tagColor(.archive))
            }

            Section {
                BulletListEditor(store: store, section: .replyRules)
                    .background(sectionTracker("reply"))
            } header: {
                sectionHeader(title: "Emails to Reply", count: store.bullets(.replyRules).count, subtitle: "Emails matching these rules will be flagged as needing a reply.", color: Theme.tagColor(.reply))
            }

            Section {
                BulletListEditor(store: store, section: .noneRules)
                    .background(sectionTracker("none"))
            } header: {
                sectionHeader(title: "Emails to Mark as None", count: store.bullets(.noneRules).count, subtitle: "Emails that don't fit other categories.", color: Theme.tagColor(.none))
            }
            }
            .listRowBackground(Palette.boxBg)

            if tutorialRule == nil {
            Section {
                Button(role: .destructive) {
                    showResetConfirmation = true
                } label: {
                    HStack {
                        Spacer()
                        Text("Reset to Defaults")
                        Spacer()
                    }
                }
                // A tap here keeps the keyboard, as on Add (`BulletListEditor`): this is the list's last row.
                .textInputBoxRow()
            }
            .listRowBackground(Palette.boxBg)
            }
        }
        // Compaction of a large rules file can run for minutes — keep the screen
        // awake while it runs and this page is frontmost (same pattern as speech;
        // the modifier releases automatically when the page disappears).
        .keepScreenAwake(while: compaction.isRunning)
        // The form's own frame is already the visible band: it starts below the navigation bar
        // (and the tutorial's coach card) and ends above the bottom safe area, while its rows
        // scroll under the bar. Its `safeAreaInsets` repeat those same heights, so adding them
        // would count the bar twice (measured hosted, #1793).
        .onGeometryChange(for: MessageDetailView.ListBand.self) { proxy in
            let frame = proxy.frame(in: .global)
            return MessageDetailView.ListBand(top: frame.minY, bottom: frame.maxY)
        } action: { listBand = $0 }
        .onPreferenceChange(SectionVisibilityKey.self) { vis in
            guard let best = Self.dominantSection(vis, in: listBand) else { return }
            if best != activeSectionId {
                activeSectionId = best
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.previewPaneBg)
        .scrollDismissesKeyboard(.interactively)
        .dismissKeyboardOnTap()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    if activeSection.id != settingsSection.id {
                        Circle().fill(activeSection.color).frame(width: 8, height: 8)
                    }
                    Text(activeSection.title)
                        .font(.headline)
                        .lineLimit(1)
                }
            }
        }
        .refreshable {
            guard syncService.isAutoEnabled else { return }
            syncService.syncNow()
            try? await Task.sleep(for: .milliseconds(500))
        }
        .confirmationDialog("Reset to Default?", isPresented: $showResetConfirmation) {
            Button("Reset", role: .destructive) {
                store.gesture("reset action rules") { hold in
                    try hold.reset(.action)
                    return .saved
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will replace your action classification rules with the defaults.")
        }
    }

    /// The section with the most visible height inside the list's visible band. Heights are
    /// summed per id: the settings tracker and each rule editor emit one entry per row, so
    /// summing weighs each area by all its rows. A row under the bar counts nothing (the
    /// clamp), never less than nothing.
    nonisolated static func dominantSection(_ vis: [SectionVisibility], in band: MessageDetailView.ListBand) -> String? {
        var totals: [String: CGFloat] = [:]
        for v in vis {
            totals[v.id, default: 0] += max(0, min(v.maxY, band.bottom) - max(v.minY, band.top))
        }
        return totals.max(by: { $0.value < $1.value })?.key
    }

    private func sectionTracker(_ id: String) -> some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            Color.clear.preference(
                key: SectionVisibilityKey.self,
                value: [SectionVisibility(id: id, minY: frame.minY, maxY: frame.maxY)]
            )
        }
    }

    private func sectionHeader(title: String, count: Int, subtitle: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title)
                Text("(\(count))")
                    .foregroundStyle(.secondary)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
