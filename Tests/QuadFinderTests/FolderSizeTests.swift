import Foundation
import Darwin
import Testing
@testable import QuadFinder

@Suite("Folder size calculation")
struct FolderSizeTests {
    @Test @MainActor func getInfoTotalsFilesAndDeepFolderContentsOnlyOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let nested = folder.appendingPathComponent("Example.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let deepFile = nested.appendingPathComponent("payload")
        let looseFile = root.appendingPathComponent("loose.txt")
        try Data(repeating: 1, count: 100).write(to: deepFile)
        try Data(repeating: 2, count: 25).write(to: folder.appendingPathComponent(".hidden"))
        try Data(repeating: 3, count: 60).write(to: looseFile)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: root)

        let model = GetInfoModel()
        model.load(urls: [deepFile, looseFile, folder, nested])
        await model.waitForLoad()
        #expect(model.items.count == 4)
        #expect(model.items.filter(\.isDirectory).allSatisfy { $0.size == nil })
        model.calculateFolderSize()
        await model.waitForFolderSize()
        #expect(model.folderSize?.logicalBytes == 185)
        #expect(model.folderSize?.errorCount == 0)
        #expect(model.individualFolderSizes[folder]?.logicalBytes == 125)
        #expect(model.individualFolderSizes[nested]?.logicalBytes == 100)

        try Data(repeating: 4, count: 107).write(to: deepFile)
        model.calculateFolderSize()
        await model.waitForFolderSize()
        #expect(model.folderSize?.logicalBytes == 192)
        #expect(model.individualFolderSizes[folder]?.logicalBytes == 132)
        #expect(model.individualFolderSizes[nested]?.logicalBytes == 107)
    }

    @Test func missingRootIsReportedAsAReadErrorRatherThanZeroBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = try await FolderSizeCalculator().calculate(urls: [root], useCache: false)
        #expect(result.logicalBytes == 0)
        #expect(result.errorCount == 1)
    }

    @Test(.enabled(if: geteuid() != 0))
    func unreadableSubfolderReportsPartialTotal() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let blocked = root.appendingPathComponent("blocked", isDirectory: true)
        try manager.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            try? manager.removeItem(at: root)
        }
        try Data(repeating: 1, count: 100).write(to: blocked.appendingPathComponent("omitted"))
        try Data(repeating: 2, count: 60).write(to: root.appendingPathComponent("readable"))
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        let result = try await FolderSizeCalculator().calculate(urls: [root], useCache: false)
        #expect(result.logicalBytes == 60)
        #expect(result.errorCount == 1)
    }

    @Test func nestedFilesCountLogicalBytesWithoutFollowingSymlink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 123).write(to: root.appendingPathComponent("a"))
        try Data(repeating: 2, count: 77).write(to: nested.appendingPathComponent("b"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("cycle"), withDestinationURL: root)

        let result = try await FolderSizeCalculator().calculate(urls: [root])
        #expect(result.logicalBytes == 200)
        #expect(result.itemCount >= 3)
        #expect(result.errorCount == 0)
    }

    @Test func cancellationIsObserved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<30 { try Data([1]).write(to: root.appendingPathComponent("\(index)")) }
        let task = Task {
            try await FolderSizeCalculator().calculate(urls: [root], useCache: false, progress: { progress in
                if progress.itemCount > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func largeFolderCoalescesProgressAndReportsExactFinalCount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<2_000 {
            FileManager.default.createFile(atPath: root.appendingPathComponent("\(index)").path,
                                           contents: Data([1]))
        }
        let updates = ProgressRecorder()
        let result = try await FolderSizeCalculator().calculate(urls: [root], useCache: false, progress: { value in
            await updates.append(value)
        })
        let recorded = await updates.values
        #expect(result.itemCount == 2_000)
        #expect(recorded.last?.itemCount == result.itemCount)
        #expect(recorded.count < 20)
        #expect(zip(recorded, recorded.dropFirst()).allSatisfy { pair in
            pair.0.itemCount <= pair.1.itemCount
        })
    }

    @Test func progressUsesHalfSecondThrottleWithImmediateEndpoints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<12 { FileManager.default.createFile(atPath: root.appendingPathComponent("\(index)").path, contents: Data([1])) }
        let fake = FakeElapsedTime(step: .milliseconds(100))
        let updates = ProgressRecorder()
        let result = try await FolderSizeCalculator().calculate(urls: [root], useCache: false, elapsedTime: { fake.next() }) { await updates.append($0) }
        let recorded = await updates.values
        #expect(recorded.first?.itemCount == 0)
        #expect(recorded.last?.itemCount == result.itemCount)
        #expect(recorded.count == 4)
    }

    @Test func immediateRepeatUsesCachedResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 42).write(to: root.appendingPathComponent("file"))
        let calculator = FolderSizeCalculator()
        let first = try await calculator.calculate(urls: [root])
        let updates = ProgressRecorder()
        let second = try await calculator.calculate(urls: [root], progress: { await updates.append($0) })
        #expect(second == first)
        let cachedUpdates = await updates.values
        #expect(cachedUpdates.count == 1)
        #expect(cachedUpdates.first?.isCached == true)
    }

    @Test func directoryChangeInvalidatesCachedAncestorForDeepMutation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("a/b", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("file")
        try Data(repeating: 1, count: 10).write(to: file)
        let calculator = FolderSizeCalculator()
        #expect(try await calculator.calculate(urls: [root]).logicalBytes == 10)

        try Data(repeating: 2, count: 99).write(to: file)
        await FolderSizeCalculator.invalidate(url: nested)
        let updates = ProgressRecorder()
        let refreshed = try await calculator.calculate(urls: [root], progress: { await updates.append($0) })
        #expect(refreshed.logicalBytes == 99)
        #expect(await updates.values.last?.isCached == false)
    }
}

private final class FakeElapsedTime: @unchecked Sendable {
    private let lock = NSLock(); private var value: Duration = .zero; private let step: Duration
    init(step: Duration) { self.step = step }
    func next() -> Duration { lock.lock(); defer { lock.unlock() }; let result = value; value += step; return result }
}

private actor ProgressRecorder {
    private(set) var values: [FolderSizeProgress] = []
    func append(_ value: FolderSizeProgress) { values.append(value) }
}
