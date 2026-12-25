import Foundation
import os
import Testing
@testable import QuadFinder

@MainActor
struct PaneFileSearchModelTests {
    /// A scanner whose first read of a folder named "slow" blocks until released.
    private struct SlowScanner {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let rootReads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)

        var scanner: PaneFileSearchScanner {
            PaneFileSearchScanner { [entered, rootReads, release] directory, keys in
                if directory.lastPathComponent == "slow" {
                    let shouldBlock = entered.withLock { entered in
                        if entered { return false }
                        entered = true
                        return true
                    }
                    if shouldBlock, release.wait(timeout: .now() + 60) == .timedOut {
                        throw CocoaError(.fileReadUnknown)
                    }
                } else {
                    rootReads.withLock { $0 += 1 }
                }
                return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
            }
        }
    }

    private func makeTree() throws -> URL {
        let root = try makeSearchTestDirectory()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("slow", isDirectory: true),
                                                withIntermediateDirectories: false)
        for path in ["old.txt", "obsolete.txt", "current.txt", "slow/old.txt"] {
            try Data().write(to: root.appendingPathComponent(path))
        }
        return root
    }

    private func page(_ root: URL, _ query: String) throws -> PaneSearchPage {
        try #require(PaneSearchPage(root: root, bookmark: nil, showsHiddenFiles: false, query: query))
    }

    @Test func cancelsImmediatelyAndKeepsOnlyTheLatestWaitingSearch() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let slow = SlowScanner()
        defer { slow.release.signal() }

        let runner = PaneFileSearchModel(scanner: slow.scanner)
        let old = try page(root, "old")
        runner.start(old)
        try await waitFor { slow.entered.withLock { $0 } }
        #expect(old.results.map(\.relativePath) == ["old.txt"])

        old.interrupt()
        #expect(old.phase == .finished(.interrupted(unreadableFolders: 0)))
        #expect(old.results.map(\.relativePath) == ["old.txt"])

        let independent = try page(root, "current")
        PaneFileSearchModel().start(independent)
        try await waitFor { independent.phase == .finished(.complete) }
        #expect(independent.results.map(\.relativePath) == ["current.txt"])

        // The pane's runner is still in the OS read: a newer request replaces the waiting one.
        let obsolete = try page(root, "obsolete")
        runner.start(obsolete)
        #expect(obsolete.phase == .waiting)
        obsolete.interrupt()
        #expect(obsolete.phase == .finished(.interrupted(unreadableFolders: 0)))
        let current = try page(root, "current")
        runner.start(current)
        #expect(current.phase == .waiting)
        #expect(slow.rootReads.withLock { $0 } == 1)
        slow.release.signal()
        try await waitFor { current.phase == .finished(.complete) }
        #expect(current.results.map(\.relativePath) == ["current.txt"])
        #expect(obsolete.results.isEmpty)
        #expect(slow.rootReads.withLock { $0 } == 2)
        // The old scan's late completion keeps its rows and records the interruption.
        #expect(old.results.map(\.relativePath) == ["old.txt"])
        #expect(old.phase == .finished(.interrupted(unreadableFolders: 0)))
    }

    @Test func searchingTheSamePageAgainDropsTheEarlierScansRows() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let slow = SlowScanner()
        defer { slow.release.signal() }
        let runner = PaneFileSearchModel(scanner: slow.scanner)
        let target = try page(root, "old")
        runner.start(target)
        try await waitFor { slow.entered.withLock { $0 } }
        target.interrupt()
        runner.start(target)
        #expect(target.phase == .waiting)
        #expect(target.results.isEmpty)
        slow.release.signal()
        try await waitFor { target.phase == .finished(.complete) }
        // The second scan reads "slow" without blocking; the first scan's rows never reach the page.
        #expect(target.results.map(\.relativePath).sorted() == ["old.txt", "slow/old.txt"])
    }

    @Test func leavingDropsAResultActionAndUnverifiedResultsReportAnIssue() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("result.txt"))
        let target = try page(root, "result")
        PaneFileSearchModel().start(target)
        try await waitFor { target.phase == .finished(.complete) }
        let result = try #require(target.results.first)
        let unverified = PaneFileSearchResult(url: result.url, parent: result.parent, relativePath: result.relativePath,
                                              fileIdentity: nil, parentIdentity: nil, isArchive: false)
        target.validate(unverified, action: .open) { _ in Issue.record("Unverified result acted on") }
        try await waitFor { !target.isCheckingResult }
        #expect(target.actionIssue == .unverified)

        target.validate(result, action: .open) { _ in Issue.record("Left page acted on") }
        target.leave()
        #expect(!target.isCheckingResult)
        #expect(target.actionIssue == nil)
        // Results stay for Back; the stale check finishes without acting.
        #expect(target.results.count == 1)
        try await Task.sleep(for: .milliseconds(100))
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}
