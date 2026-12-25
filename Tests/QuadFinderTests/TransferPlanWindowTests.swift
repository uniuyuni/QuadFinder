import AppKit
import Testing
@testable import QuadFinder

@MainActor
struct TransferPlanWindowTests {
    @Test func selectedRowShowsAndCopiesItsOwnPathsInAnIndependentResizableWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in [source, destination] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let files = ["first.txt", String(repeating: "長いファイル名", count: 9) + ".txt"].map { source.appendingPathComponent($0) }
        for file in files { try Data([1]).write(to: file) }
        let controller = TransferPlanController(request: TransferPlanRequest(
            kind: .copy, sourceURLs: files, targetDirectoryURL: destination,
            sourceAccessBookmark: nil, targetAccessBookmark: nil), queue: FileOperationQueue(),
            sourcePaneID: nil, targetPaneID: UUID(), clipboardCutReceipt: nil)
        for _ in 0..<3000 where controller.state == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(controller.state == .ready)
        #expect(controller.inspectedAction?.sourceURL == files[0].standardizedFileURL)

        let windows = TransferPlanWindows()
        var closed = false
        windows.present(controller) { closed = true }
        let window = try #require(NSApp.windows.compactMap { $0 as? TransferPlanWindow }.first { $0.isVisible })
        defer { if !closed { window.close() } }
        #expect(window.sheetParent == nil)
        #expect(window.parent == nil)
        #expect(window.isMovable && window.styleMask.contains(.resizable))
        let initialFrame = window.frame
        window.setFrameOrigin(NSPoint(x: initialFrame.minX + 20, y: initialFrame.minY - 20))
        window.setContentSize(NSSize(width: 800, height: 520))
        #expect(window.frame.minX == initialFrame.minX + 20)
        #expect(window.contentView?.frame.size == NSSize(width: 800, height: 520))

        func descendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants(of: $0) }
        }
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try #require(descendants(of: content).compactMap { $0 as? NSTableView }.first)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        for _ in 0..<3000 where controller.inspectedAction?.sourceURL != files[1].standardizedFileURL {
            try await Task.sleep(for: .milliseconds(10))
        }
        let inspected = try #require(controller.inspectedAction)
        let expectedDestination = destination.appendingPathComponent(files[1].lastPathComponent).standardizedFileURL
        #expect(inspected.sourceURL == files[1].standardizedFileURL)
        #expect(inspected.targetURL == expectedDestination)
        #expect(controller.plan?.selectedActions.count == 2)

        for _ in 0..<3000 {
            content.layoutSubtreeIfNeeded()
            let paths = descendants(of: content).compactMap { ($0 as? NSTextView)?.string }
            if paths.contains(expectedDestination.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paths = descendants(of: content).compactMap { ($0 as? NSTextView)?.string }
        #expect(paths.contains(files[1].path))
        #expect(paths.contains(expectedDestination.path))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        TransferPlanPathRow(label: "Source", url: inspected.sourceURL).copyPath(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == files[1].path)
        TransferPlanPathRow(label: "Destination", url: inspected.targetURL).copyPath(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == expectedDestination.path)

        window.performClose(nil)
        #expect(closed)
        #expect(!window.isVisible)
    }
}
