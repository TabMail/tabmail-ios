/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The first step on every text the filter sends: delete the characters the backend deletes before the model
/// (configured code-point ranges, and unpaired surrogates). A value split by one of them would otherwise pass
/// detection and reach the model joined.
enum PrivacyTextDeletion {
    static func delete(from text: String, config: PrivacyFilterConfig.Deletion) -> String {
        let units = Array(text.utf16)
        var kept: [UInt16] = []
        kept.reserveCapacity(units.count)
        var index = 0
        while index < units.count {
            let unit = units[index]
            if UTF16.isLeadSurrogate(unit) {
                if index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) {
                    kept.append(unit)
                    kept.append(units[index + 1])
                    index += 2
                    continue
                }
                if !config.unpairedSurrogates { kept.append(unit) }
            } else if UTF16.isTrailSurrogate(unit) {
                if !config.unpairedSurrogates { kept.append(unit) }
            } else if !config.codePointRanges.contains(where: { UInt32(unit) >= $0[0] && UInt32(unit) <= $0[1] }) {
                kept.append(unit)
            }
            index += 1
        }
        return String(decoding: kept, as: UTF16.self)
    }
}
