/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation
@testable import TabMail

extension PrivacyKey {
    /// The shared vectors' key (`keyedIds.key`: bytes 0x00 to 0x1f), so a test's ids are the vectors' ids.
    static let test = PrivacyKey(bytes: Data((0..<32).map { UInt8($0) }))!
}

extension PrivacyFilterContext {
    /// A context on the test key.
    convenience init(config: PrivacyFilterConfig) {
        self.init(config: config, key: .test)
    }
}

extension PrivacyExchange.Engine {
    /// An engine whose contexts use the test key.
    init(config: PrivacyFilterConfig) throws {
        try self.init(config: config, key: { .test })
    }
}
