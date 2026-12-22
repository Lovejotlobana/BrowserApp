import SwiftUI
import WebKit
import Combine
import AVKit
import Photos

@main
struct BrowserApp: App {
    var body: some Scene {
        WindowGroup { BrowserView() }
    }
}

// MARK: - One browser tab

final class Tab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id = UUID()
    let webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true          // play inside the page, not only fullscreen
        config.allowsPictureInPictureMediaPlayback = true
        // Many sites only serve video to browsers that say they are Safari
        config.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"
        return WKWebView(frame: .zero, configuration: config)
    }()
    var onOpen: ((String) -> Void)?          // asks the model to open a link in a new tab

    @Published var address = ""
    @Published var title = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var videoURL: URL?            // video file that is playing
    @Published var savedFile: URL?           // finished download
    @Published var savedToPhotos = false
    @Published var statusMessage: String?
    @Published var downloading = false
    @Published var downloadFailed = false
    @Published var streamURL: URL?           // HLS playlist the page loaded
    @Published var playing = false
    @Published var isFullscreen = false
    @Published var videos: [PageVideo] = []   // videos found on the page

    private var blobContinuation: CheckedContinuation<URL, Error>?

    private static let playScript = """
    document.addEventListener('play', function (e) {
        if (e.target.tagName === 'VIDEO') {
            window.webkit.messageHandlers.video.postMessage(e.target.currentSrc);
        }
    }, true);
    document.addEventListener('webkitbeginfullscreen', function () {
        window.webkit.messageHandlers.fullscreen.postMessage(true);
    }, true);
    document.addEventListener('webkitendfullscreen', function () {
        window.webkit.messageHandlers.fullscreen.postMessage(false);
    }, true);
    """

    private static let inlineScript = """
    (function () {
        function fix() {
            document.querySelectorAll('video').forEach(function (v) {
                v.setAttribute('playsinline', '');
                v.setAttribute('webkit-playsinline', '');
            });
        }
        new MutationObserver(fix).observe(document, { childList: true, subtree: true });
        document.addEventListener('DOMContentLoaded', fix);
    })();
    """

    private static let listScript = """
    (function () {
        var timer = null;
        function nameOf(u) {
            try { return decodeURIComponent(new URL(u).pathname.split('/').pop()); } catch (e) { return ''; }
        }
        function scan() {
            var found = [];
            document.querySelectorAll('video').forEach(function (v) {
                var src = v.currentSrc || v.src || '';
                if (!src) { var s = v.querySelector('source'); if (s) src = s.src; }
                if (!src) return;
                var title = v.getAttribute('title') || v.getAttribute('aria-label')
                    || (src.indexOf('blob:') === 0 ? '' : nameOf(src)) || document.title;
                found.push({ url: src, title: title });
            });
            if (found.length) window.webkit.messageHandlers.videos.postMessage(found);
        }
        function later() {
            if (!timer) timer = setTimeout(function () { timer = null; scan(); }, 700);
        }
        document.addEventListener('DOMContentLoaded', later);
        document.addEventListener('loadedmetadata', later, true);
        document.addEventListener('play', later, true);
        new MutationObserver(later).observe(document, { childList: true, subtree: true });
    })();
    """

    private static let findScript = """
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

    override init() {
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        let content = webView.configuration.userContentController
        content.addUserScript(WKUserScript(source: Tab.playScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.addUserScript(WKUserScript(source: Tab.inlineScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.addUserScript(WKUserScript(source: Tab.findScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.addUserScript(WKUserScript(source: Tab.listScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.add(self, name: "video")
        content.add(self, name: "videos")
        content.add(self, name: "stream")
        content.add(self, name: "fullscreen")
        content.add(self, name: "blobData")
        webView.publisher(for: \.canGoBack).assign(to: &$canGoBack)
        webView.publisher(for: \.canGoForward).assign(to: &$canGoForward)
        webView.publisher(for: \.isLoading).assign(to: &$isLoading)
        webView.publisher(for: \.title).map { $0 ?? "" }.assign(to: &$title)
    }

    func setRules(_ list: WKContentRuleList?) {
        let content = webView.configuration.userContentController
        content.removeAllContentRuleLists()
        if let list { content.add(list) }
    }

    func close() {
        cancelBlobExport(error: URLError(.cancelled))
        let content = webView.configuration.userContentController
        content.removeScriptMessageHandler(forName: "video")
        content.removeScriptMessageHandler(forName: "stream")
        content.removeScriptMessageHandler(forName: "fullscreen")
        content.removeScriptMessageHandler(forName: "videos")
        content.removeScriptMessageHandler(forName: "blobData")
        webView.stopLoading()
    }

    func load(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        var url: URL?
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            url = URL(string: text)
        } else if text.contains(".") && !text.contains(" ") {
            url = URL(string: "https://" + text)
        } else {
            var search = URLComponents(string: "https://duckduckgo.com/")
            search?.queryItems = [URLQueryItem(name: "q", value: text)]
            url = search?.url
        }
        if let url { webView.load(URLRequest(url: url)) }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        cancelBlobExport(error: URLError(.cancelled))
        address = webView.url?.absoluteString ?? ""
        videoURL = nil
        streamURL = nil
        playing = false
        isFullscreen = false
        videos = []
        savedFile = nil
        savedToPhotos = false
        statusMessage = nil
        downloadFailed = false
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "fullscreen" {
            isFullscreen = (message.body as? Bool) ?? false
            return
        }
        if message.name == "blobData" {
            handleBlobMessage(message.body)
            return
        }
        if message.name == "videos" {
            for item in (message.body as? [[String: String]]) ?? [] {
                guard let text = item["url"], let url = URL(string: text) else { continue }
                let rawTitle = (item["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                addVideo(PageVideo(url: url, title: rawTitle.isEmpty ? "Video" : rawTitle))
            }
            return
        }
        let url = (message.body as? String).flatMap { URL(string: $0) }
        if message.name == "stream" {
            if streamURL == nil, let url {
                streamURL = url
                addVideo(PageVideo(url: url, title: title.isEmpty ? "Stream" : title))
            }
            return
        }
        playing = true
        if url?.pathExtension.lowercased() == "m3u8" { streamURL = url }
        let isFile = url?.scheme?.hasPrefix("http") == true
            && ["mp4", "mov", "m4v"].contains(url?.pathExtension.lowercased() ?? "")
        videoURL = isFile ? url : nil
        savedFile = nil
        savedToPhotos = false
        statusMessage = nil
        downloadFailed = false
    }

    private func addVideo(_ video: PageVideo) {
        if !videos.contains(where: { $0.url == video.url }) { videos.append(video) }
    }

    var listed: [PageVideo] {
        let hasStream = videos.contains { $0.kind == .stream }
        return videos.filter { $0.kind != .blob || !hasStream }
    }

    @MainActor
    @discardableResult
    func download(_ url: URL) async -> URL? {
        downloading = true
        downloadFailed = false
        savedToPhotos = false
        statusMessage = nil
        savedFile = nil
        defer { downloading = false }

        do {
            let file: URL
            if url.scheme == "blob" {
                file = try await exportBlobVideo(url: url)
            } else {
                let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                var request = URLRequest(url: url)
                let headers = HTTPCookie.requestHeaderFields(with: cookies)
                for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
                if let ua = webView.value(forKey: "userAgent") as? String {
                    request.setValue(ua, forHTTPHeaderField: "User-Agent")
                }

                let (temp, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }

                let ext = url.pathExtension.lowercased()
                let validExt = ["mp4", "mov", "m4v"].contains(ext) ? ext : "mp4"
                let baseName = url.deletingPathExtension().lastPathComponent
                let safeName = baseName.isEmpty ? "video" : baseName
                file = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName).\(validExt)")

                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: temp, to: file)
            }

            savedFile = file
            try await PhotoSaver.saveVideo(fileURL: file)
            savedToPhotos = true
            statusMessage = "Saved to Photos"
            return file
        } catch {
            downloadFailed = true
            statusMessage = error.localizedDescription
            return nil
        }
    }

    @MainActor
    private func exportBlobVideo(url: URL) async throws -> URL {
        cancelBlobExport(error: URLError(.cancelled))

        let escapedURL = url.absoluteString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")

        let js = """
        (
