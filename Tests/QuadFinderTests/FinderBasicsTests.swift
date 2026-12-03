import Foundation
import Testing
@testable import QuadFinder

@Suite("Finder basic operations")
struct FinderBasicsTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func renameRejectsExistingDestinationWithoutMutation() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.txt")
        let destination = directory.appendingPathComponent("destination.txt")
        try Data("source".utf8).write(to: source)
        try Data("destination".utf8).write(to: destination)

        #expect(throws: FinderActionError.self) {
            _ = try FinderActionService().rename(source, to: destination.lastPathComponent)
        }
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try String(contentsOf: destination, encoding: .utf8) == "destination")
    }

    @Test func duplicateNeverOverwritesAndSelectsNextAvailableName() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("report.txt")
        let firstCopy = directory.appendingPathComponent("report のコピー.txt")
        try Data("original".utf8).write(to: source)
        try Data("keep".utf8).write(to: firstCopy)

        let result = try FinderActionService().duplicate(source)

        #expect(result.lastPathComponent == "report のコピー 2.txt")
        #expect(try String(contentsOf: firstCopy, encoding: .utf8) == "keep")
        #expect(try String(contentsOf: result, encoding: .utf8) == "original")
    }

    @Test func invalidRenameDoesNotAlterSource() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source")
        try Data().write(to: source)

        #expect(throws: FinderActionError.self) {
            _ = try FinderActionService().rename(source, to: "../unsafe")
        }
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func recursiveOperationsKeepUnrelatedItemsAndDoNotFollowSymlinks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("folder", isDirectory: true)
        let sibling = directory.appendingPathComponent("folder-other", isDirectory: true)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sibling)
        let child = folder.appendingPathComponent("child")
        let throughLink = link.appendingPathComponent("child")
        #expect(PaneSelectionPolicy.recursiveOperationRoots([child, folder, sibling, folder, throughLink])
                == [folder, sibling, throughLink])
    }

    @Test func trashRecordsOnlySelectedRootsRegardlessOfSelectionOrder() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let parent = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let child = parent.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let outcome = try FinderActionService().moveToTrashRecording([parent, child])
        defer {
            for step in outcome.historySteps {
                if case .trashed(_, let trashURL?) = step { try? FileManager.default.removeItem(at: trashURL) }
            }
        }
        #expect(outcome.completedItems == 1)
        #expect(!FileManager.default.fileExists(atPath: parent.path))
        guard case .trashed(let original, let trashURL?) = try #require(outcome.historySteps.first) else {
            Issue.record("Expected one recoverable Trash history step")
            return
        }
        #expect(original == parent)
        #expect(FileManager.default.fileExists(atPath: trashURL.appendingPathComponent("child").path))
    }

    @Test @MainActor func pasteUsesActivePaneAndDoesNotGuessSourceBookmark() throws {
        let target = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: target) }
        let source = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: source) }
        let child = source.appendingPathComponent("child.txt")
        try Data().write(to: child)
        let conflictingTarget = target.appendingPathComponent(source.lastPathComponent)
        try Data("existing".utf8).write(to: conflictingTarget)

        let storage = MemoryWorkspacePersistence.Storage()
        storage.state = .initial(homeURL: target)
        let persistence = MemoryWorkspacePersistence(storage: storage)
        let workspace = WorkspaceStore(persistence: persistence)
        FinderClipboard.shared.write(urls: [child, source], cut: false)
        #expect(FinderClipboard.shared.read().urls.map(\.path) == [source.path])
        workspace.preparePasteFromClipboard()
        #expect(workspace.transferPlanner?.request.kind == .copy)
        workspace.preparePasteFromClipboard(moving: true)
        #expect(workspace.transferPlanner?.request.kind == .move)
        #expect(workspace.transferPlanner?.request.targetDirectoryURL == target.standardizedFileURL)
        FinderClipboard.shared.write(urls: [source, child], cut: true)
        #expect(FinderClipboard.shared.read().urls.map(\.path) == [source.path])
        workspace.preparePasteFromClipboard()

        #expect(workspace.pendingDrop == nil)
        #expect(workspace.transferPlanner?.request.sourceURLs == [source.standardizedFileURL])
        #expect(workspace.transferPlanner?.request.targetDirectoryURL == target.standardizedFileURL)
        #expect(workspace.transferPlanner?.request.sourceAccessBookmark == nil)
        #expect(workspace.transferPlanner?.request.kind == .move)
    }
}
