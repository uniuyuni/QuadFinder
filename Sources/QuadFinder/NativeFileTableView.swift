import AppKit
import SwiftUI

enum NativeFileMetadataText {
    static let dateFormatter: DateFormatter = {
        let value = DateFormatter()
        value.locale = .autoupdatingCurrent
        value.dateStyle = .short
        value.timeStyle = .short
        return value
    }()

    static func size(_ item: FileItem) -> String {
        guard (!item.isDirectory || item.isPackage), let size = item.size else { return "—" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    static func modified(_ item: FileItem) -> String {
        item.modificationDate.map(dateFormatter.string(from:)) ?? "—"
    }
    static func cloud(_ item: FileItem) -> String {
        guard item.isUbiquitous else { return "" }
        switch item.cloudDownloadStatus {
        case URLUbiquitousItemDownloadingStatus.current.rawValue: return L10n.tr("端末内")
        case URLUbiquitousItemDownloadingStatus.downloaded.rawValue: return L10n.tr("ダウンロード済み")
        case URLUbiquitousItemDownloadingStatus.notDownloaded.rawValue: return L10n.tr("クラウドのみ")
        case .some(let status) where status.localizedCaseInsensitiveContains("download"): return L10n.tr("ダウンロード中")
        default: return L10n.tr("状態不明")
        }
    }
}

/// A Finder-style browser whose selection and drag session are both owned by
/// NSTableView.  Do not add SwiftUI gestures or event monitors around this view.
struct NativeFileTableView: NSViewRepresentable {
    /// Rows are redrawn with fresh Git marks when a repository's status changes.
    @ObservedObject var gitStatus = GitStatusStore.shared
    let paneID: UUID
    let currentDirectory: URL
    let items: [FileItem]
    @Binding var selection: Set<URL>
    let activate: () -> Void
    let open: (FileItem) -> Void
    let receiveDrop: ([URL], UUID?, URL, FinderDropIntent) -> Void
    let trashDropped: ([URL]) -> Void
    var showsHeader = false
    var sortDescriptor: FileSortDescriptor? = nil
    var selectSort: ((FileSortField) -> Void)? = nil
    var contextMenu: NativeFinderContextMenuConfiguration? = nil
    var visibleFinderTagColors = FinderTagColor.all

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        Self.makeScrollView(coordinator: context.coordinator)
    }

    @MainActor static func makeScrollView(coordinator: Coordinator) -> NSScrollView {
        let table = NativeFileNSTableView()
        table.owner = coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 18
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.headerView = coordinator.parent.showsHeader ? NSTableHeaderView() : nil
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.openSelected)
        table.registerForDraggedTypes([.fileURL, NativeFileDragPasteboard.paneItemType])
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: true)
        table.setDraggingSourceOperationMask([.copy, .move, .delete, .link], forLocal: false)

        if coordinator.parent.showsHeader {
            configureNativeFileColumns(on: table, paneID: coordinator.parent.paneID, mode: "list")
        } else {
            let column = NSTableColumn(identifier: NativeFileColumn.name.identifier)
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
        }

        let scroll = NativeFileScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let table = scroll.documentView as? NativeFileNSTableView else { return }
        context.coordinator.reload(table)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeFileTableView
        weak var table: NativeFileNSTableView?
        private var applyingSelection = false
        private var revealer = SelectionRevealer()
        private var contextClickedURL: URL?
        fileprivate var permitsCurrentMouseDrag = true
        private var drop = NativeFileDropSession()

        init(_ parent: NativeFileTableView) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard parent.items.indices.contains(row) else { return nil }
            let item = parent.items[row]
            guard let kind = tableColumn.flatMap({ NativeFileColumn(rawValue: $0.identifier.rawValue) }) else { return nil }
            let id = NSUserInterfaceItemIdentifier("NativeFileCell.\(kind.rawValue)")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id, kind: kind)
            if kind == .name {
                cell.imageView?.image = NSWorkspace.shared.icon(forFile: item.url.path)
                GitBadgeView.badge(on: cell.imageView)?.configure(GitStatusStore.shared.state(for: item.url))
                cell.subviews.compactMap { $0 as? FinderTagDotsView }.first?
                    .configure(item.finderTagColors, visibleColors: parent.visibleFinderTagColors)
                cell.constraints.first { $0.identifier == "FileIconInset" }?.constant =
                    4 + (parent.visibleFinderTagColors.isEmpty ? 0 : FinderTagDotsView.gutterWidth)
            }
            cell.textField?.stringValue = text(for: item, column: kind)
            cell.toolTip = item.url.path
            return cell
        }

        private func text(for item: FileItem, column: NativeFileColumn) -> String {
            switch column { case .name: item.name; case .size: NativeFileMetadataText.size(item); case .modificationDate: NativeFileMetadataText.modified(item); case .cloud: NativeFileMetadataText.cloud(item) }
        }

        private func makeCell(_ id: NSUserInterfaceItemIdentifier, kind: NativeFileColumn) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            text.lineBreakMode = .byTruncatingMiddle
            text.font = .systemFont(ofSize: 11.5)
            cell.textField = text
            cell.addSubview(text)
            if kind == .name {
                let image = NSImageView(); image.translatesAutoresizingMaskIntoConstraints = false; image.imageScaling = .scaleProportionallyUpOrDown
                cell.imageView = image; cell.addSubview(image)
                _ = GitBadgeView.install(on: image)
                let inset = image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4)
                inset.identifier = "FileIconInset"
                NSLayoutConstraint.activate([inset, image.centerYAnchor.constraint(equalTo: cell.centerYAnchor), image.widthAnchor.constraint(equalToConstant: 14), image.heightAnchor.constraint(equalToConstant: 14), text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5)])
                FinderTagDotsView().install(in: cell, centeredOn: cell.centerYAnchor)
            } else { text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4).isActive = true }
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4).isActive = true
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
            text.alignment = kind == .size ? .right : .left
            return cell
        }

        private func metadataLabel(tag: Int, alignment: NSTextAlignment = .left) -> NSTextField {
            let label = NSTextField(labelWithString: "")
            label.translatesAutoresizingMaskIntoConstraints = false
            label.tag = tag
            label.font = .systemFont(ofSize: 11.5)
            label.textColor = .secondaryLabelColor
            label.alignment = alignment
            label.lineBreakMode = .byTruncatingTail
            return label
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, let table else { return }
            commitSelection(table.selectedRowIndexes)
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let key = tableView.sortDescriptors.first?.key, let column = NativeFileColumn(rawValue: key) else { return }
            parent.selectSort?(column.sortField)
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
                  let kind = NativeFileColumn(rawValue: column.identifier.rawValue) else { return }
            NativeColumnWidthStore().save(column.width, paneID: parent.paneID, mode: "list", column: kind)
        }

        func commitSelection(_ indexes: IndexSet) {
            guard !applyingSelection else { return }
            parent.activate()
            parent.selection = Set(indexes.compactMap {
                parent.items.indices.contains($0) ? parent.items[$0].url : nil
            })
        }

        func applySelection(to table: NSTableView) {
            let indexes = IndexSet(parent.items.indices.filter { parent.selection.contains(parent.items[$0].url) })
            guard indexes != table.selectedRowIndexes else { return }
            applyingSelection = true
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            applyingSelection = false
            revealer.reveal(parent.selection, rows: indexes, in: table)
        }

        func reload(_ table: NSTableView) {
            updateSortIndicator(table)
            applyingSelection = true
            table.reloadData()
            let indexes = IndexSet(parent.items.indices.filter { parent.selection.contains(parent.items[$0].url) })
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            applyingSelection = false
            revealer.reveal(parent.selection, rows: indexes, in: table)
        }

        private func updateSortIndicator(_ table: NSTableView) {
            updateNativeSortIndicator(on: table, sort: parent.sortDescriptor)
        }

        func dragEnded(_ session: NSDraggingSession, operation: NSDragOperation) {
            guard operation.contains(.delete) else { return }
            let urls = (session.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []).map { $0 as URL }
            if !urls.isEmpty { parent.trashDropped(urls) }
        }

        @objc func openSelected() {
            guard let table, let event = NSApp.currentEvent else { return }
            openDoubleClicked(at: table.convert(event.locationInWindow, from: nil))
        }

        /// Opens only when the pointer is over the icon or rendered filename.
        /// A row, metadata column, or the current selection is never a fallback.
        func openDoubleClicked(at point: NSPoint) {
            guard let table,
                  NativeFileNameHitTesting.itemIndex(at: point, in: table) != nil else { return }
            let row = table.row(at: point)
            guard parent.items.indices.contains(row) else { return }
            let item = parent.items[row]
            let request = PointerOpenRequest(url: item.url, hitRegion: .content)
            guard request.contentURL == item.url else { return }
            parent.open(item)
        }

        func menu(for row: Int) -> NSMenu? {
            guard let table, parent.items.indices.contains(row), let configuration = parent.contextMenu else { return nil }
            if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            let clicked = parent.items[row].url
            contextClickedURL = clicked
            return makeNativeFinderContextMenu(clickedURL: clicked, selection: parent.selection,
                                               configuration: configuration, target: self,
                                               action: #selector(performMenuAction(_:)))
        }

        @objc private func performMenuAction(_ sender: NSMenuItem) {
            if let command = sender.representedObject as? NativeOpenWithCommand,
               let clicked = contextClickedURL, let configuration = parent.contextMenu {
                configuration.openWith(command.applicationURL, clicked, parent.selection)
                return
            }
            if let command = sender.representedObject as? GitMenuCommand,
               let clicked = contextClickedURL, let configuration = parent.contextMenu {
                configuration.performGit(command.action, clicked, parent.selection)
                return
            }
            guard let raw = sender.representedObject as? String,
                  let action = FinderContextAction(rawValue: raw),
                  let clicked = contextClickedURL,
                  let configuration = parent.contextMenu else { return }
            configuration.perform(action, clicked, parent.selection)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard permitsCurrentMouseDrag, parent.items.indices.contains(row) else { return nil }
            return NativeFileDragPasteboard.item(for: .init(sourcePaneID: parent.paneID, url: parent.items[row].url))
        }

        fileprivate func prepareMouseDown(at point: NSPoint, selectedRows: IndexSet) {
            let row = table?.row(at: point) ?? -1
            permitsCurrentMouseDrag = NativeFileRowDragPolicy.canDrag(
                row: row,
                nameHitRow: table.flatMap { NativeFileNameHitTesting.itemIndex(at: point, in: $0) },
                selectedRowsBeforeMouseDown: selectedRows
            )
        }

        private func dropTarget(row: Int) -> URL {
            NativeFileDropTarget.resolve(row: row, items: parent.items,
                                         currentDirectory: parent.currentDirectory)
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            let pointerRow = tableView.row(at: tableView.convert(info.draggingLocation, from: nil))
            let target = dropTarget(row: pointerRow)
            if target == parent.currentDirectory {
                tableView.setDropRow(-1, dropOperation: .on)
            } else {
                tableView.setDropRow(pointerRow, dropOperation: .on)
            }
            let urls = NativeFileDragPasteboard.urls(from: info.draggingPasteboard)
            return drop.propose(info, urls: urls, target: target)
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let content = NativeFileDragPasteboard.contents(from: info.draggingPasteboard)
            guard let accepted = drop.accept(sequence: info.draggingSequenceNumber, urls: content.urls) else { return false }
            parent.receiveDrop(content.urls, content.sourcePaneID, accepted.targetDirectory, accepted.intent)
            return true
        }
    }
}

enum NativeFileRowDragPolicy {
    static func canDrag(row: Int, nameHitRow: Int?, selectedRowsBeforeMouseDown: IndexSet) -> Bool {
        row >= 0 && (nameHitRow == row || selectedRowsBeforeMouseDown.contains(row))
    }
}

enum NativeFileDropTarget {
    static func resolve(row: Int, items: [FileItem], currentDirectory: URL) -> URL {
        guard items.indices.contains(row) else { return currentDirectory }
        let item = items[row]
        return item.isDirectory && !item.isPackage && !item.isSymbolicLink
            ? item.url : currentDirectory
    }
}

@MainActor enum NativeFileNameHitTesting {
    static func itemIndex(at point: NSPoint, in table: NSTableView) -> Int? {
        let row = table.row(at: point)
        let column = table.column(at: point)
        guard row >= 0, column >= 0,
              table.tableColumns.indices.contains(column),
              table.tableColumns[column].identifier == NativeFileColumn.name.identifier,
              let cell = table.view(atColumn: column, row: row,
                                    makeIfNecessary: false) as? NSTableCellView else { return nil }
        let local = cell.convert(point, from: table)
        let imageHit = cell.imageView.map {
            $0.frame.insetBy(dx: -2, dy: -2).contains(local)
        } ?? false
        let textHit = cell.textField.map {
            renderedTextRect(for: $0).insetBy(dx: -2, dy: -2).contains(local)
        } ?? false
        return imageHit || textHit ? row : nil
    }

    private static func renderedTextRect(for field: NSTextField) -> NSRect {
        let measured = field.attributedStringValue.size()
        let width = min(field.bounds.width, ceil(measured.width) + 1)
        let height = min(field.bounds.height, max(ceil(measured.height), 1))
        let local: NSRect
        switch field.alignment {
        case .center:
            local = NSRect(x: (field.bounds.width - width) / 2,
                           y: (field.bounds.height - height) / 2,
                           width: width, height: height)
        case .right:
            local = NSRect(x: field.bounds.width - width,
                           y: (field.bounds.height - height) / 2,
                           width: width, height: height)
        default:
            local = NSRect(x: 0, y: (field.bounds.height - height) / 2,
                           width: width, height: height)
        }
        return field.convert(local, to: field.superview)
    }
}

@MainActor final class NativeFileNSTableView: NSTableView {
    weak var owner: NativeFileTableView.Coordinator?

    override func mouseDown(with event: NSEvent) {
        owner?.parent.activate()
        owner?.prepareMouseDown(at: convert(event.locationInWindow, from: nil),
                                selectedRows: selectedRowIndexes)
        super.mouseDown(with: event) // AppKit owns click, modifiers and drag threshold.
        owner?.permitsCurrentMouseDrag = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return row >= 0 ? owner?.menu(for: row) : nil
    }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        NativeFileDragOperationPolicy.mask(isInsideApplication: context == .withinApplication)
    }

    override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { false }
    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        owner?.dragEnded(session, operation: operation)
    }
}

/// Scrolls to a selection made elsewhere (Show Original, a new item) once its
/// rows are listed. A selection that already shows a row is left where it is.
struct SelectionRevealer {
    private var revealed: Set<URL> = []

    @MainActor mutating func reveal(_ selection: Set<URL>, rows: IndexSet, in table: NSTableView) {
        guard selection != revealed else { return }
        if selection.isEmpty { revealed = []; return }
        guard let first = rows.first else { return }
        revealed = selection
        let visible = table.rows(in: table.visibleRect)
        if !rows.contains(where: { NSLocationInRange($0, visible) }) { table.scrollRowToVisible(first) }
    }
}
