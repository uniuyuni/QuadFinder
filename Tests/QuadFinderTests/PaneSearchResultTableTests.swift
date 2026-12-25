import AppKit
import SwiftUI
import Testing
@testable import QuadFinder

@MainActor
struct PaneSearchResultTableTests {
    private final class Box {
        var selection: Int?
        var retries = 0
        var opened: [Int] = []
    }

    private func view(_ model: PaneSearchPage, interrupted: Int?, box: Box) -> PaneSearchResultTable {
        PaneSearchResultTable(page: model, interruptedFolders: interrupted,
                              selection: Binding(get: { box.selection }, set: { box.selection = $0 }),
                              retry: { box.retries += 1 }, open: { box.opened.append($0) })
    }

    private func findTable(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap { findTable(in: $0) }.first
    }

    private func searchedModel(_ names: [String]) async throws -> (PaneSearchPage, URL) {
        let root = try makeSearchTestDirectory()
        for name in names { try Data().write(to: root.appendingPathComponent(name)) }
        let model = try #require(PaneSearchPage(root: root, bookmark: nil, showsHiddenFiles: false, query: "txt"))
        PaneFileSearchModel().start(model)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while model.phase != .finished(.complete), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.results.count == names.count)
        return (model, root)
    }

    @Test func interruptionRowIsLastAndNotSelectableAndSelectionFollowsTheResult() async throws {
        let (model, root) = try await searchedModel(["b.txt", "a.txt", "c.txt"])
        defer { try? FileManager.default.removeItem(at: root) }
        let box = Box()
        let host = NSHostingView(rootView: view(model, interrupted: 2, box: box))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        host.layoutSubtreeIfNeeded()
        let table = try #require(findTable(in: host))
        let delegate = try #require(table.delegate)

        #expect(table.numberOfRows == 4)
        #expect(delegate.tableView?(table, isGroupRow: 3) == true)
        #expect(delegate.tableView?(table, shouldSelectRow: 3) == false)
        #expect(delegate.tableView?(table, shouldSelectRow: 0) == true)

        // Double-click runs the row's primary action; without a clicked result row nothing opens.
        let doubleAction = try #require(table.doubleAction)
        #expect(table.sendAction(doubleAction, to: table.target))
        #expect(box.opened.isEmpty)

        let a = try #require(model.results.firstIndex { $0.url.lastPathComponent == "a.txt" })
        let row = try #require(model.order.firstIndex(of: a))
        table.selectRowIndexes([row], byExtendingSelection: false)
        #expect(box.selection == a)

        // A header click re-sorts through the model; "a.txt" moves to the top and stays selected.
        table.sortDescriptors = [NSSortDescriptor(key: PaneSearchColumn.name.rawValue, ascending: true)]
        #expect(model.sort == PaneSearchSort(column: .name, ascending: true))
        // The model sorts in the background.
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while model.order.first != a, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        host.rootView = view(model, interrupted: nil, box: box)
        host.layoutSubtreeIfNeeded()
        #expect(table.numberOfRows == 3)
        #expect(table.selectedRow == 0)
        #expect(box.selection == a)
        #expect((table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField)?.stringValue == "a.txt")

        table.sortDescriptors = [NSSortDescriptor(key: PaneSearchColumn.name.rawValue, ascending: false)]
        #expect(model.sort == PaneSearchSort(column: .name, ascending: false))
    }

    @Test func scannedBatchesReachTheTableWithoutReplacingTheView() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["x.txt", "y.txt"] { try Data().write(to: root.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("slow"), withIntermediateDirectories: false)
        // The scan stays in progress, so only the batch notification can update the table.
        let release = DispatchSemaphore(value: 0)
        let scanner = PaneFileSearchScanner { directory, keys in
            if directory.lastPathComponent == "slow" { _ = release.wait(timeout: .now() + 90) }
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        }
        defer { release.signal() }
        let model = try #require(PaneSearchPage(root: root, bookmark: nil, showsHiddenFiles: false, query: "txt"))
        let runner = PaneFileSearchModel(scanner: scanner)
        let host = NSHostingView(rootView: view(model, interrupted: nil, box: Box()))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        host.layoutSubtreeIfNeeded()
        let table = try #require(findTable(in: host))
        #expect(table.numberOfRows == 0)

        runner.start(model)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while table.numberOfRows < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            host.layoutSubtreeIfNeeded()
        }
        #expect(table.numberOfRows == 2)
        #expect(model.phase == .scanning)
    }
}
