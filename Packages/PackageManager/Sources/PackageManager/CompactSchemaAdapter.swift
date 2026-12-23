import CryptoKit
import Foundation
import KeyboardCore
import Yams

/// Generated encoding configuration, kept outside the original recipe source catalog.
/// The original effective algebra is retained in order, then its spelling space is folded.
public enum CompactSchemaAdapter {
    /// The eight standard telephone-digit derives, in canonical rule order. Used
    /// for the 9-key companion of a canonical-pinyin source instead of a
    /// destructive `xlit`: `derive` ADDS the digit spelling while the canonical
    /// pinyin key survives, which is what the `canonical` DISPLAY mode needs. The
    /// input-rewrite capability is independent (see `tokenAliasLockValue`).
    static let telephoneDerives: [String] = [
        "derive/[abc]/2/", "derive/[def]/3/", "derive/[hgi]/4/", "derive/[jkl]/5/",
        "derive/[omn]/6/", "derive/[pqrs]/7/", "derive/[tuv]/8/", "derive/[wxyz]/9/",
    ]

    /// The most a source projection may hold before a fold is planned: the bytes the engine hands over,
    /// the distinct tokens, and the spellings a fold derives (each `derive` doubles every spelling that
    /// holds its letter). A syllable inventory (pinyin, jyutping) stays two orders of magnitude below;
    /// a code inventory (157 000 stroke codes fold into about 4 million spellings) does not.
    public static let foldProjectionBytes = 8 * 1024 * 1024
    public static let foldTokenLimit = 8192
    public static let foldSpellingLimit = 500_000

    /// Why folding `projection` would exceed the fold budget, or nil when it fits. Counts the worst
    /// case, the 9-key fold, where every letter moves to a digit.
    public static func foldBudgetExceeded(_ projection: SourceProjection) -> String? {
        if projection.syllables.count > foldTokenLimit {
            return "\(projection.syllables.count) tokens exceed the fold limit of \(foldTokenLimit)"
        }
        var spellings = 0
        for syllable in projection.syllables {
            for spelling in syllable.spellings {
                let letters = Set(spelling.text.lowercased().filter { foldableLetters.contains($0) })
                spellings += 1 << min(letters.count, 30)
                if spellings > foldSpellingLimit {
                    return "folded spellings exceed the limit of \(foldSpellingLimit)"
                }
            }
        }
        return nil
    }

    /// Minimum `max_homophones` for generated 9-key companions. Nine-key folds 3-4 letters per
    /// digit, so a single digit span can hold far more distinct syllables than 26-key; librime's
    /// default (1) or 26-key cap (8) prunes entire Mandarin syllables from the lattice.
    public static let nineKeyMaxHomophones = 32

    private static let wanxiangFullPinyinMark = "xform/Ⅰ//"
    private static let wanxiangNineKeyMark = "xform/ⅱ//"

    /// Wanxiang's scripts read which keyboard they serve from a no-op rule in the algebra. Under the
    /// full-pinyin mark they take digit keys for tones and candidate picks, so nothing composes; the
    /// author's own 9-key scheme carries `wanxiangNineKeyMark`. As in that scheme, initials do not
    /// stand for syllables: on digits they multiply the paths of a long input for no usable reading.
    static func nineKeyAlgebra(_ algebra: [String]) -> [String] {
        guard algebra.contains(wanxiangFullPinyinMark) else { return algebra }
        return algebra.filter { !$0.hasPrefix("abbrev/") }
            .map { $0 == wanxiangFullPinyinMark ? wanxiangNineKeyMark : $0 }
    }

    private static func raiseMaxHomophones(in section: inout [String: Any]) {
        let existing: Int? = {
            if let value = section["max_homophones"] as? Int { return value }
            if let number = section["max_homophones"] as? NSNumber { return number.intValue }
            return nil
        }()
        if let existing, existing >= nineKeyMaxHomophones { return }
        section["max_homophones"] = nineKeyMaxHomophones
    }

    public static func identifier(sourceID: String, fold: CompactFold) -> String {
        let hash = SHA256.hash(data: Data(sourceID.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return "keyboard_" + hash + "_" + fold.id
    }

    public struct AuxiliaryPrismCompanion: Equatable, Sendable {
        public let schemaID: String
        public let namespace: String
        public let dictionary: String
        public let body: Data
    }

    /// Builds folded prism dependency schemas for qualifying auxiliary word-table translators
    /// (`table_translator@<ns>` with a separate dictionary, `abc` tag, and `enable_sentence: false`,
    /// e.g. `songyan_en` / `melt_eng`). Uses single-pass `xlit` rules so compilation stays O(N).
    public static func auxiliaryPrismCompanions(
        compiled: Data, sourceID: String, fold compactFold: CompactFold,
        availableDictionaries: Set<String>? = nil
    ) -> [AuxiliaryPrismCompanion] {
        guard compiled.count <= RecipeResourceBudget.sourceFile,
            let text = String(data: compiled, encoding: .utf8),
            let root = (try? BoundedYAML.load(yaml: text)) as? [String: Any],
            let producer = Self.autoAdaptableProducer(inCompiled: compiled),
            producer.klass == .script,
            let engine = root["engine"] as? [String: Any],
            let translators = engine["translators"] as? [String]
        else { return [] }
        let primaryDict = (root[producer.namespace] as? [String: Any])?["dictionary"] as? String
        let target = identifier(sourceID: sourceID, fold: compactFold)
        let foldMap = compactFold.map
        let foldTarget = String(Self.foldableLetters.map { foldMap[$0] ?? $0 })
        let auxAlphabet = String(Set(foldTarget).sorted())
        var result: [AuxiliaryPrismCompanion] = []
        var seen = Set<String>()
        for entry in translators {
            guard entry.hasPrefix("table_translator@") else { continue }
            let ns = String(entry.dropFirst("table_translator@".count))
            guard !ns.isEmpty, ns != producer.namespace, seen.insert(ns).inserted else { continue }
            guard
                ns.allSatisfy({
                    ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "_"
                })
            else {
                continue
            }
            guard let section = root[ns] as? [String: Any],
                let auxDict = section["dictionary"] as? String, !auxDict.isEmpty,
                auxDict != primaryDict
            else { continue }
            if let availableDictionaries, !availableDictionaries.contains(auxDict) { continue }
            if let tag = section["tag"] as? String, tag != "abc" { continue }
            guard (section["enable_sentence"] as? Bool) == false else { continue }
            let auxSchemaID = "\(target)_\(ns)"
            let doc: [String: Any] = [
                "schema": [
                    "schema_id": auxSchemaID,
                    "name": auxSchemaID,
                    "version": "1",
                ],
                "engine": [
                    "processors": ["speller"],
                    "segmentors": ["abc_segmentor"],
                    "translators": ["table_translator"],
                ],
                "speller": [
                    "alphabet": auxAlphabet,
                    "algebra": [
                        "xlit/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/",
                        "xlit/\(Self.foldableLetters)/\(foldTarget)/",
                    ],
                ],
                "translator": [
                    "dictionary": auxDict,
                    "prism": auxSchemaID,
                    "enable_user_dict": false,
                    "enable_sentence": false,
                    "enable_encoder": false,
                ],
            ]
            guard let dumped = try? Yams.dump(object: doc, sortKeys: true) else { continue }
            result.append(
                AuxiliaryPrismCompanion(
                    schemaID: auxSchemaID, namespace: ns, dictionary: auxDict,
                    body: Data(dumped.utf8)))
        }
        return result
    }

    public static func generate(
        compiled: Data, sourceID: String, fold compactFold: CompactFold,
        canonicalTelephoneDerive: Bool = false,
        prependAlgebra: [String]? = nil,
        extraAlphabet: String = "",
        eraseSourceDigitSpellings: Bool = false,
        aliasLength: Int = 0,
        adaptedAuxiliaryPrisms: [String: String] = [:]
    ) throws -> Data {
        guard compiled.count <= RecipeResourceBudget.sourceFile,
            let text = String(data: compiled, encoding: .utf8),
            var root = try BoundedYAML.load(yaml: text) as? [String: Any],
            var schema = root["schema"] as? [String: Any],
            schema["schema_id"] as? String == sourceID,
            // The SAME primary-producer contract as `adaptability` and the native
            // bridge: this generator adapts ONLY a unique DEFAULT
            // `script_translator`. A table source must go to the table generator
            // (never here), and a named-only producer is not auto-adaptable.
            let producer = Self.autoAdaptableProducer(inCompiled: compiled),
            producer.klass == .script,
            var speller = root["speller"] as? [String: Any],
            var translator = root[producer.namespace] as? [String: Any],
            let dictionary = translator["dictionary"] as? String, !dictionary.isEmpty
        else {
            throw RecipeInstallError.invalidResource(PackageText.string("adapter.error.notPinyinOrShuangpin"))
        }
        let alphabet = speller["alphabet"] as? String ?? "abcdefghijklmnopqrstuvwxyz"
        // ONE shared physical-alphabet contract, consumed by BOTH `adaptability`
        // and `generate`, so a source can never pass one and fail the other. The
        // fold rules and target alphabet are built from the letters this source
        // ACTUALLY declares (`presentLetters`); a key the source does not have is
        // never invented.
        let foldMap = compactFold.map
        let nineKey = compactFold.isPhoneDigits
        guard let fold = Self.physicalFold(sourceAlphabet: alphabet, fold: compactFold) else {
            throw RecipeInstallError.invalidResource(PackageText.string("adapter.error.alphabetUnfit"))
        }
        let presentLetters = Self.foldableLetters.filter { alphabet.contains($0) }
        // Merge over the source's OWN letters only.
        let mergeSource = presentLetters
        let mergeTarget = String(presentLetters.map { foldMap[$0] ?? $0 })
        let target = identifier(sourceID: sourceID, fold: compactFold)
        schema["schema_id"] = target
        schema["name"] = PackageText.format(
            "adapter.name.compact", schema["name"] as? String ?? sourceID, compactFold.keyCount)
        root["schema"] = schema
        // Dictionary default user_dict is the dictionary name, NOT the new schema ID.
        if translator["user_dict"] == nil { translator["user_dict"] = dictionary }
        translator["prism"] = target
        // Typo correction substitutes physical QWERTY neighbours; on merged (14/18) or numeric
        // (9) keys it is meaningless, so a companion never inherits the source's switch.
        if translator[TypoCorrection.configLeaf] != nil { translator[TypoCorrection.configLeaf] = false }
        if !nineKey { Self.addExactTokenPreedit(fold.exactTokenPreedit, to: &translator) }
        if nineKey {
            Self.raiseMaxHomophones(in: &translator)
            if var grammar = root["songyan_grammar"] as? [String: Any], grammar["max_homophones"] != nil {
                Self.raiseMaxHomophones(in: &grammar)
                root["songyan_grammar"] = grammar
            }
        }
        // Post-commit prediction (predictor / predict_translator and their config) is inherited
        // as is: it keys on commits, not on the spelling, so compact input predicts the same.
        root[producer.namespace] = translator
        for (auxNamespace, auxPrismID) in adaptedAuxiliaryPrisms {
            guard var auxSection = root[auxNamespace] as? [String: Any] else { continue }
            auxSection["prism"] = auxPrismID
            // Folded keyboards match many Chinese acronyms for any short English word; disable
            // prefix completions and lift exact table matches ahead of script_translator so
            // `folded_en_filter` can frequency-sort and interleave top English words in O(1).
            auxSection["enable_completion"] = false
            auxSection["initial_quality"] = 2.5
            root[auxNamespace] = auxSection
        }
        if !adaptedAuxiliaryPrisms.isEmpty, var engine = root["engine"] as? [String: Any] {
            var filters = engine["filters"] as? [String] ?? []
            if !filters.contains("folded_en_filter") {
                if let uniq = filters.firstIndex(of: "uniquifier") {
                    filters.insert("folded_en_filter", at: uniq)
                } else {
                    filters.append("folded_en_filter")
                }
            }
            engine["filters"] = filters
            root["engine"] = engine
        }
        var algebra = speller["algebra"] as? [String] ?? []
        if nineKey { algebra = nineKeyAlgebra(algebra) }
        // Wanxiang draws a digit typed after a letter as the tone it stands for on 26 keys (`8` as
        // `²`); on the keypad every digit is letters.
        if nineKey, (speller["algebra"] as? [String])?.contains(wanxiangFullPinyinMark) == true {
            root.removeValue(forKey: "tone_preedit")
        }
        let preserveCanonical = nineKey && canonicalTelephoneDerive
        if let prependAlgebra {
            // Alias layer: inserted BEFORE the untouched source algebra so the
            // merged grammar (and every source key) stays byte-identical. The
            // opaque aliases are digits no source rule is expected to touch; the
            // runtime re-proves each alias against the live prism regardless.
            algebra.insert(contentsOf: prependAlgebra, at: 0)
        }
        if nineKey && eraseSourceDigitSpellings {
            // Before the fold: once letters become digits, a source digit could no
            // longer be told apart from a telephone key.
            if aliasLength > 0 { algebra.append(Self.cutAliasErase(aliasLength: aliasLength)) }
            algebra.append(Self.sourceDigitSpellingErase)
        }
        if preserveCanonical {
            // Preserve canonical pinyin keys and ADD the telephone digits. A
            // destructive `xlit/a-z/2-9/` would replace the canonical spelling
            // space outright and make an exact-spelling rewrite impossible.
            algebra.append(contentsOf: telephoneDerives)
        } else if !nineKey {
            // Letter groups ADD the folded spelling per letter and keep the source
            // letters, so a key's exact letter (picked by a sideways swipe) still
            // spells. Every key sends a fold fixpoint, so tapped input matches exactly
            // the spellings the old destructive merge produced; partial folds need an
            // unfolded letter, which only an exact pick sends. The key's own letter is
            // its tap code, so its exact pick sends a token derived from that letter
            // alone, ahead of the fold. Lowercase only: the merge never folded a
            // source's uppercase abbreviation keys either.
            algebra.append(contentsOf: fold.exactTokenRules)
            algebra.append(
                contentsOf: mergeSource.compactMap { letter in
                    guard let folded = foldMap[letter], folded != letter else { return nil }
                    return "derive/\(letter)/\(folded)/"
                })
        } else {
            // Digit merge for a non-canonical 9-key source. For the alias layer this is
            // REQUIRED (it turns the source codes into the numeric codes); the
            // prepended aliases are digit-only so it cannot touch them.
            algebra.append("xlit/\(mergeSource)/\(mergeTarget)/")
        }
        speller["algebra"] = algebra
        // The companion alphabet is the union of the compact physical keys, the
        // source's own (present) letters, its pass-through punctuation, and the
        // alias characters when the alias layer is used. No inventing: only keys
        // that exist in the source or in the compact layout are accepted, and the
        // source characters the layout never sends are left out.
        let typeable = String(
            Set(fold.typeableAlphabet)
                .union(Set(extraAlphabet)).sorted())
        speller["alphabet"] = typeable
        speller["initials"] = typeable
        root["speller"] = speller
        // A bare numeric spelling must reach abc_segmentor, not a number recognizer.
        // Sample the 9-key digit alphabet generically (single digits AND multi-digit
        // runs) so no particular word/code is hardcoded. On letter groups an exact
        // token, alone or after a letter, must not read as an email or similar either.
        let digits = "23456789"
        let samples =
            nineKey
            ? Array(digits).map(String.init)
                + [String(digits), String(digits.prefix(2)), String(digits.prefix(5))]
            : fold.exactTokens.flatMap { [String($0), "a\($0)"] }
        if !samples.isEmpty, var recognizer = root["recognizer"] as? [String: Any],
            var patterns = recognizer["patterns"] as? [String: String]
        {
            for (name, pattern) in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else {
                    throw RecipeInstallError.invalidResource(
                        PackageText.format("adapter.error.cannotCheckRecognizer", name))
                }
                if samples.contains(where: {
                    regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
                }) {
                    patterns.removeValue(forKey: name)
                }
            }
            recognizer["patterns"] = patterns
            root["recognizer"] = recognizer
        }
        // Numeric candidate shortcuts must not consume the adapter's composition keys.
        if nineKey, var binder = root["key_binder"] as? [String: Any],
            let bindings = binder["bindings"] as? [[String: Any]]
        {
            binder["bindings"] = bindings.filter {
                guard let accept = $0["accept"] as? String else { return true }
                return !Set("23456789").contains(Character(accept.count == 1 ? accept : "\0"))
            }
            root["key_binder"] = binder
        }
        root.removeValue(forKey: "__build_info")
        return Data(try Yams.dump(object: root, sortKeys: true).utf8)
    }
}
