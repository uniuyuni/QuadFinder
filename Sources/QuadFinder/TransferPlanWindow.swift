import AppKit
import SwiftUI

@MainActor
final class TransferPlanWindows: ObservableObject {
    private var windows: [UUID: TransferPlanWindow] = [:]

    func present(_ plan: TransferPlanController, onClose: @escaping () -> Void) {
        if let window = windows[plan.id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let id = plan.id
        let window = TransferPlanWindow(plan: plan) { [weak self] in
            self?.windows.removeValue(forKey: id)
            onClose()
        }
        windows[id] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class TransferPlanWindow: NSWindow, NSWindowDelegate {
    private let plan: TransferPlanController
    private let onClose: () -> Void

    init(plan: TransferPlanController, onClose: @escaping () -> Void) {
        self.plan = plan
        self.onClose = onClose
        super.init(contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        title = L10n.format("比較%@", plan.request.kind.localizedTitle)
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 760, height: 500)
        let content = NSHostingController(rootView: TransferPlanView(controller: plan) { [weak self] in
            self?.performClose(nil)
        })
        content.sizingOptions = []
        contentViewController = content
        delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        !plan.isSubmitted
    }

    func windowWillClose(_ notification: Notification) {
        plan.cancel()
        onClose()
    }
}
