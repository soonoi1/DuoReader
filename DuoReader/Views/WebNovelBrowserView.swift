import SwiftUI
import WebKit
import Observation

enum BookSearchEngine: String, CaseIterable, Identifiable {
    case bing = "必应"
    case baidu = "百度"
    case sogou = "搜狗"
    case google = "Google"

    var id: String { rawValue }

    func searchURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return homeURL }

        // If the user typed a direct URL/domain, navigate straight there
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            return URL(string: trimmed)
        }
        if trimmed.contains(".") && !trimmed.contains(" ") && trimmed.range(of: #"^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}(/.*)?$"#, options: .regularExpression) != nil {
            return URL(string: "https://" + trimmed)
        }

        // Automatically enrich pure book names with "小说 目录" unless user already included search keywords
        let enriched: String
        if trimmed.contains("小说") || trimmed.contains("目录") || trimmed.contains("全文") || trimmed.contains("章节") {
            enriched = trimmed
        } else {
            enriched = "\(trimmed) 小说 目录"
        }
        let encoded = enriched.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? enriched

        switch self {
        case .bing:
            return URL(string: "https://cn.bing.com/search?q=\(encoded)")
        case .baidu:
            return URL(string: "https://m.baidu.com/s?word=\(encoded)")
        case .sogou:
            return URL(string: "https://m.sogou.com/web/searchList.jsp?keyword=\(encoded)")
        case .google:
            return URL(string: "https://www.google.com/search?q=\(encoded)")
        }
    }

    var homeURL: URL? {
        switch self {
        case .bing: return URL(string: "https://cn.bing.com")
        case .baidu: return URL(string: "https://m.baidu.com")
        case .sogou: return URL(string: "https://m.sogou.com")
        case .google: return URL(string: "https://www.google.com")
        }
    }
}

@Observable
@MainActor
final class BrowserController {
    weak var webView: WKWebView?
    var currentURLString: String = ""
    var pageTitle: String = "搜书浏览器"
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    var estimatedProgress: Double = 0
    var detectedDirectoryURL: URL?

    func load(_ url: URL) {
        var req = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 30)
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        webView?.load(req)
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reloadOrStop() {
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reload()
        }
    }

    /// Extracts rendered DOM title, author, links, and directory button straight from the live WKWebView!
    func extractLivePagePayload() async -> (title: String, author: String, summary: String, links: [DiscoveredChapterLink], fullTOCURL: URL?) {
        guard let webView, let pageURL = webView.url else {
            return ("", "", "", [], nil)
        }
        let js = #"""
        (() => {
          const ogTitle = document.querySelector('meta[property="og:title"]')?.content || '';
          const h1 = document.querySelector('h1')?.innerText || '';
          const title = (ogTitle || h1 || document.title || '').trim();
          const author = document.querySelector('meta[property="og:novel:author"]')?.content
            || document.querySelector('meta[name="author"]')?.content
            || '';
          const summary = document.querySelector('meta[property="og:description"]')?.content
            || document.querySelector('meta[name="description"]')?.content
            || '';
          const links = [];
          let fullTOC = '';
          const anchors = Array.from(document.querySelectorAll('a[href]'));
          for (const a of anchors) {
            const href = a.href || (a.getAttribute('href') || '').trim();
            if (!href || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
            const text = (a.innerText || a.textContent || '').replace(/\s+/g, ' ').trim();
            if (!text) continue;
            if (!fullTOC && /^(?:查看全部目录|全部目录|完整目录|章节目录|全部章节|查看目录|返回目录|目录|书页\s*\/\s*目录|全部章節|完整目錄|章節目錄)$/.test(text)) {
              fullTOC = href;
            }
            links.push({ href, text });
          }
          return { title, author, summary, links, fullTOC };
        })();
        """#
        guard let raw = try? await webView.evaluateJavaScript(js),
              let dict = raw as? [String: Any] else {
            return (pageTitle, "", "", [], nil)
        }
        let title = (dict["title"] as? String) ?? pageTitle
        let author = (dict["author"] as? String) ?? ""
        let summary = (dict["summary"] as? String) ?? ""
        let rawLinks = (dict["links"] as? [[String: String]]) ?? []
        var links: [DiscoveredChapterLink] = []
        for item in rawLinks {
            if let href = item["href"], let text = item["text"],
               let resolved = URL(string: href, relativeTo: pageURL)?.absoluteURL {
                links.append(DiscoveredChapterLink(title: text, url: resolved))
            }
        }
        let fullTOC = (dict["fullTOC"] as? String).flatMap { URL(string: $0, relativeTo: pageURL)?.absoluteURL }
        return (title, author, summary, links, fullTOC)
    }

    func probeDirectoryButtonInLiveDOM() async {
        guard let webView, let pageURL = webView.url else {
            detectedDirectoryURL = nil
            return
        }
        let host = (pageURL.host ?? "").lowercased()
        // Never treat search engine result pages as a novel chapter/TOC page
        if host.contains("bing.com") || host.contains("baidu.com") || host.contains("sogou.com") || host.contains("google.") {
            detectedDirectoryURL = nil
            return
        }
        let js = #"""
        (() => {
          const anchors = Array.from(document.querySelectorAll('a[href]'));
          for (const a of anchors) {
            const href = a.href || '';
            if (!href || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
            const text = (a.innerText || a.textContent || '').replace(/\s+/g, '').trim();
            if (/^(?:查看全部目录|全部目录|完整目录|章节目录|全部章节|查看目录|返回目录|书页\/目录|全部章節|完整目錄|章節目錄)$/.test(text)) {
              return href;
            }
          }
          return '';
        })();
        """#
        if let href = try? await webView.evaluateJavaScript(js) as? String,
           !href.isEmpty,
           let url = URL(string: href, relativeTo: pageURL)?.absoluteURL,
           url.absoluteString != pageURL.absoluteString {
            detectedDirectoryURL = url
        } else {
            detectedDirectoryURL = nil
        }
    }
}

private struct EmbeddedBrowserWebView: UIViewRepresentable {
    let controller: BrowserController
    let initialURL: URL?

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = BookSourceRule.defaultGeneric.userAgent

        context.coordinator.bind(to: wv)
        controller.webView = wv

        if let initialURL {
            controller.load(initialURL)
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let controller: BrowserController
        private var observations: [NSKeyValueObservation] = []

        init(controller: BrowserController) {
            self.controller = controller
        }

        func bind(to webView: WKWebView) {
            observations = [
                webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.canGoBack = wv.canGoBack }
                },
                webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.canGoForward = wv.canGoForward }
                },
                webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.isLoading = wv.isLoading }
                },
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in self?.controller.estimatedProgress = wv.estimatedProgress }
                },
                webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in
                        if let u = wv.url?.absoluteString {
                            self?.controller.currentURLString = u
                        }
                    }
                },
                webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                    Task { @MainActor in
                        if let t = wv.title, !t.isEmpty {
                            self?.controller.pageTitle = t
                        }
                    }
                }
            ]
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                await controller.probeDirectoryButtonInLiveDOM()
            }
        }

        // Keep target="_blank" & window.open links inside our built-in browser instead of dropping them!
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            // Block app-store / ad redirect schemes while permitting http/https navigation normally
            if let scheme = navigationAction.request.url?.scheme?.lowercased(),
               scheme != "http", scheme != "https", scheme != "about" {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}

/// Full Built-In Book Search Browser:
/// Search any novel name directly inside DuoReader, browse to the book's directory page,
/// and tap "抓取当前页全本" to parse & background-download the entire book in 1 tap!
struct WebNovelBrowserView: View {
    let initialQuery: String
    let initialEngine: BookSearchEngine
    let selectedRule: BookSourceRule
    let defaultCategory: String
    let defaultConcurrency: Int
    let onDispatchedDownload: (String) -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(BookDownloadManager.self) private var downloadManager
    @Environment(\.dismiss) private var dismiss

    @State private var controller = BrowserController()
    @State private var engine: BookSearchEngine
    @State private var omnibarText: String
    @State private var isGrabbing = false
    @State private var grabError: String?
    @State private var discoveredBook: DiscoveredWebBook?
    @State private var crawlStartText = "1"
    @State private var crawlEndText = "1"
    @State private var concurrency: Int
    @State private var forceBrowserRender = false
    @State private var category: String
    @FocusState private var omnibarFocused: Bool

    init(
        initialQuery: String,
        initialEngine: BookSearchEngine = .bing,
        selectedRule: BookSourceRule = .defaultGeneric,
        defaultCategory: String = "搜书抓取",
        defaultConcurrency: Int = 10,
        onDispatchedDownload: @escaping (String) -> Void
    ) {
        self.initialQuery = initialQuery
        self.initialEngine = initialEngine
        self.selectedRule = selectedRule
        self.defaultCategory = defaultCategory
        self.defaultConcurrency = defaultConcurrency
        self.onDispatchedDownload = onDispatchedDownload
        _engine = State(initialValue: initialEngine)
        _omnibarText = State(initialValue: initialQuery)
        _concurrency = State(initialValue: defaultConcurrency)
        _category = State(initialValue: defaultCategory.isEmpty ? "搜书抓取" : defaultCategory)
    }

    private var isOnSearchEnginePage: Bool {
        let host = (URL(string: controller.currentURLString)?.host ?? "").lowercased()
        return host.isEmpty || host.contains("bing.com") || host.contains("baidu.com") || host.contains("sogou.com") || host.contains("google.")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Top Omnibar (Book Name Search + Direct URL + Search Engine Switcher)
                HStack(spacing: 8) {
                    Menu {
                        ForEach(BookSearchEngine.allCases) { eng in
                            Button {
                                engine = eng
                                if !omnibarText.trimmingCharacters(in: .whitespaces).isEmpty {
                                    submitOmnibar()
                                }
                            } label: {
                                Label(eng.rawValue, systemImage: engine == eng ? "checkmark" : "magnifyingglass")
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(engine.rawValue)
                                .font(.caption.weight(.semibold))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color(.secondarySystemFill), in: Capsule())
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("搜书名或输入网址…", text: $omnibarText)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .focused($omnibarFocused)
                            .onSubmit { submitOmnibar() }

                        if !omnibarText.isEmpty && omnibarFocused {
                            Button {
                                omnibarText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    Button("搜索") {
                        submitOmnibar()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)

                // Slim loading progress indicator
                if controller.isLoading {
                    ProgressView(value: max(0.08, controller.estimatedProgress))
                        .tint(Color.accentColor)
                        .scaleEffect(y: 0.6)
                }

                // Helpful error banner if grab found 0 chapters
                if let err = grabError {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption2)
                            .lineLimit(2)
                        Spacer()
                        Button { grabError = nil } label: {
                            Image(systemName: "xmark").font(.caption2)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.12))
                }

                // Live Interactive WKWebView
                EmbeddedBrowserWebView(
                    controller: controller,
                    initialURL: engine.searchURL(for: initialQuery)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Bottom Browser Controls + 1-Tap Full-Book Grab Action Bar
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 12) {
                        Button { controller.goBack() } label: {
                            Image(systemName: "chevron.backward")
                                .font(.body.weight(.semibold))
                                .frame(width: 34, height: 34)
                        }
                        .disabled(!controller.canGoBack)

                        Button { controller.goForward() } label: {
                            Image(systemName: "chevron.forward")
                                .font(.body.weight(.semibold))
                                .frame(width: 34, height: 34)
                        }
                        .disabled(!controller.canGoForward)

                        Button { controller.reloadOrStop() } label: {
                            Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                                .font(.body.weight(.medium))
                                .frame(width: 34, height: 34)
                        }

                        if let dirURL = controller.detectedDirectoryURL {
                            Button {
                                controller.load(dirURL)
                            } label: {
                                Label("去目录", systemImage: "list.bullet")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Spacer()

                        Button {
                            grabCurrentPage()
                        } label: {
                            HStack(spacing: 6) {
                                if isGrabbing {
                                    ProgressView()
                                        .tint(.white)
                                        .scaleEffect(0.8)
                                    Text("识别目录中…")
                                } else {
                                    Image(systemName: "arrow.down.doc.fill")
                                    Text(isOnSearchEnginePage ? "请先点进小说页" : "抓取当前页全本")
                                }
                            }
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(isOnSearchEnginePage ? Color.secondary.opacity(0.35) : Color.accentColor, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .disabled(isGrabbing || controller.currentURLString.isEmpty)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
            .navigationTitle(controller.pageTitle.isEmpty ? "搜书浏览器" : controller.pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onChange(of: controller.currentURLString) { _, newURL in
                if !omnibarFocused && !newURL.isEmpty && !isOnSearchEnginePage {
                    omnibarText = newURL
                }
            }
            .sheet(item: Binding(
                get: { discoveredBook.map { IdentifiableDiscoveredBook(book: $0) } },
                set: { if $0 == nil { discoveredBook = nil } }
            )) { wrapper in
                BrowserGrabConfirmSheet(
                    found: wrapper.book,
                    startText: $crawlStartText,
                    endText: $crawlEndText,
                    concurrency: $concurrency,
                    forceBrowserRender: $forceBrowserRender,
                    category: $category,
                    onStartDownload: { start, end in
                        let safeStart = max(1, min(wrapper.book.chapters.count, start))
                        let safeEnd = max(safeStart, min(wrapper.book.chapters.count, end))
                        let slice = Array(wrapper.book.chapters[(safeStart - 1)..<safeEnd])
                        guard !slice.isEmpty else { return }
                        downloadManager.startWebBookDownload(
                            discovered: wrapper.book,
                            selectedChapters: slice,
                            rule: selectedRule,
                            category: category.isEmpty ? "搜书抓取" : category,
                            concurrency: concurrency,
                            forceBrowserRender: forceBrowserRender,
                            store: store
                        )
                        discoveredBook = nil
                        onDispatchedDownload("《\(wrapper.book.title)》共 \(slice.count) 章已加入 \(concurrency) 路后台并发抓取队列！")
                        dismiss()
                    }
                )
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func submitOmnibar() {
        omnibarFocused = false
        grabError = nil
        if let url = engine.searchURL(for: omnibarText) {
            controller.load(url)
        }
    }

    private func grabCurrentPage() {
        guard let url = URL(string: controller.currentURLString) else { return }
        if isOnSearchEnginePage {
            grabError = "当前仍在搜索结果页，请先点击进入目标小说网站的详情页或全部章节目录页，再点「抓取当前页全本」。"
            return
        }
        isGrabbing = true
        grabError = nil

        Task {
            let live = await controller.extractLivePagePayload()
            let found = await WebNovelScraperService.shared.inspectFromLiveBrowser(
                pageURL: url,
                pageTitle: live.title,
                authorHint: live.author,
                summaryHint: live.summary,
                domLinks: live.links,
                fullTOCURL: live.fullTOCURL,
                rule: selectedRule
            )
            await MainActor.run {
                isGrabbing = false
                if found.chapters.isEmpty {
                    grabError = "未在当前页识别出章节目录，请点击网页中的「目录 / 全部章节」按钮进入目录页后再试。"
                } else {
                    crawlStartText = "1"
                    crawlEndText = "\(found.chapters.count)"
                    discoveredBook = found
                }
            }
        }
    }
}

private struct IdentifiableDiscoveredBook: Identifiable {
    let id = UUID()
    let book: DiscoveredWebBook
}

private struct BrowserGrabConfirmSheet: View {
    let found: DiscoveredWebBook
    @Binding var startText: String
    @Binding var endText: String
    @Binding var concurrency: Int
    @Binding var forceBrowserRender: Bool
    @Binding var category: String
    let onStartDownload: (Int, Int) -> Void

    @Environment(\.dismiss) private var dismiss

    private var parsedStart: Int {
        max(1, min(found.chapters.count, Int(startText) ?? 1))
    }
    private var parsedEnd: Int {
        max(parsedStart, min(found.chapters.count, Int(endText) ?? found.chapters.count))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("识别结果") {
                    LabeledContent("书名", value: AudioPlayerEngine.toSimplified(found.title))
                    LabeledContent("作者", value: AudioPlayerEngine.toSimplified(found.author))
                    LabeledContent("识别章节", value: "共 \(found.chapters.count) 章")
                    if let first = found.chapters.first, let last = found.chapters.last {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("首章：\(AudioPlayerEngine.toSimplified(first.title))")
                            Text("末章：\(AudioPlayerEngine.toSimplified(last.title))")
                        }
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    }
                }

                Section("抓取范围与性能") {
                    HStack {
                        Text("入库分类")
                        Spacer()
                        TextField("搜书抓取", text: $category)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 140)
                    }

                    HStack(spacing: 8) {
                        Text("区间：第").font(.caption).foregroundStyle(.secondary)
                        TextField("1", text: $startText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 66)
                        Text("至").font(.caption).foregroundStyle(.secondary)
                        TextField("\(found.chapters.count)", text: $endText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 76)
                        Text("章").font(.caption).foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("并发数")
                        Spacer()
                        Picker("", selection: $concurrency) {
                            Text("6 路").tag(6)
                            Text("10 路").tag(10)
                            Text("16 路").tag(16)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 200)
                    }

                    Toggle("强制深度渲染（自动已支持防反序/补缺字）", isOn: $forceBrowserRender)
                        .font(.caption)
                }

                Section {
                    Button {
                        onStartDownload(1, found.chapters.count)
                    } label: {
                        Label("一键后台下载全部 \(found.chapters.count) 章", systemImage: "arrow.down.circle.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if parsedStart != 1 || parsedEnd != found.chapters.count {
                        Button("仅下载第 \(parsedStart) - \(parsedEnd) 章（共 \(parsedEnd - parsedStart + 1) 章）") {
                            onStartDownload(parsedStart, parsedEnd)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("确认全本抓取")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回网页") { dismiss() }
                }
            }
        }
    }
}
