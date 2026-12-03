import SwiftUI
import WebKit

struct MermaidPreview: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        MermaidDiagramPreview(text: text, dark: colorScheme == .dark)
            .id(colorScheme)
    }
}

private struct MermaidDiagramPreview: View {
    let text: String
    let dark: Bool
    @State private var height: CGFloat?
    @State private var errorMessage: String?

    var body: some View {
        let limitMessage = text.utf8.count > MermaidWebView.byteLimit
            ? L10n.tr("Mermaid の描画上限を超えています。") : nil
        if let message = errorMessage ?? limitMessage {
            VStack(alignment: .leading, spacing: 5) {
                Text(message).font(.caption).foregroundStyle(.secondary)
                MarkdownCodeBlock(text: text)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mermaid-source-fallback")
        } else {
            MermaidWebView(text: text, dark: dark, onHeight: { height = $0 }, onFailure: { errorMessage = $0 })
                .frame(height: height ?? 32)
                .overlay { if height == nil { ProgressView().controlSize(.small) } }
                .accessibilityLabel(L10n.tr("Mermaid の図"))
                .task {
                    try? await Task.sleep(for: .seconds(10))
                    if !Task.isCancelled, height == nil {
                        errorMessage = L10n.tr("Mermaid の描画が制限時間を超えました。")
                    }
                }
        }
    }
}

struct MermaidWebView: NSViewRepresentable {
    static let byteLimit = 30_000

    let text: String
    let dark: Bool
    let onHeight: (CGFloat) -> Void
    let onFailure: (String) -> Void

    private static let world = WKContentWorld.world(name: "QuadFinderMermaid")
    private static let script: WKUserScript? = {
        guard let url = L10n.resources.url(forResource: "mermaid-12.4.1.min", withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)
    }()

    private static let template = """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="width=device-width">
        <style>
        html, body { margin: 0; }
        #diagram { padding: 8px; }
        svg { display: block; pointer-events: none; height: auto; }
        </style>
        </head><body><div id="diagram" aria-label="Mermaid"></div></body></html>
        """

    private static let render = """
        const settings = {
            startOnLoad: false,
            securityLevel: 'strict',
            htmlLabels: false,
            maxTextSize: \(byteLimit),
            maxEdges: 500,
            suppressErrorRendering: true,
            theme: dark ? 'dark' : 'default',
            secure: ['secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'maxEdges',
                     'suppressErrorRendering', 'htmlLabels', 'dompurifyConfig']
        };
        mermaid.initialize(settings);
        let result;
        try {
            result = await mermaid.render('mermaidPreview', source);
        } catch (error) {
            return String(error?.message ?? error).includes('Edge limit exceeded') ? 'limit' : 'invalid';
        }
        const container = document.getElementById('diagram');
        container.innerHTML = result.svg;
        const svg = container.querySelector('svg');
        if (!svg) throw new Error('Missing diagram');
        for (const link of svg.querySelectorAll('a')) {
            link.removeAttribute('href');
            link.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
        }
        const naturalWidth = svg.viewBox.baseVal.width;
        if (Number.isFinite(naturalWidth) && naturalWidth > 0) {
            svg.style.width = `${naturalWidth}px`;
            svg.style.minWidth = `${Math.min(naturalWidth * 0.7, 1200)}px`;
            svg.style.maxWidth = '100%';
        }
        const sendHeight = () => {
            window.webkit.messageHandlers.diagramHeight.postMessage(container.getBoundingClientRect().height + 12);
        };
        new ResizeObserver(sendHeight).observe(container);
        sendHeight();
        return 'rendered';
        """

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, contentWorld: Self.world, name: "diagramHeight")
        if let script = Self.script {
            configuration.userContentController.addUserScript(script)
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.underPageBackgroundColor = .clear
        view.navigationDelegate = context.coordinator
        view.loadHTMLString(Self.template, baseURL: nil)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.preview = self
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.active = false
        view.configuration.userContentController.removeScriptMessageHandler(forName: "diagramHeight", contentWorld: world)
        view.navigationDelegate = nil
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var preview: MermaidWebView
        var active = true
        private var allowsInitialNavigation = true

        init(_ preview: MermaidWebView) { self.preview = preview }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard allowsInitialNavigation, action.targetFrame?.isMainFrame == true,
                  action.request.url?.absoluteString == "about:blank", action.navigationType == .other else {
                return .cancel
            }
            allowsInitialNavigation = false
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.callAsyncJavaScript(
                MermaidWebView.render, arguments: ["source": preview.text, "dark": preview.dark],
                in: nil, in: MermaidWebView.world
            ) { [weak self] (result: Result<Any, Error>) in
                guard let self, self.active else { return }
                switch result {
                case .success(let status) where status as? String == "rendered":
                    break
                case .success(let status) where status as? String == "limit":
                    self.preview.onFailure(L10n.tr("Mermaid の描画上限を超えています。"))
                case .success:
                    self.preview.onFailure(L10n.tr("Mermaid の記法または図の種類を確認してください。"))
                case .failure:
                    self.preview.onFailure(L10n.tr("Mermaid の図を描画できませんでした。"))
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard active, message.frameInfo.isMainFrame,
                  let height = message.body as? Double, height.isFinite, height > 28 else { return }
            preview.onHeight(min(CGFloat(height.rounded(.up)), 1800))
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if active { preview.onFailure(L10n.tr("Mermaid の図を描画できませんでした。")) }
        }
    }
}
