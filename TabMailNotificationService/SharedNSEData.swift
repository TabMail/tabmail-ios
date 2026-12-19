/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

// This file is compiled into the NSE target AND into `TabMailTests` (see the
// `TabMailTests` sources list in `project.yml`, IOS-NSE-005), because
// `NSEStagingDB.open()` reads `SharedNSEData.appGroupIdentifier`. In the test
// target the two `Shared/` types named below (`NSEBadge`, `NSELogStore`) are
// compiled into the main-app module and are internal, hence `@testable`; in the
// NSE they are compiled in directly and no import is wanted. `TABMAIL_TESTS` is
// set ONLY on the `TabMailTests` target — deliberately an explicit condition
// rather than `canImport(TabMail)`, whose value in an app-extension target
// depends on the module search paths and is not something this file should be
// betting on.
#if TABMAIL_TESTS
@testable import TabMail
#endif

/// @unchecked Sendable: UserDefaults is inherently thread-safe.
/// Per project convention, @unchecked Sendable is acceptable for thread-safe API wrappers.
struct SendableUserDefaults: @unchecked Sendable {
    let defaults: UserDefaults
    func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    func bool(forKey key: String) -> Bool { defaults.bool(forKey: key) }
    func integer(forKey key: String) -> Int { defaults.integer(forKey: key) }
    func array(forKey key: String) -> [Any]? { defaults.array(forKey: key) }
    func set(_ value: Any?, forKey key: String) { defaults.set(value, forKey: key) }
    func set(_ value: Int, forKey key: String) { defaults.set(value, forKey: key) }
    func set(_ value: Bool, forKey key: String) { defaults.set(value, forKey: key) }
}

enum SharedNSEData {
    static let appGroupIdentifier = "group.ai.tabmail"
    private static let sharedSuite = SendableUserDefaults(defaults: UserDefaults(suiteName: appGroupIdentifier)!)
    @TaskLocal static var suiteOverride: SendableUserDefaults?
    static var suite: SendableUserDefaults { suiteOverride ?? sharedSuite }

    // Main app writes, NSE reads
    static let accountMapKey = "nse.accountMap"
    /// Per-IMAP-account connection info the NSE needs for one-shot fetches
    /// on `imap_new_mail` / `imap_reconnect` pushes. JSON-encoded:
    ///   accountId → { host, port, username }
    /// The NSE picks the transport from the port (`MailTransportPolicy`).
    /// The password lives in shared Keychain (`SharedKeychain.getPassword`) —
    /// never in this mirror. Main app writes on account add/remove; NSE
    /// reads per push. See `NSEState.getIMAPAccount`.
    static let imapAccountsKey = "nse.imapAccounts"
    static let userNameKey = "nse.userName"
    static let actionPromptKey = "nse.actionPrompt"
    static let kbTextKey = "nse.kbText"
    /// The entries of the ids in `actionPromptKey`'s and `kbTextKey`'s text (stored AI text, D13), as
    /// `PrivacyValues.json`; absent when there are none.
    static let actionValuesKey = "nse.actionValues"
    static let kbValuesKey = "nse.kbValues"
    static let compositionPromptKey = "nse.compositionPrompt"
    static let backendBaseURLKey = "nse.backendBaseURL"
    static let pushWorkerURLKey = "nse.pushWorkerURL"
    static let useDevServersKey = "nse.useDevServers"
    static let schemaVersionKey = "nse.schemaVersion"
    static let imapPushEnabledKey = "nse.imapPushEnabled"
    static let lastHistoryIdsKey = "nse.lastHistoryIds"
    static let filteringApprovedKey = "nse.filteringApproved"
    static let deviceSyncEnabledKey = "nse.deviceSyncEnabled"
    static let syncBaseURLKey = "nse.syncBaseURL"

    // NSE writes, main app overwrites with the authoritative count.
    // Canonical constant lives in the shared NSEBadge (visible to both
    // targets) — this alias keeps existing NSE-side callers compiling.
    static let badgeCountKey = NSEBadge.badgeCountKey

    /// Persistent NSE file-log gate. Mirrored by `NSEDataBridge.mirrorDebugLogging()`
    /// (launch + immediately on unlock/lock) from `DebugModeManager.isLoggingEnabled()`.
    /// Same literal key as `NSELogStore.debugLoggingEnabledKey` — `NSELogStore`
    /// (Shared/) can't reference this NSE-target-only enum, so it re-declares
    /// the literal; this alias exists for NSE-side call sites that prefer the
    /// named constant.
    static let debugLoggingEnabledKey = NSELogStore.debugLoggingEnabledKey
}
