/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// Prepares a tool call of a flagged request for dispatch. The model wrote the call with the request's placeholders;
/// the call runs with every string argument restored, on a copy, while the call as written stays the one replayed to
/// the model. A call is refused instead, with a fixed result that never repeats the argument, when:
/// - its arguments are not a JSON object (never run with empty arguments in their place);
/// - a link it would open on the device holds a placeholder of any kind (a hidden link is never fetched);
/// - an argument that names one thing it sends to a third party holds a placeholder;
/// - any argument holds a placeholder the request did not carry, or an altered one (`PrivacyRestore`'s check).
/// A refusal stops only this call; the round goes on.
struct PrivacyToolCall {
    let restore: PrivacyRestore
    let rules: PrivacyFilterConfig.ToolCalls

    init(config: PrivacyFilterConfig) throws {
        restore = try PrivacyRestore(config: config)
        rules = config.toolCalls
    }

    enum Refusal: Equatable, Sendable {
        case undecodable
        case privateLink
        case privateName
        case unavailable
    }

    /// A call that may run.
    struct Prepared {
        /// Every argument with its string values restored: what the tool uses on the device.
        let arguments: [String: Any]
        /// This tool's free-text arguments that leave the device for a third party, as the model wrote them
        /// (`modelFormArguments`). The tool sends these, and uses `arguments` for anything it does on the device.
        let forwarded: [String: Any]
        /// The same arguments, those that are text, as the tool stores them (D13): the model's text with its ids in
        /// place (in lower case), and the entries of the ids standing in it.
        let stored: [String: PrivacyEncodedText]
    }

    enum Outcome {
        case run(Prepared)
        case refused(Refusal)
    }

    /// Prepares `tool`'s call, whose arguments the model wrote as the JSON text `arguments`, against the
    /// placeholders the request chain carried.
    func prepare(tool: String, arguments: String, carried: PrivacyRestore.Carried) -> Outcome {
        guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)),
              let modelForm = object as? [String: Any] else {
            return .refused(.undecodable)
        }
        // Before any restore: a refused argument is never filled.
        if holdsPlaceholder(modelForm, keys: rules.deviceURLArguments[tool], carried: carried) {
            return .refused(.privateLink)
        }
        if holdsPlaceholder(modelForm, keys: rules.nameArguments[tool], carried: carried) {
            return .refused(.privateName)
        }
        guard let resolved = try? restore.resolve(jsonObject: modelForm, answer: arguments, carried: carried),
              let restoredArguments = resolved.restored as? [String: Any],
              let encodedArguments = resolved.encoded as? [String: Any] else {
            return .refused(.unavailable)
        }
        let forwardedKeys = Set(rules.modelFormArguments[tool] ?? [])
        var stored: [String: PrivacyEncodedText] = [:]
        for key in forwardedKeys {
            guard let text = encodedArguments[key] as? String else { continue }
            stored[key] = PrivacyEncodedText(text: text, values: resolved.values.kept(in: [text], patterns: restore.check.patterns))
        }
        return .run(Prepared(arguments: restoredArguments,
                             forwarded: modelForm.filter { forwardedKeys.contains($0.key) },
                             stored: stored))
    }

    /// The tool result a refused call returns to the model.
    func result(_ refusal: Refusal) -> String {
        switch refusal {
        case .undecodable: rules.results.undecodable
        case .privateLink: rules.results.privateLink
        case .privateName: rules.results.privateName
        case .unavailable: rules.results.unavailable
        }
    }

    /// Whether any string inside one of `keys`' values holds a placeholder of any kind: a carried one, an issued tag
    /// in any form, a tag-shaped run or a tag-dropped link.
    private func holdsPlaceholder(_ arguments: [String: Any], keys: [String]?, carried: PrivacyRestore.Carried) -> Bool {
        (keys ?? []).contains { key in
            guard let value = arguments[key] else { return false }
            return PrivacyJSONValues.strings(in: value, structural: []).contains {
                restore.check.isUnresolved($0, carried: [], issuedIds: carried.issuedIds)
            }
        }
    }
}
