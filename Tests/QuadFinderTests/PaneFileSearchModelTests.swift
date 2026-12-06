import Foundation
import os
import Testing
@testable import QuadFinder

@MainActor
struct PaneFileSearchModelTests {
    @Test func cancelsImmediatelyAndKeepsOnlyTheLatestWaitingSearch() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("slow", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for path in ["old.txt", "obsolete.txt", "current.txt", "slow/old.txt"] {
            try Data().write(to: root.appendingPathComponent(path))
        }

        let entered = OSAllocatedUnfairLock(initialState: false)
        let rootReads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let scanner = PaneFileSearchScanner { directory, keys in
            if directory.lastPathComponent == "slow" {
                let shouldBlock = entered.withLock { entered in
                    if entered { return false }
                    entered = true
                    return true
                }
                if shouldBlock, release.wait(timeout: .now() + 8) == .timedOut {
                    throw CocoaError(.fileReadUnknown)
                }
            } else {
                rootReads.withLock { $0 += 1 }
            }
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        }
        defer { release.signal() }

        let pane = PaneState(currentURL: root)
        let model = PaneFileSearchModel(scanner: scanner)
        model.show(.init(pane))
        model.start("old", pane: pane)
        try await waitFor { entered.withLock { $0 } }
        #expect(model.results.map(\.relativePath) == ["old.txt"])

        model.cancel()
        #expect(model.phase == .finished(.interrupted(unreadableFolders: 0)))
        #expect(model.results.map(\.relativePath) == ["old.txt"])

        let secondPane = PaneState(currentURL: root)
        let independent = PaneFileSearchModel()
        independent.show(.init(secondPane))
        independent.start("current", pane: secondPane)
        try await waitFor { independent.phase == .finished(.complete) }
        #expect(independent.results.map(\.relativePath) == ["current.txt"])

        model.start("obsolete", pane: pane)
        #expect(model.phase == .waiting)
        model.start("current", pane: pane)
        #expect(model.phase == .waiting)
        #expect(model.results.isEmpty)
        #expect(rootReads.withLock { $0 } == 1)
        release.signal()
        try await waitFor { model.phase == .finished(.complete) }
        #expect(model.results.map(\.relativePath) == ["current.txt"])
        #expect(rootReads.withLock { $0 } == 2)
    }

    @Test func closingDropsAResultActionAndReportsUnverifiedResultsWhenStillOpen() async throws {
        let root = try makeSearchTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("result.txt"))
        let pane = PaneState(currentURL: root)
        let model = PaneFileSearchModel()
        model.show(.init(pane))
        model.start("result", pane: pane)
        try await waitFor { model.phase == .finished(.complete) }
        let result = try #require(model.results.first)
        let unverified = PaneFileSearchResult(url: result.url, parent: result.parent, relativePath: result.relativePath,
                                              fileIdentity: nil, parentIdentity: nil, isArchive: false)
        model.validate(unverified, action: .open, pane: pane) { _ in Issue.record("Unverified result acted on") }
        try await waitFor { !model.isCheckingResult }
        #expect(model.actionIssue == .unverified)

        model.validate(result, action: .open, pane: pane) { _ in Issue.record("Closed search acted on") }
        model.close()
        #expect(model.origin == nil)
        #expect(model.results.isEmpty)
        #expect(model.phase == .ready)
        #expect(model.actionIssue == nil)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}
