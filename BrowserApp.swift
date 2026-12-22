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
        const oldFetch = window.fetch;
        window.fetch = function (input) {
            report(input && input.url ? input.url : input);
            return oldFetch.apply(this, arguments);
        };
        const oldOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open =
