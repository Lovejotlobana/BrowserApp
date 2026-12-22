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
        webView.publisher(for: \.canGoForward).assign(to: &$canGoForward)
        webView.publisher(for: \.isLoading).assign(to: &$isLoading)
        load("https://duckduckgo.com")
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
        // Only plain video files can be saved, not streams (blob: or .m3u8)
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

    // Open "new tab" links in the current view
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }
}

struct WebContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct BrowserView: View {
    @StateObject private var browser = Browser()
    @StateObject private var streams = StreamDownloader()
    @State private var showSaved = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 0) {
            WebContainer(webView: browser.webView)
            Divider()
            VStack(spacing: 12) {
                if let file = browser.savedFile {
                    ShareLink("Save video", item: file)
                } else if browser.downloading {
                    ProgressView("Downloading video")
                } else if let url = browser.videoURL {
                    Button(browser.downloadFailed ? "Download failed. Try again" : "Download video") {
                        Task { await browser.download(url) }
                    }
                    .buttonStyle(.borderedProminent)
                } else if browser.playing, let url = browser.streamURL, streams.progress == nil {
                    Button("Download video") {
                        Task {
                            let store = browser.webView.configuration.websiteDataStore.httpCookieStore
                            streams.start(url, title: browser.webView.title ?? "Video", cookies: await store.allCookies())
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

                TextField("Search or enter address", text: $browser.address)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .onSubmit { browser.load(browser.address) }

                HStack {
                    Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!browser.canGoBack)
                        .accessibilityLabel("Back")
                    Spacer()
                    Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!browser.canGoForward)
                        .accessibilityLabel("Forward")
                    Spacer()
                    Button {
                        if browser.isLoading { browser.webView.stopLoading() }
                        else { browser.webView.reload() }
                    } label: {
                        Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                    }
                    .accessibilityLabel(browser.isLoading ? "Stop" : "Reload")
                    Spacer()
                    Button { showSaved = true } label: { Image(systemName: "arrow.down.circle") }
                        .accessibilityLabel("Saved streams")
                }
                .font(.title3)
                .padding(.horizontal, 24)
            }
            .padding()
        }
        .sheet(isPresented: $showSaved) { SavedView(streams: streams) }
    }
}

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
