import AppKit
import SwiftUI

/// A draft (`page == nil`) shows only the field; a search page also shows its results.
struct PaneFileSearchView: View {
    let root: URL
    let page: PaneSearchPage?
    let start: (String) -> Void
    let retry: () -> Void
    let close: () -> Void
    let act: (PaneSearchPage, PaneFileSearchResult, PaneFileSearchResult.Action) -> Void

    /// Starts as the page's query; an edit left unsubmitted is dropped with the view.
    @State private var query: String

    init(root: URL, page: PaneSearchPage?, start: @escaping (String) -> Void, retry: @escaping () -> Void,
         close: @escaping () -> Void,
         act: @escaping (PaneSearchPage, PaneFileSearchResult, PaneFileSearchResult.Action) -> Void) {
        self.root = root
        self.page = page
        self.start = start
        self.retry = retry
        self.close = close
        self.act = act
        _query = State(initialValue: page?.queryText ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PaneSearchField(text: $query, focusesOnAppear: page == nil, submit: search)
                    .frame(height: 24)
                Button(L10n.tr("検索")) { search(query) }
                    .disabled(PaneFileSearchQuery(query) == nil)
                if let page { PaneSearchCancelButton(page: page) }
                Button(action: close) { Image(systemName: "xmark") }
                    .accessibilityLabel(L10n.tr("検索を閉じる"))
                    .help(L10n.tr("検索を閉じる"))
            }
            let path = L10n.format("検索対象 %@", root.path)
            Text(path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
            if let page {
                PaneSearchPageContent(page: page, retry: retry, act: { act(page, $0, $1) })
            } else {
                Spacer()
            }
        }
        .padding(8)
    }

    private func search(_ query: String) {
        guard PaneFileSearchQuery(query) != nil else { return }
        start(query)
    }
}

private struct PaneSearchCancelButton: View {
    @ObservedObject var page: PaneSearchPage

    var body: some View {
        if page.isRunning { Button(L10n.tr("中止")) { page.interrupt() } }
    }
}

private struct PaneSearchPageContent: View {
    @ObservedObject var page: PaneSearchPage
    let retry: () -> Void
    let act: (PaneFileSearchResult, PaneFileSearchResult.Action) -> Void

    var body: some View {
        if page.isReleased {
            VStack(spacing: 8) {
                Spacer()
                Text(L10n.tr("結果は保持されていません")).foregroundStyle(.secondary)
                Button(L10n.tr("再検索"), action: retry)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            PaneSearchResultTable(page: page, interruptedFolders: interruptedFolders,
                                  selection: $page.selection, retry: retry) { index in
                guard !page.isCheckingResult, page.results.indices.contains(index) else { return }
                page.selection = index
                actOnSelection(primaryAction(page.results[index]))
            }
        }
        if let status {
            Text(status).font(.caption)
        }
        if let issue = page.actionIssue {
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
        .disabled(selectedResult == nil || page.isCheckingResult)
    }

    private var interruptedFolders: Int? {
        if case .finished(.interrupted(let unreadable)) = page.phase { unreadable } else { nil }
    }

    private var selectedResult: PaneFileSearchResult? {
        page.selection.flatMap { page.results.indices.contains($0) ? page.results[$0] : nil }
    }

    @ViewBuilder
    private var resultButtons: some View {
        let isFolder = selectedResult?.kind == .folder
        Button(L10n.tr(isFolder ? "このフォルダを開く" : selectedResult?.isArchive == true ? "展開…" : "開く")) {
            selectedResult.map { actOnSelection(primaryAction($0)) }
        }
        Button(L10n.tr("保存先フォルダに移動")) { actOnSelection(.showFolder) }
        if page.isCheckingResult { ProgressView().controlSize(.small) }
    }

    private func primaryAction(_ result: PaneFileSearchResult) -> PaneFileSearchResult.Action {
        result.kind == .folder ? .openFolder : .open
    }

    private func actOnSelection(_ action: PaneFileSearchResult.Action) {
        if let selectedResult { act(selectedResult, action) }
    }

    private var status: String? {
        let count = Int64(page.resultCount)
        switch page.phase {
        case .waiting: return L10n.tr("前の検索の読み取りが終わるまで待機中")
        case .scanning: return L10n.format("検索中（%lld件）", count)
        case .finished(.complete): return count == 0
            ? L10n.tr("一致する項目がありません") : L10n.format("%lld件一致", count)
        case .finished(.partial(let unreadable)):
            return L10n.format("部分結果（%1$lld件一致、未検索のフォルダ %2$lld件）", count, Int64(unreadable))
        case .finished(.rootFailed): return L10n.tr("検索対象のフォルダを読み取れません")
        case .finished(.interrupted): return page.isReleased ? L10n.format("%lld件一致", count) : nil
        }
    }
}

private struct PaneSearchField: NSViewRepresentable {
    @Binding var text: String
    var focusesOnAppear: Bool
    var submit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = SearchTextField(string: text)
        field.focusesOnAppear = focusesOnAppear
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
        var focusesOnAppear = true
        private var requestedFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, focusesOnAppear, !requestedFocus else { return }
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
