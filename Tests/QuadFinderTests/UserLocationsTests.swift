import Foundation
import Testing
@testable import QuadFinder

@Suite struct UserLocationsTests {
    @Test @MainActor func testsWriteOnlyToATemporaryFolder() throws {
        let root = try #require(UserLocations.testRoot)
        #expect(root.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        #expect(FileWorkspacePersistence().fileURL.path.hasPrefix(root.path))
        #expect(PaneSetStore().directoryURL.path.hasPrefix(root.path))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("kept".utf8).write(to: file)
        let trashed = try #require(try UserLocations.trashItem(at: file))
        #expect(trashed.path.hasPrefix(root.path))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: trashed) == Data("kept".utf8))
    }

    #if compiler(>=6.2) // Exit tests need Swift 6.2; the body runs in a child process that can be seen to end.
    @Test(.timeLimit(.minutes(1))) func theTemporaryFolderIsRemovedWhenTheTestProcessEnds() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let root = try #require(UserLocations.testRoot)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            print(root.path)
            exit(0)
        }
        let output = String(decoding: try #require(result).standardOutputContent, as: UTF8.self)
        let path = try #require(output.split(separator: "\n").last { $0.contains("QuadFinderTests-") })
        #expect(!FileManager.default.fileExists(atPath: String(path)))
    }
    #endif
}
