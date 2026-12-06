import Foundation
import Testing
@testable import QuadFinder

@MainActor
struct PaneSearchSortTests {
    private func row(_ path: String, size: Int64? = nil, date: Double? = nil, type: String? = nil) -> PaneFileSearchResult {
        let url = URL(fileURLWithPath: "/root/" + path)
        return .init(url: url, parent: url.deletingLastPathComponent(), relativePath: path, fileIdentity: nil,
                     parentIdentity: nil, isArchive: false, fileSize: size,
                     modificationDate: date.map { Date(timeIntervalSince1970: $0) }, typeDescription: type)
    }

    private func order(_ sort: PaneSearchSort, _ rows: [PaneFileSearchResult]) -> [Int] {
        sort.sorted(Array(rows.indices), in: rows)
    }

    @Test func tiesKeepArrivalOrderInBothDirections() {
        let rows = [row("a/x", size: 1), row("b/x", size: 1), row("c/x", size: 1)]
        for ascending in [true, false] {
            #expect(order(.init(column: .name, ascending: ascending), rows) == [0, 1, 2])
            #expect(order(.init(column: .size, ascending: ascending), rows) == [0, 1, 2])
        }
    }

    @Test func missingValuesAreLastRegardlessOfDirection() {
        let rows = [row("a", size: nil, date: nil, type: nil), row("b", size: 5, date: 2, type: "Zed"),
                    row("c", size: 1, date: 1, type: "Alpha"), row("d")]
        for column in [PaneSearchColumn.size, .modificationDate, .kind] {
            #expect(order(.init(column: column, ascending: true), rows) == [2, 1, 0, 3])
            #expect(order(.init(column: column, ascending: false), rows) == [1, 2, 0, 3])
        }
    }

    @Test func locationUsesTheParentPathAndNaturalOrder() {
        let long = (1...40).map { "folder\($0)" }.joined(separator: "/")
        let rows = [row("\(long)/f.txt"), row("f.txt"), row("d10/f.txt"), row("d2/f.txt")]
        #expect(rows[0].locationPath == long)
        #expect(rows[1].location == L10n.tr("（起点）"))
        #expect(order(.init(column: .location, ascending: true), rows) == [1, 3, 2, 0])
    }

    @Test func mergeEqualsFullSortAndKeepsSelectionID() {
        var rows: [PaneFileSearchResult] = []
        var seed: UInt64 = 7
        func next() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) % 20 }
        for i in 0..<200 { rows.append(row("d\(next())/n\(next())-\(i)", size: next() == 0 ? nil : Int64(next()))) }
        for column in [PaneSearchColumn.name, .location, .size] {
            for ascending in [true, false] {
                let sort = PaneSearchSort(column: column, ascending: ascending)
                var shown = Array(0..<50)
                shown = sort.sorted(shown, in: Array(rows[0..<50]))
                let selected = rows[shown[10]].id
                var count = 50
                while count < rows.count {
                    let batch = Array(count..<min(count + 24, rows.count))
                    shown = sort.merged(shown, with: batch, in: Array(rows[0..<batch.last! + 1]))
                    count = batch.last! + 1
                    #expect(shown.map { rows[$0].id }.contains(selected))
                }
                #expect(shown == order(sort, rows))
            }
        }
    }
}
