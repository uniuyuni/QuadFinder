import Foundation

enum PaneSearchColumn: String, Hashable, Sendable { case name, location, kind, size, modificationDate }

extension PaneFileSearchResult {
    var location: String { locationPath.isEmpty ? L10n.tr("（起点）") : locationPath }
}

struct PaneSearchSort: Equatable, Sendable {
    var column: PaneSearchColumn
    var ascending: Bool

    /// Missing values are last in both directions; ties keep arrival order.
    func areInIncreasingOrder(_ lhs: PaneFileSearchResult, _ rhs: PaneFileSearchResult,
                              _ lhsIndex: Int, _ rhsIndex: Int) -> Bool {
        let decided: Bool?
        switch column {
        case .name: decided = order(PaneSearchSortKey.compare(lhs.name, lhs.nameKey, rhs.name, rhs.nameKey))
        case .location: decided = order(PaneSearchSortKey.compare(lhs.locationPath, lhs.locationKey, rhs.locationPath, rhs.locationKey))
        case .kind: decided = decide(lhs.typeDescription, rhs.typeDescription) { $0.localizedStandardCompare($1) }
        case .size: decided = decide(lhs.fileSize, rhs.fileSize) { $0 < $1 ? .orderedAscending : $0 > $1 ? .orderedDescending : .orderedSame }
        case .modificationDate: decided = decide(lhs.modificationDate, rhs.modificationDate) { $0.compare($1) }
        }
        return decided ?? (lhsIndex < rhsIndex)
    }

    private func decide<T>(_ lhs: T?, _ rhs: T?, _ compare: (T, T) -> ComparisonResult) -> Bool? {
        switch (lhs, rhs) {
        case (nil, nil): return nil
        case (nil, _): return false
        case (_, nil): return true
        case let (l?, r?): return order(compare(l, r))
        }
    }

    private func order(_ result: ComparisonResult) -> Bool? {
        switch result {
        case .orderedSame: nil
        case .orderedAscending: ascending
        case .orderedDescending: !ascending
        }
    }

    /// Sorts `indices` (positions in `rows`) by this descriptor.
    func sorted(_ indices: [Int], in rows: [PaneFileSearchResult]) -> [Int] {
        // Packing every key pays off only for large sorts, not a 24-row batch.
        switch column {
        case .name where indices.count >= 1_000:
            PaneSearchSortKey.sorted(indices, texts: rows.map(\.name), keys: rows.map(\.nameKey), ascending: ascending)
        case .location where indices.count >= 1_000:
            PaneSearchSortKey.sorted(indices, texts: rows.map(\.locationPath), keys: rows.map(\.locationKey), ascending: ascending)
        default:
            indices.sorted { areInIncreasingOrder(rows[$0], rows[$1], $0, $1) }
        }
    }

    /// Merges `batch` into `order`, which must already be sorted by this descriptor.
    /// Each new row is placed by binary search, so a batch costs O(b log n) comparisons.
    func merged(_ order: [Int], with batch: [Int], in rows: [PaneFileSearchResult]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(order.count + batch.count)
        var copied = 0
        for index in sorted(batch, in: rows) {
            var low = copied, high = order.count
            while low < high {
                let middle = (low + high) / 2
                if areInIncreasingOrder(rows[order[middle]], rows[index], order[middle], index) { low = middle + 1 } else { high = middle }
            }
            result.append(contentsOf: order[copied..<low])
            result.append(index)
            copied = low
        }
        result.append(contentsOf: order[copied...])
        return result
    }
}
