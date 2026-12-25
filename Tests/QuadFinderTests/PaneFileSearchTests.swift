import AppKit
import Foundation
import SwiftUI
import Testing
@testable import QuadFinder

@MainActor
struct PaneFileSearchTests {
    @Test func matchesAllWordsInAnyOrderIncludingExtensionAndCanonicalUnicode() throws {
        let query = try #require(PaneFileSearchQuery("  pDf　 CAFÉ  report "))
        #expect(query.matches("Report-Cafe\u{301}.PDF"))
        #expect(!query.matches("Report-Cafe.pdf"))
        #expect(!query.matches("Report-Café.txt"))
        #expect(PaneFileSearchQuery(" 　 ") == nil)
        #expect(PaneFileSearchQuery("\t\n ") == nil)
        #expect(PaneFileSearchQuery("\"report\"")?.matches("my report.txt") == false)
        #expect(PaneFileSearchQuery("最終　か\u{3099}")?.matches("が-最終.txt") == true)
    }

    @Test func scansNamesAndRelativePathsWithoutDescendingIntoPackagesOrLinks() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = ["a", "b", ".hidden", "Result.app", "Result.app/Contents"]
        for folder in folders {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for name in ["a/Result.txt", "b/Result.txt", ".hidden/Result.txt", ".Result.txt", "Result.app/Contents/Result.txt"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a/loop"), withDestinationURL: root)

        var batches: [[PaneFileSearchResult]] = []
        let scanner = PaneFileSearchScanner()
        let request = try searchRequest(root, input: "result")
        #expect(await scanner.scan(request) { batches.append($0) } == .complete)
        #expect(batches.first?.count == 1)
        #expect(Set(batches.flatMap { $0.map(\.relativePath) }) == ["a/Result.txt", "b/Result.txt", "Result.app"])

        var hidden: [PaneFileSearchResult] = []
        let hiddenRequest = try searchRequest(root, input: "result", showsHiddenFiles: true)
        #expect(await scanner.scan(hiddenRequest) { hidden.append(contentsOf: $0) } == .complete)
        #expect(Set(hidden.map(\.relativePath)) == [
            "a/Result.txt", "b/Result.txt", "Result.app", ".Result.txt", ".hidden/Result.txt"
        ])
    }

    @Test func distinguishesEmptyPartialAndRootFailure() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("blocked"), withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("result.txt"))
        let scanner = PaneFileSearchScanner { folder, keys in
            if folder.lastPathComponent == "blocked" { throw CocoaError(.fileReadNoPermission) }
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
        }
        var results: [PaneFileSearchResult] = []
        let partial = try searchRequest(root, input: "result")
        #expect(await scanner.scan(partial) { results.append(contentsOf: $0) } == .partial(unreadableFolders: 1))
        #expect(results.map(\.relativePath) == ["result.txt"])
        let badRoot = try searchRequest(root.appendingPathComponent("blocked"), input: "result")
        #expect(await scanner.scan(badRoot) { _ in Issue.record("A failed root emitted results") } == .rootFailed)
        let noMatch = try searchRequest(root, input: "abc")
        #expect(await PaneFileSearchScanner().scan(noMatch) { _ in Issue.record("Unexpected match") } == .complete)
    }

    @Test func verifiesTheRequestedObjectAndDetectsSameNameReplacement() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("result.zip")
        try Data().write(to: file)
        var results: [PaneFileSearchResult] = []
        let request = try searchRequest(root, input: "result")
        #expect(await PaneFileSearchScanner().scan(request) { results.append(contentsOf: $0) } == .complete)
        let result = try #require(results.first)
        #expect(result.isArchive)
        #expect(await result.validate(.open, bookmark: nil) == .verified(result.url))
        #expect(await result.validate(.showFolder, bookmark: nil) == .verified(result.parent))

        try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("old.zip"))
        try Data().write(to: file)
        #expect(await result.validate(.open, bookmark: nil) == .changed)
        #expect(await result.validate(.showFolder, bookmark: nil) == .verified(result.parent))

        let unverified = PaneFileSearchResult(url: result.url, parent: result.parent, relativePath: result.relativePath,
                                              fileIdentity: nil, parentIdentity: result.parentIdentity, isArchive: true)
        #expect(await unverified.validate(.open, bookmark: nil) == .unverified)
        #expect(await unverified.validate(.showFolder, bookmark: nil) == .verified(result.parent))
        let movedFolder = root.appendingPathComponent("oldFolder", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: movedFolder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(await result.validate(.showFolder, bookmark: nil) == .changed)
        #expect(await result.validate(.open, bookmark: nil) == .changed)
    }

    @Test func matchesFoldersIndependentlyOfDescentAndNeverTheRoot() async throws {
        let root = root(named: "report-root")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let fm = FileManager.default
        for folder in ["report", "report/inner", "other", "other/report-sub", ".report-hidden", "Report.app", "Report.app/Contents"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent("report/inner/report.txt"))
        try Data().write(to: root.appendingPathComponent(".report-hidden/report.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("report-link"), withDestinationURL: root.appendingPathComponent("other"))
        var results: [PaneFileSearchResult] = []
        #expect(await PaneFileSearchScanner().scan(try searchRequest(root, input: "report")) { results.append(contentsOf: $0) } == .complete)
        let kinds = Dictionary(uniqueKeysWithValues: results.map { ($0.relativePath, $0.kind) })
        #expect(kinds == ["report": .folder, "report/inner/report.txt": .file, "other/report-sub": .folder,
                          "Report.app": .package, "report-link": .symbolicLink])
        let folder = try #require(results.first { $0.relativePath == "report" })
        #expect(folder.fileIdentity != nil && folder.fileIdentity != folder.parentIdentity)
        #expect(folder.fileSize == nil)

        var none: [PaneFileSearchResult] = []
        #expect(await PaneFileSearchScanner().scan(try searchRequest(root, input: "inner")) { none.append(contentsOf: $0) } == .complete)
        #expect(none.map(\.relativePath) == ["report/inner"])
        var hidden: [PaneFileSearchResult] = []
        _ = await PaneFileSearchScanner().scan(try searchRequest(root, input: "hidden", showsHiddenFiles: true)) { hidden.append(contentsOf: $0) }
        #expect(Set(hidden.map(\.relativePath)) == [".report-hidden"])
        var rootName: [PaneFileSearchResult] = []
        _ = await PaneFileSearchScanner().scan(try searchRequest(root, input: "report-root")) { rootName.append(contentsOf: $0) }
        #expect(rootName.isEmpty)
    }

    @Test func readsAttributesOnlyForMatchesAndLeavesMissingValuesNil() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("data.txt")
        try Data(count: 123).write(to: file)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("data-folder"), withIntermediateDirectories: false)
        var results: [PaneFileSearchResult] = []
        _ = await PaneFileSearchScanner().scan(try searchRequest(root, input: "data")) { results.append(contentsOf: $0) }
        let fileRow = try #require(results.first { $0.kind == .file })
        #expect(fileRow.fileSize == 123)
        #expect(fileRow.modificationDate != nil)
        #expect(fileRow.typeDescription?.isEmpty == false)
        let folderRow = try #require(results.first { $0.kind == .folder })
        #expect(folderRow.fileSize == nil)
        #expect(folderRow.modificationDate != nil)
        #expect(fileRow.location == L10n.tr("（起点）"))
        let missing = PaneFileSearchResult(url: file, parent: root, relativePath: "x/data.txt", fileIdentity: nil,
                                           parentIdentity: nil, isArchive: false)
        #expect(missing.fileSize == nil && missing.modificationDate == nil && missing.typeDescription == nil)
        #expect(missing.location == "x")
    }

    @Test func cancellationReportsTheUnreadableFoldersSeenSoFar() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["blocked", "later"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        // The scan stops inside "later" until it has been cancelled, however busy the machine is.
        let (entered, enteredSignal) = AsyncStream.makeStream(of: Void.self)
        let cancelled = DispatchSemaphore(value: 0)
        let task = Task { () -> PaneFileSearchCompletion in
            let request = try searchRequest(root, input: "x")
            return await PaneFileSearchScanner { folder, keys in
                if folder.lastPathComponent == "blocked" { throw CocoaError(.fileReadNoPermission) }
                if folder.lastPathComponent == "later" {
                    enteredSignal.yield()
                    _ = cancelled.wait(timeout: .now() + 60)
                }
                return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
            }.scan(request) { _ in }
        }
        for await _ in entered { break }
        task.cancel()
        cancelled.signal()
        let completion = try await task.value
        guard case .interrupted(let unreadable) = completion else { Issue.record("Expected interrupted, got \(completion)"); return }
        #expect(unreadable <= 1)
    }

    @Test func verifiesAFolderRowAndDetectsSameNameReplacement() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var results: [PaneFileSearchResult] = []
        _ = await PaneFileSearchScanner().scan(try searchRequest(root, input: "target")) { results.append(contentsOf: $0) }
        let result = try #require(results.first)
        #expect(await result.validate(.openFolder, bookmark: nil) == .verified(result.url))
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(await result.validate(.openFolder, bookmark: nil) == .changed)
        #expect(await result.validate(.showFolder, bookmark: nil) == .verified(result.parent))
    }

    @Test func mountedSearchFieldSubmitsOnlyAfterMarkedTextIsCommitted() async throws {
        var submissions: [String] = []
        let host = NSHostingView(rootView: PaneFileSearchView(root: URL(fileURLWithPath: "/tmp"), page: nil,
            start: { submissions.append($0) }, retry: {}, close: {}, act: { _, _, _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == L10n.tr("ファイル名") { return field }
            return view.subviews.lazy.compactMap(findField).first
        }
        let field = try #require(findField(host))
        // Let the focus request from viewDidMoveToWindow run on the main actor.
        for _ in 0..<2000 where field.currentEditor() == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let editor = try #require(field.currentEditor() as? NSTextView)
        let delegate = try #require(field.delegate)
        let insertNewline = #selector(NSResponder.insertNewline(_:))
        let range = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: range)
        #expect(editor.hasMarkedText())
        #expect(delegate.control?(field, textView: editor, doCommandBy: insertNewline) == false)
        editor.insertText("日本", replacementRange: range)
        #expect(submissions.isEmpty)
        #expect(delegate.control?(field, textView: editor, doCommandBy: insertNewline) == true)
        #expect(submissions == ["日本"])
    }

    private func root(named name: String) -> URL {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = parent.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func searchRequest(_ root: URL, input: String, showsHiddenFiles: Bool = false) throws -> PaneFileSearchRequest {
        .init(root: root.standardizedFileURL, query: try #require(PaneFileSearchQuery(input)),
              showsHiddenFiles: showsHiddenFiles, bookmark: nil)
    }
}

func makeSearchTestDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}
