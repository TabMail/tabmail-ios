/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import StoreKit

struct PlanPickerView: View {
    @Environment(StoreKitManager.self) private var storeKit
    @Environment(\.scenePhase) private var scenePhase
    @State private var billingInterval = "monthly"
    @State private var isPurchasing = false
    @State private var isRestoring = false
    @State private var purchaseError: String?
    @State private var accountInfo: AccountInfo?
    /// The page's first account check answered, failed, or reached its time limit.
    @State private var accountCheckEnded = false

    private let backend = BackendClient()
    /// The first account check; the app's own unless a test gives one.
    private let checkAccount: @MainActor () async throws -> AccountInfo

    init(checkAccount: @escaping @MainActor () async throws -> AccountInfo = { try await BackendClient().fetchAccountInfo() }) {
        self.checkAccount = checkAccount
    }

    /// Nothing says yet whether the plans are for sale here: the page shows neither them nor the
    /// website-subscription sentence, so it never shows one and then the other (ADR-IOS-105).
    private var isCheckingAccount: Bool { accountInfo == nil && !accountCheckEnded }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Free-trial state from the backend: this banner describes the
                // server-granted trial the account already has (or had), so the
                // page never implies the user still needs to start one.
                if let trialBanner = Self.trialBannerCopy(for: accountInfo?.trialState()) {
                    StatusBanner(icon: trialBanner.icon, text: trialBanner.text, color: trialBanner.color)
                }

                // Pending state banners from backend
                if let cancellation = accountInfo?.pendingCancellation, cancellation.cancelAt != nil {
                    StatusBanner(
                        icon: "exclamationmark.triangle",
                        text: "Cancels on \(cancellation.cancelAtFormatted ?? cancellation.cancelAt.map { formatTimestamp($0) } ?? "")",
                        color: .orange
                    )
                }

                if let downgrade = accountInfo?.pendingDowngrade, let toPlan = downgrade.toPlan {
                    StatusBanner(
                        icon: "arrow.down.circle",
                        text: "Downgrading to \(StoreKitManager.displayPlanName(forTier: toPlan)) on \(downgrade.effectiveAtFormatted ?? downgrade.effectiveAt.map { formatTimestamp($0) } ?? "")",
                        color: .yellow
                    )
                }

                // A subscription bought on the website is managed only there:
                // one plain sentence, no link and no button (ADR-IOS-105).
                if let webManagedNote = Self.webManagedNote(for: accountInfo) {
                    Text(verbatim: webManagedNote)
                        .font(.subheadline)
                        .foregroundStyle(Palette.textMuted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                } else if isCheckingAccount {
                    // Alone on the page, it also gives the page and its background their width.
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else {
                    // Billing interval toggle
                    Picker("Billing", selection: $billingInterval) {
                        Text("Monthly").tag("monthly")
                        Text("Yearly").tag("yearly")
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    let filteredProducts = billingInterval == "monthly"
                        ? storeKit.monthlyProducts()
                        : storeKit.yearlyProducts()

                    ForEach(filteredProducts, id: \.id) { product in
                        PlanCard(
                            product: product,
                            monthlyEquivalent: monthlyPrice(for: product),
                            savingsPercent: savingsPercent(for: product),
                            isCurrentPlan: isCurrentPlan(product),
                            hasAnyAppleSub: storeKit.isAppleSubscriber || (accountInfo?.hasSubscription == true && accountInfo?.subscriptionProvider == "apple"),
                            // Backend tier preferred; StoreKit-local plan covers the
                            // window where /whoami hasn't loaded (offline, fresh launch)
                            // so upgrade/downgrade labels stay rank-correct.
                            backendTier: accountInfo?.planTier ?? storeKit.activePlan,
                            isPurchasing: isPurchasing
                        ) {
                            await purchaseProduct(product)
                        }
                    }

                    if storeKit.products.isEmpty {
                        if let loadError = storeKit.productsLoadError {
                            VStack(spacing: 12) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.largeTitle)
                                    .foregroundStyle(Palette.textMuted)
                                Text(loadError)
                                    .font(.subheadline)
                                    .foregroundStyle(Palette.textMuted)
                                    .multilineTextAlignment(.center)
                                Button("Retry") {
                                    Task { await storeKit.loadProducts() }
                                }
                            }
                            .padding(.top, 40)
                        } else {
                            VStack(spacing: 12) {
                                ProgressView()
                                Text("Loading plans...")
                                    .font(.subheadline)
                                    .foregroundStyle(Palette.textMuted)
                            }
                            .padding(.top, 40)
                            .task {
                                await storeKit.loadProducts()
                            }
                        }
                    }

                    if let purchaseError {
                        Text(purchaseError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal)
                    }

                    // Footnotes
                    if !filteredProducts.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("* After using your priority quota, AI agent requests continue at a slower pace to ensure fair access for all users.")
                            Text("** Priority AI agent requests may be throttled during peak usage to ensure quality of service.")
                            Text("*** Prices exclude taxes. Taxes will be added at checkout where applicable.")
                            // Zero plan cost disclosure (D7 — parity with the site's "What is the Zero plan?" FAQ)
                            Text("Zero plan: the subscription covers TabMail's email infrastructure only — AI runs on your own provider account using your own API keys. Depending on your provider and model choice, TabMail's AI features can consume a significant API bill on your account. Running on TabMail's own AI infrastructure (the Basic and Pro plans) is generally 10–100× cheaper for the same usage.")
                                .padding(.top, 8)
                        }
                        .font(.caption2)
                        .foregroundStyle(Palette.textMuted)
                        .padding(.horizontal, 4)
                    }

                    // Apple-required subscription disclosure (Schedule 2, Section 3.8(b))
                    if !filteredProducts.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Payment will be charged to your Apple ID account at confirmation of purchase. Subscriptions automatically renew unless canceled at least 24 hours before the end of the current period. Your account will be charged for renewal within 24 hours prior to the end of the current period. You can manage and cancel your subscriptions by going to your Account Settings on the App Store after purchase. Any unused portion of a free trial period, if offered, will be forfeited when you purchase a subscription.")
                                .font(.caption2)
                                .foregroundStyle(Palette.textMuted)

                            HStack(spacing: 4) {
                                Link("Terms of Use", destination: URL(string: "https://tabmail.ai/terms")!)
                                Text("·")
                                    .foregroundStyle(Palette.textMuted)
                                Link("Privacy Policy", destination: URL(string: "https://tabmail.ai/privacy")!)
                            }
                            .font(.caption2)
                        }
                        .padding(.horizontal, 4)
                    }
                }

                // Nothing below the spinner while the account is checked.
                if !isCheckingAccount {
                    Divider()

                    // Cancel subscription — opens Apple's native management sheet
                    if storeKit.isAppleSubscriber || accountInfo?.subscriptionProvider == "apple" {
                        Button(role: .destructive) {
                            Task {
                                switch await StoreKitManager.presentManageSubscriptions() {
                                case .noWindowScene:
                                    return
                                case .presented:
                                    break
                                case .failed(let error):
                                    BackgroundSyncLogger.logDebug("[PlanPicker] Failed to open subscription management: \(error)")
                                }
                                // Refresh entitlements after sheet closes
                                await storeKit.updateCurrentEntitlements()
                                do {
                                    accountInfo = try await backend.fetchAccountInfo()
                                } catch {
                                    BackgroundSyncLogger.logDebug("[PlanPicker] Refresh after manage failed: \(error)")
                                }
                            }
                        } label: {
                            Label("Cancel / Manage Subscription", systemImage: "xmark.circle")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }

                    if Self.webManagedNote(for: accountInfo) == nil {
                        // Restore purchases
                        Button(isRestoring ? "Restoring..." : "Restore Purchases") {
                            isRestoring = true
                            Task {
                                await storeKit.restorePurchases()
                                isRestoring = false
                                if storeKit.isAppleSubscriber {
                                    // Open the current user's AI gate only when the active
                                    // Apple entitlement is NOT owned by a different TabMail
                                    // account. Fails OPEN when ownership is unknown (no
                                    // appAccountToken) and for the impossible no-session edge
                                    // on this signed-in screen, so a legitimate restore is
                                    // never blocked; fails CLOSED only when the active
                                    // entitlement provably belongs to someone else. Only the
                                    // restore path is guarded — the purchase path stamps a
                                    // fresh appAccountToken and can never mismatch.
                                    let currentUserId = TabMailAuthService.getSession()?.userId
                                    let mayOpen = currentUserId
                                        .map { storeKit.shouldOpenGateForRestoredEntitlement(currentUserId: $0) } ?? true
                                    if mayOpen {
                                        AISubscriptionGate.shared.openGate()
                                        if let jws = await storeKit.latestEntitlementJWS() {
                                            Self.verifyPurchaseWithBackend(jws: jws)
                                        }
                                        let restored = try? await backend.fetchAccountInfo()
                                        accountInfo = restored
                                        // This body races the detached `verifyPurchaseWithBackend`
                                        // write, so it may still be the pre-restore state. Route
                                        // it through the open-only seam: it can refresh the
                                        // sidebar copy and reopen the gate when the backend
                                        // already confirmed the subscription, but it must NEVER
                                        // close the gate `openGate()` just opened from local
                                        // StoreKit truth. A later authoritative whoami reconciles
                                        // if this one raced.
                                        if let restored { AISubscriptionGate.shared.refreshAfterLocalPurchase(restored) }
                                    } else {
                                        // Active Apple entitlement belongs to a different
                                        // TabMail account — never open the current user's gate
                                        // on someone else's subscription.
                                        storeKit.restoreResult = "That subscription belongs to a different TabMail account."
                                    }
                                }
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(Palette.accentColor)
                        .disabled(isRestoring)

                        if let restoreResult = storeKit.restoreResult {
                            Text(restoreResult)
                                .font(.caption)
                                .foregroundStyle(Palette.textMuted)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    }
                }
            }
            .padding()
        }
        .background(Palette.previewPaneBg)
        .navigationTitle("Choose a Plan")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // A task of its own: the wait ends on time whatever happens to the check or to this task.
            Task {
                try? await Task.sleep(for: AccountPlanConfig.planPickerCheckLimit)
                accountCheckEnded = true
            }
            do {
                accountInfo = try await checkAccount()
            } catch {
                BackgroundSyncLogger.logDebug("[PlanPicker] fetchAccountInfo failed: \(error)")
            }
            accountCheckEnded = true
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    do {
                        accountInfo = try await backend.fetchAccountInfo()
                    } catch {
                        BackgroundSyncLogger.logDebug("[PlanPicker] Refresh on foreground failed: \(error)")
                    }
                }
            }
        }
        .overlay {
            if isPurchasing {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .overlay {
                        ProgressView("Processing…")
                            .padding(24)
                            .background(.regularMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
            }
        }
    }

    // MARK: - Helpers

    /// Banner describing the account's free trial, or `nil` when there is none
    /// to describe. A pure function of the trial state, so its copy can be
    /// tested without building the view.
    ///
    /// The active copy says subscribing resets the free trial: the subscription
    /// starts with its own free trial. It makes no claim about dates or when
    /// billing starts — that is Apple's purchase sheet's story. (While older,
    /// longer signup trials were still running, this said "ends this trial and
    /// starts a new 7-day free trial": "resets" read as "back to the old trial
    /// length" there. The last of them ended on 2026-11-18.)
    nonisolated static func trialBannerCopy(for trialState: TrialState?) -> (icon: String, text: String, color: Color)? {
        switch trialState {
        case .active(let daysRemaining):
            let unit = daysRemaining == 1 ? "day" : "days"
            return ("clock",
                    "Free trial · \(daysRemaining) \(unit) left. Subscribing resets your free trial.",
                    .blue)
        case .ended:
            return ("clock.badge.exclamationmark",
                    "Your free trial has ended — subscribe to continue using AI features.",
                    .orange)
        default:
            return nil
        }
    }

    /// The sentence shown in place of the purchase options when the account's
    /// subscription was bought on the website and has not ended, or `nil` when
    /// the plans are for sale. Plain text with no link or button: outside the
    /// US storefront App Review forbids pointing to another way to buy
    /// (3.1.1(a), 3.1.3), and saying where a subscription is managed does not.
    /// A pure function, so the gate can be tested without building the view.
    nonisolated static func webManagedNote(for accountInfo: AccountInfo?) -> String? {
        guard accountInfo?.hasLiveWebSubscription == true else { return nil }
        return "Your subscription is managed on tabmail.ai, so it can't be changed in this app. For help, contact support."
    }

    /// Determine if this product is the user's current active plan.
    /// Uses backend tier for quick "is this the right tier?" check, then StoreKit for monthly/yearly distinction.
    private func isCurrentPlan(_ product: Product) -> Bool {
        let productTier = StoreKitManager.planName(for: product.id)
        // Backend tier check (faster than StoreKit local — no transaction verification lag)
        if let backendTier = accountInfo?.planTier,
           accountInfo?.hasSubscription == true,
           accountInfo?.subscriptionProvider == "apple" {
            guard backendTier == productTier else { return false }
            // Tier matches — use StoreKit product IDs to distinguish monthly vs yearly
            if !storeKit.purchasedProductIDs.isEmpty {
                return storeKit.purchasedProductIDs.contains(product.id)
            }
            // StoreKit has no product IDs yet — show tier match (better than nothing)
            return true
        }
        // Fallback to StoreKit local state
        guard let activePlan = storeKit.activePlan else { return false }
        guard activePlan == productTier else { return false }
        return storeKit.purchasedProductIDs.contains(product.id)
    }

    private func monthlyPrice(for product: Product) -> String? {
        guard product.id.contains("yearly") else { return nil }
        let perMonth = product.price / 12
        return perMonth.formatted(.currency(code: product.priceFormatStyle.currencyCode))
    }

    private func savingsPercent(for product: Product) -> Int? {
        guard product.id.contains("yearly") else { return nil }
        let tier = StoreKitManager.planName(for: product.id).lowercased()
        guard let monthlyProduct = storeKit.products.first(where: {
            $0.id.contains(tier) && $0.id.contains("monthly")
        }) else { return nil }
        let yearlyTotal = NSDecimalNumber(decimal: product.price).doubleValue
        let monthlyTotal = NSDecimalNumber(decimal: monthlyProduct.price).doubleValue * 12
        guard monthlyTotal > 0 else { return nil }
        let savings = ((monthlyTotal - yearlyTotal) / monthlyTotal) * 100
        return Int(savings.rounded())
    }

    private func formatTimestamp(_ unixSeconds: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(unixSeconds))
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    private func purchaseProduct(_ product: Product) async {
        isPurchasing = true
        purchaseError = nil

        guard let session = TabMailAuthService.getSession() else {
            purchaseError = "Please sign in first"
            isPurchasing = false
            return
        }

        do {
            let jwsRepresentation = try await storeKit.purchase(product, userId: session.userId)
            isPurchasing = false
            guard let jws = jwsRepresentation else {
                purchaseError = nil
                return
            }
            // Open gate immediately from local StoreKit verification
            AISubscriptionGate.shared.openGate()
            // Send JWS to backend to process immediately (don't wait for Apple webhook)
            Self.verifyPurchaseWithBackend(jws: jws)
            // Refresh account info to update subscription display
            let purchased = try? await backend.fetchAccountInfo()
            accountInfo = purchased
            // This body races the detached `verifyPurchaseWithBackend` write, so
            // it may still be the pre-purchase state. Route it through the
            // open-only seam: it can refresh the sidebar copy and reopen the gate
            // when the backend already confirmed the subscription, but it must
            // NEVER close the gate `openGate()` just opened from local StoreKit
            // truth. A later authoritative whoami reconciles if this one raced.
            if let purchased { AISubscriptionGate.shared.refreshAfterLocalPurchase(purchased) }
        } catch {
            BackgroundSyncLogger.logDebug("[PlanPicker] Purchase failed: \(error)")
            purchaseError = "Purchase failed. Please try again."
            isPurchasing = false
        }
    }

    /// Send signed transaction JWS to backend to process immediately.
    /// Detached to survive view re-renders. The backend verifies Apple's JWS signature
    /// and writes KV + Supabase — same as the webhook, but instant.
    /// Routes to dev webhook for sandbox transactions, prod for production.
    private static func verifyPurchaseWithBackend(jws: String) {
        Task.detached {
            // Route sandbox transactions to dev webhook, production to prod webhook.
            // This matches Apple's webhook routing (sandbox → apple-webhook-dev, prod → apple-webhook).
            // Peek at the JWS payload (base64url middle segment) to read the environment field.
            let baseURL = Self.webhookURL(forJWS: jws)
            let url = baseURL.appending(path: "/verify-purchase")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["signedTransactionInfo": jws])

            do {
                let (data, response) = try await URLSession.shared.data(for: request, delegate: OwnServerRedirectPolicy.shared)
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                if statusCode == 200 {
                    BackgroundSyncLogger.logDebug("[PlanPicker] Backend verified purchase successfully")
                } else {
                    if DebugModeManager.isLoggingEnabled() {
                        let body = String(data: data, encoding: .utf8) ?? ""
                        BackgroundSyncLogger.logDebug("[PlanPicker] Backend verify-purchase returned \(statusCode): \(body)")
                    }
                }
            } catch {
                BackgroundSyncLogger.logDebug("[PlanPicker] Backend verify-purchase failed: \(error)")
            }
        }
    }
    /// Determine the webhook URL by peeking at the JWS environment field.
    /// JWS format: header.payload.signature — decode payload (base64url) and read "environment".
    /// Sandbox → dev webhook, Production → prod webhook.
    private nonisolated static func webhookURL(forJWS jws: String) -> URL {
        let devURL = URL(string: "https://apple-webhook-dev.tabmail.ai")!
        let prodURL = URL(string: "https://apple-webhook.tabmail.ai")!

        let parts = jws.split(separator: ".")
        guard parts.count == 3 else { return BackendConfig.appleWebhookBaseURL }

        // Decode base64url payload
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }

        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let environment = json["environment"] as? String else {
            return BackendConfig.appleWebhookBaseURL
        }

        return environment == "Sandbox" ? devURL : prodURL
    }
}

// MARK: - Plan Card

private struct PlanCard: View {
    let product: Product
    let monthlyEquivalent: String?
    let savingsPercent: Int?
    let isCurrentPlan: Bool   // This exact product is the user's active plan
    let hasAnyAppleSub: Bool  // User has any active subscription (Apple or backend)
    let backendTier: String?  // Current plan tier ("Pro"/"Basic"/"BYOK") — backend, or StoreKit while backend unloaded
    let isPurchasing: Bool
    let onPurchase: () async -> Void

    private var isPro: Bool { product.id.contains("pro") }
    private var isZero: Bool { product.id.contains("byok") }
    private var isYearly: Bool { product.id.contains("yearly") }

    /// Backend-facing tier of this card's product ("BYOK"/"Basic"/"Pro").
    private var tierKey: String { StoreKitManager.planName(for: product.id) }

    /// User-facing tier label ("Zero"/"Basic"/"Pro") — display-only mapping (D6).
    private var planTier: String { StoreKitManager.displayPlanName(forTier: tierKey) }

    private var buttonLabel: String {
        PlanCardCTA.buttonLabel(
            hasAnyAppleSub: hasAnyAppleSub,
            currentRank: StoreKitManager.tierRank(forTier: backendTier),
            cardRank: StoreKitManager.tierRank(for: product.id)
        )
    }

    private var features: [String] {
        if isZero {
            return [
                "Email content not stored",
                "Bring your own AI keys (OpenAI, Anthropic, Google)",
                "AI runs on your own provider account",
                "Limited access to TabMail AI",
                "Full access to TabMail client features",
            ]
        }
        if isPro {
            return [
                "Email content not stored",
                "Unlimited AI agent requests*",
                "2× priority AI agent requests**",
                "Perfect for 10+ emails sent per day",
                "Perfect for 100+ emails received per day",
            ]
        }
        return [
            "Email content not stored",
            "Unlimited AI agent requests*",
            "Limited priority AI agent requests**",
            "Good for 5-10 emails sent per day",
            "Good for 50-100 emails received per day",
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Title + badge
            HStack {
                Text(planTier)
                    .font(.title2.bold())
                    .foregroundStyle(Palette.textColor)
                if isPro {
                    Text("Most Popular")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Palette.accentColor)
                        .clipShape(Capsule())
                }
                Spacer()
            }

            // Price
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(product.displayPrice)
                        .font(.title3.bold())
                        .foregroundStyle(Palette.accentColor)
                    Text("/ \(isYearly ? "year" : "month")")
                        .font(.subheadline)
                        .foregroundStyle(Palette.textMuted)
                }
                if isYearly {
                    HStack(spacing: 6) {
                        if let monthlyEquivalent {
                            Text("\(monthlyEquivalent)/mo")
                                .font(.caption)
                                .foregroundStyle(Palette.textMuted)
                        }
                        if let savingsPercent {
                            Text("Save \(savingsPercent)%")
                                .font(.caption.bold())
                                .foregroundStyle(.green)
                        }
                    }
                }
            }

            Text(product.description)
                .font(.caption)
                .foregroundStyle(Palette.textMuted)

            ForEach(features, id: \.self) { feature in
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Palette.accentColor)
                        .font(.caption)
                    Text(feature)
                        .font(.subheadline)
                        .foregroundStyle(Palette.textColor)
                }
            }

            if isCurrentPlan {
                Text("Current Plan")
                    .font(.subheadline.bold())
                    .foregroundStyle(Palette.accentColor)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Palette.accentColor.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Button {
                    Task { await onPurchase() }
                } label: {
                    Text(buttonLabel)
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPurchasing)
            }
        }
        .padding(16)
        .background(Palette.boxBg)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            isPro ? RoundedRectangle(cornerRadius: 12)
                .stroke(Palette.accentColor, lineWidth: 2) : nil
        )
    }
}
