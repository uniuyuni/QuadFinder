import SwiftUI

@MainActor
final class PaneFileSearchModel: ObservableObject {
    enum Phase: Equatable {
        case ready, waiting, scanning, finished(PaneFileSearchCompletion)
    }

    @Published private(set) var phase = Phase.ready
    /// Arrival order. `order` maps display position to an index in `results`.
    /// Not `@Published`: its setter copies the whole array on every appended batch.
    /// Every mutation is accompanied by a published change or an explicit `objectWillChange.send()`.
    private(set) var results: [PaneFileSearchResult] = []
    private(set) var order: [Int] = []
    @Published private(set) var sort: PaneSearchSort?
    @Published private(set) var actionIssue: PaneFileSearchResult.Validation?
    @Published private(set) var isCheckingResult = false
    private(set) var origin: PaneFileSearchOrigin?
    private let scanner: PaneFileSearchScanner
    private var running: Task<Void, Never>?
    private var waiting: PaneFileSearchRequest?
    private var currentID: UUID?
    private var cancelledID: UUID?
    private var lastInput: String?
    private var actionID = UUID()
    /// The background sort whose result may still replace `order`.
    private var sortID: UUID?
    var onIdle: (() -> Void)?
    var isIdle: Bool { running == nil }

    init(scanner: PaneFileSearchScanner = .init()) { self.scanner = scanner }

    func show(_ origin: PaneFileSearchOrigin) {
        close()
        self.origin = origin
    }

    func start(_ input: String, pane: PaneState) {
        guard let origin, origin == PaneFileSearchOrigin(pane), let query = PaneFileSearchQuery(input) else { return }
        let request = PaneFileSearchRequest(origin: origin, query: query,
                                            showsHiddenFiles: pane.showsHiddenFiles, bookmark: pane.accessBookmark)
        invalidate()
        currentID = request.id
        lastInput = input
        sortID = nil
        results.removeAll()
        order.removeAll()
        if running == nil {
            run(request)
        } else {
            waiting = request
            phase = .waiting
        }
    }

    /// Runs the last query again, e.g. from the interruption row.
    func retry(pane: PaneState) {
        if let lastInput { start(lastInput, pane: pane) }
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

    func cancel() {
        guard phase == .waiting || phase == .scanning else { return }
        let id = currentID
        invalidate()
        // Already displayed rows are still useful and can be acted on.
        // The scanner's unreadable-folder count replaces the 0 when it returns.
        cancelledID = id
        currentID = UUID()
        phase = .finished(.interrupted(unreadableFolders: 0))
    }

    func close() {
        invalidate()
        origin = nil
        sortID = nil
        results.removeAll()
        order.removeAll()
        sort = nil
        phase = .ready
    }

    private func invalidate() {
        currentID = nil
        cancelledID = nil
        waiting = nil
        running?.cancel()
        actionID = UUID()
        actionIssue = nil
        isCheckingResult = false
    }

    private func run(_ request: PaneFileSearchRequest) {
        phase = .scanning
        running = Task {
            let completion = await scanner.scan(request) { [weak self] batch in
                guard let self, currentID == request.id else { return }
                objectWillChange.send()
                let new = Array(results.count..<(results.count + batch.count))
                results.append(contentsOf: batch)
                if let sort, sortID == nil { order = sort.merged(order, with: new, in: results) } else { order.append(contentsOf: new) }
            }
            if currentID == request.id { phase = .finished(completion) }
            else if cancelledID == request.id, case .interrupted = completion { phase = .finished(completion) }
            running = nil
            if let next = waiting {
                waiting = nil
                run(next)
            } else {
                onIdle?()
            }
        }
    }

    func validate(_ result: PaneFileSearchResult, action: PaneFileSearchResult.Action, pane: PaneState,
                  perform: @escaping @MainActor (URL) -> Void) {
        guard let origin, origin == PaneFileSearchOrigin(pane), let currentID, !isCheckingResult else { return }
        let ticket = actionID
        let bookmark = pane.accessBookmark
        isCheckingResult = true
        actionIssue = nil
        Task {
            let validation = await Task.detached(priority: .userInitiated) {
                await result.validate(action, bookmark: bookmark)
            }.value
            guard self.currentID == currentID, actionID == ticket, self.origin == origin else { return }
            isCheckingResult = false
            switch validation {
            case .verified(let url): perform(url)
            case .changed, .unverified: actionIssue = validation
            }
        }
    }
}
