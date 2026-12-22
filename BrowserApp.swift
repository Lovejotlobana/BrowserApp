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

    // Tells the app when a video starts playing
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

    // Asks every video on a page to play in place instead of fullscreen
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

    // Lists every video on the page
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

    // Notices HLS playlists, which is what many blob: players load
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
        webView.publisher(for: \.canGoBack).assign(to: &$canGoBack)
        webView.publisher(for: \.canGoForward).assign(to: &$canGoForward)
        webView.publisher(for: \.isLoading).assign(to: &$isLoading)
        webView.publisher(for: \.title).map { $0 ?? "" }.assign(to: &$title)
    }

    // Turns on or off the ad blocking rules for this tab
    func setRules(_ list: WKContentRuleList?) {
        let content = webView.configuration.userContentController
        content.removeAllContentRuleLists()
        if let list { content.add(list) }
    }

    // Must be called when the tab is closed, or the tab is never freed
    func close() {
        let content = webView.configuration.userContentController
        content.removeScriptMessageHandler(forName: "video")
        content.removeScriptMessageHandler(forName: "stream")
        content.removeScriptMessageHandler(forName: "fullscreen")
        content.removeScriptMessageHandler(forName: "videos")
        webView.stopLoading()
    }

    // Turns what was typed into a web address or a search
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
        if message.name == "videos" {
            for item in (message.body as? [[String: String]]) ?? [] {
                guard let text = item["url"], let url = URL(string: text) else { continue }
                let rawTitle = (item["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                addVideo(PageVideo(url: url, title: rawTitle.isEmpty ? "Video" : rawTitle))
            }
            return
        }
        let url = (message.body as? String).flatMap { URL(string: $0) }
        // The first playlist is usually the main one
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

    // A blob: video is the same video as a stream found on the page, so show it once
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
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName).\(validExt)")

            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: temp, to: file)
            savedFile = file

            try await saveVideoToPhotos(fileURL: file)
            savedToPhotos = true
            statusMessage = "Saved to Photos"
            return file
        } catch {
            downloadFailed = true
            statusMessage = error.localizedDescription
            return nil
        }
    }

    private func saveVideoToPhotos(fileURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "BrowserApp",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Allow Photos access in Settings to save videos."]
            )
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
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

    // Links that open a new window go to a new tab. Pop-ups the person didn't click are ignored.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, action.navigationType == .linkActivated,
           let url = action.request.url?.absoluteString {
            onOpen?(url)
        }
        return nil
    }
}

// MARK: - All tabs and ad blocking

@MainActor
final class BrowserModel: ObservableObject {
    @Published var tabs: [Tab] = []
    @Published var selected: UUID?
    @Published var adBlock = false {
        didSet { applyRules(); current?.webView.reload() }
    }
    private var rules: WKContentRuleList?

    var current: Tab? { tabs.first { $0.id == selected } }

    private let blockedDomains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
        "google-analytics.com", "googletagmanager.com", "adnxs.com", "taboola.com", "outbrain.com",
        "criteo.com", "criteo.net", "pubmatic.com", "rubiconproject.com", "openx.net",
        "amazon-adsystem.com", "scorecardresearch.com", "moatads.com", "adsrvr.org", "casalemedia.com",
        "popads.net", "popcash.net", "exoclick.com", "propellerads.com", "adsterra.com", "hotjar.com"
    ]

    init() {
        newTab()
        Task { await compileRules() }
    }

    private func compileRules() async {
        var list: [[String: Any]] = blockedDomains.map { domain in
            [
                "trigger": ["url-filter": domain.replacingOccurrences(of: ".", with: "\\."),
                            "load-type": ["third-party"]],
                "action": ["type": "block"]
            ]
        }
        list.append([
            "trigger": ["url-filter": ".*"],
            "action": ["type": "css-display-none",
                       "selector": ".adsbygoogle, ins.adsbygoogle, [id^='google_ads'], [id*='ad-banner'], [class*='ad-banner']"]
        ])
        guard let data = try? JSONSerialization.data(withJSONObject: list),
              let json = String(data: data, encoding: .utf8) else { return }
        rules = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "ads", encodedContentRuleList: json)
        applyRules()
    }

    private func applyRules() {
        tabs.forEach { $0.setRules(adBlock ? rules : nil) }
    }

    func newTab(_ address: String = "https://duckduckgo.com") {
        let tab = Tab()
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
            Text("LOVEjot")
                .font(.headline.bold())
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            Divider()
            WebContainer(webView: tab.webView).id(tab.id)
            Divider()
            VStack(spacing: 12) {
                if tab.downloading {
                    ProgressView("Saving to Photos...")
                } else if let msg = tab.statusMessage {
                    Text(msg).font(.footnote.bold())
                } else if let url = tab.videoURL {
                    Button(tab.downloadFailed ? "Download failed. Try again" : "Download video") {
                        Task { await tab.download(url) }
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
                    Button { showSaved = true
