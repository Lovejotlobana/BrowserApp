import SwiftUI
import WebKit
import Combine
import AVKit

@main
struct BrowserApp: App {
    var body: some Scene {
        WindowGroup { BrowserView() }
    }
}

final class Browser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let webView = WKWebView()
    @Published var address = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var videoURL: URL?        // video that is playing
    @Published var savedFile: URL?       // finished download
    @Published var downloading = false
    @Published var downloadFailed = false
    @Published var streamURL: URL?       // HLS playlist the page loaded
    @Published var playing = false

    override init() {
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Tell the app when a video starts playing
        let script = """
        document.addEventListener('play', function (e) {
            if (e.target.tagName === 'VIDEO') {
                window.webkit.messageHandlers.video.postMessage(e.target.currentSrc);
            }
        }, true);
        """
        let content = webView.configuration.userContentController
        content.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.add(self, name: "video")
        // Notice HLS playlists, which is what many blob: players load
        let finder = """
        (function () {
            function report(u) {
                try {
                    const url = new URL(u, location.href).href;
                    if (url.includes('.m3u8')) window.webkit.messageHandlers.stream.postMessage(url);
                } catch (e) {}
            }
            const oldFetch = window.fetch;
            window.fetch = function (input) {
                report(input && input.url ? input.url : input);
                return oldFetch.apply(this, arguments);
            };
            const oldOpen = XMLHttpRequest.prototype.open;
            XMLHttpRequest.prototype.open = function (method, u) {
                report(u);
                return oldOpen.apply(this, arguments);
            };
        })();
        """
        content.addUserScript(WKUserScript(source: finder, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.add(self, name: "stream")
        webView.allowsBackForwardNavigationGestures = true
        webView.publisher(for: \.canGoBack).assign(to: &$canGoBack)
        webView.publisher(for: \.canGoForward).
