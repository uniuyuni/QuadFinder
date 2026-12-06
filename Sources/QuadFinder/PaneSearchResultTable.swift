import AppKit
import SwiftUI

/// Search results backed by NSTableView. Rows are read by index from the model,
/// so additions and re-sorting cost a reload of the visible rows, not a diff.
/// It holds the page, not copies of its arrays, so appending a batch does not copy every row.
struct PaneSearchResultTable: NSViewRepresentable {
    @ObservedObject var page: PaneSearchPage
    /// Unreadable-folder count when the scan was interrupted; adds the last row.
    let interruptedFolders: Int?
    /// Index into `results`.
    @Binding var selection: Int?
    let retry: () -> Void
    /// Double-click: the same action as the primary button ("開く", "このフォルダを開く" or "展開…").
    let open: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // Opening a page from the history puts the focus on its results, so ⌘[ and ⌘] keep working.
        let table = FocusingTableView()
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openClickedRow(_:))
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.floatsGroupRows = false
        table.rowHeight = 18
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (column, title, minWidth, width) in [
            (PaneSearchColumn.name, "名前", 120.0, 200.0), (.location, "場所", 80, 160), (.kind, "種類", 60, 110),
            (.size, "サイズ", 60, 80), (.modificationDate, "更新日", 100, 130),
        ] {
            let tableColumn = NSTableColumn(identifier: .init(column.rawValue))
            tableColumn.title = L10n.tr(title)
            tableColumn.minWidth = minWidth
            tableColumn.width = width
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: true)
            table.addTableColumn(tableColumn)
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        context.coordinator.update(table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        if let table = scroll.documentView as? NSTableView { context.coordinator.update(table) }
    }

    private final class FocusingTableView: NSTableView {
        private var requestedFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !requestedFocus else { return }
            requestedFocus = true
            Task { @MainActor [weak self] in
                if let self { window?.makeFirstResponder(self) }
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: PaneSearchResultTable
        private var shownOrder: [Int] = []
        private var shownInterruption: Int??
        private var shownSort: PaneSearchSort??
        private var applyingSelection = false

        init(_ parent: PaneSearchResultTable) { self.parent = parent }

        private var order: [Int] { parent.page.order }
        private var hasInterruptionRow: Bool { parent.interruptedFolders != nil }
        private func isInterruptionRow(_ row: Int) -> Bool { row == order.count }

        func update(_ table: NSTableView) {
            // Array equality is O(1) while the model keeps the same buffer.
            if shownOrder != order || shownInterruption != .some(parent.interruptedFolders) {
                shownOrder = order
                shownInterruption = .some(parent.interruptedFolders)
                applyingSelection = true
                table.reloadData()
                applyingSelection = false
            }
            if shownSort != .some(parent.page.sort) {
                shownSort = .some(parent.page.sort)
                applyingSelection = true
                table.sortDescriptors = parent.page.sort.map { [NSSortDescriptor(key: $0.column.rawValue, ascending: $0.ascending)] } ?? []
                applyingSelection = false
            }
            let row = parent.selection.flatMap { order.firstIndex(of: $0) }
            let indexes = row.map { IndexSet(integer: $0) } ?? IndexSet()
            if table.selectedRowIndexes != indexes {
                applyingSelection = true
                table.selectRowIndexes(indexes, byExtendingSelection: false)
                applyingSelection = false
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { order.count + (hasInterruptionRow ? 1 : 0) }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { isInterruptionRow(row) }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { !isInterruptionRow(row) }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if isInterruptionRow(row) { return tableColumn == nil ? interruptionView(tableView) : nil }
            guard let tableColumn, order.indices.contains(row),
                  let column = PaneSearchColumn(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let result = parent.page.results[order[row]]
            let id = NSUserInterfaceItemIdentifier("PaneSearchCell")
            let label = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField) ?? {
                let label = NSTextField(labelWithString: "")
                label.identifier = id
                label.font = .systemFont(ofSize: 11.5)
                label.lineBreakMode = .byTruncatingTail
                return label
            }()
            label.alignment = column == .size ? .right : .left
            label.lineBreakMode = column == .location ? .byTruncatingMiddle : .byTruncatingTail
            label.stringValue = Self.text(result, column)
            label.toolTip = column == .name ? result.relativePath : nil
            return label
        }

        static func text(_ result: PaneFileSearchResult, _ column: PaneSearchColumn) -> String {
            switch column {
            case .name: result.name
            case .location: result.location
            case .kind: result.typeDescription ?? "—"
            case .size: result.kind == .file
                ? result.fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—" : ""
            case .modificationDate: result.modificationDate.map(NativeFileMetadataText.dateFormatter.string(from:)) ?? "—"
            }
        }

        private func interruptionView(_ tableView: NSTableView) -> NSView {
            let unreadable = parent.interruptedFolders ?? 0
            // One line keeps every row 18 pt, so the table never asks each row for its height.
            let label = NSTextField(labelWithString: L10n.tr("走査を途中で中断しました。この後の結果は含まれていません。")
                + (unreadable > 0 ? L10n.format("（読み取れなかったフォルダ %lld件）", Int64(unreadable)) : ""))
            label.textColor = .systemRed
            label.font = .systemFont(ofSize: 11.5)
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = label.stringValue
            let button = NSButton(title: L10n.tr("再検索"), target: self, action: #selector(retry))
            button.controlSize = .mini
            button.font = .systemFont(ofSize: 10)
            let stack = NSStackView(views: [label, button])
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return stack
        }

        @objc private func retry() { parent.retry() }

        @objc func openClickedRow(_ table: NSTableView) {
            let row = table.clickedRow
            if order.indices.contains(row) { parent.open(order[row]) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, let table = notification.object as? NSTableView else { return }
            let row = table.selectedRow
            parent.selection = order.indices.contains(row) ? order[row] : nil
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applyingSelection else { return }
            let sort = tableView.sortDescriptors.first.flatMap { descriptor in
                descriptor.key.flatMap(PaneSearchColumn.init(rawValue:)).map { PaneSearchSort(column: $0, ascending: descriptor.ascending) }
            }
            shownSort = .some(sort)
            parent.page.setSort(sort)
        }
    }
}
