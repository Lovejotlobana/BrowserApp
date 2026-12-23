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

// MARK: - Byte formatting helper

enum ByteFormat {
    static func string(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 MB" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Bookmarks

struct Bookmark: Identifiable, Codable, Equatable {
    let id: UUID
    let title: String
    let url: String

    init(id: UUID = UUID(), title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }
}

@MainActor
final class BookmarkStore: ObservableObject {
    private static let key = "bookmarks_v1"
    private static let seededKey = "bookmarks_seeded_playdrive_v1"
    private static let defaultURL = "https://playdrive.vip/e/AQAGzbsAAtL0Aw/s-09/ep-03"

    @Published var items: [Bookmark] = [] {
        didSet { save() }
    }

    init() {
        load()
        seedDefaultBookmarkIfNeeded()
        seedTestStreamIfNeeded()
    }

    private func seedTestStreamIfNeeded() {
        let key = "bookmarks_seeded_muxtest_v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        add(title: "Mux HLS test stream", url: "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8")
        UserDefaults.standard.set(true, forKey: key)
    }

    func add(title: String, url: String) {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        if items.contains(where: { $0.url == trimmedURL }) { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        items.insert(Bookmark(title: trimmedTitle.isEmpty ? trimmedURL : trimmedTitle, url: trimmedURL), at: 0)
    }

    func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
    }

    func isBookmarked(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return items.contains { $0.url == trimmed }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let decoded = try? JSONDecoder().decode([Bookmark].self, from: data) else {
            items = []
            return
        }
        items = decoded
    }

    private func seedDefaultBookmarkIfNeeded() {
        let alreadySeeded = UserDefaults.standard.bool(forKey: Self.seededKey)
        if items.isEmpty || !alreadySeeded {
            add(title: "PlayDrive S09 E03", url: Self.defaultURL)
            UserDefaults.standard.set(true, forKey: Self.seededKey)
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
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
    var onStartStream: ((URL, String) -> Void)?
    var isAdBlockEnabled: () -> Bool = { true }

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
    @Published var downloadProgress: Double?
    @Published var downloadedBytes: Int64 = 0
    @Published var expectedBytes: Int64 = 0
    @Published var streamURL: URL?
    @Published var playing = false
    @Published var isFullscreen = false
    @Published var activeVideo: PageVideo?
    @Published var videos: [PageVideo] = []

    private var activeDownloadDelegate: DownloadProgressDelegate?
    private var videoFrame: WKFrameInfo?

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
        var seen = new Set();
        function report(u) {
            try {
                const url = new URL(u, location.href).href;
                const lower = url.toLowerCase();
                if ((lower.includes('.m3u8') || lower.includes('.mpd')) && !seen.has(url)) {
                    seen.add(url);
                    window.webkit.messageHandlers.stream.postMessage(url);
                }
            } catch (e) {}
        }
        function found(u) {
            if (!u || seen.has(u) || u.indexOf('http') !== 0) return;
            seen.add(u);
            window.webkit.messageHandlers.stream.postMessage(u);
        }
        function isPlaylist(type, start) {
            return (type || '').toLowerCase().includes('mpegurl') || (start || '').startsWith('#EXTM3U');
        }
        const oldFetch = window.fetch;
        window.fetch = function (input) {
            report(input && input.url ? input.url : input);
            return oldFetch.apply(this, arguments).then(function (res) {
                try {
                    const type = res.headers.get('content-type');
                    if (isPlaylist(type, '')) {
                        found(res.url);
                    } else if (res.body) {
                        const reader = res.clone().body.getReader();
                        reader.read().then(function (part) {
                            const head = part.value ? String.fromCharCode.apply(null, part.value.slice(0, 7)) : '';
                            if (isPlaylist(type, head)) found(res.url);
                            reader.cancel();
                        }).catch(function () {});
                    }
                } catch (e) {}
                return res;
            });
        };
        const oldOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, u) {
            report(u);
            this.addEventListener('load', function () {
                try {
                    let head = '';
                    if (this.responseType === '' || this.responseType === 'text') {
                        head = this.responseText.slice(0, 7);
                    } else if (this.responseType === 'arraybuffer') {
                        head = String.fromCharCode.apply(null, new Uint8Array(this.response.slice(0, 7)));
                    }
                    if (isPlaylist(this.getResponseHeader('content-type'), head)) found(this.responseURL);
                } catch (e) {}
            });
            return oldOpen.apply(this, arguments);
        };
        function scanResources() {
            try {
                performance.getEntriesByType('resource').forEach(function (r) {
                    if (r && r.name) report(r.name);
                });
            } catch (e) {}
        }
        scanResources();
        setInterval(scanResources, 1500);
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
            videoFrame = nil
            playing = false
            isFullscreen = false
            videos = []
            savedFile = nil
            savedToPhotos = false
            statusMessage = nil
            downloadFailed = false
            downloadProgress = nil
            downloadedBytes = 0
            expectedBytes = 0
        }
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            let name = message.name
            let body = message.body
            let frame = message.frameInfo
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
            videoFrame = frame
            if let url = rawURL {
                let video = PageVideo(url: url, title: rawTitle)
                activeVideo = video
                videos = [video]
                let lower = url.absoluteString.lowercased()
                if lower.contains(".m3u8") || lower.contains(".mpd") { streamURL = url }
                let ext = url.pathExtension.lowercased()
                let isFile = url.scheme?.hasPrefix("http") == true
                    && ["mp4", "mov", "m4v", "webm", "mkv", "ts"].contains(ext)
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

    var listed: [PageVideo] {
        guard playing, let activeVideo else { return [] }
        return [activeVideo]
    }

    @discardableResult
    func download(_ url: URL, videoTitle: String? = nil) async -> URL? {
        let resolvedTitle = (videoTitle ?? title).trimmingCharacters(in: .whitespacesAndNewlines)
        let label = resolvedTitle.isEmpty ? "Video" : resolvedTitle

        let lowerURL = url.absoluteString.lowercased()
        if lowerURL.contains(".m3u8") {
            onStartStream?(url, label)
            statusMessage = "Started HLS stream download"
            return nil
        }

        downloading = true
        downloadFailed = false
        savedToPhotos = false
        statusMessage = nil
        savedFile = nil
        downloadProgress = 0
        downloadedBytes = 0
        expectedBytes = 0
        defer {
            downloading = false
            downloadProgress = nil
            activeDownloadDelegate = nil
        }

        do {
            let file: URL
            if url.scheme == "blob" {
                if let streamURL, !streamURL.absoluteString.lowercased().contains(".mpd") {
                    onStartStream?(streamURL, label)
                    statusMessage = "Blob uses HLS; started stream download"
                    return nil
                }
                downloadProgress = nil
                do {
                    file = try await exportBlobVideo(url: url)
                } catch {
                    if let streamURL {
                        onStartStream?(streamURL, label)
                        statusMessage = "Blob blocked; started stream download"
                        return nil
                    }
                    throw NSError(
                        domain: "BrowserApp",
                        code: 3302,
                        userInfo: [NSLocalizedDescriptionKey: "Blob stream cannot be exported directly (\(error.localizedDescription)). No manifest found."]
                    )
                }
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

                let (temp, response) = try await downloadWithProgress(request: request)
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
                let safeExt = ext.isEmpty ? "bin" : ext
                let base = url.deletingPathExtension().lastPathComponent
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                let folder = docs.appendingPathComponent("Downloads", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                file = folder.appendingPathComponent("\(base.isEmpty ? "video" : base).\(safeExt)")
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: temp, to: file)
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            expectedBytes = max(expectedBytes, bytes)
            downloadedBytes = bytes
            guard bytes > 0 else {
                throw NSError(
                    domain: "BrowserApp",
                    code: 3302,
                    userInfo: [NSLocalizedDescriptionKey: "Downloaded file is empty."]
                )
            }

            savedFile = file
            let playable = (try? await AVURLAsset(url: file).load(.isPlayable)) ?? false
            if playable {
                try await PhotoSaver.saveVideo(fileURL: file)
                savedToPhotos = true
                statusMessage = "Saved to Photos & Files (\(ByteFormat.string(bytes)))"
            } else {
                statusMessage = "Saved to Files (\(ByteFormat.string(bytes)); format not Photos-compatible)"
            }
            return file
        } catch {
            downloadFailed = true
            statusMessage = error.localizedDescription
            return nil
        }
    }

    private func downloadWithProgress(request: URLRequest) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(URL, URLResponse), Error>) in
            let delegate = DownloadProgressDelegate(
                onProgress: { [weak self] written, total in
                    Task { @MainActor in
                        self?.downloadedBytes = written
                        self?.expectedBytes = total
                        if total > 0 {
                            self?.downloadProgress = min(max(Double(written) / Double(total), 0), 1)
                        } else {
                            self?.downloadProgress = nil
                        }
                    }
                },
                onComplete: { [weak self] result in
                    Task { @MainActor in
                        self?.activeDownloadDelegate = nil
                        continuation.resume(with: result)
                    }
                }
            )
            self.activeDownloadDelegate = delegate
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: request)
            delegate.session = session
            task.resume()
        }
    }

    private func exportBlobVideo(url: URL) async throws -> URL {
        let js = """
        const maxBytes = 150 * 1024 * 1024;
        try {
            const res = await fetch(blobUrl);
            const blob = await res.blob();
            if (!blob || blob.size === 0) {
                return JSON.stringify({ error: "Blob is empty or backed by an MSE/HLS stream." });
            }
            if (blob.size > maxBytes) {
                return JSON.stringify({ error: "Blob video exceeds 150 MB browser memory limit." });
            }
            const dataUrl = await new Promise((resolve, reject) => {
                const reader = new FileReader();
                reader.onload = () => resolve(String(reader.result || ""));
                reader.onerror = () => reject(new Error("FileReader failed while reading blob."));
                reader.readAsDataURL(blob);
            });
            return JSON.stringify({
                dataUrl: dataUrl,
                mime: (blob.type || "video/mp4").toLowerCase(),
                size: blob.size
            });
        } catch (err) {
            const msg = err && err.message ? err.message : String(err);
            return JSON.stringify({ error: "Blob fetch failed: " + msg });
        }
        """

        let raw = try await webView.callAsyncJavaScript(
            js,
            arguments: ["blobUrl": url.absoluteString],
            in: videoFrame,
            contentWorld: .page
        )

        guard let jsonString = raw as? String,
              let jsonData = jsonString.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: "Blob export returned an unreadable response."]
            )
        }

        if let errText = dict["error"] as? String, !errText.isEmpty {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: errText]
            )
        }

        guard let dataUrl = dict["dataUrl"] as? String,
              let comma = dataUrl.firstIndex(of: ",") else {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: "Blob is missing data URL payload (likely MSE stream)."]
            )
        }

        let base64 = String(dataUrl[dataUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: "Blob base64 decode failed."]
            )
        }

        let sizeVal = (dict["size"] as? NSNumber)?.int64Value ?? Int64(data.count)
        expectedBytes = sizeVal
        downloadedBytes = Int64(data.count)

        let mime = (dict["mime"] as? String) ?? "video/mp4"
        let ext = mime.contains("mov") || mime.contains("quicktime") ? "mov" : (mime.contains("webm") ? "webm" : "mp4")
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let folder = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("blob_video.\(ext)")
        try? FileManager.default.removeItem(at: file)
        try data.write(to: file, options: .atomic)
        return file
    }

    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        var result: WKWebView?
        MainActor.assumeIsolated {
            if isAdBlockEnabled() {
                result = nil
                return
            }
            if action.targetFrame == nil, action.navigationType == .linkActivated,
               let url = action.request.url?.absoluteString {
                onOpen?(url)
            }
            result = nil
        }
        return result
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
    var session: URLSession?
    private let onProgress: (Int64, Int64) -> Void
    private let onComplete: (Result<(URL, URLResponse), Error>) -> Void
    private var finished = false

    init(onProgress: @escaping (Int64, Int64) -> Void,
         onComplete: @escaping (Result<(URL, URLResponse), Error>) -> Void) {
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !finished else { return }
        finished = true
        let response = downloadTask.response ?? URLResponse()
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl_\(UUID().uuidString).tmp")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            onComplete(.success((dest, response)))
        } catch {
            onComplete(.failure(error))
        }
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished, let error else { return }
        finished = true
        onComplete(.failure(error))
        session.finishTasksAndInvalidate()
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
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: targetURL)
            }, completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: URLError(.cannotCreateFile))
                }
            })
        }
    }
}

// MARK: - All tabs and ad blocking

@MainActor
final class BrowserModel: ObservableObject {
    private static let adBlockKey = "adBlockEnabled"
    var streams: StreamDownloader?

    @Published var tabs: [Tab] = []
    @Published var selected: UUID?
    @Published var adBlock: Bool {
        didSet {
            UserDefaults.standard.set(adBlock, forKey: Self.adBlockKey)
            applyRules()
            current?.webView.reload()
        }
    }
    private var rules: WKContentRuleList?

    var current: Tab? { tabs.first { $0.id == selected } }

    private let blockedDomains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
        "google-analytics.com", "googletagmanager.com", "googletagservices.com", "adnxs.com",
        "taboola.com", "outbrain.com", "criteo.com", "criteo.net", "pubmatic.com", "rubiconproject.com",
        "openx.net", "amazon-adsystem.com", "scorecardresearch.com", "moatads.com", "adsrvr.org",
        "casalemedia.com", "popads.net", "popcash.net", "exoclick.com", "propellerads.com",
        "adsterra.com", "hotjar.com", "juicyads.com", "trafficjunky.com", "hilltopads.com",
        "adcash.com", "bidvertiser.com", "mgid.com", "revcontent.com", "histats.com", "statcounter.com",
        "quantserve.com", "adroll.com", "yieldmo.com", "smartadserver.com", "advertising.com",
        "zedo.com", "lijit.com", "contextweb.com", "spotxchange.com", "imasdk.googleapis.com",
        "pagead2.googlesyndication.com", "fundingchoicesmessages.google.com", "clarity.ms", "sentry.io",
        "mixpanel.com", "segment.com", "appsflyer.com", "adjust.com", "kochava.com", "branch.io",
        "clickadu.com", "yllix.com", "a-ads.com", "coinzilla.com", "pushame.com", "evadav.com",
        "galaksion.com", "mondiad.com", "trafmag.com", "trafficstars.com", "exosrv.com", "tsyndicate.com",
        "onclkds.com", "onclickalgo.com", "onclickgenius.com", "propush.org", "alarhyd.com"
    ]

    private let blockedPathPatterns = [
        "/ads/", "/adserver", "/adframe", "/adunit", "/prebid", "/vast", "/vpaid",
        "/popunder", "/popup", "/banners/", "/sponsor", "/pagead/", "/syndication"
    ]

    init() {
        if UserDefaults.standard.object(forKey: Self.adBlockKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.adBlockKey)
        }
        self.adBlock = UserDefaults.standard.bool(forKey: Self.adBlockKey)
        newTab()
        Task { await compileRules() }
    }

    private func compileRules() async {
        var list: [[String: Any]] = blockedDomains.map { domain in
            [
                "trigger": ["url-filter": domain.replacingOccurrences(of: ".", with: "\\.")],
                "action": ["type": "block"]
            ]
        }
        // Large maintained ad-server list; the built-in rules still work if this fails.
        for domain in await fetchAdDomains() {
            let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
            list.append([
                "trigger": [
                    "url-filter": "^https?://([^/]+\\.)?" + escaped + "[:/]",
                    "load-type": ["third-party"]
                ],
                "action": ["type": "block"]
            ])
        }
        for path in blockedPathPatterns {
            list.append([
                "trigger": [
                    "url-filter": path.replacingOccurrences(of: "/", with: "\\/"),
                    "load-type": ["third-party"]
                ],
                "action": ["type": "block"]
            ])
        }
        list.append([
            "trigger": ["url-filter": ".*"],
            "action": [
                "type": "css-display-none",
                "selector": [
                    ".adsbygoogle", "ins.adsbygoogle", "[id^='google_ads']",
                    "[id*='ad-banner']", "[class*='ad-banner']", "[id*='ad-wrapper']",
                    "[class*='ad-wrapper']", "[id*='popunder']", "[class*='popunder']",
                    "[class*='interstitial']", "[id*='interstitial']", "iframe[src*='ads']",
                    "iframe[src*='pop']", "iframe[src*='doubleclick']"
                ].joined(separator: ", ")
            ]
        ])
        guard let data = try? JSONSerialization.data(withJSONObject: list),
              let json = String(data: data, encoding: .utf8) else { return }
        do {
            rules = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "ads_v3", encodedContentRuleList: json)
            applyRules()
            if adBlock { current?.webView.reload() }
        } catch {
            print("Ad block rules failed to compile: \(error)")
        }
    }

    private func fetchAdDomains() async -> [String] {
        let address = "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=nohtml&showintro=0&mimetype=plaintext"
        guard let url = URL(string: address),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else {
            print("Ad domain list could not be loaded")
            return []
        }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        return text.split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.contains(".") && $0.allSatisfy { allowed.contains($0) } }
    }

    private func applyRules() {
        tabs.forEach { $0.setRules(adBlock ? rules : nil) }
    }

    func newTab(_ address: String = "https://duckduckgo.com") {
        let tab = Tab()
        tab.isAdBlockEnabled = { [weak self] in self?.adBlock ?? true }
        tab.setRules(adBlock ? rules : nil)
        tab.onOpen = { [weak self] url in self?.newTab(url) }
        tab.onStartStream = { [weak self, weak tab] url, title in
            guard let self, let streams = self.streams else { return }
            Task {
                let store = tab?.webView.configuration.websiteDataStore.httpCookieStore
                let cookies = await store?.allCookies() ?? []
                streams.start(url, title: title, cookies: cookies)
            }
        }
        tabs.append(tab)
        selected = tab.id
        tab.load(address)
    }

    func closeTab(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.close()
        tabs.remove(at: index)
        if tabs.isEmpty {
            newTab()
        } else if selected == tab.id {
            selected = tabs[min(index, tabs.count - 1)].id
        }
    }
}

// MARK: - Screens

struct WebContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct BrowserView: View {
    @StateObject private var model = BrowserModel()
    @StateObject private var streams = StreamDownloader()
    @StateObject private var bookmarks = BookmarkStore()
    @State private var showTabs = false
    @State private var showSaved = false
    @State private var showVideos = false
    @State private var overlay = Overlay()

    var body: some View {
        Group {
            if let tab = model.current {
                PageView(
                    tab: tab,
                    model: model,
                    streams: streams,
                    bookmarks: bookmarks,
                    showTabs: $showTabs,
                    showSaved: $showSaved,
                    showVideos: $showVideos
                )
            }
        }
        .preferredColorScheme(.light)
        .onAppear {
            model.streams = streams
            overlay.show(FloatingDownload(model: model, streams: streams))
        }
        .sheet(isPresented: $showTabs) {
            TabsView(model: model, bookmarks: bookmarks, isPresented: $showTabs)
        }
        .sheet(isPresented: $showSaved) { SavedView(streams: streams) }
        .sheet(isPresented: $showVideos) {
            if let tab = model.current { VideosView(tab: tab, streams: streams) }
        }
    }
}

struct PageView: View {
    @ObservedObject var tab: Tab
    @ObservedObject var model: BrowserModel
    @ObservedObject var streams: StreamDownloader
    @ObservedObject var bookmarks: BookmarkStore
    @Binding var showTabs: Bool
    @Binding var showSaved: Bool
    @Binding var showVideos: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Text("LOVEjot")
                    .font(.headline.bold())
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    let target = tab.address.isEmpty ? (tab.webView.url?.absoluteString ?? "") : tab.address
                    bookmarks.add(title: tab.title.isEmpty ? target : tab.title, url: target)
                } label: {
                    Image(systemName: bookmarks.isBookmarked(tab.address) ? "bookmark.fill" : "bookmark")
                        .font(.subheadline.bold())
                }
                .accessibilityLabel("Bookmark current page")
                Button {
                    model.adBlock.toggle()
                } label: {
                    Image(systemName: model.adBlock ? "shield.lefthalf.filled.badge.checkmark" : "shield.slash")
                        .font(.subheadline.bold())
                }
                .accessibilityLabel(model.adBlock ? "Ad blocker on" : "Ad blocker off")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            WebContainer(webView: tab.webView).id(tab.id)
            Divider()
            VStack(spacing: 12) {
                if tab.downloading {
                    DownloadProgressRow(
                        progress: tab.downloadProgress,
                        written: tab.downloadedBytes,
                        total: tab.expectedBytes,
                        label: "Downloading video"
                    )
                } else if let msg = tab.statusMessage {
                    Text(msg).font(.footnote.bold())
                } else if let url = tab.videoURL {
                    Button(tab.downloadFailed ? "Download failed. Try again" : "Download video") {
                        Task { await tab.download(url, videoTitle: tab.title) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.black)
                } else if tab.playing, let url = tab.streamURL, streams.progress == nil {
                    Button("Download stream") {
                        Task {
                            let store = tab.webView.configuration.websiteDataStore.httpCookieStore
                            streams.start(url, title: tab.title.isEmpty ? "Video" : tab.title, cookies: await store.allCookies())
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.black)
                }
                if let done = streams.progress {
                    ProgressView("Downloading stream", value: min(done, 1))
                }
                if let message = streams.message {
                    Text(message).font(.footnote)
                }

                TextField("Search or enter address", text: $tab.address)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { tab.load(tab.address) }
                    .foregroundStyle(.black)
                    .tint(.red)

                HStack {
                    Button { tab.webView.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!tab.canGoBack)
                        .accessibilityLabel("Back")
                    Spacer()
                    Button { tab.webView.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!tab.canGoForward)
                        .accessibilityLabel("Forward")
                    Spacer()
                    Button {
                        if tab.isLoading { tab.webView.stopLoading() }
                        else { tab.webView.reload() }
                    } label: {
                        Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                    }
                    .accessibilityLabel(tab.isLoading ? "Stop" : "Reload")
                    Spacer()
                    Button { showSaved = true } label: { Image(systemName: "arrow.down.circle") }
                        .accessibilityLabel("Saved streams")
                    Spacer()
                    Button { showVideos = true } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.listed.isEmpty ? "play.rectangle" : "play.rectangle.fill")
                            Text(tab.listed.isEmpty ? "Videos" : "Videos (\(tab.listed.count))")
                                .font(.caption.bold())
                        }
                    }
                    .accessibilityLabel("Current video")
                    Spacer()
                    Button { showTabs = true } label: {
                        Text("\(model.tabs.count)")
                            .font(.footnote.bold())
                            .frame(minWidth: 22, minHeight: 22)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(lineWidth: 2))
                    }
                    .accessibilityLabel("Tabs")
                }
                .font(.title3)
                .padding(.horizontal, 16)
            }
            .padding()
            .foregroundStyle(.white)
            .tint(.white)
        }
        .background(Color.red.ignoresSafeArea())
    }
}

struct DownloadProgressRow: View {
    let progress: Double?
    let written: Int64
    let total: Int64
    let label: String

    var body: some View {
        VStack(spacing: 4) {
            if let progress {
                ProgressView(label, value: min(max(progress, 0), 1))
            } else {
                ProgressView(label)
            }
            Text(sizeText).font(.caption2.monospacedDigit())
        }
    }

    private var sizeText: String {
        if total > 0 {
            let pct = Int((progress ?? 0) * 100)
            return "\(ByteFormat.string(written)) / \(ByteFormat.string(total)) (\(pct)%)"
        }
        if written > 0 {
            return "\(ByteFormat.string(written)) downloaded"
        }
        return "Preparing download..."
    }
}

struct TabsView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var bookmarks: BookmarkStore
    @Binding var isPresented: Bool

    var body: some View {
        NavigationStack {
            List {
                Toggle("Block ads and trackers", isOn: $model.adBlock)
                Section("Bookmarks") {
                    ForEach(bookmarks.items) { bookmark in
                        Button {
                            model.current?.load(bookmark.url)
                            isPresented = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.title).lineLimit(1)
                                Text(bookmark.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    .onDelete(perform: bookmarks.remove)
                }
                Section("Tabs") {
                    ForEach(model.tabs) { tab in
                        TabRow(tab: tab, isSelected: tab.id == model.selected,
                               select: { model.selected = tab.id; isPresented = false },
                               close: { model.closeTab(tab) })
                    }
                }
            }
            .navigationTitle("Tabs")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("New tab") { model.newTab(); isPresented = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { isPresented = false }
                }
            }
        }
    }
}

struct TabRow: View {
    @ObservedObject var tab: Tab
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(tab.title.isEmpty ? "New tab" : tab.title).lineLimit(1)
                Text(tab.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: select)
            Spacer()
            if isSelected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close tab")
        }
    }
}

// MARK: - Stream downloads and saved list

final class StreamDownloader: NSObject, ObservableObject, AVAssetDownloadDelegate {
    @Published var progress: Double?
    @Published var message: String?
    @Published var saved = UserDefaults.standard.stringArray(forKey: "streams") ?? []
    private var location: String?

    private lazy var session = AVAssetDownloadURLSession(
        configuration: .background(withIdentifier: "streams"),
        assetDownloadDelegate: self, delegateQueue: .main)

    func start(_ url: URL, title: String, cookies: [HTTPCookie]) {
        #if targetEnvironment(simulator)
        message = "Stream downloads need a real iPhone, not the Simulator"
        return
        #else
        let asset = AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: cookies])
        guard let task = session.makeAssetDownloadTask(asset: asset, assetTitle: title,
                                                       assetArtworkData: nil, options: nil) else {
            message = "This stream can't be downloaded"
            return
        }
        location = nil
        message = nil
        progress = 0
        task.resume()
        #endif
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didLoad timeRange: CMTimeRange,
                    totalTimeRangesLoaded loaded: [NSValue], timeRangeExpectedToLoad expected: CMTimeRange) {
        let seconds = loaded.reduce(0) { $0 + $1.timeRangeValue.duration.seconds }
        if expected.duration.seconds > 0 { progress = seconds / expected.duration.seconds }
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo url: URL) {
        location = url.relativePath
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        progress = nil
        guard error == nil, let location else {
            message = "Download failed: \(error?.localizedDescription ?? "no file was saved")"
            if let location { try? FileManager.default.removeItem(at: fileURL(location)) }
            return
        }
        saved.append(location)
        UserDefaults.standard.set(saved, forKey: "streams")
        message = "Saved to app streams (HLS cannot save directly to Photos)"
    }

    func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(path)
    }
}

struct SavedView: View {
    @ObservedObject var streams: StreamDownloader

    var body: some View {
        NavigationStack {
            List(streams.saved, id: \.self) { path in
                NavigationLink(streams.fileURL(path).deletingPathExtension().lastPathComponent) {
                    VideoPlayer(player: AVPlayer(url: streams.fileURL(path)))
                }
            }
            .navigationTitle("Saved streams")
        }
    }
}

// MARK: - Download button that floats above fullscreen video

final class OverlayWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === rootViewController?.view ? nil : view
    }
}

final class Overlay {
    private var window: UIWindow?

    func show<Content: View>(_ content: Content) {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        let overlay = OverlayWindow(windowScene: scene)
        overlay.rootViewController = host
        overlay.windowLevel = .alert + 1
        overlay.backgroundColor = .clear
        overlay.isHidden = false
        window = overlay
    }
}

struct FloatingDownload: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var streams: StreamDownloader

    var body: some View {
        if let tab = model.current {
            FloatingButton(tab: tab, streams: streams)
        } else {
            Color.clear
        }
    }
}

struct FloatingButton: View {
    @ObservedObject var tab: Tab
    @ObservedObject var streams: StreamDownloader

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if tab.isFullscreen { button }
            }
            .padding(.horizontal, 24)
            Spacer()
        }
    }

    @ViewBuilder private var button: some View {
        if tab.downloading || streams.progress != nil {
            ProgressView().padding(12).background(.thinMaterial, in: Capsule())
        } else if tab.savedToPhotos {
            Label("Saved to Photos", systemImage: "checkmark.circle.fill")
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.thinMaterial, in: Capsule())
        } else if let url = tab.videoURL {
            Button("Download video") { Task { await tab.download(url, videoTitle: tab.title) } }
                .buttonStyle(.borderedProminent)
        } else if let url = tab.streamURL {
            Button("Download stream") {
                Task {
                    let store = tab.webView.configuration.websiteDataStore.httpCookieStore
                    streams.start(url, title: tab.title.isEmpty ? "Video" : tab.title, cookies: await store.allCookies())
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - Playing video

struct PageVideo: Identifiable {
    enum Kind { case file, stream, blob, other }
    let url: URL
    let title: String
    var id: String { url.absoluteString }

    var kind: Kind {
        if url.scheme == "blob" { return .blob }
        let lower = url.absoluteString.lowercased()
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || lower.contains(".m3u8") || lower.contains(".mpd") { return .stream }
        if ["mp4", "mov", "m4v", "webm", "mkv", "ts"].contains(ext) { return .file }
        return .other
    }
}

struct VideosView: View {
    @ObservedObject var tab: Tab
    @ObservedObject var streams: StreamDownloader
    @Environment(\.dismiss) private var dismiss

    @State private var activeID: String?
    @State private var savedIDs: Set<String> = []
    @State private var failedIDs: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                if let done = streams.progress {
                    ProgressView("Downloading stream", value: min(done, 1))
                }
                if let message = streams.message {
                    Text(message).font(.footnote)
                }
                if let status = tab.statusMessage {
                    Text(status).font(.footnote).foregroundStyle(tab.downloadFailed ? .red : .primary)
                }
                if tab.listed.isEmpty {
                    Text("No video is playing right now. Start playing a video, then open this list.")
                        .foregroundStyle(.secondary)
                }
                ForEach(tab.listed) { video in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(video.title).lineLimit(2)
                            Text(statusLabel(for: video))
                                .font(.caption)
                                .foregroundStyle(failedIDs.contains(video.id) ? .red : .secondary)
                        }
                        Spacer()
                        rowAction(for: video)
                    }
                }
                if tab.downloading {
                    DownloadProgressRow(
                        progress: tab.downloadProgress,
                        written: tab.downloadedBytes,
                        total: tab.expectedBytes,
                        label: "Downloading video"
                    )
                }
            }
            .navigationTitle("Playing Video")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder
    private func rowAction(for video: PageVideo) -> some View {
        if savedIDs.contains(video.id) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(.green)
                .accessibilityLabel("Saved")
        } else if activeID == video.id && tab.downloading {
            ProgressView()
        } else {
            Button("Download") {
                start(video)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!canDownload(video) || activeID != nil)
        }
    }

    private func canDownload(_ video: PageVideo) -> Bool {
        switch video.kind {
        case .file, .blob, .stream: return true
        case .other: return true
        }
    }

    private func statusLabel(for video: PageVideo) -> String {
        if savedIDs.contains(video.id) { return "Saved" }
        if failedIDs.contains(video.id) { return tab.statusMessage ?? "Download failed" }
        switch video.kind {
        case .file: return "Video file (Files + Photos if compatible)"
        case .stream: return "Stream (HLS app library)"
        case .blob:
            if tab.streamURL != nil {
                return "Blob stream (routes to HLS downloader)"
            }
            return "Blob video (tries export, then stream)"
        case .other: return "Generic URL (tries file download)"
        }
    }

    private func start(_ video: PageVideo) {
        failedIDs.remove(video.id)
        switch video.kind {
        case .stream:
            startStream(video.url, video.title)
        case .blob:
            if let streamURL = tab.streamURL, !streamURL.absoluteString.lowercased().contains(".mpd") {
                startStream(streamURL, video.title)
            } else {
                runDownload(video)
            }
        case .file, .other:
            runDownload(video)
        }
    }

    private func runDownload(_ video: PageVideo) {
        activeID = video.id
        Task {
            let saved = await tab.download(video.url, videoTitle: video.title)
            if saved != nil && !tab.downloadFailed {
                savedIDs.insert(video.id)
            } else {
                failedIDs.insert(video.id)
            }
            activeID = nil
        }
    }

    private func startStream(_ url: URL, _ title: String) {
        Task {
            let store = tab.webView.configuration.websiteDataStore.httpCookieStore
            streams.start(url, title: title, cookies: await store.allCookies())
        }
    }
}
