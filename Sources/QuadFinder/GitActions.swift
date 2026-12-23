import AppKit
import SwiftUI

/// Carries out the Git context-menu commands. Each command runs `git` in the background and
/// announces the changed folders so the panes and the status cache refresh.
@MainActor
final class GitActionController {
    static let shared = GitActionController()

    private var windows: [ObjectIdentifier: NSWindow] = [:]
    private var git: GitService { GitStatusStore.shared.git }

    func perform(_ action: GitAction, targets: [URL], directory: URL) {
        let anchor = targets.first ?? directory
        if action == .createRepository { return createRepository(in: directory) }
        if action == .clone { return clone(into: directory) }
        guard let root = GitStatusStore.workTreeRoot(for: anchor) else { return }
        switch action {
        case .commit: present(L10n.tr("Git コミット"), size: NSSize(width: 820, height: 600)) { close in
            GitCommitView(model: GitCommitModel(root: root, preselected: targets, git: self.git), close: close)
        }
        case .diff:
            guard let file = targets.first else { return }
            present(L10n.format("差分 — %@", file.lastPathComponent), size: NSSize(width: 820, height: 600)) { _ in
                GitTextView(load: { [git] in
                    try await git.run(["diff", "--no-color", "HEAD", "--", file.path], in: root).text
                })
            }
        case .pull: runStreaming(L10n.tr("プル"), ["pull", "--progress"], in: root)
        case .fetch: runStreaming(L10n.tr("フェッチ"), ["fetch", "--progress", "--all"], in: root)
        case .push: runStreaming(L10n.tr("プッシュ"), ["push", "--progress"], in: root)
        case .add: runQuietly(["add", "--"] + targets.map(\.path), in: root, failure: L10n.tr("追加できません"))
        case .revert: confirmRevert(targets, root: root)
        case .log:
            let paths = targets.isEmpty ? [] : targets.map(\.path)
            present(L10n.tr("ログ"), size: NSSize(width: 900, height: 640)) { _ in
                GitLogView(model: GitLogModel(root: root, paths: paths, git: self.git))
            }
        case .switchBranch: switchBranch(root: root)
        case .createBranch: createBranch(root: root)
        case .createRepository, .clone: break
        }
    }

    // MARK: Windows

    private func present<Content: View>(_ title: String, size: NSSize,
                                        content: (_ close: @escaping () -> Void) -> Content) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        let id = ObjectIdentifier(window)
        let hosting = NSHostingController(rootView: content { [weak window] in window?.close() })
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(size)
        windows[id] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.windows.removeValue(forKey: id) }
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func runStreaming(_ title: String, _ arguments: [String], in directory: URL, refresh: URL? = nil) {
        let model = GitCommandModel(title: title, arguments: arguments, directory: directory, git: git) {
            Self.announce(refresh ?? directory)
        }
        present(L10n.format("Git %@", title), size: NSSize(width: 640, height: 420)) { close in
            GitCommandView(model: model, close: close)
        }
        model.start()
    }

    private func runQuietly(_ arguments: [String], in root: URL, failure: String) {
        Task {
            do {
                _ = try await git.run(arguments, in: root)
                Self.announce(root)
            } catch {
                Self.alert(failure, error.localizedDescription)
            }
        }
    }

    static func announce(_ directory: URL) {
        NotificationCenter.default.post(name: .quadFinderDirectoryDidChange, object: directory)
    }

    static func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private static func ask(_ title: String, _ message: String, confirm: String,
                            field: NSTextField? = nil, accessory: NSView? = nil) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: L10n.tr("キャンセル"))
        alert.accessoryView = accessory ?? field
        if let field { alert.window.initialFirstResponder = field }
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: Commands

    private func confirmRevert(_ targets: [URL], root: URL) {
        Task {
            guard let status = try? await git.status(of: root) else { return }
            let plan = GitRevertPlan(status: status, targets: targets)
            guard !plan.isEmpty else { return }
            let names = plan.files.map(\.lastPathComponent).prefix(10).joined(separator: "\n")
            guard Self.ask(L10n.format("%lld個の項目の変更を元に戻しますか？", Int64(plan.files.count)),
                           names + "\n\n" + L10n.tr("元に戻す前のファイルはゴミ箱に入れます。"),
                           confirm: L10n.tr("元に戻す")) else { return }
            do {
                try await plan.perform(with: git)
                Self.announce(root)
                plan.files.map { $0.deletingLastPathComponent() }.forEach(Self.announce)
            } catch {
                Self.alert(L10n.tr("元に戻せません"), error.localizedDescription)
            }
        }
    }

    private func createRepository(in directory: URL) {
        guard Self.ask(L10n.tr("ここにリポジトリを作成しますか？"), directory.path, confirm: L10n.tr("作成")) else { return }
        runQuietly(["init"], in: directory, failure: L10n.tr("リポジトリを作成できません"))
    }

    private func clone(into directory: URL) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "https://github.com/owner/repository.git"
        guard Self.ask(L10n.tr("クローン"), L10n.format("クローン先: %@", directory.path),
                       confirm: L10n.tr("クローン"), field: field) else { return }
        let address = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !address.hasPrefix("-") else { return }
        runStreaming(L10n.tr("クローン"), ["clone", "--progress", "--", address], in: directory)
    }

    private func switchBranch(root: URL) {
        Task {
            do {
                let output = try await git.run(["branch", "--all", "--format=%(refname)"], in: root).text
                let (branches, remotes) = GitBranchCommand.parse(refNames: output)
                let status = try await git.status(of: root)
                let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
                picker.addItems(withTitles: branches)
                if let current = status.branch { picker.selectItem(withTitle: current) }
                let dirty = status.states.values.contains { $0 != .untracked }
                let message = dirty ? L10n.tr("コミットしていない変更があります。切り替えると、変更は新しいブランチに持ち越されるか、競合する場合は切り替えが中止されます。") : ""
                guard Self.ask(L10n.tr("ブランチの切り替え"), message, confirm: L10n.tr("切り替え"), accessory: picker),
                      let chosen = picker.titleOfSelectedItem, chosen != status.branch else { return }
                runStreaming(L10n.tr("ブランチの切り替え"), GitBranchCommand.switching(to: chosen, remotes: remotes),
                             in: root)
            } catch {
                Self.alert(L10n.tr("ブランチを取得できません"), error.localizedDescription)
            }
        }
    }

    private func createBranch(root: URL) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        let switching = NSButton(checkboxWithTitle: L10n.tr("作成後に切り替える"), target: nil, action: nil)
        switching.state = .on
        let stack = NSStackView(views: [field, switching])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 56)
        guard Self.ask(L10n.tr("ブランチの作成"), L10n.tr("新しいブランチの名前"), confirm: L10n.tr("作成"),
                       field: field, accessory: stack) else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("-") else { return }
        runQuietly(switching.state == .on ? ["switch", "-c", name] : ["branch", name], in: root,
                   failure: L10n.tr("ブランチを作成できません"))
    }
}

enum GitBranchCommand {
    /// The picker's branch names and the remote names, from the full ref names `git branch --all` prints.
    /// A remote's own HEAD (`refs/remotes/origin/HEAD`) is left out.
    static func parse(refNames output: String) -> (branches: [String], remotes: Set<String>) {
        var branches: [String] = []
        var remotes: Set<String> = []
        for line in output.split(separator: "\n").map(String.init) {
            if line.hasPrefix("refs/heads/") {
                branches.append(String(line.dropFirst("refs/heads/".count)))
            } else if line.hasPrefix("refs/remotes/") {
                let name = String(line.dropFirst("refs/remotes/".count))
                if let slash = name.firstIndex(of: "/") { remotes.insert(String(name[..<slash])) }
                if !name.hasSuffix("/HEAD") { branches.append(name) }
            } else if line != "HEAD" {
                branches.append(line)
            }
        }
        return (branches, remotes)
    }

    /// A local branch is switched to directly; `origin/name` creates or reuses the tracking branch `name`.
    static func switching(to branch: String, remotes: Set<String>) -> [String] {
        let parts = branch.split(separator: "/", maxSplits: 1)
        if parts.count == 2, remotes.contains(String(parts[0])) {
            return ["switch", "--", String(parts[1])]
        }
        return ["switch", "--", branch]
    }
}

/// What "元に戻す" does to the selected paths: the current files go to the Trash first, then
/// tracked files are restored from HEAD and newly added files leave the index (the file stays).
struct GitRevertPlan {
    let root: URL
    var restored: [String] = []
    var unstaged: [String] = []

    init(status: GitRepositoryStatus, targets: [URL]) {
        root = status.root
        var paths: Set<String> = []
        for target in targets {
            guard let relative = GitService.relativePath(of: target, in: status.root) else { continue }
            let prefix = relative.isEmpty ? "" : relative + "/"
            for (path, state) in status.states where state != .untracked && (path == relative || path.hasPrefix(prefix)) {
                paths.insert(path)
            }
        }
        for path in paths.sorted() {
            switch status.states[path] {
            case .added: unstaged.append(path)
            case .renamed:
                unstaged.append(path)
                if let original = status.renamedFrom[path] { restored.append(original) }
            default: restored.append(path)
            }
        }
    }

    var isEmpty: Bool { restored.isEmpty && unstaged.isEmpty }
    var files: [URL] { (restored + unstaged).map { root.appendingPathComponent($0) } }

    func perform(with git: GitService) async throws {
        try backUp()
        if !unstaged.isEmpty { _ = try await git.run(["rm", "--cached", "-q", "--"] + unstaged, in: root) }
        if !restored.isEmpty {
            _ = try await git.run(["restore", "--source=HEAD", "--staged", "--worktree", "--"] + restored, in: root)
        }
    }

    /// Copies each existing file aside and moves the copy to the Trash, so nothing is lost.
    private func backUp() throws {
        let manager = FileManager.default
        for path in restored + unstaged {
            let file = root.appendingPathComponent(path)
            guard manager.fileExists(atPath: file.path) else { continue }
            let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(L10n.format("%@（元に戻す前）", file.lastPathComponent))
            try manager.copyItem(at: file, to: copy)
            try manager.trashItem(at: copy, resultingItemURL: nil)
            try? manager.removeItem(at: folder)
        }
    }
}

// MARK: - Command output

@MainActor
final class GitCommandModel: ObservableObject {
    @Published private(set) var output = ""
    @Published private(set) var exitStatus: Int32?
    @Published private(set) var failure: String?
    let title: String
    private let arguments: [String]
    private let directory: URL
    private let git: GitService
    private let finished: () -> Void
    private var task: Task<Void, Never>?

    init(title: String, arguments: [String], directory: URL, git: GitService, finished: @escaping () -> Void) {
        self.title = title
        self.arguments = arguments
        self.directory = directory
        self.git = git
        self.finished = finished
    }

    var isRunning: Bool { task != nil && exitStatus == nil && failure == nil }

    func start() {
        output = "$ git " + arguments.joined(separator: " ") + "\n"
        task = Task { [git, arguments, directory] in
            do {
                let status = try await git.stream(arguments, in: directory) { text in
                    Task { @MainActor [weak self] in self?.output += text }
                }
                exitStatus = status
            } catch {
                failure = error.localizedDescription
            }
            finished()
        }
    }

    func cancel() { task?.cancel() }
}

private struct GitCommandView: View {
    @ObservedObject var model: GitCommandModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.output)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onChange(of: model.output) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            HStack {
                if model.isRunning {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("実行中…")).foregroundStyle(.secondary)
                } else if let failure = model.failure {
                    Text(failure).foregroundStyle(.red)
                } else if let status = model.exitStatus {
                    Text(status == 0 ? L10n.tr("完了しました") : L10n.format("失敗しました（%lld）", Int64(status)))
                        .foregroundStyle(status == 0 ? Color.secondary : Color.red)
                }
                Spacer()
                if model.isRunning {
                    Button(L10n.tr("中止")) { model.cancel() }
                } else {
                    Button(L10n.tr("閉じる"), action: close).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(12)
    }
}

/// Read-only text (a diff or a commit) loaded in the background.
private struct GitTextView: View {
    let load: @Sendable () async throws -> String
    @State private var text: String?
    @State private var error: String?

    var body: some View {
        Group {
            if let text { GitDiffText(text: text) }
            else if let error { Text(error).foregroundStyle(.red).padding() }
            else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            do { text = try await load() } catch { self.error = error.localizedDescription }
        }
    }
}

/// A unified diff with added lines in green and removed lines in red.
struct GitDiffText: View {
    let text: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(Self.colored(text.isEmpty ? L10n.tr("差分はありません") : text))
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    static func colored(_ text: String) -> AttributedString {
        var result = AttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var part = AttributedString(line + "\n")
            if line.hasPrefix("+"), !line.hasPrefix("+++") { part.foregroundColor = .green }
            else if line.hasPrefix("-"), !line.hasPrefix("---") { part.foregroundColor = .red }
            else if line.hasPrefix("@@") { part.foregroundColor = .blue }
            result += part
        }
        return result
    }
}

// MARK: - Commit

@MainActor
final class GitCommitModel: ObservableObject {
    struct Change: Identifiable, Equatable {
        let path: String
        let state: GitFileState
        var included: Bool
        var id: String { path }
    }

    @Published var changes: [Change] = []
    @Published var message = ""
    @Published var selected: String?
    @Published private(set) var diff = ""
    @Published private(set) var branch: String?
    @Published private(set) var busy = false
    @Published var error: String?
    let root: URL
    private let preselected: [URL]
    private let git: GitService

    init(root: URL, preselected: [URL], git: GitService) {
        self.root = root
        self.preselected = preselected
        self.git = git
    }

    func load() async {
        do {
            let status = try await git.status(of: root)
            branch = status.branch
            let chosen = Set(preselected.compactMap { GitService.relativePath(of: $0, in: root) })
            changes = status.states.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { path, state in
                let picked = chosen.contains { $0.isEmpty || path == $0 || path.hasPrefix($0 + "/") }
                // Tracked changes start checked; untracked files only when they were selected.
                return Change(path: path, state: state, included: state != .untracked || picked)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func showDiff(_ path: String?) async {
        selected = path
        guard let path, let change = changes.first(where: { $0.path == path }) else { diff = ""; return }
        let arguments = change.state == .untracked
            ? ["diff", "--no-color", "--no-index", "--", "/dev/null", path]
            : ["diff", "--no-color", "HEAD", "--", path]
        diff = (try? await git.run(arguments, in: root, check: false).text) ?? ""
    }

    var canCommit: Bool {
        !busy && changes.contains(where: \.included) && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Commits only the checked paths, adding the checked untracked ones first.
    func commit() async -> Bool {
        let included = changes.filter(\.included)
        busy = true
        defer { busy = false }
        do {
            let status = try await git.status(of: root)
            // Adding a conflicted file marks it resolved, conflict markers and all: resolving is the person's step.
            let conflicted = included.filter { $0.state == .conflicted }.map(\.path)
            if !conflicted.isEmpty {
                self.error = L10n.format("競合が解決されていない項目はコミットできません。解決してステージしてからコミットしてください: %@",
                                         conflicted.joined(separator: ", "))
                return false
            }
            let untracked = included.filter { $0.state == .untracked }.map(\.path)
            let paths = included.flatMap { [$0.path] + (status.renamedFrom[$0.path].map { [$0] } ?? []) }
            // Git refuses a commit limited to paths while a merge is in progress. There the checked paths are
            // staged and the whole index is committed, so staged changes that are not checked must stop it.
            let merging = try await git.run(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: root, check: false).status == 0
            if merging {
                let staged = try await git.run(["diff", "--cached", "--name-only", "-z"], in: root).text
                    .split(separator: "\0").map(String.init)
                let skipped = staged.filter { !paths.contains($0) }
                if !skipped.isEmpty {
                    self.error = L10n.format("マージ中は、チェックされていないステージ済みの変更をコミットできません: %@",
                                             skipped.joined(separator: ", "))
                    return false
                }
            }
            if !untracked.isEmpty { _ = try await git.run(["add", "--"] + untracked, in: root) }
            if merging { _ = try await git.run(["add", "-A", "--"] + paths, in: root) }
            _ = try await git.run(["commit", "-q", "-m", message] + (merging ? [] : ["--"] + paths), in: root)
            GitActionController.announce(root)
            return true
        } catch {
            self.error = error.localizedDescription
            GitActionController.announce(root)
            return false
        }
    }
}

private struct GitCommitView: View {
    @StateObject var model: GitCommitModel
    let close: () -> Void
    @State private var pushAfter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.format("ブランチ: %@", model.branch ?? L10n.tr("（なし）"))).foregroundStyle(.secondary)
            TextEditor(text: $model.message)
                .font(.system(.body, design: .monospaced))
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
            HSplitView {
                List(selection: Binding(get: { model.selected }, set: { path in Task { await model.showDiff(path) } })) {
                    ForEach($model.changes) { $change in
                        HStack {
                            Toggle("", isOn: $change.included).labelsHidden()
                            Text(Self.label(change.state)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .leading)
                            Text(change.path).lineLimit(1).truncationMode(.middle)
                        }
                        .tag(change.path)
                    }
                }
                .frame(minWidth: 260)
                GitDiffText(text: model.diff).frame(minWidth: 300)
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red).font(.caption).textSelection(.enabled)
            }
            HStack {
                Button(L10n.tr("すべて選択")) { model.changes = model.changes.map { var c = $0; c.included = true; return c } }
                Button(L10n.tr("すべて解除")) { model.changes = model.changes.map { var c = $0; c.included = false; return c } }
                Spacer()
                Toggle(L10n.tr("コミット後にプッシュ"), isOn: $pushAfter)
                Button(L10n.tr("キャンセル"), action: close).keyboardShortcut(.cancelAction)
                Button(L10n.tr("コミット")) {
                    Task {
                        guard await model.commit() else { return }
                        if pushAfter { GitActionController.shared.perform(.push, targets: [], directory: model.root) }
                        close()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canCommit)
            }
        }
        .padding(12)
        .task { await model.load() }
    }

    static func label(_ state: GitFileState) -> String {
        switch state {
        case .conflicted: L10n.tr("競合")
        case .modified: L10n.tr("変更")
        case .added: L10n.tr("追加")
        case .deleted: L10n.tr("削除")
        case .renamed: L10n.tr("名前")
        case .untracked: L10n.tr("未管理")
        case .clean: ""
        }
    }
}

// MARK: - Log

@MainActor
final class GitLogModel: ObservableObject {
    struct Commit: Identifiable, Equatable {
        let hash: String
        let short: String
        let author: String
        let date: String
        let subject: String
        var id: String { hash }
    }

    @Published private(set) var commits: [Commit] = []
    @Published private(set) var detail = ""
    @Published var error: String?
    let root: URL
    let paths: [String]
    private let git: GitService

    init(root: URL, paths: [String], git: GitService) {
        self.root = root
        self.paths = paths
        self.git = git
    }

    func load() async {
        do {
            let text = try await git.run(["log", "-n", "500", "--date=format:%Y-%m-%d %H:%M",
                                          "--format=%H%x1f%h%x1f%an%x1f%ad%x1f%s%x1e", "--"] + paths, in: root).text
            commits = Self.parse(text)
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated static func parse(_ text: String) -> [Commit] {
        text.split(separator: "\u{1e}").compactMap { record in
            let fields = record.trimmingCharacters(in: .newlines).split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count == 5 else { return nil }
            return Commit(hash: String(fields[0]), short: String(fields[1]), author: String(fields[2]),
                          date: String(fields[3]), subject: String(fields[4]))
        }
    }

    func show(_ hash: String?) async {
        guard let hash else { detail = ""; return }
        detail = (try? await git.run(["show", "--no-color", "--stat", "--patch", hash, "--"] + paths, in: root).text) ?? ""
    }
}

private struct GitLogView: View {
    @StateObject var model: GitLogModel
    @State private var selection: String?

    var body: some View {
        VSplitView {
            Table(model.commits, selection: $selection) {
                TableColumn(L10n.tr("コミット"), value: \.short).width(min: 60, ideal: 70, max: 90)
                TableColumn(L10n.tr("メッセージ"), value: \.subject)
                TableColumn(L10n.tr("作成者"), value: \.author).width(min: 80, ideal: 120)
                TableColumn(L10n.tr("日時"), value: \.date).width(min: 110, ideal: 130)
            }
            .frame(minHeight: 160)
            GitDiffText(text: model.detail).frame(minHeight: 160)
        }
        .overlay(alignment: .bottom) {
            if let error = model.error { Text(error).foregroundStyle(.red).padding() }
        }
        .task { await model.load() }
        .onChange(of: selection) { _, hash in Task { await model.show(hash) } }
    }
}
