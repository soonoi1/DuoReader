import Foundation

struct DiscoveredChapterLink: Identifiable, Hashable, Codable, Sendable {
    var id: String { url.absoluteString }
    var title: String
    var url: URL
}

struct ResumableCrawlOutcome: Sendable {
    var book: Book
    var chapters: [ChapterContent]
    var completedCount: Int
    var failedIndices: [Int]
    var wasCancelled: Bool
}

struct DiscoveredWebBook: Sendable {
    var title: String
    var author: String
    var summary: String
    var sourceURL: URL
    var chapters: [DiscoveredChapterLink]
}

struct PublicDomainClassic: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var author: String
    var category: String
    var summary: String
    var wikiPrefix: String
    var totalChapters: Int
    var chapterPadWidth: Int
    var suffix: String
    var coverColorHex: String
    var coverAccentHex: String

    static let catalog: [PublicDomainClassic] = [
        PublicDomainClassic(
            id: "classic-xiyouji",
            title: "西游记（百回全本）",
            author: "吴承恩",
            category: "古典仙侠",
            summary: "从维基文库实时抓取并简体精排全本一百回，支持后台下载整理。",
            wikiPrefix: "西遊記/第",
            totalChapters: 100,
            chapterPadWidth: 3,
            suffix: "回",
            coverColorHex: "#7A3E1D",
            coverAccentHex: "#E2B659"
        ),
        PublicDomainClassic(
            id: "classic-sanguo",
            title: "三国演义（全一百二十回）",
            author: "罗贯中",
            category: "历史演义",
            summary: "滚滚长江东逝水，全本一百二十回公版原典自动简繁转换与精排。",
            wikiPrefix: "三國演義/第",
            totalChapters: 120,
            chapterPadWidth: 3,
            suffix: "回",
            coverColorHex: "#1F364D",
            coverAccentHex: "#D96B43"
        ),
        PublicDomainClassic(
            id: "classic-honglou",
            title: "红楼梦（一百二十回）",
            author: "曹雪芹",
            category: "古典文学",
            summary: "满纸荒唐言，一把辛酸泪。维基文库公版精校全本，支持双页与听书。",
            wikiPrefix: "紅樓夢/第",
            totalChapters: 120,
            chapterPadWidth: 3,
            suffix: "回",
            coverColorHex: "#632626",
            coverAccentHex: "#E0A458"
        ),
        PublicDomainClassic(
            id: "classic-fengshen",
            title: "封神演义（百回全本）",
            author: "许仲琳",
            category: "古典仙侠",
            summary: "商周易代、阐截斗法、姜子牙封神，古典修仙神话巅峰之作。",
            wikiPrefix: "封神演義/第",
            totalChapters: 100,
            chapterPadWidth: 3,
            suffix: "回",
            coverColorHex: "#2E4A3E",
            coverAccentHex: "#D4AF37"
        ),
        PublicDomainClassic(
            id: "classic-shuihu",
            title: "水浒传（七十回本）",
            author: "施耐庵",
            category: "武侠演义",
            summary: "梁山一百单八将聚义江湖，草莽英雄传世传奇。",
            wikiPrefix: "水滸傳/第",
            totalChapters: 70,
            chapterPadWidth: 3,
            suffix: "回",
            coverColorHex: "#3A3552",
            coverAccentHex: "#D98A4E"
        )
    ]
}

final class WebNovelScraperService: @unchecked Sendable {
    static let shared = WebNovelScraperService()

    /// Dedicated high-concurrency URLSession unlocking 16 simultaneous connections per host for iPhone Duo!
    private let fastSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    /// Clears stale keep-alive sockets after iOS background suspension so resumed requests connect cleanly.
    func resetNetworkConnections() {
        fastSession.reset {}
    }

    /// Thread-safe set of hosts detected to require WKWebView CSS/JS visual rendering
    /// (e.g. CSS `direction:rtl; unicode-bidi:bidi-override`, CSS `::before`/`::after` missing-char injection, or JS DOM text).
    private let lock = NSLock()
    private var hostsRequiringBrowserRender: Set<String> = []

    private init() {}

    private func hostNeedsBrowserRender(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        lock.lock()
        defer { lock.unlock() }
        return hostsRequiringBrowserRender.contains(host)
    }

    private func markHostNeedsBrowserRender(_ host: String?) {
        guard let host = host?.lowercased() else { return }
        lock.lock()
        hostsRequiringBrowserRender.insert(host)
        lock.unlock()
    }

    /// Cleans & normalizes chapter links extracted directly from the live built-in WKWebView browser,
    /// combining with HTTP/paginated inspection when available so JS-rendered & paginated TOCs both work!
    func inspectFromLiveBrowser(
        pageURL: URL,
        pageTitle: String,
        authorHint: String,
        summaryHint: String,
        domLinks: [DiscoveredChapterLink],
        fullTOCURL: URL?,
        rule: BookSourceRule
    ) async -> DiscoveredWebBook {
        let (cleanTitle, authorFromTitle) = Self.cleanBookTitleAndAuthor(pageTitle.isEmpty ? (pageURL.host ?? "网页小说") : pageTitle)
        let resolvedAuthor = !authorHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? authorHint.trimmingCharacters(in: .whitespacesAndNewlines)
            : (authorFromTitle ?? "网络作者")

        let filteredLive = Self.normalizeAndCleanTOC(filterTOCLinks(domLinks, baseURL: pageURL))

        // Try inspecting the full TOC link (if current page is an intro/chapter page) or paginated TOC via HTTP
        let targetInspectURL = (filteredLive.count <= 25 && fullTOCURL != nil) ? fullTOCURL! : pageURL
        if let httpBook = try? await inspectBookURL(targetInspectURL, rule: rule) {
            if httpBook.chapters.count >= filteredLive.count && !httpBook.chapters.isEmpty {
                return httpBook
            }
        }

        return DiscoveredWebBook(
            title: cleanTitle.isEmpty ? "网页小说" : cleanTitle,
            author: resolvedAuthor.isEmpty ? "网络作者" : resolvedAuthor,
            summary: summaryHint.isEmpty ? "通过内置搜书浏览器抓取整理" : summaryHint,
            sourceURL: targetInspectURL,
            chapters: filteredLive
        )
    }

    // MARK: - 1. Inspect Any Novel TOC URL (Auto-Follow Full TOC Link, Paginated TOCs up to 60 pages, Clean Order)

    func inspectBookURL(_ url: URL, rule: BookSourceRule) async throws -> DiscoveredWebBook {
        let html = try await fetchHTML(url: url, rule: rule)

        let ogTitle = BookImporterService.firstCapture(in: html, pattern: #"<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']"#)
            ?? BookImporterService.firstCapture(in: html, pattern: #"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:title["']"#)
        let h1Title = BookImporterService.firstCapture(in: html, pattern: #"<h1[^>]*>([\s\S]*?)</h1>"#)
        let pageTitle = BookImporterService.firstCapture(in: html, pattern: #"<title[^>]*>([\s\S]*?)</title>"#)
        let rawTitle = ogTitle ?? h1Title ?? pageTitle ?? (url.host ?? "网页小说")
        let (cleanTitle, extractedAuthorFromTitle) = Self.cleanBookTitleAndAuthor(rawTitle)

        let ogAuthor = BookImporterService.firstCapture(in: html, pattern: #"<meta[^>]+property=["']og:novel:author["'][^>]+content=["']([^"']+)["']"#)
            ?? BookImporterService.firstCapture(in: html, pattern: #"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:novel:author["']"#)
            ?? BookImporterService.firstCapture(in: html, pattern: #"作\s*者[：:\s]*<[^>]*>([^<]{1,20})<"#)
            ?? BookImporterService.firstCapture(in: html, pattern: #"作\s*者[：:\s]*([^\s<|&/，。]{1,20})"#)
        let author = ogAuthor
            .map { BookImporterService.decodeHTMLEntities($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? extractedAuthorFromTitle
            ?? "网络作者"

        let ogDesc = BookImporterService.firstCapture(in: html, pattern: #"<meta[^>]+property=["']og:description["'][^>]+content=["']([^"']+)["']"#)
            ?? BookImporterService.firstCapture(in: html, pattern: #"<meta[^>]+name=["']description["'][^>]+content=["']([^"']+)["']"#)
        let summary = ogDesc.map { BookImporterService.decodeHTMLEntities($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "从网页目录抓取整理"

        var tocBaseURL = url
        var tocFirstHTML = html
        var rawExtracted = extractRawChapterLinks(from: tocFirstHTML, baseURL: tocBaseURL, rule: rule)

        // If user pasted a book intro page that only displays a few preview chapters (<= 25) AND has a "查看全部目录 / 完整目录" link, follow it!
        if rawExtracted.count <= 25,
           let fullTOCURL = findFullTOCLink(in: tocFirstHTML, baseURL: tocBaseURL),
           fullTOCURL.absoluteString != tocBaseURL.absoluteString,
           let fullHTML = try? await fetchHTML(url: fullTOCURL, rule: rule) {
            let fullLinks = extractRawChapterLinks(from: fullHTML, baseURL: fullTOCURL, rule: rule)
            if fullLinks.count >= rawExtracted.count && !fullLinks.isEmpty {
                tocBaseURL = fullTOCURL
                tocFirstHTML = fullHTML
                rawExtracted = fullLinks
            }
        }

        // If raw HTTP still yielded very few chapters (JS-rendered TOC!), fallback to WKWebView TOC extractor
        if rawExtracted.count < 5 && tocFirstHTML.lowercased().contains("<script") {
            let ua = rule.userAgent.isEmpty ? BookSourceRule.defaultGeneric.userAgent : rule.userAgent
            if let rendered = try? await WebPageContentRenderer.shared.renderTOCPage(url: tocBaseURL, userAgent: ua) {
                let filtered = filterTOCLinks(rendered.links, baseURL: tocBaseURL)
                if filtered.count > rawExtracted.count {
                    rawExtracted = filtered
                }
                if rawExtracted.count <= 25,
                   let fullURL = rendered.fullTOCURL,
                   fullURL.absoluteString != tocBaseURL.absoluteString,
                   let renderedFull = try? await WebPageContentRenderer.shared.renderTOCPage(url: fullURL, userAgent: ua) {
                    let fullFiltered = filterTOCLinks(renderedFull.links, baseURL: fullURL)
                    if fullFiltered.count > rawExtracted.count {
                        tocBaseURL = fullURL
                        rawExtracted = fullFiltered
                    }
                }
            }
        }

        // Clean first page preview header before collecting additional pages
        var allChapters = Self.normalizeAndCleanTOC(rawExtracted)
        var seenChapterURLs = Set(allChapters.map { $0.url.absoluteString })

        // Auto-follow paginated TOC ("下一页" links or <select><option> page dropdowns, up to 60 pages)
        var visitedPages: Set<String> = [tocBaseURL.absoluteString]
        let optionPages = findOptionTOCPages(in: tocFirstHTML, baseURL: tocBaseURL)
        if optionPages.count > 1 {
            // Fetch remaining TOC pages concurrently in small batches of 6
            let pendingPages = optionPages.filter { visitedPages.insert($0.absoluteString).inserted }.prefix(60)
            for pageURL in pendingPages {
                guard let pageHTML = try? await fetchHTML(url: pageURL, rule: rule) else { continue }
                let pageRaw = Self.normalizeAndCleanTOC(extractRawChapterLinks(from: pageHTML, baseURL: pageURL, rule: rule))
                for ch in pageRaw where seenChapterURLs.insert(ch.url.absoluteString).inserted {
                    allChapters.append(ch)
                }
            }
        } else {
            var currentHTML = tocFirstHTML
            var currentPageURL = tocBaseURL
            for _ in 0..<60 {
                guard let nextPage = findNextTOCPageURL(in: currentHTML, baseURL: currentPageURL),
                      visitedPages.insert(nextPage.absoluteString).inserted else {
                    break
                }
                guard let nextHTML = try? await fetchHTML(url: nextPage, rule: rule) else { break }
                let moreRaw = Self.normalizeAndCleanTOC(extractRawChapterLinks(from: nextHTML, baseURL: nextPage, rule: rule))
                var addedCount = 0
                for ch in moreRaw {
                    if seenChapterURLs.insert(ch.url.absoluteString).inserted {
                        allChapters.append(ch)
                        addedCount += 1
                    }
                }
                if addedCount == 0 { break }
                currentHTML = nextHTML
                currentPageURL = nextPage
            }
        }

        // Final normalization pass across the combined TOC (fixes reverse-ordered TOCs & stray latest-preview entries!)
        allChapters = Self.normalizeAndCleanTOC(allChapters)

        return DiscoveredWebBook(
            title: cleanTitle.isEmpty ? "网页小说" : cleanTitle,
            author: author.isEmpty ? "网络作者" : author,
            summary: summary,
            sourceURL: url,
            chapters: allChapters
        )
    }

    // MARK: - 2. High-Concurrency Smart Resumable Chapter Download (HTTP 10-16x + Automatic WKWebView Pool)

    func assembleBook(
        bookId: String,
        title: String,
        author: String,
        summary: String,
        sourceURL: URL,
        category: String,
        orderedResults: [(ChapterMeta, ChapterContent)]
    ) -> ParsedBookResult {
        var metas: [ChapterMeta] = []
        var contents: [ChapterContent] = []
        for (newIdx, pair) in orderedResults.enumerated() {
            var meta = pair.0
            meta.index = newIdx
            metas.append(meta)
            contents.append(pair.1)
        }
        let (coverHex, accentHex) = LibraryStore.coverPalette(for: title)
        let book = Book(
            id: bookId,
            title: title,
            author: author,
            category: category,
            summary: summary,
            coverColorHex: coverHex,
            coverAccentHex: accentHex,
            sourceURL: sourceURL.absoluteString,
            sourceName: sourceURL.host ?? "网页抓取",
            addedAt: Date(),
            lastReadAt: nil,
            isPinned: false,
            chapters: metas,
            currentChapterIndex: 0,
            currentCharOffset: 0,
            bookmarks: []
        )
        return ParsedBookResult(book: book, chapters: contents)
    }

    /// Resumable, per-chapter checkpointing, fault-tolerant web novel downloader:
    /// - Starts with `existingChapters` already loaded from disk (skips them completely!)
    /// - Calls `onChapterSaved` IMMEDIATELY as each chapter finishes so progress survives app kill / backgrounding!
    /// - Retries transient failures up to 2x per chapter and never discards completed chapters if a few fail or get paused!
    func downloadWebBookResumable(
        bookId: String,
        discovered: DiscoveredWebBook,
        selectedChapters: [DiscoveredChapterLink],
        existingChapters: [Int: (ChapterMeta, ChapterContent)],
        rule: BookSourceRule,
        category: String,
        concurrency: Int = 10,
        forceBrowserRender: Bool = false,
        onChapterSaved: @escaping @Sendable (Int, ChapterMeta, ChapterContent) -> Void,
        onProgress: @escaping @Sendable (Int, Int, Int, String) -> Void
    ) async -> ResumableCrawlOutcome {
        let total = selectedChapters.count
        var results = Array<(ChapterMeta, ChapterContent)?>(repeating: nil, count: total)
        var completedCount = 0

        for (idx, pair) in existingChapters where idx >= 0 && idx < total {
            results[idx] = pair
            completedCount += 1
        }

        if forceBrowserRender {
            markHostNeedsBrowserRender(discovered.sourceURL.host)
        }

        let pendingIndices = (0..<total).filter { results[$0] == nil }
        var failedIndices: [Int] = []
        var wasCancelled = false

        if !pendingIndices.isEmpty {
            // Helper with automatic 2-retry backoff & cancellation check
            func fetchWithRetry(_ idx: Int) async -> (Int, (ChapterMeta, ChapterContent)?, Bool) {
                let link = selectedChapters[idx]
                let nextURL = selectedChapters[safe: idx + 1]?.url
                for attempt in 0..<3 {
                    if Task.isCancelled { return (idx, nil, true) }
                    do {
                        let pair = try await self.fetchSingleChapterWithAllSubPages(
                            index: idx,
                            link: link,
                            nextChapterURL: nextURL,
                            rule: rule,
                            forceBrowserRender: forceBrowserRender
                        )
                        return (idx, pair, false)
                    } catch is CancellationError {
                        return (idx, nil, true)
                    } catch {
                        if Task.isCancelled { return (idx, nil, true) }
                        if attempt < 2 {
                            let delayNs: UInt64 = attempt == 0 ? 500_000_000 : 1_300_000_000
                            try? await Task.sleep(nanoseconds: delayNs)
                        }
                    }
                }
                return (idx, nil, Task.isCancelled)
            }

            // Probe the first pending chapter sequentially so CSS RTL / ::before / JS obfuscation
            // marks the host before fanning out concurrent workers!
            let firstIdx = pendingIndices[0]
            let firstOutcome = await fetchWithRetry(firstIdx)
            if firstOutcome.2 {
                wasCancelled = true
            } else if let pair = firstOutcome.1 {
                results[firstIdx] = pair
                completedCount += 1
                onChapterSaved(firstIdx, pair.0, pair.1)
                onProgress(completedCount, failedIndices.count, total, pair.0.title)
            } else {
                failedIndices.append(firstIdx)
                onProgress(completedCount, failedIndices.count, total, "跳过失败：\(selectedChapters[firstIdx].title)")
            }

            let restPending = Array(pendingIndices.dropFirst())
            if !wasCancelled && !restPending.isEmpty {
                let effectiveConcurrency = hostNeedsBrowserRender(discovered.sourceURL.host)
                    ? min(6, max(1, concurrency))
                    : max(1, min(16, concurrency))

                await withTaskGroup(of: (Int, (ChapterMeta, ChapterContent)?, Bool).self) { group in
                    var cursor = 0

                    func scheduleNext() {
                        guard !Task.isCancelled, cursor < restPending.count else { return }
                        let idx = restPending[cursor]
                        cursor += 1
                        group.addTask {
                            await fetchWithRetry(idx)
                        }
                    }

                    for _ in 0..<min(effectiveConcurrency, restPending.count) {
                        scheduleNext()
                    }

                    for await (idx, pair, cancelled) in group {
                        if cancelled || Task.isCancelled {
                            wasCancelled = true
                            group.cancelAll()
                            continue
                        }
                        if let pair {
                            results[idx] = pair
                            completedCount += 1
                            onChapterSaved(idx, pair.0, pair.1)
                            onProgress(completedCount, failedIndices.count, total, pair.0.title)
                        } else {
                            failedIndices.append(idx)
                            onProgress(completedCount, failedIndices.count, total, "重试失败：\(selectedChapters[idx].title)")
                        }
                        scheduleNext()
                    }
                }
            }
        }

        if Task.isCancelled {
            wasCancelled = true
        }

        let ordered = results.compactMap { $0 }
        let assembled = assembleBook(
            bookId: bookId,
            title: discovered.title,
            author: discovered.author,
            summary: discovered.summary,
            sourceURL: discovered.sourceURL,
            category: category,
            orderedResults: ordered
        )
        return ResumableCrawlOutcome(
            book: assembled.book,
            chapters: assembled.chapters,
            completedCount: completedCount,
            failedIndices: failedIndices.sorted(),
            wasCancelled: wasCancelled
        )
    }

    func downloadWebBook(
        discovered: DiscoveredWebBook,
        selectedChapters: [DiscoveredChapterLink],
        rule: BookSourceRule,
        category: String,
        concurrency: Int = 10,
        existingBookId: String? = nil,
        forceBrowserRender: Bool = false,
        onProgress: @escaping @Sendable (Int, Int, String) -> Void
    ) async throws -> ParsedBookResult {
        guard !selectedChapters.isEmpty else { throw BookImportError.emptyContent }
        let bid = existingBookId ?? "web_\(UUID().uuidString.prefix(10))"
        let outcome = await downloadWebBookResumable(
            bookId: bid,
            discovered: discovered,
            selectedChapters: selectedChapters,
            existingChapters: [:],
            rule: rule,
            category: category,
            concurrency: concurrency,
            forceBrowserRender: forceBrowserRender,
            onChapterSaved: { _, _, _ in },
            onProgress: { done, _, total, label in
                onProgress(done, total, label)
            }
        )
        if outcome.wasCancelled {
            throw CancellationError()
        }
        guard !outcome.chapters.isEmpty else { throw BookImportError.emptyContent }
        return ParsedBookResult(book: outcome.book, chapters: outcome.chapters)
    }

    /// Re-fetches a single chapter (with full CSS/JS browser rendering & `下一页` stitching) to repair formatting in-place!
    func refetchSingleChapter(
        meta: ChapterMeta,
        nextChapterURL: URL?,
        rule: BookSourceRule = .defaultGeneric
    ) async throws -> (ChapterMeta, ChapterContent) {
        guard let urlStr = meta.sourceURL, let url = URL(string: urlStr) else {
            throw BookImportError.networkError("该章节没有原始网页链接")
        }
        let link = DiscoveredChapterLink(title: meta.title, url: url)
        let (newMeta, newContent) = try await fetchSingleChapterWithAllSubPages(
            index: meta.index,
            link: link,
            nextChapterURL: nextChapterURL,
            rule: rule,
            forceBrowserRender: true,
            preserveChapterId: meta.id
        )
        return (newMeta, newContent)
    }

    private func fetchSingleChapterWithAllSubPages(
        index: Int,
        link: DiscoveredChapterLink,
        nextChapterURL: URL?,
        rule: BookSourceRule,
        forceBrowserRender: Bool,
        preserveChapterId: String? = nil
    ) async throws -> (ChapterMeta, ChapterContent) {
        let chId = preserveChapterId ?? String(format: "ch_%04d", index + 1)
        let ua = rule.userAgent.isEmpty ? BookSourceRule.defaultGeneric.userAgent : rule.userAgent
        let noise = rule.noiseLineKeywords.isEmpty ? BookSourceRule.defaultGeneric.noiseLineKeywords : rule.noiseLineKeywords

        do {
            var allParagraphs: [String] = []
            var visitedSubPages: Set<String> = []
            var currentURL: URL? = link.url
            var useBrowser = forceBrowserRender || hostNeedsBrowserRender(link.url.host)

            for subPageIdx in 0..<10 {
                try Task.checkCancellation()
                guard let pageURL = currentURL, visitedSubPages.insert(pageURL.absoluteString).inserted else { break }

                var pageParas: [String] = []
                var nextSubURL: URL?

                if !useBrowser {
                    let html = try await fetchHTML(url: pageURL, rule: rule)
                    let analysis = extractChapterBodyFast(from: html, rule: rule)
                    let nextCandidate = findIntraChapterNextPageURL(in: html, baseURL: pageURL, nextChapterURL: nextChapterURL)

                    if analysis.needsBrowserRender {
                        markHostNeedsBrowserRender(pageURL.host)
                        useBrowser = true
                        let rendered = try await WebPageContentRenderer.shared.renderChapterPage(
                            url: pageURL,
                            userAgent: ua,
                            nextChapterURL: nextChapterURL
                        )
                        pageParas = Self.postProcessParagraphs(
                            rendered.paragraphs,
                            chapterTitle: link.title,
                            noiseKeywords: noise,
                            alreadyResolvedRTL: rendered.detectedRTL,
                            isFirstSubPage: subPageIdx == 0
                        )
                        nextSubURL = rendered.nextSubPageURL ?? nextCandidate
                    } else {
                        pageParas = Self.postProcessParagraphs(
                            analysis.paragraphs,
                            chapterTitle: link.title,
                            noiseKeywords: noise,
                            alreadyResolvedRTL: analysis.resolvedRTL,
                            isFirstSubPage: subPageIdx == 0
                        )
                        nextSubURL = nextCandidate
                    }
                } else {
                    let rendered = try await WebPageContentRenderer.shared.renderChapterPage(
                        url: pageURL,
                        userAgent: ua,
                        nextChapterURL: nextChapterURL
                    )
                    pageParas = Self.postProcessParagraphs(
                        rendered.paragraphs,
                        chapterTitle: link.title,
                        noiseKeywords: noise,
                        alreadyResolvedRTL: rendered.detectedRTL,
                        isFirstSubPage: subPageIdx == 0
                    )
                    nextSubURL = rendered.nextSubPageURL
                }

                // Stitch sub-page paragraphs cleanly into chapter (merge only if split mid-word without punctuation!)
                allParagraphs = Self.stitchSubPageParagraphs(existing: allParagraphs, incoming: pageParas)

                if let next = nextSubURL,
                   next.absoluteString != nextChapterURL?.absoluteString,
                   !visitedSubPages.contains(next.absoluteString) {
                    currentURL = next
                } else {
                    currentURL = nil
                }
            }

            let finalParas = allParagraphs.isEmpty ? ["（本章正文未能自动提取，请检查书源规则或原始网页）"] : allParagraphs
            let charCount = finalParas.reduce(0) { $0 + $1.count }
            let content = ChapterContent(
                id: chId,
                title: link.title,
                paragraphs: finalParas,
                sourceURL: link.url.absoluteString
            )
            let meta = ChapterMeta(
                id: chId,
                index: index,
                title: link.title,
                sourceURL: link.url.absoluteString,
                characterCount: charCount,
                isDownloaded: !allParagraphs.isEmpty
            )
            return (meta, content)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let content = ChapterContent(
                id: chId,
                title: link.title,
                paragraphs: ["（本章抓取失败：\(error.localizedDescription)）"],
                sourceURL: link.url.absoluteString
            )
            let meta = ChapterMeta(
                id: chId,
                index: index,
                title: link.title,
                sourceURL: link.url.absoluteString,
                characterCount: 0,
                isDownloaded: false
            )
            return (meta, content)
        }
    }

    // MARK: - 3. Live Wikisource Public Domain Classic Batch Downloader

    func downloadPublicDomainClassic(
        _ classic: PublicDomainClassic,
        startChapter: Int = 1,
        endChapter: Int? = nil,
        onProgress: @escaping @Sendable (Int, Int, String) -> Void
    ) async throws -> ParsedBookResult {
        let start = max(1, startChapter)
        let end = min(classic.totalChapters, endChapter ?? classic.totalChapters)
        let total = max(1, end - start + 1)

        var allContents: [ChapterContent] = []
        var allMetas: [ChapterMeta] = []

        let batchSize = 20
        var fetchedCount = 0

        for batchStart in stride(from: start, through: end, by: batchSize) {
            try Task.checkCancellation()
            let batchEnd = min(end, batchStart + batchSize - 1)
            let pageTitles = (batchStart...batchEnd).map { num -> String in
                let formatted = String(format: "%0\(classic.chapterPadWidth)d", num)
                return "\(classic.wikiPrefix)\(formatted)\(classic.suffix)"
            }
            onProgress(fetchedCount, total, "正在下载第 \(batchStart)-\(batchEnd) 回…")

            var comps = URLComponents(string: "https://zh.wikisource.org/w/api.php")!
            comps.queryItems = [
                URLQueryItem(name: "action", value: "query"),
                URLQueryItem(name: "titles", value: pageTitles.joined(separator: "|")),
                URLQueryItem(name: "prop", value: "revisions"),
                URLQueryItem(name: "rvprop", value: "content"),
                URLQueryItem(name: "rvslots", value: "main"),
                URLQueryItem(name: "format", value: "json")
            ]

            var req = URLRequest(url: comps.url!, timeoutInterval: 30)
            req.setValue("DuoReaderApp/1.0 (iOS personal ebook reader)", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await fastSession.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw BookImportError.networkError("维基文库返回 HTTP \(http.statusCode)")
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let query = json?["query"] as? [String: Any]
            let pages = query?["pages"] as? [String: Any] ?? [:]

            var textByTitle: [String: String] = [:]
            for (_, val) in pages {
                guard let pageDict = val as? [String: Any],
                      let title = pageDict["title"] as? String,
                      let revs = pageDict["revisions"] as? [[String: Any]],
                      let slots = revs.first?["slots"] as? [String: Any],
                      let main = slots["main"] as? [String: Any],
                      let rawWiki = main["*"] as? String else { continue }
                textByTitle[title] = rawWiki
            }

            for (offset, wikiTitle) in pageTitles.enumerated() {
                let chapterNum = batchStart + offset
                guard let rawWiki = textByTitle[wikiTitle] else { continue }
                let cleaned = cleanWikitext(rawWiki)
                let simplified = cleaned.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? cleaned
                let paras = LibraryStore.splitParagraphs(simplified)
                if paras.isEmpty { continue }

                let extractedTitle = extractWikitextHeaderTitle(rawWiki) ?? "第 \(chapterNum) 回"
                let simplifiedTitle = extractedTitle.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? extractedTitle

                let chIndex = allContents.count
                let chId = String(format: "ch_%04d", chapterNum)
                let charCount = paras.reduce(0) { $0 + $1.count }

                allContents.append(ChapterContent(
                    id: chId,
                    title: simplifiedTitle,
                    paragraphs: paras,
                    sourceURL: "https://zh.wikisource.org/wiki/\(wikiTitle)"
                ))
                allMetas.append(ChapterMeta(
                    id: chId,
                    index: chIndex,
                    title: simplifiedTitle,
                    sourceURL: "https://zh.wikisource.org/wiki/\(wikiTitle)",
                    characterCount: charCount,
                    isDownloaded: true
                ))
            }

            fetchedCount = batchEnd - start + 1
            onProgress(fetchedCount, total, "已整理 \(allContents.count) 回")
            if batchEnd < end {
                try? await Task.sleep(nanoseconds: 220_000_000)
            }
        }

        guard !allContents.isEmpty else { throw BookImportError.emptyContent }

        let cleanName = classic.title.components(separatedBy: "（").first ?? classic.title
        let book = Book(
            id: classic.id,
            title: cleanName,
            author: classic.author,
            category: classic.category,
            summary: classic.summary,
            coverColorHex: classic.coverColorHex,
            coverAccentHex: classic.coverAccentHex,
            sourceURL: "https://zh.wikisource.org",
            sourceName: "维基文库公版",
            addedAt: Date(),
            lastReadAt: nil,
            isPinned: false,
            chapters: allMetas,
            currentChapterIndex: 0,
            currentCharOffset: 0,
            bookmarks: []
        )
        return ParsedBookResult(book: book, chapters: allContents)
    }

    // MARK: - Internal HTML & CSS Smart Extraction Helpers

    private struct FastBodyExtraction {
        var paragraphs: [String]
        var resolvedRTL: Bool
        var needsBrowserRender: Bool
    }

    private func fetchHTML(url: URL, rule: BookSourceRule) async throws -> String {
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.setValue(rule.userAgent.isEmpty ? BookSourceRule.defaultGeneric.userAgent : rule.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await fastSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw BookImportError.networkError("网页返回 HTTP \(http.statusCode)")
        }

        var encodingHint = rule.encodingName
        if encodingHint == "auto" {
            if let http = response as? HTTPURLResponse,
               let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() {
                if ct.contains("gbk") || ct.contains("gb2312") || ct.contains("gb18030") {
                    encodingHint = "gb18030"
                }
            }
            if encodingHint == "auto", let asciiHead = String(data: data.prefix(2048), encoding: .ascii)?.lowercased() {
                if asciiHead.contains("charset=gb") || asciiHead.contains("charset=\"gb") {
                    encodingHint = "gb18030"
                }
            }
        }

        guard let html = BookImporterService.decodeTextData(data, preferredEncoding: encodingHint) else {
            throw BookImportError.unsupportedEncoding
        }
        return html
    }

    // MARK: - Title & TOC Smart Cleaning

    static func cleanBookTitleAndAuthor(_ rawTitle: String) -> (String, String?) {
        let stripped = BookImporterService.decodeHTMLEntities(BookImporterService.stripTags(rawTitle))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var extractedAuthor: String?
        if let authorMatch = BookImporterService.firstCapture(in: stripped, pattern: #"作\s*者[：:\s]+([^\s_|｜\-《》()（）]{1,20})"#) {
            extractedAuthor = authorMatch.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var title = stripped
        // If wrapped in 《...》, prefer the exact name inside 《》
        if let bookNameInside = BookImporterService.firstCapture(in: title, pattern: #"《([^》]{1,40})》"#), !bookNameInside.isEmpty {
            title = bookNameInside
        } else {
            title = title
                .replacingOccurrences(of: #"作\s*者[：:\s].*$"#, with: "", options: .regularExpression)
                .components(separatedBy: CharacterSet(charactersIn: "_-|｜"))
                .first ?? title
        }

        for suffix in ["最新章节", "最新章節", "全文阅读", "免费阅读", "无弹窗", "在线阅读", "TXT下载", "小说", "目录"] {
            if title.hasSuffix(suffix) && title.count > suffix.count + 1 {
                title = String(title.dropLast(suffix.count))
            }
        }
        title = title.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "《》【】()（）")))
        return (title, extractedAuthor)
    }

    private func findFullTOCLink(in html: String, baseURL: URL) -> URL? {
        let pattern = #"<a\b[^>]*href\s*=\s*["']([^"'#]+)["'][^>]*>([\s\S]*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        let targets = ["查看全部目录", "全部目录", "完整目录", "章节目录", "全部章节", "查看目录", "点击查看全部章节", "全部章節", "完整目錄", "章節目錄"]

        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let href = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = BookImporterService.decodeHTMLEntities(BookImporterService.stripTags(ns.substring(with: m.range(at: 2))))
                .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
            if targets.contains(where: { label == $0 || label.contains($0) }),
               !href.lowercased().hasPrefix("javascript:"),
               let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL,
               resolved.host == baseURL.host {
                return resolved
            }
        }
        return nil
    }

    private func findNextTOCPageURL(in html: String, baseURL: URL) -> URL? {
        let pattern = #"<a\b[^>]*href\s*=\s*["']([^"'#]+)["'][^>]*>\s*(?:下一页|下页|下一頁|Next)\s*</a>"#
        guard let href = BookImporterService.firstCapture(in: html, pattern: pattern) else { return nil }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.lowercased().hasPrefix("javascript:") else { return nil }
        guard let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL else { return nil }
        return resolved.host == baseURL.host ? resolved : nil
    }

    private func findOptionTOCPages(in html: String, baseURL: URL) -> [URL] {
        let pattern = #"<option\b[^>]*value\s*=\s*["']([^"'#]+)["'][^>]*>([\s\S]*?)</option>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var urls: [URL] = []
        var seen = Set<String>()
        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let val = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let text = BookImporterService.stripTags(ns.substring(with: m.range(at: 2))).trimmingCharacters(in: .whitespacesAndNewlines)
            if (text.contains("页") || text.contains("頁") || text.contains("章") || text.contains("-")),
               let resolved = URL(string: val, relativeTo: baseURL)?.absoluteURL,
               resolved.host == baseURL.host,
               seen.insert(resolved.absoluteString).inserted {
                urls.append(resolved)
            }
        }
        return urls
    }

    private func extractRawChapterLinks(from html: String, baseURL: URL, rule: BookSourceRule) -> [DiscoveredChapterLink] {
        let pattern = rule.chapterLinkRegex.isEmpty
            ? #"<a\b[^>]*href\s*=\s*["']([^"'#]+)["'][^>]*>([\s\S]*?)</a>"#
            : rule.chapterLinkRegex

        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))

        var rawItems: [DiscoveredChapterLink] = []
        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let hrefRaw = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let textRaw = ns.substring(with: m.range(at: 2))
            if hrefRaw.isEmpty || hrefRaw.lowercased().hasPrefix("javascript:") || hrefRaw.lowercased().hasPrefix("mailto:") {
                continue
            }
            // Insert space when replacing closing inline tags so <span>50</span><span>7天前</span> never glues into "507天前"
            let spacedText = textRaw.replacingOccurrences(of: #"</(?:span|em|i|small|div|p|b|strong)>"#, with: " ", options: .regularExpression)
            let title = BookImporterService.decodeHTMLEntities(BookImporterService.stripTags(spacedText))
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let resolved = URL(string: hrefRaw, relativeTo: baseURL)?.absoluteURL else { continue }
            guard resolved.scheme == "http" || resolved.scheme == "https" else { continue }
            rawItems.append(DiscoveredChapterLink(title: title, url: resolved))
        }
        return filterTOCLinks(rawItems, baseURL: baseURL)
    }

    private func filterTOCLinks(_ rawItems: [DiscoveredChapterLink], baseURL: URL) -> [DiscoveredChapterLink] {
        let chapterTitlePattern = try? NSRegularExpression(
            pattern: #"(第[零一二三四五六七八九十百千万两0-9]+[章回节卷集部篇话話]|Chapter\s*\d+|楔子|序章|番外|尾声|^[0-9]{1,4}[\.、\s])"#,
            options: [.caseInsensitive]
        )

        var strictMatches: [DiscoveredChapterLink] = []
        var samePathMatches: [DiscoveredChapterLink] = []
        let baseDirPath = baseURL.path.hasSuffix("/") ? baseURL.path : (baseURL.path as NSString).deletingLastPathComponent
        let navStopWords: Set<String> = [
            "首页", "书架", "登录", "注册", "排行", "分类", "全本", "搜索", "上一页", "下一页",
            "返回", "目录", "尾页", "开始阅读", "继续阅读", "加入书架", "投推荐票", "查看目录",
            "全部目录", "完整目录", "章节目录", "书页", "书页/目录", "上一章", "下一章"
        ]

        for item in rawItems {
            let cleanTitle = Self.cleanChapterTitleNoise(item.title)
            guard cleanTitle.count >= 2 && cleanTitle.count <= 80 else { continue }
            let lower = cleanTitle.lowercased().replacingOccurrences(of: " ", with: "")
            if navStopWords.contains(lower) { continue }

            let cleanedItem = DiscoveredChapterLink(title: cleanTitle, url: item.url)
            let nsTitle = cleanTitle as NSString
            if let chapterTitlePattern,
               chapterTitlePattern.firstMatch(in: cleanTitle, range: NSRange(location: 0, length: nsTitle.length)) != nil {
                strictMatches.append(cleanedItem)
            } else if item.url.host == baseURL.host && (baseDirPath.count > 1 && item.url.path.hasPrefix(baseDirPath)) {
                samePathMatches.append(cleanedItem)
            }
        }

        if strictMatches.count >= 3 {
            return strictMatches
        } else if !samePathMatches.isEmpty {
            return strictMatches + samePathMatches
        } else {
            return strictMatches
        }
    }

    static func cleanChapterTitleNoise(_ title: String) -> String {
        var s = title
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip trailing relative update timestamps like "7天前", "3小时前", "2026-11-30"
        s = s.replacingOccurrences(of: #"\s*\d+\s*(?:天前|小时前|小時前|分钟前|分鐘前|秒前|个月前|年前)$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*\d{4}[-/\.]\d{1,2}[-/\.]\d{1,2}(?:\s+\d{1,2}:\d{2})?$"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cleans "最新章节" preview items, strips leading "最新12章" preview blocks above Chapter 1,
    /// detects & reverses descending TOCs (第757章..第1章 -> 第1章..第757章), and deduplicates cleanly!
    static func normalizeAndCleanTOC(_ chapters: [DiscoveredChapterLink]) -> [DiscoveredChapterLink] {
        guard !chapters.isEmpty else { return [] }

        // 1. Remove explicit "最新章节..." preview labels if other chapters exist
        let withoutLatestLabel = chapters.filter { ch in
            let t = ch.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.hasPrefix("最新章节") && !t.hasPrefix("最新章節") && !t.hasPrefix("最近更新")
        }
        var working = withoutLatestLabel.count >= 2 ? withoutLatestLabel : chapters

        // 2. Strip leading "最新12章" preview block placed before 第1章/第一章/序章/楔子
        let firstChapterRegex = try? NSRegularExpression(
            pattern: #"^(?:第\s*[0]*1\s*[章回节話话]|第一[章回节]|楔子|序章|引子)"#,
            options: [.caseInsensitive]
        )
        let searchLimit = min(30, working.count)
        if working.count >= 2, let regex = firstChapterRegex {
            var cutIdx: Int?
            for i in 1..<searchLimit {
                let t = working[i].title.trimmingCharacters(in: .whitespacesAndNewlines)
                if regex.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil {
                    // Confirm earlier entries had larger chapter numbers (or are previews)
                    let prevNum = parseChapterNumber(working[0].title)
                    if prevNum == nil || prevNum! > 5 {
                        cutIdx = i
                        break
                    }
                }
            }
            if let cutIdx {
                working = Array(working[cutIdx...])
            } else {
                // Also detect sharp drop in chapter numbers within first 25 entries (e.g. 757, 756, ... -> 2, 3)
                for i in 1..<searchLimit {
                    if let prev = parseChapterNumber(working[i - 1].title),
                       let curr = parseChapterNumber(working[i].title),
                       prev >= 20 && curr <= 5 {
                        working = Array(working[i...])
                        break
                    }
                }
            }
        }

        // 3. Deduplicate by URL AFTER stripping the leading preview block so late chapters aren't accidentally lost!
        var seen = Set<String>()
        var deduped: [DiscoveredChapterLink] = []
        for ch in working {
            if seen.insert(ch.url.absoluteString).inserted {
                deduped.append(ch)
            }
        }

        // 4. Auto-reverse if the entire TOC is sorted in descending order (e.g. 第757章 ... 第1章)
        if deduped.count >= 4 {
            let nums = deduped.compactMap { parseChapterNumber($0.title) }
            if nums.count >= 4 {
                var inc = 0
                var dec = 0
                for i in 1..<nums.count {
                    if nums[i] > nums[i - 1] { inc += 1 }
                    else if nums[i] < nums[i - 1] { dec += 1 }
                }
                if dec > inc * 2 && (nums.first ?? 0) > (nums.last ?? 0) {
                    deduped.reverse()
                }
            }
        }

        return deduped
    }

    static func parseChapterNumber(_ title: String) -> Int? {
        // Arabic: 第757章 / Chapter 12 / 123. 标题
        if let arabic = BookImporterService.firstCapture(in: title, pattern: #"(?:第\s*0*([0-9]{1,6})\s*[章回节話话]|Chapter\s*0*([0-9]{1,6})|^0*([0-9]{1,5})[\.、\s])"#) {
            if let val = Int(arabic) { return val }
        }
        // Fallback any digits after 第
        if let regex = try? NSRegularExpression(pattern: #"第\s*([0-9]{1,6})\s*[章回节話话]"#),
           let m = regex.firstMatch(in: title, range: NSRange(location: 0, length: (title as NSString).length)),
           m.numberOfRanges >= 2 {
            let s = (title as NSString).substring(with: m.range(at: 1))
            if let val = Int(s) { return val }
        }
        // Chinese numerals: 第一百二十三章
        if let zhNum = BookImporterService.firstCapture(in: title, pattern: #"第([零〇一二三四五六七八九十百千万两]+)[章回节話话]"#) {
            return chineseNumeralToInt(zhNum)
        }
        return nil
    }

    private static func chineseNumeralToInt(_ str: String) -> Int? {
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000, "万": 10000]
        var total = 0
        var section = 0
        var current = 0
        var sawAny = false
        for ch in str {
            if let d = digits[ch] {
                current = d
                sawAny = true
            } else if let u = units[ch] {
                sawAny = true
                if u == 10000 {
                    section = (section + current) * u
                    total += section
                    section = 0
                    current = 0
                } else {
                    let mult = (current == 0 && u == 10 && section == 0) ? 1 : current
                    section += mult * u
                    current = 0
                }
            }
        }
        total += section + current
        return sawAny ? total : nil
    }

    // MARK: - Intra-Chapter Multi-Page ("下一页") Detection & Stitching

    func findIntraChapterNextPageURL(in html: String, baseURL: URL, nextChapterURL: URL?) -> URL? {
        let pattern = #"<a\b[^>]*href\s*=\s*["']([^"'#]+)["'][^>]*>([\s\S]*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))

        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let href = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if href.isEmpty || href.lowercased().hasPrefix("javascript:") { continue }

            let label = BookImporterService.decodeHTMLEntities(BookImporterService.stripTags(ns.substring(with: m.range(at: 2))))
                .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)

            // Strictly match intra-chapter pagination ("下一页" / "下页" / "下一頁" / "下一页(1/3)"), NEVER "下一章"!
            let isNextPageLabel = (label == "下一页" || label == "下页" || label == "下一頁" || label.lowercased() == "nextpage")
                || ((label.contains("下一页") || label.contains("下一頁")) && !label.contains("章") && label.count <= 12)
            guard isNextPageLabel else { continue }

            guard let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                  resolved.host == baseURL.host,
                  resolved.absoluteString != baseURL.absoluteString,
                  resolved.absoluteString != nextChapterURL?.absoluteString else { continue }
            return resolved
        }
        return nil
    }

    static func stitchSubPageParagraphs(existing: [String], incoming: [String]) -> [String] {
        guard !incoming.isEmpty else { return existing }
        guard !existing.isEmpty else { return incoming }

        var result = existing
        var toAppend = incoming

        // If sub-page 1 ended literally mid-word with NO punctuation at all, glue directly onto sub-page 2's first line!
        if let lastLine = result.last, let firstNext = toAppend.first,
           let lastChar = lastLine.last, let firstChar = firstNext.first {
            let punctuationSet = CharacterSet(charactersIn: "。！？，、：；…—”’』」）》.!?,:;\"')~")
            let lastScalar = lastChar.unicodeScalars.first!
            let firstScalar = firstChar.unicodeScalars.first!
            if !punctuationSet.contains(lastScalar) && !CharacterSet(charactersIn: "“‘『「（《").contains(firstScalar) {
                result[result.count - 1] = lastLine + firstNext
                toAppend.removeFirst()
            }
        }

        result.append(contentsOf: toAppend)
        return result
    }

    // MARK: - Fast HTML + Inline CSS Parser & Obfuscation Detector

    private func extractChapterBodyFast(from html: String, rule: BookSourceRule) -> FastBodyExtraction {
        // 1. Parse inline <style> rules for ::before/::after content, display:none, and direction:rtl / bidi-override
        let cssInfo = Self.parseInlineStyleRules(in: html)

        // 2. Locate main body container
        var candidates: [String] = []
        if !rule.contentContainerRegex.isEmpty,
           let matched = BookImporterService.firstCapture(in: html, pattern: rule.contentContainerRegex) {
            candidates.append(matched)
        }
        let commonSelectors = [
            #"<div[^>]+id=["'](?:content|chaptercontent|chapterContent|BookText|txt|nr1|nr_content|novelcontent|txtcontent|readcontent|htmlContent)["'][^>]*>([\s\S]*?)</div>"#,
            #"<div[^>]+class=["'][^"']*(?:read-content|chapter-content|content_read|showtxt|txtnav|novel-content|article-content|txt-content|chapter_content)[^"']*["'][^>]*>([\s\S]*?)</div>"#,
            #"<article\b[^>]*>([\s\S]*?)</article>"#
        ]
        for pattern in commonSelectors {
            if let captured = BookImporterService.firstCapture(in: html, pattern: pattern), captured.count > 100 {
                candidates.append(captured)
            }
        }
        let bestHTML = candidates.max(by: { $0.count < $1.count }) ?? html

        // 3. Detect obfuscation signals requiring real WKWebView CSS/JS rendering!
        let lowerBest = bestHTML.lowercased()
        let lowerFull = html.lowercased()

        let hasCSSDirectionRTL = cssInfo.hasRTLOverride
            || lowerFull.contains("bidi-override")
            || lowerFull.contains("direction:rtl")
            || lowerFull.contains("direction: rtl")
            || lowerFull.contains("row-reverse")
            || lowerFull.contains("column-reverse")
            || lowerBest.contains("<bdo")

        // Count empty inline placeholder tags like <i class="xxx"></i> or <span class="c12"></span>
        // — the exact signature of CSS ::before/::after or JS-injected missing Chinese characters!
        let emptyInlinePlaceholders = BookImporterService.allMatches(
            in: bestHTML,
            pattern: #"<(?:i|em|b|span)\b[^>]*>\s*</(?:i|em|b|span)>"#
        ).count

        let hasExternalStylesheet = lowerFull.contains("rel=\"stylesheet\"") || lowerFull.contains("rel='stylesheet'")
        let hasInlinePseudoContent = !cssInfo.beforeByClass.isEmpty || !cssInfo.afterByClass.isEmpty

        // Apply inline CSS hidden-class stripping & inline ::before/::after injection in Tier 1
        var processedHTML = Self.applyInlineCSSFixes(to: bestHTML, cssInfo: cssInfo)
        // Strip inline display:none / font-size:0 elements
        processedHTML = processedHTML.replacingOccurrences(
            of: #"(?is)<(?:span|i|em|b|p|div)\b[^>]*style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden|font-size\s*:\s*0(?:\D|$))[^"']*["'][^>]*>[\s\S]*?</(?:span|i|em|b|p|div)>"#,
            with: "",
            options: .regularExpression
        )

        let rawParas = BookImporterService.extractParagraphsFromHTML(processedHTML)
        let charCount = rawParas.reduce(0) { $0 + $1.count }
        let looksReversed = Self.detectReversedChineseParagraphs(rawParas)

        // Trigger WKWebView browser rendering automatically if ANY CSS/JS obfuscation is present!
        let needsBrowser = hasCSSDirectionRTL
            || looksReversed
            || emptyInlinePlaceholders >= 2
            || hasInlinePseudoContent
            || (charCount < 140 && lowerFull.contains("<script"))

        return FastBodyExtraction(
            paragraphs: rawParas,
            resolvedRTL: false,
            needsBrowserRender: needsBrowser
        )
    }

    private struct InlineCSSInfo {
        var hiddenClasses: Set<String> = []
        var beforeByClass: [String: String] = [:]
        var afterByClass: [String: String] = [:]
        var hasRTLOverride: Bool = false
    }

    private static func parseInlineStyleRules(in html: String) -> InlineCSSInfo {
        var info = InlineCSSInfo()
        let styleBlocks = BookImporterService.allMatches(in: html, pattern: #"(?is)<style\b[^>]*>([\s\S]*?)</style>"#)
        let allCSS = styleBlocks.joined(separator: "\n")
        guard !allCSS.isEmpty else { return info }

        let lower = allCSS.lowercased()
        if lower.contains("bidi-override") || lower.contains("direction:rtl") || lower.contains("direction: rtl") {
            info.hasRTLOverride = true
        }

        // Hidden classes: .foo { display: none; } or font-size: 0
        if let regex = try? NSRegularExpression(pattern: #"\.([a-zA-Z0-9_-]+)\s*\{[^}]*(?:display\s*:\s*none|visibility\s*:\s*hidden|font-size\s*:\s*0(?:\D|$))[^}]*\}"#, options: [.caseInsensitive]) {
            let ns = allCSS as NSString
            for m in regex.matches(in: allCSS, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 2 {
                info.hiddenClasses.insert(ns.substring(with: m.range(at: 1)))
            }
        }

        // Pseudo-element text injection: .foo::before { content: "硬"; } or "\786c"
        if let regex = try? NSRegularExpression(pattern: #"\.([a-zA-Z0-9_-]+):{1,2}(before|after)\s*\{[^}]*content\s*:\s*["']([^"']+)["'][^}]*\}"#, options: [.caseInsensitive]) {
            let ns = allCSS as NSString
            for m in regex.matches(in: allCSS, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 4 {
                let cls = ns.substring(with: m.range(at: 1))
                let pseudo = ns.substring(with: m.range(at: 2)).lowercased()
                let rawContent = ns.substring(with: m.range(at: 3))
                let decoded = decodeCSSUnicodeEscapes(rawContent)
                if !decoded.isEmpty {
                    if pseudo == "before" {
                        info.beforeByClass[cls] = decoded
                    } else {
                        info.afterByClass[cls] = decoded
                    }
                }
            }
        }
        return info
    }

    private static func decodeCSSUnicodeEscapes(_ raw: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\\([0-9a-fA-F]{1,6})\s?"#) else { return raw }
        var result = raw
        let ns = result as NSString
        let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
        for m in matches.reversed() where m.numberOfRanges >= 2 {
            let hex = ns.substring(with: m.range(at: 1))
            if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                result = (result as NSString).replacingCharacters(in: m.range, with: String(scalar))
            }
        }
        return result
    }

    private static func applyInlineCSSFixes(to html: String, cssInfo: InlineCSSInfo) -> String {
        var s = html
        for cls in cssInfo.hiddenClasses {
            let escaped = NSRegularExpression.escapedPattern(for: cls)
            s = s.replacingOccurrences(
                of: #"(?is)<([a-z0-9]+)\b[^>]*class\s*=\s*["'][^"']*\b\#(escaped)\b[^"']*["'][^>]*>[\s\S]*?</\1>"#,
                with: "",
                options: .regularExpression
            )
        }
        if !cssInfo.beforeByClass.isEmpty || !cssInfo.afterByClass.isEmpty {
            if let regex = try? NSRegularExpression(pattern: #"(?is)<([a-z0-9]+)\b[^>]*class\s*=\s*["']([^"']+)["'][^>]*>([\s\S]*?)</\1>"#) {
                let ns = s as NSString
                let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
                for m in matches.reversed() where m.numberOfRanges >= 4 {
                    let classes = ns.substring(with: m.range(at: 2)).split(separator: " ").map(String.init)
                    var before = ""
                    var after = ""
                    for c in classes {
                        if let b = cssInfo.beforeByClass[c] { before += b }
                        if let a = cssInfo.afterByClass[c] { after += a }
                    }
                    if !before.isEmpty || !after.isEmpty {
                        let inner = ns.substring(with: m.range(at: 3))
                        s = (s as NSString).replacingCharacters(in: m.range, with: before + inner + after)
                    }
                }
            }
        }
        return s
    }

    // MARK: - Post-Processing: BiDi Override Fix, Reversed-Line Fallback, Dedup Title & Noise Filtering

    static func postProcessParagraphs(
        _ rawParas: [String],
        chapterTitle: String,
        noiseKeywords: [String],
        alreadyResolvedRTL: Bool,
        isFirstSubPage: Bool
    ) -> [String] {
        var paras = rawParas.map { resolveUnicodeBidiOverrides($0) }

        // Backup heuristic: if any site reversed lines via exotic CSS/JS missed by computedStyle,
        // detect reversed Chinese punctuation ("：铁截钉斩气语", "！去起一您跟我，吧样这“") and restore LTR!
        if !alreadyResolvedRTL && detectReversedChineseParagraphs(paras) {
            paras = paras.map { line in
                isSingleLineLikelyReversed(line) ? String(line.reversed()) : line
            }
        }

        let extraNoise = [
            "上一章", "下一章", "上一页", "下一页", "书页 / 目录", "书页/目录",
            "本章未完", "点击下一页", "继续阅读", "返回目录", "章节目录", "加入书签",
            "投推荐票", "求月票", "求推荐", "报错", "请记住本书首发域名"
        ]
        let allNoise = noiseKeywords + extraNoise

        let normalizedTitle = chapterTitle
            .replacingOccurrences(of: #"[\s\u3000：:·\-]+"#, with: "", options: .regularExpression)

        var cleaned: [String] = []
        for (idx, line) in paras.enumerated() {
            let trimmed = line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}")))
            if trimmed.isEmpty { continue }

            // Drop duplicated chapter title if it appears as the very first paragraph
            if idx <= 1 {
                let normLine = trimmed.replacingOccurrences(of: #"[\s\u3000：:·\-]+"#, with: "", options: .regularExpression)
                if !normalizedTitle.isEmpty && (normLine == normalizedTitle || (normLine.count < 60 && normalizedTitle.contains(normLine) && normLine.count >= 4)) {
                    continue
                }
            }

            // Drop short nav/ad noise lines
            var isNoise = false
            for kw in allNoise where !kw.isEmpty {
                if trimmed.contains(kw) && trimmed.count < 65 {
                    isNoise = true
                    break
                }
            }
            if isNoise { continue }

            // Skip stray 1-character punctuation-only lines
            if trimmed.count == 1 && CharacterSet.punctuationCharacters.contains(trimmed.unicodeScalars.first!) {
                continue
            }

            // Avoid accidental duplicate leading line across sub-pages
            if !isFirstSubPage && cleaned.isEmpty && trimmed == chapterTitle {
                continue
            }

            cleaned.append(trimmed)
        }
        return cleaned
    }

    static func resolveUnicodeBidiOverrides(_ input: String) -> String {
        // Resolve explicit Unicode RLO (\u202E) ... PDF (\u202C) runs
        var s = input
        if s.contains("\u{202E}") {
            var output = ""
            var inRLO = false
            var rloBuf = ""
            for ch in s {
                if ch == "\u{202E}" {
                    inRLO = true
                    rloBuf = ""
                } else if ch == "\u{202C}" && inRLO {
                    output += String(rloBuf.reversed())
                    inRLO = false
                    rloBuf = ""
                } else if inRLO {
                    rloBuf.append(ch)
                } else {
                    output.append(ch)
                }
            }
            if inRLO {
                output += String(rloBuf.reversed())
            }
            s = output
        }
        // Strip zero-width & BiDi control invisibles
        let invisibles = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{FEFF}")
        return String(s.unicodeScalars.filter { !invisibles.contains($0) })
    }

    private static let reversedLeadingPunct: Set<Character> = [
        "。", "！", "？", "，", "：", "；", "、", "”", "’", "』", "」", "）", "》", "!", "?", ",", ";", ":"
    ]
    private static let normalEndingPunct: Set<Character> = [
        "。", "！", "？", "，", "：", "；", "、", "”", "’", "』", "」", "）", "》", "…", "—", "!", "?", ".", ",", ";", ":"
    ]

    static func isSingleLineLikelyReversed(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, let first = trimmed.first, let last = trimmed.last else { return false }
        let startsWithClosingPunct = reversedLeadingPunct.contains(first) || trimmed.hasPrefix("……") || trimmed.hasPrefix("——")
        let endsWithClosingPunct = normalEndingPunct.contains(last)
        if startsWithClosingPunct && !endsWithClosingPunct {
            return true
        }
        // Also check lines ending with an opening quote “ ‘ 「 『 while NOT starting with an opening quote
        if (last == "“" || last == "‘" || last == "「" || last == "『") && first != "“" && first != "‘" {
            return true
        }
        return false
    }

    static func detectReversedChineseParagraphs(_ paragraphs: [String]) -> Bool {
        var reversedVotes = 0
        var normalVotes = 0
        for p in paragraphs {
            let trimmed = p.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3, let first = trimmed.first, let last = trimmed.last else { continue }
            if isSingleLineLikelyReversed(trimmed) {
                reversedVotes += 1
            } else if normalEndingPunct.contains(last) && !reversedLeadingPunct.contains(first) {
                normalVotes += 1
            }
        }
        return reversedVotes >= 3 && reversedVotes > normalVotes * 2
    }

    // MARK: - Wikitext Cleaning Helpers

    private func cleanWikitext(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
        for _ in 0..<4 {
            let next = s.replacingOccurrences(of: #"\{\{[^{}]*\}\}"#, with: "", options: .regularExpression)
            if next == s { break }
            s = next
        }
        s = s.replacingOccurrences(of: #"(?is)<ref[^>]*>[\s\S]*?</ref>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</?poem[^>]*>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[\[[^|\]]*\|([^\]]+)\]\]"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[\[([^\]]+)\]\]"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: "'''", with: "").replacingOccurrences(of: "''", with: "")
        return s
    }

    private func extractWikitextHeaderTitle(_ raw: String) -> String? {
        if let section = BookImporterService.firstCapture(in: raw, pattern: #"section\s*=\s*([^\n|}]+)"#) {
            let cleaned = section.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        if let title = BookImporterService.firstCapture(in: raw, pattern: #"title\s*=\s*([^\n|}]+)"#) {
            let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }
}
