import AppKit
import Combine
@preconcurrency import QuickLookUI
import SwiftUI

@MainActor
final class DiskUsageWindows: ObservableObject {
    private var windows: [String: DiskUsageWindow] = [:]

    func present(_ device: SidebarLocation, workspace: WorkspaceStore) {
        do {
            let target = try DiskUsageTarget(device: device)
            if let window = windows[target.id] {
                if !window.model.isOnline { window.model.reattach(target) }
                window.makeKeyAndOrderFront(nil)
                return
            }
            let id = target.id
            let model = DiskUsageWindowModel(target: target) { [weak workspace] step in
                workspace?.operationHistory.record(.init(kind: .trash, summary: L10n.tr("ゴミ箱に移動"),
                    steps: [step], itemCount: 1, undoable: step.undoabilityReason == nil, reason: step.undoabilityReason))
            }
            let window = DiskUsageWindow(model: model) { [weak self] in self?.windows[id] = nil }
            windows[id] = window
            window.center()
            window.makeKeyAndOrderFront(nil)
            model.start()
        } catch {
            workspace.report(L10n.tr("ディスク使用量を表示できません"), error: error)
        }
    }
}

@MainActor
final class DiskUsageWindow: NSWindow, NSWindowDelegate {
    enum CloseDisposition: Equatable {
        case close, prompt, wait

        static func decide(busy: Bool, attachedSheet: Bool, holds: Int, loading: Bool) -> Self {
            if busy || attachedSheet || loading { return .wait }
            return holds > 0 ? .prompt : .close
        }
    }

    private static let sizeKey = "diskUsageWindowContentSize"
    private static let windowStyle: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    private static let minimumFrameSize = NSSize(width: 720, height: 410)
    let model: DiskUsageWindowModel
    private let sizeDefaults: UserDefaults
    private let onClose: () -> Void
    private var keyMonitor: Any?
    private var selectionObserver: AnyCancellable?

    init(model: DiskUsageWindowModel, sizeDefaults: UserDefaults = .standard, onClose: @escaping () -> Void) {
        self.model = model
        self.sizeDefaults = sizeDefaults
        self.onClose = onClose
        let size = Self.restoredSize(from: sizeDefaults)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: Self.windowStyle,
                   backing: .buffered, defer: false)
        title = L10n.format("ディスク使用量 — %@", model.target.name)
        isReleasedWhenClosed = false
        minSize = Self.minimumFrameSize
        let content = NSHostingController(rootView: DiskUsageView(model: model))
        content.sizingOptions = []
        contentViewController = content
        // Installing the hosting controller also sets the window's size.
        setContentSize(size)
        delegate = self
        installQuickLook()
    }

    /// Space toggles Quick Look for the selected row, as in the panes. The monitor also sees the
    /// key while the Quick Look panel opened from this window is key, so Space closes it again.
    private func installQuickLook() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleQuickLookKey(event) ?? false }
            return consumed ? nil : event
        }
        selectionObserver = model.$selected.dropFirst().sink { [weak self] entry in
            guard let self, self.ownsQuickLook else { return }
            QuickLookPresenter.shared.reloadSelection(entry.map { [$0.url] } ?? [])
        }
    }

    private var ownsQuickLook = false

    private func handleQuickLookKey(_ event: NSEvent) -> Bool {
        let fromPanel = event.window is QLPreviewPanel && ownsQuickLook && QuickLookPresenter.shared.isVisible
        guard event.keyCode == 49, !event.isARepeat,
              event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
              fromPanel || (event.window === self && attachedSheet == nil &&
                            !AppCommandRouting.isTextInput(firstResponder)) else { return false }
        if QuickLookPresenter.shared.isVisible {
            QuickLookPresenter.shared.close()
            ownsQuickLook = false
        } else if let entry = model.selected, !entry.isScope {
            ownsQuickLook = true
            QuickLookPresenter.shared.preview([entry.url])
        } else {
            return false
        }
        return true
    }

    private static func restoredSize(from defaults: UserDefaults) -> NSSize {
        let stored = defaults.array(forKey: sizeKey) as? [Double]
        var size = NSSize(width: 1050, height: 600)
        if let stored, stored.count == 2, stored.allSatisfy({ $0.isFinite && $0 > 0 }) {
            size = NSSize(width: stored[0], height: stored[1])
        }
        let minimum = contentRect(forFrameRect: NSRect(origin: .zero, size: minimumFrameSize), styleMask: windowStyle).size
        if let screen = NSScreen.main {
            let maximum = contentRect(forFrameRect: screen.visibleFrame, styleMask: windowStyle).size
            size.width = min(size.width, maximum.width)
            size.height = min(size.height, maximum.height)
        }
        return NSSize(width: max(size.width, minimum.width), height: max(size.height, minimum.height))
    }

    private func saveSize() {
        guard !styleMask.contains(.fullScreen) else { return }
        let size = contentRect(forFrameRect: frame).size
        sizeDefaults.set([Double(size.width), Double(size.height)], forKey: Self.sizeKey)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        saveSize()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        switch CloseDisposition.decide(busy: model.isBusy, attachedSheet: attachedSheet != nil, holds: model.holdCount,
                                       loading: model.isOnline && !model.holdingLoaded && model.holdingIssue == nil) {
        case .close: return true
        case .wait: return false
        case .prompt:
            confirmClose()
            return false
        }
    }

    private func confirmClose() {
        let alert = NSAlert()
        alert.messageText = L10n.tr("保留中の項目があります")
        alert.informativeText = L10n.format("%lld件 · 合計 %@", Int64(model.holdCount),
                                              DiskUsageView.formatBytes(model.holdBytes, partial: model.holdBytesPartial))
        let cancel = alert.addButton(withTitle: L10n.tr("ウィンドウに戻る"))
        cancel.keyEquivalent = "\u{1b}"
        let restore = alert.addButton(withTitle: L10n.tr("元の場所に戻して閉じる"))
        let trash = alert.addButton(withTitle: L10n.tr("ゴミ箱に移して閉じる"))
        restore.keyEquivalent = ""
        trash.keyEquivalent = ""
        trash.hasDestructiveAction = true
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        alert.beginSheetModal(for: self) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn || response == .alertThirdButtonReturn else { return }
            let action: DiskUsageHoldAction = response == .alertSecondButtonReturn ? .restore : .trash
            model.resolve(action) { [weak self] resolved in
                if resolved { self?.close() }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        selectionObserver = nil
        if ownsQuickLook, QuickLookPresenter.shared.isVisible { QuickLookPresenter.shared.close() }
        saveSize()
        model.savePreviews()
        model.cancelReads()
        onClose()
    }
}

private struct DiskUsageView: View {
    @ObservedObject var model: DiskUsageWindowModel

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.isScanning, let folder = model.scanningFolder {
                Text(L10n.format("集計中のフォルダ %@", folder.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(folder.path)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
            breadcrumbs
            Divider()
            HStack(spacing: 0) {
                browser
                Divider()
                inspector.frame(width: 230, alignment: .topLeading)
            }
            .frame(maxHeight: .infinity)
            if let error = model.operationError ?? model.holdingIssue {
                ScrollView {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 5)
                }
                .frame(maxHeight: 68)
            }
            Divider()
            holding
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { note in
            if let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { model.disconnect(url) }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { note in
            if let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { model.reconnect(url) }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Label(model.target.name, systemImage: "internaldrive")
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            if model.isOnline && (model.isScanning || model.isBusy) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr(model.isBusy ? "処理中…" : "集計中…"))
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            Spacer()
            if !model.isOnline {
                Text(L10n.tr("デバイスが取り外されました")).foregroundStyle(.secondary)
            }
            if let free = model.free {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(L10n.format("空き %@", Self.formatBytes(free))).monospacedDigit()
                    if let capacity = model.capacity {
                        Text(L10n.format("総容量 %@", Self.formatBytes(capacity)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Toggle(L10n.tr("クローンを1回だけ数える"), isOn: $model.countsClonesOnce)
                .toggleStyle(.checkbox)
                .help(L10n.tr("APFS のクローンが共有するデータを、2個目以降のクローンでは数えません。変更すると再集計します。"))
                .disabled(!model.isOnline || model.isBusy)
            Button { model.start() } label: {
                Label(L10n.tr("再集計"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
            }
            .help(L10n.tr("再集計"))
            .disabled(!model.isOnline || model.isBusy)
        }
        .padding(14)
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                Button(model.target.name) { model.navigate(to: nil) }.buttonStyle(.borderless)
                ForEach(model.breadcrumbs) { entry in
                    chevron
                    Button(entry.name) { model.navigate(to: entry) }.buttonStyle(.borderless)
                }
                if let entry = model.selected, !entry.opens {
                    chevron
                    Text(entry.name).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14).padding(.bottom, 9)
        }
        .scrollIndicators(.hidden)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
    }

    private var browser: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(model.columns.enumerated()), id: \.element.id) { index, column in
                        VStack(spacing: 0) {
                            HStack {
                                Text(column.name).lineLimit(1)
                                Spacer(minLength: 6)
                                Text(L10n.tr("使用容量 ↓")).fixedSize()
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(9)
                            Divider()
                            ScrollView {
                                LazyVStack(spacing: 1) {
                                    ForEach(column.entries) { entry in
                                        Button { model.select(entry, column: index) } label: { row(entry) }
                                            .buttonStyle(.plain)
                                            .help(entry.name)
                                            .accessibilityAddTraits(model.selected?.id == entry.id ? .isSelected : [])
                                    }
                                    if let message = column.message {
                                        Text(message).font(.caption).foregroundStyle(.secondary)
                                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                    }
                                }
                                .padding(4)
                            }
                        }
                        .frame(minWidth: 206, idealWidth: 246, maxWidth: 280, maxHeight: .infinity, alignment: .top)
                        .id(column.id)
                        Divider()
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .defaultScrollAnchor(.leading)
            .onChange(of: model.expanded.last?.id) { _, _ in
                if let column = model.columns.last { proxy.scrollTo(column.id, anchor: .trailing) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .disabled(!model.isOnline || model.isBusy)
    }

    private func row(_ entry: DiskUsageEntry) -> some View {
        let selected = model.selected?.id == entry.id
        let ancestor = model.expanded.contains(where: { $0.id == entry.id })
        let preview = model.preview(for: entry)
        return HStack(spacing: 6) {
            Image(systemName: entry.isScope ? "internaldrive" : (entry.metadata?.isDirectory == true ? "folder" : "doc"))
                .foregroundStyle(selected ? Color.red : .accentColor)
            Text(entry.name).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(sizeLabel(entry, preview: preview)).font(.caption).monospacedDigit().lineLimit(1)
                    .foregroundStyle(selected ? Color.red : .secondary)
                if let preview {
                    Text(L10n.format("前回 %@", preview.measuredAt.formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if entry.opens { chevron }
        }
        .font(.callout)
        .padding(.horizontal, 6).padding(.vertical, 5)
        .contentShape(Rectangle())
        .background(selected ? Color.red.opacity(0.14) : (ancestor ? Color.accentColor.opacity(0.12) : .clear),
                    in: RoundedRectangle(cornerRadius: 4))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(.red).frame(width: 3).accessibilityHidden(true) }
        }
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                Text(L10n.tr("選択中の項目")).font(.caption).foregroundStyle(.secondary)
                if let entry = model.selected {
                    let preview = model.preview(for: entry)
                    Text(entry.name).font(.headline).foregroundStyle(.red).textSelection(.enabled)
                    Divider()
                    if let info = entry.metadata {
                        let type = info.isDirectory ? "フォルダ" : (info.isSymbolicLink ? "シンボリックリンク" : "ファイル")
                        detail(L10n.tr("種類"), L10n.tr(type))
                    }
                    detail(L10n.tr("使用容量"), sizeLabel(entry, preview: preview))
                    if let size = preview?.size ?? model.size(of: entry), size.measured > 0 || size.errors == 0 {
                        let partial = size.errors > 0 || (preview == nil && model.isIncomplete(entry))
                        detail(L10n.tr("論理サイズ"), Self.formatBytes(size.logical, partial: partial))
                    }
                    if let preview {
                        detail(L10n.tr("前回集計"), preview.measuredAt.formatted())
                    }
                    if let modified = entry.metadata?.info.st_mtimespec.tv_sec {
                        detail(L10n.tr("変更日時"), Date(timeIntervalSince1970: Double(modified)).formatted())
                    }
                    detail(L10n.tr("場所"), entry.url.path)
                    if let note = entry.note { Text(L10n.tr(note.rawValue)).font(.caption).foregroundStyle(.secondary) }
                    Divider()
                    Button(L10n.tr("保留フォルダに移動")) { model.moveSelection(toHolding: true) }
                        .disabled(!entry.canMove || entry.scope.holdingDirectory == nil || model.isBusy || !model.isOnline)
                    if entry.canMove && entry.scope.holdingDirectory == nil {
                        Text(L10n.tr("このデバイスに保留フォルダを作成できません"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(L10n.tr("ゴミ箱に移動")) { model.moveSelection(toHolding: false) }
                        .disabled(!entry.canMove || model.isBusy || !model.isOnline)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(13)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var holding: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                model.displaysHolding.toggle()
            } label: {
                HStack {
                    Label(L10n.tr("保留フォルダ"), systemImage: "archivebox")
                    Image(systemName: model.displaysHolding ? "chevron.up" : "chevron.down").font(.caption2)
                    if model.held.contains(where: { $0.status == .needsReview }) {
                        Label(L10n.tr("要確認"), systemImage: "exclamationmark.circle").font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(L10n.format("%lld件 · 合計 %@", Int64(model.holdCount),
                                      Self.formatBytes(model.holdBytes, partial: model.holdBytesPartial)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .accessibilityValue(L10n.tr(model.displaysHolding ? "展開済み" : "折りたたみ済み"))
            if model.displaysHolding {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if model.held.isEmpty {
                            Text(L10n.tr("保留中の項目はありません")).font(.caption)
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(model.held) { item in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).lineLimit(1)
                                    if let original = item.original {
                                        Text(original.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                if item.status == .held {
                                    if let size = item.size {
                                        Text(Self.formatBytes(size.allocated, partial: size.errors > 0))
                                            .monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    Button(L10n.tr("元の場所に戻す")) { model.resolve(.restore, items: [item]) }
                                        .disabled(model.isBusy || !model.isOnline)
                                } else {
                                    Text(L10n.tr("要確認")).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 6)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 14).padding(.bottom, 6)
                }
                .frame(height: min(142, max(34, CGFloat(model.held.count) * 48)))
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func sizeLabel(_ entry: DiskUsageEntry, preview: DiskUsagePreview?) -> String {
        if let preview { return Self.formatBytes(preview.size.allocated, partial: preview.size.errors > 0) }
        if let sizeLabel = entry.note?.sizeLabel, entry.size == nil { return sizeLabel }
        if let size = model.size(of: entry) {
            let incomplete = model.isIncomplete(entry)
            if size.measured == 0 {
                if incomplete { return L10n.tr("集計中…") }
                if size.errors > 0 { return L10n.tr("取得不可") }
            }
            return Self.formatBytes(size.allocated, partial: size.errors > 0 || incomplete)
        }
        if entry.opens && model.isScanning {
            return L10n.tr(model.scanningFolder?.path == entry.url.path ? "集計中…" : "集計待ち")
        }
        return L10n.tr("取得不可")
    }

    static func formatBytes(_ bytes: Int64, partial: Bool = false) -> String {
        let value = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return partial ? L10n.format("確認済み %@", value) : value
    }
}
