import Foundation
import Testing
@testable import QuadFinder

@MainActor
struct TabHistoryPointTests {
    private let documents = URL(fileURLWithPath: "/tmp/資料")
    private let a = URL(fileURLWithPath: "/tmp/a")

    /// The active tab of a fresh store, moved through `points` in order.
    private func store(through points: [TabHistoryPoint], paneSets: PaneSetStore? = nil) -> (WorkspaceStore, UUID) {
        let store = WorkspaceStore(persistence: MemoryWorkspacePersistence(storage: .init()), paneSets: paneSets)
        let paneID = store.state.activePaneID
        store.updatePane(id: paneID) { pane in points.forEach { pane.move(to: $0) } }
        return (store, paneID)
    }

    @Test func searchPageAndItsRootFolderAreSeparateStops() {
        let page = PaneSearchPageID()
        var tab = TabState(currentURL: documents)
        tab.move(to: .search(page, root: documents))
        tab.move(to: .folder(documents))
        #expect(tab.backwardHistory == [.folder(documents), .search(page, root: documents)])

        tab.goBack()
        #expect(tab.currentPoint == .search(page, root: documents))
        #expect(tab.currentURL == documents)
        tab.goBack()
        #expect(tab.currentPoint == .folder(documents))
        tab.goForward()
        tab.goForward()
        #expect(tab.currentPoint == .folder(documents))
        #expect(tab.currentSearchPageID == nil)

        tab.move(to: .folder(documents))
        #expect(tab.backwardHistory.count == 2)
    }

    @Test func foldersOnlyConvertsTheThreeDesignExamples() {
        let page = PaneSearchPageID()
        var first = TabState(currentURL: documents)
        first.move(to: .search(page, root: documents))
        first.move(to: .folder(documents))
        #expect(first.foldersOnly().backwardHistory.isEmpty)
        #expect(first.foldersOnly().currentURL == documents)

        let child = documents.appendingPathComponent("x")
        var second = TabState(currentURL: a)
        second.move(to: .search(page, root: documents))
        second.move(to: .folder(child))
        second.goBack()
        let converted = second.foldersOnly()
        #expect(converted.backwardHistory == [.folder(a)])
        #expect(converted.currentPoint == .folder(documents))
        #expect(converted.forwardHistory == [.folder(child)])

        let b = URL(fileURLWithPath: "/tmp/b")
        var third = TabState(currentURL: a)
        third.move(to: .search(page, root: b))
        third.move(to: .folder(b.appendingPathComponent("c")))
        third.move(to: .folder(URL(fileURLWithPath: "/tmp/d")))
        #expect(third.foldersOnly().backwardHistory == [.folder(a), .folder(b), .folder(b.appendingPathComponent("c"))])
    }

    @Test func savedStateHoldsOnlyFoldersAndOlderVersionsReadIt() throws {
        struct LegacyTab: Decodable {
            let id: UUID; let currentURL: URL; let backwardHistory: [URL]; let forwardHistory: [URL]
            let selectedURLs: Set<URL>; let viewStyle: FileViewStyle; let showsHiddenFiles: Bool
        }
        let page = PaneSearchPageID()
        var tab = TabState(currentURL: a)
        tab.move(to: .search(page, root: documents))
        let data = try JSONEncoder().encode(tab)

        #expect(!String(decoding: data, as: UTF8.self).contains(page.rawValue.uuidString))
        let legacy = try JSONDecoder().decode(LegacyTab.self, from: data)
        #expect(legacy.currentURL == documents)
        #expect(legacy.backwardHistory == [a])
        let decoded = try JSONDecoder().decode(TabState.self, from: data)
        #expect(decoded == tab.foldersOnly())
        #expect(decoded.currentSearchPageID == nil)
    }

    @Test func duplicatingClosingAndPaneSetsDropSearchPointsButMovingKeepsThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = PaneSearchPageID()
        let (store, source) = store(through: [.search(page, root: documents)], paneSets: PaneSetStore(directoryURL: directory))
        let searchTab = try #require(store.pane(id: source)?.tabs.first)
        store.addPane()
        let target = store.state.activePaneID

        store.transferTab(searchTab.id, from: source, to: target, copy: true)
        #expect(store.pane(id: target)?.currentSearchPageID == nil)
        #expect(store.pane(id: target)?.backwardHistory == searchTab.foldersOnly().backwardHistory)
        #expect(store.pane(id: source)?.currentSearchPageID == page)

        store.savePaneSet(named: "search")
        let saved = try #require(store.paneSets.sets.first)
        #expect(saved.workspace.panes.allSatisfy { $0.tabs.allSatisfy { $0.currentSearchPageID == nil } })
        #expect(saved.workspace == saved.workspace.foldersOnly())

        store.updatePane(id: source) { $0.tabs.append(TabState(currentURL: a)) }
        store.transferTab(searchTab.id, from: source, to: target, copy: false)
        #expect(store.pane(id: target)?.currentSearchPageID == page)

        store.closePane(target)
        #expect(store.recentlyClosedPane?.pane.tabs.allSatisfy { $0.currentSearchPageID == nil } == true)

        store.applyPaneSet(saved.id)
        #expect(store.state.panes.allSatisfy { $0.currentSearchPageID == nil })
    }
}
