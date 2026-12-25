import AppKit
import Foundation
import SwiftUI
import Testing
@testable import QuadFinder

/// The findings about what the editor and the browser views show.
extension LargeFileTests {
@Suite("Confirmed findings: editor and views") @MainActor
struct EditorAndViewFindingTests {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // F3
    @Test func changingTheEncodingAsksBeforeDroppingUnsavedText() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("note.txt")
        try Data("on disk".utf8).write(to: url)
        let model = TextEditorDocumentModel()
        await model.select(url)
        model.textChanged("unsaved")

        #expect(model.chooseEncoding(.shiftJIS, hasUnsavedChanges: true) == nil)
        #expect(model.pendingEncoding == .shiftJIS)
        #expect(model.text == "unsaved" && model.isDirty && model.encoding == .utf8)
        model.cancelEncodingChange()
        #expect(model.pendingEncoding == nil && model.text == "unsaved")

        // With nothing to lose the file is re-read at once.
        await model.reload()
        await model.chooseEncoding(.shiftJIS, hasUnsavedChanges: false)?.value
        #expect(model.pendingEncoding == nil && model.encoding == .shiftJIS && model.text == "on disk")
    }

    // F23: the history sheet is in front of the window which owns the other alert.
    @Test func theHistorySheetShowsAFailureItself() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json"))
        let view = OperationHistoryView(store: history, error: .constant(UserFacingError(title: "title", message: "message")),
                                        undo: {}, redo: {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil); window.contentView = nil
        }
        let deadline = ContinuousClock.now + .seconds(60)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(window.attachedSheet != nil)
    }

    // F2: in the system monospaced font a long line of mixed text takes minutes to lay out.
    @Test(arguments: [TextDocumentEncoding.shiftJIS, .eucJP, .iso2022JP])
    func aLongJapaneseLineIsLaidOutQuickly(encoding: TextDocumentEncoding) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let unit = "亜あア漢字ｱｲab 表"
        let url = folder.appendingPathComponent("large.txt")
        try #require(String(repeating: unit, count: 5_000_000 / unit.utf8.count)
            .data(using: encoding.stringEncoding)).write(to: url)
        let controller = LargeTextEditorController()
        await controller.select(url, encoding: encoding)
        #expect(controller.hasLongLine)

        let view = LargeTextEditorView(url: url, encoding: encoding,
                                       history: OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json")),
                                       controller: controller)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func textView(in parent: NSView?) -> QuadFinderTextView? {
            if let found = parent as? QuadFinderTextView { return found }
            return parent?.subviews.lazy.compactMap { textView(in: $0) }.first
        }
        let deadline = ContinuousClock.now + .seconds(60)
        while textView(in: window.contentView)?.string.utf16.count != controller.text.utf16.count,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let shown = try #require(textView(in: window.contentView))
        let storage = try #require(shown.textStorage)
        let complete = shown.string == controller.text
        #expect(complete)
        // A blocked main thread cannot time itself out, so the fonts are checked before the layout.
        var runs = 0
        storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { _, _, stop in
            runs += 1
            if runs > 10 { stop.pointee = true }
        }
        try #require(runs <= 10)
        let manager = try #require(shown.layoutManager), container = try #require(shown.textContainer)
        // CPU time of this thread, so that other tests running at once do not count.
        let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        manager.ensureLayout(for: container)
        #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began < 20_000_000_000)

        // Ordinary lines keep the monospaced font.
        let ordinary = folder.appendingPathComponent("ordinary.txt")
        try #require(("title\n" + String(repeating: unit + "\n", count: 1_000))
            .data(using: encoding.stringEncoding)).write(to: ordinary)
        let plain = LargeTextEditorController()
        await plain.select(ordinary, encoding: encoding)
        #expect(!plain.hasLongLine)
        window.contentView = NSHostingView(rootView: LargeTextEditorView(
            url: ordinary, encoding: encoding,
            history: OperationHistoryStore(fileURL: folder.appendingPathComponent("journal.json")), controller: plain))
        let plainDeadline = ContinuousClock.now + .seconds(60)
        while textView(in: window.contentView)?.string.utf16.count != plain.text.utf16.count,
              ContinuousClock.now < plainDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(textView(in: window.contentView)?.font?.fontName
                == NSFont.monospacedSystemFont(ofSize: 11, weight: .regular).fontName)
    }

    // F24
    @Test func aFailedAutosaveKeepsItsReason() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("note.txt")
        try Data("on disk".utf8).write(to: url)
        let model = TextEditorDocumentModel()
        await model.select(url)
        model.textChanged("unsaved")
        try Data("changed by another application".utf8).write(to: url)

        #expect(await model.autosave({ try await model.save() }, saved: { _ in }) == false)
        #expect(model.autosaveFailure == L10n.tr("ファイルが外部で変更されたため保存できません。"))
        #expect(model.isDirty)
        _ = try await model.save(overwriteExternal: true)
        #expect(model.autosaveFailure == nil)
    }

    private func lockedFolders(_ count: Int, in root: URL) throws -> [FileItem] {
        try (0..<count).map { index in
            let url = root.appendingPathComponent("locked\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            return FileItem(url: url, isDirectory: true, size: nil, modificationDate: nil,
                            isUbiquitous: false, cloudDownloadStatus: nil)
        }
    }

    private func unlock(_ items: [FileItem]) {
        for item in items { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.url.path) }
    }

    // F25
    @Test func unreadableFoldersAreReportedInTreeAndColumns() async throws {
        let root = try temporaryFolder()
        let items = try lockedFolders(30, in: root)
        defer { unlock(items); try? FileManager.default.removeItem(at: root) }

        let tree = TreeBrowserModel()
        for item in items {
            tree.toggle(item, showsHiddenFiles: false, bookmark: nil)
        }
        for item in items { await tree.waitForLoad(item.url) }
        #expect(tree.expanded.isEmpty)
        #expect(tree.errorMessage?.contains("locked") == true)

        let columns = ColumnBrowserModel()
        columns.setRoot(url: root, items: items)
        columns.select(items[0], in: 0, bookmark: nil)
        await columns.waitForLoad()
        #expect(columns.levels.count == 2)
        #expect(columns.levels.last?.errorMessage?.contains("locked0") == true)
    }
}
}
