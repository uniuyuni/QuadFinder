import Foundation
import XCTest
@testable import QuadFinder

final class DiskUsagePreviewCacheTests: XCTestCase {
    @MainActor
    private func fixture(_ body: (DiskUsageScope, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try DiskUsageScope(root: root, name: "Fixture")
        try await body(scope, root.appendingPathComponent("cache", isDirectory: true))
    }

    @MainActor
    func testPreviousValuesSurviveReopenAndRejectReplacedFolder() async throws {
        try await fixture { scope, directory in
            let key = try XCTUnwrap(DiskUsagePreviewKey(scope))
            let folder = scope.root.appendingPathComponent("Photos", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            func current() throws -> DiskUsageEntry {
                try XCTUnwrap(DiskUsageInventory.entries(in: scope.root, scope: scope).first { $0.name == "Photos" })
            }
            let row = DiskUsagePreview(identity: try XCTUnwrap(current().metadata).object,
                                       measuredAt: Date(), size: DiskUsageSize(allocated: 12_288, measured: 1))
            let writer = DiskUsagePreviewCache(directory: directory, availableCapacity: { _ in 100_000_000 })
            writer.save([key: [folder.path: row]])
            _ = await writer.load(for: [key])

            let reader = DiskUsagePreviewCache(directory: directory)
            let loaded = await reader.load(for: [key])
            XCTAssertEqual(DiskUsagePreviewCache.matching(try current(), in: loaded), row)

            try FileManager.default.moveItem(at: folder, to: scope.root.appendingPathComponent("Original"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            XCTAssertNil(DiskUsagePreviewCache.matching(try current(), in: loaded))
        }
    }

    @MainActor
    func testLowSpaceLeavesPreviousArchiveIntactAndCorruptArchiveIsEmpty() async throws {
        try await fixture { scope, directory in
            let key = try XCTUnwrap(DiskUsagePreviewKey(scope))
            let old = DiskUsagePreview(identity: scope.rootObject, measuredAt: Date(timeIntervalSince1970: 100),
                                       size: DiskUsageSize(allocated: 4096, measured: 1))
            let writer = DiskUsagePreviewCache(directory: directory, availableCapacity: { _ in 100_000_000 })
            writer.save([key: [scope.root.path: old]])
            _ = await writer.load(for: [key])

            let limited = DiskUsagePreviewCache(directory: directory, availableCapacity: { _ in 0 })
            let newer = DiskUsagePreview(identity: scope.rootObject, measuredAt: Date(), size: DiskUsageSize())
            limited.save([key: [scope.root.path: newer]])
            _ = await limited.load(for: [key])
            let reopened = DiskUsagePreviewCache(directory: directory)
            let persisted = await reopened.load(for: [key])
            XCTAssertEqual(persisted[key]?[scope.root.path], old)

            try Data("invalid archive".utf8).write(to: directory.appendingPathComponent("previous.json"))
            let unreadable = DiskUsagePreviewCache(directory: directory)
            let empty = await unreadable.load(for: [key])
            XCTAssertTrue(empty.isEmpty)
        }
    }
}
