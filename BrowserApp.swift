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
            downloadProgress = nil
            downloadedBytes = 0
            expectedBytes = 0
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
                downloadProgress = nil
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

                let ext = ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) ? url.pathExtension.lowercased() : "mp4"
                let base = url.deletingPathExtension().lastPathComponent
                file = FileManager.default.temporaryDirectory.appendingPathComponent("\(base.isEmpty ? "video" : base).\(ext)")
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: temp, to: file)
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            expectedBytes = max(expectedBytes, bytes)
            downloadedBytes = bytes
            guard bytes > 1024 else {
                throw NSError(
                    domain: "BrowserApp",
                    code: 3302,
                    userInfo: [NSLocalizedDescriptionKey: "Downloaded file is empty or invalid."]
                )
            }

            let playable = try await AVURLAsset(url: file).load(.isPlayable)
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
            statusMessage = "Saved to Photos (\(ByteFormat.string(bytes)))"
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
                return JSON.stringify({ error: "Blob is empty or MSE stream." });
            }
            if (blob.size > maxBytes) {
                return JSON.stringify({ error: "Blob video is too large." });
            }
            const dataUrl = await new Promise((resolve, reject) => {
                const reader = new FileReader();
                reader.onload = () => resolve(String(reader.result || ""));
                reader.onerror = () => reject(new Error("Failed to read blob."));
                reader.readAsDataURL(blob);
            });
            return JSON.stringify({
                dataUrl: dataUrl,
                mime: (blob.type || "video/mp4").toLowerCase(),
                size: blob.size
            });
        } catch (err) {
            return JSON.stringify({ error: String(err && err.message ? err.message : err) });
        }
        """

        let raw = try await webView.callAsyncJavaScript(
            js,
            arguments: ["blobUrl": url.absoluteString],
            in: nil,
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
                userInfo: [NSLocalizedDescriptionKey: "Blob is a live stream and cannot be exported as a file."]
            )
        }

        let base64 = String(dataUrl[dataUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw URLError(.cannotDecodeRawData)
        }

        let sizeVal = (dict["size"] as? NSNumber)?.int64Value ?? Int64(data.count)
        expectedBytes = sizeVal
        downloadedBytes = Int64(data.count)

        let mime = (dict["mime"] as? String) ?? "video/mp4"
        let ext = mime.contains("mov") || mime.contains("quicktime") ? "mov" : (mime.contains("webm") ? "webm" : "mp4")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("blob_video.\(ext)")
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
        rules = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "ads_v2", encodedContentRuleList: json)
        applyRules()
    }

    private func applyRules() {
        tabs.forEach { $0.setRules(adBlock ? rules : nil) }
    }

    func newTab(_ address: String = "https://duckduckgo.com") {
        let tab = Tab()
        tab.isAdBlockEnabled = { [weak self] in self?.adBlock ?? true }
        tab.setRules(adBlock ? rules : nil)
        tab.onOpen = { [weak self] url in self?.newTab(url) }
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
    @State private var showTabs = false
    @State private var showSaved = false
    @State private var showVideos = false
    @State private var overlay = Overlay()

    var body: some View {
        Group {
            if let tab = model.current {
                PageView(tab: tab, model: model, streams: streams, showTabs: $showTabs, showSaved: $showSaved, showVideos:$showVideos)
            }
        }
        .preferredColorScheme(.light)
        .onAppear { overlay.show(FloatingDownload(model: model, streams: streams)) }
        .sheet(isPresented: $showTabs) { TabsView(model: model, isPresented:$showTabs) }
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
                if tab.downloading
