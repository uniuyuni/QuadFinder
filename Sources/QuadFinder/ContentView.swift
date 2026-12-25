import SwiftUI

struct ContentView: View {
    let transferPlanWindows: TransferPlanWindows
    let diskUsageWindows: DiskUsageWindows
    @EnvironmentObject private var workspace: WorkspaceStore
    @State private var showsPaneSets = false
    @State private var showsPaneLinks = false
    @State private var showsOperationHistory = false
    @StateObject private var sidebarStore = SidebarStore()
    @StateObject private var textEditorCloseRouter = TextEditorModuleCloseRouter()
    @AppStorage("ModuleArea.fraction") private var moduleAreaFraction = 0.0

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if sidebarStore.isVisible {
                HStack(spacing: 0) {
                    PersistentFinderSidebarView(store: sidebarStore, navigate: { favorite in
                        workspace.updatePane(id: workspace.state.activePaneID) {
                            $0.accessBookmark = favorite.bookmark
                        }
                        workspace.navigate(
                            paneID: workspace.state.activePaneID, to: favorite.url,
                            bookmark: favorite.bookmark
                        )
                    }, openRecent: { recent in
                        if recent.kind == .folder {
                            workspace.navigate(paneID: workspace.state.activePaneID, to: recent.url, bookmark: recent.bookmark)
                        } else {
                            workspace.openFile(recent.url, bookmark: recent.bookmark, paneID: workspace.state.activePaneID)
                        }
                    }, openDiskUsage: { device in
                        diskUsageWindows.present(device, workspace: workspace)
                    })
                    .frame(width: sidebarStore.width)
                    SidebarResizeHandle(store: sidebarStore)
                    paneArea
                }
            } else {
                paneArea
            }
            if workspace.state.moduleSettings.comparison.isVisible {
                Divider()
                ComparisonModuleView(controller: workspace.comparisonController)
            }
            if workspace.state.moduleSettings.operationQueue.isVisible {
                Divider()
                OperationQueueModuleView(queue: workspace.operationQueue)
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .onReceive(NotificationCenter.default.publisher(for: .quadFinderSidebarEjectFailed)) { note in
            let error = note.userInfo?["error"] as? Error ?? CocoaError(.fileWriteUnknown)
            workspace.report(L10n.tr("ディスクを取り出せません"), error: error)
        }
        .onReceive(NotificationCenter.default.publisher(for: .quadFinderSidebarDidEject)) { note in
            guard let volumeURL = note.object as? URL else { return }
            workspace.relocatePanesAfterEject(of: volumeURL)
        }
        // While the history sheet is in front, it shows the error.
        .errorAlert(Binding(get: { showsOperationHistory ? nil : workspace.error }, set: { workspace.error = $0 }))
        .confirmationDialog(
            L10n.tr("ファイル操作を選択"),
            isPresented: Binding(get: { workspace.pendingDrop != nil }, set: { if !$0 { workspace.pendingDrop = nil } }),
            titleVisibility: .visible
        ) {
            Button(L10n.tr("コピー")) { workspace.performPendingDrop(as: .copy) }
            Button(L10n.tr("移動")) { workspace.performPendingDrop(as: .move) }
            Button(L10n.tr("キャンセル"), role: .cancel) { workspace.pendingDrop = nil }
        } message: {
            if let drop = workspace.pendingDrop {
                Text(L10n.format("%1$lld項目\nコピー先: %2$@\n\n移動は元の場所から項目を削除します。", Int64(drop.sourceURLs.count), drop.targetDirectoryURL.path(percentEncoded: false)))
            }
        }
        .sheet(item: $workspace.pendingTransfer) { transfer in
            TransferTargetSheet(transfer: transfer).environmentObject(workspace)
        }
        .onChange(of: workspace.transferPlanner?.id, initial: true) { _, _ in
            guard let plan = workspace.transferPlanner else { return }
            let id = plan.id
            transferPlanWindows.present(plan) { [weak workspace] in
                if workspace?.transferPlanner?.id == id { workspace?.transferPlanner = nil }
            }
        }
        .sheet(isPresented: $showsPaneSets) {
            PaneSetSheet().environmentObject(workspace)
        }
        .sheet(isPresented: $showsPaneLinks) {
            PaneLinkSheet(group: workspace.state.paneLinkGroup).environmentObject(workspace)
        }
        .sheet(isPresented: $showsOperationHistory) {
            OperationHistoryView(store: workspace.operationHistory, error: $workspace.error,
                                 undo: workspace.undoLastFileOperation,
                                 redo: workspace.redoLastFileOperation)
        }
        .onExitCommand {
            if workspace.state.maximizedPaneID != nil { workspace.toggleMaximize() }
        }
        .onChange(of: workspace.state.moduleSettings.comparison.isVisible) { _, visible in
            if !visible { workspace.comparisonController.cancel() }
        }
        .onDisappear { sidebarStore.stopObservingMounts() }
    }

    private var visibleModuleCount: Int {
        let modules = workspace.state.moduleSettings
        return [modules.selectionInfo.isVisible, modules.imagePreview.isVisible, modules.hexViewer.isVisible,
                modules.textEditor.isVisible, modules.markdownViewer.isVisible].count(where: { $0 })
    }

    /// The finder area and the module area are split by a draggable divider, like the panes.
    /// The module area's share of the width is remembered; 0 means the modules' ideal width.
    private var paneArea: some View {
        GeometryReader { proxy in
            let total = proxy.size.width
            let count = visibleModuleCount
            let moduleWidth = ModulePanelLayout.moduleAreaWidth(total: total, fraction: moduleAreaFraction, modules: count)
            HStack(spacing: 0) {
                PaneGridView()
                    .frame(minWidth: ModulePanelLayout.paneMinimumWidth,
                           maxWidth: .infinity,
                           maxHeight: .infinity)
                if count > 0 {
                    DividerHandle(axis: .horizontal, ratio: Double(1 - moduleWidth / max(total, 1)), containerExtent: total,
                                  changed: { ratio in
                                      moduleAreaFraction = Double(ModulePanelLayout.moduleAreaWidth(
                                          total: total, fraction: 1 - ratio, modules: count) / max(total, 1))
                                  },
                                  reset: { moduleAreaFraction = 0 })
                        .frame(width: DividerMetrics.pointerHitThickness)
                    HStack(spacing: 0) {
                        modules
                    }
                    .frame(width: moduleWidth)
                }
            }
        }
    }

    @ViewBuilder private var modules: some View {
            if workspace.state.moduleSettings.selectionInfo.isVisible {
                SelectionInfoModuleView()
            }
            if workspace.state.moduleSettings.imagePreview.isVisible {
                Divider()
                ImagePreviewModuleView(pane: modulePane(workspace.state.moduleSettings.imagePreview.context)) {
                    workspace.updateModuleSettings { $0.imagePreview.isVisible = false }
                }
            }
            if workspace.state.moduleSettings.hexViewer.isVisible {
                Divider()
                HexViewerModuleView(selectedURLs: modulePane(workspace.state.moduleSettings.hexViewer.context)?.selectedURLs ?? []) {
                    workspace.updateModuleSettings { $0.hexViewer.isVisible = false }
                }
            }
            if workspace.state.moduleSettings.textEditor.isVisible {
                Divider()
                TextEditorModuleView(
                    selectedURLs: modulePane(workspace.state.moduleSettings.textEditor.context)?.selectedURLs ?? [],
                    selectionPaneID: modulePaneID(workspace.state.moduleSettings.textEditor.context),
                    restoreSelection: { paneID, selection in
                        guard let paneID else { return }
                        workspace.activate(paneID)
                        workspace.setSelection(selection, in: paneID)
                    },
                    openHex: {
                        workspace.updateModuleSettings {
                            $0.hexViewer.isVisible = true
                            $0.hexViewer.context = workspace.state.moduleSettings.textEditor.context
                        }
                    },
                    commitClose: { workspace.updateModuleSettings { $0.textEditor.isVisible = false } },
                    closeRouter: textEditorCloseRouter,
                    history: workspace.operationHistory
                )
            }
            if workspace.state.moduleSettings.markdownViewer.isVisible {
                Divider()
                MarkdownViewerModule(pane: workspace.activePane) {
                    workspace.updateModuleSettings { $0.markdownViewer.isVisible = false }
                }
            }
    }

    private func modulePane(_ context: ModuleContext) -> PaneState? {
        switch context {
        case .active, .window: workspace.activePane
        case .pinned(let id), .pair(let id, _): workspace.pane(id: id)
        }
    }

    private func modulePaneID(_ context: ModuleContext) -> UUID? {
        switch context {
        case .active, .window: workspace.state.activePaneID
        case .pinned(let id), .pair(let id, _): id
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { sidebarStore.isVisible.toggle() } label: {
                Label(L10n.tr("サイドバー"), systemImage: "sidebar.left")
            }
            .help(L10n.tr(sidebarStore.isVisible ? "サイドバーを隠す" : "サイドバーを表示"))
            Button { workspace.addPane() } label: { Label(L10n.tr("ペインを追加"), systemImage: "rectangle.split.2x2") }
                .disabled(!workspace.canAddPane)
            Button { workspace.closeActivePane() } label: { Label(L10n.tr("閉じる"), systemImage: "rectangle.badge.xmark") }
                .disabled(!workspace.canClosePane)
            Button { workspace.restoreClosedPane() } label: { Label(L10n.tr("復元"), systemImage: "arrow.uturn.backward") }
                .disabled(workspace.recentlyClosedPane == nil || !workspace.canAddPane)
            Divider().frame(height: 20)
            layoutMenu
            Button { showsPaneLinks = true } label: {
                Label(L10n.tr("リンク"), systemImage: workspace.state.paneLinkGroup == nil ? "link" : "link.circle.fill")
            }
            Menu {
                ForEach(workspace.destinationCandidates(excluding: workspace.state.activePaneID)) { destination in
                    Button(L10n.format("ペイン%1$lld: %2$@", Int64(destination.paneNumber), destination.folderName)) {
                        workspace.setComparisonTarget(destination.paneID)
                    }
                }
            } label: { Label(L10n.tr("比較"), systemImage: "arrow.left.arrow.right.square") }
            .disabled(workspace.state.panes.count < 2)
            Button { workspace.toggleMaximize() } label: {
                Label(L10n.tr(workspace.state.maximizedPaneID == nil ? "最大化" : "元に戻す"), systemImage: workspace.state.maximizedPaneID == nil ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
            }
            .help(L10n.tr("アクティブペインを一時最大化"))
            Spacer()
            Button { showsOperationHistory = true } label: { Label(L10n.tr("履歴"), systemImage: "clock.arrow.circlepath") }
            TrashDropTargetView()
                .environmentObject(workspace)
                .frame(width: 36, height: 32)
                .zIndex(100)
                .help(L10n.tr("クリックでゴミ箱を表示、ここへドラッグしてゴミ箱に入れる"))
            Menu {
                Toggle(L10n.tr("選択情報"), isOn: Binding(
                    get: { workspace.state.moduleSettings.selectionInfo.isVisible },
                    set: { value in workspace.updateModuleSettings { $0.selectionInfo.isVisible = value } }
                ))
                Toggle(L10n.tr("操作キュー"), isOn: Binding(
                    get: { workspace.state.moduleSettings.operationQueue.isVisible },
                    set: { value in workspace.updateModuleSettings { $0.operationQueue.isVisible = value } }
                ))
                Toggle(L10n.tr("フォルダ比較"), isOn: Binding(
                    get: { workspace.state.moduleSettings.comparison.isVisible },
                    set: { value in workspace.updateModuleSettings { $0.comparison.isVisible = value } }
                ))
                Toggle(L10n.tr("画像表示"), isOn: Binding(
                    get: { workspace.state.moduleSettings.imagePreview.isVisible },
                    set: { value in workspace.updateModuleSettings { $0.imagePreview.isVisible = value } }
                ))
                Toggle(L10n.tr("Hexビューアー"), isOn: Binding(
                    get: { workspace.state.moduleSettings.hexViewer.isVisible },
                    set: { value in workspace.updateModuleSettings { $0.hexViewer.isVisible = value } }
                ))
                Toggle(L10n.tr("Markdown ビューア"), isOn: Binding(
                    get: { workspace.state.moduleSettings.markdownViewer.isVisible },
                    set: { value in workspace.updateModuleSettings { $0.markdownViewer.isVisible = value } }
                ))
                Toggle(L10n.tr("テキストエディタ"), isOn: Binding(
                    get: { workspace.state.moduleSettings.textEditor.isVisible },
                    set: { value in
                        if value {
                            workspace.updateModuleSettings { $0.textEditor.isVisible = true }
                        } else if !textEditorCloseRouter.requestClose() {
                            workspace.updateModuleSettings { $0.textEditor.isVisible = false }
                        }
                    }
                ))
            } label: { Label(L10n.tr("モジュール"), systemImage: "sidebar.right") }
            Button { showsPaneSets = true } label: { Label(L10n.tr("セット"), systemImage: "square.grid.2x2") }
            Text(L10n.format("%lldペイン", Int64(workspace.state.panes.count)))
                .foregroundStyle(.secondary)
            if let pane = workspace.activePane {
                Text(pane.currentURL.lastPathComponent.isEmpty ? "/" : pane.currentURL.lastPathComponent)
                    .lineLimit(1)
                    .help(L10n.tr("アクティブペイン"))
            }
            FileOperationProgressBadge(queue: workspace.operationQueue)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 44)
    }

    @ViewBuilder
    private var layoutMenu: some View {
        Menu {
            switch workspace.state.panes.count {
            case 1:
                Button(L10n.tr("1ペイン")) { workspace.setLayout(.single) }
            case 2:
                Button(L10n.tr("左右")) { workspace.setLayout(.vertical) }
                Button(L10n.tr("上下")) { workspace.setLayout(.horizontal) }
            case 3:
                Button(L10n.tr("左＋右上下")) { workspace.setLayout(.leading) }
                Button(L10n.tr("左上下＋右")) { workspace.setLayout(.trailing) }
                Button(L10n.tr("上＋下左右")) { workspace.setLayout(.top) }
                Button(L10n.tr("上左右＋下")) { workspace.setLayout(.bottom) }
            default:
                Button(L10n.tr("2×2")) { workspace.setLayout(.grid) }
            }
            Divider()
            Button(L10n.tr("分割比率を50:50に戻す")) { workspace.resetRatios() }
            if workspace.state.panes.count > 1 {
                Divider()
                Menu(L10n.tr("アクティブペインと交換")) {
                    ForEach(Array(workspace.state.orderedPaneIDs.enumerated()), id: \.element) { index, id in
                        Button(L10n.format("ペイン%lld", Int64(index + 1))) { workspace.swapActive(with: id) }
                            .disabled(id == workspace.state.activePaneID)
                    }
                }
            }
        } label: {
            Label(workspace.state.layout.title, systemImage: "rectangle.3.group")
        }
    }
}

extension Notification.Name {
    static let quadFinderSidebarEjectFailed = Notification.Name("QuadFinder.SidebarEjectFailed")
    static let quadFinderSidebarDidEject = Notification.Name("QuadFinder.SidebarDidEject")
}

private struct SidebarResizeHandle: View {
    @ObservedObject var store: SidebarStore
    @State private var hovering = false

    var body: some View {
        ZStack {
            Color.clear
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
        }
        .frame(width: 5)
        .transaction { $0.animation = nil }
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                store.updateWidthDrag(screenX: Double(value.location.x), startScreenX: Double(value.startLocation.x))
            }
            .onEnded { _ in store.endWidthDrag() })
        .accessibilityLabel(L10n.tr("サイドバーの幅"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: store.setWidth(store.width + 10)
            case .decrement: store.setWidth(store.width - 10)
            @unknown default: break
            }
        }
        .onDisappear { if hovering { NSCursor.pop() } }
    }
}

extension View {
    func errorAlert(_ error: Binding<UserFacingError?>) -> some View {
        alert(item: error) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text(L10n.tr("OK"))))
        }
    }
}
