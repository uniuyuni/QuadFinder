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

        // While a merge is in progress git refuses a commit limited to paths.
        _ = try await git.run(["switch", "-q", "-c", "side"], in: root)
        try Data("side\n".utf8).write(to: root.appendingPathComponent("s.txt"))
        _ = try await git.run(["add", "s.txt"], in: root)
        _ = try await git.run(["commit", "-q", "-m", "side"], in: root)
        _ = try await git.run(["switch", "-q", "main"], in: root)
        _ = try await git.run(["merge", "-q", "--no-ff", "--no-commit", "side"], in: root)
        let merging = GitCommitModel(root: root, preselected: [root.appendingPathComponent("s.txt")], git: git)
        await merging.load()
        merging.message = "merge side"
        #expect(await merging.commit())
        #expect(try await git.status(of: root).states == ["b.txt": .untracked])


        // During a merge a checked but unstaged edit is committed, and unchecked staged changes stop the commit.
        _ = try await git.run(["switch", "-q", "-c", "side2"], in: root)
        try Data("side2\n".utf8).write(to: root.appendingPathComponent("t.txt"))
        _ = try await git.run(["add", "t.txt"], in: root)
        _ = try await git.run(["commit", "-q", "-m", "side2"], in: root)
        _ = try await git.run(["switch", "-q", "main"], in: root)
        try Data("c\n".utf8).write(to: root.appendingPathComponent("c.txt"))
        _ = try await git.run(["add", "c.txt"], in: root)
        _ = try await git.run(["commit", "-q", "-m", "c"], in: root)
        _ = try await git.run(["merge", "-q", "--no-ff", "--no-commit", "side2"], in: root)
        try Data("edited\n".utf8).write(to: root.appendingPathComponent("c.txt"))
        let partial = GitCommitModel(root: root, preselected: [], git: git)
        await partial.load()
        for index in partial.changes.indices where partial.changes[index].path == "t.txt" { partial.changes[index].included = false }
        partial.message = "merge side2"
        #expect(await partial.commit() == false) // t.txt is staged by the merge but not checked
        #expect(partial.error?.contains("t.txt") == true)
        let all = GitCommitModel(root: root, preselected: [], git: git)
        await all.load()
        all.message = "merge side2"
        #expect(await all.commit())
        #expect(try await git.status(of: root).states == ["b.txt": .untracked]) // c.txt's edit was committed too

        // A conflicted file that is checked stops the commit: adding it would record the conflict markers as resolved.
        try Data("base\n".utf8).write(to: root.appendingPathComponent("k.txt"))
        _ = try await git.run(["add", "k.txt"], in: root)
        _ = try await git.run(["commit", "-q", "-m", "k"], in: root)
        _ = try await git.run(["switch", "-q", "-c", "side3"], in: root)
        try Data("theirs\n".utf8).write(to: root.appendingPathComponent("k.txt"))
        _ = try await git.run(["commit", "-q", "-am", "side3"], in: root)
        _ = try await git.run(["switch", "-q", "main"], in: root)
        try Data("ours\n".utf8).write(to: root.appendingPathComponent("k.txt"))
        _ = try await git.run(["commit", "-q", "-am", "ours"], in: root)
        #expect(try await git.run(["merge", "-q", "side3"], in: root, check: false).status != 0)
        let head = try await git.run(["rev-parse", "HEAD"], in: root).text
        let conflicting = GitCommitModel(root: root, preselected: [], git: git)
        await conflicting.load()
        #expect(conflicting.changes.first { $0.path == "k.txt" }?.state == .conflicted)
        conflicting.message = "merge side3"
        #expect(await conflicting.commit() == false)
        #expect(conflicting.error?.contains("k.txt") == true)
        #expect(try await git.run(["rev-parse", "HEAD"], in: root).text == head) // nothing was committed
        #expect(try await git.status(of: root).states["k.txt"] == .conflicted)   // and nothing was staged
        _ = try await git.run(["merge", "--abort"], in: root)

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

@Suite(.serialized) @MainActor struct GitStatusStoreTests {
    /// A folder under the temp folder with a fake `git` that logs each run and prints `body`'s output for `status`.
    private func makeFake(_ body: String) throws -> (folder: URL, git: GitService, log: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let log = folder.appendingPathComponent("runs.log")
        let script = folder.appendingPathComponent("fakegit")
        try Data("#!/bin/sh\necho run >> '\(log.path)'\n\(body)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (folder, GitService(executable: script), log)
    }

    private func runs(_ log: URL) -> Int {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    private func makeRepository(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true)
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<1200 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func everyRepositoryFolderInAListGetsItsBadge() async throws {
        let (folder, git, _) = try makeFake(#"printf '# branch.head main\0? new.txt\0'"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        let projects = folder.appendingPathComponent("projects", isDirectory: true)
        let a = projects.appendingPathComponent("repoA", isDirectory: true)
        let b = projects.appendingPathComponent("repoB", isDirectory: true)
        try makeRepository(a)
        try makeRepository(b)
        let store = GitStatusStore(git: git)
        _ = store.state(for: a)
        _ = store.state(for: b)
        await wait { store.state(for: a) != nil && store.state(for: b) != nil }
        #expect(store.state(for: a) == .untracked)
        #expect(store.state(for: b) == .untracked)
    }

    @Test func aPlainFileAskedFirstDoesNotHideTheRepositoryFolders() async throws {
        let (folder, git, _) = try makeFake(#"printf '# branch.head main\0? new.txt\0'"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        let projects = folder.appendingPathComponent("projects", isDirectory: true)
        let repo = projects.appendingPathComponent("repo", isDirectory: true)
        try makeRepository(repo)
        try Data().write(to: projects.appendingPathComponent("a.txt"))
        let store = GitStatusStore(git: git)
        #expect(store.state(for: projects.appendingPathComponent("a.txt")) == nil)
        _ = store.state(for: repo)
        await wait { store.state(for: repo) != nil }
        #expect(store.state(for: repo) == .untracked)
    }

    @Test func failingStatusIsNotRetriedWhileTheFolderIsRedrawn() async throws {
        let (folder, git, log) = try makeFake("exit 128")
        defer { try? FileManager.default.removeItem(at: folder) }
        let repo = folder.appendingPathComponent("repo", isDirectory: true)
        try makeRepository(repo)
        let file = repo.appendingPathComponent("a.txt")
        let store = GitStatusStore(git: git)
        // Like the table: every change of the store redraws, and a redraw asks each row again.
        let redraw = store.objectWillChange.sink { Task { @MainActor in _ = store.state(for: file) } }
        _ = store.state(for: file)
        await wait { runs(log) >= 1 }
        try await Task.sleep(for: .seconds(1)) // nothing to wait for: this is the time a retry would need to show
        withExtendedLifetime(redraw) { #expect(runs(log) == 1) }
    }

    @Test func aFailedRootIsAskedAgainOnlyAfterADirectoryChange() async throws {
        let (folder, git, log) = try makeFake("exit 128")
        defer { try? FileManager.default.removeItem(at: folder) }
        let repo = folder.appendingPathComponent("repo", isDirectory: true)
        try makeRepository(repo)
        let file = repo.appendingPathComponent("a.txt")
        let store = GitStatusStore(git: git)
        _ = store.state(for: file)
        await wait { runs(log) >= 1 }
        try await Task.sleep(for: .milliseconds(300))
        for _ in 0..<5 { _ = store.state(for: file) } // plain redraws, no change notification
        try await Task.sleep(for: .milliseconds(300))
        #expect(runs(log) == 1)
        // The change is repeated: one reported before the failure was recorded would not ask again.
        await wait {
            NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: FileURLIdentity.canonical(repo))
            _ = store.state(for: file)
            return runs(log) >= 2
        }
        #expect(runs(log) >= 2)
    }

    @Test func badgesRefreshForARepositoryOpenedThroughASymlink() async throws {
        let (folder, git, _) = try makeFake(#"printf '# branch.head main\0'; [ -e changed.flag ] && printf '1 .M N... 100644 100644 100644 a b a.txt\0'; exit 0"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("real", isDirectory: true)
        let repo = real.appendingPathComponent("repo", isDirectory: true)
        try makeRepository(repo)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let opened = link.appendingPathComponent("repo", isDirectory: true)
        let file = opened.appendingPathComponent("a.txt")
        try Data().write(to: repo.appendingPathComponent("a.txt"))
        let store = GitStatusStore(git: git)
        _ = store.state(for: file)
        await wait { !store.statuses.isEmpty }
        #expect(store.state(for: file) == .clean)
        try Data().write(to: repo.appendingPathComponent("changed.flag"))
        // The folder watcher reports the symlink-resolved folder.
        NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: FileURLIdentity.canonical(opened))
        await wait { store.state(for: file) == .modified }
        #expect(store.state(for: file) == .modified)
    }

    @Test func aRepositoryOpenUnderItsRealPathAndALinkRefreshesBoth() async throws {
        let (folder, git, _) = try makeFake(#"printf '# branch.head main\0'; [ -e changed.flag ] && printf '1 .M N... 100644 100644 100644 a b a.txt\0'; exit 0"#)
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("real", isDirectory: true)
        let repo = real.appendingPathComponent("repo", isDirectory: true)
        try makeRepository(repo)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try Data().write(to: repo.appendingPathComponent("a.txt"))
        let direct = repo.appendingPathComponent("a.txt")
        let linked = link.appendingPathComponent("repo", isDirectory: true).appendingPathComponent("a.txt")
        let store = GitStatusStore(git: git)
        _ = store.state(for: direct)
        _ = store.state(for: linked)
        await wait { store.statuses.count == 2 }
        #expect(store.statuses.count == 2) // one entry per spelling
        try Data().write(to: repo.appendingPathComponent("changed.flag"))
        NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: FileURLIdentity.canonical(repo))
        await wait { store.state(for: direct) == .modified && store.state(for: linked) == .modified }
        #expect(store.state(for: direct) == .modified)
        #expect(store.state(for: linked) == .modified)
    }
}

@Suite struct GitBranchAndStatusFixTests {
    @Test func localBranchesWithASlashAreSwitchedToByTheirFullName() {
        let list = GitBranchCommand.parse(refNames: """
            refs/heads/feature/local
            refs/heads/main
            refs/remotes/origin/HEAD
            refs/remotes/origin/feature/x
            refs/remotes/origin/main

            """)
        #expect(list.remotes == ["origin"])
        #expect(GitBranchCommand.switching(to: "feature/local", remotes: list.remotes) == ["switch", "--", "feature/local"])
        #expect(GitBranchCommand.switching(to: "origin/feature/x", remotes: list.remotes) == ["switch", "--", "feature/x"])
    }

    @Test func theRemoteHeadIsNotListedAsABranch() {
        let list = GitBranchCommand.parse(refNames: "refs/heads/main\nrefs/remotes/origin/HEAD\nrefs/remotes/origin/main\n")
        #expect(list.branches == ["main", "origin/main"])
    }

    @Test func filesInsideAnUntrackedFolderAreUntracked() {
        let root = URL(fileURLWithPath: "/tmp/quadfinder-untracked-root", isDirectory: true)
        let status = GitRepositoryStatus(root: root, branch: "main", states: ["newdir/": .untracked, "other.txt": .modified])
        #expect(status.state(for: root.appendingPathComponent("newdir/inner.txt")) == .untracked)
        #expect(status.state(for: root.appendingPathComponent("newdir/deeper/inner.txt")) == .untracked)
        #expect(status.state(for: root.appendingPathComponent("clean.txt")) == .clean)
        let menu = GitMenuModel.make(repository: true, status: status, targets: [root.appendingPathComponent("newdir/inner.txt")])
        #expect(menu.submenu.flatMap { $0 }.contains(.add))
    }
}

/// More gits at once than the machine has cores: 1.14.2 ran each git on Swift's shared thread pool and blocked its
/// thread, so a folder holding eight repositories (on eight cores) stopped every async job in the app for good.
@Suite(.serialized) @MainActor struct GitConcurrencyTests {
    private var many: Int { ProcessInfo.processInfo.activeProcessorCount * 3 }

    /// A fake `git` that takes `seconds` and then prints a clean status.
    private func makeSlowGit(seconds: Double) throws -> (folder: URL, git: GitService) {
        try makeFakeGit("sleep \(seconds)")
    }

    private func makeFakeGit(_ body: String) throws -> (folder: URL, git: GitService) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let script = folder.appendingPathComponent("fakegit")
        try Data("#!/bin/sh\n\(body)\nprintf '# branch.head main\\0'\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (folder, GitService(executable: script))
    }

    /// Polls on the main actor, which keeps running even when the shared pool is stuck.
    private func wait(upTo seconds: Double, _ condition: () -> Bool) async {
        let start = Date()
        while !condition(), Date().timeIntervalSince(start) < seconds { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func aFolderHoldingManyRepositoriesGetsEveryStatus() async throws {
        let (folder, git) = try makeSlowGit(seconds: 0.3)
        defer { try? FileManager.default.removeItem(at: folder) }
        var repositories: [URL] = []
        for index in 0..<many {
            let repository = folder.appendingPathComponent("repo\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
            repositories.append(repository)
        }
        let store = GitStatusStore(git: git)
        for repository in repositories { _ = store.state(for: repository) } // what a pane does for its rows
        await wait(upTo: 120) { store.statuses.count == many }
        #expect(store.statuses.count == many)
    }

    @Test func manyGitsStartedAtOnceAllFinish() async throws {
        let (folder, git) = try makeSlowGit(seconds: 0.3)
        defer { try? FileManager.default.removeItem(at: folder) }
        var finished = 0
        for _ in 0..<many {
            Task { if (try? await git.run(["status"], in: folder)) != nil { finished += 1 } }
        }
        await wait(upTo: 120) { finished == many }
        #expect(finished == many)
    }

    @Test func slowGitsDoNotHoldUpOtherBackgroundWork() async throws {
        // These gits run until the test lets them go (or give up after about 90 s, so that nothing hangs).
        let (folder, git) = try makeFakeGit("""
            echo run >> "$(dirname "$0")/started"
            i=0; while [ ! -e "$(dirname "$0")/release" ] && [ $i -lt 1800 ]; do sleep 0.05; i=$((i+1)); done
            """)
        defer { try? FileManager.default.removeItem(at: folder) }
        var finished = 0
        for _ in 0..<many { Task { _ = try? await git.run(["status"], in: folder); finished += 1 } }
        let started = folder.appendingPathComponent("started")
        await wait(upTo: 30) { // the gits are running now
            (try? String(contentsOf: started, encoding: .utf8))?.split(separator: "\n").count ?? 0 >= min(4, many)
        }
        var otherWorkDone = false
        // Stands for a pane reading its folder, which runs at this priority (FinderInteractionModels.swift).
        Task { otherWorkDone = await Task.detached(priority: .userInitiated) { true }.value }
        await wait(upTo: 30) { otherWorkDone }
        #expect(otherWorkDone)
        #expect(finished == 0) // every git was still going while the other work finished
        try Data().write(to: folder.appendingPathComponent("release"))
        await wait(upTo: 120) { finished == many } // let them end before the fake git is removed
    }
}

@Suite struct GitCleanAndIgnoredTests {
    @Test func committedFilesAreCleanAndIgnoredOnesHaveNoMark() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("build/out"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitService(executable: GitService.defaultExecutable)
        _ = try await git.run(["init", "-q", "-b", "main"], in: root)
        try Data("build/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("x\n".utf8).write(to: root.appendingPathComponent("done.txt"))
        try Data("y\n".utf8).write(to: root.appendingPathComponent("build/out/a.o"))
        _ = try await git.run(["add", "."], in: root)
        _ = try await git.run(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "c"], in: root)

        let status = try await git.status(of: root)
        #expect(status.state(for: root.appendingPathComponent("done.txt")) == .clean)
        #expect(status.state(for: root) == .clean)
        #expect(status.state(for: root.appendingPathComponent("build", isDirectory: true)) == nil)
        #expect(status.state(for: root.appendingPathComponent("build/out/a.o")) == nil)
        #expect(status.state(for: root.appendingPathComponent(".git", isDirectory: true)) == nil)
        // A clean file offers neither diff nor revert.
        let menu = GitMenuModel.make(repository: true, status: status, targets: [root.appendingPathComponent("done.txt")])
        #expect(menu.topLevel == [.commit])
        #expect(!menu.submenu.joined().contains(.revert))
    }
}
