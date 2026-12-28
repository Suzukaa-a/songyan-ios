import Foundation

/// One raw touch sample along a glide gesture in view-local coordinates (points).
public struct GlidePoint: Equatable, Sendable {
    public let x: Float
    public let y: Float
    public let timestampMs: Int64

    public init(x: Float, y: Float, timestampMs: Int64 = 0) {
        self.x = x
        self.y = y
        self.timestampMs = timestampMs
    }
}

/// Center and size of one glide-eligible key (`a`..`z` or `;`) in the same coordinate space as `GlidePoint`.
public struct GlideKeyCenter: Equatable, Sendable {
    public let ch: Character
    public let x: Float
    public let y: Float
    public let width: Float
    public let height: Float
    /// Code sent to the active Rime adapter when tapping this key (equals `ch` on 26-key).
    public let transport: Character

    public init(
        ch: Character,
        x: Float,
        y: Float,
        width: Float,
        height: Float,
        transport: Character? = nil
    ) {
        self.ch = ch
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.transport = transport ?? ch
    }
}

/// Decoded glide candidate ranked highest-score first.
public struct GlideCandidate: Equatable, Sendable {
    public let text: String
    public let score: Float
    /// Number of Mandarin syllables represented by `text` (1 for English or single-syllable Pinyin).
    public let syllableCount: Int

    public init(text: String, score: Float, syllableCount: Int = 1) {
        self.text = text
        self.score = score
        self.syllableCount = syllableCount
    }
}

/// Arbitration between single-key corner flick and continuous glide typing.
public enum GlideArbitration {
    public static let minCrossKeyPt: Float = 14
    public static let startTravelPt: Float = 26
    public static let flickOverrideSidewaysPt: Float = 18
    public static let flickOverridePt: Float = 50
    public static let verticalFlickRatio: Float = 2.2

    public static func shouldStart(
        glideEnabled: Bool,
        startedOnLetter: Bool,
        enteredDifferentLetter: Bool,
        enteredSecondLetter: Bool = false,
        flickEnabled: Bool,
        flickArmed: Bool,
        flickVoid: Bool,
        dxPt: Float,
        dyPt: Float
    ) -> Bool {
        guard glideEnabled, startedOnLetter else { return false }
        let distPt = hypot(dxPt, dyPt)
        if flickArmed {
            guard enteredDifferentLetter || enteredSecondLetter else { return false }
            return enteredSecondLetter || abs(dxPt) >= flickOverrideSidewaysPt || distPt >= flickOverridePt
        }
        if enteredDifferentLetter, distPt >= minCrossKeyPt {
            if flickEnabled, !flickVoid,
                abs(dyPt) > abs(dxPt) * verticalFlickRatio,
                distPt < startTravelPt
            {
                return false
            }
            return true
        }
        return false
    }

    /// The first letter other than `start` the finger has entered, given the one already recorded and the
    /// letter under it now. Once set it never changes, so "entered a different letter" is sticky for the press.
    public static func firstOtherLetter(firstOther: Character?, start: Character, current: Character?) -> Character? {
        if let firstOther { return firstOther }
        guard let current, current != start else { return nil }
        return current
    }

    /// Whether `current` is a second distinct non-start letter after `firstOther`.
    public static func entersSecondLetter(firstOther: Character?, start: Character, current: Character?) -> Bool {
        guard let firstOther, let current else { return false }
        return current != start && current != firstOther
    }

    /// Inserts an automatic leading space before a glided English word after a word or closing punctuation.
    public static func shouldAutoSpace(before previousChar: Character) -> Bool {
        if previousChar.isLetter || previousChar.isNumber { return true }
        return ".,!?;:)]}\"'".contains(previousChar)
    }
}

/// The four canonical input methods of the dedicated `songyan-pinyin` scheme package supported by glide typing.
public enum SongyanGlideProfile: String, CaseIterable, Sendable {
    case quanpin = "songyan_pinyin"
    case flypy = "songyan_flypy"
    case ziranma = "songyan_double_pinyin"
    case mspy = "songyan_mspy"

    public static let packagePrimarySchemaID = "songyan_pinyin"

    public var isShuangpin: Bool { self != .quanpin }

    public static func from(schemaID: String) -> SongyanGlideProfile? {
        Self(rawValue: schemaID)
    }

    public static func isSongyanPinyinPackage<C: Collection>(_ availableSchemaIDs: C) -> Bool
    where C.Element == String {
        availableSchemaIDs.contains(packagePrimarySchemaID)
    }

    /// 9-key folds 3–4 letters onto each digit key, so a single glide trajectory cannot distinguish
    /// same-key repeats (e.g. `sha` 742 vs `shi a` 7442) and cannot target exact T9 digit lengths.
    /// Switching 9-key to its 26-key English page remains eligible.
    public static func supportsLayout(_ layout: KeyboardLayoutKind, isEnglishMode: Bool) -> Bool {
        isEnglishMode || layout != .phone9
    }
}

/// Exact Mandarin syllable -> key-sequence encoder matching `songyan_algebra.yaml` for
/// `songyan_pinyin`, `songyan_flypy` (小鹤), `songyan_double_pinyin` (自然码), and `songyan_mspy` (微软).
public enum SongyanShuangpin {
    public static func encodeSyllable(_ syllable: String, profile: SongyanGlideProfile) -> String? {
        guard !syllable.isEmpty, syllable.allSatisfy({ $0 >= "a" && $0 <= "z" && $0.isASCII }) else { return nil }
        switch profile {
        case .quanpin: return syllable
        case .flypy: return encodeFlypy(syllable)
        case .ziranma: return encodeZiranma(syllable)
        case .mspy: return encodeMspy(syllable)
        }
    }

    public static func encodeSyllables(_ syllables: [String], profile: SongyanGlideProfile) -> String? {
        guard !syllables.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(syllables.count * 3)
        for syl in syllables {
            guard let encoded = encodeSyllable(syl, profile: profile) else { return nil }
            out.append(encoded)
        }
        return out
    }

    private static let zeroInitialKeepTwo: Set<String> = ["ai", "an", "ao", "ei", "en", "er", "ou"]

    private static func splitInitial(_ raw: String) -> (Character, String) {
        if raw.hasPrefix("zh") { return ("v", String(raw.dropFirst(2))) }
        if raw.hasPrefix("ch") { return ("i", String(raw.dropFirst(2))) }
        if raw.hasPrefix("sh") { return ("u", String(raw.dropFirst(2))) }
        return (raw.first!, String(raw.dropFirst()))
    }

    private static func encodeFlypy(_ s: String) -> String {
        if s == "a" || s == "e" || s == "o" { return s + s }
        if s == "ang" { return "ah" }
        if s == "eng" { return "eg" }
        if zeroInitialKeepTwo.contains(s) { return s }
        let (initial, rest) = splitInitial(s)
        guard let finalKey = flypyFinals[rest] else { return s }
        return "\(initial)\(finalKey)"
    }

    private static func encodeZiranma(_ s: String) -> String {
        if s == "a" || s == "e" || s == "o" { return s + s }
        if s == "ang" { return "ah" }
        if s == "eng" { return "eg" }
        if zeroInitialKeepTwo.contains(s) { return s }
        let (initial, rest) = splitInitial(s)
        guard let finalKey = ziranmaFinals[rest] else { return s }
        return "\(initial)\(finalKey)"
    }

    private static func encodeMspy(_ s: String) -> String {
        if let first = s.first, first == "a" || first == "o" || first == "e" {
            guard let finalKey = mspyFinals[s] else { return "o" + s }
            return "o\(finalKey)"
        }
        let (initial, rest) = splitInitial(s)
        guard let finalKey = mspyFinals[rest] else { return s }
        return "\(initial)\(finalKey)"
    }

    private static let flypyFinals: [String: Character] = [
        "a": "a", "o": "o", "e": "e", "i": "i", "u": "u", "v": "v",
        "iu": "q", "ei": "w", "uan": "r", "ue": "t", "ve": "t", "un": "y",
        "uo": "o", "ie": "p", "ong": "s", "iong": "s", "ai": "d", "en": "f",
        "eng": "g", "ang": "h", "an": "j", "ing": "k", "uai": "k", "iang": "l",
        "uang": "l", "ou": "z", "ia": "x", "ua": "x", "ao": "c", "ui": "v",
        "in": "b", "iao": "n", "ian": "m",
    ]

    private static let ziranmaFinals: [String: Character] = [
        "a": "a", "o": "o", "e": "e", "i": "i", "u": "u", "v": "v",
        "iu": "q", "ia": "w", "ua": "w", "uan": "r", "van": "r", "ue": "t",
        "ve": "t", "ing": "y", "uai": "y", "uo": "o", "un": "p", "vn": "p",
        "ong": "s", "iong": "s", "iang": "d", "uang": "d", "en": "f", "eng": "g",
        "ang": "h", "an": "j", "ao": "k", "ai": "l", "ei": "z", "ie": "x",
        "iao": "c", "ui": "v", "ou": "b", "in": "n", "ian": "m",
    ]

    /// This final needs a physical code key beyond the 26 letters.
    public static let microsoftIngKey: Character = ";"

    private static let mspyFinals: [String: Character] = [
        "a": "a", "o": "o", "e": "e", "i": "i", "u": "u", "v": "y",
        "iu": "q", "ia": "w", "ua": "w", "er": "r", "uan": "r", "ue": "t",
        "ve": "v", "uai": "y", "uo": "o", "un": "p", "ong": "s", "iong": "s",
        "iang": "d", "uang": "d", "en": "f", "eng": "g", "ang": "h", "an": "j",
        "ao": "k", "ai": "l", "ing": microsoftIngKey, "ei": "z", "ie": "x", "iao": "c",
        "ui": "v", "ou": "b", "in": "n", "ian": "m",
    ]
}

/// SHARK2-style geometric path resampling and Location + Shape channel scoring.
public enum GlideGeometry {
    public static let sampleCount = 24
    /// ASCII `a`..`z` (0..25) plus `;` (26, for MSPY `ing`).
    public static let keyCount = 27

    public static func keyIndex(_ ch: Character) -> Int {
        guard let ascii = ch.lowercased().first?.asciiValue else { return -1 }
        if ascii >= 97 && ascii <= 122 { return Int(ascii - 97) }
        if ascii == 59 { return 26 }  // ';'
        return -1
    }

    public static func keyIndex(utf8 byte: UInt8) -> Int {
        if byte >= 97 && byte <= 122 { return Int(byte - 97) }
        if byte >= 65 && byte <= 90 { return Int(byte - 65) }
        if byte == 59 { return 26 }
        return -1
    }

    public static func keyChar(forIndex idx: Int) -> Character {
        if idx >= 0 && idx < 26 { return Character(UnicodeScalar(97 + idx)!) }
        return ";"
    }

    public struct KeyMap: Sendable {
        private var centers: [GlideKeyCenter?]
        public let keyWidth: Float
        public let keyHeight: Float
        public let allKeys: [GlideKeyCenter]

        public init(_ keys: [GlideKeyCenter]) {
            var arr = [GlideKeyCenter?](repeating: nil, count: GlideGeometry.keyCount)
            var sumW: Float = 0
            var sumH: Float = 0
            var list: [GlideKeyCenter] = []
            list.reserveCapacity(GlideGeometry.keyCount)
            for k in keys {
                let idx = GlideGeometry.keyIndex(k.ch)
                if idx >= 0 {
                    let norm = GlideKeyCenter(
                        ch: GlideGeometry.keyChar(forIndex: idx),
                        x: k.x, y: k.y, width: k.width, height: k.height)
                    arr[idx] = norm
                    list.append(norm)
                    sumW += k.width
                    sumH += k.height
                }
            }
            self.centers = arr
            self.allKeys = list
            self.keyWidth = list.isEmpty ? 1 : max(sumW / Float(list.count), 1)
            self.keyHeight = list.isEmpty ? 1 : max(sumH / Float(list.count), 1)
        }

        public subscript(_ ch: Character) -> GlideKeyCenter? {
            let idx = GlideGeometry.keyIndex(ch)
            guard idx >= 0 && idx < GlideGeometry.keyCount else { return nil }
            return centers[idx]
        }

        public subscript(index idx: Int) -> GlideKeyCenter? {
            guard idx >= 0 && idx < GlideGeometry.keyCount else { return nil }
            return centers[idx]
        }

        public func nearbyKeys(x: Float, y: Float, maxDistKeys: Float = 1.45, limit: Int = 5) -> [(Character, Float)] {
            var hits: [(GlideKeyCenter, Float)] = []
            hits.reserveCapacity(12)
            for k in allKeys {
                let d = hypot((x - k.x) / keyWidth, (y - k.y) / keyHeight)
                if d <= maxDistKeys { hits.append((k, d)) }
            }
            hits.sort { $0.1 < $1.1 }
            var result: [(Character, Float)] = []
            result.reserveCapacity(limit * 2)
            var distinctPositions = 0
            var lastX: Float?
            var lastY: Float?
            for (k, d) in hits {
                let samePos: Bool
                if let lx = lastX, let ly = lastY {
                    samePos = abs(k.x - lx) <= keyWidth * 0.05 && abs(k.y - ly) <= keyHeight * 0.05
                } else {
                    samePos = false
                }
                if !samePos {
                    if distinctPositions >= limit { break }
                    distinctPositions += 1
                    lastX = k.x
                    lastY = k.y
                }
                result.append((k.ch, d))
            }
            return result
        }

        public func keyDistance(x: Float, y: Float, ch: Character) -> Float {
            guard let k = self[ch] else { return 10 }
            return hypot((x - k.x) / keyWidth, (y - k.y) / keyHeight)
        }

        /// Whether `(x, y)` lies inside or on the immediate border of any letter key, excluding
        /// surrounding non-letter surfaces such as Space, Return, Delete, and the candidate bar.
        func isInsideLetterArea(
            x: Float, y: Float, maxDistKeys: Float = GlideGeometry.letterAreaRadius
        ) -> Bool {
            for k in allKeys {
                let w = max(k.width, keyWidth)
                let h = max(k.height, keyHeight)
                if hypot((x - k.x) / w, (y - k.y) / h) <= maxDistKeys { return true }
            }
            return false
        }
    }

    public struct ResampledPath: Sendable {
        public let locX: [Float]
        public let locY: [Float]
        public let shapeX: [Float]
        public let shapeY: [Float]
        public let totalLengthKeys: Float
        public let rawStartX: Float
        public let rawStartY: Float
        public let rawEndX: Float
        public let rawEndY: Float
    }

    public static func resample(points: [GlidePoint], keyMap: KeyMap) -> ResampledPath? {
        guard points.count >= 2, !keyMap.allKeys.isEmpty else { return nil }
        let n = points.count
        var xs = [Float](repeating: 0, count: n)
        var ys = [Float](repeating: 0, count: n)
        for i in 0..<n {
            xs[i] = points[i].x / keyMap.keyWidth
            ys[i] = points[i].y / keyMap.keyHeight
        }
        var locX = [Float](repeating: 0, count: sampleCount)
        var locY = [Float](repeating: 0, count: sampleCount)
        let totalLen = resamplePolyline(xs: xs, ys: ys, n: n, outX: &locX, outY: &locY)
        var shapeX = [Float](repeating: 0, count: sampleCount)
        var shapeY = [Float](repeating: 0, count: sampleCount)
        normalizeShape(srcX: locX, srcY: locY, dstX: &shapeX, dstY: &shapeY)
        return ResampledPath(
            locX: locX, locY: locY, shapeX: shapeX, shapeY: shapeY,
            totalLengthKeys: totalLen,
            rawStartX: points.first!.x, rawStartY: points.first!.y,
            rawEndX: points.last!.x, rawEndY: points.last!.y)
    }

    public static func buildWordTemplate(
        word: String,
        keyMap: KeyMap,
        tmpRawX: inout [Float],
        tmpRawY: inout [Float],
        outLocX: inout [Float],
        outLocY: inout [Float],
        outShapeX: inout [Float],
        outShapeY: inout [Float]
    ) -> Float {
        var count = 0
        var prevIdx = -1
        for byte in word.utf8 {
            let idx = keyIndex(utf8: byte)
            if idx < 0 { continue }
            if idx == prevIdx { continue }
            guard let k = keyMap[index: idx] else { return -1 }
            if count < tmpRawX.count {
                tmpRawX[count] = k.x / keyMap.keyWidth
                tmpRawY[count] = k.y / keyMap.keyHeight
                count += 1
            }
            prevIdx = idx
        }
        guard count > 0 else { return -1 }
        let len = resamplePolyline(xs: tmpRawX, ys: tmpRawY, n: count, outX: &outLocX, outY: &outLocY)
        normalizeShape(srcX: outLocX, srcY: outLocY, dstX: &outShapeX, dstY: &outShapeY)
        return len
    }

    public static func templateCost(
        path: ResampledPath,
        tplLocX: [Float],
        tplLocY: [Float],
        tplShapeX: [Float],
        tplShapeY: [Float],
        tplLengthKeys: Float
    ) -> Float {
        var locSum: Float = 0
        var locWeightSum: Float = 0
        var shapeSum: Float = 0
        for i in 0..<sampleCount {
            let lDist = hypot(path.locX[i] - tplLocX[i], path.locY[i] - tplLocY[i])
            let w: Float
            if i == 0 || i == sampleCount - 1 {
                w = 1.8
            } else if i == 1 || i == sampleCount - 2 {
                w = 1.35
            } else {
                w = 1.0
            }
            locSum += lDist * w
            locWeightSum += w
            shapeSum += hypot(path.shapeX[i] - tplShapeX[i], path.shapeY[i] - tplShapeY[i])
        }
        let meanLoc = locSum / locWeightSum
        let meanShape = shapeSum / Float(sampleCount)
        let lenRatio: Float
        if tplLengthKeys > 0.25 && path.totalLengthKeys > 0.25 {
            let big = max(tplLengthKeys, path.totalLengthKeys)
            let small = min(tplLengthKeys, path.totalLengthKeys)
            lenRatio = min(big / small - 1, 4.5)
        } else {
            lenRatio = 0
        }
        return meanLoc * 0.90 + meanShape * 0.85 + lenRatio * 0.22
    }

    static func resamplePolyline(
        xs: [Float], ys: [Float], n: Int,
        outX: inout [Float], outY: inout [Float]
    ) -> Float {
        if n == 1 {
            for i in 0..<sampleCount {
                outX[i] = xs[0]
                outY[i] = ys[0]
            }
            return 0
        }
        var total: Float = 0
        for i in 1..<n { total += hypot(xs[i] - xs[i - 1], ys[i] - ys[i - 1]) }
        if total < 1e-4 {
            for i in 0..<sampleCount {
                outX[i] = xs[0]
                outY[i] = ys[0]
            }
            return 0
        }
        let step = total / Float(sampleCount - 1)
        outX[0] = xs[0]
        outY[0] = ys[0]
        var outIdx = 1
        var accum: Float = 0
        var prevX = xs[0]
        var prevY = ys[0]
        var i = 1
        while i < n && outIdx < sampleCount {
            let curX = xs[i]
            let curY = ys[i]
            let seg = hypot(curX - prevX, curY - prevY)
            if seg > 1e-6 && accum + seg >= step {
                let t = (step - accum) / seg
                let nx = prevX + t * (curX - prevX)
                let ny = prevY + t * (curY - prevY)
                outX[outIdx] = nx
                outY[outIdx] = ny
                outIdx += 1
                prevX = nx
                prevY = ny
                accum = 0
            } else {
                accum += seg
                prevX = curX
                prevY = curY
                i += 1
            }
        }
        while outIdx < sampleCount {
            outX[outIdx] = xs[n - 1]
            outY[outIdx] = ys[n - 1]
            outIdx += 1
        }
        return total
    }

    private static func normalizeShape(srcX: [Float], srcY: [Float], dstX: inout [Float], dstY: inout [Float]) {
        var meanX: Float = 0
        var meanY: Float = 0
        for i in 0..<sampleCount {
            meanX += srcX[i]
            meanY += srcY[i]
        }
        meanX /= Float(sampleCount)
        meanY /= Float(sampleCount)
        var sumSq: Float = 0
        for i in 0..<sampleCount {
            let dx = srcX[i] - meanX
            let dy = srcY[i] - meanY
            sumSq += dx * dx + dy * dy
        }
        let scale = max(sqrt(sumSq / Float(sampleCount)), 0.25)
        for i in 0..<sampleCount {
            dstX[i] = (srcX[i] - meanX) / scale
            dstY[i] = (srcY[i] - meanY) / scale
        }
    }
    static let letterAreaRadius: Float = 0.78
    static let endKeyRadius: Float = 1.60
    static let overshootEndKeyRadius: Float = 1.85

    /// Drops trailing samples recorded after a fast swipe leaves the letter grid (e.g. momentum
    /// carrying the thumb past `n`/`m` onto Return, Space, or the screen edge), so the overshoot
    /// tail neither warps the trajectory nor pushes the release point outside the end-key radius.
    static func trimTrailingOvershoot(points: [GlidePoint], keyMap: KeyMap) -> (points: [GlidePoint], trimmed: Bool) {
        guard points.count >= 2, !keyMap.allKeys.isEmpty else { return (points, false) }
        if let last = points.last, keyMap.isInsideLetterArea(x: last.x, y: last.y) {
            return (points, false)
        }
        var lastInside = -1
        for i in stride(from: points.count - 2, through: 0, by: -1) {
            if keyMap.isInsideLetterArea(x: points[i].x, y: points[i].y) {
                lastInside = i
                break
            }
        }
        guard lastInside >= 0 else { return (points, false) }
        if lastInside >= 1 {
            return (Array(points[0...lastInside]), true)
        }
        let a = points[0]
        let b = points[1]
        for step in stride(from: 3, through: 1, by: -1) {
            let t = Float(step) * 0.25
            let mx = a.x + (b.x - a.x) * t
            let my = a.y + (b.y - a.y) * t
            if keyMap.isInsideLetterArea(x: mx, y: my) {
                return ([a, GlidePoint(x: mx, y: my, timestampMs: b.timestampMs)], true)
            }
        }
        return (Array(points[0...1]), true)
    }
}

/// Fast English glide decoder backed by `glide_en_lexicon.txt` plus guarded learned words & bigrams.
public final class EnglishGlideDecoder: Sendable {
    public struct Entry: Sendable {
        public let word: String
        public let normalized: String
        public let logFreq: Float
        public init(word: String, normalized: String, logFreq: Float) {
            self.word = word
            self.normalized = normalized
            self.logFreq = logFreq
        }
    }

    private static let freqWeight: Float = 0.24
    private static let maxAcceptedCost: Float = 3.05
    private let buckets: [[Entry]]

    public init(entries: [Entry] = EnglishGlideDecoder.loadBundledLexicon()) {
        var b = [[Entry]](repeating: [], count: 26 * 26)
        for entry in entries {
            let idx = Self.bucketIndex(entry.normalized)
            if idx >= 0 { b[idx].append(entry) }
        }
        self.buckets = b
    }

    public func decode(
        points: [GlidePoint],
        keyCenters: [GlideKeyCenter],
        learnedWords: [EnglishNextWordModel.LearnedWord] = [],
        bigramBoosts: Set<String> = [],
        limit: Int = 4,
        isCancelled: () -> Bool = { false }
    ) -> [GlideCandidate] {
        guard points.count >= 2, !keyCenters.isEmpty, limit > 0 else { return [] }
        let keyMap = GlideGeometry.KeyMap(keyCenters)
        let (effectivePoints, trimmed) = GlideGeometry.trimTrailingOvershoot(points: points, keyMap: keyMap)
        guard let path = GlideGeometry.resample(points: effectivePoints, keyMap: keyMap) else { return [] }
        let startKeys = keyMap.nearbyKeys(
            x: path.rawStartX, y: path.rawStartY, maxDistKeys: GlideGeometry.endKeyRadius, limit: 5)
        let endRadius = trimmed ? GlideGeometry.overshootEndKeyRadius : GlideGeometry.endKeyRadius
        let endKeys = keyMap.nearbyKeys(
            x: path.rawEndX, y: path.rawEndY, maxDistKeys: endRadius, limit: 5)
        guard !startKeys.isEmpty, !endKeys.isEmpty else { return [] }

        var tmpRawX = [Float](repeating: 0, count: 32)
        var tmpRawY = [Float](repeating: 0, count: 32)
        var tplLocX = [Float](repeating: 0, count: GlideGeometry.sampleCount)
        var tplLocY = [Float](repeating: 0, count: GlideGeometry.sampleCount)
        var tplShapeX = [Float](repeating: 0, count: GlideGeometry.sampleCount)
        var tplShapeY = [Float](repeating: 0, count: GlideGeometry.sampleCount)

        var scored: [GlideCandidate] = []
        scored.reserveCapacity(64)
        var seen = Set<String>()
        seen.reserveCapacity(128)

        func consider(_ display: String, _ norm: String, _ logFreq: Float, _ startPenalty: Float, _ endPenalty: Float) {
            guard seen.insert(norm).inserted else { return }
            let tplLen = GlideGeometry.buildWordTemplate(
                word: norm, keyMap: keyMap,
                tmpRawX: &tmpRawX, tmpRawY: &tmpRawY,
                outLocX: &tplLocX, outLocY: &tplLocY,
                outShapeX: &tplShapeX, outShapeY: &tplShapeY)
            guard tplLen >= 0, !(tplLen <= 0 && path.totalLengthKeys > 0.5) else { return }
            let geomCost = GlideGeometry.templateCost(
                path: path, tplLocX: tplLocX, tplLocY: tplLocY,
                tplShapeX: tplShapeX, tplShapeY: tplShapeY, tplLengthKeys: tplLen)
            let totalGeom = geomCost + (startPenalty + endPenalty) * 0.45
            guard totalGeom <= Self.maxAcceptedCost else { return }
            let bigramBonus: Float = bigramBoosts.contains(norm) ? 0.45 : 0
            let score = -totalGeom + logFreq * Self.freqWeight + bigramBonus
            scored.append(GlideCandidate(text: display, score: score, syllableCount: 1))
        }

        if !learnedWords.isEmpty {
            let startMap = Dictionary(startKeys, uniquingKeysWith: { min($0, $1) })
            let endMap = Dictionary(endKeys, uniquingKeysWith: { min($0, $1) })
            for (offset, lw) in learnedWords.enumerated() {
                if offset & 0xFF == 0, isCancelled() { return [] }
                let norm = lw.display.lowercased()
                guard norm.count >= 2, norm.allSatisfy({ $0 >= "a" && $0 <= "z" && $0.isASCII }),
                    let first = norm.first, let last = norm.last,
                    let sp = startMap[first], let ep = endMap[last]
                else { continue }
                let userLogFreq = min(Float(log(Double(lw.count + 1))) * 0.65 + 2.2, 5.5)
                consider(lw.display, norm, userLogFreq, sp, ep)
            }
        }

        for (sChar, sDist) in startKeys {
            let sIdx = GlideGeometry.keyIndex(sChar)
            guard sIdx >= 0 && sIdx < 26 else { continue }
            for (eChar, eDist) in endKeys {
                let eIdx = GlideGeometry.keyIndex(eChar)
                guard eIdx >= 0 && eIdx < 26 else { continue }
                if isCancelled() { return [] }
                for entry in buckets[sIdx * 26 + eIdx] {
                    consider(entry.word, entry.normalized, entry.logFreq, sDist, eDist)
                }
            }
        }

        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    private static func bucketIndex(_ norm: String) -> Int {
        guard norm.count >= 2, let first = norm.first, let last = norm.last else { return -1 }
        let s = GlideGeometry.keyIndex(first)
        let e = GlideGeometry.keyIndex(last)
        guard s >= 0 && s < 26 && e >= 0 && e < 26 else { return -1 }
        return s * 26 + e
    }

    public static func loadBundledLexicon() -> [Entry] {
        guard let url = Bundle.module.url(forResource: "glide_en_lexicon", withExtension: "txt"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        var out: [Entry] = []
        out.reserveCapacity(12_000)
        text.enumerateLines { line, _ in
            guard let tab = line.firstIndex(of: "\t") else { return }
            let word = String(line[..<tab])
            guard let weight = Int(line[line.index(after: tab)...]) else { return }
            let norm = word.lowercased()
            guard norm.count >= 2, norm.allSatisfy({ $0 >= "a" && $0 <= "z" && $0.isASCII }) else { return }
            let logFreq = Float(log(Double(max(weight, 1))) / 2.6)
            out.append(Entry(word: word, normalized: norm, logFreq: logFreq))
        }
        return out
    }
}

/// Songyan Pinyin glide decoder supporting Full Pinyin (`songyan_pinyin`) and all three
/// Songyan double-pinyin schemes (`songyan_flypy`, `songyan_double_pinyin`, `songyan_mspy`).
public final class PinyinGlideDecoder: Sendable {
    public struct Entry: Sendable {
        public let code: String
        public let logFreq: Float
        public let syllableCount: Int
        public init(code: String, logFreq: Float, syllableCount: Int = 1) {
            self.code = code
            self.logFreq = logFreq
            self.syllableCount = syllableCount
        }
    }

    private struct RawLexiconEntry: Sendable {
        let syllables: [String]
        let weight: Int
    }

    private struct BeamState {
        let code: String
        let pathIdx: Int
        let syllables: Int
        let cost: Float
    }

    private static let freqWeight: Float = 0.25
    private static let oovPenalty: Float = 0.25
    private static let beamWidth = 36
    private static let maxSyllables = 4
    private static let maxStepPerLetter = 7
    private static let maxLetterDist: Float = 1.40
    private static let letterStepCost: Float = 0.08
    private static let syllablePenalty: Float = 0.16
    private static let rescoreLimit = 32
    private static let maxPinyinCost: Float = 2.95

    public let profile: SongyanGlideProfile
    private let buckets: [[Entry]]
    private let syllablesByFirst: [[String]]

    public init(profile: SongyanGlideProfile = .quanpin, entries: [Entry]? = nil) {
        self.profile = profile
        let loaded = entries ?? Self.encodeBundledLexicon(profile: profile)
        var b = [[Entry]](repeating: [], count: GlideGeometry.keyCount * GlideGeometry.keyCount)
        for entry in loaded {
            let idx = Self.bucketIndex(entry.code)
            if idx >= 0 { b[idx].append(entry) }
        }
        self.buckets = b
        self.syllablesByFirst = Self.buildSyllablesByFirst(profile: profile)
    }

    public func decode(
        points: [GlidePoint],
        keyCenters: [GlideKeyCenter],
        limit: Int = 4,
        isCancelled: () -> Bool = { false }
    ) -> [GlideCandidate] {
        guard points.count >= 2, !keyCenters.isEmpty, limit > 0 else { return [] }
        let keyMap = GlideGeometry.KeyMap(keyCenters)
        let (effectivePoints, trimmed) = GlideGeometry.trimTrailingOvershoot(points: points, keyMap: keyMap)
        guard let path = GlideGeometry.resample(points: effectivePoints, keyMap: keyMap) else { return [] }

        let startKeys = keyMap.nearbyKeys(
            x: path.rawStartX, y: path.rawStartY, maxDistKeys: GlideGeometry.endKeyRadius, limit: 5)
        let endRadius = trimmed ? GlideGeometry.overshootEndKeyRadius : GlideGeometry.endKeyRadius
        let endKeys = keyMap.nearbyKeys(
            x: path.rawEndX, y: path.rawEndY, maxDistKeys: endRadius, limit: 5)
        guard !startKeys.isEmpty, !endKeys.isEmpty else { return [] }

        var tmpRawX = [Float](repeating: 0, count: 32)
        var tmpRawY = [Float](repeating: 0, count: 32)
        var tplLocX = [Float](repeating: 0, count: GlideGeometry.sampleCount)
        var tplLocY = [Float](repeating: 0, count: GlideGeometry.sampleCount)
        var tplShapeX = [Float](repeating: 0, count: GlideGeometry.sampleCount)
        var tplShapeY = [Float](repeating: 0, count: GlideGeometry.sampleCount)

        var scored: [GlideCandidate] = []
        scored.reserveCapacity(64)
        var seen = Set<String>()
        seen.reserveCapacity(128)

        for (sChar, sDist) in startKeys {
            let sIdx = GlideGeometry.keyIndex(sChar)
            guard sIdx >= 0 && sIdx < GlideGeometry.keyCount else { continue }
            for (eChar, eDist) in endKeys {
                let eIdx = GlideGeometry.keyIndex(eChar)
                guard eIdx >= 0 && eIdx < GlideGeometry.keyCount else { continue }
                if isCancelled() { return [] }
                for entry in buckets[sIdx * GlideGeometry.keyCount + eIdx] {
                    guard seen.insert(entry.code).inserted else { continue }
                    let tplLen = GlideGeometry.buildWordTemplate(
                        word: entry.code, keyMap: keyMap,
                        tmpRawX: &tmpRawX, tmpRawY: &tmpRawY,
                        outLocX: &tplLocX, outLocY: &tplLocY,
                        outShapeX: &tplShapeX, outShapeY: &tplShapeY)
                    guard tplLen > 0 else { continue }
                    let geomCost = GlideGeometry.templateCost(
                        path: path, tplLocX: tplLocX, tplLocY: tplLocY,
                        tplShapeX: tplShapeX, tplShapeY: tplShapeY, tplLengthKeys: tplLen)
                    let totalGeom = geomCost + (sDist + eDist) * 0.28
                    guard totalGeom <= Self.maxPinyinCost else { continue }
                    let score = -totalGeom + entry.logFreq * Self.freqWeight
                    scored.append(
                        GlideCandidate(text: entry.code, score: score, syllableCount: entry.syllableCount))
                }
            }
        }

        let bestLexiconScore = scored.map(\.score).max() ?? -.infinity
        if scored.count < limit || bestLexiconScore < -0.55 {
            let completed = decodeBeamFallback(
                path: path, keyMap: keyMap, startKeys: startKeys, endKeys: endKeys,
                isCancelled: isCancelled,
                seen: &seen, out: &scored,
                tmpRawX: &tmpRawX, tmpRawY: &tmpRawY,
                tplLocX: &tplLocX, tplLocY: &tplLocY,
                tplShapeX: &tplShapeX, tplShapeY: &tplShapeY)
            if !completed { return [] }
        }

        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    /// Adds out-of-lexicon syllable sequences to `out`; false when cancelled.
    private func decodeBeamFallback(
        path: GlideGeometry.ResampledPath,
        keyMap: GlideGeometry.KeyMap,
        startKeys: [(Character, Float)],
        endKeys: [(Character, Float)],
        isCancelled: () -> Bool,
        seen: inout Set<String>,
        out: inout [GlideCandidate],
        tmpRawX: inout [Float],
        tmpRawY: inout [Float],
        tplLocX: inout [Float],
        tplLocY: inout [Float],
        tplShapeX: inout [Float],
        tplShapeY: inout [Float]
    ) -> Bool {
        let endKeyDist = Dictionary(endKeys, uniquingKeysWith: { min($0, $1) })
        let m = GlideGeometry.sampleCount
        let keyCount = GlideGeometry.keyCount
        var distTable = [[Float]](repeating: [Float](repeating: 10, count: m), count: keyCount)
        for c in 0..<keyCount {
            if let k = keyMap[index: c] {
                let kx = k.x / keyMap.keyWidth
                let ky = k.y / keyMap.keyHeight
                for i in 0..<m {
                    distTable[c][i] = hypot(path.locX[i] - kx, path.locY[i] - ky)
                }
            }
        }

        var beam: [BeamState] = []
        beam.reserveCapacity(Self.beamWidth * 2)
        var finished: [String: (Float, Int)] = [:]

        for (sChar, sDist) in startKeys {
            let sIdx = GlideGeometry.keyIndex(sChar)
            guard sIdx >= 0 && sIdx < keyCount else { continue }
            for syl in syllablesByFirst[sIdx] {
                guard let (nextIdx, sylCost) = alignSyllable(syl, startIdx: 0, distTable: distTable, m: m) else {
                    continue
                }
                let stepCost = sDist * 0.7 + sylCost
                beam.append(BeamState(code: syl, pathIdx: nextIdx, syllables: 1, cost: stepCost))
                if nextIdx >= m - 4, let lastCh = syl.last, let eDist = endKeyDist[lastCh] {
                    let total = stepCost + eDist * 0.7
                    if let prev = finished[syl] {
                        if total < prev.0 { finished[syl] = (total, 1) }
                    } else {
                        finished[syl] = (total, 1)
                    }
                }
            }
        }
        beam.sort { $0.cost < $1.cost }
        if beam.count > Self.beamWidth { beam.removeSubrange(Self.beamWidth...) }

        for step in 2...Self.maxSyllables {
            guard !beam.isEmpty else { break }
            var bestPerKey: [String: BeamState] = [:]
            for st in beam where st.pathIdx < m - 1 {
                if isCancelled() { return false }
                let searchEnd = min(m - 1, st.pathIdx + 5)
                for c in 0..<keyCount {
                    var bestStartDist: Float = 10
                    var bestStartIdx = st.pathIdx
                    let row = distTable[c]
                    for i in st.pathIdx...searchEnd {
                        if row[i] < bestStartDist {
                            bestStartDist = row[i]
                            bestStartIdx = i
                        }
                    }
                    guard bestStartDist <= 1.35 else { continue }
                    for syl in syllablesByFirst[c] {
                        guard
                            let (nextIdx, sylCost) = alignSyllable(
                                syl,
                                startIdx: bestStartIdx,
                                distTable: distTable,
                                m: m
                            )
                        else {
                            continue
                        }
                        let newCost = st.cost + sylCost + Self.syllablePenalty
                        let combined = st.code + syl
                        if nextIdx >= m - 4, let lastCh = syl.last, let eDist = endKeyDist[lastCh] {
                            let total = newCost + eDist * 0.7
                            if let prev = finished[combined] {
                                if total < prev.0 { finished[combined] = (total, step) }
                            } else {
                                finished[combined] = (total, step)
                            }
                        }
                        if step < Self.maxSyllables && nextIdx < m - 1 {
                            let dedupKey = "\(combined)#\(nextIdx)"
                            if let existing = bestPerKey[dedupKey] {
                                if newCost < existing.cost {
                                    bestPerKey[dedupKey] = BeamState(
                                        code: combined, pathIdx: nextIdx, syllables: step, cost: newCost)
                                }
                            } else {
                                bestPerKey[dedupKey] = BeamState(
                                    code: combined, pathIdx: nextIdx, syllables: step, cost: newCost)
                            }
                        }
                    }
                }
            }
            beam = bestPerKey.values.sorted { $0.cost < $1.cost }
            if beam.count > Self.beamWidth { beam.removeSubrange(Self.beamWidth...) }
        }

        let topFinished = finished.sorted { $0.value.0 < $1.value.0 }.prefix(Self.rescoreLimit)
        for (code, meta) in topFinished {
            guard seen.insert(code).inserted else { continue }
            let tplLen = GlideGeometry.buildWordTemplate(
                word: code, keyMap: keyMap,
                tmpRawX: &tmpRawX, tmpRawY: &tmpRawY,
                outLocX: &tplLocX, outLocY: &tplLocY,
                outShapeX: &tplShapeX, outShapeY: &tplShapeY)
            guard tplLen > 0, let first = code.first, let last = code.last else { continue }
            let geomCost = GlideGeometry.templateCost(
                path: path, tplLocX: tplLocX, tplLocY: tplLocY,
                tplShapeX: tplShapeX, tplShapeY: tplShapeY, tplLengthKeys: tplLen)
            let sDist = keyMap.keyDistance(x: path.rawStartX, y: path.rawStartY, ch: first)
            let eDist = keyMap.keyDistance(x: path.rawEndX, y: path.rawEndY, ch: last)
            let totalGeom = geomCost + (sDist + eDist) * 0.28
            if totalGeom <= Self.maxPinyinCost {
                out.append(GlideCandidate(text: code, score: -totalGeom - Self.oovPenalty, syllableCount: meta.1))
            }
        }
        return true
    }

    private func alignSyllable(
        _ syl: String, startIdx: Int, distTable: [[Float]], m: Int
    ) -> (Int, Float)? {
        var cur = startIdx
        var sumDist: Float = 0
        for byte in syl.utf8 {
            let kIdx = GlideGeometry.keyIndex(utf8: byte)
            guard kIdx >= 0 && kIdx < GlideGeometry.keyCount else { return nil }
            let row = distTable[kIdx]
            let windowEnd = min(m - 1, cur + Self.maxStepPerLetter)
            var bestD: Float = 10
            var bestI = cur
            for p in cur...windowEnd {
                let d = row[p]
                if d < bestD {
                    bestD = d
                    bestI = p
                }
            }
            guard bestD <= Self.maxLetterDist else { return nil }
            sumDist += bestD + Self.letterStepCost
            cur = bestI
        }
        return (cur, sumDist)
    }

    private static func loadRawBundledLexicon() -> [RawLexiconEntry] {
        guard let url = Bundle.module.url(forResource: "glide_pinyin_lexicon", withExtension: "txt"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        var out: [RawLexiconEntry] = []
        out.reserveCapacity(20_000)
        text.enumerateLines { line, _ in
            guard let tab = line.firstIndex(of: "\t") else { return }
            let rawPy = line[..<tab].trimmingCharacters(in: .whitespaces)
            guard let weight = Int(line[line.index(after: tab)...]) else { return }
            let syllables = rawPy.split(separator: " ").map(String.init)
            guard !syllables.isEmpty else { return }
            out.append(RawLexiconEntry(syllables: syllables, weight: weight))
        }
        return out
    }

    public static func encodeBundledLexicon(profile: SongyanGlideProfile) -> [Entry] {
        var aggregated: [String: (Int64, Int)] = [:]
        var order: [String] = []
        aggregated.reserveCapacity(20_000)
        order.reserveCapacity(20_000)
        for raw in loadRawBundledLexicon() {
            for spelling in spellings(of: raw.syllables, profile: profile) {
                guard let code = SongyanShuangpin.encodeSyllables(spelling, profile: profile),
                    hasDistinctKeys(code)
                else { continue }
                if let existing = aggregated[code] {
                    aggregated[code] = (existing.0 + Int64(raw.weight), existing.1)
                } else {
                    aggregated[code] = (Int64(raw.weight), raw.syllables.count)
                    order.append(code)
                }
            }
        }
        return order.map { code in
            let meta = aggregated[code]!
            let logFreq = Float(log(Double(max(meta.0, 1))) / 2.8)
            return Entry(code: code, logFreq: logFreq, syllableCount: meta.1)
        }
    }

    /// Full Pinyin spells 略 and 虐 both `lve`/`nve` and `lue`/`nue` (the scheme's algebra derives
    /// `^([nl])ve$` to `$1ue`), and a finger travelling l, u, e must reach the same words.
    private static let quanpinAlternateSpellings = ["lve": "lue", "nve": "nue"]

    /// `syllables` as written, plus one copy per alternate Full Pinyin spelling they contain.
    private static func spellings(of syllables: [String], profile: SongyanGlideProfile) -> [[String]] {
        guard profile == .quanpin, syllables.contains(where: { quanpinAlternateSpellings[$0] != nil }) else {
            return [syllables]
        }
        return [syllables, syllables.map { quanpinAlternateSpellings[$0] ?? $0 }]
    }

    private static func hasDistinctKeys(_ code: String) -> Bool {
        guard code.count >= 2, let first = code.first else { return false }
        return code.contains { $0 != first }
    }

    private static func bucketIndex(_ code: String) -> Int {
        guard code.count >= 2, let first = code.first, let last = code.last else { return -1 }
        let s = GlideGeometry.keyIndex(first)
        let e = GlideGeometry.keyIndex(last)
        guard s >= 0 && s < GlideGeometry.keyCount && e >= 0 && e < GlideGeometry.keyCount else { return -1 }
        return s * GlideGeometry.keyCount + e
    }

    private static func buildSyllablesByFirst(profile: SongyanGlideProfile) -> [[String]] {
        var sets = [Set<String>](repeating: [], count: GlideGeometry.keyCount)
        var groups = [[String]](repeating: [], count: GlideGeometry.keyCount)
        for syl in validSyllables {
            for spelling in spellings(of: [syl], profile: profile) {
                guard let encoded = SongyanShuangpin.encodeSyllable(spelling[0], profile: profile),
                    let first = encoded.first
                else { continue }
                let idx = GlideGeometry.keyIndex(first)
                if idx >= 0 && idx < GlideGeometry.keyCount, sets[idx].insert(encoded).inserted {
                    groups[idx].append(encoded)
                }
            }
        }
        return groups
    }

    public static let validSyllables: [String] = [
        "a", "ai", "an", "ang", "ao", "ba", "bai", "ban", "bang", "bao", "bei", "ben",
        "beng", "bi", "bian", "biao", "bie", "bin", "bing", "bo", "bu", "ca", "cai", "can",
        "cang", "cao", "ce", "cen", "ceng", "cha", "chai", "chan", "chang", "chao", "che", "chen",
        "cheng", "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang", "chui", "chun", "chuo",
        "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo", "da", "dai", "dan", "dang",
        "dao", "de", "dei", "den", "deng", "di", "dia", "dian", "diao", "die", "ding", "diu",
        "dong", "dou", "du", "duan", "dui", "dun", "duo", "e", "ei", "en", "eng", "er",
        "fa", "fan", "fang", "fei", "fen", "feng", "fo", "fou", "fu", "ga", "gai", "gan",
        "gang", "gao", "ge", "gei", "gen", "geng", "gong", "gou", "gu", "gua", "guai", "guan",
        "guang", "gui", "gun", "guo", "ha", "hai", "han", "hang", "hao", "he", "hei", "hen",
        "heng", "hong", "hou", "hu", "hua", "huai", "huan", "huang", "hui", "hun", "huo", "ji",
        "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong", "jiu", "ju", "juan", "jue",
        "jun", "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken", "keng", "kong", "kou",
        "ku", "kua", "kuai", "kuan", "kuang", "kui", "kun", "kuo", "la", "lai", "lan", "lang",
        "lao", "le", "lei", "leng", "li", "lia", "lian", "liang", "liao", "lie", "lin", "ling",
        "liu", "lo", "long", "lou", "lu", "luan", "lun", "luo", "lv", "lve", "ma", "mai",
        "man", "mang", "mao", "me", "mei", "men", "meng", "mi", "mian", "miao", "mie", "min",
        "ming", "miu", "mo", "mou", "mu", "na", "nai", "nan", "nang", "nao", "ne", "nei",
        "nen", "neng", "ni", "nian", "niang", "niao", "nie", "nin", "ning", "niu", "nong", "nou",
        "nu", "nuan", "nuo", "nv", "nve", "o", "ou", "pa", "pai", "pan", "pang", "pao",
        "pei", "pen", "peng", "pi", "pian", "piao", "pie", "pin", "ping", "po", "pou", "pu",
        "qi", "qia", "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong", "qiu", "qu", "quan",
        "que", "qun", "ran", "rang", "rao", "re", "ren", "reng", "ri", "rong", "rou", "ru",
        "rua", "ruan", "rui", "run", "ruo", "sa", "sai", "san", "sang", "sao", "se", "sen",
        "seng", "sha", "shai", "shan", "shang", "shao", "she", "shei", "shen", "sheng", "shi", "shou",
        "shu", "shua", "shuai", "shuan", "shuang", "shui", "shun", "shuo", "si", "song", "sou", "su",
        "suan", "sui", "sun", "suo", "ta", "tai", "tan", "tang", "tao", "te", "teng", "ti",
        "tian", "tiao", "tie", "ting", "tong", "tou", "tu", "tuan", "tui", "tun", "tuo", "wa",
        "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu", "xi", "xia", "xian", "xiang",
        "xiao", "xie", "xin", "xing", "xiong", "xiu", "xu", "xuan", "xue", "xun", "ya", "yan",
        "yang", "yao", "ye", "yi", "yin", "ying", "yo", "yong", "you", "yu", "yuan", "yue",
        "yun", "za", "zai", "zan", "zang", "zao", "ze", "zei", "zen", "zeng", "zha", "zhai",
        "zhan", "zhang", "zhao", "zhe", "zhei", "zhen", "zheng", "zhi", "zhong", "zhou", "zhu", "zhua",
        "zhuai", "zhuan", "zhuang", "zhui", "zhun", "zhuo", "zi", "zong", "zou", "zu", "zuan", "zui",
        "zun", "zuo",
    ]
}
