import Foundation
import os

/// What `git status` reports for one path, reduced to what the panes show.
enum GitFileState: String, Sendable, Equatable {
    case conflicted, modified, added, deleted, renamed, untracked
    /// Tracked with nothing to commit (a folder: nothing inside to commit). Never stored in `states`.
    case clean

    /// When a folder holds several states, the most urgent one is shown for it.
    var priority: Int {
        switch self {
        case .conflicted: 6
        case .modified: 5
        case .deleted: 4
        case .renamed: 3
        case .added: 2
        case .untracked: 1
        case .clean: 0
        }
    }
}

struct GitRepositoryStatus: Sendable, Equatable {
    let root: URL
    let branch: String?
    /// Paths relative to `root`, as git prints them (directories of untracked trees end in "/").
    let states: [String: GitFileState]
    /// For renamed or copied paths, the path they came from.
    var renamedFrom: [String: String] = [:]
    /// Ignored paths as git prints them (a whole ignored folder ends in "/").
    var ignored: Set<String> = []

    /// The state of `url`, or for a folder the most urgent state of anything inside it. Ignored paths
    /// and the .git folder have none; anything else in the work tree without changes is `.clean`.
    func state(for url: URL) -> GitFileState? {
        guard let relative = GitService.relativePath(of: url, in: root) else { return nil }
        if let state = states[relative] ?? states[relative + "/"] { return state }
        if ignored.contains(relative) || ignored.contains(relative + "/") { return nil }
        if relative == ".git" || relative.hasPrefix(".git/") { return nil }
        // Git reports an untracked or ignored folder as one entry; everything inside it is the same.
        var ancestor = relative
        while let slash = ancestor.lastIndex(of: "/") {
            ancestor = String(ancestor[..<slash])
            if states[ancestor + "/"] == .untracked { return .untracked }
            if ignored.contains(ancestor + "/") { return nil }
        }
        let prefix = relative.isEmpty ? "" : relative + "/"
        return states.lazy.filter { $0.key.hasPrefix(prefix) }.map(\.value).max { $0.priority < $1.priority } ?? .clean
    }

    static func parse(porcelainV2 data: Data, root: URL) -> Self {
        var branch: String?
        var states: [String: GitFileState] = [:]
        var renamedFrom: [String: String] = [:]
        var ignored: Set<String> = []
        var fields = data.split(separator: 0, omittingEmptySubsequences: true).makeIterator()
        while let raw = fields.next() {
            let line = String(decoding: raw, as: UTF8.self)
            if line.hasPrefix("# branch.head ") {
                let head = String(line.dropFirst("# branch.head ".count))
                branch = head == "(detached)" ? nil : head
                continue
            }
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let rest = parts[1]
            switch parts[0] {
            case "?":
                states[String(rest)] = .untracked
            case "!":
                ignored.insert(String(rest))
            case "1", "2", "u":
                // Fixed fields before the path: 1 → 7, 2 → 8 (with the score), u → 9.
                let fixed = parts[0] == "1" ? 7 : parts[0] == "2" ? 8 : 9
                let columns = rest.split(separator: " ", maxSplits: fixed, omittingEmptySubsequences: false)
                guard columns.count == fixed + 1 else { continue }
                let xy = Array(columns[0])
                let path = String(columns[fixed])
                states[path] = parts[0] == "u" ? .conflicted : Self.state(xy)
                if parts[0] == "2", let original = fields.next() { // the original path of a rename or copy
                    renamedFrom[path] = String(decoding: original, as: UTF8.self)
                }
            default:
                continue
            }
        }
        return Self(root: root, branch: branch, states: states, renamedFrom: renamedFrom, ignored: ignored)
    }

    private static func state(_ xy: [Character]) -> GitFileState {
        guard xy.count == 2 else { return .modified }
        if xy.contains("R") || xy.contains("C") { return .renamed }
        if xy.contains("D") { return .deleted }
        if xy[0] == "A" { return .added }
        return .modified
    }
}

struct GitCommandResult: Sendable {
    let status: Int32
    let output: Data
    let errorOutput: String

    var text: String { String(decoding: output, as: UTF8.self) }
}

enum GitError: LocalizedError {
    case launch(String)
    case failed(arguments: [String], status: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .launch(let message): L10n.format("git を起動できません: %@", message)
        case .failed(let arguments, let status, let message):
            L10n.format("git %@ が失敗しました（%lld）\n%@", arguments.first ?? "", Int64(status), message)
        }
    }
}

/// Runs the git command-line tool. Arguments go straight to the process (never through a shell),
/// and git is told never to wait for a password at a terminal.
struct GitService: Sendable {
    static let defaultExecutable = URL(fileURLWithPath: "/usr/bin/git")
    static let executableKey = "gitExecutablePath"

    let executable: URL

    init(executable: URL? = nil) {
        self.executable = executable
            ?? UserDefaults.standard.string(forKey: Self.executableKey).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? Self.defaultExecutable
    }

    /// A few gits at a time; the rest wait in line without holding a thread.
    private static let commands: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "QuadFinder.git"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func run(_ arguments: [String], in directory: URL, check: Bool = true) async throws -> GitCommandResult {
        let executable = executable
        // git blocks its thread until it ends. On Swift's shared thread pool, as many gits as the machine has cores
        // stopped every other async job in the app for good (panes included), so they run on their own queue.
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<GitCommandResult, Error>) in
            Self.commands.addOperation {
                continuation.resume(with: Result {
                    try Self.runSynchronously(executable: executable, arguments: arguments, directory: directory)
                })
            }
        }
        if check, result.status != 0 {
            throw GitError.failed(arguments: arguments, status: result.status,
                                  message: result.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    /// Runs git and passes its combined output to `output` as it arrives (for pull, push and clone).
    /// Cancelling the calling task stops git. Returns git's exit status.
    func stream(_ arguments: [String], in directory: URL,
                output: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        final class Running: @unchecked Sendable { let process = Process() }
        let running = Running()
        let process = running.process
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = Self.environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { output(String(decoding: data, as: UTF8.self)) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { finished in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                    if !rest.isEmpty { output(String(decoding: rest, as: UTF8.self)) }
                    continuation.resume(returning: finished.terminationStatus)
                }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    pipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: GitError.launch(error.localizedDescription))
                }
            }
        } onCancel: {
            if running.process.isRunning { running.process.terminate() }
        }
    }

    /// The top folder of the work tree holding `directory`, or nil outside a repository.
    func repositoryRoot(for directory: URL) async -> URL? {
        guard let result = try? await run(["rev-parse", "--show-toplevel"], in: directory, check: false),
              result.status == 0 else { return nil }
        let path = result.text.trimmingCharacters(in: .newlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    func status(of root: URL) async throws -> GitRepositoryStatus {
        let result = try await run(["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=normal",
                                       "--ignored=traditional"], in: root)
        return GitRepositoryStatus.parse(porcelainV2: result.output, root: root)
    }

    /// `url` relative to `root` with both resolved the same way, or nil when it lies outside.
    static func relativePath(of url: URL, in root: URL) -> String? {
        func real(_ url: URL) -> String {
            url.withUnsafeFileSystemRepresentation { path in
                guard let path, let resolved = realpath(path, nil) else { return url.standardizedFileURL.path }
                defer { free(resolved) }
                return String(cString: resolved)
            }
        }
        let base = real(root)
        let path = real(url)
        if path == base { return "" }
        let prefix = base == "/" ? "/" : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    private static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0" // never wait for a password at a terminal
        environment["LC_ALL"] = "C"              // output that is parsed stays in English
        environment["GIT_OPTIONAL_LOCKS"] = "0"  // status must not rewrite .git/index in the background
        return environment
    }

    private static func runSynchronously(executable: URL, arguments: [String], directory: URL) throws -> GitCommandResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw GitError.launch(error.localizedDescription) }
        // Read both pipes at once: a full stderr pipe would otherwise stop git while stdout is read.
        let errorData = OSAllocatedUnfairLock(initialState: Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = errors.fileHandleForReading.readDataToEndOfFile()
            errorData.withLock { $0 = data }
            group.leave()
        }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return GitCommandResult(status: process.terminationStatus, output: outputData,
                                errorOutput: String(decoding: errorData.withLock { $0 }, as: UTF8.self))
    }
}
