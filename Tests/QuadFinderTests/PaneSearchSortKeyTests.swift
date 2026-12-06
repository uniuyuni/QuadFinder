import Foundation
import Testing
@testable import QuadFinder

struct PaneSearchSortKeyTests {
    /// Names mixing everything the key handles with what it must leave to `localizedStandardCompare`.
    static func corpus(_ count: Int = 700, width: Bool = false) -> [String] {
        let widthPieces = ["ｶﾅ", "ﾃｽﾄ", "ｶﾞ", "ﾊﾟ", "ｧ", "ｯ", "ﾝ", "ﾞ", "ﾟ", "ｰ", "ｱ", "ﾊ", "Ａ", "ａ", "Ｚ", "ｂ", "１", "０", "＿", "－", "～",
                           "カナ", "テスト", "てすと", "ガ", "カ", "パ", "ハ", "ァ", "ア", "ン", "カー", "カア", "ハー"]
        let pieces = (width ? widthPieces : []) + ["a", "A", "b", "Z", "z", "file", "File", "IMG_", "img-", "0", "00", "1", "01", "2", "9", "10", "007",
                      "123456789012345678901234567890", " ", "-", "_", ".", ".txt", "~", "(", "&", "#", "$", "'",
                      "é", "É", "e\u{301}", "ß", "日本", "にほん", "ニホン", "ｶﾅ", "１", "１２", "Ａ", "\u{200B}", "😀", "ー",
                      "写真", "しゃしん", "シャシン", "資料", "会議", "が", "か", "ぱ", "は", "ヴ", "ゔ", "ぁ", "あ", "〜", "・",
                      "（", "）", "【", "】", "　", "漢字", "髙", "高", "①", "Ⅱ", "㈱", "学校", "がっこう"].filter { width || PaneSearchSortKey.comparable($0, folds: true) == nil }
        var names = ["", "a", "A", "aa", "ab", "a b", "a-b", "a1", "a01", "a10", "a9", "x.txt", "x-1.txt", "file 10", "file-2",
                     "Ab", "ab", "1", "01", "a１２", "a3", "a12", "e\u{301}", "é", "日本1", "日本10"]
        var seed: UInt64 = 42
        func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % limit
        }
        for _ in 0..<count { names.append((0...next(5)).map { _ in pieces[next(pieces.count)] }.joined()) }
        return names
    }

    /// Finder's order on the composed name with full-width ASCII and half-width katakana taken as
    /// their ordinary forms; names equal in that form by the system order of the names themselves.
    /// For composed names without such characters this is exactly `localizedStandardCompare`.
    static func finderCompare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsFolded = PaneSearchSortKey.comparable(lhs, folds: true), rhsFolded = PaneSearchSortKey.comparable(rhs, folds: true)
        guard lhsFolded != nil || rhsFolded != nil else { return lhs.localizedStandardCompare(rhs) }
        let result = (lhsFolded ?? lhs).localizedStandardCompare(rhsFolded ?? rhs)
        return result == .orderedSame ? lhs.localizedStandardCompare(rhs) : result
    }

    /// The ICU builder (with width folding) is the one in use on this Mac; the ASCII builder is its fallback.
    @Test(arguments: [("icu", false), ("icu", true), ("ascii", false)])
    func everyComparisonMatchesFinderOrder(builder: String, width: Bool) throws {
        let key: (String) -> PaneSearchSortKey
        let expected: (String, String) -> ComparisonResult
        if builder == "icu" {
            guard case .icu(_, folds: true) = PaneSearchSortKey.builder else { Issue.record("ICU keys with width folding are not in use"); return }
            key = PaneSearchSortKey.init
            expected = Self.finderCompare
        } else {
            let table = try #require(PaneSearchSortKey.asciiTable)
            key = { PaneSearchSortKey.make($0, table: table) }
            expected = { $0.localizedStandardCompare($1) }
        }
        let names = Self.corpus(width ? 900 : 700, width: width)
        let keys = names.map(key)
        var decidedByKey = 0, differsFromSystem = 0
        for i in names.indices {
            for j in names.indices {
                if PaneSearchSortKey.compare(keys[i], keys[j]) != nil { decidedByKey += 1 }
                let result = PaneSearchSortKey.compare(names[i], keys[i], names[j], keys[j])
                #expect(result == expected(names[i], names[j]), "\(names[i]) vs \(names[j])")
                if result != names[i].localizedStandardCompare(names[j]) { differsFromSystem += 1 }
            }
        }
        // The corpus is dense with characters that get no key; the bytes must still decide many pairs.
        #expect(decidedByKey > names.count * names.count / (builder == "icu" ? 4 : 10))
        // Only pairs with width variants may leave the system order, and only rarely.
        #expect(width ? differsFromSystem < names.count * names.count / 200 : differsFromSystem == 0)
    }

    /// The order with width variants must be a real order (no cycles), or sorting would depend on the algorithm.
    @Test func finderOrderWithWidthVariantsHasNoCycles() {
        let names = Self.corpus(250, width: true)
        let table = names.map { lhs in names.map { Self.finderCompare(lhs, $0) } }
        var cycles = 0
        for a in names.indices {
            for b in names.indices where table[a][b] == .orderedAscending {
                for c in names.indices where table[b][c] == .orderedAscending && table[c][a] == .orderedAscending { cycles += 1 }
            }
        }
        #expect(cycles == 0)
    }

    /// File URLs give decomposed names ("ハ" + U+309A); they must sort like the composed ones.
    @Test func decomposedNamesSortLikeComposed() {
        let names = Self.corpus(400, width: true)
        let decomposed = names.map(\.decomposedStringWithCanonicalMapping)
        let keys = names.map(PaneSearchSortKey.init), decomposedKeys = decomposed.map(PaneSearchSortKey.init)
        for i in names.indices {
            for j in names.indices {
                let composed = PaneSearchSortKey.compare(names[i], keys[i], names[j], keys[j])
                let result = PaneSearchSortKey.compare(decomposed[i], decomposedKeys[i], decomposed[j], decomposedKeys[j])
                // Canonically equal names (Swift `==`) become the same text when decomposed.
                if names[i] != names[j] { #expect(result == composed, "\(names[i]) vs \(names[j])") }
            }
        }
    }

    /// Cycles in the system order itself, which is why width variants are folded.
    @Test func systemOrderOfWidthVariantsHasCycles() {
        #expect("カﾝ".localizedStandardCompare("ガハー") == .orderedAscending)
        #expect("ガハー".localizedStandardCompare("カヒ") == .orderedAscending)
        #expect("カヒ".localizedStandardCompare("カﾝ") == .orderedAscending)
        // Folded, "カﾝ" sorts after both, like "カン".
        let key = PaneSearchSortKey.init
        #expect(PaneSearchSortKey.compare("カﾝ", key("カﾝ"), "ガハー", key("ガハー")) == .orderedDescending)
        #expect(PaneSearchSortKey.compare("カﾝ", key("カﾝ"), "カヒ", key("カヒ")) == .orderedDescending)
    }

    @Test func numbersCompareByValueAndCutRunsStayUndecided() {
        let key = PaneSearchSortKey.init
        #expect(PaneSearchSortKey.compare(key("a9"), key("a10")) == .orderedAscending)
        #expect(PaneSearchSortKey.compare(key("a010"), key("a9")) == .orderedDescending)
        // Equal numbers with different zeros, and a run continued by other non-ASCII digits, need the full compare.
        #expect(PaneSearchSortKey.compare(key("01"), key("1")) == nil)
        #expect(PaneSearchSortKey.compare(key("a1\u{0662}"), key("a3")) == nil)
        #expect(!key("a1\u{0662}").complete)
        // Full-width digits are folded, so they continue the number.
        #expect(PaneSearchSortKey.compare(key("a1２"), key("a3")) == .orderedDescending)
        #expect(PaneSearchSortKey.compare(key("第１０回"), key("第9回")) == .orderedDescending)
    }

    /// Large enough for the packed-key path (1,000 rows or more); locations repeat like rows in one folder.
    @Test(arguments: [PaneSearchColumn.name, .location])
    func largeSortMatchesFinderOrder(column: PaneSearchColumn) {
        let names = Self.corpus(1_500, width: true)
        let rows = names.enumerated().map { index, name in
            let safe = name.replacingOccurrences(of: "/", with: ":")
            let folder = names[index % 37].replacingOccurrences(of: "/", with: ":")
            let relative = (folder.isEmpty ? "" : folder + "/") + (safe.isEmpty ? "x" : safe)
            let url = URL(fileURLWithPath: "/root/" + relative)
            return PaneFileSearchResult(url: url, parent: url.deletingLastPathComponent(), relativePath: relative,
                                        fileIdentity: nil, parentIdentity: nil, isArchive: false)
        }
        let text = column == .name ? rows.map(\.name) : rows.map(\.locationPath)
        func finderOrder(_ indices: [Int], ascending: Bool) -> [Int] {
            indices.sorted {
                switch Self.finderCompare(text[$0], text[$1]) {
                case .orderedSame: $0 < $1
                case .orderedAscending: ascending
                case .orderedDescending: !ascending
                }
            }
        }
        for ascending in [true, false] {
            let expected = rows.indices.sorted {
                switch Self.finderCompare(text[$0], text[$1]) {
                case .orderedSame: $0 < $1
                case .orderedAscending: ascending
                case .orderedDescending: !ascending
                }
            }
            let sort = PaneSearchSort(column: column, ascending: ascending)
            #expect(sort.sorted(Array(rows.indices), in: rows) == expected)
            // Small sorts compare rows directly; both paths must agree.
            #expect(sort.sorted(Array(0..<900), in: rows) == finderOrder(Array(0..<900), ascending: ascending))
        }
    }

    /// The folder view sorts with the same keys; every field, direction and folder grouping
    /// must give Finder's order (`finderCompare`) with ties left in place.
    @Test func folderViewSortMatchesFinderOrder() {
        var seed: UInt64 = 7
        func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % limit
        }
        var seen = Set<String>()
        let items = Self.corpus(1_200, width: true).compactMap { name -> FileItem? in
            let url = URL(fileURLWithPath: "/root").appendingPathComponent(name)
            // One folder holds each name once; values repeat so ties fall back to the name.
            guard !name.isEmpty, url.lastPathComponent == name, seen.insert(name).inserted else { return nil }
            let isDirectory = next(5) == 0
            return FileItem(url: url, isDirectory: isDirectory, size: next(4) == 0 ? nil : Int64(next(6)),
                            modificationDate: next(4) == 0 ? nil : Date(timeIntervalSince1970: Double(next(6))),
                            isUbiquitous: false, cloudDownloadStatus: ["", "current", "notDownloaded", nil][next(4)],
                            isPackage: isDirectory && next(3) == 0)
        }
        for field in FileSortField.allCases {
            for ascending in [true, false] {
                for foldersFirst in [false, true] {
                    let descriptor = FileSortDescriptor(field: field, ascending: ascending, foldersFirst: foldersFirst)
                    let expected = items.sorted { lhs, rhs in
                        if foldersFirst, (lhs.isDirectory && !lhs.isPackage) != (rhs.isDirectory && !rhs.isPackage) {
                            return lhs.isDirectory && !lhs.isPackage
                        }
                        let byName = Self.finderCompare(lhs.name, rhs.name)
                        func value<T: Comparable>(_ l: T, _ r: T) -> ComparisonResult {
                            l == r ? byName : (l < r ? .orderedAscending : .orderedDescending)
                        }
                        let order: ComparisonResult
                        switch field {
                        case .name: order = byName
                        case .size: order = value(lhs.size ?? -1, rhs.size ?? -1)
                        case .modificationDate: order = value(lhs.modificationDate ?? .distantPast, rhs.modificationDate ?? .distantPast)
                        case .cloud:
                            let status = (lhs.cloudDownloadStatus ?? "").localizedStandardCompare(rhs.cloudDownloadStatus ?? "")
                            order = status == .orderedSame ? byName : status
                        }
                        return ascending ? order == .orderedAscending : order == .orderedDescending
                    }
                    #expect(descriptor.sorted(items).map(\.name) == expected.map(\.name), "\(field) \(ascending) \(foldersFirst)")
                }
            }
        }
    }
}
