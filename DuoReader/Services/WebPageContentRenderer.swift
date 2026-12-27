import Foundation
import WebKit

struct RenderedChapterPageResult: Sendable {
    var paragraphs: [String]
    var nextSubPageURL: URL?
    var detectedRTL: Bool
}

struct RenderedTOCResult: Sendable {
    var title: String
    var links: [DiscoveredChapterLink]
    var nextPageURL: URL?
    var fullTOCURL: URL?
}

/// High-concurrency offscreen WKWebView pool that faithfully executes standard page CSS & DOM layout
/// (resolving CSS `direction: rtl; unicode-bidi: bidi-override`, CSS `::before`/`::after` `content`,
/// hidden `display:none`/`font-size:0` decoy spans, CSS flex `order`/`row-reverse`, and JS-rendered DOM text).
/// Images & media are blocked via WKContentRuleList so 6 concurrent workers stay lightweight and fast on iPhone Duo!
@MainActor
final class WebPageContentRenderer {
    static let shared = WebPageContentRenderer()

    private let maxWorkers = 6
    private var idleWorkers: [OffscreenRenderWorker] = []
    private var allWorkers: [OffscreenRenderWorker] = []
    private var totalCreated = 0
    private var waiters: [(id: UUID, cont: CheckedContinuation<OffscreenRenderWorker, Error>)] = []
    private var contentRuleList: WKContentRuleList?
    private var ruleListPrepared = false

    private init() {}

    /// Aborts all active/idle WKWebView workers (e.g. on iOS background suspension or foreground recovery)
    /// so no suspended WebContent helper process can ever deadlock future renders!
    func resetPool() {
        for worker in allWorkers {
            worker.abortAndDiscard()
        }
        allWorkers.removeAll()
        idleWorkers.removeAll()
        totalCreated = 0

        let pendingWaiters = waiters
        waiters.removeAll()
        for item in pendingWaiters {
            item.cont.resume(throwing: CancellationError())
        }
    }

    // MARK: - Public API

    func renderChapterPage(
        url: URL,
        userAgent: String,
        nextChapterURL: URL?
    ) async throws -> RenderedChapterPageResult {
        try Task.checkCancellation()
        await prepareContentRulesIfNeeded()
        let worker = try await acquireWorker()
        defer { releaseWorker(worker) }
        return try await worker.loadAndExtractChapter(
            url: url,
            userAgent: userAgent,
            nextChapterURL: nextChapterURL
        )
    }

    func renderChapterHTML(
        html: String,
        baseURL: URL,
        userAgent: String,
        nextChapterURL: URL?
    ) async throws -> RenderedChapterPageResult {
        try Task.checkCancellation()
        await prepareContentRulesIfNeeded()
        let worker = try await acquireWorker()
        defer { releaseWorker(worker) }
        return try await worker.loadHTMLAndExtractChapter(
            html: html,
            baseURL: baseURL,
            userAgent: userAgent,
            nextChapterURL: nextChapterURL
        )
    }

    func renderTOCPage(url: URL, userAgent: String) async throws -> RenderedTOCResult {
        try Task.checkCancellation()
        await prepareContentRulesIfNeeded()
        let worker = try await acquireWorker()
        defer { releaseWorker(worker) }
        return try await worker.loadAndExtractTOC(url: url, userAgent: userAgent)
    }

    // MARK: - Pool Management

    private func prepareContentRulesIfNeeded() async {
        guard !ruleListPrepared else { return }
        ruleListPrepared = true
        let rulesJSON = """
        [
          {
            "trigger": {
              "url-filter": ".*",
              "resource-type": ["image", "media"]
            },
            "action": { "type": "block" }
          }
        ]
        """
        contentRuleList = await withCheckedContinuation { cont in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "DuoReaderFastTextOnly",
                encodedContentRuleList: rulesJSON
            ) { list, _ in
                cont.resume(returning: list)
            }
        }
    }

    private func acquireWorker() async throws -> OffscreenRenderWorker {
        try Task.checkCancellation()
        while let worker = idleWorkers.popLast() {
            if !worker.isDiscarded {
                return worker
            }
        }
        if totalCreated < maxWorkers {
            totalCreated += 1
            let worker = OffscreenRenderWorker(ruleList: contentRuleList)
            allWorkers.append(worker)
            return worker
        }
        let waiterId = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                waiters.append((waiterId, cont))
            }
        } onCancel: {
            Task { @MainActor in
                if let idx = self.waiters.firstIndex(where: { $0.id == waiterId }) {
                    let removed = self.waiters.remove(at: idx)
                    removed.cont.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func releaseWorker(_ worker: OffscreenRenderWorker) {
        if worker.isDiscarded {
            allWorkers.removeAll { $0 === worker }
            totalCreated = max(0, totalCreated - 1)
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                totalCreated += 1
                let fresh = OffscreenRenderWorker(ruleList: contentRuleList)
                allWorkers.append(fresh)
                next.cont.resume(returning: fresh)
            }
            return
        }
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.cont.resume(returning: worker)
        } else {
            idleWorkers.append(worker)
        }
    }
}

// MARK: - Single Offscreen WKWebView Worker

@MainActor
private final class OffscreenRenderWorker: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var navContinuation: CheckedContinuation<Void, Error>?
    private var jsContinuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var jsTimeoutTask: Task<Void, Never>?
    private(set) var isDiscarded = false

    init(ruleList: WKContentRuleList?) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.suppressesIncrementalRendering = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        if let ruleList {
            config.userContentController.add(ruleList)
        }
        self.webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        super.init()
        self.webView.navigationDelegate = self
    }

    func abortAndDiscard() {
        isDiscarded = true
        timeoutTask?.cancel()
        jsTimeoutTask?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        if let pending = navContinuation {
            navContinuation = nil
            pending.resume(throwing: CancellationError())
        }
        if let pendingJS = jsContinuation {
            jsContinuation = nil
            pendingJS.resume(throwing: CancellationError())
        }
    }

    func loadAndExtractChapter(
        url: URL,
        userAgent: String,
        nextChapterURL: URL?
    ) async throws -> RenderedChapterPageResult {
        guard !isDiscarded else { throw CancellationError() }
        webView.customUserAgent = userAgent
        try await loadURL(url, timeoutSeconds: 12)
        return try await evaluateChapterExtraction(baseURL: url, nextChapterURL: nextChapterURL)
    }

    func loadHTMLAndExtractChapter(
        html: String,
        baseURL: URL,
        userAgent: String,
        nextChapterURL: URL?
    ) async throws -> RenderedChapterPageResult {
        guard !isDiscarded else { throw CancellationError() }
        webView.customUserAgent = userAgent
        try await loadHTMLString(html, baseURL: baseURL, timeoutSeconds: 9)
        return try await evaluateChapterExtraction(baseURL: baseURL, nextChapterURL: nextChapterURL)
    }

    func loadAndExtractTOC(url: URL, userAgent: String) async throws -> RenderedTOCResult {
        guard !isDiscarded else { throw CancellationError() }
        webView.customUserAgent = userAgent
        try await loadURL(url, timeoutSeconds: 14)
        try Task.checkCancellation()
        try? await Task.sleep(nanoseconds: 250_000_000)

        let dict = try await evaluateJSWithTimeout(Self.tocExtractionJS, timeoutSeconds: 6)
        guard let dict else {
            return RenderedTOCResult(title: "", links: [], nextPageURL: nil, fullTOCURL: nil)
        }
        let title = (dict["title"] as? String) ?? ""
        let rawLinks = (dict["links"] as? [[String: String]]) ?? []
        var links: [DiscoveredChapterLink] = []
        for item in rawLinks {
            if let href = item["href"], let text = item["text"],
               let resolved = URL(string: href, relativeTo: url)?.absoluteURL {
                links.append(DiscoveredChapterLink(title: text, url: resolved))
            }
        }
        let nextPageURL = (dict["nextPage"] as? String).flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        let fullTOCURL = (dict["fullTOC"] as? String).flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        return RenderedTOCResult(title: title, links: links, nextPageURL: nextPageURL, fullTOCURL: fullTOCURL)
    }

    private func evaluateChapterExtraction(
        baseURL: URL,
        nextChapterURL: URL?
    ) async throws -> RenderedChapterPageResult {
        var bestParagraphs: [String] = []
        var bestNextURL: URL?
        var detectedRTL = false

        // Wait briefly for CSS layout & lightweight DOM scripts to settle; retry if content is still populating
        let waitDelays: [UInt64] = [240_000_000, 280_000_000, 380_000_000]
        for (attempt, delay) in waitDelays.enumerated() {
            try Task.checkCancellation()
            guard !isDiscarded else { throw CancellationError() }
            try await Task.sleep(nanoseconds: delay)
            try Task.checkCancellation()

            if let dict = try await evaluateJSWithTimeout(Self.chapterExtractionJS, timeoutSeconds: 5) {
                let paras = (dict["paragraphs"] as? [String]) ?? []
                let rtl = (dict["detectedRTL"] as? Bool) ?? false
                let nextHref = dict["nextSubPage"] as? String

                let charCount = paras.reduce(0) { $0 + $1.count }
                if charCount > bestParagraphs.reduce(0, { $0 + $1.count }) {
                    bestParagraphs = paras
                    detectedRTL = rtl
                }
                if let nextHref, !nextHref.isEmpty,
                   let resolved = URL(string: nextHref, relativeTo: baseURL)?.absoluteURL,
                   resolved.host == baseURL.host,
                   resolved.absoluteString != baseURL.absoluteString,
                   resolved.absoluteString != nextChapterURL?.absoluteString {
                    bestNextURL = resolved
                }

                if charCount >= 160 || attempt == waitDelays.count - 1 {
                    break
                }
            }
        }

        // Reset webView to lightweight blank page so memory stays tiny between jobs
        webView.stopLoading()
        return RenderedChapterPageResult(
            paragraphs: bestParagraphs,
            nextSubPageURL: bestNextURL,
            detectedRTL: detectedRTL
        )
    }

    private func evaluateJSWithTimeout(_ script: String, timeoutSeconds: Double) async throws -> [String: Any]? {
        try Task.checkCancellation()
        guard !isDiscarded else { throw CancellationError() }

        let expr = script.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        let wrapped = "JSON.stringify(\(expr))"
        let jsonStr: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                if Task.isCancelled || self.isDiscarded {
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.jsContinuation = cont
                self.jsTimeoutTask?.cancel()
                self.jsTimeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard let self, let pending = self.jsContinuation else { return }
                    self.jsContinuation = nil
                    self.isDiscarded = true
                    self.webView.stopLoading()
                    pending.resume(throwing: URLError(.timedOut))
                }
                self.webView.evaluateJavaScript(wrapped) { [weak self] value, error in
                    guard let self, let pending = self.jsContinuation else { return }
                    self.jsContinuation = nil
                    self.jsTimeoutTask?.cancel()
                    if let error {
                        pending.resume(throwing: error)
                    } else {
                        pending.resume(returning: (value as? String) ?? "")
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.jsTimeoutTask?.cancel()
                if let pending = self.jsContinuation {
                    self.jsContinuation = nil
                    pending.resume(throwing: CancellationError())
                }
            }
        }
        guard let data = jsonStr.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    private func loadURL(_ url: URL, timeoutSeconds: Double) async throws {
        try Task.checkCancellation()
        guard !isDiscarded else { throw CancellationError() }
        webView.stopLoading()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || self.isDiscarded {
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.navContinuation = cont
                self.timeoutTask?.cancel()
                self.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard let self, let pending = self.navContinuation else { return }
                    self.navContinuation = nil
                    // Even if subresources are slow, the main DOM is usually ready — proceed to extract!
                    pending.resume()
                }
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
                req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
                self.webView.load(req)
            }
        } onCancel: {
            Task { @MainActor in
                self.timeoutTask?.cancel()
                self.webView.stopLoading()
                if let pending = self.navContinuation {
                    self.navContinuation = nil
                    pending.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func loadHTMLString(_ html: String, baseURL: URL, timeoutSeconds: Double) async throws {
        try Task.checkCancellation()
        guard !isDiscarded else { throw CancellationError() }
        webView.stopLoading()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || self.isDiscarded {
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.navContinuation = cont
                self.timeoutTask?.cancel()
                self.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard let self, let pending = self.navContinuation else { return }
                    self.navContinuation = nil
                    pending.resume()
                }
                self.webView.loadHTMLString(html, baseURL: baseURL)
            }
        } onCancel: {
            Task { @MainActor in
                self.timeoutTask?.cancel()
                self.webView.stopLoading()
                if let pending = self.navContinuation {
                    self.navContinuation = nil
                    pending.resume(throwing: CancellationError())
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        timeoutTask?.cancel()
        if let pending = navContinuation {
            navContinuation = nil
            pending.resume()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishWithErrorIfNeeded(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishWithErrorIfNeeded(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isDiscarded = true
        timeoutTask?.cancel()
        jsTimeoutTask?.cancel()
        if let pending = navContinuation {
            navContinuation = nil
            pending.resume(throwing: URLError(.networkConnectionLost))
        }
        if let pendingJS = jsContinuation {
            jsContinuation = nil
            pendingJS.resume(throwing: URLError(.networkConnectionLost))
        }
    }

    private func finishWithErrorIfNeeded(_ error: Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        timeoutTask?.cancel()
        if let pending = navContinuation {
            navContinuation = nil
            pending.resume(throwing: error)
        }
    }

    // MARK: - Visual DOM Extraction Scripts

    /// Faithful browser-computed DOM text extractor:
    /// - Resolves CSS ::before / ::after `content` (recovering CSS-injected Chinese characters!)
    /// - Skips hidden decoy nodes (`display:none`, `visibility:hidden`, `opacity:0`, `font-size:0`, zero-box overflow hidden)
    /// - Detects CSS `direction: rtl` + `unicode-bidi: bidi-override` / `<bdo dir="rtl">` / `flex-direction: row-reverse`
    ///   and restores true left-to-right visual reading order
    /// - Respects CSS flex `column-reverse` & `order` on paragraph containers
    /// - Detects intra-chapter "下一页" sub-page link (distinct from "下一章")
    private static let chapterExtractionJS: String = #"""
    (() => {
      const BLOCK_TAGS = new Set(['P','DIV','SECTION','ARTICLE','LI','H1','H2','H3','H4','H5','H6','BLOCKQUOTE','PRE']);
      const SKIP_TAGS = new Set(['SCRIPT','STYLE','NOSCRIPT','IFRAME','TEMPLATE','SVG','CANVAS','BUTTON','INPUT','SELECT','TEXTAREA','NAV','HEADER','FOOTER']);

      function cleanPseudo(raw) {
        if (!raw || raw === 'none' || raw === 'normal' || raw === '""' || raw === "''") return '';
        let s = raw.trim();
        if ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) {
          s = s.slice(1, -1);
        }
        if (!s) return '';
        s = s.replace(/\\"/g, '"').replace(/\\'/g, "'").replace(/\\\\/g, '\\');
        return s;
      }

      function isHidden(el) {
        if (!el || el.nodeType !== 1) return false;
        if (SKIP_TAGS.has(el.tagName)) return true;
        if (el.hidden || el.getAttribute('aria-hidden') === 'true') return true;
        const cs = window.getComputedStyle(el);
        if (!cs) return false;
        if (cs.display === 'none' || cs.visibility === 'hidden') return true;
        if (parseFloat(cs.opacity) === 0) return true;
        const fs = parseFloat(cs.fontSize);
        if (!isNaN(fs) && fs <= 0.5) return true;
        const ti = parseFloat(cs.textIndent);
        if (!isNaN(ti) && ti < -500) return true;
        if (cs.overflow === 'hidden') {
          const w = parseFloat(cs.width), h = parseFloat(cs.height);
          if ((!isNaN(w) && w === 0) || (!isNaN(h) && h === 0)) return true;
        }
        return false;
      }

      function isRTLOverride(el) {
        if (!el || el.nodeType !== 1) return false;
        if (el.tagName === 'BDO' && (el.getAttribute('dir') || '').toLowerCase() === 'rtl') return true;
        const cs = window.getComputedStyle(el);
        if (!cs) return false;
        const dir = (cs.direction || '').toLowerCase();
        const bidi = (cs.unicodeBidi || '').toLowerCase();
        if (dir === 'rtl' && (bidi.includes('override') || bidi === 'bidi-override')) return true;
        return false;
      }

      function reverseGraphemes(str) {
        return Array.from(str).reverse().join('');
      }

      let globalRTLDetected = false;

      function extractInlineText(node, ancestorRTL) {
        if (!node) return '';
        if (node.nodeType === 3) {
          return node.nodeValue || '';
        }
        if (node.nodeType !== 1) return '';
        if (node.tagName === 'BR') return '\n';
        if (isHidden(node)) return '';

        const cs = window.getComputedStyle(node);
        const selfRTL = isRTLOverride(node);
        const effectiveRTL = ancestorRTL || selfRTL;
        if (selfRTL) globalRTLDetected = true;

        if (node.tagName === 'IMG') {
          const alt = (node.getAttribute('alt') || '').trim();
          if (alt.length === 1 && /[\u4e00-\u9fff]/.test(alt)) return alt;
          return '';
        }

        const beforeText = cleanPseudo(window.getComputedStyle(node, '::before').content);
        const afterText = cleanPseudo(window.getComputedStyle(node, '::after').content);

        let children = Array.from(node.childNodes);
        const isFlexRowRev = cs && cs.display && cs.display.includes('flex') && cs.flexDirection === 'row-reverse';
        if (isFlexRowRev) {
          children = children.reverse();
          globalRTLDetected = true;
        }

        let inner = '';
        for (const child of children) {
          inner += extractInlineText(child, effectiveRTL);
        }

        let combined = beforeText + inner + afterText;
        // If this node itself starts an RTL override block (and parent did not), reverse its text segments per line!
        if (selfRTL && !ancestorRTL) {
          combined = combined.split('\n').map(line => reverseGraphemes(line)).join('\n');
        }
        return combined;
      }

      function scoreCandidate(el) {
        if (!el || isHidden(el)) return -1;
        const text = (el.innerText || '').trim();
        if (text.length < 80) return -1;
        let linkLen = 0;
        const links = el.querySelectorAll('a');
        for (const a of links) linkLen += (a.innerText || '').length;
        const cjkCount = (text.match(/[\u4e00-\u9fff]/g) || []).length;
        const pCount = el.querySelectorAll('p').length;
        const brCount = el.querySelectorAll('br').length;
        // Penalize containers that are mostly links (TOCs, navbars, footers)
        if (linkLen > text.length * 0.35) return -1;
        return cjkCount + (pCount * 15) + (brCount * 8) - (linkLen * 3);
      }

      function findContentRoot() {
        const preferredSelectors = [
          '#content', '#chaptercontent', '#BookText', '#txt', '#nr1', '#nr_content', '#novelcontent',
          '#chapterContent', '#txtcontent', '#readcontent', '#htmlContent',
          '.read-content', '.chapter-content', '.content_read', '.showtxt', '.txtnav',
          '.novel-content', '.article-content', '.txt-content', '.chapter_content',
          '.content', 'article'
        ];
        let best = null;
        let bestScore = -1;
        for (const sel of preferredSelectors) {
          const nodes = document.querySelectorAll(sel);
          for (const el of nodes) {
            const s = scoreCandidate(el);
            if (s > bestScore) {
              bestScore = s;
              best = el;
            }
          }
        }
        if (best && bestScore > 120) return best;

        // Readability-style fallback: find deepest high-scoring div/section/article
        const all = document.querySelectorAll('div, section, article, main');
        for (const el of all) {
          const s = scoreCandidate(el);
          if (s > bestScore) {
            bestScore = s;
            best = el;
          }
        }
        return best || document.body;
      }

      function extractParagraphsFromRoot(root) {
        if (!root) return [];
        const rootCS = window.getComputedStyle(root);
        const rootRTL = isRTLOverride(root);
        if (rootRTL) globalRTLDetected = true;

        const isFlexCol = rootCS && rootCS.display && rootCS.display.includes('flex');
        const isColReverse = isFlexCol && rootCS.flexDirection === 'column-reverse';

        // Collect direct children, respecting CSS flex order if used
        let rawChildren = Array.from(root.childNodes);
        if (isFlexCol) {
          const indexed = rawChildren.map((n, idx) => {
            let ord = 0;
            if (n.nodeType === 1) {
              const o = parseInt(window.getComputedStyle(n).order, 10);
              if (!isNaN(o)) ord = o;
            }
            return { n, idx, ord };
          });
          indexed.sort((a, b) => (a.ord !== b.ord) ? (a.ord - b.ord) : (a.idx - b.idx));
          rawChildren = indexed.map(x => x.n);
          if (isColReverse) rawChildren.reverse();
        }

        const paragraphs = [];
        let inlineBuf = '';

        function flushInline() {
          if (!inlineBuf) return;
          const lines = inlineBuf.split('\n');
          for (let line of lines) {
            if (rootRTL) line = reverseGraphemes(line);
            const cleaned = line.replace(/^[\s\u3000]+|[\s\u3000]+$/g, '');
            if (cleaned.length > 0) paragraphs.push(cleaned);
          }
          inlineBuf = '';
        }

        function processBlock(el, inheritedRTL) {
          if (isHidden(el)) return;
          // Skip navigation button strips embedded inside content root
          const aCount = el.querySelectorAll('a').length;
          const fullText = (el.innerText || '').trim();
          if (aCount >= 2 && fullText.length < 40 && /(上一章|下一章|上一页|下一页|目录|书页)/.test(fullText)) {
            return;
          }

          const hasNestedBlocks = Array.from(el.children).some(c => BLOCK_TAGS.has(c.tagName) && !isHidden(c));
          const selfRTL = isRTLOverride(el);
          const effRTL = inheritedRTL || selfRTL;
          if (selfRTL) globalRTLDetected = true;

          if (hasNestedBlocks && el.tagName !== 'P') {
            const subCS = window.getComputedStyle(el);
            let subChildren = Array.from(el.childNodes);
            if (subCS && subCS.display && subCS.display.includes('flex')) {
              const indexed = subChildren.map((n, idx) => {
                let ord = 0;
                if (n.nodeType === 1) {
                  const o = parseInt(window.getComputedStyle(n).order, 10);
                  if (!isNaN(o)) ord = o;
                }
                return { n, idx, ord };
              });
              indexed.sort((a, b) => (a.ord !== b.ord) ? (a.ord - b.ord) : (a.idx - b.idx));
              subChildren = indexed.map(x => x.n);
              if (subCS.flexDirection === 'column-reverse') subChildren.reverse();
            }
            for (const c of subChildren) {
              if (c.nodeType === 1 && BLOCK_TAGS.has(c.tagName)) {
                flushInline();
                processBlock(c, effRTL);
              } else {
                inlineBuf += extractInlineText(c, effRTL);
              }
            }
            flushInline();
            return;
          }

          let text = extractInlineText(el, inheritedRTL);
          if (inheritedRTL && !selfRTL) {
            text = text.split('\n').map(l => reverseGraphemes(l)).join('\n');
          }
          for (const line of text.split('\n')) {
            const cleaned = line.replace(/^[\s\u3000]+|[\s\u3000]+$/g, '');
            if (cleaned.length > 0) paragraphs.push(cleaned);
          }
        }

        for (const child of rawChildren) {
          if (child.nodeType === 1 && BLOCK_TAGS.has(child.tagName)) {
            flushInline();
            processBlock(child, rootRTL);
          } else {
            inlineBuf += extractInlineText(child, rootRTL);
          }
        }
        flushInline();
        return paragraphs;
      }

      function findNextSubPage() {
        const anchors = Array.from(document.querySelectorAll('a[href]'));
        for (const a of anchors) {
          const href = (a.getAttribute('href') || '').trim();
          if (!href || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
          const label = (a.innerText || a.textContent || '').replace(/\s+/g, '').trim();
          // Strictly match intra-chapter next page ("下一页" / "下页" / "下一頁"), NEVER "下一章"!
          if (/^(?:下一页|下页|下一頁|NextPage)(?:[\(（]\d+\/\d+[\)）])?$/i.test(label) ||
              ((label.includes('下一页') || label.includes('下一頁')) && !label.includes('章') && label.length <= 12)) {
            return a.href || href;
          }
        }
        return '';
      }

      const root = findContentRoot();
      const paragraphs = extractParagraphsFromRoot(root);
      const nextSubPage = findNextSubPage();
      return {
        paragraphs: paragraphs,
        nextSubPage: nextSubPage,
        detectedRTL: globalRTLDetected
      };
    })();
    """#

    private static let tocExtractionJS: String = #"""
    (() => {
      const title = document.querySelector('meta[property="og:title"]')?.content
        || document.querySelector('h1')?.innerText
        || document.title
        || '';
      const links = [];
      let nextPage = '';
      let fullTOC = '';
      const anchors = Array.from(document.querySelectorAll('a[href]'));
      for (const a of anchors) {
        const href = a.href || (a.getAttribute('href') || '').trim();
        if (!href || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
        const text = (a.innerText || a.textContent || '').replace(/\s+/g, ' ').trim();
        if (!text) continue;
        if (!nextPage && /^(?:下一页|下页|下一頁|Next)$/i.test(text)) {
          nextPage = href;
        }
        if (!fullTOC && /^(?:查看全部目录|全部目录|完整目录|章节目录|全部章节|查看目录|点击查看全部章节|展开全部章节)$/.test(text)) {
          fullTOC = href;
        }
        links.push({ href, text });
      }
      return { title, links, nextPage, fullTOC };
    })();
    """#
}
