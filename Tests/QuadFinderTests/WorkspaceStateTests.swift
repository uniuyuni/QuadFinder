import Foundation
import Testing
@testable import QuadFinder

@MainActor
struct WorkspaceStateTests {
    private func makeStore() -> WorkspaceStore {
        WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()))
    }

    @Test func applyingTheSamePaneSetClosesSearchWithoutPersistingIt() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paneSets = PaneSetStore(directoryURL: root)
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()), paneSets: paneSets)
        let paneID = store.state.activePaneID
        store.setSelection([root.appendingPathComponent("example")], in: paneID)
        let saved = try paneSets.save(name: "Search test", workspace: store.state)
        let original = store.state
        store.openPaneSearch(paneID)
        #expect(store.paneSearchDraft(paneID) != nil)
        #expect(store.state == original)
        let encoded = try JSONEncoder().encode(store.state)
        #expect(try JSONDecoder().decode(WorkspaceState.self, from: encoded) == original)

        store.moveSelectionToTrash()
        store.prepareExplicitTransfer(kind: .move)
        #expect(store.pendingTrash == nil)
        #expect(store.pendingTransfer == nil)
        #expect(store.error == nil)
        #expect(store.state == original)
        store.prepareDrop(sourcePaneID: nil, targetPaneID: paneID, urls: [root.appendingPathComponent("example")])
        #expect(store.pendingDrop == nil)
        #expect(store.operationQueue.jobs.isEmpty)

        store.applyPaneSet(saved.id)
        #expect(!store.isPaneSearching(paneID))

        // A search page is part of the live history only: applying the set drops it.
        store.navigate(paneID: paneID, to: root)
        store.startPaneSearch(paneID, query: "example")
        let page = try #require(store.visibleSearchPage(paneID))
        store.prepareDrop(sourcePaneID: nil, targetPaneID: paneID, urls: [root.appendingPathComponent("example")])
        #expect(store.pendingDrop == nil)
        let restored = try JSONDecoder().decode(WorkspaceState.self, from: JSONEncoder().encode(store.state))
        #expect(restored.panes.allSatisfy { $0.currentSearchPageID == nil })
        store.applyPaneSet(saved.id)
        #expect(!store.isPaneSearching(paneID))
        #expect(store.searchPages.page(page.id) == nil)
    }

    @Test func draftClosesWithItsTabOrFolderButAPageStaysInTheHistory() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("報告書", isDirectory: true),
                                                withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("報告.txt"))
        let store = makeStore()
        let id = store.state.activePaneID
        let tab = try #require(store.activePane?.activeTabID)
        store.addTab(to: id)
        store.openPaneSearch(id)
        store.selectTab(tab, in: id)
        #expect(!store.isPaneSearching(id))
        store.openPaneSearch(id)
        store.navigate(paneID: id, to: root)
        #expect(!store.isPaneSearching(id))

        // Search in /root, then go to the result's folder, which is the root itself.
        store.openPaneSearch(id)
        store.startPaneSearch(id, query: "報告")
        #expect(store.paneSearchDraft(id) == nil)
        let page = try #require(store.visibleSearchPage(id))
        try await waitFor { page.phase == .finished(.complete) }
        #expect(page.results.count == 2)
        #expect(store.activePane?.currentURL == root.standardizedFileURL)
        store.navigate(paneID: id, to: root)
        #expect(!store.isPaneSearching(id))
        #expect(store.activePane?.backwardHistory.last == .search(page.id, root: page.root))

        store.goBack(paneID: id)
        #expect(store.visibleSearchPage(id) === page)
        #expect(page.results.count == 2)
        #expect(page.phase == .finished(.complete))
        store.goForward(paneID: id)
        #expect(store.visibleSearchPage(id) == nil)
        #expect(store.activePane?.currentURL == root)

        // Back to the page and search again in place: Forward stays.
        store.goBack(paneID: id)
        store.retryPaneSearch(id)
        try await waitFor { page.phase == .finished(.complete) }
        #expect(store.activePane?.forwardHistory.count == 1)

        // Closing the page goes to its root and records it like any other move.
        store.closePaneSearch(id)
        #expect(store.visibleSearchPage(id) == nil)
        #expect(store.activePane?.backwardHistory.last == .search(page.id, root: page.root))
    }

    @Test func searchesInTheSameFolderAreSeparatePointsAndBranchingDropsThePage() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let id = store.state.activePaneID
        store.navigate(paneID: id, to: root)
        store.startPaneSearch(id, query: "a")
        let first = try #require(store.visibleSearchPage(id))
        store.startPaneSearch(id, query: "b")
        let second = try #require(store.visibleSearchPage(id))
        #expect(first.id != second.id)
        #expect(first.queryText == "a" && second.queryText == "b")
        #expect(store.activePane?.backwardHistory.suffix(2) == [.folder(root), .search(first.id, root: first.root)])
        try await waitFor { second.phase == .finished(.complete) }

        // Going back to the first page and starting a new search discards the second from Forward.
        store.goBack(paneID: id)
        #expect(store.visibleSearchPage(id) === first)
        store.startPaneSearch(id, query: "c")
        #expect(store.searchPages.page(second.id) == nil)
        #expect(store.searchPages.page(first.id) === first)
    }

    @Test func tabOperationsKeepMoveAndDropSearchPages() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let source = store.state.activePaneID
        store.addPane()
        let target = store.state.activePaneID
        store.navigate(paneID: source, to: root)
        store.addTab(to: source)
        let searchTab = try #require(store.pane(id: source)?.activeTabID)
        store.startPaneSearch(source, query: "x")
        let page = try #require(store.visibleSearchPage(source))
        #expect(store.searchingPaneIDs == [source])
        // A pane showing a search is not offered as a destination.
        #expect(store.destinationCandidates(excluding: target).isEmpty)

        // Maximizing another pane keeps the page shown.
        store.activate(target)
        store.toggleMaximize()
        #expect(store.visibleSearchPage(source) === page)
        store.toggleMaximize()

        // A duplicate has folders only.
        store.transferTab(searchTab, from: source, to: target, copy: true)
        #expect(store.pane(id: target)?.currentSearchPageID == nil)
        #expect(store.pane(id: target)?.tabs.allSatisfy { tab in
            !(tab.backwardHistory + tab.forwardHistory).contains { if case .search = $0 { true } else { false } }
        } == true)

        // Moving the tab keeps its page; closing the tab drops it.
        store.transferTab(searchTab, from: source, to: target, copy: false)
        #expect(store.visibleSearchPage(target) === page)
        #expect(store.searchPages.page(page.id) === page)
        store.closeTab(searchTab, in: target)
        #expect(store.searchPages.page(page.id) == nil)
    }

    @Test func addsAtMostFourIndependentPanes() {
        let store = makeStore()
        store.addPane()
        store.addPane()
        store.addPane()
        store.addPane()

        #expect(store.state.panes.count == 4)
        #expect(store.state.layout == .grid)
        #expect(Set(store.state.panes.map(\.id)).count == 4)
        #expect(store.state.slots.count == 4)
    }

    @Test func paneIdentityIsIndependentFromSlotWhenSwapping() {
        let store = makeStore()
        let first = store.state.activePaneID
        store.addPane()
        let second = store.state.activePaneID
        let firstURL = URL(fileURLWithPath: "/tmp/first")
        let secondURL = URL(fileURLWithPath: "/tmp/second")
        store.navigate(paneID: first, to: firstURL)
        store.navigate(paneID: second, to: secondURL)

        let firstSlot = store.state.slots.first { $0.value == first }!.key
        let secondSlot = store.state.slots.first { $0.value == second }!.key
        store.swapActive(with: first)

        #expect(store.state.slots[firstSlot] == second)
        #expect(store.state.slots[secondSlot] == first)
        #expect(store.pane(id: first)?.currentURL == firstURL)
        #expect(store.pane(id: second)?.currentURL == secondURL)
    }

    @Test func closingAndRestoringPreservesPaneStateOnce() {
        let store = makeStore()
        store.addPane()
        let id = store.state.activePaneID
        let url = URL(fileURLWithPath: "/tmp/restored")
        store.navigate(paneID: id, to: url)
        store.updatePane(id: id) { $0.selectedURLs = [url.appendingPathComponent("item")] }

        store.closeActivePane()
        #expect(store.state.panes.count == 1)
        store.restoreClosedPane()

        #expect(store.state.panes.count == 2)
        #expect(store.pane(id: id)?.currentURL == url)
        #expect(store.pane(id: id)?.selectedURLs.count == 1)
        #expect(store.recentlyClosedPane == nil)
    }

    @Test func historiesRemainIndependent() {
        let store = makeStore()
        let first = store.state.activePaneID
        store.addPane()
        let second = store.state.activePaneID
        store.navigate(paneID: first, to: URL(fileURLWithPath: "/tmp/a"))
        store.navigate(paneID: second, to: URL(fileURLWithPath: "/tmp/b"))
        store.goBack(paneID: first)

        #expect(store.pane(id: first)?.currentURL == FileManager.default.homeDirectoryForCurrentUser)
        #expect(store.pane(id: second)?.currentURL == URL(fileURLWithPath: "/tmp/b"))
        #expect(store.pane(id: second)?.backwardHistory.count == 1)
    }

    @Test func backThenForwardRestoresTheSameURLAndHistoryState() {
        let store = makeStore()
        let paneID = store.state.activePaneID
        let first = URL(fileURLWithPath: "/tmp/history-first")
        let second = URL(fileURLWithPath: "/tmp/history-second")
        store.navigate(paneID: paneID, to: first)
        store.navigate(paneID: paneID, to: second)

        store.goBack(paneID: paneID)
        #expect(store.pane(id: paneID)?.currentURL == first)
        #expect(store.pane(id: paneID)?.forwardHistory == [.folder(second)])

        store.goForward(paneID: paneID)
        #expect(store.pane(id: paneID)?.currentURL == second)
        #expect(store.pane(id: paneID)?.forwardHistory.isEmpty == true)
        #expect(store.pane(id: paneID)?.backwardHistory.last == .folder(first))
    }

    @Test func ordinaryNavigationAfterBackClearsForwardHistoryOnlyInThatPane() {
        let store = makeStore()
        let firstPane = store.state.activePaneID
        store.addPane()
        let secondPane = store.state.activePaneID
        let first = URL(fileURLWithPath: "/tmp/first-a")
        let second = URL(fileURLWithPath: "/tmp/first-b")
        let replacement = URL(fileURLWithPath: "/tmp/first-c")
        store.navigate(paneID: firstPane, to: first)
        store.navigate(paneID: firstPane, to: second)
        store.goBack(paneID: firstPane)
        store.navigate(paneID: secondPane, to: URL(fileURLWithPath: "/tmp/second-a"))
        let secondPaneHistory = store.pane(id: secondPane)?.backwardHistory

        store.navigate(paneID: firstPane, to: replacement)

        #expect(store.pane(id: firstPane)?.currentURL == replacement)
        #expect(store.pane(id: firstPane)?.forwardHistory.isEmpty == true)
        #expect(store.pane(id: secondPane)?.backwardHistory == secondPaneHistory)
    }

    @Test func successfulEjectRelocatesEveryAffectedPaneOnly() {
        let store = makeStore()
        let first = store.state.activePaneID
        store.addPane()
        let second = store.state.activePaneID
        store.addPane()
        let unaffected = store.state.activePaneID
        let volume = URL(fileURLWithPath: "/Volumes/USB")
        let home = URL(fileURLWithPath: "/tmp/test-home")
        store.navigate(paneID: first, to: volume.appendingPathComponent("one"))
        store.navigate(paneID: second, to: volume.appendingPathComponent("two/deep"))
        store.navigate(paneID: unaffected, to: URL(fileURLWithPath: "/Volumes/USB-other/keep"))
        store.updatePane(id: first) { $0.accessBookmark = Data([1]); $0.selectedURLs = [volume] }

        store.relocatePanesAfterEject(of: volume, homeURL: home)

        #expect(store.pane(id: first)?.currentURL == home)
        #expect(store.pane(id: second)?.currentURL == home)
        #expect(store.pane(id: first)?.accessBookmark == nil)
        #expect(store.pane(id: first)?.selectedURLs.isEmpty == true)
        #expect(store.pane(id: unaffected)?.currentURL.path == "/Volumes/USB-other/keep")
    }

    @Test func ejectContainmentUsesComponentBoundaries() {
        #expect(WorkspaceStore.contains(URL(fileURLWithPath: "/Volumes/USB/folder"), in: URL(fileURLWithPath: "/Volumes/USB")))
        #expect(!WorkspaceStore.contains(URL(fileURLWithPath: "/Volumes/USB-Backup/folder"), in: URL(fileURLWithPath: "/Volumes/USB")))
    }

    @Test func ratiosAreClamped() {
        let store = makeStore()
        store.setRatios(vertical: -1, horizontal: 2)
        #expect(store.state.verticalRatio == 0.2)
        #expect(store.state.horizontalRatio == 0.8)
    }

    @Test func allPaneCountsNormalizeAndAcceptAllEightLayouts() {
        let expected: [(Int, [PaneLayout])] = [
            (1, [.single]),
            (2, [.vertical, .horizontal]),
            (3, [.leading, .trailing, .top, .bottom]),
            (4, [.grid])
        ]
        for (count, layouts) in expected {
            let store = makeStore()
            while store.state.panes.count < count { store.addPane() }
            for layout in layouts {
                store.setLayout(layout)
                #expect(store.state.layout == layout)
                #expect(store.state.orderedPaneIDs.count == count)
            }
        }
    }

    @Test func closingInactivePaneKeepsActivePane() {
        let store = makeStore()
        let inactive = store.state.activePaneID
        store.addPane()
        store.addPane()
        let active = store.state.activePaneID

        store.closePane(inactive)

        #expect(store.state.activePaneID == active)
        #expect(store.state.panes.count == 2)
    }

    @Test func directionalAndNumberActivationFollowSlots() {
        let store = makeStore()
        store.addPane()
        store.addPane()
        store.addPane()
        let ids = store.state.orderedPaneIDs

        store.activatePane(number: 1)
        store.activateDirection(horizontal: 1, vertical: 0)
        #expect(store.state.activePaneID == ids[1])
        store.activateDirection(horizontal: 0, vertical: 1)
        #expect(store.state.activePaneID == ids[3])
        store.activatePane(number: 3)
        #expect(store.state.activePaneID == ids[2])
    }

    @Test func malformedSlotsAreNormalizedWithoutLosingValidPanes() {
        var p1 = PaneState(currentURL: URL(fileURLWithPath: "/tmp/1"))
        p1.tabs = []
        p1.activeTabID = UUID()
        let p2 = PaneState(currentURL: URL(fileURLWithPath: "/tmp/2"))
        let p3 = PaneState(currentURL: URL(fileURLWithPath: "/tmp/3"))
        let malformed = WorkspaceState(
            panes: [p1, p2, p3],
            slots: [.topLeft: p1.id, .topRight: p1.id, .bottomRight: UUID()],
            activePaneID: UUID(),
            previousActivePaneID: UUID(),
            layout: .grid,
            verticalRatio: -4,
            horizontalRatio: 9,
            maximizedPaneID: UUID()
        )
        let storage = MemoryWorkspacePersistence.Storage()
        storage.state = malformed
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: storage))

        #expect(store.state.panes.count == 3)
        #expect(store.state.slots.count == 3)
        #expect(Set(store.state.slots.values).count == 3)
        #expect(store.state.layout == .leading)
        #expect(store.state.panes.contains { $0.id == store.state.activePaneID })
        #expect(store.state.maximizedPaneID == nil)
    }

    @Test func dropSourceIsExplicitAndExternalDropDoesNotBorrowActivePermission() throws {
        let store = makeStore()
        let sourceID = store.state.activePaneID
        let bookmark = Data("bookmark-marker".utf8)
        store.updatePane(id: sourceID) { $0.accessBookmark = bookmark }
        store.addPane()
        let targetID = store.state.activePaneID
        let draggedURL = URL(fileURLWithPath: "/tmp/item")

        store.prepareDrop(sourcePaneID: sourceID, targetPaneID: targetID, urls: [draggedURL])
        let internalDrop = try #require(store.operationQueue.jobs.last?.operation)
        #expect(internalDrop.sourcePaneID == sourceID)
        #expect(internalDrop.sourceAccessBookmark == bookmark)

        store.prepareDrop(sourcePaneID: nil, targetPaneID: targetID, urls: [draggedURL])
        let externalDrop = try #require(store.operationQueue.jobs.last?.operation)
        #expect(externalDrop.sourcePaneID == nil)
        #expect(externalDrop.sourceAccessBookmark == nil)
    }

    @Test func sidebarFolderDropQueuesAgainstRowURLWithoutChangingPaneDestination() throws {
        let store = makeStore()
        let sourceID = store.state.activePaneID
        let sourceBookmark = Data("source-bookmark".utf8)
        store.updatePane(id: sourceID) { $0.accessBookmark = sourceBookmark }
        let paneDirectory = store.pane(id: sourceID)!.currentURL
        let sidebarDirectory = URL(fileURLWithPath: "/tmp/sidebar-destination", isDirectory: true)
        let targetBookmark = Data("target-bookmark".utf8)
        let draggedURL = URL(fileURLWithPath: "/tmp/sidebar-source.txt")

        store.prepareSidebarDrop(sourcePaneID: sourceID, targetDirectoryURL: sidebarDirectory,
                                 targetAccessBookmark: targetBookmark, urls: [draggedURL])

        let operation = try #require(store.operationQueue.jobs.last?.operation)
        #expect(operation.targetDirectoryURL == sidebarDirectory)
        #expect(operation.targetAccessBookmark == targetBookmark)
        #expect(operation.sourceAccessBookmark == sourceBookmark)
        #expect(store.pane(id: sourceID)?.currentURL == paneDirectory)
    }

    @Test func folderRowDropOnSameVolumeQueuesMoveToThatFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let paneDirectory = root.appendingPathComponent("pane", isDirectory: true)
        let rowDirectory = paneDirectory.appendingPathComponent("row-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rowDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("item.txt")
        try Data("move".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = makeStore()
        let paneID = store.state.activePaneID
        store.navigate(paneID: paneID, to: paneDirectory)
        DragModifierTracker.shared.reset()
        store.prepareDrop(sourcePaneID: paneID, targetPaneID: paneID,
                          targetDirectoryURL: rowDirectory, urls: [source])

        let operation = try #require(store.operationQueue.jobs.last?.operation)
        #expect(operation.kind == .move)
        #expect(operation.targetDirectoryURL.standardizedFileURL == rowDirectory.standardizedFileURL)
    }

    @Test func folderRowDropUsesValidatedIntentWithoutRecomputingIt() throws {
        let store = makeStore()
        let paneID = store.state.activePaneID
        let target = URL(fileURLWithPath: "/tmp/explicit-drop-target", isDirectory: true)
        let source = URL(fileURLWithPath: "/Volumes/elsewhere/item")

        store.prepareDrop(sourcePaneID: paneID, targetPaneID: paneID,
                          targetDirectoryURL: target, urls: [source], intent: .move)

        let operation = try #require(store.operationQueue.jobs.last?.operation)
        #expect(operation.kind == .move)
        #expect(operation.targetDirectoryURL == target.standardizedFileURL)
    }

    @Test func onlyMoveBackToTheExactSourceDirectoryIsDiscardedAsNoOp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("item.txt")
        try Data("item".utf8).write(to: source)
        let store = makeStore()
        let paneID = store.state.activePaneID

        store.prepareDrop(sourcePaneID: paneID, targetPaneID: paneID,
                          targetDirectoryURL: root, urls: [source], intent: .move)
        #expect(store.operationQueue.jobs.isEmpty)

        store.prepareDrop(sourcePaneID: paneID, targetPaneID: paneID,
                          targetDirectoryURL: root, urls: [source], intent: .copy)
        #expect(store.transferPlanner != nil)
    }

    @Test func dividerRatioUsesActualContainerExtent() {
        #expect(DividerMath.updatedRatio(start: 0.5, translation: 100, containerExtent: 1000) == 0.6)
        #expect(DividerMath.updatedRatio(start: 0.5, translation: -50, containerExtent: 500) == 0.4)
    }

    @Test func persistenceRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("workspace.json")
        let persistence = FileWorkspacePersistence(fileURL: url)
        var state = WorkspaceState.initial(homeURL: URL(fileURLWithPath: "/tmp"))
        state.verticalRatio = 0.37
        try persistence.save(state)
        let loaded = try persistence.load()
        let restored = try #require(loaded)
        #expect(restored == state)
        try? FileManager.default.removeItem(at: directory)
    }
}

struct FileSystemServiceTests {
    @Test func copyUsesFrozenDestinationAndRejectsConflicts() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sourceDir = base.appendingPathComponent("source")
        let targetDir = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let source = sourceDir.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: source)
        let operation = PendingFileOperation(kind: .copy, sourcePaneID: UUID(), targetPaneID: UUID(), sourceURLs: [source], targetDirectoryURL: targetDir)

        try await FileSystemService().perform(operation)
        #expect(FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("note.txt").path))
        await #expect(throws: FileSystemError.self) { try await FileSystemService().perform(operation) }
        try? FileManager.default.removeItem(at: base)
    }

    @Test func moveSucceeds() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let sourceDir = base.appendingPathComponent("source")
        let targetDir = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let source = sourceDir.appendingPathComponent("move.txt")
        try Data("move".utf8).write(to: source)
        let operation = PendingFileOperation(kind: .move, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: [source], targetDirectoryURL: targetDir)

        try await FileSystemService().perform(operation)

        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("move.txt").path))
    }

    @Test func conflictIsPreflightedBeforeAnySourceIsCopied() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let sourceDir = base.appendingPathComponent("source")
        let targetDir = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let first = sourceDir.appendingPathComponent("first.txt")
        let second = sourceDir.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        try Data("existing".utf8).write(to: targetDir.appendingPathComponent("second.txt"))
        let operation = PendingFileOperation(kind: .copy, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: [first, second], targetDirectoryURL: targetDir)

        var rejectedConflict = false
        do { try await FileSystemService().perform(operation) }
        catch let error as FileSystemError {
            if case .destinationConflict = error { rejectedConflict = true }
        }

        #expect(rejectedConflict)
        #expect(!FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("first.txt").path))
    }

    @Test func copyingDirectoryIntoItselfDirectlyAndThroughSymlinkIsRejected() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("source")
        let inside = source.appendingPathComponent("inside")
        let link = base.appendingPathComponent("inside-link")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
        for destination in [inside, link] {
            let operation = PendingFileOperation(kind: .copy, sourcePaneID: nil, targetPaneID: UUID(), sourceURLs: [source], targetDirectoryURL: destination)
            var rejectedSelfCopy = false
            do { try await FileSystemService().perform(operation) }
            catch let error as FileSystemError {
                if case .sourceInsideDestination = error { rejectedSelfCopy = true }
            }
            #expect(rejectedSelfCopy)
            #expect(!FileManager.default.fileExists(atPath: inside.appendingPathComponent("source").path))
        }
    }

    @Test func fileMovesAndCopiesToChildSiblingAndParentDirectoriesAreLegal() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let parent = base.appendingPathComponent("parent")
        let child = parent.appendingPathComponent("child")
        let sibling = base.appendingPathComponent("sibling")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let original = parent.appendingPathComponent("legal.txt")
        try Data("legal".utf8).write(to: original)
        let service = FileSystemService(listingCache: DirectoryListingCache())

        try await service.perform(PendingFileOperation(kind: .move, sourcePaneID: nil,
            targetPaneID: UUID(), sourceURLs: [original], targetDirectoryURL: child))
        let inChild = child.appendingPathComponent("legal.txt")
        #expect(FileManager.default.fileExists(atPath: inChild.path))

        try await service.perform(PendingFileOperation(kind: .copy, sourcePaneID: nil,
            targetPaneID: UUID(), sourceURLs: [inChild], targetDirectoryURL: sibling))
        let inSibling = sibling.appendingPathComponent("legal.txt")
        #expect(FileManager.default.fileExists(atPath: inChild.path))
        #expect(FileManager.default.fileExists(atPath: inSibling.path))

        try await service.perform(PendingFileOperation(kind: .move, sourcePaneID: nil,
            targetPaneID: UUID(), sourceURLs: [inSibling], targetDirectoryURL: parent))
        #expect(!FileManager.default.fileExists(atPath: inSibling.path))
        #expect(FileManager.default.fileExists(atPath: original.path))
    }
}

@MainActor
private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(condition())
}
