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

// MARK: - One browser tab

final class Tab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id = UUID()
    let webView = WKWebView()
    var onOpen: ((String) -> Void)?          // asks the model to open a link in a new tab

    @Published var address = ""
    @Published var title = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var videoURL: URL?            // video file that is playing
    @Published var savedFile: URL?           // finished download
    @Published var downloading = false
    @Published var downloadFailed = false
    @Published var streamURL: URL?           // HLS playlist the page loaded
    @Published var playing = false

    // Tells the app when a video starts playing
    private static let playScript = """
    document.addEventListener('play', function (e) {
        if (e.target.tagName === 'VIDEO') {
            window.webkit.messageHandlers.video.postMessage(e.target.currentSrc);
        }
    }, true);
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
        content.addUserScript(WKUserScript(source: Tab.findScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.add(self, name: "video")
        content.add(self, name: "stream")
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
        savedFile = nil
        downloadFailed = false
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let url = (message.body as? String).flatMap { URL(string: $0) }
        // The first playlist is usually the main one
        if message.name == "stream" {
            if streamURL == nil { streamURL = url }
            return
        }
        playing = true
        if url?.pathExtension.lowercased() == "m3u8" { streamURL = url }
        let isFile = url?.scheme?.hasPrefix("http") == true
            && ["mp4", "mov", "m4v"].contains(url?.pathExtension.lowercased() ?? "")
        videoURL = isFile ? url : nil
        savedFile = nil
        downloadFailed = false
    }

    @MainActor
    func download(_ url: URL) async {
        downloading = true
        downloadFailed = false
        defer { downloading = false }
        do {
            // Send the page's cookies so signed-in videos still work
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            cookies.forEach { HTTPCookieStorage.shared.setCookie($0) }
            let (temp, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: temp, to: file)
            savedFile = file
        } catch {
            downloadFailed = true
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
    @Published var adBlock = true {
        didSet { applyRules(); current?.webView.reload() }
    }
    private var rules: WKContentRuleList?

    var current: Tab? { tabs.first { $0.id == selected } }

    // Ad and tracker companies that are blocked when a page loads from them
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
        // Hide empty ad boxes left on the page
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
        current?.webView.reload()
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

    var body: some View {
        Group {
            if let tab = model.current {
                PageView(tab: tab, model: model, streams: streams, showTabs: $showTabs, showSaved: $showSaved)
            }
        }
        .sheet(isPresented: $showTabs) { TabsView(model: model, isPresented: $showTabs) }
        .sheet(isPresented: $showSaved) { SavedView(streams: streams) }
    }
}

struct PageView: View {
    @ObservedObject var tab: Tab
    @ObservedObject var model: BrowserModel
    @ObservedObject var streams: StreamDownloader
    @Binding var showTabs: Bool
    @Binding var showSaved: Bool

    var body: some View {
        VStack(spacing: 0) {
            WebContainer(webView: tab.webView).id(tab.id)
            Divider()
            VStack(spacing: 12) {
                if let file = tab.savedFile {
                    ShareLink("Save video", item: file)
                } else if tab.downloading {
                    ProgressView("Downloading video")
                } else if let url = tab.videoURL {
                    Button(tab.downloadFailed ? "Download failed. Try again" : "Download video") {
                        Task { await tab.download(url) }
                    }
                    .buttonStyle(.borderedProminent)
                } else if tab.playing, let url = tab.streamURL, streams.progress == nil {
                    Button("Download video") {
                        Task {
                            let store = tab.webView.configuration.websiteDataStore.httpCookieStore
                            streams.start(url, title: tab.title.isEmpty ? "Video" : tab.title, cookies: await store.allCookies())
                        }
                    }
                    .buttonStyle(.borderedProminent)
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
                    Button { showTabs = true } label: {
                        Text("\(model.tabs.count)")
                            .font(.footnote.bold())
                            .frame(minWidth: 22, minHeight: 22)
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(lineWidth: 2))
                    }
                    .accessibilityLabel("Tabs")
                }
                .font(.title3)
                .padding(.horizontal, 24)
            }
            .padding()
        }
    }
}

struct TabsView: View {
    @ObservedObject var model: BrowserModel
    @Binding var isPresented: Bool

    var body: some View {
        NavigationStack {
            List {
                Toggle("Block ads and trackers", isOn: $model.adBlock)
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
            message = "Download failed"
            if let location { try? FileManager.default.removeItem(at: fileURL(location)) }
            return
        }
        saved.append(location)
        UserDefaults.standard.set(saved, forKey: "streams")
        message = "Saved for offline viewing"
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
