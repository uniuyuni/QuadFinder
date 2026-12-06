import Foundation

/// Runs one pane's searches: at most one scan at a time and the latest waiting request.
/// A new request waits until the running scan returns from the OS read it is in.
@MainActor
final class PaneFileSearchModel {
    private let scanner: PaneFileSearchScanner
    private var running: (page: PaneSearchPage, task: Task<Void, Never>)?
    private var waiting: PaneSearchPage?

    init(scanner: PaneFileSearchScanner = .init()) { self.scanner = scanner }

    var isIdle: Bool { running == nil }

    /// Starts (or restarts) `page` with a new scan ID, so results of an earlier scan of it are ignored.
    func start(_ page: PaneSearchPage) {
        page.runner?.drop(page)
        page.runner = self
        let id = UUID()
        page.beginScan(id, waiting: running != nil)
        if running == nil { run(page, id) } else { waiting = page }
    }

    /// Forgets `page`'s waiting request, or cancels its running scan.
    func drop(_ page: PaneSearchPage) {
        if waiting === page { waiting = nil }
        if running?.page === page { running?.task.cancel() }
    }

    private func run(_ page: PaneSearchPage, _ id: UUID) {
        page.markScanning(id)
        let request = page.request()
        let task = Task { [scanner] in
            let completion = await scanner.scan(request) { [weak page] batch in page?.append(batch, scan: id) }
            page.finish(completion, scan: id)
            running = nil
            let next = waiting
            waiting = nil
            if let next, let nextID = next.scanID { run(next, nextID) }
        }
        running = (page, task)
    }
}
