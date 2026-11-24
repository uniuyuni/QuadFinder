import AppKit
import Darwin
import SwiftUI
import Testing
@testable import QuadFinder

struct FinderTagColorsTests {
    @Test @MainActor func fileTagColorsReachTheLeftSideOfTheListAndRespectVisibility() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let tagged = root.appendingPathComponent("Tagged.txt")
        let untagged = root.appendingPathComponent("Untagged.txt")
        try Data().write(to: tagged)
        try Data().write(to: untagged)
        let tags = ["Custom project\n4", "レビュー\n6", "No color\n0", "Same blue\n4", "Archive\n7"]
        let data = try PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0)
        let result = tagged.withUnsafeFileSystemRepresentation { path in
            data.withUnsafeBytes {
                setxattr(path!, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, $0.count, 0, 0)
            }
        }
        try #require(result == 0)

        let items = try await FileSystemService(listingCache: DirectoryListingCache()).listDirectory(
            root, showsHiddenFiles: true, bypassCache: true
        )
        let row = try #require(items.firstIndex { $0.name == tagged.lastPathComponent })
        let otherRow = try #require(items.firstIndex { $0.name == untagged.lastPathComponent })
        #expect(items[row].finderTagColors == [.blue, .red, .orange])
        #expect(items[otherRow].finderTagColors.isEmpty)
        try FinderTagColor.set(.green, on: tagged, enabled: true)
        #expect(FinderTagColor.read(from: tagged) == [.blue, .red, .orange, .green])
        try FinderTagColor.set(.red, on: tagged, enabled: false)
        #expect(FinderTagColor.read(from: tagged) == [.blue, .orange, .green])
        #expect(FinderTagColor.read(from: untagged).isEmpty)

        let browser = NativeFileTableView(
            paneID: UUID(), currentDirectory: root, items: items, selection: .constant([]),
            activate: {}, open: { _ in }, receiveDrop: { _, _, _, _ in }, trashDropped: { _ in },
            visibleFinderTagColors: [.red, .orange]
        )
        let coordinator = browser.makeCoordinator()
        let scroll = NativeFileTableView.makeScrollView(coordinator: coordinator)
        let table = try #require(scroll.documentView as? NSTableView)
        let cell = try #require(coordinator.tableView(table, viewFor: table.tableColumns[0], row: row) as? NSTableCellView)
        cell.frame = NSRect(x: 0, y: 0, width: 120, height: 18)
        cell.layoutSubtreeIfNeeded()
        let dots = try #require(cell.subviews.first { $0 is FinderTagDotsView } as? FinderTagDotsView)
        let icon = try #require(cell.imageView)
        #expect(dots.colors == [.red, .orange])
        #expect(dots.frame.minX == 2)
        #expect(dots.frame.maxX <= icon.frame.minX)
        #expect(FinderTagDotsView.step * 4 == FinderTagDotsView.diameter)
    }

    @Test func olderWorkspacesEnableEveryColorAndExplicitlyHiddenColorsPersist() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var state = WorkspaceState.initial()
        let data = try encoder.encode(state)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "visibleFinderTagColors")
        let decodedLegacy = try decoder.decode(WorkspaceState.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decodedLegacy.visibleFinderTagColors == [.red, .orange, .yellow, .green, .blue, .purple, .gray])

        state.visibleFinderTagColors = []
        let decoded = try decoder.decode(WorkspaceState.self, from: encoder.encode(state))
        #expect(decoded.visibleFinderTagColors.isEmpty)
    }
}
