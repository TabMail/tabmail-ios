/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import DeclaredAgeRange
import SwiftUI
import GRDB
import TipKit

/// Set to `true` to force both consent gate and AI consent to show on every launch (for UI testing).
/// Resets the AppStorage flags at init so the real flow runs each time.
/// Set to `false` (or remove) once testing is done.
private let DEBUG_ALWAYS_SHOW_GATES = false

struct RootView: View {
    @Environment(NavigationStore.self) private var navigationStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasTabMailSession = ScreenshotMode.isActive || TabMailAuthService.hasSession()
    @AppStorage(AgeAndTermsConsent.completedKey) private var hasCompletedConsentGate = false
    /// The AI choice, in the App Group suite with the opt-out (`AIConsentPolicy`): the
    /// notification extension reads both.
    @AppStorage(AIService.aiChoiceMadeKey, store: AIService.optOutStore) private var hasSeenAIConsent = false
    /// Opt Out of AI, observed so views that show the device's AI setting redraw.
    @AppStorage(AIService.optOutAllAIKey, store: AIService.optOutStore) private var aiOptedOut = false
    @AppStorage("hasSeenPushConsent") private var hasSeenPushConsent = false
    // The demo's own age and terms flag. The AI choice is the device's
    // (`hasSeenAIConsent` above), in the demo too.
    @AppStorage("demo.hasCompletedConsentGate") private var demoHasCompletedConsentGate = false
    private var tutorial: TutorialCoordinator { TutorialCoordinator.shared }
    /// The first-launch tutorial welcome (`TutorialProgress.markWelcomePending`).
    @State private var showsTutorialWelcome = TutorialProgress().isWelcomePending
    @State private var demoSeedingComplete = false
    @State private var demoStartError: String?
    @Bindable private var demoStore = DemoModeStore.shared
    /// Stays false until one-time migrations finish.
    /// Provider connections + sync run in the background after the UI is visible.
    /// For returning users (system-kill restart), defaults to true so the inbox
    /// appears immediately without a splash screen flash.
    @State private var isStartupComplete: Bool
    /// Pending account deletion state (checked on every launch)
    @State private var pendingDeletionDate: String?
    @State private var pendingDeletionRequestId: String?
    /// iCloud setup prompt state (Feature 2 — post-Apple sign-in)
    @State private var showAccountGoneAlert = false
    @State private var showSignedOutAlert = false
    @State private var showSubscriptionLapsedAlert = false
    /// True while checking /whoami for prior consent — show splash instead of consent gate
    @State private var isCheckingConsent = false
    /// App Store age assurance (`AppStoreAgeCheck`), asked at launch and on
    /// every foreground. `.minor` / `.unconfirmed` cover the whole app.
    @State private var appStoreAge: AppStoreAgeCheck.Status = .notChecked
    /// Orders the age check and the significant update notice (`AppStoreAgeCheck.Runner`).
    @State private var appStoreAgeRunner = AppStoreAgeCheck.Runner()
    /// Set when an earlier significant update notice for this version never
    /// returned: the banner offers it instead of an unasked call (#1010).
    @State private var significantUpdateBannerVersion: String?
    /// The one-time "new look" choice (`ChatViewNewLookChoice`), read once per launch so it
    /// never replaces a screen the user is on; it shows after every onboarding gate.
    @State private var showsNewLookChoice: Bool
    /// The one-time database upgrade (ADR-IOS-121): its banner and its screen.
    @State private var databaseUpgrade = DatabaseUpgrade.shared
    @Environment(\.requestAgeRange) private var requestAgeRange
    /// Set while signing out after a failed age check: the person has just
    /// read why, so the generic "Signed Out" alert is not shown on top.
    @State private var suppressNextSignedOutAlert = false
    /// The "Deletion Scheduled" confirmation of an account deletion that just
    /// signed out (`AccountDeletionReceipt`), shown as a sheet in place of the
    /// "Signed Out" alert. In memory only.
    @State private var deletionReceipt: AccountDeletionReceipt.Receipt?

    // MARK: - Undo-send toast state
    // Exact authority for the retained Draft generation behind a confirmed
    // cancellation lives in `PendingSendService.reopenSnapshot`, set by the one
    // undo-and-reopen path the toast and a chat bubble share. RootView hands it to
    // UndoReopenCompose so it binds to that retained Draft without accepting a
    // replacement owner or generation.
    private var pendingSendService: PendingSendService { PendingSendService.shared }

    /// Sync status values — observed once here and published to descendants via
    /// Environment. Centralising here keeps the observer alive across sidebar
    /// unmounts and gives both InboxView and MailNavigationView the same feed.
    @State private var syncStatusPhase: SyncPhase?
    @State private var syncStatusLast: Date?
    @State private var syncStatusFailed = false
    @State private var syncStatusNow = Date()

    private let syncScheduler = SyncScheduler.shared

    init() {
        // Debug: reset gate flags on every launch so all gate screens show
        if DEBUG_ALWAYS_SHOW_GATES {
            UserDefaults.standard.set(false, forKey: AgeAndTermsConsent.completedKey)
            AIService.optOutStore.set(false, forKey: AIService.aiChoiceMadeKey)
            UserDefaults.standard.set(false, forKey: "hasSeenPushConsent")
        }

        // For returning users (system-kill restart), skip the splash screen entirely.
        // The GRDB data is already on disk — show the inbox immediately with cached data.
        // Fresh installs (no DB, no consent) will go through the normal gated flow.
        let onboardingDone = UserDefaults.standard.bool(forKey: AgeAndTermsConsent.completedKey)
            && AIService.optOutStore.bool(forKey: AIService.aiChoiceMadeKey)
            && UserDefaults.standard.bool(forKey: "hasSeenPushConsent")
            && !DEBUG_ALWAYS_SHOW_GATES
        let isReturningUser = UserDefaults.standard.bool(forKey: "hasLaunchedBefore")
            && onboardingDone
        _isStartupComplete = State(initialValue: isReturningUser)
        _showsNewLookChoice = State(initialValue: ChatViewNewLookChoice().isDue(aiOn: ChatViewConfig.isAIOn))

    }

    private var hasEmailAccounts: Bool {
        navigationStore.isInitialLoadComplete && !navigationStore.accounts.isEmpty
    }

    @ViewBuilder
    private var routedContent: some View {
        // The App Store's age answer outranks everything, demo and the
        // account-less mail client included: it is about the person using
        // this device, not about a TabMail account.
        if appStoreAge.blocksApp {
            AppStoreAgeGateView(status: appStoreAge) {
                await checkAppStoreAge()
            }
        } else if demoStore.isActive {
            // Demo mode wins over all other routing. Runs the same age and terms
            // screen as production with its own demo flag, and the AI screen
            // only while the device has no AI choice; that answer is the
            // device's AI setting, used by the demo and the app. The guided
            // tutorial skips both: it is scripted and sends nothing anywhere
            // (ADR-IOS-038 amendment 2026-10-21).
            if !demoHasCompletedConsentGate && !tutorial.isRunning {
                ConsentGateView(persistsToBackend: false, onComplete: {
                    withAnimation { demoHasCompletedConsentGate = true }
                }, onIneligible: {
                    await DemoModeService.shared.exit()
                })
            } else if !hasSeenAIConsent && !tutorial.isRunning {
                AIConsentView { aiEnabled in
                    // Records the device's AI choice. Nothing is requeued: the
                    // demo has no real inbox mail held for the choice. Signing
                    // in on a device with no mail account clears this answer
                    // (`TabMailAuthService`), so the real AI screen asks again.
                    withAnimation { AIService.recordAIChoice(aiEnabled: aiEnabled, resume: {}) }
                }
            } else if !demoSeedingComplete {
                DemoSeedingSplash()
                    // Keyed by the demo run, not `isActive`: a demo that ends
                    // and starts again while this splash is still animating
                    // out gets the same splash back, with its finished task
                    // and `isActive` true both times. The new run's id starts
                    // its setup.
                    .task(id: demoStore.chatAdmission) {
                        guard demoStore.isActive, !demoSeedingComplete else { return }
                        // The demo run this setup is for. If it ends during the
                        // splash (a notification tap ends the tutorial), setup
                        // stops early and must not mark the next run seeded.
                        let run = demoStore.chatAdmission
                        do {
                            try await DemoModeService.shared.completeSetup()
                            guard DemoModeStore.admits(run) else { return }
                            // The lesson's first step is set BEFORE the inbox
                            // appears: a view built at `.starting` missed a
                            // step change made in the same frames, leaving
                            // the scroll-to-row and tag highlight unset.
                            tutorial.seedingFinished()
                            withAnimation { demoSeedingComplete = true }
                        } catch {
                            BackgroundSyncLogger.logDebug("[RootView] Demo setup failed: \(error)")
                            demoStartError = error.localizedDescription
                            await DemoModeService.shared.exit()
                        }
                    }
            } else if tutorial.step == .finished {
                TutorialFinishView(signedIn: tutorial.startedSignedIn)
            } else {
                MailNavigationView()
            }
        } else if hasEmailAccounts && !hasTabMailSession {
                // Email-only mode: accounts exist but no TabMail session (post-sign-out).
                // Skip all TabMail gates (consent, AI consent) — go straight to sidebar.
                // AI features are gated by hasTabMailSession in child views.
                // nil selection shows sidebar (not auto-navigated into inbox content).
                if !isStartupComplete {
                    SplashView()
                } else {
                    VStack(spacing: 0) {
                        if let deletionDate = pendingDeletionDate {
                            DeletionBanner(deletionDate: deletionDate) {
                                await cancelDeletion()
                            }
                        }
                        if let version = significantUpdateBannerVersion {
                            SignificantUpdateBanner(version: version) {
                                Task { await openSignificantUpdateNotice() }
                            }
                        }
                        if databaseUpgrade.needsUpgrade {
                            DatabaseUpgradeBanner {
                                Task { await databaseUpgrade.openNotice() }
                            }
                        }
                        MailNavigationView(initialSelection: nil)
                    }
                    .task { await databaseUpgrade.checkAfterLaunch() }
                }
            } else if !navigationStore.isInitialLoadComplete {
                // Still loading accounts from GRDB — show splash (not login)
                // to avoid a flash of LoginView when accounts exist but haven't loaded yet.
                SplashView()
            } else if !hasTabMailSession && showsTutorialWelcome {
                // First launch of a fresh install only: the tutorial welcome
                // comes before sign-in. Start, Skip and Sign in all dismiss it
                // for good; Skip and Sign in land on the login below.
                TutorialWelcomeView(onStart: {
                    await tutorial.start(.actOnEmail, hasTabMailSession: false)
                    // Only the screen goes away: the pending flag stays until the
                    // tutorial ends (`onChange(of: tutorial.isRunning)`), so a
                    // force-quit mid-tutorial relaunches into the welcome, not
                    // sign-in. A failed start keeps the welcome up for a retry.
                    guard tutorial.isRunning else { return }
                    withAnimation { showsTutorialWelcome = false }
                }, onSkip: {
                    dismissTutorialWelcome()
                })
            } else if !hasTabMailSession {
                // No email accounts AND no session → onboarding login.
                // Post the SAME notification the sheet-presented login paths
                // post: the `.tabMailDidSignIn` receiver below flips
                // `hasTabMailSession`, restores per-user consent state
                // (which lets the `canStartAccountServices` handler connect
                // Device Sync), and — critically — revalidates
                // `AISubscriptionGate` via `/whoami`. Pre-fix (issue #56)
                // this branch flipped the flag inline and skipped all of
                // that, so the onboarding path never asked the backend for
                // entitlement and routed active subscribers to the paywall
                // on the gate's hydrated default.
                TabMailLoginView(onPlayTutorial: {
                    withAnimation { showsTutorialWelcome = true }
                }) {
                    NotificationCenter.default.post(name: .tabMailDidSignIn, object: nil)
                }
            } else if !hasCompletedConsentGate {
                if isCheckingConsent {
                    SplashView()
                } else {
                    ConsentGateView(onComplete: {
                        withAnimation { hasCompletedConsentGate = true }
                    }, onIneligible: {
                        await signOutAfterFailedAgeCheck()
                    })
                }
            } else if let pending = PendingAccountAdd.shared.pending {
                // Deferred Gmail/Outlook account-add gate. Set by
                // `TabMailLoginView.signInMergedGoogle/Microsoft`,
                // committed here on Connect, discarded on Later.
                pendingAccountGate(pending)
            } else if navigationStore.accounts.isEmpty {
                AddAccountGeneralView()
            } else if !hasSeenAIConsent {
                AIConsentView { aiEnabled in
                    // Persist the user's AI choice (the opt-out, then the
                    // choice itself) and, with AI enabled, queue the inbox
                    // mail that arrived while this screen was open.
                    AIService.recordAIChoice(aiEnabled: aiEnabled)
                    // Arm or disarm the plan-picker latch. Every arm writes
                    // an explicit value — the pre-fix code fell through both
                    // arms for an active subscriber with AI enabled, leaving
                    // a stale `true` armed (issue #56). The authority bit
                    // keeps a UserDefaults-hydrated `isActive` from counting
                    // as "already subscribed" for a user whose /whoami has
                    // not landed yet. The entitlement-aware consumer in
                    // MailNavigationView is the second layer; see
                    // PendingPlanNavigationLatch.
                    PendingPlanNavigationLatch.recordAfterAIConsent(
                        aiEnabled: aiEnabled,
                        gateIsActive: AISubscriptionGate.shared.isActive,
                        gateIsAuthoritative: AISubscriptionGate.shared.lastAuthoritativeApplyAt != nil
                    )
                    withAnimation { hasSeenAIConsent = true }
                }
            } else if !hasSeenPushConsent {
                PushConsentView { _ in
                    withAnimation { hasSeenPushConsent = true }
                }
        } else if !isStartupComplete {
            SplashView()
        } else if showsNewLookChoice {
            ChatViewNewLookChoiceView { _ in
                withAnimation { showsNewLookChoice = false }
            }
        } else {
            VStack(spacing: 0) {
                if let deletionDate = pendingDeletionDate {
                    DeletionBanner(deletionDate: deletionDate) {
                        await cancelDeletion()
                    }
                }
                if let version = significantUpdateBannerVersion {
                    SignificantUpdateBanner(version: version) {
                        Task { await openSignificantUpdateNotice() }
                    }
                }
                if databaseUpgrade.needsUpgrade {
                    DatabaseUpgradeBanner {
                        Task { await databaseUpgrade.openNotice() }
                    }
                }
                MailNavigationView()
            }
            .task { await databaseUpgrade.checkAfterLaunch() }
        }
    }

    private func dismissTutorialWelcome() {
        TutorialProgress().dismissWelcome()
        withAnimation { showsTutorialWelcome = false }
        if !tutorial.isRunning { requestPushPermissionAfterTutorial() }
    }

    /// The "Couldn't undo" alerts, one fixed host per source
    /// (`UndoFailureAlertHost`): a move notice that waited behind the Send
    /// notice gets an alert of its own once the Send one is dismissed.
    private var undoFailureAlertHosts: some View {
        ZStack {
            UndoFailureAlertHost(source: .send)
            UndoFailureAlertHost(source: .move)
        }
    }

    /// The launch-time notification request (TabMailApp.init) waits while the
    /// first-launch welcome or the tutorial is up: no permission prompt
    /// during them. Asked here once they are done.
    private func requestPushPermissionAfterTutorial() {
        guard !ScreenshotMode.isActive && !ScreenshotMode.isSplashMode else { return }
        Task { await PushNotificationService.shared.requestPermissionAndRegister() }
    }

    /// True when the user has cleared every onboarding gate. Drives
    /// `OnboardingTipGate.onboardingComplete` so TipKit tips stay
    /// suppressed during the consent flow (each tip has a
    /// `#Rule(OnboardingTipGate.$onboardingComplete) { $0 == true }`
    /// rule). Mirrors the same conditions `routedContent` uses to
    /// decide whether to show the inbox.
    private var allOnboardingGatesPassed: Bool {
        hasTabMailSession
            && hasCompletedConsentGate
            && PendingAccountAdd.shared.pending == nil
            && !navigationStore.accounts.isEmpty
            && hasSeenAIConsent
            && hasSeenPushConsent
    }

    /// Device Sync and push registration need a TabMail session that has
    /// passed the age and terms screen; the push and device-sync workers refuse
    /// anything else (`consent_required`).
    private var canStartAccountServices: Bool {
        hasTabMailSession && hasCompletedConsentGate
    }

    var body: some View {
        // ZStack, NOT bare `routedContent`: the `.task`s below must hang on a
        // stable node. `routedContent` is a @ViewBuilder conditional, and a
        // branch flip fires disappear/appear on it — cancelling and
        // restarting every `.task` in this chain. Two of those tasks write
        // the very state routedContent branches on (isCheckingConsent,
        // isStartupComplete), the same self-cancellation footgun that caused
        // the Account-page infinite spinner (see ADR-IOS-054 amendment /
        // PROJECT_MEMORY stuck-isLoading rule).
        ZStack {
            routedContent
        }
        // Demo with AI enabled (or the tutorial, whose chat is scripted) is
        // treated as having a TabMail session so chat / inline-edit surfaces
        // don't render "Sign in to TabMail" locks. Demo without AI keeps the
        // env false, which cooperates with the AI-disabled rendering of those surfaces.
        .environment(\.hasTabMailSession, hasTabMailSession || (demoStore.isActive && !demoStore.hidesAIContent))
        .publishSyncStatusEnvironment(phase: syncStatusPhase, last: syncStatusLast, failed: syncStatusFailed, now: syncStatusNow)
        .observeSyncStatus(phase: $syncStatusPhase, last: $syncStatusLast, failed: $syncStatusFailed, now: $syncStatusNow, tag: "Root")
        .task(id: allOnboardingGatesPassed) {
            // Flip the global TipKit gate once all consent screens
            // are cleared. Parameter writes are persisted by TipKit,
            // so on subsequent launches the value stays `true` and
            // tips behave normally. Setting `false` while gates are
            // pending re-suppresses tips on a fresh install or after
            // a sign-out that reset the gates.
            // Tips stay hidden while the demo runs (owner V5, 2026-10-20):
            // every tip shows once (`MaxDisplayCount(1)`) and TipKit state
            // outlives the demo, so a tip seen on sample mail would never
            // appear on the user's own mail.
            OnboardingTipGate.onboardingComplete = allOnboardingGatesPassed && !demoStore.isActive
        }
        .task(id: demoStore.isActive) {
            // Demo entry/exit also flips the tip gate.
            OnboardingTipGate.onboardingComplete = allOnboardingGatesPassed && !demoStore.isActive
        }
        // Undo-send toast (Gmail-style) — mounted at RootView so it persists
        // across compose dismiss + navigation.
        .modifier(PendingSendToastPresenter())
        // Demo Mode banner — bottom overlay; persists across all in-app
        // navigation. Compose's `fullScreenCover` covers it during edit;
        // banner re-appears on dismiss. Suppressed for debug-menu entry
        // (demo recording) — exit + counter reset live in the debug menu.
        .overlay(alignment: .bottom) {
            // The tutorial's coach cards carry their own Skip, and it makes
            // no AI calls, so it has no allowance to show.
            if demoStore.isActive && demoSeedingComplete && !demoStore.enteredFromDebugMenu && !tutorial.isRunning {
                DemoBanner(aiEnabled: hasSeenAIConsent && !aiOptedOut)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        // Tutorial: a refused mail action says why, where the app's other
        // toasts sit (below the inbox's bottom bar).
        .overlay(alignment: .bottom) {
            TutorialLockedToast()
                .padding(.bottom, ToastPlacementConfig.bottomPadding)
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: pendingSendService.visibleToast?.id)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: demoStore.isActive)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: tutorial.lockedNotice)
        .alert("Could not start demo", isPresented: Binding(
            get: { demoStartError != nil || tutorial.startError != nil },
            set: { if !$0 { demoStartError = nil; tutorial.startError = nil } }
        )) {
            Button("OK", role: .cancel) { demoStartError = nil; tutorial.startError = nil }
        } message: {
            Text(demoStartError ?? tutorial.startError ?? "")
        }
        // Undo-send was not confirmed. `PendingSendService.undoAndReopen()` made no
        // cancellation change and left the toast in place. The durable Send may
        // still be queued or may already be sending, so this alert says only that
        // the Undo attempt did not take; it never promises the message was stopped.
        // A refused move Undo (`UndoService.undoFailureMessage`) shows the same
        // kind of notice: nothing was moved back, or, when other parts of the
        // Undo did come back, some messages were not. See `undoFailureAlertHosts`.
        .background(undoFailureAlertHosts)
        .onReceive(NotificationCenter.default.publisher(for: .demoModeDidExit)) { _ in
            demoSeedingComplete = false
            tutorial.demoDidExit()
        }
        .onChange(of: tutorial.isRunning) { _, running in
            if !running {
                // Finished or skipped: the first-launch welcome is done for good.
                TutorialProgress().dismissWelcome()
                requestPushPermissionAfterTutorial()
            }
        }
        // A notification tap during the guided tutorial ends it (owner V5),
        // here because RootView stays mounted through the tutorial's splash
        // and finish screens, where MailNavigationView is not. The pending
        // link stays stored for the restored inbox to open.
        .onReceive(NotificationCenter.default.publisher(for: .proactiveNotificationTapped).receive(on: DispatchQueue.main)) { _ in
            guard tutorial.isRunning else { return }
            BackgroundSyncLogger.logDebug("[RootView] Notification tap during the tutorial: ending it first")
            Task { await tutorial.end() }
        }
        // Undo-Send reopen: the Outbox cancellation was confirmed and the Draft
        // row remains durable. UndoReopenCompose resolves the snapshot's exact
        // owner/generation authority and binds the fresh ComposeView to that row;
        // `PendingSendService.undoAndReopen()` already returned that row to Drafts in the
        // cancellation's own write, or reports that it did not (the compose then
        // opens as unsaved).
        .modifier(UndoReopenPresenter())
        // The one-time database upgrade: its notice, then its progress and result
        // (ADR-IOS-121). A full-screen cover cannot be swiped away: Later and
        // Done close it, and nothing closes it while the upgrade runs.
        .fullScreenCover(isPresented: $databaseUpgrade.isPresented) {
            DatabaseUpgradeView(upgrade: databaseUpgrade)
        }
        // loadInitialData() is called eagerly in TabMailApp.init() (after DB creation)
        // so isInitialLoadComplete is already true before the first render.
        .task {
            // Removed-account debt must drain even when the removed account was
            // the last mail account. The account-scoped startup task below is
            // deliberately gated on a non-empty list and cannot provide this.
            await PushNotificationService.shared.retryPendingRemovedAccountCleanups()
        }
        .task {
            // App Store age assurance at launch; the foreground pass repeats it.
            await checkAppStoreAge()
        }
        .task(id: navigationStore.accounts.isEmpty) {
            // Re-trigger when accounts transition from empty → non-empty
            guard !navigationStore.accounts.isEmpty else { return }

            // INSTRUMENTATION (2026-08-06): everything from here down to the
            // inner `Task {}` below runs SYNCHRONOUSLY on the main actor, and it
            // is kicked post-first-paint — i.e. straight into the ~1320ms
            // main-thread block a device capture showed immediately after first
            // paint, ~606ms of which held no marks at all. Only two of these
            // steps logged anything (`[Keychain] Migrated…`, `NetworkMonitor:
            // start()`), and neither line carries a timestamp, so the stretch
            // was unattributable. Mark each boundary.
            let postPaintSetupT0 = CFAbsoluteTimeGetCurrent()
            BootProfiler.mark("RootView: post-paint @MainActor setup START (keychain migrate + network monitor + reminder cache)")

            // Start lightweight setup immediately (these are fast and don't block UI).
            KeychainHelper.migrateAccessibility()
            let keychainDoneAt = CFAbsoluteTimeGetCurrent()
            BootProfiler.mark("RootView: KeychainHelper.migrateAccessibility \(Int((keychainDoneAt - postPaintSetupT0) * 1000))ms @MainActor")
            NetworkMonitor.shared.start()
            ReminderBuilder.setupCacheInvalidation()
            BootProfiler.mark("RootView: NetworkMonitor.start + ReminderBuilder.setupCacheInvalidation \(Int((CFAbsoluteTimeGetCurrent() - keychainDoneAt) * 1000))ms @MainActor")

            // For returning users, isStartupComplete is already true from init —
            // inbox is visible immediately with cached GRDB data.
            // For new users, show inbox now (one-time data resets already ran
            // synchronously in AppDatabase.init, so the DB is already migrated).
            isStartupComplete = true
            BootProfiler.mark("RootView: isStartupComplete=true (@MainActor state write — triggers a re-render)")

            // In screenshot mode, skip all provider connections and sync —
            // the seeded GRDB data is sufficient for rendering screenshots.
            guard !ScreenshotMode.isActive else {
                return
            }

            let manager = AccountManager.shared
            let accounts = navigationStore.accounts

            // Connect providers + reconcile, then let the foreground poll sync.
            // Startup data resets already happened at DB-open (StartupMigrations
            // runs in AppDatabase.init before the pool is exposed), so there's no
            // migrate-vs-sync ordering to manage here anymore.
            Task {
                // Connect all active accounts CONCURRENTLY. connectAccount blocks up
                // to SyncConfig.connectTimeoutSeconds on a slow/flaky network; the old
                // serial loop meant N accounts = up to N×timeout before any provider
                // was live — and sync (which needs a connected provider) waited that
                // long. The AccountManager actor serializes the per-account bookkeeping
                // while the provider.connect() network waits OVERLAP (actor reentrancy),
                // so providers come up in ~one timeout total and new mail starts flowing
                // as soon as the first account connects.
                // This whole block is fire-and-forget (a detached Task), so it does
                // NOT gate first paint — the marks below time the NETWORK path (the
                // prime cold-boot-slow suspect), which runs in parallel with paint.
                let connectT0 = CFAbsoluteTimeGetCurrent()
                BootProfiler.mark("RootView: connect loop START (\(accounts.filter { $0.isActive }.count) active accounts) — async, does NOT gate paint")
                await withTaskGroup(of: Void.self) { group in
                    for account in accounts where account.isActive {
                        group.addTask {
                            if await manager.provider(for: account) == nil {
                                try? await manager.connectAccount(account)
                            }
                        }
                    }
                }
                BootProfiler.mark("RootView: connect loop DONE in \(Int((CFAbsoluteTimeGetCurrent() - connectT0) * 1000))ms (all providers connect-attempted)")

                // If any account failed auth, navigate to settings
                if !AccountManagerState.shared.authFailedAccounts.isEmpty {
                    NotificationCenter.default.post(name: .navigateToSettings, object: nil)
                }

                // iCloud setup is now handled inline in the consent
                // flow (via `PendingAccountAdd` set in
                // `TabMailLoginView` after Apple sign-in), so no
                // post-onboarding sheet is needed here anymore.

                await manager.reconcilePendingOperations()
                BootProfiler.mark("RootView: reconcilePendingOperations done")
                await BackfillAIQueue.shared.repopulateFromDatabase()
                BootProfiler.mark("RootView: BackfillAIQueue.repopulate done")
                // Notify UI before sync — background push may have already synced
                // data while app was suspended. Reload from GRDB immediately so
                // the user sees current state, then sync finds any remaining changes.
                NotificationCenter.default.post(name: .inboxDataDidChange, object: nil)
                BootProfiler.mark("RootView: posted inboxDataDidChange (UI reload from GRDB)")
                // Sync is handled by startForegroundPolling(), which `ForegroundPollStart`
                // calls once the scene is active with an account (at mount, and on a change).
                // Do NOT call foregroundSyncAll() here — it races with the poll's sync,
                // causing every full sync to run twice (doubled API calls, IMAP connections, DB writes).
            }

            // Wire up AI cache probe handler (Device Sync: respond to peer probes with local GRDB cache)
            // Probe keys are RFC 2822 Message-ID headers without angle brackets (device-independent)
            DeviceSyncService.shared.aiCacheProbeHandler = { keys, fields in
                let wantSummary = fields == nil || fields!.contains("summary")
                let wantAction = fields == nil || fields!.contains("action")
                let wantReply = fields == nil || fields!.contains("reply")
                var results = [String: AICacheResult]()
                let dbPool = AppDatabase.dbPool
                for key in keys {
                    BackgroundSyncLogger.logDebug("[AIProbe] Looking up key: \"\(key)\" (fields=\(fields ?? ["all"]))")
                    // Match by rfc822MessageId (stored normalized, no angle brackets).
                    // Fetch ALL copies (inbox + all mail + etc.) because fetchLimit=1
                    // could return the All Mail copy which has no AI data (AI is inbox-scoped).
                    let headers: [MessageHeader]
                    let normalizedKey = EmailFilter.normalizeMessageId(key)
                    do {
                        headers = try dbPool.read { db in
                            try MessageHeader
                                .filter(Column("rfc822MessageId") == normalizedKey)
                                .limit(5)
                                .fetchAll(db)
                        }
                    } catch {
                        BackgroundSyncLogger.logDebug("[AIProbe] Fetch error for key \"\(key)\": \(error)")
                        continue
                    }

                    // Pick the best copy: prefer the one with the most AI data.
                    // Gmail stores the same message in Inbox + All Mail; only the
                    // inbox copy has AI data. Without this, fetchLimit=1 could
                    // return the empty All Mail copy.
                    var bestHeader: MessageHeader?
                    var bestScore = 0
                    for h in headers {
                        var score = 0
                        if h.summaryBlurb != nil { score += 1 }
                        if h.actionTag != nil { score += 1 }
                        if h.suggestion != nil { score += 1 }
                        if score > bestScore {
                            bestScore = score
                            bestHeader = h
                        }
                    }

                    if let header = bestHeader, bestScore > 0 {
                        let hasSummary = wantSummary && header.summaryBlurb != nil
                        let hasAction = wantAction && header.actionTag != nil
                        let hasReply = wantReply && header.suggestion != nil
                        BackgroundSyncLogger.logDebug("[AIProbe] Found \(headers.count) match(es) for key \"\(key)\" — best: summary=\(hasSummary ? "present" : "nil"), action=\(header.actionTag?.rawValue ?? "nil"), reply=\(hasReply ? "present" : "nil")")

                        var result = AICacheResult()
                        if hasSummary {
                            var summary = AICacheSummary(blurb: header.summaryBlurb ?? "")
                            summary.todos = header.summaryTodos
                            summary.reminderDate = header.reminderDate
                            summary.reminderTime = header.reminderTime
                            summary.reminderContent = header.reminderContent
                            summary.values = AICacheAnswer.values(header.storedPrivacyValues, for: [
                                summary.blurb, summary.todos, summary.reminderContent])
                            result.summary = summary
                        }
                        if hasAction, let action = header.actionTag {
                            result.action = action.rawValue
                        }
                        if hasReply, let reply = header.suggestion?.body, !reply.isEmpty {
                            result.reply = reply
                            result.replyValues = AICacheAnswer.values(header.storedPrivacyValues, for: [reply])
                        }
                        if result.summary != nil || result.action != nil || result.reply != nil {
                            results[key] = result
                        } else {
                            BackgroundSyncLogger.logDebug("[AIProbe] Header matched but no requested fields populated for key \"\(key)\" — skipping")
                        }
                        continue
                    }

                    // No MessageHeader with AI data — fall through to MessageAICache
                    // (survives header deletion from stale detection)
                    BackgroundSyncLogger.logDebug("[AIProbe] Found \(headers.count) header(s) but none with AI data for key \"\(key)\" — checking MessageAICache")
                    do {
                        if let cached = try dbPool.read({ db in
                            try MessageAICache
                                .filter(Column("rfc822MessageId") == normalizedKey)
                                .fetchOne(db)
                        }) {
                            var result = AICacheResult()
                            if wantSummary, let blurb = cached.summaryBlurb, !blurb.isEmpty {
                                var summary = AICacheSummary(blurb: blurb)
                                summary.todos = cached.summaryTodos
                                summary.reminderDate = cached.reminderDate
                                summary.reminderTime = cached.reminderTime
                                summary.reminderContent = cached.reminderContent
                                summary.values = AICacheAnswer.values(cached.storedPrivacyValues, for: [
                                    summary.blurb, summary.todos, summary.reminderContent])
                                result.summary = summary
                            }
                            if wantAction, let action = cached.actionTag {
                                result.action = action.rawValue
                            }
                            if wantReply, let reply = cached.suggestion?.body, !reply.isEmpty {
                                result.reply = reply
                                result.replyValues = AICacheAnswer.values(cached.storedPrivacyValues, for: [reply])
                            }
                            if result.summary != nil || result.action != nil || result.reply != nil {
                                results[key] = result
                                BackgroundSyncLogger.logDebug("[AIProbe] Cache hit for key \"\(key)\" (from MessageAICache)")
                            } else {
                                BackgroundSyncLogger.logDebug("[AIProbe] Cache entry found but no matching fields for key \"\(key)\"")
                            }
                        } else {
                            BackgroundSyncLogger.logDebug("[AIProbe] No match for key \"\(key)\" in headers or cache")
                        }
                    } catch {
                        BackgroundSyncLogger.logDebug("[AIProbe] Cache lookup error for key \"\(key)\": \(error)")
                    }
                }
                return results
            }

            // Auto-connect Device Sync (requires TabMail session for JWT auth)
            if hasTabMailSession {
                DeviceSyncService.shared.connect()
            }
            BootProfiler.mark("RootView: post-paint @MainActor setup DONE \(Int((CFAbsoluteTimeGetCurrent() - postPaintSetupT0) * 1000))ms total (probe handler installed, deviceSync=\(hasTabMailSession))")
        }
        .task(id: hasTabMailSession) {
            // Check if user already consented on web/TB — auto-skip consent gate
            guard hasTabMailSession, !hasCompletedConsentGate, !DEBUG_ALWAYS_SHOW_GATES, !ScreenshotMode.isActive else { return }
            isCheckingConsent = true
            defer { isCheckingConsent = false }
            do {
                let accountInfo = try await BackendClient().fetchAccountInfo()
                if accountInfo.consentRequired == false {
                    BackgroundSyncLogger.logDebug("[RootView] User already consented (web/TB) — skipping consent gate")
                    withAnimation { hasCompletedConsentGate = true }
                }
            } catch BackendError.accountGone {
                BackgroundSyncLogger.logDebug("[RootView] Account no longer exists — showing account gone alert")
                NotificationCenter.default.post(name: .tabMailAccountGone, object: nil)
                return
            } catch BackendError.unauthorized {
                // Check if auth permanently failed (account deleted/token revoked)
                let tokenState = await TabMailTokenCoordinator.shared.validToken()
                if case .permanentFailure = tokenState {
                    BackgroundSyncLogger.logDebug("[RootView] Auth permanently failed — showing account gone alert")
                    NotificationCenter.default.post(name: .tabMailAccountGone, object: nil)
                    return
                }
                BackgroundSyncLogger.logDebug("[RootView] /whoami unauthorized (transient) — showing consent gate")
            } catch {
                // Non-fatal — user will see the consent gate and can consent natively
                BackgroundSyncLogger.logDebug("[RootView] /whoami consent check failed: \(error) — showing consent gate")
            }
        }
        // Pending-deletion check, deliberately its OWN task rather than a tail
        // of the consent task above: that one returns early once
        // `hasCompletedConsentGate` is true (it is `@AppStorage`, so true for
        // every returning user), which skipped this check on every cold launch
        // and left `DeletionBanner` — the only way to cancel a scheduled
        // deletion — unreachable for the bulk of the 30-day grace window.
        .task(id: hasTabMailSession) {
            guard hasTabMailSession, !ScreenshotMode.isActive else {
                pendingDeletionDate = nil
                pendingDeletionRequestId = nil
                return
            }
            // Non-fatal: a failed check just leaves the banner hidden.
            do {
                let status = try await BillingClient().checkDeletionStatus()
                pendingDeletionDate = status.pending ? status.deletion_date : nil
                pendingDeletionRequestId = status.pending ? status.request_id : nil
            } catch {
                BackgroundSyncLogger.logDebug("[RootView] Deletion status check failed: \(error)")
            }
        }
        .onChange(of: hasTabMailSession) { old, new in
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[RootView] hasTabMailSession \(old) -> \(new)")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tabMailDidSignOut).receive(on: DispatchQueue.main)) { _ in
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[RootView] received .tabMailDidSignOut")
            }
            // Save consent gate state for the current user before clearing (per-account)
            saveConsentStateForCurrentUser()
            // The outgoing account's `/whoami` must not vouch for the next
            // sign-in: forget this process's authoritative-apply marker so
            // the plan-picker latch consumer waits for a fresh response.
            AISubscriptionGate.shared.noteSignedOut()
            withAnimation {
                hasTabMailSession = false
                hasCompletedConsentGate = false
                // AI consent (hasSeenAIConsent) is device-level — not cleared on sign-out
                // (a sign-in on a device with no mail account clears it).
                // Apple 5.1.2(i) disclosure is about app behavior, not account identity.
                pendingDeletionDate = nil
                pendingDeletionRequestId = nil
            }
            // A deletion that signed out shows its confirmation instead: the
            // deletion screen left with the signed-in branch.
            if let receipt = AccountDeletionReceipt.take() {
                deletionReceipt = receipt
            } else if !suppressNextSignedOutAlert {
                showSignedOutAlert = true
            }
            suppressNextSignedOutAlert = false
        }
        .alert("Signed Out", isPresented: $showSignedOutAlert) {
            Button("OK") {}
        } message: {
            Text("You have been signed out of TabMail. Your email accounts and messages remain on this device. Sign in again to use AI features and push notifications.")
        }
        .sheet(item: $deletionReceipt) { receipt in
            ScrollView {
                AccountDeletionConfirmation(
                    scheduledDateText: receipt.scheduledDateText,
                    showsAppleManualStop: receipt.showsAppleManualStop,
                    errorMessage: nil
                ) {
                    deletionReceipt = nil
                }
            }
            .background(Palette.previewPaneBg)
        }
        .onReceive(NotificationCenter.default.publisher(for: .tabMailAccountGone).receive(on: DispatchQueue.main)) { _ in
            if DebugModeManager.isLoggingEnabled() {
                BackgroundSyncLogger.logDebug("[RootView] received .tabMailAccountGone")
            }
            showAccountGoneAlert = true
        }
        .alert("Account No Longer Available", isPresented: $showAccountGoneAlert) {
            Button("OK") {
                if !TabMailAuthService.completeSession(mode: .deactivate) {
                    // Keep the account-gone state visible and retryable. Never
                    // claim sign-out while the authoritative pointer remains.
                    DispatchQueue.main.async { showAccountGoneAlert = true }
                }
            }
        } message: {
            Text("Your TabMail account no longer exists. You have been signed out. Your email accounts and messages remain on this device.")
        }
        .alert("Subscription Ended", isPresented: $showSubscriptionLapsedAlert) {
            Button("Choose a Plan") {
                NotificationCenter.default.post(name: .navigateToPlanPicker, object: nil)
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text(
                "Your account was kept, but your subscription ended during the 30 days before deletion "
                    + "and could not be restored. Choose a plan to subscribe again."
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .tabMailDidSignIn).receive(on: DispatchQueue.main)) { _ in
            // Idempotent BACKSTOP only. The authoritative epoch bump happens at
            // the session write in `TabMailAuthService`, which is where identity
            // actually changes; this notification is posted by UI callers after
            // a network round-trip, far too late to fence a prior account's
            // in-flight /whoami. Passing the live subject makes this a no-op
            // when the write already opened the epoch, and still opens one if
            // some path reached here without going through those save sites.
            AISubscriptionGate.shared.noteSignedIn(userId: TabMailAuthService.getSession()?.userId)
            withAnimation { hasTabMailSession = true }
            // Restore consent state for the signed-in user (avoids re-showing consent)
            restoreConsentStateForCurrentUser()
            // Reopen AI subscription gate — new login may have active subscription
            Task { await Self.revalidateAISubscriptionGate() }
            // Device Sync and push registration start in the
            // `canStartAccountServices` handler below, once this account has
            // also passed the age and terms screen — right away when the
            // restore above already says so.
        }
        .onChange(of: canStartAccountServices) { _, canStart in
            guard canStart else { return }
            // Reconnect Device Sync after sign-in / consent.
            DeviceSyncService.shared.connect()
            // Re-establish this install's push registration. Sign-out releases
            // it, so a sign-out → sign-in without leaving the app would
            // otherwise have nothing registered until the next foreground pass.
            Task { await TabMailAuthService.restorePushRegistrationAfterSignIn() }
        }
        // The one place the screen starts foreground polling: the scene active,
        // an account, not screenshot mode; read at mount and on every change
        // (#1331 cold launch, #1327 first account). The unit-test host counts as
        // screenshot mode: it never syncs (`ForegroundPollStart.isUnitTestHost`).
        .modifier(ForegroundPollStart(
            hasAccounts: !navigationStore.accounts.isEmpty,
            screenshotMode: ScreenshotMode.isActive || ForegroundPollStart.isUnitTestHost,
            start: { syncScheduler.startForegroundPolling() }
        ))
        .onChange(of: scenePhase) { _, phase in
            let phaseName = phase == .active ? "active" : (phase == .background ? "background" : "inactive")
            BootProfiler.mark("◐ scenePhase → \(phaseName) (accounts=\(navigationStore.accounts.count))")
            switch phase {
            case .active:
                Task {
                    await PushNotificationService.shared.retryPendingRemovedAccountCleanups()
                }
                // Foreground polling starts in `ForegroundPollStart` above, not
                // here: this handler does not run for the phase RootView mounts
                // with, which a foreground cold launch already has (#1331).
                // IOS-OUTBOX-001: the launch `.task` above is reconciliation's
                // only other trigger, so a send stranded `.sending`/`sentAt ==
                // nil` stayed stranded for the whole session — the drain selects
                // `.queued` only and the Outbox UI offers no gesture for a
                // `sending` row. Foreground is the second trigger. The drain
                // latch checked inside is what keeps the double-send firewall
                // intact; see `reconcileOutboxOnForeground`.
                Task { await AccountManager.shared.reconcileOutboxOnForeground() }
                // Reconnect Device Sync if needed (e.g., returning from background)
                DeviceSyncService.shared.reconnectIfNeeded()
                // The App Store's age answer can change while backgrounded.
                Task { await checkAppStoreAge() }
                // Check for overdue reminders that may have been missed while backgrounded
                Task { await ProactiveNotifyService.shared.onForegroundReturn() }
                // Revalidate AI subscription gate if closed (user may have subscribed externally)
                Task { await Self.revalidateAISubscriptionGate() }
            case .background:
                syncScheduler.stopPolling()
                // A save point for unsent chat words a failed write left unsaved (ADR-IOS-117).
                ChatFieldWords.shared.saveUnwritten()
                // Give in-flight backfill ~30s to finish its current chunk
                syncScheduler.requestBackgroundGracePeriod()
                syncScheduler.scheduleBackgroundSync()
                syncScheduler.scheduleBackgroundAIProcessing()
                // Disconnect Device Sync to save resources in background
                DeviceSyncService.shared.disconnect()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    /// Revalidate AI subscription gate via whoami.
    /// Opens the gate if subscription is active, closes it if not.
    private static func revalidateAISubscriptionGate() async {
        // Capture the sign-in epoch BEFORE the network await: if the user
        // signs out while this fetch is in flight, the response describes
        // the OLD account and must not be applied (see `applyIfCurrentEpoch`).
        let generation = AISubscriptionGate.shared.signInGeneration
        do {
            let info = try await BackendClient().fetchAccountInfo()
            // Single seam: opens/closes the gate AND records whether this
            // account's free trial has ended (drives the sidebar banner copy).
            AISubscriptionGate.shared.applyIfCurrentEpoch(info, fetchedInGeneration: generation)
            // Feed the inbox usage-throttle banner from this same always-on
            // foreground /whoami fetch — no extra poll.
            UsageThrottleStore.shared.update(from: info)
        } catch {
            BackgroundSyncLogger.logDebug("[AISubscriptionGate] Revalidation failed: \(error)")
        }
    }

    @ViewBuilder
    private func pendingAccountGate(_ pending: PendingAccountAdd.Pending) -> some View {
        switch pending.provider {
        case .gmail:
            AddAccountGmailOutlookView(
                provider: .gmail,
                email: pending.email,
                onConnect: { try await commitGmailOutlookAdd(provider: .gmail, email: pending.email) },
                onLater: {
                    withAnimation { PendingAccountAdd.shared.clear() }
                }
            )
        case .outlook:
            AddAccountGmailOutlookView(
                provider: .outlook,
                email: pending.email,
                onConnect: { try await commitGmailOutlookAdd(provider: .outlook, email: pending.email) },
                onLater: {
                    withAnimation { PendingAccountAdd.shared.clear() }
                }
            )
        case .icloud:
            AddAccountICloudView(
                detectedEmail: pending.email,
                onConnected: {
                    await finishPendingAccountAdd()
                },
                onLater: {
                    withAnimation { PendingAccountAdd.shared.clear() }
                }
            )
        }
    }

    /// Finish a successful account-add: refresh the sidebar store BEFORE
    /// clearing `PendingAccountAdd`. The router re-evaluates synchronously
    /// when `pending` clears, but `navigationStore.accounts` is otherwise
    /// only repopulated ~100ms later via the debounced
    /// `.backgroundDataDidChange` listener (see `NavigationStore.loadInitialData`).
    /// Without refreshing first, the router falls through to
    /// `navigationStore.accounts.isEmpty` and briefly flashes
    /// `AddAccountGeneralView` (the generic "Add Account" screen) in that gap —
    /// the intermittent "blink, looks like nothing happened" after adding an
    /// iCloud account. Refreshing first guarantees `accounts` is populated, so
    /// the router moves straight to the next gate.
    @MainActor
    private func finishPendingAccountAdd() async {
        await navigationStore.refresh()
        withAnimation { PendingAccountAdd.shared.clear() }
    }

    /// Commit the deferred Gmail/Outlook add. Caller is the
    /// **Connect** button on `AddAccountGmailOutlookView`. This is
    /// where the *second* OAuth fires: the first one (in
    /// `TabMailLoginView`) only requested identity scopes, so we now
    /// run a full-scope OAuth (Gmail/Calendar) with `loginHint` set
    /// to the user's email so they don't see an account picker.
    ///
    /// Throws on real failures (network, server, OAuth error) so the
    /// gate can display them inline. Cancellations (ASWebAuth Code=1
    /// or `CancellationError`) are also thrown — the view catches
    /// them silently and keeps the gate visible. **Later** is the
    /// only route to `AddAccountGeneralView`; failure does not
    /// silently drop the user there.
    private func commitGmailOutlookAdd(
        provider: AddAccountGmailOutlookView.Provider,
        email: String
    ) async throws {
        let oauth = await AccountManager.shared.oauthService
        switch provider {
        case .gmail:
            let tokens = try await oauth.authenticateGoogle(loginHint: email)
            _ = try await AccountManager.shared.addGmailAccountWithTokens(tokens)
        case .outlook:
            let tokens = try await oauth.authenticateMicrosoft(loginHint: email)
            _ = try await AccountManager.shared.addOutlookAccountWithTokens(tokens)
        }
        // Success: refresh the sidebar store, then clear pending so the gate
        // dismisses straight to the next step (no stale-empty-accounts flash).
        await finishPendingAccountAdd()
    }

    // MARK: - Age Checks

    /// Ask the App Store for the person's age (`AppStoreAgeCheck`). A failed
    /// region lookup (`.notChecked`) keeps the previous answer. A notice that
    /// never returns does not hold up later age checks (`AppStoreAgeCheck.Runner`).
    private func checkAppStoreAge() async {
        guard !ScreenshotMode.isActive else { return }
        await appStoreAgeRunner.pass(
            check: { await AppStoreAgeCheck.run(request: requestAgeRange) },
            apply: { status in
                let shown = AppStoreAgeCheck.shown(previous: appStoreAge, checked: status)
                if shown != appStoreAge {
                    withAnimation { appStoreAge = shown }
                }
            },
            hasStalledNotice: { AppStoreAgeCheck.SignificantUpdate.hasStalledNotice() },
            acknowledge: { await applySignificantUpdate(AppStoreAgeCheck.acknowledgeSignificantUpdate()) }
        )
    }

    /// The banner's tap: the person opens Apple's notice themselves.
    private func openSignificantUpdateNotice() async {
        await appStoreAgeRunner.acknowledgeOnly {
            await applySignificantUpdate(AppStoreAgeCheck.acknowledgeSignificantUpdate(userAsked: true))
        }
    }

    private func applySignificantUpdate(_ outcome: AppStoreAgeCheck.SignificantUpdate.Outcome) {
        switch outcome {
        case .none: significantUpdateBannerVersion = nil
        case .offerBanner(let version): significantUpdateBannerVersion = version
        }
    }

    /// OK on the age and terms screen's refusal: the account deletion has
    /// been requested; leave the account and drop any account add that was
    /// waiting on this screen.
    private func signOutAfterFailedAgeCheck() async {
        suppressNextSignedOutAlert = true
        PendingAccountAdd.shared.clear()
        if !(await TabMailAuthService.signOut()) {
            suppressNextSignedOutAlert = false
        }
    }

    // MARK: - Per-Account Consent Gate Persistence

    /// Save consent gate state keyed by the signed-in user's ID.
    /// Called before sign-out so re-signing in can restore it.
    /// AI consent (hasSeenAIConsent) is device-level and not saved per-user.
    private func saveConsentStateForCurrentUser() {
        guard let userId = TabMailAuthService.getSession()?.userId else { return }
        UserDefaults.standard.set(hasCompletedConsentGate, forKey: "consent_gate_\(userId)")
    }

    /// Restore consent gate state for the newly signed-in user.
    /// If this user previously completed the consent gate, skip it.
    private func restoreConsentStateForCurrentUser() {
        guard let userId = TabMailAuthService.getSession()?.userId else { return }
        let consentKey = "consent_gate_\(userId)"
        if UserDefaults.standard.object(forKey: consentKey) != nil {
            hasCompletedConsentGate = UserDefaults.standard.bool(forKey: consentKey)
        }
    }

    private func cancelDeletion() async -> Bool {
        guard let response = await BillingClient.matchingCancelAccountDeletionReceipt(
            requestId: pendingDeletionRequestId,
            cancel: { requestId in
                try await BillingClient().cancelAccountDeletion(requestId: requestId)
            }
        ) else { return false }

        pendingDeletionDate = nil
        pendingDeletionRequestId = nil
        showSubscriptionLapsedAlert = response.subscriptionLapsedDuringGrace
        BackgroundSyncLogger.logDebug("[RootView] Account deletion cancelled")
        return true
    }
}

/// Banner shown when user has a pending account deletion.
private struct DeletionBanner: View {
    let deletionDate: String
    let onCancel: () async -> Bool
    @State private var isCancelling = false
    @State private var showError = false

    private var formattedDate: String {
        if let date = Date.fromISO8601(deletionDate) {
            return date.formatted(date: .long, time: .omitted)
        }
        return deletionDate
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Account deletion scheduled")
                    .font(.subheadline.bold())
                Text(
                    "Permanently deleted on \(formattedDate). " +
                        "Tap Keep Account to stop the account deletion."
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                isCancelling = true
                showError = false
                Task {
                    let success = await onCancel()
                    isCancelling = false
                    if !success {
                        showError = true
                    }
                }
            } label: {
                if isCancelling {
                    ProgressView()
                        .controlSize(.small)
                } else if showError {
                    Text("Retry")
                        .font(.subheadline.bold())
                } else {
                    // "Keep Account", not "Cancel" — next to a deletion banner
                    // "Cancel" reads as "dismiss this banner".
                    Text("Keep Account")
                        .font(.subheadline.bold())
                }
            }
            .buttonStyle(.bordered)
            .tint(showError ? .red : .orange)
            .disabled(isCancelling)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.1))
    }
}

extension Notification.Name {
    static let tabMailDidSignOut = Notification.Name("tabMailDidSignOut")
    static let tabMailDidSignIn = Notification.Name("tabMailDidSignIn")
    static let navigateToSettings = Notification.Name("navigateToSettings")
    static let navigateToAccount = Notification.Name("navigateToAccount")
    /// Posted by the inbox usage-throttle banner (Basic, budget exhausted) to
    /// open the plan picker. MailNavigationView routes to `.planPicker`.
    static let navigateToPlanPicker = Notification.Name("navigateToPlanPicker")
    /// Posted by the inbox usage-throttle banner (BYOK, no own key) to open the
    /// AI Provider settings — provider selection AND key management both live
    /// there. MailNavigationView routes to `.prompts` (TabMail Settings) and
    /// scrolls to the "AI Provider" section.
    static let navigateToAIProvider = Notification.Name("navigateToAIProvider")
    /// Posted after GRDB writes that affect visible UI (e.g., backfill inserts).
    /// Views should reload data when receiving this notification.
    /// Reserved for rare structural changes (account add/remove, outbox, app launch).
    static let backgroundDataDidChange = Notification.Name("backgroundDataDidChange")
    /// Posted when folder unread counts are updated (recount complete or optimistic write).
    /// Sidebar refreshes folder badges; app badge updates. Lightweight — no message list reload.
    static let unreadCountsDidChange = Notification.Name("unreadCountsDidChange")
    /// Posted when inbox message list data changes (new headers from sync/backfill).
    /// InboxViewModel reloads message list. NavigationStore refreshes folders.
    static let inboxDataDidChange = Notification.Name("inboxDataDidChange")
    /// `userInfo` key on `.inboxDataDidChange`. When `true`, the inbox reload
    /// runs IMMEDIATELY, bypassing the 500ms coalescing debounce that the noisy
    /// background producers (sync, backfill, AI, user actions) ride.
    ///
    /// Reserved for the PRIVILEGED NSE→inbox merge-complete signal: the merge is
    /// a boot-priority, single-threaded step (see `NSEMergeCoordinator`) whose
    /// result must paint at once. Background producers MUST NOT set this key.
    static let inboxReloadImmediateKey = "inboxReloadImmediate"
    /// Posted by `PushNotificationService.checkPushConsentStatusForForeground`
    /// (and the consent-error notification-tap handler) when one or more push
    /// accounts — Gmail **or** Outlook — have an `error`/`missing` state on
    /// the server-side inbox-add classifier. `userInfo["emails"]` is a
    /// `[String]` of affected addresses. UI layer (a settings banner / inbox
    /// toast) uses this to surface a "Fix smart notifications" affordance
    /// that, on tap, re-runs the appropriate per-provider consent flow.
    static let pushConsentErrorsDetected = Notification.Name("pushConsentErrorsDetected")
    /// Posted when a newly-added push-capable account (Gmail or Outlook)
    /// needs the user to confirm metadata-scope consent (NSE toggle is ON;
    /// primary OAuth just succeeded). `userInfo["email"]` is the address;
    /// `userInfo["provider"]` is the raw provider string (`"gmail"` /
    /// `"outlook"`) so the receiver can pick the right explainer alert.
    /// The UI presents a modal alert; on Continue it runs the unified
    /// `ensurePushConsentAfterAccountAdd`. Decoupled from AccountManagerSetup
    /// so the alert can be presented from a stable view (MailNavigationView)
    /// regardless of where account-add was initiated.
    static let pushConsentExplainerNeeded = Notification.Name("pushConsentExplainerNeeded")
    /// Posted when archive/delete/move is performed from the detail view.
    /// Object is the message ID (String) so the list can dismiss it immediately.
    static let messageDismissedFromDetail = Notification.Name("messageDismissedFromDetail")
    /// Posted when a single message's data changes (AI processing, reply/forward flags, tag updates, etc.).
    /// Object is the message ID (String) so observers can refresh that message in-place from GRDB.
    static let messageDataDidChange = Notification.Name("messageDataDidChange")
    /// Posted when the AI queue has been rebuilt from the database (the end of
    /// `ActiveAIQueue.repopulateFromDatabase` with the chat view on: every sync start, AI re-enable,
    /// the AI redrives). A shown chat checks its emails' summaries again.
    static let aiQueueRebuilt = Notification.Name("aiQueueRebuilt")
    /// Posted when AI processing fails for a message (network error, empty response, etc.).
    /// Object is the header ID (String) so SummaryBubbleView can show failure state.
    static let aiDidFailForMessage = Notification.Name("aiDidFailForMessage")
    /// Posted when undo restores dismissed messages.
    /// Object is [String] array of message IDs to un-dismiss.
    static let messagesUndone = Notification.Name("messagesUndone")
    /// Posted by `AccountManager.move` for every requested member that call
    /// neither queued nor left outstanding behind an in-flight move: a refused
    /// admission, a vanished row, a rolled-back write, and also a row that
    /// already sits at the destination (nothing left to move). Also posted
    /// when a move left waiting behind an in-flight opposite move is later
    /// dropped, and when a UIDVALIDITY reset drops a queued move with no
    /// provider-confirmed result (#814). Object is `[String]` header ids, each with the id a
    /// provider-proven re-key has since handed it to; a list that hid those
    /// rows at gesture time shows them again.
    static let messageMovesRefused = Notification.Name("messageMovesRefused")
    /// Posted after an email the user may be looking at changed place, once
    /// the write that moved it has committed: a provider move or sync UID remap
    /// re-keyed its row, the sync replaced a sent or saved email's placeholder
    /// row by the server's copy, or a send filed its outbox item as the app's
    /// Sent copy. Object is `MailPointerMoves` (posted only through
    /// `MailPointerMoves.publish`); active lists, the selection, open details and
    /// chats follow at once instead of waiting for their debounced reload.
    static let mailPointersMoved = Notification.Name("mailPointersMoved")
    /// Posted by the NSE merge with just-read staged mail so the inbox can render
    /// it IN-MEMORY without waiting for the durable header write (ADR-IOS-049).
    /// Object is `[StagedInboxRow]`.
    static let messagesStaged = Notification.Name("messagesStaged")
    /// Posted by the NSE merge when staged rows have become DURABLE and queryable
    /// in GRDB — at the phase-1 header surface (headers + reference junctions
    /// newly visible) and again at end-of-merge (bodies/AI/removals landed).
    /// Companion to `.messagesStaged` (ADR-IOS-049): a quick-rendered open
    /// (header/body synthesized from the staged snapshot) ran thread detection
    /// against GRDB BEFORE the merge wrote the rows, so related messages came up
    /// empty. `MessageDetailViewModel` observes this to re-run thread detection
    /// once the rows are actually queryable (it deliberately does NOT re-read
    /// the focused header — phase-1 rows are header-only with nil AI fields and
    /// would wipe the staged summary/tag; see `refreshAfterMergeCommit`).
    static let nseMergeDidCommit = Notification.Name("nseMergeDidCommit")
    /// Posted when the server confirms the user's account no longer exists (deleted or token permanently revoked).
    /// RootView shows an explanatory alert and then signs out.
    static let tabMailAccountGone = Notification.Name("tabMailAccountGone")
    /// Posted by `MessageDetailViewModel.loadBody()` when a notification-tap
    /// open's resolve ladder (`resolveProviderTap`) exhausts without finding
    /// the message — the NSE never staged it AND sync hasn't landed it yet.
    /// `userInfo["messageId"]` is the VM's sentinel-prefixed id
    /// (`notifTap::<accountId>::<providerId>`). `MailNavigationView` pops the
    /// detail view and falls back to the inbox (the message appears there
    /// once sync lands) instead of leaving the user on Message-Not-Found —
    /// only for tap opens; this notification is never posted for other opens.
    static let notificationTapUnresolved = Notification.Name("notificationTapUnresolved")
}
