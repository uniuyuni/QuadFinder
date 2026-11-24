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
}
