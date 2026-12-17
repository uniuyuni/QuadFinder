import Foundation
import Testing
@testable import QuadFinder

@Suite struct GitServiceTests {
    private func makeRepository() async throws -> (GitService, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let git = GitService(executable: GitService.defaultExecutable)
        _ = try await git.run(["init", "-q", "-b", "main"], in: root)
        try Data("one\n".utf8).write(to: root.appendingPathComponent("tracked.txt"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data("two\n".utf8).write(to: root.appendingPathComponent("sub/inner.txt"))
        _ = try await git.run(["add", "."], in: root)
        _ = try await git.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                               "commit", "-q", "-m", "first"], in: root)
        return (git, root)
    }

    @Test func statusReportsBranchAndEachKindOfChange() async throws {
        let (git, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("changed\n".utf8).write(to: root.appendingPathComponent("sub/inner.txt"))
        try Data("new\n".utf8).write(to: root.appendingPathComponent("new file.txt"))
        try Data("staged\n".utf8).write(to: root.appendingPathComponent("staged.txt"))
        _ = try await git.run(["add", "--", "staged.txt"], in: root)
        _ = try await git.run(["mv", "tracked.txt", "moved.txt"], in: root)

        // The pane may spell the folder differently (/var vs /private/var); the root is found anyway.
        let found = try #require(await git.repositoryRoot(for: root.appendingPathComponent("sub")))
        let status = try await git.status(of: found)
        #expect(status.branch == "main")
        #expect(status.state(for: root.appendingPathComponent("sub/inner.txt")) == .modified)
        #expect(status.state(for: root.appendingPathComponent("sub")) == .modified)
        #expect(status.state(for: root.appendingPathComponent("new file.txt")) == .untracked)
        #expect(status.state(for: root.appendingPathComponent("staged.txt")) == .added)
        #expect(status.state(for: root.appendingPathComponent("moved.txt")) == .renamed)
        #expect(status.state(for: root) == .modified)
    }

    @Test func outsideARepositoryThereIsNoRoot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await GitService(executable: GitService.defaultExecutable).repositoryRoot(for: folder) == nil)
    }

    @Test func failuresCarryGitsMessage() async throws {
        let (git, root) = try await makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: GitError.self) { try await git.run(["checkout", "-q", "no-such-branch"], in: root) }
    }
}
