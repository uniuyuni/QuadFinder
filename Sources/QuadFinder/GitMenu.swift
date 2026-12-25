import AppKit
import Combine
import SwiftUI

enum GitAction: String, Sendable, CaseIterable {
    case commit, diff, pull, fetch, push, add, revert, log, switchBranch, createBranch, createRepository, clone

    var title: String {
        switch self {
        case .commit: L10n.tr("Git コミット…")
        case .diff: L10n.tr("Git 差分")
        case .pull: L10n.tr("プル")
        case .fetch: L10n.tr("フェッチ")
        case .push: L10n.tr("プッシュ")
        case .add: L10n.tr("追加")
        case .revert: L10n.tr("元に戻す…")
        case .log: L10n.tr("ログを表示")
        case .switchBranch: L10n.tr("ブランチの切り替え…")
        case .createBranch: L10n.tr("ブランチの作成…")
        case .createRepository: L10n.tr("ここにリポジトリを作成…")
        case .clone: L10n.tr("クローン…")
        }
    }
}

/// The Git group of a context menu: items shown outside the submenu, then the submenu's sections.
/// Items that do not apply are left out, not disabled.
struct GitMenuModel: Equatable {
    var topLevel: [GitAction]
    var submenu: [[GitAction]]
    var branch: String?

    static func make(repository: Bool, status: GitRepositoryStatus?, targets: [URL]) -> Self {
        guard repository else { return Self(topLevel: [], submenu: [[.createRepository, .clone]], branch: nil) }
        let states = targets.map { status?.state(for: $0) }
        let singleFile = targets.count == 1 && !targets[0].hasDirectoryPath
        var top: [GitAction] = [.commit]
        if singleFile, let state = states.first ?? nil, state != .untracked, state != .clean { top.append(.diff) }
        var changes: [GitAction] = []
        if states.contains(.untracked) { changes.append(.add) }
        if states.contains(where: { $0 != nil && $0 != .untracked && $0 != .clean }) { changes.append(.revert) }
        let sections = [[.pull, .fetch, .push], changes, [.log, .switchBranch, .createBranch]].filter { !$0.isEmpty }
        return Self(topLevel: top, submenu: sections, branch: status?.branch)
    }

    func title(_ action: GitAction) -> String {
        if action == .commit, let branch { return L10n.format("Git コミット…（%@）", branch) }
        return action.title
    }
}

/// Caches `git status` per repository for the panes and menus, refreshing in the background.
@MainActor
final class GitStatusStore: ObservableObject {
    static let shared = GitStatusStore()

    @Published private(set) var statuses: [URL: GitRepositoryStatus] = [:]
    private var refreshing: Set<URL> = []
    private var stale: Set<URL> = []
    private var observer: AnyCancellable?
    /// Work-tree roots already looked up, by folder path (nil: not in a repository).
    private var roots: [String: URL?] = [:]
    /// Roots whose last `git status` failed; not asked again until something changes.
    private var failed: Set<URL> = []
    private let configuredGit: GitService?
    /// Reads the git path from the settings each time, so a changed path takes effect at once.
    var git: GitService { configuredGit ?? GitService() }

    nonisolated static let enabledKey = "gitIntegrationEnabled"
    /// The settings switch for the badges and the Git menu (on unless turned off).
    nonisolated static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    init(git: GitService? = nil) {
        configuredGit = git
        observer = NotificationCenter.default.publisher(for: .quadFinderDirectoryDidChange)
            .compactMap { $0.object as? URL }
            .sink { [weak self] directory in
                MainActor.assumeIsolated {
                    self?.roots.removeAll() // `git init` or a removed .git changes where repositories are
                    self?.failed.removeAll()
                    self?.invalidate(containing: directory)
                }
            }
    }

    /// The top of the work tree holding `url`, found from the `.git` entry without running git.
    nonisolated static func workTreeRoot(for url: URL) -> URL? {
        var directory = url.hasDirectoryPath ? url.standardizedFileURL : url.standardizedFileURL.deletingLastPathComponent()
        while true {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return directory }
            // deletingLastPathComponent() of "/" gives "/../", so stop at the root by its path.
            guard directory.path != "/" else { return nil }
            directory = directory.deletingLastPathComponent().standardizedFileURL
        }
    }

    /// The cached status for the repository holding `url`; starts a refresh when there is none yet.
    func status(for url: URL) -> GitRepositoryStatus? {
        guard Self.isEnabled, let root = Self.workTreeRoot(for: url) else { return nil }
        if needsRefresh(root) { refresh(root) }
        return statuses[root]
    }

    /// No status yet, none being read, and the last read did not fail.
    private func needsRefresh(_ root: URL) -> Bool {
        statuses[root] == nil && !refreshing.contains(root) && !failed.contains(root)
    }

    /// The badge state for one row: its own state, or for a folder the most urgent state inside it.
    func state(for url: URL) -> GitFileState? {
        guard Self.isEnabled else { return nil }
        // The folder `workTreeRoot(for:)` starts from: the row itself when it is a folder.
        let folder = (url.hasDirectoryPath ? url : url.deletingLastPathComponent()).standardizedFileURL.path
        let root: URL?
        if let cached = roots[folder] { root = cached } else {
            root = Self.workTreeRoot(for: url)
            roots[folder] = root
        }
        guard let root else { return nil }
        if needsRefresh(root) { refresh(root) }
        return statuses[root]?.state(for: url)
    }

    static let minimumInterval: Duration = .seconds(1)

    func refresh(_ root: URL) {
        guard refreshing.insert(root).inserted else { stale.insert(root); return }
        stale.remove(root)
        failed.remove(root)
        Task { [git] in
            let status = try? await git.status(of: root)
            if let status {
                // Every pane redraws all its rows when this changes, so an unchanged status is not stored again.
                if statuses[root] != status { statuses[root] = status }
            } else {
                failed.insert(root)
                if statuses[root] != nil { statuses.removeValue(forKey: root) }
            }
            // A folder that keeps changing (a build, a log) would otherwise run git back to back.
            if stale.contains(root) { try? await Task.sleep(for: Self.minimumInterval) }
            refreshing.remove(root)
            if stale.contains(root) { refresh(root) }
        }
    }

    /// After the settings change: forget everything so badges vanish or are read again.
    func settingsChanged() {
        statuses.removeAll()
        roots.removeAll()
        failed.removeAll()
        objectWillChange.send()
    }

    func invalidate(containing directory: URL) {
        guard Self.isEnabled else { return }
        // The watcher reports symlink-resolved folders; the cache is keyed by the path the pane opened.
        // The same repository can be open under two spellings (its real path and a link): refresh each.
        guard let found = Self.workTreeRoot(for: URL(fileURLWithPath: directory.path, isDirectory: true)) else { return }
        for root in statuses.keys.filter({ FileURLIdentity.isSame($0, found) }) { refresh(root) }
    }
}

extension NSMenu {
    /// Adds the Git group for `targets` (or the shown folder when nothing is selected).
    /// Returns false, adding nothing, when Git is turned off in the settings.
    @MainActor @discardableResult
    func addGitItems(targets: [URL], directory: URL, target: AnyObject, action: Selector) -> Bool {
        guard GitStatusStore.isEnabled else { return false }
        let anchor = targets.first ?? directory
        let root = GitStatusStore.workTreeRoot(for: anchor)
        let model = GitMenuModel.make(repository: root != nil, status: GitStatusStore.shared.status(for: anchor),
                                      targets: targets)
        func item(_ gitAction: GitAction) -> NSMenuItem {
            let item = NSMenuItem(title: model.title(gitAction), action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = GitMenuCommand(gitAction)
            return item
        }
        model.topLevel.forEach { addItem(item($0)) }
        let parent = NSMenuItem(title: "Git", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Git")
        for (index, section) in model.submenu.enumerated() {
            if index > 0 { submenu.addItem(.separator()) }
            section.forEach { submenu.addItem(item($0)) }
        }
        parent.submenu = submenu
        addItem(parent)
        return true
    }
}

final class GitMenuCommand: NSObject {
    let action: GitAction
    init(_ action: GitAction) { self.action = action }
}

/// The same Git group for SwiftUI context menus (the pane background).
struct GitContextMenuSection: View {
    let targets: [URL]
    let directory: URL
    let perform: (GitAction) -> Void

    var body: some View {
        let anchor = targets.first ?? directory
        let model = GitMenuModel.make(repository: GitStatusStore.workTreeRoot(for: anchor) != nil,
                                      status: GitStatusStore.shared.status(for: anchor), targets: targets)
        ForEach(model.topLevel, id: \.self) { action in
            Button(model.title(action)) { perform(action) }
        }
        Menu("Git") {
            ForEach(Array(model.submenu.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.self) { action in
                    Button(model.title(action)) { perform(action) }
                }
            }
        }
    }
}

/// TortoiseGit-style mark on the lower right of a file icon. Committed files show a green
/// check; ignored items, `.git` and items outside a repository show none.
final class GitBadgeView: NSImageView {
    @MainActor
    static func install(on icon: NSImageView, scale: CGFloat = 0.6) -> GitBadgeView {
        let badge = GitBadgeView()
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.imageScaling = .scaleProportionallyUpOrDown
        badge.isHidden = true
        icon.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.trailingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 2),
            badge.bottomAnchor.constraint(equalTo: icon.bottomAnchor, constant: 2),
            badge.widthAnchor.constraint(equalTo: icon.widthAnchor, multiplier: scale),
            badge.heightAnchor.constraint(equalTo: badge.widthAnchor)
        ])
        return badge
    }

    @MainActor
    static func badge(on icon: NSImageView?) -> GitBadgeView? {
        icon?.subviews.compactMap { $0 as? GitBadgeView }.first
    }

    func configure(_ state: GitFileState?) {
        guard let state else {
            isHidden = true
            return
        }
        let (symbol, color): (String, NSColor) = switch state {
        case .conflicted: ("exclamationmark.triangle.fill", .systemOrange)
        case .modified: ("exclamationmark.circle.fill", .systemRed)
        case .deleted: ("minus.circle.fill", .systemRed)
        case .renamed: ("arrow.right.circle.fill", .systemPurple)
        case .added: ("plus.circle.fill", .systemBlue)
        case .untracked: ("questionmark.circle.fill", .systemGray)
        case .clean: ("checkmark.circle.fill", .systemGreen)
        }
        let configuration = NSImage.SymbolConfiguration(paletteColors: [.white, color])
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        toolTip = GitBadgeView.label(state)
        isHidden = false
    }

    static func label(_ state: GitFileState) -> String {
        switch state {
        case .conflicted: L10n.tr("Git: 競合")
        case .modified: L10n.tr("Git: 変更あり")
        case .deleted: L10n.tr("Git: 削除")
        case .renamed: L10n.tr("Git: 名前変更")
        case .added: L10n.tr("Git: 追加")
        case .untracked: L10n.tr("Git: 管理外")
        case .clean: L10n.tr("Git: コミット済み")
        }
    }
}

/// The app's Settings window (⌘,). Only Git has settings so far.
struct QuadFinderSettingsView: View {
    @AppStorage(GitStatusStore.enabledKey) private var gitEnabled = true
    @AppStorage(GitService.executableKey) private var gitPath = GitService.defaultExecutable.path

    var body: some View {
        Form {
            Section("Git") {
                Toggle(L10n.tr("Git を使う（アイコンの状態マークと右クリックの Git メニュー）"), isOn: $gitEnabled)
                TextField(L10n.tr("git のパス"), text: $gitPath)
                    .disabled(!gitEnabled)
                Text(L10n.tr("オフにすると git を一切実行しません。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onChange(of: gitEnabled) { _, _ in GitStatusStore.shared.settingsChanged() }
        .onChange(of: gitPath) { _, _ in GitStatusStore.shared.settingsChanged() }
    }
}
