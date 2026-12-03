import SwiftUI
import Testing
import WebKit
@testable import QuadFinder

struct MarkdownViewerTests {
    @Test func legacyModuleSettingsAndMarkdownSelection() throws {
        let settings = try JSONDecoder().decode(ModuleSettings.self, from: Data("{}".utf8))
        #expect(!settings.markdownViewer.isVisible)
        var pane = PaneState(currentURL: URL(fileURLWithPath: "/tmp"))
        let markdown = pane.currentURL.appendingPathComponent("README.MD")
        let text = pane.currentURL.appendingPathComponent("README.txt")
        pane.selectedURLs = [markdown]
        #expect(MarkdownPreviewRequest(pane: pane)?.url == markdown)
        pane.selectedURLs = [markdown, text]
        #expect(MarkdownPreviewRequest(pane: pane) == nil)
        pane.selectedURLs = [text]
        #expect(MarkdownPreviewRequest(pane: pane) == nil)
    }

    @Test func documentGroupsSpansAndKeepsCodeAndSafeLinks() throws {
        let blocks = try MarkdownPreview.parse("""
        # Title

        7. Some **bold** text.
           - Nested.

           Continues.

        > [Web](https://example.com) [Local](file:///tmp/note.md) ![Alternate](https://example.com/photo.png)

        ```swift
          let a = 1
        ```

        ```mermaid
        flowchart LR
        A --> B
        ```
        """)
        #expect(blocks.map(\.kind) == [.heading(1), .paragraph, .paragraph, .paragraph, .paragraph, .code, .mermaid])
        #expect(blocks[1].listMarker == "7.")
        #expect(String(blocks[1].text.characters) == "Some bold text.")
        #expect(blocks[2].listDepth == 2)
        #expect(blocks[3].listMarker == " ")
        #expect(blocks[4].quoteDepth == 1)
        #expect(blocks[4].text.runs.compactMap(\.link).map(\.absoluteString) == ["https://example.com"])
        #expect(String(blocks[4].text.characters).contains("Alternate"))
        #expect(String(blocks[5].text.characters) == "  let a = 1\n")
        #expect(String(blocks[6].text.characters).contains("A --> B"))
    }

    @Test func oversizedFileAndCancelledLoadDoNotProduceAPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("large.md")
        try Data(repeating: 65, count: MarkdownPreview.byteLimit + 1).write(to: file)
        var pane = PaneState(currentURL: root)
        pane.selectedURLs = [file]
        let request = try #require(MarkdownPreviewRequest(pane: pane))
        await #expect(throws: MarkdownPreviewError.tooLarge) { try await MarkdownPreview.load(request) }
        try Data("# Title".utf8).write(to: file)
        let blocks = try await MarkdownPreview.load(request)
        #expect(blocks.first?.kind == .heading(1))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MarkdownPreview.load(request)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test @MainActor func retargetingASymlinkRefreshesThePreviewFromItsOwnDirectory() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let selected = root.appendingPathComponent("selected", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try manager.createDirectory(at: selected, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        let link = selected.appendingPathComponent("preview.md")
        let target = outside.appendingPathComponent("target.md")
        try Data("# target".utf8).write(to: target)
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        var pane = PaneState(currentURL: selected)
        pane.selectedURLs = [link]
        let request = try #require(MarkdownPreviewRequest(pane: pane))
        #expect(MarkdownPreview.needsRefresh(request, changedDirectory: selected))
        #expect(MarkdownPreview.needsRefresh(request, changedDirectory: outside))
    }

    @Test(arguments: [false, true])
    @MainActor func lateMarkdownLoadCannotReplaceNewerResult(failsLate: Bool) async throws {
        var pane = PaneState(currentURL: URL(fileURLWithPath: "/tmp"))
        pane.selectedURLs = [pane.currentURL.appendingPathComponent("old.md")]
        let old = MarkdownPreviewLoadState.Key(request: MarkdownPreviewRequest(pane: pane), refresh: UUID())
        pane.selectedURLs = [pane.currentURL.appendingPathComponent("new.md")]
        let new = MarkdownPreviewLoadState.Key(request: MarkdownPreviewRequest(pane: pane), refresh: UUID())
        let state = MarkdownPreviewLoadState()
        let (started, signal) = AsyncStream<Void>.makeStream()
        var resumeOld: CheckedContinuation<Void, Never>?
        let slow = Task {
            await state.load(old) { _ in
                await withCheckedContinuation { continuation in
                    resumeOld = continuation
                    signal.yield()
                    signal.finish()
                }
                if failsLate { throw MarkdownPreviewError.tooLarge }
                return try MarkdownPreview.parse("# Old")
            }
        }
        for await _ in started { break }
        await state.load(new) { _ in try MarkdownPreview.parse("# New") }
        resumeOld?.resume()
        await slow.value
        let result = try #require(state.result)
        #expect(result.0 == new)
        #expect(try result.1.get().first.map { String($0.text.characters) } == "New")
    }

    @Test @MainActor func bundledMermaidRendersAndInvalidDiagramFailsIndependently() async throws {
        let examples = [
            ("flowchart LR\nA --> B\nclick A \"https://example.com\"", true),
            ("sequenceDiagram\nAlice->>Bob: Hello", true),
            ("classDiagram\nAnimal <|-- Cat", true),
            ("stateDiagram-v2\n[*] --> Ready", true),
            ("erDiagram\nCUSTOMER ||--o{ ORDER : places", true),
            ("gantt\n    title Plan\n    dateFormat YYYY-MM-DD\n    Task :a1, 2026-01-01, 1d", true),
            ("not-a-mermaid-diagram", false),
            ("flowchart LR\n" + (0...500).map { "a\($0) --> b\($0)" }.joined(separator: "\n"), false)
        ]
        for (source, valid) in examples {
            var height: CGFloat?
            var failure: String?
            let host = NSHostingView(rootView: MermaidWebView(text: source, dark: false, onHeight: {
                height = $0
            }, onFailure: { failure = $0 }).frame(width: 360, height: 220))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 220),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            let deadline = ContinuousClock.now + .seconds(10)
            while height == nil, failure == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            if valid {
                #expect(failure == nil && height != nil, "\(source)")
                if source.hasPrefix("flowchart") {
                    func findWebView(_ view: NSView) -> WKWebView? {
                        (view as? WKWebView) ?? view.subviews.lazy.compactMap(findWebView).first
                    }
                    let webView = try #require(findWebView(host))
                    let result = try await webView.evaluateJavaScript("document.querySelectorAll('svg a[href]').length")
                    #expect(result as? Int == 0)
                    let blocked = try await webView.callAsyncJavaScript("""
                        return await new Promise(resolve => {
                            document.addEventListener('securitypolicyviolation', event => {
                                if (event.effectiveDirective === 'img-src') resolve(true);
                            }, { once: true });
                            const image = document.createElement('img');
                            image.src = 'http://127.0.0.1:9/diagram.png';
                            document.body.appendChild(image);
                            setTimeout(() => resolve(false), 1000);
                        });
                        """, arguments: [:], in: nil, contentWorld: .page)
                    #expect(blocked as? Bool == true)
                }
            } else {
                #expect(height == nil)
                let expected = source.hasPrefix("flowchart")
                    ? "Mermaid の描画上限を超えています。" : "Mermaid の記法または図の種類を確認してください。"
                #expect(failure == L10n.tr(expected))
            }
        }
    }

    @Test @MainActor func malformedMermaidDoesNotRemoveNeighboringDiagramsFromDocument() async throws {
        let blocks = try MarkdownPreview.parse("""
        # Before

        ```mermaid
        flowchart LR
        A --> B
        ```

        ```mermaid
        not-a-mermaid-diagram
        ```

        # After

        ```mermaid
        sequenceDiagram
        Alice->>Bob: Hello
        ```
        """)
        let host = NSHostingView(rootView: MarkdownViewerDocument(blocks: blocks).frame(width: 420, height: 950))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 950),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func webViews(_ view: NSView) -> [WKWebView] {
            if let web = view as? WKWebView { return [web] }
            return view.subviews.flatMap(webViews)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        var rendered = 0
        repeat {
            try await Task.sleep(for: .milliseconds(40))
            let web = webViews(host)
            guard web.count == 2, web.allSatisfy({ !$0.isLoading }) else { continue }
            rendered = 0
            for view in web {
                if (try? await view.evaluateJavaScript("Boolean(document.querySelector('#diagram > svg'))")) as? Bool == true {
                    rendered += 1
                }
            }
        } while rendered < 2 && ContinuousClock.now < deadline
        #expect(rendered == 2)
        #expect(webViews(host).count == 2)
    }
}
