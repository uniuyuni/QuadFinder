import AppKit
import SwiftUI

@main
struct QuadFinderApp: App {
    @StateObject private var workspace = WorkspaceStore()
    @StateObject private var transferPlanWindows = TransferPlanWindows()

    var body: some Scene {
        Window("QuadFinder", id: "main") {
            ContentView(transferPlanWindows: transferPlanWindows)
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
                    if !AppCommandRouting.sendTextAction(#selector(NSText.copy(_:))), AppCommandRouting.workspaceCommandsAllowed {
                        workspace.copySelectionToClipboard(cut: false)
                    }
                }
                    .keyboardShortcut("c", modifiers: [.command])
                Button(L10n.tr("カット")) {
                    if !AppCommandRouting.sendTextAction(#selector(NSText.cut(_:))), AppCommandRouting.workspaceCommandsAllowed {
                        workspace.copySelectionToClipboard(cut: true)
                    }
                }
                    .keyboardShortcut("x", modifiers: [.command])
                Button(L10n.tr("貼り付け")) {
                    if !AppCommandRouting.sendTextAction(#selector(NSText.paste(_:))), AppCommandRouting.workspaceCommandsAllowed {
                        workspace.preparePasteFromClipboard()
                    }
                }
                    .keyboardShortcut("v", modifiers: [.command])
                Divider()
                Button(L10n.tr("クイックルック")) {
                    if AppCommandRouting.workspaceCommandsAllowed { workspace.quickLookSelection() }
                }
                Button(L10n.tr("ゴミ箱に入れる")) {
                    if AppCommandRouting.workspaceCommandsAllowed { workspace.moveSelectionToTrash() }
                }
                    .keyboardShortcut(.delete, modifiers: [.command])
                Divider()
                Button(L10n.tr("すべてを選択")) {
                    if !AppCommandRouting.sendSelectAllToFirstResponder(), AppCommandRouting.workspaceCommandsAllowed {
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
                Divider()
                Button(L10n.tr("ペインを追加")) { workspace.addPane() }
                    .keyboardShortcut("n", modifiers: [.control, .option, .command])
                    .disabled(!workspace.canAddPane)
                Button(L10n.tr("アクティブペインを閉じる")) { workspace.closeActivePane() }
                    .keyboardShortcut("w", modifiers: [.control, .option, .command])
                    .disabled(!workspace.canClosePane)
                Button(L10n.tr("閉じたペインを復元")) { workspace.restoreClosedPane() }
                    .disabled(workspace.recentlyClosedPane == nil || !workspace.canAddPane)
            }
            CommandMenu(L10n.tr("ペイン")) {
                Button(L10n.tr("次のペイン")) { workspace.activateNext() }
                    .keyboardShortcut(.tab, modifiers: [.control])
                Button(L10n.tr("前のペイン")) { workspace.activateNext(reverse: true) }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                Divider()
                Button(L10n.tr("ペイン1")) { workspace.activatePane(number: 1) }
                    .keyboardShortcut("1", modifiers: [.control])
                Button(L10n.tr("ペイン2")) { workspace.activatePane(number: 2) }
                    .keyboardShortcut("2", modifiers: [.control])
                    .disabled(workspace.state.panes.count < 2)
                Button(L10n.tr("ペイン3")) { workspace.activatePane(number: 3) }
                    .keyboardShortcut("3", modifiers: [.control])
                    .disabled(workspace.state.panes.count < 3)
                Button(L10n.tr("ペイン4")) { workspace.activatePane(number: 4) }
                    .keyboardShortcut("4", modifiers: [.control])
                    .disabled(workspace.state.panes.count < 4)
                Divider()
                Button(L10n.tr("左のペイン")) { workspace.activateDirection(horizontal: -1, vertical: 0) }
                    .keyboardShortcut(.leftArrow, modifiers: [.control, .option])
                Button(L10n.tr("右のペイン")) { workspace.activateDirection(horizontal: 1, vertical: 0) }
                    .keyboardShortcut(.rightArrow, modifiers: [.control, .option])
                Button(L10n.tr("上のペイン")) { workspace.activateDirection(horizontal: 0, vertical: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.control, .option])
                Button(L10n.tr("下のペイン")) { workspace.activateDirection(horizontal: 0, vertical: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.control, .option])
                Divider()
                Button(L10n.tr(workspace.state.maximizedPaneID == nil ? "アクティブペインを一時最大化" : "グリッドに戻す")) {
                    workspace.toggleMaximize()
                }
                .keyboardShortcut(.return, modifiers: [.control, .option])
                Divider()
                Button(L10n.tr("選択項目を他ペインへコピー")) {
                    if AppCommandRouting.workspaceCommandsAllowed { workspace.prepareExplicitTransfer(kind: .copy) }
                }
                Button(L10n.tr("選択項目を他ペインへ移動")) {
                    if AppCommandRouting.workspaceCommandsAllowed { workspace.prepareExplicitTransfer(kind: .move) }
                }
            }
        }
    }
}

@MainActor
enum AppCommandRouting {
    static var workspaceCommandsAllowed: Bool { !(NSApp.keyWindow is TransferPlanWindow) }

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
