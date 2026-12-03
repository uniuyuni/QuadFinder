import Foundation
import Darwin
import Testing
@testable import QuadFinder

struct ArchiveAndAccessTests {
    @Test func extractsZipBesideArchiveWithoutReplacingExistingFile() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let input = root.appendingPathComponent("sample.txt")
        let archive = root.appendingPathComponent("archive.zip")
        try Data("archived".utf8).write(to: input)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-j", archive.path, input.path]
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        try Data("existing".utf8).write(to: input)
        let quarantine = Array("0081;00000000;QuadFinderTests;".utf8)
        try #require(quarantine.withUnsafeBytes {
            setxattr(archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0)
        } == 0)

        let extracted = try await ArchiveExtractionService.extract(archive, bookmark: nil)
        #expect(extracted.lastPathComponent == "sample 2.txt")
        #expect(try Data(contentsOf: input) == Data("existing".utf8))
        #expect(try Data(contentsOf: extracted) == Data("archived".utf8))
        #expect(getxattr(extracted.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        #expect(Set(try manager.contentsOfDirectory(atPath: root.path)) == ["archive.zip", "sample.txt", "sample 2.txt"])
    }

    @Test func corruptArchivePublishesNoOutput() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let archive = root.appendingPathComponent("broken.zip")
        try Data("invalid archive".utf8).write(to: archive)

        await #expect(throws: CocoaError.self) {
            try await ArchiveExtractionService.extract(archive, bookmark: nil)
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path) == ["broken.zip"])
    }

    @Test func compressionRoundTripsMixedBranchesAndDoesNotOverwrite() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let left = root.appendingPathComponent("左", isDirectory: true)
        let right = root.appendingPathComponent("Package.app", isDirectory: true)
        try manager.createDirectory(at: left, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: right, withIntermediateDirectories: false)
        let leftFile = left.appendingPathComponent("-文 書.md")
        let rightFile = right.appendingPathComponent(leftFile.lastPathComponent)
        let link = right.appendingPathComponent("link")
        try Data("left".utf8).write(to: leftFile)
        try Data("right".utf8).write(to: rightFile)
        try manager.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        let existing = root.appendingPathComponent(L10n.tr("アーカイブ") + ".zip")
        try Data("existing".utf8).write(to: existing)

        let archive = try await ArchiveCompressionService.compress([leftFile, right, rightFile], paneRoot: root, bookmark: nil)
        #expect(archive.lastPathComponent == L10n.tr("アーカイブ") + " 2.zip")
        #expect(try String(contentsOf: existing, encoding: .utf8) == "existing")
        let extracted = try await ArchiveExtractionService.extract(archive, bookmark: nil)
        #expect(try String(contentsOf: extracted.appendingPathComponent("左").appendingPathComponent(leftFile.lastPathComponent),
                           encoding: .utf8) == "left")
        let extractedPackage = extracted.appendingPathComponent("Package.app")
        #expect(try String(contentsOf: extractedPackage.appendingPathComponent(rightFile.lastPathComponent), encoding: .utf8) == "right")
        #expect(try manager.destinationOfSymbolicLink(atPath: extractedPackage.appendingPathComponent("link").path) == "missing")
        #expect(try String(contentsOf: rightFile, encoding: .utf8) == "right")

        let single = try await ArchiveCompressionService.compress([rightFile, right], paneRoot: root, bookmark: nil)
        #expect(single.path == root.appendingPathComponent("Package.app.zip").path)
    }

    @Test func compressionDoesNotPublishWhenToolOmitsSpecialFile() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let pipe = folder.appendingPathComponent("pipe")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        await #expect(throws: CocoaError.self) {
            try await ArchiveCompressionService.compress([folder], paneRoot: root, bookmark: nil)
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path) == ["folder"])
        #expect(try manager.contentsOfDirectory(atPath: folder.path) == ["pipe"])
    }

    @Test func recognizesPermissionFailuresThroughTrashAndPartialOperationErrors() {
        let file = URL(fileURLWithPath: "/private/example.txt")
        let permission = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                              userInfo: [NSUnderlyingErrorKey: permission])
        let partial = PartialOperationFailure(outcome: .init(completedBytes: 0, completedItems: 1, resultingURLs: []),
                                              underlying: FinderActionError.trashFailed(file, wrapped))
        #expect(FileAccessFailure.isPermissionDenied(partial))
        #expect(FileAccessFailure.isPermissionDenied(CocoaError(.fileReadNoPermission)))
        #expect(!FileAccessFailure.isPermissionDenied(CocoaError(.fileWriteOutOfSpace)))
        #expect(!FileAccessFailure.isPermissionDenied(CocoaError(.fileNoSuchFile)))
    }

    @Test func simultaneousCompressionDoesNotArchiveAnotherJobsStaging() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let data = folder.appendingPathComponent("sample")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try Data(repeating: 10, count: 8 * 1024 * 1024).write(to: data)
        async let first = ArchiveCompressionService.compress([data], paneRoot: root, bookmark: nil)
        async let second = ArchiveCompressionService.compress([folder], paneRoot: root, bookmark: nil)
        let (_, archive) = try await (first, second)
        let extracted = try await ArchiveExtractionService.extract(archive, bookmark: nil)
        let entries = try manager.contentsOfDirectory(atPath: extracted.path)
        #expect(entries.contains("sample"))
        #expect(!entries.contains { $0.hasPrefix(".quadfinder-zip-") })
    }

    @Test func stageCleanupSurvivesMovingTheDestinationFolder() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let original = root.appendingPathComponent("original", isDirectory: true)
        let renamed = root.appendingPathComponent("renamed", isDirectory: true)
        try manager.createDirectory(at: original, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        #expect(throws: CocoaError(.fileWriteUnknown)) {
            try ArchiveCompressionService.withStaging(in: original) { stage, _ in
                try Data("partial archive".utf8).write(to: stage.appendingPathComponent("contents.zip"))
                try manager.moveItem(at: original, to: renamed)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        #expect(try manager.contentsOfDirectory(atPath: renamed.path).isEmpty)
    }

    @Test @MainActor func compressionRetriesRecognizedPermissionErrorsOnlyOnce() async throws {
        var attempts: [Data?] = []
        var requests = 0
        let bookmark = Data([1])
        let grant = Data([2])
        await #expect(throws: CocoaError(.fileReadNoPermission)) {
            try await ArchiveCompressionService.withAccessRetry(bookmark: bookmark) { _ in
                requests += 1
                return (grant, true)
            } attempt: {
                attempts.append($0)
                throw CocoaError(.fileReadNoPermission)
            }
        }
        #expect(attempts == [bookmark, grant])
        #expect(requests == 1)
        await #expect(throws: CocoaError(.fileWriteUnknown)) {
            try await ArchiveCompressionService.withAccessRetry(bookmark: bookmark) { _ in
                requests += 1
                return (grant, true)
            } attempt: { _ in throw CocoaError(.fileWriteUnknown) }
        }
        #expect(requests == 1)
    }
}
