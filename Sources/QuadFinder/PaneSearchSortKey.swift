import Darwin
import Foundation
import os

/// Byte key whose order matches the primary level of `localizedStandardCompare`.
/// Built once per row so sorting compares bytes; anything the key cannot decide
/// falls back to `localizedStandardCompare`, so the order is Finder's (see below for width variants).
///
/// Two builders, chosen once and only if they agree with `localizedStandardCompare`
/// on fixed and random samples:
/// - ICU primary-strength sort keys (numeric on) from the system's libicucore,
///   for the whole string. Not public SDK API, so it is loaded with `dlopen`.
///   Names are keyed, and compared when the key cannot decide, in their
///   `comparable` form: composed (NFC), with full-width ASCII and half-width
///   katakana (`widthFolds`) as their ordinary forms. Only names equal in that
///   form are ordered by the system as they are. The system order of names with
///   width variants is not consistent: it has cycles ("カﾝ" < "ガハー" < "カヒ"
///   < "カﾝ"), so no order agrees with it everywhere. For composed names without
///   width variants the order is exactly `localizedStandardCompare`'s.
///   Names with other compatibility characters (Ⅱ, ①, ㈱: anything NFKC changes)
///   get no key: the system does not order them by ICU, not even the text before
///   the character. Names with other non-ASCII digits or numbers of 19+ digits keep
///   only the key of the text before the number (found by the agreement tests).
/// - Otherwise an ASCII-only key for the leading run of printable ASCII: one
///   rank byte per punctuation or letter (letters case-folded), and a digit run
///   as `digitMark, count, significant digits`. `complete` is false when a
///   character outside the table ends the key early; a digit run cut by such a
///   character is dropped, because full-width digits may continue the number.
struct PaneSearchSortKey: Sendable {
    let bytes: [UInt8]
    let complete: Bool
    /// The text in the form it is ordered by (`comparable`), when that differs from it.
    /// Undecided pairs compare these, so the order stays consistent.
    let comparable: String?

    init(_ text: String) {
        switch Self.builder {
        case .icu(let collator, let folds):
            let comparable = Self.comparable(text, folds: folds)
            let key = Self.icuKey(comparable ?? text, collator)
            self = Self(bytes: key.bytes, complete: key.complete, comparable: comparable)
        case .ascii(let table): self = Self.make(text, table: table)
        case nil: self = Self(bytes: [], complete: false)
        }
    }

    private init(bytes: [UInt8], complete: Bool, comparable: String? = nil) {
        self.bytes = bytes
        self.complete = complete
        self.comparable = comparable
    }

    /// `nil` when only `localizedStandardCompare` can decide (equal primary
    /// weights, or a key that ended early before the difference).
    static func compare(_ lhs: Self, _ rhs: Self) -> ComparisonResult? {
        lhs.bytes.withUnsafeBufferPointer { l in
            rhs.bytes.withUnsafeBufferPointer { r in compare(l, lhs.complete, r, rhs.complete) }
        }
    }

    static func compare(_ lhs: UnsafeBufferPointer<UInt8>, _ lhsComplete: Bool,
                        _ rhs: UnsafeBufferPointer<UInt8>, _ rhsComplete: Bool) -> ComparisonResult? {
        let count = min(lhs.count, rhs.count)
        let result = count == 0 ? 0 : memcmp(lhs.baseAddress, rhs.baseAddress, count)
        if result != 0 { return result < 0 ? .orderedAscending : .orderedDescending }
        if lhs.count < rhs.count { return lhsComplete ? .orderedAscending : nil }
        if lhs.count > rhs.count { return rhsComplete ? .orderedDescending : nil }
        return nil
    }

    /// Sorts positions of `texts` in `localizedStandardCompare` order, except for the
    /// width variants described above (ties by position). The keys are packed into one buffer first, so comparisons touch
    /// no reference counts; only undecided pairs call the system compare.
    static func sorted(_ indices: [Int], texts: [String], keys: [Self], ascending: Bool) -> [Int] {
        var bytes: [UInt8] = []
        var starts = [Int](repeating: 0, count: keys.count + 1)
        bytes.reserveCapacity(keys.reduce(0) { $0 + $1.bytes.count })
        for (index, key) in keys.enumerated() {
            bytes += key.bytes
            starts[index + 1] = bytes.count
        }
        let complete = keys.map(\.complete)
        return bytes.withUnsafeBufferPointer { all in
            indices.sorted { a, b in
                let l = UnsafeBufferPointer(rebasing: all[starts[a]..<starts[a + 1]])
                let r = UnsafeBufferPointer(rebasing: all[starts[b]..<starts[b + 1]])
                // Equal keys are common for the location of rows in one folder; byte-identical
                // text needs no system compare. (`==` is not used: it equates NFC and NFD.)
                let result = compare(l, complete[a], r, complete[b])
                    ?? (texts[a].utf8.elementsEqual(texts[b].utf8) ? .orderedSame : fallback(texts[a], keys[a], texts[b], keys[b]))
                switch result {
                case .orderedSame: return a < b
                case .orderedAscending: return ascending
                case .orderedDescending: return !ascending
                }
            }
        }
    }

    /// `localizedStandardCompare` of the `comparable` forms; of the names themselves
    /// only when those forms are the same.
    static func compare(_ lhs: String, _ lhsKey: Self, _ rhs: String, _ rhsKey: Self) -> ComparisonResult {
        compare(lhsKey, rhsKey) ?? fallback(lhs, lhsKey, rhs, rhsKey)
    }

    private static func fallback(_ lhs: String, _ lhsKey: Self, _ rhs: String, _ rhsKey: Self) -> ComparisonResult {
        guard lhsKey.comparable != nil || rhsKey.comparable != nil else { return lhs.localizedStandardCompare(rhs) }
        let result = (lhsKey.comparable ?? lhs).localizedStandardCompare(rhsKey.comparable ?? rhs)
        return result == .orderedSame ? lhs.localizedStandardCompare(rhs) : result
    }

    private static let digitMark: UInt8 = 100
    private static let maxDigits = 18

    static func make(_ text: String, table: [UInt8]) -> Self {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var runStart: Int?
        func endRun() {
            guard let start = runStart else { return }
            let significant = Array(bytes[start...].drop { $0 == UInt8(ascii: "0") })
            bytes.removeSubrange(start...)
            bytes += [digitMark, UInt8(significant.count)] + significant
            runStart = nil
        }
        for byte in text.utf8 {
            if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                if runStart == nil { runStart = bytes.count }
                // The system compares longer numbers differently (measured: wrong
                // magnitude from 20 digits on), so they end the key.
                guard bytes.count - runStart! < maxDigits else { break }
                bytes.append(byte)
                continue
            }
            let rank = byte < 128 ? table[Int(byte)] : 0
            guard rank != 0 else {
                if let start = runStart { bytes.removeSubrange(start...) }
                return Self(bytes: bytes, complete: false)
            }
            endRun()
            bytes.append(rank)
        }
        if let start = runStart, bytes.count - start >= maxDigits {
            bytes.removeSubrange(start...)
            return Self(bytes: bytes, complete: false)
        }
        endRun()
        return Self(bytes: bytes, complete: true)
    }

    enum Builder: Sendable { case icu(ICUCollator, folds: Bool), ascii([UInt8]) }

    /// `nil` (every comparison falls back) when neither builder agrees with the system.
    /// Width folding is used only if it also agrees on names whose system order is consistent.
    static let builder: Builder? = {
        if let collator = ICUCollator(locale: Locale.current.identifier),
           agrees({ icuKey($0, collator) }, samples: samples(japanese: true)) {
            return .icu(collator, folds: agrees({ icuKey(comparable($0, folds: true) ?? $0, collator) }, samples: widthSamples))
        }
        return asciiTable.map(Builder.ascii)
    }()

    /// Full-width ASCII (letters, digits, punctuation) and half-width katakana and punctuation,
    /// mapped to their ordinary forms. The system orders names with these characters
    /// inconsistently, so they are ordered as their ordinary forms instead.
    static let widthFolds: [UInt32: String] = {
        var folds: [UInt32: String] = [:]
        for range in [0xFF01...0xFF5E, 0xFF61...0xFF9F] as [ClosedRange<UInt32>] {
            for value in range { folds[value] = String(Unicode.Scalar(value)!).folding(options: .widthInsensitive, locale: nil) }
        }
        return folds
    }()

    /// Width variants whose system order agrees with the folded key. Mixing a primary difference
    /// after a voicing or width difference (for example "ｶﾅ" and "ガb") is left out: the system
    /// order of such names is not consistent (it has cycles), so no key can agree with it.
    private static let widthSamples = ["ﾃｽﾄ", "テスト", "ﾃｽﾄa", "テストb", "ｶﾞ", "ガ", "ｶﾅ", "カナ", "Ａ", "A", "Ａb", "Aa",
                                       "ａ", "B", "ｱｲ", "アウ", "file Ａ", "file B", "ﾊﾟ1", "パ2", "ｧ", "ｯﾄ", "ﾝ",
                                       "写真ﾃｽﾄ", "写真テスト2", "ｚ", "Ｚz", "x_ａ"]

    /// The form a name is ordered by, or `nil` when that is the name itself: composed (NFC),
    /// and with `widthFolds` applied when `folds`. The system orders decomposed names, such as
    /// "ハ" + U+309A from a file URL, unlike their composed form "パ", and unlike ICU.
    static func comparable(_ text: String, folds: Bool) -> String? {
        guard text.unicodeScalars.contains(where: { !$0.isASCII }) else { return nil }
        var folded = text
        if folds, text.unicodeScalars.contains(where: { widthFolds[$0.value] != nil }) {
            var scalars = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                if let ordinary = widthFolds[scalar.value] { scalars.append(contentsOf: ordinary.unicodeScalars) } else { scalars.append(scalar) }
            }
            folded = String(scalars)
        }
        let composed = folded.precomposedStringWithCanonicalMapping
        return composed.utf8.elementsEqual(text.utf8) ? nil : composed
    }

    /// A name with a non-ASCII digit or a number of 19+ digits keeps only the key of the
    /// text before that number, marked incomplete; one with a compatibility character gets none.
    private static func icuKey(_ text: String, _ collator: ICUCollator) -> Self {
        let scalars = text.unicodeScalars
        var run = 0
        var runStart = scalars.startIndex
        var cut: String.UnicodeScalarView.Index?
        for index in scalars.indices {
            let scalar = scalars[index]
            // The system does not order such names by ICU at all, not even the text before the character.
            if !scalar.isASCII, scalar.properties.changesWhenNFKCCaseFolded,
               String(scalar).precomposedStringWithCompatibilityMapping != String(scalar) {
                return Self(bytes: [], complete: false)
            }
            guard scalar.properties.numericType == .decimal else { run = 0; continue }
            if run == 0 { runStart = index }
            run += 1
            if !scalar.isASCII || run > maxDigits { cut = runStart; break }
        }
        guard let cut else {
            return collator.sortKey(text).map { Self(bytes: $0, complete: true) } ?? Self(bytes: [], complete: false)
        }
        // The key ends with a 0 terminator; without it the bytes are a prefix of any longer text's key.
        return Self(bytes: collator.sortKey(String(scalars[..<cut])).map { Array($0.dropLast()) } ?? [], complete: false)
    }

    /// Ranks from the current collation: punctuation 1..<digitMark, letters after it.
    /// `nil` when the locale breaks the assumptions, e.g. a language with ASCII
    /// contractions such as Danish "aa".
    static let asciiTable: [UInt8]? = {
        let punctuation = (32...126).map { String(UnicodeScalar(UInt8($0))) }
            .filter { $0.first!.isASCII && !$0.first!.isLetter && !$0.first!.isNumber }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let letters = (UInt8(ascii: "a")...UInt8(ascii: "z")).map { String(UnicodeScalar($0)) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var table = [UInt8](repeating: 0, count: 128)
        for (index, text) in punctuation.enumerated() { table[Int(text.utf8.first!)] = UInt8(1 + index) }
        for (index, text) in letters.enumerated() {
            table[Int(text.utf8.first!)] = digitMark + 1 + UInt8(index)
            table[Int(text.uppercased().utf8.first!)] = digitMark + 1 + UInt8(index)
        }
        return agrees({ make($0, table: table) }, samples: samples(japanese: false)) ? table : nil
    }()

    /// Fixed pairs for contractions, numbers and punctuation, and random short strings.
    private static func samples(japanese: Bool) -> [String] {
        var pieces = Array("aAbcdhijlnorstyzZ0019 -._~(&#$").map(String.init)
        var samples = ["aa", "ab", "ac", "ch", "ci", "cz", "h", "ll", "lm", "ij", "ik", "dz", "dzs", "ny", "oe", "th",
                       "a", "z", "A", "10", "9", "010", "a9", "a10", "a 1", "a-1", "a.1", "x.txt", "x-1.txt",
                       "file 10", "file-2",
                       String(repeating: "2", count: 18), String(repeating: "1", count: 19), String(repeating: "2", count: 20),
                       String(repeating: "1", count: 21)]
        if japanese {
            pieces += ["あ", "ぁ", "か", "が", "は", "ば", "ぱ", "ア", "ｱ", "ヴ", "ゔ", "ー", "〜", "・", "（", "【", "　",
                       "日本", "写真", "資料", "髙", "高", "①", "Ⅱ", "１", "Ａ", "é", "e\u{301}", "ß", "😀", "\u{200B}"]
            samples += ["か１２", "が7", "0１２", "01", "がっこう", "かっこう", "学校", "がくせい", "カタカナ", "かたかな"]
        }
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % limit
        }
        for _ in 0..<200 { samples.append((0...next(4)).map { _ in pieces[next(pieces.count)] }.joined()) }
        return samples
    }

    /// Every decision a key makes on the samples must match `localizedStandardCompare`.
    private static func agrees(_ key: (String) -> Self, samples: [String]) -> Bool {
        let keys = samples.map { ($0, key($0)) }
        for (lhs, lhsKey) in keys {
            for (rhs, rhsKey) in keys {
                if let fast = compare(lhsKey, rhsKey), fast != lhs.localizedStandardCompare(rhs) { return false }
            }
        }
        return true
    }
}

/// The system ICU collator (libicucore), loaded at run time: its C functions are
/// not part of the public SDK. `nil` when a symbol or the collator is missing.
/// Primary strength with numeric collation, i.e. the level that
/// `localizedStandardCompare` decides first; ties fall back to it.
final class ICUCollator: @unchecked Sendable {
    private typealias Open = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<Int32>) -> OpaquePointer?
    private typealias SetAttribute = @convention(c) (OpaquePointer?, Int32, Int32, UnsafeMutablePointer<Int32>) -> Void
    private typealias GetSortKey = @convention(c) (OpaquePointer?, UnsafePointer<UInt16>?, Int32,
                                                   UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    private let collator: OpaquePointer
    private let getSortKey: GetSortKey
    /// ICU documents collators as unsafe to share across threads; scans run per pane.
    private let lock = OSAllocatedUnfairLock()

    init?(locale: String) {
        guard let library = dlopen("/usr/lib/libicucore.A.dylib", RTLD_LAZY),
              let open = dlsym(library, "ucol_open"), let set = dlsym(library, "ucol_setAttribute"),
              let key = dlsym(library, "ucol_getSortKey") else { return nil }
        var status: Int32 = 0
        guard let collator = unsafeBitCast(open, to: Open.self)(locale, &status), status <= 0 else { return nil }
        let setAttribute = unsafeBitCast(set, to: SetAttribute.self)
        // UCOL_NUMERIC_COLLATION = 7, UCOL_STRENGTH = 5, UCOL_NORMALIZATION_MODE = 4; UCOL_ON = 17, UCOL_PRIMARY = 0.
        for (attribute, value) in [(Int32(7), Int32(17)), (5, 0), (4, 17)] {
            setAttribute(collator, attribute, value, &status)
        }
        guard status <= 0 else { return nil }
        self.collator = collator
        getSortKey = unsafeBitCast(key, to: GetSortKey.self)
    }

    func sortKey(_ text: String) -> [UInt8]? {
        let units = Array(text.utf16)
        var key = [UInt8](repeating: 0, count: units.count * 4 + 16)
        while true {
            let length = lock.withLockUnchecked {
                units.withUnsafeBufferPointer { source in
                    key.withUnsafeMutableBufferPointer {
                        getSortKey(collator, source.baseAddress, Int32(source.count), $0.baseAddress, Int32($0.count))
                    }
                }
            }
            guard length > 0 else { return nil }
            if Int(length) <= key.count { return Array(key.prefix(Int(length))) }
            key = [UInt8](repeating: 0, count: Int(length))
        }
    }
}
