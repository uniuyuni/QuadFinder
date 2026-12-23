import AppKit
import SwiftUI

@main
struct QuadFinderApp: App {
    @StateObject private var workspace = WorkspaceStore()
    @StateObject private var transferPlanWindows = TransferPlanWindows()
    @StateObject private var diskUsageWindows = DiskUsageWindows()

    init() {
        // The sort keys check themselves against the system order once (about 50 ms);
        // do it before the first folder is sorted on the main thread.
        Task.detached(priority: .userInitiated) { _ = PaneSearchSortKey.builder }
    }

    var body: some Scene {
        Window("QuadFinder", id: "main") {
            ContentView(transferPlanWindows: transferPlanWindows, diskUsageWindows: diskUsageWindows)
                .environmentObject(workspace)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1200, height: 760)
        .commands {
            CommandGroup(replacing: .undoRedo) {
                Button(L10n.tr("取り消す")) {
                    if !AppCommandRouting.sendTextAction(Selector(("undo:"))), AppCommandRouting.workspaceCommandsAllowed {
                        workspace.undoLastFileOperation()
                    }
                }
                    .keyboardShortcut("z", modifiers: [.command])
                Button(L10n.tr("やり直す")) {
                    if !AppCommandRouting.sendTextAction(Selector(("redo:"))), AppCommandRouting.workspaceCommandsAllowed {
                        workspace.redoLastFileOperation()
                    }
                }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appInfo) {
                Button(L10n.tr("QuadFinderについて")) { AppVersion.showAboutPanel() }
            }
            CommandGroup(replacing: .pasteboard) {
                Button(L10n.tr("コピー")) {
                    if !AppCommandRouting.sendTextAction(#selector(NSText.copy(_:))), fileCommandsAllowed {
                        workspace.copySelectionToClipboard(cut: false)
                    }
                }
                    .keyboardShortcut("c", modifiers: [.command])
                Button(L10n.tr("カット")) {
                    if !AppCommandRouting.sendTextAction(#selector(NSText.cut(_:))), fileCommandsAllowed {
                        workspace.copySelectionToClipboard(cut: true)
                    }
                }
                    .keyboardShortcut("x", modifiers: [.command])
                Button(L10n.tr("貼り付け")) {
                    if !AppCommandRouting.sendTextAction(#selector(NSText.paste(_:))), fileCommandsAllowed {
                        workspace.preparePasteFromClipboard()
                    }
                }
                    .keyboardShortcut("v", modifiers: [.command])
                Button(L10n.tr("項目をここに移動")) {
                    if AppCommandRouting.paneShortcutsAllowed, fileCommandsAllowed {
                        workspace.preparePasteFromClipboard(moving: true)
                    }
                }
                .keyboardShortcut("v", modifiers: [.command, .option])
                paneShortcut("パスをコピー", "c", modifiers: [.command, .option], command: .file(.copyPath))
                Divider()
                Button(L10n.tr("クイックルック")) {
                    if fileCommandsAllowed { workspace.quickLookSelection() }
                }
                Button(L10n.tr("ゴミ箱に入れる")) {
                    if fileCommandsAllowed { workspace.moveSelectionToTrash() }
                }
                    .keyboardShortcut(.delete, modifiers: [.command])
                Divider()
                Button(L10n.tr("すべてを選択")) {
                    if workspace.isActivePaneSearching {
                        _ = AppCommandRouting.sendTextAction(#selector(NSText.selectAll(_:)))
                    } else if !AppCommandRouting.sendSelectAllToFirstResponder(), fileCommandsAllowed {
                        NotificationCenter.default.post(name: .quadFinderSelectAllInActivePane, object: nil)
                    }
                }
                .keyboardShortcut("a", modifiers: [.command])
            }
            CommandGroup(replacing: .saveItem) {
                Button(L10n.tr("保存")) { AppCommandRouting.sendSaveToFirstResponder() }
                    .keyboardShortcut("s", modifiers: [.command])
            }
            CommandGroup(after: .newItem) {
                paneShortcut("新規タブ", "t", command: .addTab)
                paneShortcut("新規フォルダ…", "n", modifiers: [.command, .shift], command: .file(.newFolder))
                paneShortcut("開く", "o", command: .file(.open))
                paneShortcut("情報を見る", "i", command: .file(.getInfo))
                paneShortcut("複製", "d", command: .file(.duplicate))
                paneShortcut("オリジナルを表示", "r", command: .file(.showOriginal))
                Divider()
            }
            CommandGroup(after: .newItem) {
                Button(L10n.tr("ペインを追加")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.addPane() } }
                    .keyboardShortcut("n", modifiers: [.control, .option, .command])
                    .disabled(!workspace.canAddPane)
                Button(L10n.tr("アクティブペインを閉じる")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.closeActivePane() } }
                    .keyboardShortcut("w", modifiers: [.control, .option, .command])
                    .disabled(!workspace.canClosePane)
                Button(L10n.tr("閉じたペインを復元")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.restoreClosedPane() } }
                    .disabled(workspace.recentlyClosedPane == nil || !workspace.canAddPane)
            }
            CommandGroup(after: .toolbar) {
                paneShortcut("アイコン", "1", command: .viewStyle(.icons))
                paneShortcut("リスト", "2", command: .viewStyle(.list))
                paneShortcut("カラム", "3", command: .viewStyle(.columns))
                paneShortcut("隠しファイルを表示", ".", modifiers: [.command, .shift], command: .toggleHidden)
            }
            CommandMenu(L10n.tr("移動")) {
                paneShortcut("戻る", "[", command: .back)
                paneShortcut("進む", "]", command: .forward)
                paneShortcut("上位フォルダ", .upArrow, command: .parentFolder)
                paneShortcut("パスを入力…", "g", modifiers: [.command, .shift], command: .enterPath)
            }
            CommandMenu(L10n.tr("ペイン")) {
                Button(L10n.tr("次のペイン")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activateNext() } }
                    .keyboardShortcut(.tab, modifiers: [.control])
                Button(L10n.tr("前のペイン")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activateNext(reverse: true) } }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                Divider()
                Button(L10n.tr("ペイン1")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activatePane(number: 1) } }
                    .keyboardShortcut("1", modifiers: [.control])
                Button(L10n.tr("ペイン2")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activatePane(number: 2) } }
                    .keyboardShortcut("2", modifiers: [.control])
                    .disabled(workspace.state.panes.count < 2)
                Button(L10n.tr("ペイン3")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activatePane(number: 3) } }
                    .keyboardShortcut("3", modifiers: [.control])
                    .disabled(workspace.state.panes.count < 3)
                Button(L10n.tr("ペイン4")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activatePane(number: 4) } }
                    .keyboardShortcut("4", modifiers: [.control])
                    .disabled(workspace.state.panes.count < 4)
                Divider()
                Button(L10n.tr("左のペイン")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activateDirection(horizontal: -1, vertical: 0) } }
                    .keyboardShortcut(.leftArrow, modifiers: [.control, .option])
                Button(L10n.tr("右のペイン")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activateDirection(horizontal: 1, vertical: 0) } }
                    .keyboardShortcut(.rightArrow, modifiers: [.control, .option])
                Button(L10n.tr("上のペイン")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activateDirection(horizontal: 0, vertical: -1) } }
                    .keyboardShortcut(.upArrow, modifiers: [.control, .option])
                Button(L10n.tr("下のペイン")) { if !AppCommandRouting.diskUsageWindowIsKey { workspace.activateDirection(horizontal: 0, vertical: 1) } }
                    .keyboardShortcut(.downArrow, modifiers: [.control, .option])
                Divider()
                Button(L10n.tr(workspace.state.maximizedPaneID == nil ? "アクティブペインを一時最大化" : "グリッドに戻す")) {
                    if !AppCommandRouting.diskUsageWindowIsKey { workspace.toggleMaximize() }
                }
                .keyboardShortcut(.return, modifiers: [.control, .option])
                Divider()
                Button(L10n.tr("選択項目を他ペインへコピー")) {
                    if fileCommandsAllowed { workspace.prepareExplicitTransfer(kind: .copy) }
                }
                Button(L10n.tr("選択項目を他ペインへ移動")) {
                    if fileCommandsAllowed { workspace.prepareExplicitTransfer(kind: .move) }
                }
            }
        }
        Settings {
            QuadFinderSettingsView()
        }
    }

    private var fileCommandsAllowed: Bool {
        AppCommandRouting.workspaceCommandsAllowed && !workspace.isActivePaneSearching
    }

    private func paneShortcut(_ title: String, _ key: KeyEquivalent, modifiers: EventModifiers = .command,
                              command: PaneMenuCommand) -> some View {
        Button(L10n.tr(title)) {
            guard AppCommandRouting.paneShortcutsAllowed else { return }
            if case .file = command, !fileCommandsAllowed { return }
            NotificationCenter.default.post(name: .quadFinderPaneMenuCommand, object: command)
        }
        .keyboardShortcut(key, modifiers: modifiers)
    }
}

@MainActor
enum AppCommandRouting {
    static var workspaceCommandsAllowed: Bool {
        !(NSApp.keyWindow is TransferPlanWindow) && !diskUsageWindowIsKey
    }

    static var diskUsageWindowIsKey: Bool {
        (NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow) is DiskUsageWindow
    }

    static var paneShortcutsAllowed: Bool {
        guard workspaceCommandsAllowed, NSApp.modalWindow == nil, let window = NSApp.keyWindow else { return false }
        return window.sheetParent == nil && window.attachedSheet == nil && !isTextInput(window.firstResponder)
    }

    static func isTextInput(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTextField
    }

    @discardableResult
    static func sendTextAction(_ action: Selector) -> Bool {
        guard isTextInput(NSApp.keyWindow?.firstResponder) else { return false }
        return NSApp.sendAction(action, to: nil, from: nil)
    }

    static func sendSelectAllToFirstResponder() -> Bool {
        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
    }

    static func sendSaveToFirstResponder() {
        _ = NSApp.sendAction(Selector(("quadFinderSave:")), to: nil, from: nil)
    }
}
