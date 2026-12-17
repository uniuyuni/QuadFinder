import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The pasteboard contract shared by every browser presentation. Keeping it in
/// one place prevents icon/column/tree drags from behaving differently.
enum NativeFileDragPasteboard {
    static let paneItemType = NSPasteboard.PasteboardType(UTType.quadFinderPaneItem.identifier)
    static let batchType = NSPasteboard.PasteboardType(UTType.quadFinderPaneBatch.identifier)

    static func item(for payload: PaneFileDragPayload) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(payload.url.absoluteString, forType: .fileURL)
        if let data = try? JSONEncoder().encode(payload) {
            item.setData(data, forType: paneItemType)
        }
        return item
    }

    static func items(for payloads: [PaneFileDragPayload]) -> [NSPasteboardItem] {
        payloads.map(item(for:))
    }

    static func payloads(from items: [NSPasteboardItem]) -> [PaneFileDragPayload] {
        items.compactMap { item in
            guard let data = item.data(forType: paneItemType) else { return nil }
            return try? JSONDecoder().decode(PaneFileDragPayload.self, from: data)
        }
    }

    static func contents(from pasteboard: NSPasteboard) -> (urls: [URL], sourcePaneID: UUID?) {
        let items = pasteboard.pasteboardItems ?? []
        let payloads = payloads(from: items) + items.flatMap { item -> [PaneFileDragPayload] in
            guard let data = item.data(forType: batchType) else { return [] }
            return (try? JSONDecoder().decode(PaneFileDragBatchPayload.self, from: data))?.payloads ?? []
        }
        let native = (pasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []).map { $0 as URL }
        let urls = Array(Set(native + payloads.map(\.url))).sorted { $0.path < $1.path }
        let source = payloads.first?.sourcePaneID
        return (urls, payloads.allSatisfy { $0.sourcePaneID == source } ? source : nil)
    }

    static func urls(from pasteboard: NSPasteboard) -> [URL] {
        contents(from: pasteboard).urls
    }
}

/// Pure policy used by the AppKit source and unit tests. AppKit uses the
/// returned mask to draw its standard copy/move/link badge next to the cursor.
enum NativeFileDragOperationPolicy {
    static func mask(isInsideApplication: Bool) -> NSDragOperation {
        // The Dock Trash proposes .delete, not .move. Advertising both for an
        // external drag lets normal file destinations negotiate move and lets
        // the Trash accept the same native file-URL pasteboard items.
        // .generic lets Command survive AppKit's modifier narrowing of the mask.
        return isInsideApplication ? [.copy, .move, .link, .generic] : [.copy, .move, .link, .generic, .delete]
    }
}

/// Finder's destination-side decision. The destination must choose one
/// operation (rather than displaying a copy/move chooser), so AppKit can show
/// the matching standard cursor badge while modifiers change during a drag.
enum FinderDragOperationPolicy {
    static func operation(modifiers: NSEvent.ModifierFlags, sameVolume: Bool) -> NSDragOperation {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        if flags.contains([.command, .option]) { return .link }
        if flags.contains(.option) { return .copy }
        if !sameVolume, flags.contains(.command) { return .move }
        return sameVolume ? .move : .copy
    }

    static func sameVolume(sourceURLs: [URL], targetDirectory: URL,
                           resourceValues: (URL) -> AnyHashable? = volumeIdentifier) -> Bool {
        guard !sourceURLs.isEmpty, let target = resourceValues(targetDirectory) else { return false }
        return sourceURLs.allSatisfy { source in
            guard let sourceVolume = resourceValues(source) else { return false }
            return sourceVolume == target
        }
    }

    static func operation(sourceURLs: [URL], targetDirectory: URL,
                          modifiers: NSEvent.ModifierFlags) -> NSDragOperation {
        operation(modifiers: modifiers,
                  sameVolume: sameVolume(sourceURLs: sourceURLs, targetDirectory: targetDirectory))
    }

    private static func volumeIdentifier(_ url: URL) -> AnyHashable? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) as? AnyHashable
    }
}

/// The destination's final decision for a native file drop.  This value is
/// captured while AppKit is accepting the drag and carried through to the
/// operation queue; recomputing it later from `NSApp.currentEvent` can disagree
/// with the cursor AppKit just displayed.
enum FinderDropIntent: Equatable, Sendable {
    case copy
    case move
    case link

    init(_ operation: NSDragOperation) {
        if operation == .link { self = .link }
        else if operation == .move { self = .move }
        else { self = .copy }
    }
}

struct NativeValidatedDrop: Equatable, Sendable {
    let sourceURLs: Set<URL>
    let targetDirectory: URL
    let intent: FinderDropIntent

    init(sourceURLs: [URL], targetDirectory: URL, intent: FinderDropIntent) {
        self.sourceURLs = Set(sourceURLs.map(FileURLIdentity.canonical))
        self.targetDirectory = FileURLIdentity.canonical(targetDirectory)
        self.intent = intent
    }

    func matches(sourceURLs: [URL], targetDirectory: URL) -> Bool {
        matches(sourceURLs: sourceURLs) && FileURLIdentity.isSame(self.targetDirectory, targetDirectory)
    }

    func matches(sourceURLs: [URL]) -> Bool {
        self.sourceURLs == Set(sourceURLs.map(FileURLIdentity.canonical))
    }
}

@MainActor
struct NativeFileDropSession {
    private var sequence: Int?
    private var validated: NativeValidatedDrop?

    mutating func propose(_ info: any NSDraggingInfo, urls: [URL], target: URL) -> NSDragOperation {
        propose(sequence: info.draggingSequenceNumber, urls: urls, target: target,
                allowed: info.draggingSourceOperationMask, modifiers: NSEvent.modifierFlags)
    }

    mutating func propose(sequence: Int, urls: [URL], target: URL,
                          allowed: NSDragOperation, modifiers: NSEvent.ModifierFlags) -> NSDragOperation {
        self.sequence = sequence
        guard !urls.isEmpty else {
            validated = nil
            return []
        }
        let preferred = FinderDragOperationPolicy.operation(sourceURLs: urls, targetDirectory: target, modifiers: modifiers)
        let operation = Self.offeredOperation(preferred, allowed: allowed, modifiers: modifiers)
        guard !operation.isEmpty else {
            validated = nil
            return []
        }
        validated = NativeValidatedDrop(sourceURLs: urls, targetDirectory: target, intent: FinderDropIntent(operation))
        return Self.reportedOperation(operation, allowed: allowed)
    }

    /// AppKit drops the drag when the destination answers with an operation outside the narrowed
    /// mask, so a Command move (mask `.generic`) is answered with `.generic`. The intent recorded
    /// in `validated` still says move or link.
    nonisolated static func reportedOperation(_ operation: NSDragOperation, allowed: NSDragOperation) -> NSDragOperation {
        if operation.isEmpty || allowed.contains(operation) { return operation }
        if allowed.contains(.generic) { return .generic }
        return [NSDragOperation.copy, .link, .move].first(where: allowed.contains) ?? operation
    }

    /// `allowed` is the source's mask as AppKit narrows it by the held keys
    /// (Option → copy, Command → generic), so Command never shows `.move` itself.
    nonisolated static func offeredOperation(_ preferred: NSDragOperation, allowed: NSDragOperation,
                                            modifiers: NSEvent.ModifierFlags) -> NSDragOperation {
        let permitted = switch preferred {
        case .move: !allowed.isDisjoint(with: [.move, .generic])
        case .link: !allowed.isEmpty // a link leaves the source untouched
        default: allowed.contains(preferred)
        }
        if permitted { return preferred }
        if modifiers.intersection([.command, .option]).isEmpty, allowed.contains(.copy) {
            return .copy
        }
        return []
    }

    mutating func accept(sequence: Int, urls: [URL]) -> NativeValidatedDrop? {
        defer { self = Self() }
        guard sequence == self.sequence, let validated, validated.matches(sourceURLs: urls) else { return nil }
        return validated
    }
}

/// The pane handles drops outside its native file views, including empty folders.
struct PaneFileDropArea<Content: View>: NSViewRepresentable {
    let directory: URL?
    @Binding var isTargeted: Bool
    let receiveDrop: ([URL], UUID?, URL, FinderDropIntent) -> Void
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> PaneFileDropHostingView<Content> {
        PaneFileDropHostingView(rootView: content())
    }

    func updateNSView(_ view: PaneFileDropHostingView<Content>, context: Context) {
        view.hostingView.rootView = content()
        view.directory = directory
        view.targeted = { value in
            if isTargeted != value { isTargeted = value }
        }
        view.receiveDrop = receiveDrop
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PaneFileDropHostingView<Content>,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }
}

final class PaneFileDropHostingView<Content: View>: NSView {
    let hostingView: NSHostingView<Content>
    var directory: URL? {
        didSet {
            if directory == nil { drop = NativeFileDropSession() }
        }
    }
    var targeted: ((Bool) -> Void)?
    var receiveDrop: (([URL], UUID?, URL, FinderDropIntent) -> Void)?
    private var drop = NativeFileDropSession()

    init(rootView: Content) {
        hostingView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
        registerForDraggedTypes([.fileURL, NativeFileDragPasteboard.paneItemType, NativeFileDragPasteboard.batchType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { hostingView.intrinsicContentSize }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let directory else {
            draggingExited(sender)
            return []
        }
        let urls = NativeFileDragPasteboard.urls(from: sender.draggingPasteboard)
        let operation = drop.propose(sender, urls: urls, target: directory)
        targeted?(!operation.isEmpty)
        return operation
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        drop = NativeFileDropSession()
        targeted?(false)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { directory != nil }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let content = NativeFileDragPasteboard.contents(from: sender.draggingPasteboard)
        let accepted = drop.accept(sequence: sender.draggingSequenceNumber, urls: content.urls)
        targeted?(false)
        guard let accepted, let directory, FileURLIdentity.isSame(directory, accepted.targetDirectory),
              let receiveDrop else { return false }
        receiveDrop(content.urls, content.sourcePaneID, accepted.targetDirectory, accepted.intent)
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        draggingExited(sender)
    }
}
