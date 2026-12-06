import Foundation
import Testing
@testable import QuadFinder

@MainActor
struct PaneSearchPageStoreTests {
    private let root = URL(fileURLWithPath: "/tmp/search-store", isDirectory: true)
    private let paneA = UUID()
    private let paneB = UUID()

    /// A finished page holding `rows` results.
    private func page(_ store: PaneSearchPageStore, rows: Int) throws -> PaneSearchPage {
        let page = try #require(store.create(root: root, bookmark: nil, showsHiddenFiles: false, query: "x"))
        let scan = UUID()
        page.beginScan(scan, waiting: false)
        page.append((0..<rows).map { index in
            let url = root.appendingPathComponent("x\(index)")
            return PaneFileSearchResult(url: url, parent: root, relativePath: url.lastPathComponent,
                                        fileIdentity: nil, parentIdentity: nil, isArchive: false)
        }, scan: scan)
        page.finish(.complete, scan: scan)
        return page
    }

    @Test func releasesTheOldestHiddenPagesButKeepsEachPanesLastHiddenPage() throws {
        let store = PaneSearchPageStore(hiddenRowLimit: 5)
        let pages = try (0..<4).map { _ in try page(store, rows: 3) }
        let all = Set(pages.map(\.id))
        for shown in pages { store.synchronize(referenced: all, visible: [paneA: shown.id]) }
        // Hidden: pages 0 and 1 (6 rows) and page 2, pane A's last hidden page, which is not counted.
        #expect(pages[0].isReleased)
        #expect(!pages[1].isReleased && !pages[2].isReleased && !pages[3].isReleased)
        #expect(pages[0].resultCount == 3)
        #expect(pages[0].queryText == "x")

        // Moving a shown page to another pane interrupts it but does not hide it.
        pages[3].beginScan(UUID(), waiting: false)
        store.synchronize(referenced: all, visible: [paneB: pages[3].id])
        #expect(pages[3].phase == .finished(.interrupted(unreadableFolders: 0)))
        #expect(!pages[3].isReleased)
        // Pane B hides it; pane A's last hidden page is still page 2, so page 1 is the only one counted.
        store.synchronize(referenced: all, visible: [:])
        #expect(!pages[1].isReleased)
    }

    @Test func onePageOverTheLimitIsReleasedOnceItIsNoLongerTheLastHidden() throws {
        let store = PaneSearchPageStore(hiddenRowLimit: 2)
        let big = try page(store, rows: 5)
        let small = try page(store, rows: 1)
        let all: Set = [big.id, small.id]
        store.synchronize(referenced: all, visible: [paneA: big.id])
        store.synchronize(referenced: all, visible: [:])
        #expect(!big.isReleased)
        store.synchronize(referenced: all, visible: [paneA: small.id])
        store.synchronize(referenced: all, visible: [:])
        #expect(big.isReleased)
        #expect(!small.isReleased)
    }

    @Test func unreferencedPagesAreDroppedAndHiddenScansAreInterrupted() throws {
        let store = PaneSearchPageStore()
        let shown = try #require(store.create(root: root, bookmark: nil, showsHiddenFiles: false, query: "x"))
        shown.beginScan(UUID(), waiting: false)
        store.synchronize(referenced: [shown.id], visible: [paneA: shown.id])
        #expect(shown.phase == .scanning)
        store.synchronize(referenced: [shown.id], visible: [:])
        #expect(shown.phase == .finished(.interrupted(unreadableFolders: 0)))
        store.synchronize(referenced: [], visible: [:])
        #expect(store.page(shown.id) == nil)
    }
}
