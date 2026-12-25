import Foundation

/// The places outside the folders being browsed where QuadFinder writes: Application Support and the Trash.
/// The app uses the user's own. A test process (XCTest is loaded only there) gets a temporary folder instead,
/// so that running the tests leaves the user's data and Trash alone. The folder is removed when the test process ends.
enum UserLocations {
    static let testRoot: URL? = {
        guard NSClassFromString("XCTestCase") != nil else { return nil }
        atexit {
            if let root = UserLocations.testRoot { try? FileManager.default.removeItem(at: root) }
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("QuadFinderTests-\(UUID().uuidString)", isDirectory: true)
    }()

    static var applicationSupport: URL? {
        testRoot?.appendingPathComponent("Application Support", isDirectory: true)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    /// Returns where the item went. Never deletes it: a failure to move is thrown.
    static func trashItem(at url: URL) throws -> URL? {
        let fileManager = FileManager.default
        guard let testRoot else {
            var result: NSURL?
            try fileManager.trashItem(at: url, resultingItemURL: &result)
            return result as URL?
        }
        let folder = testRoot.appendingPathComponent(".Trash/\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        try fileManager.moveItem(at: url, to: destination)
        return destination
    }
}
