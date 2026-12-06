import AppKit
import SwiftUI

enum PaneInputRoutingPolicy {
    static func allowsFileCommands(isActivePane: Bool, isShowingSearch: Bool) -> Bool {
        isActivePane && !isShowingSearch
    }

    static func keyboardTransferKind(characters: String?, isActivePane: Bool, isTextEditing: Bool) -> FileOperationKind? {
        guard isActivePane, !isTextEditing else { return nil }
        switch characters?.unicodeScalars.first?.value {
        case UInt32(NSF5FunctionKey): return .copy
        case UInt32(NSF6FunctionKey): return .move
        default: return nil
        }
    }

    static func shouldHandleQuickLook(isActivePane: Bool, isTextEditing: Bool) -> Bool {
        isActivePane && !isTextEditing
    }

    static func shouldSelectAllInPane(isActivePane: Bool, firstResponderHandledAction: Bool) -> Bool {
        isActivePane && !firstResponderHandledAction
    }

    static func finderKeyAction(characters: String?, modifiers: NSEvent.ModifierFlags) -> FinderContextAction? {
        if modifiers == .command, characters?.unicodeScalars.first?.value == UInt32(NSDownArrowFunctionKey) {
            return .open
        }
        return modifiers.isEmpty && characters == "\r" ? .rename : nil
    }
}

/// Mouse-driven opening is intentionally URL-based, never selection-based.
/// Native browser views may emit a request only after their own exact content
/// hit test succeeds. Keyboard and menu commands use their separate selection
/// command path and do not manufacture this request.
struct PointerOpenRequest: Equatable, Sendable {
    enum HitRegion: Equatable, Sendable {
        case content
        case disclosure
        case rowWhitespace
        case metadataColumn
        case background
        case chrome
    }

    let url: URL
    let hitRegion: HitRegion

    var contentURL: URL? { hitRegion == .content ? url : nil }
}

extension Notification.Name {
    static let quadFinderSelectAllInActivePane = Notification.Name("QuadFinder.selectAllInActivePane")
    static let quadFinderPaneMenuCommand = Notification.Name("QuadFinder.paneMenuCommand")
}

enum PaneMenuCommand: Sendable {
    case file(FinderContextAction)
    case addTab, back, forward, parentFolder, enterPath, toggleHidden
    case viewStyle(FileViewStyle)
}

/// Observes pane events without participating in hit testing.  Returning the
/// original NSEvent is important: native List selection and SwiftUI drag
/// recognition remain the sole owners of mouse input.
struct PaneInputRouter: NSViewRepresentable {
    let isActivePane: () -> Bool
    let isShowingSearch: () -> Bool
    let activate: () -> Void
    let toggleQuickLook: () -> Void
    let selectAllVisible: () -> Void
    let transferSelection: (FileOperationKind) -> Void
    let performFinderAction: (FinderContextAction) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PassthroughView {
        let view = PassthroughView()
        context.coordinator.install(for: view)
        updateCoordinator(context.coordinator)
        return view
    }

    func updateNSView(_ nsView: PassthroughView, context: Context) {
        updateCoordinator(context.coordinator)
    }

    static func dismantleNSView(_ nsView: PassthroughView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    private func updateCoordinator(_ coordinator: Coordinator) {
        coordinator.isActivePane = isActivePane
        coordinator.isShowingSearch = isShowingSearch
        coordinator.activate = activate
        coordinator.toggleQuickLook = toggleQuickLook
        coordinator.selectAllVisible = selectAllVisible
        coordinator.transferSelection = transferSelection
        coordinator.performFinderAction = performFinderAction
    }

    final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        weak var view: NSView?
        var monitor: Any?
        var isActivePane: () -> Bool = { false }
        var isShowingSearch: () -> Bool = { false }
        var activate: () -> Void = {}
        var toggleQuickLook: () -> Void = {}
        var selectAllVisible: () -> Void = {}
        var transferSelection: (FileOperationKind) -> Void = { _ in }
        var performFinderAction: (FinderContextAction) -> Bool = { _ in false }
        var selectAllObserver: NSObjectProtocol?

        func install(for view: NSView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.observe(event) ?? false }
                return consumed ? nil : event
            }
            selectAllObserver = NotificationCenter.default.addObserver(
                forName: .quadFinderSelectAllInActivePane, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          PaneInputRoutingPolicy.shouldSelectAllInPane(
                            isActivePane: self.allowsFileCommands, firstResponderHandledAction: false
                          ) else { return }
                    self.selectAllVisible()
                }
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let selectAllObserver { NotificationCenter.default.removeObserver(selectAllObserver) }
            selectAllObserver = nil
        }

        private var allowsFileCommands: Bool {
            PaneInputRoutingPolicy.allowsFileCommands(isActivePane: isActivePane(), isShowingSearch: isShowingSearch())
        }

        private func observe(_ event: NSEvent) -> Bool {
            guard let view, let window = view.window, event.window === window else { return false }
            switch event.type {
            case .leftMouseDown, .rightMouseDown:
                let local = view.convert(event.locationInWindow, from: nil)
                guard view.bounds.contains(local) else { return false }
                activate()
                // Opening is deliberately not routed here. This monitor covers
                // the whole pane, so using its double-click to open the current
                // selection makes unrelated whitespace, metadata columns and
                // disclosure controls open a previously selected file. Each
                // native browser owns hit-testing and sends an explicit item.
                return false
            case .keyDown:
                // Function keys carry the numeric-pad flag in some layouts.
                let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
                let responder = window.firstResponder
                let isTextEditing = AppCommandRouting.isTextInput(responder)
                let active = allowsFileCommands
                let isFileBrowser = responder is NativeFileNSTableView
                    || responder is NativeFileNSOutlineView
                    || responder is NativeFileNSCollectionView
                if active, isFileBrowser,
                   window.attachedSheet == nil, !event.isARepeat,
                   let action = PaneInputRoutingPolicy.finderKeyAction(characters: event.charactersIgnoringModifiers,
                                                                       modifiers: modifiers),
                   performFinderAction(action) {
                    return true
                }
                guard modifiers.isEmpty else { return false }
                if event.keyCode == 49,
                   PaneInputRoutingPolicy.shouldHandleQuickLook(isActivePane: active, isTextEditing: isTextEditing) {
                    toggleQuickLook()
                    return true
                }
                if let kind = PaneInputRoutingPolicy.keyboardTransferKind(characters: event.charactersIgnoringModifiers,
                                                                         isActivePane: active, isTextEditing: isTextEditing) {
                    transferSelection(kind)
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}
