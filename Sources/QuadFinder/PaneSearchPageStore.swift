import Foundation
import SwiftUI

/// One search: its conditions and results, kept as one point in a tab's history.
/// Only the page publishes result changes, so a batch does not redraw the whole workspace.
@MainActor
final class PaneSearchPage: ObservableObject {
    enum Phase: Equatable {
        case waiting, scanning, finished(PaneFileSearchCompletion)
    }

    let id = PaneSearchPageID()
    let root: URL
    let bookmark: Data?
    let showsHiddenFiles: Bool
    let queryText: String
    private let query: PaneFileSearchQuery

    @Published private(set) var phase = Phase.waiting
    /// Arrival order. `order` maps display position to an index in `results`.
    /// Not `@Published`: its setter copies the whole array on every appended batch.
    /// Every mutation is accompanied by a published change or an explicit `objectWillChange.send()`.
    private(set) var results: [PaneFileSearchResult] = []
    private(set) var order: [Int] = []
    /// The rows were dropped to stay within the hidden-row limit; the conditions remain.
    @Published private(set) var isReleased = false
    private var releasedCount = 0
    @Published private(set) var sort: PaneSearchSort?
    /// Index into `results`, which only grows during one scan.
    @Published var selection: Int?
    @Published private(set) var actionIssue: PaneFileSearchResult.Validation?
    @Published private(set) var isCheckingResult = false

    /// Set by the store while the page is out of view; smaller means hidden earlier.
    fileprivate(set) var hiddenOrder: Int?
    /// The runner that scans the page, and the scan whose results it accepts.
    weak var runner: PaneFileSearchModel?
    private(set) var scanID: UUID?
    private var interruptedScanID: UUID?
    private var actionID = UUID()
    /// The background sort whose result may still replace `order`.
    private var sortID: UUID?

    init?(root: URL, bookmark: Data?, showsHiddenFiles: Bool, query: String) {
        guard let parsed = PaneFileSearchQuery(query) else { return nil }
        self.root = root.standardizedFileURL
        self.bookmark = bookmark
        self.showsHiddenFiles = showsHiddenFiles
        queryText = query
        self.query = parsed
    }

    var isRunning: Bool { phase == .waiting || phase == .scanning }
    var resultCount: Int { isReleased ? releasedCount : results.count }

    func request() -> PaneFileSearchRequest {
        .init(root: root, query: query, showsHiddenFiles: showsHiddenFiles, bookmark: bookmark)
    }

    /// Clears the rows for scan `id`. Results of any earlier scan are ignored from now on.
    func beginScan(_ id: UUID, waiting: Bool) {
        invalidateActions()
        scanID = id
        interruptedScanID = nil
        sortID = nil
        objectWillChange.send()
        results.removeAll()
        order.removeAll()
        isReleased = false
        releasedCount = 0
        selection = nil
        phase = waiting ? .waiting : .scanning
    }

    func markScanning(_ id: UUID) {
        if scanID == id { phase = .scanning }
    }

    func append(_ batch: [PaneFileSearchResult], scan id: UUID) {
        guard scanID == id else { return }
        objectWillChange.send()
        let new = Array(results.count..<(results.count + batch.count))
        results.append(contentsOf: batch)
        if let sort, sortID == nil { order = sort.merged(order, with: new, in: results) } else { order.append(contentsOf: new) }
    }

    func finish(_ completion: PaneFileSearchCompletion, scan id: UUID) {
        if scanID == id {
            scanID = nil
            phase = .finished(completion)
        } else if interruptedScanID == id, case .interrupted = completion {
            // The scanner's unreadable-folder count replaces the 0 shown at the interruption.
            interruptedScanID = nil
            phase = .finished(completion)
        }
    }

    /// Stops the scan or the waiting request. Rows already shown stay and can be acted on.
    func interrupt() {
        guard isRunning else { return }
        runner?.drop(self)
        interruptedScanID = phase == .scanning ? scanID : nil
        scanID = nil
        phase = .finished(.interrupted(unreadableFolders: 0))
    }

    /// The page went out of view or changed pane: stop scanning and forget pending actions.
    func leave() {
        interrupt()
        invalidateActions()
    }

    fileprivate func release() {
        guard !isReleased else { return }
        objectWillChange.send()
        releasedCount = results.count
        results = []
        order = []
        sortID = nil
        selection = nil
        isReleased = true
    }

    /// Sorts off the main actor. Until it finishes the previous order stays on screen
    /// and new rows are appended to it; they are merged into the sorted order at the end.
    func setSort(_ sort: PaneSearchSort?) {
        self.sort = sort
        guard let sort, !results.isEmpty else {
            sortID = nil
            order = Array(results.indices)
            return
        }
        let id = UUID()
        sortID = id
        let rows = results
        Task {
            let sorted = await Task.detached(priority: .userInitiated) { sort.sorted(Array(rows.indices), in: rows) }.value
            guard sortID == id else { return }
            sortID = nil
            objectWillChange.send()
            order = sort.merged(sorted, with: Array(rows.count..<results.count), in: results)
        }
    }

    /// Checks the item off the main actor, then performs only if the page has not been left meanwhile.
    func validate(_ result: PaneFileSearchResult, action: PaneFileSearchResult.Action,
                  perform: @escaping @MainActor (URL) -> Void) {
        guard !isCheckingResult else { return }
        let ticket = actionID
        let bookmark = bookmark
        isCheckingResult = true
        actionIssue = nil
        Task {
            let validation = await Task.detached(priority: .userInitiated) {
                await result.validate(action, bookmark: bookmark)
            }.value
            guard actionID == ticket else { return }
            isCheckingResult = false
            switch validation {
            case .verified(let url): perform(url)
            case .changed, .unverified: actionIssue = validation
            }
        }
    }

    private func invalidateActions() {
        actionID = UUID()
        actionIssue = nil
        isCheckingResult = false
    }
}

/// Owns every search page referenced from a tab's history and frees rows of hidden pages
/// beyond a row limit, oldest hidden first.
@MainActor
final class PaneSearchPageStore {
    /// About 200 MB at the measured 4 KB per row with 200-character paths (design, "測定").
    static let defaultHiddenRowLimit = 50_000

    let hiddenRowLimit: Int
    private var pages: [PaneSearchPageID: PaneSearchPage] = [:]
    private var visible: [UUID: PaneSearchPageID] = [:]
    /// Per pane, the page hidden most recently. It is not counted against the limit,
    /// so one "results → folder → Back" round trip never loses the results.
    private var lastHidden: [UUID: PaneSearchPageID] = [:]
    private var hiddenCounter = 0

    init(hiddenRowLimit: Int = defaultHiddenRowLimit) { self.hiddenRowLimit = hiddenRowLimit }

    func create(root: URL, bookmark: Data?, showsHiddenFiles: Bool, query: String) -> PaneSearchPage? {
        guard let page = PaneSearchPage(root: root, bookmark: bookmark, showsHiddenFiles: showsHiddenFiles, query: query)
        else { return nil }
        pages[page.id] = page
        return page
    }

    func page(_ id: PaneSearchPageID) -> PaneSearchPage? { pages[id] }

    /// Called after every workspace change. `visible` maps each pane to the page its active tab shows.
    func synchronize(referenced: Set<PaneSearchPageID>, visible newVisible: [UUID: PaneSearchPageID]) {
        for (id, page) in pages where !referenced.contains(id) {
            page.leave()
            pages[id] = nil
        }
        let newPane = Dictionary(newVisible.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for (pane, id) in visible where newPane[id] != pane {
            guard let page = pages[id] else { continue }
            page.leave()
            if newPane[id] == nil {
                hiddenCounter += 1
                page.hiddenOrder = hiddenCounter
                lastHidden[pane] = id
            }
        }
        for id in newPane.keys { pages[id]?.hiddenOrder = nil }
        lastHidden = lastHidden.filter { pages[$0.value] != nil }
        visible = newVisible
        enforceLimit()
    }

    private func enforceLimit() {
        let kept = Set(lastHidden.values)
        let candidates = pages.values
            .filter { $0.hiddenOrder != nil && !$0.isReleased && !kept.contains($0.id) }
            .sorted { $0.hiddenOrder! < $1.hiddenOrder! }
        var total = candidates.reduce(0) { $0 + $1.results.count }
        for page in candidates where total > hiddenRowLimit {
            total -= page.results.count
            page.release()
        }
    }
}
