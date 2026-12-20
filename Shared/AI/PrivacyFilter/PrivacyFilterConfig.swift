/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Foundation

/// A filter step that cannot complete. The request it belongs to is not sent (fail closed), and no retry resends it.
enum PrivacyFilterError: Error, Equatable {
    /// `privacy-filter-config.json` is missing, does not decode, or breaks a fixed point of the placeholder format.
    case invalidConfig(String)
    /// Two different values of one request's context stand under one keyed id: the request is not sent.
    case idCollision
    /// No privacy key is readable for the signed-in account: nothing can be hidden, so the request is not sent.
    case noKey
    /// A filter call would take its context past the configured bound; the context keeps no change from it.
    case contextBound
    /// An answer holds a placeholder-like run its request did not carry, or a carried one in an altered form: it is not
    /// shown, stored or acted on, and it is an error, never an empty answer.
    case unresolvedAnswer
    /// A text a request chain sent in an earlier round holds bare a value the context holds now: the round is not
    /// sent. The values stay in the context, so the next request in the scope hides them from its first round.
    case frozenPrefix
    /// A tool round's outputs do not hold its recorded pieces' handles exactly once each, or hold a handle of the round
    /// that names no piece a returned call recorded: the round is not sent.
    case toolRoundHandles
    /// A packed request field (`PrivacyPackedFields`) holds text that is not a JSON array or object, so its values
    /// cannot be filtered where they sit: the request is not sent.
    case packedField
    /// A tool that cuts or excerpts text ran with no recorder (`PrivacyToolRound`) to hand its text to: it writes no
    /// raw cut or snippet, so the call fails.
    case noRecorder
    /// A tool stores a text argument of a flagged call that its call did not give in the model's form (the config's
    /// `modelFormArguments` does not name it): restored, its values would be stored bare, so the call fails.
    case noModelForm
}

/// The filter's shared config, read from `privacy-filter-config.json`. Thunderbird and Voice ship the same bytes, and
/// the shared test vectors record its SHA-256, so the apps cannot drift apart. Every number, alphabet and list the
/// filter uses comes from here. The placeholder patterns are built from its parts (`PrivacyPlaceholder`).
struct PrivacyFilterConfig: Decodable, Equatable {
    /// A placeholder's id: the first `5 * length` bits of the value's keyed hash (`PrivacyKey`), written in
    /// `alphabet` (Crockford base32, lower case) and read in any letter case. `shapedAlphabet` is the lower-case run
    /// the token-shaped rule also reads (`PrivacyPlaceholderPatterns`): what the drawn tags of released apps were
    /// written in, so a run of it is never read as ordinary text.
    struct Id: Decodable, Equatable {
        let length: Int
        let alphabet: String
        let shapedAlphabet: String
    }

    struct Site: Decodable, Equatable {
        /// The characters a site label may hold once the host is in ASCII form.
        let characters: String
        /// The longest host label, in octets (DNS's 63). A longer label gets no site.
        let maximumLabelLength: Int
        /// Country second-level forms (`co.uk`): a host ending in one keeps its last three labels as the site.
        let countrySecondLevel: [String]
    }

    /// The bound on one filter context's map: its entries, and the UTF-8 bytes of the values the occurrence search is
    /// built from (`PrivacyFilterContext.Map.bytes`). It limits the map only, never what is stored or sent.
    struct Context: Decodable, Equatable {
        let maximumEntries: Int
        let maximumBytes: Int
    }

    /// How a tool round's recorder writes a handle for each piece it records: `handleOpen`, the round's nonce of
    /// `nonceLength` characters from `nonceAlphabet`, the piece's index in decimal digits, `handleClose`.
    struct ToolRound: Decodable, Equatable {
        let handleOpen: String
        let handleClose: String
        let nonceLength: Int
        let nonceAlphabet: String
    }

    /// The bounds and notes of the texts a recording tool reads (`PrivacyToolRound`): an excerpt source over
    /// `excerptSourceMaximumUnits` UTF-16 units is withheld with `notes.excerptWithheld` and not passed; `web_read`
    /// reads at most `webReadMaximumBytes` raw bytes and sends at most `webReadMaximumUnits` UTF-16 units of text.
    struct ToolSources: Decodable, Equatable {
        let excerptSourceMaximumUnits: Int
        let webReadMaximumBytes: Int
        let webReadMaximumUnits: Int
        let notes: Notes

        struct Notes: Decodable, Equatable {
            let excerptWithheld: String
            let webPageCut: String
        }
    }

    /// What a tool call the model wrote with placeholders may receive (`PrivacyToolCall`), by tool name. The names
    /// and argument names are the backend's tool schemas, shared by every app.
    struct ToolCalls: Decodable, Equatable {
        /// Arguments a tool opens on the device as a link: one holding a placeholder refuses the call, never restored.
        let deviceURLArguments: [String: [String]]
        /// Arguments that name one thing a tool sends to a third party (a marketplace template id): one holding a
        /// placeholder refuses the call.
        let nameArguments: [String: [String]]
        /// Free-text arguments a tool forwards to a third party: sent in the form the model wrote, while a use on
        /// the device reads the restored value.
        let modelFormArguments: [String: [String]]
        /// The tool result of each refusal; none repeats the argument.
        let results: Results

        struct Results: Decodable, Equatable {
            let undecodable: String
            let privateLink: String
            let privateName: String
            let unavailable: String
        }
    }

    struct Deletion: Decodable, Equatable {
        /// Closed code-point ranges deleted from every text before detection: the characters the backend deletes
        /// before the model.
        let codePointRanges: [[UInt32]]
    }

    struct Detection: Decodable, Equatable {
        /// Closed code-point ranges detection reads through (Unicode's default-ignorable code points and U+FFFD),
        /// written out so every app reads the same set whatever Unicode version its runtime carries.
        let readThroughRanges: [[UInt32]]
        /// Closed code-point ranges (the control characters) that end every candidate.
        let candidateEndRanges: [[UInt32]]
        /// Closed code-point ranges of whitespace (Unicode `White_Space`).
        let whitespaceRanges: [[UInt32]]
        let link: Link
        /// The characters that end a line, for the rules read within one line.
        let lineBreaks: String
        /// Which kind's span wins between two of equal length that overlap, first wins. A link is resolved before
        /// every other kind, so it is not listed.
        let overlapOrder: [String]
        let code: Code
        let password: Password
        let credential: Credential
        let recovery: Recovery
        let card: Card
        let random: Random
    }

    /// Credentials found by their shape, with no label: prefixed keys, JSON web tokens, private key blocks and
    /// the password in a connection string.
    struct Credential: Decodable, Equatable {
        let kind: String
        /// What a word edge looks at: a prefix needing one may not follow one of these.
        let wordCharacters: String
        let prefixed: [Prefixed]
        let jsonWebToken: JSONWebToken
        let privateKey: PrivateKey
        let addressPassword: AddressPassword

        /// A key known by its prefix: the body is a run of at least `minimum` `body` characters; an `exact` entry
        /// takes exactly `minimum` of them (a word glued after it stays).
        struct Prefixed: Decodable, Equatable {
            let prefixes: [String]
            let ignoreCase: Bool
            let wordEdge: Bool
            /// Spaces between the prefix and the body (`Bearer <token>`).
            let spaces: Bool
            /// The prefix stays visible; only the body is hidden.
            let keepPrefix: Bool
            let body: String
            let minimum: Int
            let exact: Bool
        }

        /// `start` at a word edge, a run of `part` characters, a dot, a part starting `start`, and an optional dot and
        /// third part.
        struct JSONWebToken: Decodable, Equatable {
            let start: String
            let part: String
        }

        /// `begin` + up to `wordsMaximum` of `words` ending `label` + `close`, through the `end` line naming `label`;
        /// with no end line, the base64 (`body`) lines after the header.
        struct PrivateKey: Decodable, Equatable {
            let begin: String
            let end: String
            let label: String
            let close: String
            let words: String
            let wordsMaximum: Int
            let body: String
        }

        /// After `scheme` + `start` + user + `userEnd`, the text up to the last `passwordEnd` before whitespace or a
        /// `stops` character.
        struct AddressPassword: Decodable, Equatable {
            let start: String
            let schemeCharacters: String
            let userEnd: String
            let passwordEnd: String
            let stops: String
        }
    }

    /// Recovery and backup codes: within `window` units after a cue, each run of `characters` joined by
    /// single `joiner`s, holding a digit, with `minimum` to `maximum` characters and no year.
    struct Recovery: Decodable, Equatable {
        let kind: String
        let cues: [String]
        let window: Int
        let characters: String
        let joiner: String
        let minimum: Int
        let maximum: Int
    }

    /// Full card numbers: groups of digits (the code's `digits`) joined by short gaps, passing the Luhn check, hidden
    /// whole.
    struct Card: Decodable, Equatable {
        let kind: String
        /// What may stand between two groups of a number: spaces, dashes, a dot, a table's cell border.
        let separators: String
        /// The longest gap between two groups, in UTF-16 units of separators (` | ` between two cells).
        let gapMaximum: Int
        /// Every group holds at least this many digits, so dates and times in a row (`2026-12-10`) are no card.
        let groupDigitsMinimum: Int
        let digitsMinimum: Int
        let digitsMaximum: Int
    }

    /// Random-looking values (ids, keys, references), hidden with no cue (`PrivacyRandomDetector`): a run of ASCII letters
    /// and digits joined by separators, long with a scrambled piece, or holding a listed prefix.
    struct Random: Decodable, Equatable {
        let kind: String
        /// The letters and digits of a run, written out (ASCII), so no app reads a wider notion of either.
        let letters: String
        let digits: String
        /// What joins two pieces of a run.
        let separators: String
        /// The character a run may end in, at most `paddingMaximum` times (`=`).
        let padding: String
        let paddingMaximum: Int
        /// A run of at least this many letters and digits (separators and padding never count) is hidden when one of its
        /// pieces is scrambled.
        let minimumRun: Int
        /// A scrambled piece, and a prefixed id's body, hold at least this many letters and digits.
        let minimumPiece: Int
        /// A scrambled piece changes between letter and digit at least this many times.
        let minimumSwitches: Int
        /// Listed prefixes (lower case): a piece that is exactly one, then one `prefixJoiner` and a body piece, is hidden.
        let prefixes: [String]
        let prefixJoiner: String
        /// The characters of an address's local part and of its domain labels, for the addresses this rule never reads
        /// into. Neither holds `@`: the address search runs outward from each `@`.
        let addressLocalPart: String
        let addressDomain: String
    }

    /// One-time codes: a run of digits, or of upper-case letters and digits, near a code cue.
    struct Code: Decodable, Equatable {
        let kind: String
        /// Words that make a nearby candidate a code, matched with case ignored and, at an ASCII letter or digit
        /// edge, on an ASCII word boundary.
        let cues: [String]
        /// Phrases holding a cue that name something else (`postal code`): a cue inside one is not a cue. Each must
        /// hold a cue as a whole word, or it does nothing.
        let nonCues: [String]
        /// How far, in UTF-16 units of the read text, a cue may be from the candidate on either side.
        let cueWindow: Int
        /// The characters of one piece; a candidate is one piece, or two joined by one split character.
        let pieceCharacters: String
        /// The digits and letters every code and password rule reads (the password guard included).
        let digits: String
        let upperCaseLetters: String
        let lowerCaseLetters: String
        let splitCharacters: String
        let digitsMinimum: Int
        let digitsMaximum: Int
        /// The length of a candidate of upper-case letters and digits (holding a digit), split character not counted.
        let mixedMinimum: Int
        let mixedMaximum: Int
        /// Two pieces of digits only join across a hyphen only when each has at least this many digits, so a range or
        /// a date part (`10-15 minutes`, `12-09`) is no code.
        let hyphenDigitsMinimum: Int
        /// A candidate with one of these and a digit on either side is part of a number (a time, an amount, a date).
        let numberSeparators: String
        /// A candidate directly after or before one of these is an amount.
        let currencySymbols: String
        /// A run of exactly four digits in this closed range is a year: a candidate holding one anywhere is never a
        /// code.
        let years: [Int]
        /// App structures whose value is an identifier, never a code or a password (matched with ASCII case ignored):
        /// the value is what follows, after any `:` and spaces, up to a character that ends a link. A prefix matches
        /// inside a longer name too, so `event_id` also covers the translator's `new_series_event_id`.
        let structurePrefixes: [String]
    }

    /// Passwords and other credentials given after a label.
    struct Password: Decodable, Equatable {
        let kind: String
        /// Matched as code cues are. A label inside a longer code cue (`one-time password`) is not a label. A
        /// closing bracket directly after a label gives its value as a separator does (`【パスワード】 X`).
        let labels: [String]
        /// Labels that count only directly before a separator character, never before `is` or in a row.
        let separatorOnlyLabels: [String]
        /// Characters that give the value after a label.
        let separators: String
        /// Words that give the value after a label (`is`), matched as labels are.
        let separatorWords: [String]
        /// Cell borders a row may hold around its label and value.
        let cellBorders: String
        /// Opening and closing characters: a value that starts with one is the text up to its closing one.
        let quotePairs: [String]
        /// What an unquoted value does not take at its end: the punctuation that ends its sentence.
        let trailingPunctuation: String
        /// A closing bracket at a value's end is not taken when its opening one is before the label.
        let bracketPairs: [String]
        /// The characters an unquoted value may hold (printable ASCII); any other character ends it, so a sentence
        /// written without spaces after a label (`パスワードは2024年…に変更されました`) is never a value.
        let valueRanges: [[UInt32]]
        /// How many blank lines may stand between a label ending its line and the value alone on a later line.
        let blankLinesBeforeValue: Int
        /// A value is a password with at least this many UTF-16 units and a digit in its first `digitWithin`.
        let minimumLength: Int
        let digitWithin: Int
        /// Or with at least this many letters (the code's upper- and lower-case sets) and nothing else, a lower-case
        /// one and an upper-case one after the first.
        let lettersOnlyMinimum: Int
        /// The longest value, in UTF-16 units; a longer run without whitespace is hidden up to this length.
        let maximumLength: Int
    }

    struct Link: Decodable, Equatable {
        /// The schemes of a web link, lower case.
        let schemes: [String]
        let mailtoScheme: String
        /// Besides whitespace and control characters, the characters that end a link outside Markdown.
        let endCharacters: String
        /// What a bare link does not take at its end: the punctuation that ends its sentence.
        let trailingPunctuation: String
        /// Opening and closing bracket pairs: a closing one at a bare link's end is not taken unless the link opens it.
        let bracketPairs: [String]
        /// Query or fragment parameter names that carry a credential or an identity, lower case. A name matches as a
        /// whole, or (for an entry of two or more characters) as one of its pieces between `wordSeparators` and at an
        /// ASCII lower-case letter or digit followed by an upper-case one.
        let parameterNames: [String]
        /// Path words after which any further segment or query is private, matched as a run of whole pieces of a
        /// segment, split as parameter names are.
        let authWords: [String]
        let wordSeparators: String
        /// The characters of an identifier run.
        let identifierCharacters: String
        /// The identifier characters that split a run into pieces.
        let identifierPieceSeparators: String
        /// An identifier run at least this long with a piece holding both a letter and a digit is an identifier (so
        /// a slug of words and numbers is not).
        let mixedIdentifierMinimum: Int
        let hexCharacters: String
        /// A run of hex characters at least this long holding a digit is an identifier.
        let hexIdentifierMinimum: Int
        /// An email address: one `@` between a local part of these characters and two or more labels of these.
        let emailLocalCharacters: String
        let emailDomainCharacters: String
        /// What separates the addresses of a `mailto:` link.
        let mailtoAddressSeparator: String
        /// The spellings of `&` that a link or a Markdown label is read with as `&`.
        let ampersandEntities: [String]
        /// What may join two letters inside a label word that stays visible (`don't`, `re-use`).
        let labelWordJoiners: String
    }

    let version: Int
    let kinds: [String]
    let siteKind: String
    /// The kind of a placeholder-shaped literal already in the content (`[CODE_1]` in an email): never detected, it
    /// travels as a placeholder of its own whose original is the literal exactly, so no source text reads as a token.
    let literalKind: String
    let id: Id
    let site: Site
    let context: Context
    let toolRound: ToolRound
    let toolSources: ToolSources
    let toolCalls: ToolCalls
    let deletion: Deletion
    let detection: Detection

    static let resourceName = "privacy-filter-config"

    /// The bundled config, read and checked once. A config that is missing or breaks a fixed point is an error for
    /// every caller, never replaced by built-in values.
    static let bundled: Result<PrivacyFilterConfig, PrivacyFilterError> = load(from: .main)

    static func load(from bundle: Bundle) -> Result<PrivacyFilterConfig, PrivacyFilterError> {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
            return .failure(.invalidConfig("missing"))
        }
        do {
            return decode(try Data(contentsOf: url))
        } catch {
            return .failure(.invalidConfig("unreadable"))
        }
    }

    static func decode(_ data: Data) -> Result<PrivacyFilterConfig, PrivacyFilterError> {
        guard let config = try? JSONDecoder().decode(PrivacyFilterConfig.self, from: data) else {
            return .failure(.invalidConfig("undecodable"))
        }
        if let problem = config.problem { return .failure(.invalidConfig(problem)) }
        return .success(config)
    }

    /// The first fixed point of the placeholder format this config breaks, or nil. The id is exactly ten Crockford
    /// base32 characters in their own order (each one 5 bits of the keyed hash, so the order is the encoding), and the
    /// token-shaped run reads lower-case letters and digits: the shared vectors pin all of it.
    var problem: String? {
        let lower = "abcdefghijklmnopqrstuvwxyz"
        let digitSet = "0123456789"
        if id.length != 10 { return "id length" }
        if id.alphabet != PrivacyKey.alphabet { return "id alphabet" }
        if Set(id.shapedAlphabet) != Set(lower + digitSet) || id.shapedAlphabet.count != lower.count + digitSet.count { return "id shaped alphabet" }
        if context.maximumEntries < 1 || context.maximumBytes < 1 { return "context bound" }
        if let problem = toolRoundProblem { return problem }
        if [toolSources.excerptSourceMaximumUnits, toolSources.webReadMaximumBytes, toolSources.webReadMaximumUnits]
            .contains(where: { $0 < 1 }) { return "tool source bounds" }
        if let problem = toolCallsProblem { return problem }
        if kinds.isEmpty || Set(kinds).count != kinds.count { return "kinds" }
        // Per scalar, not per Character: `B` + U+0301 is one Character that a Character range would accept.
        let upper = UInt32(UInt8(ascii: "A"))...UInt32(UInt8(ascii: "Z"))
        if kinds.contains(where: { $0.isEmpty || !$0.unicodeScalars.allSatisfy({ upper.contains($0.value) }) }) { return "kind spelling" }
        if !kinds.contains(siteKind) { return "site kind" }
        if !kinds.contains(literalKind) || literalKind == siteKind { return "literal kind" }
        // Exactly the host characters of a link placeholder's site within a label (the dot separates labels): the
        // tag-dropped-link rule and the exact spelling of a link placeholder rely on this set, so a config may not
        // widen or narrow it.
        let siteSet = lower + digitSet + "-"
        if Set(site.characters) != Set(siteSet) || site.characters.count != siteSet.count { return "site characters" }
        if site.maximumLabelLength < 1 || site.maximumLabelLength > 63 { return "site label length" }
        // Every app must delete the same text, and an app that deletes by UTF-16 code unit can neither address a
        // scalar above the BMP nor tell a surrogate in a pair from an unpaired one, so a range stays below 0xD800.
        if deletion.codePointRanges.contains(where: { $0.count != 2 || $0[0] > $0[1] || $0[1] >= 0xD800 }) { return "deletion ranges" }
        for ranges in [detection.readThroughRanges, detection.candidateEndRanges, detection.whitespaceRanges] {
            // An empty list would silently turn its rule off.
            if ranges.isEmpty || !Self.areScalarRanges(ranges) { return "detection ranges" }
        }
        // Links are scanned one UTF-16 unit at a time, so a range that ends a link must lie in the BMP.
        if (detection.candidateEndRanges + detection.whitespaceRanges).contains(where: { $0.count == 2 && $0[1] > 0xFFFF }) { return "detection ranges" }
        // A character read through may never be one that ends a candidate, or a link would read across a line.
        for kept in detection.readThroughRanges {
            for ending in detection.candidateEndRanges + detection.whitespaceRanges where kept.count == 2 && ending.count == 2 {
                if kept[0] <= ending[1] && ending[0] <= kept[1] { return "detection ranges" }
            }
        }
        let link = detection.link
        if link.schemes.isEmpty || link.mailtoScheme.isEmpty { return "link schemes" }
        if (link.schemes + [link.mailtoScheme]).contains(where: { $0.isEmpty || $0.contains(":") || $0.contains("/") }) { return "link schemes" }
        // Matched against ASCII-lower-cased text, so an upper-case entry would silently match nothing.
        if (link.schemes + [link.mailtoScheme]).contains(where: { $0 != $0.lowercased() }) { return "link schemes" }
        // Read one UTF-16 unit per bracket: two scalars, both in the BMP.
        if link.bracketPairs.isEmpty || link.bracketPairs.contains(where: { $0.unicodeScalars.count != 2 || $0.utf16.count != 2 }) { return "link bracket pairs" }
        // Each set is read one UTF-16 unit per character.
        let unitSets = [link.endCharacters, link.trailingPunctuation, link.wordSeparators, link.identifierCharacters,
                        link.identifierPieceSeparators, link.hexCharacters, link.emailLocalCharacters, link.emailDomainCharacters,
                        link.mailtoAddressSeparator, link.labelWordJoiners]
        if unitSets.contains(where: { $0.unicodeScalars.contains { $0.value > 0xFFFF } }) { return "link characters" }
        // An empty set would silently turn its rule off.
        let required = [link.endCharacters, link.trailingPunctuation, link.wordSeparators, link.identifierPieceSeparators]
        if required.contains(where: \.isEmpty) || link.mailtoAddressSeparator.utf16.count != 1 { return "link characters" }
        if link.emailLocalCharacters.isEmpty || link.emailDomainCharacters.isEmpty { return "link characters" }
        // An address run stops at `@`, which keeps the search for addresses linear.
        if (link.emailLocalCharacters + link.emailDomainCharacters).contains("@") { return "link characters" }
        if link.identifierCharacters.isEmpty || link.hexCharacters.isEmpty { return "link identifier characters" }
        if !Set(link.identifierPieceSeparators).isSubset(of: Set(link.identifierCharacters)) { return "link identifier characters" }
        if link.parameterNames.contains(where: { $0 != $0.lowercased() }) || link.authWords.contains(where: { $0 != $0.lowercased() }) { return "link names case" }
        // An empty list would silently turn a rule off; an auth word with an empty piece would match any segment.
        if link.parameterNames.isEmpty || link.parameterNames.contains(where: \.isEmpty) { return "link names" }
        let separators = Set(link.wordSeparators)
        if link.authWords.isEmpty || link.authWords.contains(where: { $0.split(omittingEmptySubsequences: false, whereSeparator: separators.contains).contains(where: \.isEmpty) }) { return "link names" }
        if link.ampersandEntities.isEmpty || link.ampersandEntities.contains(where: { !$0.hasPrefix("&") || $0.utf16.count < 2 }) { return "link entities" }
        if link.mixedIdentifierMinimum < 1 || link.hexIdentifierMinimum < 1 { return "link identifier minimum" }
        return codeAndPasswordProblem
    }

    /// The first problem with the random-value fields, or nil.
    private var randomProblem: String? {
        let random = detection.random, code = detection.code, password = detection.password, card = detection.card
        if !kinds.contains(random.kind) || [siteKind, literalKind, code.kind, password.kind, card.kind].contains(random.kind) { return "detection kinds" }
        if random.minimumRun < 1 || random.minimumPiece < 1 || random.minimumSwitches < 1 || random.paddingMaximum < 0 { return "random lengths" }
        // Every set is ASCII, read one UTF-16 unit per character; an empty one would silently turn its rule off.
        let sets = [random.letters, random.digits, random.separators, random.padding, random.prefixJoiner,
                    random.addressLocalPart, random.addressDomain]
        if sets.contains(where: { $0.isEmpty || $0.unicodeScalars.contains { !$0.isASCII } }) { return "random characters" }
        // A run's letters, digits, separators and padding are told apart, or a run could not be read.
        let letters = Set(random.letters), digits = Set(random.digits), separators = Set(random.separators), padding = Set(random.padding)
        if random.padding.count != 1 || random.prefixJoiner.count != 1 || !random.prefixJoiner.allSatisfy(separators.contains)
            || !letters.isDisjoint(with: digits) || !(letters.union(digits)).isDisjoint(with: separators.union(padding))
            || !separators.isDisjoint(with: padding) { return "random characters" }
        // The address search runs outward from each `@`, so neither part may hold one; a domain label holds no dot.
        if (random.addressLocalPart + random.addressDomain).contains("@") || random.addressDomain.contains(".") { return "random characters" }
        // Prefixes are compared exactly, made of the lower-case letters; an empty list would silently turn the prefix test off.
        if random.prefixes.isEmpty || random.prefixes.contains(where: { $0.isEmpty || !$0.allSatisfy { letters.contains($0) && $0.isLowercase } }) { return "random prefixes" }
        return nil
    }

    /// The first problem with the code, password and overlap fields, or nil.
    private var codeAndPasswordProblem: String? {
        let code = detection.code, password = detection.password, card = detection.card
        // Every other kind once, so every pair of kinds has a winner.
        // Every detected kind once, so every pair of them has a winner; the literal kind is never detected.
        if detection.overlapOrder.count != kinds.count - 2 || Set(detection.overlapOrder) != Set(kinds).subtracting([siteKind, literalKind]) { return "overlap order" }
        if !kinds.contains(code.kind) || !kinds.contains(password.kind) || code.kind == siteKind || password.kind == siteKind || code.kind == password.kind
            || code.kind == literalKind || password.kind == literalKind { return "detection kinds" }
        if !kinds.contains(card.kind) || [siteKind, literalKind, code.kind, password.kind].contains(card.kind) { return "detection kinds" }
        // The Luhn check reads each digit as its distance from `0`, so the digits must be ASCII's.
        if card.separators.isEmpty || card.separators.unicodeScalars.contains(where: { $0.value > 0xFFFF })
            || !Set(code.digits).isSubset(of: Set("0123456789")) { return "card characters" }
        if card.gapMaximum < 1 || card.groupDigitsMinimum < 1 || card.digitsMinimum < card.groupDigitsMinimum
            || card.digitsMaximum < card.digitsMinimum { return "card lengths" }
        if let problem = randomProblem { return problem }
        // Read one UTF-16 unit per character; an empty set would silently turn its rule off.
        let unitSets = [detection.lineBreaks, code.pieceCharacters, code.digits, code.upperCaseLetters, code.lowerCaseLetters, code.splitCharacters,
                        code.numberSeparators, code.currencySymbols, password.separators, password.cellBorders, password.trailingPunctuation]
        if unitSets.contains(where: { $0.isEmpty || $0.unicodeScalars.contains { $0.value > 0xFFFF } }) { return "code and password characters" }
        // A digit or letter of a candidate must be a piece character, or a candidate could never form.
        if !Set(code.digits + code.upperCaseLetters + code.lowerCaseLetters).isSubset(of: Set(code.pieceCharacters)) { return "code and password characters" }
        // Values are scanned one UTF-16 unit at a time.
        if password.valueRanges.isEmpty || !Self.areScalarRanges(password.valueRanges) || password.valueRanges.contains(where: { $0[1] > 0xFFFF }) { return "password value characters" }
        // A split character inside a piece would join every run.
        if !Set(code.splitCharacters).isDisjoint(with: Set(code.pieceCharacters)) { return "code and password characters" }
        if code.cues.isEmpty || code.cues.contains(where: \.isEmpty) || code.nonCues.contains(where: \.isEmpty) { return "code cues" }
        if password.labels.isEmpty || password.labels.contains(where: \.isEmpty) || password.separatorWords.isEmpty
            || password.separatorWords.contains(where: \.isEmpty) { return "password labels" }
        let folded = Set(password.labels.map(PrivacyCues.folded))
        if password.separatorOnlyLabels.contains(where: { !folded.contains(PrivacyCues.folded($0)) }) { return "password labels" }
        if code.structurePrefixes.isEmpty || code.structurePrefixes.contains(where: \.isEmpty) { return "code structures" }
        let pairs = password.quotePairs + password.bracketPairs
        if pairs.contains(where: { $0.unicodeScalars.count != 2 || $0.utf16.count != 2 }) || password.quotePairs.isEmpty || password.bracketPairs.isEmpty { return "password pairs" }
        // Offsets add these numbers, so each stays far below where an addition could overflow.
        let ceiling = Int(Int32.max)
        if code.cueWindow < 1 || code.cueWindow > ceiling || code.digitsMinimum < 1 || code.digitsMaximum < code.digitsMinimum
            || code.mixedMinimum < 1 || code.mixedMaximum < code.mixedMinimum
            || code.hyphenDigitsMinimum < 1 || code.hyphenDigitsMinimum > code.digitsMaximum { return "code lengths" }
        if code.years.count != 2 || code.years[0] > code.years[1] { return "code years" }
        if let problem = credentialProblem { return problem }
        // The guard is what keeps an ordinary word from being a password: neither number may turn it off.
        if password.minimumLength < 2 || password.digitWithin < 1 || password.digitWithin > password.maximumLength
            || password.lettersOnlyMinimum < password.minimumLength || password.maximumLength < password.lettersOnlyMinimum
            || password.maximumLength > ceiling || password.blankLinesBeforeValue < 0
            || password.blankLinesBeforeValue > password.maximumLength { return "password lengths" }
        return nil
    }

    /// The first problem with the credential shapes and the recovery codes, or nil. They reuse the password and code
    /// kinds; every character set is read one UTF-16 unit at a time, and an empty one would turn its rule off.
    private var credentialProblem: String? {
        let credential = detection.credential, recovery = detection.recovery
        if credential.kind != detection.password.kind || recovery.kind != detection.code.kind { return "credential kinds" }
        let isUnitSet = { (set: String) in !set.isEmpty && !set.unicodeScalars.contains { $0.value > 0xFFFF } }
        let isUnit = { (set: String) in set.utf16.count == 1 && isUnitSet(set) }
        let key = credential.privateKey, address = credential.addressPassword, token = credential.jsonWebToken
        let sets = [credential.wordCharacters, token.part, key.words, key.body, address.schemeCharacters, address.stops, recovery.characters]
        if !sets.allSatisfy(isUnitSet) || ![address.userEnd, address.passwordEnd, recovery.joiner].allSatisfy(isUnit)
            || [token.start, key.begin, key.end, key.label, key.close, address.start].contains(where: \.isEmpty) { return "credential characters" }
        if recovery.characters.contains(recovery.joiner) || !Set(detection.code.digits).isSubset(of: Set(recovery.characters)) { return "recovery characters" }
        if key.wordsMaximum < key.label.count || key.wordsMaximum > Int(Int32.max) { return "credential lengths" }
        for entry in credential.prefixed {
            if entry.prefixes.isEmpty || entry.prefixes.contains(where: \.isEmpty) || !isUnitSet(entry.body) { return "credential prefixes" }
            if entry.minimum < 1 || entry.minimum > Int(Int32.max) { return "credential lengths" }
        }
        if credential.prefixed.isEmpty { return "credential prefixes" }
        if recovery.cues.isEmpty || recovery.cues.contains(where: \.isEmpty) { return "recovery cues" }
        if recovery.window < 1 || recovery.window > Int(Int32.max) || recovery.minimum < 1 || recovery.maximum < recovery.minimum
            || recovery.maximum > Int(Int32.max) { return "recovery lengths" }
        return nil
    }

    /// A tool-call rule with an empty name or argument list would silently stop guarding that tool, and an empty
    /// result would send the model nothing to read.
    private var toolCallsProblem: String? {
        for rule in [toolCalls.deviceURLArguments, toolCalls.nameArguments, toolCalls.modelFormArguments] {
            if rule.isEmpty || rule.contains(where: { $0.key.isEmpty || $0.value.isEmpty || $0.value.contains(where: \.isEmpty) }) {
                return "tool call arguments"
            }
        }
        let results = toolCalls.results
        if [results.undecodable, results.privateLink, results.privateName, results.unavailable].contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) { return "tool call results" }
        return nil
    }

    /// The first problem with the tool round's handle format, or nil. Each delimiter is one private-use scalar of the
    /// BMP, and the two differ, so JSON never escapes them and a handle never pairs with text; the nonce is ASCII
    /// letters and digits, which JSON never escapes, at least 16 of them so content cannot guess it.
    private var toolRoundProblem: String? {
        let privateUse = UInt32(0xE000)...UInt32(0xF8FF)
        for delimiter in [toolRound.handleOpen, toolRound.handleClose] {
            guard delimiter.unicodeScalars.count == 1, let scalar = delimiter.unicodeScalars.first,
                  privateUse.contains(scalar.value) else { return "tool round delimiters" }
        }
        if toolRound.handleOpen == toolRound.handleClose { return "tool round delimiters" }
        let ascii = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let alphabet = toolRound.nonceAlphabet
        if alphabet.count < 2 || Set(alphabet).count != alphabet.count || !Set(alphabet).isSubset(of: Set(ascii)) { return "tool round nonce alphabet" }
        if toolRound.nonceLength < 16 { return "tool round nonce length" }
        return nil
    }

    /// How far back from an unheld end a cut keeps its edge: the larger of the code cue window and the longest
    /// password and the recovery window, so a value or its cue that runs past the end is never cut to a fragment or sent without its cue. A
    /// card number (at most `card.digitsMaximum` digits and its gaps) is far shorter than either.
    var unheldEndLookAhead: Int { max(detection.code.cueWindow, detection.password.maximumLength, detection.recovery.window) }

    /// Whether every range is two scalar values in order, none of them a surrogate.
    private static func areScalarRanges(_ ranges: [[UInt32]]) -> Bool {
        ranges.allSatisfy { range in
            range.count == 2 && range[0] <= range[1] && range[1] <= 0x10FFFF
                && Unicode.Scalar(range[0]) != nil && Unicode.Scalar(range[1]) != nil && !(range[0] < 0xD800 && range[1] > 0xDFFF)
        }
    }
}
