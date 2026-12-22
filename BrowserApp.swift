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

@MainActor
final class Tab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id = UUID()
    let webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"
        return WKWebView(frame: .zero, configuration: config)
    }()
    var onOpen: ((String) -> Void)?

    @Published var address = ""
    @Published var title = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var videoURL: URL?
    @Published var savedFile: URL?
    @Published var savedToPhotos = false
    @Published var statusMessage: String?
    @Published var downloading = false
    @Published var downloadFailed = false
    @Published var streamURL: URL?
    @Published var playing = false
    @Published var isFullscreen = false
    @Published var activeVideo: PageVideo?
    @Published var videos: [PageVideo] = []

    private static let playScript = """
    document.addEventListener('play', function (e) {
        if (e.target.tagName === 'VIDEO') {
            var v = e.target;
            var src = v.currentSrc || v.src || '';
            var t = v.getAttribute('title') || v.getAttribute('aria-label') || document.title || 'Video';
            window.webkit.messageHandlers.video.postMessage({ url: src, title: t });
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
        content.add(self, name: "video")
        content.add(self, name: "stream")
        content.add(self, name: "fullscreen")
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
        let content = webView.configuration.userContentController
        content.removeScriptMessageHandler(forName: "video")
        content.removeScriptMessageHandler(forName: "stream")
        content.removeScriptMessageHandler(forName: "fullscreen")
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

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            address = webView.url?.absoluteString ?? ""
            videoURL = nil
            streamURL = nil
            activeVideo = nil
            playing = false
            isFullscreen = false
            videos = []
            savedFile = nil
            savedToPhotos = false
            statusMessage = nil
            downloadFailed = false
        }
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let name = message.name
        let body = message.body
        MainActor.assumeIsolated {
            if name == "fullscreen" {
                isFullscreen = (body as? Bool) ?? false
                return
            }
            if name == "stream" {
                if let text = body as? String, let url = URL(string: text), streamURL == nil {
                    streamURL = url
                }
                return
            }

            let rawURL: URL?
            let rawTitle: String
            if let dict = body as? [String: String] {
                rawURL = dict["url"].flatMap { URL(string: $0) }
                let trimmed = (dict["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                rawTitle = trimmed.isEmpty ? (title.isEmpty ? "Video" : title) : trimmed
            } else {
                rawURL = (body as? String).flatMap { URL(string: $0) }
                rawTitle = title.isEmpty ? "Video" : title
            }

            playing = true
            if let url = rawURL {
                let video = PageVideo(url: url, title: rawTitle)
                activeVideo = video
                videos = [video]
                if url.pathExtension.lowercased() == "m3u8" { streamURL = url }
                let isFile = url.scheme?.hasPrefix("http") == true
                    && ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased())
                videoURL = isFile ? url : nil
            } else {
                activeVideo = nil
                videos = []
                videoURL = nil
            }
            savedFile = nil
            savedToPhotos = false
            statusMessage = nil
            downloadFailed = false
        }
    }

    // Only the video currently playing is shown in the Videos sheet
    var listed: [PageVideo] {
        guard playing, let activeVideo else { return [] }
        return [activeVideo]
    }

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
                if let ua = webView.customUserAgent, !ua.isEmpty {
                    request.setValue(ua, forHTTPHeaderField: "User-Agent")
                }
                if let pageURL = webView.url?.absoluteString, !pageURL.isEmpty {
                    request.setValue(pageURL, forHTTPHeaderField: "Referer")
                } else {
                    request.setValue(url.absoluteString, forHTTPHeaderField: "Referer")
                }

                let (temp, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                guard (200...299).contains(http.statusCode) else {
                    throw NSError(
                        domain: "BrowserApp",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode)"]
                    )
                }

                let ext = url.pathExtension.lowercased()
                let validExt = ["mp4", "mov", "m4v"].contains(ext) ? ext : "mp4"
                let baseName = url.deletingPathExtension().lastPathComponent
                let safeName = baseName.isEmpty ? "video" : baseName
                file = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName).\(validExt)")

                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: temp, to: file)
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard bytes > 1024 else {
                throw NSError(
                    domain: "BrowserApp",
                    code: 3302,
                    userInfo: [NSLocalizedDescriptionKey: "Downloaded file is empty or invalid."]
                )
            }

            let asset = AVURLAsset(url: file)
            let playable = try await asset.load(.isPlayable)
            guard playable else {
                throw NSError(
                    domain: "BrowserApp",
                    code: 3302,
                    userInfo: [NSLocalizedDescriptionKey: "Video format is not supported by Photos."]
                )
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

    private func exportBlobVideo(url: URL) async throws -> URL {
        let escapedURL = url.absoluteString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")

        let js = """
        (async function () {
            const maxBytes = 150 * 1024 * 1024;
            const res = await fetch('\(escapedURL)');
            const blob = await res.blob();
            if (!blob || blob.size === 0) throw new Error('Blob is empty or not downloadable.');
            if (blob.size > maxBytes) throw new Error('Blob video is too large for browser memory.');
            const mime = (blob.type || 'video/mp4').toLowerCase();
            const base64 = await new Promise((resolve, reject) => {
                const reader = new FileReader();
                reader.onload = () => {
                    const text = String(reader.result || '');
                    const idx = text.indexOf(',');
                    resolve(idx >= 0 ? text.slice(idx + 1) : '');
                };
                reader.onerror = () => reject(new Error('Failed to read blob data.'));
                reader.readAsDataURL(blob);
            });
            return { base64: base64, mime: mime };
        })();
        """

        let raw = try await webView.callAsyncJavaScript(
            js,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        guard let dict = raw as? [String: Any],
              let base64 = dict["base64"] as? String,
              let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              !data.isEmpty else {
            throw URLError(.cannotDecodeRawData)
        }

        let mime = (dict["mime"] as? String)?.lowercased() ?? "video/mp4"
        let ext: String
        if mime.contains("quicktime") || mime.contains("mov") {
            ext = "mov"
        } else if mime.contains("webm") {
            ext = "webm"
        } else {
            ext = "mp4"
        }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("blob_video.\(ext)")
        try? FileManager.default.removeItem(at: file)
        try data.write(to: file, options: .atomic)
        return file
    }

    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        var result: WKWebView?
        MainActor.assumeIsolated {
            if action.targetFrame == nil, action.navigationType == .linkActivated,
               let url = action.request.url?.absoluteString {
                onOpen?(url)
            }
            result = nil
        }
        return result
    }
}

enum PhotoSaver {
    static func saveVideo(fileURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "BrowserApp",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Allow Photos access in Settings to save videos."]
            )
        }

        let targetURL = fileURL
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: targetURL)
        }
    }
}

// MARK: - All tabs and ad blocking

@MainActor
final class BrowserModel: ObservableObject {
    @Published var tabs: [Tab
