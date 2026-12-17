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

@Suite struct GitMenuModelTests {
    private let root = URL(fileURLWithPath: "/repo", isDirectory: true)

    private func status(_ states: [String: GitFileState]) -> GitRepositoryStatus {
        GitRepositoryStatus(root: root, branch: "main", states: states)
    }

    @Test func outsideARepositoryOnlyCreateAndClone() {
        let model = GitMenuModel.make(repository: false, status: nil, targets: [])
        #expect(model.topLevel.isEmpty)
        #expect(model.submenu == [[.createRepository, .clone]])
    }

    @Test func itemsThatDoNotApplyAreLeftOut() {
        let clean = GitMenuModel.make(repository: true, status: status([:]), targets: [root.appendingPathComponent("a.txt")])
        #expect(clean.topLevel == [.commit])
        #expect(clean.submenu == [[.pull, .fetch, .push], [.log, .switchBranch, .createBranch]])
        #expect(clean.title(.commit) == "Git コミット…（main）")

        let modified = GitMenuModel.make(repository: true, status: status(["a.txt": .modified, "n.txt": .untracked]),
                                         targets: [root.appendingPathComponent("a.txt"), root.appendingPathComponent("n.txt")])
        #expect(modified.topLevel == [.commit]) // two files: no single-file diff
        #expect(modified.submenu[1] == [.add, .revert])

        let single = GitMenuModel.make(repository: true, status: status(["a.txt": .modified]),
                                       targets: [root.appendingPathComponent("a.txt")])
        #expect(single.topLevel == [.commit, .diff])
    }

    @Test func logRecordsAreSplitOnTheSeparators() {
        let text = "h1\u{1f}s1\u{1f}A\u{1f}2026-12-18 10:00\u{1f}first\u{1e}\nh2\u{1f}s2\u{1f}B\u{1f}2026-12-18 11:00\u{1f}second: x\u{1e}\n"
        let commits = GitLogModel.parse(text)
        #expect(commits.map(\.short) == ["s1", "s2"])
        #expect(commits[1].subject == "second: x")
    }

    @Test func remoteBranchesSwitchToTheirLocalName() {
        #expect(GitBranchCommand.switching(to: "origin/feature/x", remotes: ["origin"]) == ["switch", "--", "feature/x"])
        #expect(GitBranchCommand.switching(to: "feature/x", remotes: ["origin"]) == ["switch", "--", "feature/x"])
    }
}

@Suite struct GitWriteTests {
    @Test @MainActor func commitTakesOnlyTheCheckedPathsAndRevertRestoresFromHead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitService(executable: GitService.defaultExecutable)
        let identity = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
        _ = try await git.run(["init", "-q", "-b", "main"], in: root)
        _ = try await git.run(identity + ["commit", "-q", "--allow-empty", "-m", "base"], in: root)
        try Data("a\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: root.appendingPathComponent("b.txt"))

        // `git commit` needs an identity; give the repository one so the model can commit.
        _ = try await git.run(["config", "user.name", "Test"], in: root)
        _ = try await git.run(["config", "user.email", "test@example.invalid"], in: root)
        let model = GitCommitModel(root: root, preselected: [root.appendingPathComponent("a.txt")], git: git)
        await model.load()
        #expect(model.changes.map(\.included) == [true, false]) // a.txt selected, b.txt untracked
        model.message = "add a"
        #expect(await model.commit())
        let after = try await git.status(of: root)
        #expect(after.states == ["b.txt": .untracked])

        try Data("changed\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        let plan = GitRevertPlan(status: try await git.status(of: root), targets: [root.appendingPathComponent("a.txt")])
        #expect(plan.restored == ["a.txt"])
        try await plan.perform(with: git)
        #expect(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8) == "a\n")
    }
}

@Suite struct GitWorkTreeRootTests {
    @Test func findsTheGitEntryAboveAndStopsAtTheVolumeRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nested = root.appendingPathComponent("a/b", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(GitStatusStore.workTreeRoot(for: nested) == nil)
        try Data().write(to: root.appendingPathComponent(".git")) // a worktree's .git is a file
        #expect(GitStatusStore.workTreeRoot(for: nested.appendingPathComponent("file.txt"))?.path == root.standardizedFileURL.path)
    }
}
