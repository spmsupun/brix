import SwiftUI
import WebKit

/// Your site beside the agent building it.
struct BrowserPanel: View {
    @Environment(AppStore.self) private var store
    let ws: WorkspaceStore
    let panel: PanelInstance
    @State private var web = WebPreview()
    @State private var address = ""
    @State private var width: CGFloat?
    @State private var found: [String] = []

    var body: some View {
        PanelChrome(title: "Browser Preview") {
            IconButton(symbol: "chevron.left", label: "Back", size: 22, iconSize: 10) { web.view.goBack() }.disabled(!web.canGoBack)
            IconButton(symbol: "chevron.right", label: "Forward", size: 22, iconSize: 10) { web.view.goForward() }.disabled(!web.canGoForward)
            IconButton(symbol: web.loading ? "xmark" : "arrow.clockwise", label: web.loading ? "Stop" : "Reload", size: 22, iconSize: 10) { web.loading ? web.view.stopLoading() : web.reload() }.disabled(web.url == nil)
            Spacer(minLength: 0)
            MenuButton(items: { [(nil, "Full Width"), (390, "Phone (390)"), (768, "Tablet (768)")].map { w, t in MenuSpec(title: t, checked: width == w) { width = w } } }) {
                Image(systemName: width == nil ? "rectangle" : width == 390 ? "iphone" : "ipad").font(.system(size: 11)).foregroundStyle(Theme.text2).frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .help("Page width").accessibilityLabel("Page width")
            IconButton(symbol: "camera", label: "Send a picture of the page to the agent", size: 22, iconSize: 10.5, action: picture).disabled(web.url == nil)
            IconButton(symbol: "arrow.up.forward.square", label: "Open in your browser", size: 22, iconSize: 10.5) { if let u = web.url { NSWorkspace.shared.open(u) } }.disabled(web.url == nil)
        } content: {
            VStack(spacing: 0) {
            TextField("localhost:3000", text: $address).textFieldStyle(.plain).font(Typo.mono(11.5)).foregroundStyle(Theme.text)
                .onSubmit { go(address) }
                .padding(.horizontal, 8).frame(height: 24).background(RoundedRectangle(cornerRadius: 6).fill(Theme.input)).accessibilityLabel("Address")
                .padding(.horizontal, 8).padding(.vertical, 6).hairlineBottom()
            Group {
                if web.url == nil { empty } else if let why = web.failed {
                    EmptyState(symbol: "wifi.slash", message: why, actionTitle: "Try Again") { web.reload() }
                } else {
                    WebViewHost(view: web.view).frame(maxWidth: width ?? .infinity).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.editor)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if web.url == nil, let saved = panel.resourceID { go(saved) }
        }
        .onChange(of: web.url) { _, u in
            guard let u else { return }
            address = u.absoluteString
            ws.layout.bind(panel.id, resource: u.absoluteString)
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "safari").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.text3)
            Text(found.isEmpty ? "Type the address of your site, or start its dev server in a terminal here and Brix finds it." : "Running in this project:")
                .font(Typo.ui(12)).foregroundStyle(Theme.text3).multilineTextAlignment(.center).frame(maxWidth: 260)
            ForEach(found.prefix(4), id: \.self) { u in SubtleButton(title: u, symbol: "globe", height: 26) { go(u) } }
        }
        .padding(16)
        // A dev server started after the panel opened shows up too.
        .task { while !Task.isCancelled { found = ws.previewURLs; try? await Task.sleep(for: .seconds(3)) } }
    }

    private func go(_ s: String) {
        guard let u = WebPreview.url(s) else { store.toast(.error, "“\(s)” isn't a web address"); return }
        web.load(u)
    }

    /// The page as the agent's next image, or on the clipboard without a chat to put it in.
    private func picture() {
        Task {
            do {
                let image = try await web.view.takeSnapshot(configuration: nil)
                guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { throw ServiceError("The page has no picture yet.") }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("brix-preview-\(UUID().uuidString.prefix(8)).png")
                try png.write(to: file)
                let words = "Look at this picture of \(web.url?.absoluteString ?? "the page"): \(file.path)"
                store.usePrompt(SavedPrompt(name: "Picture of the page", text: words))
            } catch { store.toast(.error, "Couldn't take the picture", detail: (error as? ServiceError)?.message ?? error.localizedDescription) }
        }
    }
}

private struct WebViewHost: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ v: WKWebView, context: Context) {}
}

@MainActor @Observable
final class WebPreview: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var url: URL?
    private(set) var loading = false
    private(set) var failed: String?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    @ObservationIgnored private var made: WKWebView?

    var view: WKWebView {
        if let made { return made }
        let v = WKWebView()
        v.navigationDelegate = self
        v.uiDelegate = self
        v.isInspectable = true
        v.allowsBackForwardNavigationGestures = true
        made = v
        return v
    }

    /// "localhost:3000", "example.com" or a full address; web pages only.
    nonisolated static func url(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        let host = t.split(separator: "/").first.map(String.init) ?? t
        let local = ["localhost", "127.", "0.0.0.0", "[::1]", "192.168.", "10."].contains { host.hasPrefix($0) } || host.contains(".local")
        guard let u = URL(string: t.contains("://") ? t : (local ? "http://" : "https://") + t), ["http", "https"].contains(u.scheme?.lowercased()), u.host?.isEmpty == false else { return nil }
        return u
    }

    /// Web addresses on this Mac in a terminal's text, newest first.
    nonisolated static func servers(in text: String) -> [String] {
        let plain = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        guard let re = try? NSRegularExpression(pattern: #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):\d{2,5}(?:/[\w./-]*)?"#) else { return [] }
        var seen = Set<String>()
        return re.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).reversed()
            .compactMap { Range($0.range, in: plain).map { String(plain[$0]).replacingOccurrences(of: "0.0.0.0", with: "localhost") } }
            .filter { seen.insert($0).inserted }
    }

    func load(_ u: URL) { (url, failed) = (u, nil); view.load(URLRequest(url: u)) }
    func reload() { if failed != nil || view.url == nil, let url { load(url) } else { view.reload() } }

    private func update(_ w: WKWebView) {
        (loading, canGoBack, canGoForward) = (w.isLoading, w.canGoBack, w.canGoForward)
        if let u = w.url, u.scheme != "about" { url = u }
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation _: WKNavigation!) { loading = true }
    func webView(_ w: WKWebView, didCommit _: WKNavigation!) { failed = nil; update(w) }
    func webView(_ w: WKWebView, didFinish _: WKNavigation!) { update(w) }
    func webView(_ w: WKWebView, didFail _: WKNavigation!, withError e: Error) { fail(w, e) }
    func webView(_ w: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError e: Error) { fail(w, e) }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { failed = "The page stopped working."; loading = false }

    private func fail(_ w: WKWebView, _ e: Error) {
        loading = false
        // Stopped, or replaced by another page (102: handed to a download).
        if [NSURLErrorCancelled, 102].contains((e as NSError).code) { return }
        failed = e.localizedDescription
    }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction) async -> WKNavigationActionPolicy {
        let scheme = a.request.url?.scheme?.lowercased() ?? ""
        return ["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel
    }

    /// A dev server's own certificate is fine on this Mac, nowhere else.
    func webView(_ w: WKWebView, respondTo c: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if c.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, ["localhost", "127.0.0.1", "::1"].contains(c.protectionSpace.host), let t = c.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: t))
        }
        return (.performDefaultHandling, nil)
    }

    /// Links that open a new window go to your own browser.
    func webView(_ w: WKWebView, createWebViewWith _: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures _: WKWindowFeatures) -> WKWebView? {
        if let u = a.request.url, ["http", "https"].contains(u.scheme?.lowercased()) { NSWorkspace.shared.open(u) }
        return nil
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage m: String, initiatedByFrame _: WKFrameInfo) async { _ = ask(w, m, cancel: false) }
    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame _: WKFrameInfo) async -> Bool { ask(w, m, cancel: true) }

    private func ask(_ w: WKWebView, _ m: String, cancel: Bool) -> Bool {
        let a = NSAlert()
        a.messageText = "\(w.url?.host ?? "The page") says"
        a.informativeText = String(m.prefix(1000))
        a.addButton(withTitle: "OK")
        if cancel { a.addButton(withTitle: "Cancel") }
        return a.runModal() == .alertFirstButtonReturn
    }
}

@MainActor
extension WorkspaceStore {
    /// Dev servers this project's terminals said they started.
    var previewURLs: [String] {
        var seen = Set<String>()
        return app.sessions.filter { $0.projectID == projectID && $0.isLive }.flatMap { WebPreview.servers(in: (TerminalRegistry.shared.view($0.id)?.terminalContentSnapshot(region: .history(maximumScrollbackRows: 5000))?.rows.map(\.text) ?? []).joined(separator: "\n")) }.filter { seen.insert($0).inserted }
    }
}
