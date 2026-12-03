import AppKit
import Darwin
import SwiftUI

struct MarkdownPreviewRequest: Hashable, Sendable {
    let paneID: UUID
    let tabID: UUID
    let url: URL
    let bookmark: Data?

    init?(pane: PaneState?) {
        guard let pane, pane.selectedURLs.count == 1, let url = pane.selectedURLs.first,
              url.pathExtension.lowercased() == "md" else { return nil }
        self.paneID = pane.id
        self.tabID = pane.activeTabID
        self.url = url
        self.bookmark = pane.accessBookmark
    }
}

struct MarkdownPreviewBlock: Sendable {
    enum Kind: Equatable, Sendable {
        case paragraph, heading(Int), code, mermaid, mermaidLimit, rule
    }

    let kind: Kind
    let text: AttributedString
    let listMarker: String?
    let listDepth: Int
    let quoteDepth: Int
}

enum MarkdownPreview {
    static let byteLimit = 2 * 1024 * 1024
    static let diagramLimit = 12

    static func load(_ request: MarkdownPreviewRequest) async throws -> [MarkdownPreviewBlock] {
        let worker = Task.detached(priority: .userInitiated) {
            var scope = SecurityScopeSession()
            try scope.add(bookmark: request.bookmark, requestedURLs: [request.url])
            defer { scope.stop() }
            let descriptor = open(request.url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: request.url])
            }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: request.url])
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw MarkdownPreviewError.notRegularFile }
            guard info.st_size <= byteLimit else { throw MarkdownPreviewError.tooLarge }
            var data = Data()
            while data.count <= byteLimit {
                try Task.checkCancellation()
                let chunk = try handle.read(upToCount: min(64 * 1024, byteLimit + 1 - data.count)) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            guard data.count <= byteLimit else { throw MarkdownPreviewError.tooLarge }
            return try parse(TextFileCodec.decode(data).text)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func parse(_ source: String) throws -> [MarkdownPreviewBlock] {
        let parsed = try AttributedString(
            markdown: source, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full)
        )
        var blocks: [MarkdownPreviewBlock] = []
        var seenListItems = Set<Int>()
        var diagramCount = 0
        var runs = parsed.runs.makeIterator()
        var current = runs.next()
        while let first = current {
            try Task.checkCancellation()
            let components = first.presentationIntent?.components ?? []
            var text = AttributedString()
            repeat {
                guard let run = current else { break }
                var part = AttributedString(parsed[run.range])
                if let link = run.link, !canOpen(link) { part.link = nil }
                part.imageURL = nil
                if run.inlinePresentationIntent?.contains(.code) == true {
                    part.font = .system(.body, design: .monospaced)
                }
                text.append(part)
                current = runs.next()
            } while current != nil && (current?.presentationIntent?.components ?? []) == components

            var unordered = false
            var listMarker: String?
            var listDepth = 0
            var quoteDepth = 0
            // Foundation lists the innermost block first.
            for component in components.reversed() {
                switch component.kind {
                case .orderedList: unordered = false; listDepth += 1
                case .unorderedList: unordered = true; listDepth += 1
                case .listItem(let ordinal):
                    listMarker = seenListItems.insert(component.identity).inserted
                        ? (unordered ? "•" : "\(ordinal).") : " "
                case .blockQuote: quoteDepth += 1
                default: break
                }
            }
            let kind: MarkdownPreviewBlock.Kind
            switch components.first?.kind {
            case .header(let level): kind = .heading(level)
            case .codeBlock(let language):
                if language?.lowercased() == "mermaid" {
                    diagramCount += 1
                    kind = diagramCount <= diagramLimit ? .mermaid : .mermaidLimit
                } else {
                    kind = .code
                }
            case .thematicBreak: kind = .rule
            default: kind = .paragraph
            }
            blocks.append(.init(kind: kind, text: text, listMarker: listMarker,
                                listDepth: listDepth, quoteDepth: quoteDepth))
        }
        return blocks
    }

    static func canOpen(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return (scheme == "https" || scheme == "http") && url.host?.isEmpty == false
    }

    @MainActor static func needsRefresh(_ request: MarkdownPreviewRequest, changedDirectory: URL) -> Bool {
        WorkspaceStore.contains(request.url.deletingLastPathComponent(), in: changedDirectory)
            || WorkspaceStore.contains(request.url, in: changedDirectory)
    }
}

enum MarkdownPreviewError: LocalizedError, Equatable {
    case notRegularFile, tooLarge

    var errorDescription: String? {
        switch self {
        case .notRegularFile: L10n.tr("通常の Markdown ファイルを選択してください。")
        case .tooLarge: L10n.tr("Markdown ファイルが表示上限（2 MiB）を超えています。")
        }
    }
}

@MainActor
final class MarkdownPreviewLoadState: ObservableObject {
    struct Key: Hashable {
        let request: MarkdownPreviewRequest?
        let refresh: UUID
    }

    @Published private(set) var result: (Key, Result<[MarkdownPreviewBlock], Error>)?
    private var generation = UUID()

    func load(_ key: Key, using loader: (MarkdownPreviewRequest) async throws -> [MarkdownPreviewBlock] = MarkdownPreview.load) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        result = nil
        guard let request = key.request else { return }
        let loaded: Result<[MarkdownPreviewBlock], Error>
        do { loaded = .success(try await loader(request)) }
        catch { loaded = .failure(error) }
        guard generation == token, !Task.isCancelled else { return }
        result = (key, loaded)
    }
}

struct MarkdownViewerModule: View {
    let pane: PaneState?
    let onClose: () -> Void

    @State private var refresh = UUID()
    @StateObject private var loading = MarkdownPreviewLoadState()

    var body: some View {
        let request = MarkdownPreviewRequest(pane: pane)
        let key = MarkdownPreviewLoadState.Key(request: request, refresh: refresh)
        let width = ModulePanelLayout.policy
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L10n.tr("Markdown ビューア"), systemImage: "doc.richtext").font(.headline)
                Spacer()
                Button { refresh = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .help(L10n.tr("再読み込み"))
                    .disabled(request == nil)
                Button(action: onClose) { Image(systemName: "xmark") }
                    .help(L10n.tr("閉じる"))
            }
            .buttonStyle(.borderless)
            Divider()
            if let request {
                Text(request.url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let result = loading.result, result.0 == key {
                    switch result.1 {
                    case .success(let blocks): MarkdownViewerDocument(blocks: blocks).id(key)
                    case .failure(let error): notice(error.localizedDescription)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                notice(L10n.tr("Markdown ファイル（.md）を1つ選択してください。"))
            }
        }
        .padding(10)
        .frame(minWidth: width.minimumWidth, idealWidth: width.idealWidth, maxWidth: width.maximumWidth,
               maxHeight: .infinity, alignment: .topLeading)
        .task(id: key) {
            await loading.load(key)
        }
        .onReceive(NotificationCenter.default.publisher(for: .quadFinderDirectoryDidChange)) { notification in
            guard let request, let directory = notification.object as? URL,
                  MarkdownPreview.needsRefresh(request, changedDirectory: directory) else { return }
            refresh = UUID()
        }
    }

    private func notice(_ message: String) -> some View {
        Text(message).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MarkdownViewerDocument: View {
    let blocks: [MarkdownPreviewBlock]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 9) {
                ForEach(blocks.indices, id: \.self) { index in
                    let block = blocks[index]
                    HStack(alignment: .top, spacing: 5) {
                        if let marker = block.listMarker {
                            Text(verbatim: marker).foregroundStyle(.secondary)
                                .frame(minWidth: 19, alignment: .trailing)
                        }
                        blockContent(block)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(min(8, max(0, block.listDepth - 1) + block.quoteDepth)) * 12)
                    .overlay(alignment: .leading) {
                        if block.quoteDepth > 0 { Rectangle().fill(.tertiary).frame(width: 2) }
                    }
                }
            }
            .textSelection(.enabled)
        }
        .environment(\.openURL, OpenURLAction { url in
            MarkdownPreview.canOpen(url) ? .systemAction : .discarded
        })
    }

    @ViewBuilder
    private func blockContent(_ block: MarkdownPreviewBlock) -> some View {
        switch block.kind {
        case .heading(let level):
            Text(block.text).font(level == 1 ? .title2 : level == 2 ? .title3 : .headline).bold()
                .accessibilityAddTraits(.isHeader)
        case .code:
            MarkdownCodeBlock(text: String(block.text.characters))
        case .mermaid:
            MermaidPreview(text: String(block.text.characters))
        case .mermaidLimit:
            Text(L10n.tr("Mermaid の描画上限を超えています。")).foregroundStyle(.secondary)
            MarkdownCodeBlock(text: String(block.text.characters))
        case .rule:
            Divider()
        case .paragraph:
            Text(block.text)
        }
    }
}

struct MarkdownCodeBlock: View {
    let text: String

    var body: some View {
        ScrollView(.horizontal) {
            Text(verbatim: text).font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .padding(8)
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
    }
}
