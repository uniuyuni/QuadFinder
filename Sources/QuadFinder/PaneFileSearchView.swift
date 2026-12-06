import AppKit
import SwiftUI

struct PaneFileSearchView: View {
    @ObservedObject var model: PaneFileSearchModel
    let origin: PaneFileSearchOrigin
    let start: (String) -> Void
    let retry: () -> Void
    let close: () -> Void
    let act: (PaneFileSearchResult, PaneFileSearchResult.Action) -> Void

    @State private var query = ""
    /// Index into `model.results`, which only grows during one search.
    @State private var selection: Int?
    private var isRunning: Bool { model.phase == .waiting || model.phase == .scanning }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PaneSearchField(text: $query, submit: search)
                    .frame(height: 24)
                Button(L10n.tr("検索")) { search(query) }
                    .disabled(PaneFileSearchQuery(query) == nil)
                if isRunning { Button(L10n.tr("中止")) { model.cancel() } }
                Button(action: close) { Image(systemName: "xmark") }
                    .accessibilityLabel(L10n.tr("検索を閉じる"))
                    .help(L10n.tr("検索を閉じる"))
            }
            let path = L10n.format("検索対象 %@", origin.root.path)
            Text(path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
            PaneSearchResultTable(model: model, interruptedFolders: interruptedFolders, selection: $selection,
                                  retry: {
                                      selection = nil
                                      retry()
                                  })
            if let status {
                Text(status).font(.caption)
            }
            if let issue = model.actionIssue {
                Text(L10n.tr(issue == .unverified
                    ? "項目の同一性を確認できません。再検索してください。"
                    : "項目が移動または差し替えられました。再検索してください。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { resultButtons }
                VStack(alignment: .leading) { resultButtons }
            }
            .disabled(selectedResult == nil || model.isCheckingResult)
        }
        .padding(8)
    }

    private var interruptedFolders: Int? {
        if case .finished(.interrupted(let unreadable)) = model.phase { unreadable } else { nil }
    }

    private var selectedResult: PaneFileSearchResult? {
        selection.flatMap { model.results.indices.contains($0) ? model.results[$0] : nil }
    }

    @ViewBuilder
    private var resultButtons: some View {
        Button(L10n.tr(selectedResult?.isArchive == true ? "展開…" : "開く")) {
            actOnSelection(selectedResult?.kind == .folder ? .openFolder : .open)
        }
        Button(L10n.tr("保存先フォルダに移動")) { actOnSelection(.showFolder) }
        if model.isCheckingResult { ProgressView().controlSize(.small) }
    }

    private func search(_ query: String) {
        guard PaneFileSearchQuery(query) != nil else { return }
        selection = nil
        start(query)
    }

    private func actOnSelection(_ action: PaneFileSearchResult.Action) {
        if let selectedResult { act(selectedResult, action) }
    }

    private var status: String? {
        let count = Int64(model.results.count)
        switch model.phase {
        case .ready: return nil
        case .waiting: return L10n.tr("前の検索の読み取りが終わるまで待機中")
        case .scanning: return L10n.format("検索中（%lld件）", count)
        case .finished(.complete): return count == 0
            ? L10n.tr("一致する項目がありません") : L10n.format("%lld件一致", count)
        case .finished(.partial(let unreadable)):
            return L10n.format("部分結果（%1$lld件一致、未検索のフォルダ %2$lld件）", count, Int64(unreadable))
        case .finished(.rootFailed): return L10n.tr("検索対象のフォルダを読み取れません")
        case .finished(.interrupted): return nil
        }
    }
}

private struct PaneSearchField: NSViewRepresentable {
    @Binding var text: String
    var submit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = SearchTextField(string: text)
        field.placeholderString = L10n.tr("ファイル名")
        field.setAccessibilityLabel(L10n.tr("ファイル名"))
        field.usesSingleLineMode = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    private final class SearchTextField: NSTextField {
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

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaneSearchField

        init(_ parent: PaneSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            parent.text = textView.string
            parent.submit(textView.string)
            return true
        }
    }
}
