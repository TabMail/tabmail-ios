/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// The `bullet_state` wire as the other apps write and read it. A message is written exactly as
/// JavaScript's `JSON.stringify` writes it, so a message's size, and with it where the parts of a large
/// field are cut (DS-CHUNK), is the same on every device. Values read come from `JSONSerialization`.
enum BulletJSON {
    /// The largest integer a JavaScript number holds exactly (`Number.MAX_SAFE_INTEGER`).
    static let maxSafeInteger = 9_007_199_254_740_991

    /// `text` as a JSON string, escaped as `JSON.stringify` escapes it.
    static func string(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += "\\u" + String(format: "%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    static func tuple(_ bullet: Bullet) -> String {
        "[\(string(bullet.section)),\(string(bullet.text)),\(string(bullet.name)),\(bullet.n)]"
    }

    static func tuples(_ bullets: [Bullet]) -> String {
        "[" + bullets.map(tuple).joined(separator: ",") + "]"
    }

    /// A `bullet_state` message: its keys in the order the other apps write them. The part's bullets' privacy entries
    /// go beside the tuples, as `values` (a released app refuses a tuple of any other length, and ignores the key).
    static func message(field: BulletField, sender: String, snap: String, part: Int, parts: Int, bullets: [Bullet], seen: [(name: String, n: Int)]) -> String {
        let seenText = "{" + seen.map { "\(string($0.name)):\($0.n)" }.joined(separator: ",") + "}"
        let rows = bullets.compactMap(valuesRow)
        let valuesText = rows.isEmpty ? "" : ",\"values\":[" + rows.joined(separator: ",") + "]"
        return "{\"type\":\"bullet_state\",\"v\":1,\"field\":\(string(field.rawValue)),\"sender\":\(string(sender)),\"snap\":\(string(snap)),\"part\":\(part),\"parts\":\(parts),\"bullets\":\(tuples(bullets)),\"seen\":\(seenText)\(valuesText)}"
    }

    /// `bullet`'s entries as a `values` row, `[name,n,[{kind,id,value}...]]`, or nil when it has none.
    static func valuesRow(_ bullet: Bullet) -> String? {
        guard !bullet.values.isEmpty else { return nil }
        let entries = bullet.values.entries.map { "{\"kind\":\(string($0.kind)),\"id\":\(string($0.id)),\"value\":\(string($0.value))}" }
        return "[\(string(bullet.name)),\(bullet.n),[" + entries.joined(separator: ",") + "]]"
    }

    /// The entries a `values` field (of a message part or the stored state) gives each label. A malformed row reads as
    /// none and never refuses its bullets (D13 section 2).
    static func labelValues(_ raw: Any?) -> [BulletLabelKey: PrivacyValues] {
        guard let rows = raw as? [Any] else { return [:] }
        var byLabel: [BulletLabelKey: PrivacyValues] = [:]
        for row in rows {
            guard let row = row as? [Any], row.count == 3, let name = row[0] as? String, let n = count(row[1], least: 0) else { continue }
            byLabel[BulletLabelKey(name: name, n: n)] = readValues(row[2])
        }
        return byLabel
    }

    /// A list of entries as read from the wire or storage: empty unless it is an array whose every element has a
    /// non-empty string `kind` and `id` and a string `value`, with no id holding two values (ids are read in lower
    /// case; a repeat of the same value is kept once). The same rule as the other apps' `readValues`.
    static func readValues(_ raw: Any?) -> PrivacyValues {
        guard let list = raw as? [Any] else { return .empty }
        var byId: [String: PrivacyValue] = [:]
        for element in list {
            guard let object = element as? [String: Any], let kind = object["kind"] as? String, !kind.isEmpty,
                  let id = object["id"] as? String, !id.isEmpty, let value = object["value"] as? String else { return .empty }
            let entry = PrivacyValue(kind: kind, id: id.lowercased(), value: value)
            if let held = byId[entry.id] {
                if held.value != entry.value { return .empty }
            } else {
                byId[entry.id] = entry
            }
        }
        return PrivacyValues(byId.values)
    }

    /// `bullets` each with the entries `raw` (a `values` field) gives its label, kept to the ids standing in its text.
    static func withLabelValues(_ bullets: [Bullet], _ raw: Any?) -> [Bullet] {
        let byLabel = labelValues(raw)
        guard !byLabel.isEmpty else { return bullets }
        return bullets.map { bullet in
            guard let values = byLabel[BulletLabelKey(bullet)] else { return bullet }
            var next = bullet
            next.values = Bullets.valuesFor(bullet.text, bullet.values, values)
            return next
        }
    }

    static func byteLength(_ text: String) -> Int {
        text.utf8.count
    }

    /// A JSON number that is a whole number a JavaScript number holds exactly
    /// (`Number.isSafeInteger`), at least `least`; never a JSON true or false.
    static func count(_ value: Any?, least: Int) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double, abs(double) <= Double(maxSafeInteger) else { return nil }
        let int = number.int64Value
        guard abs(int) <= Int64(maxSafeInteger), Double(int) == double, int >= Int64(least) else { return nil }
        return Int(int)
    }

    /// Whether `value` is the JSON number 1 (the wire version).
    static func isOne(_ value: Any?) -> Bool {
        count(value, least: 1) == 1
    }
}
