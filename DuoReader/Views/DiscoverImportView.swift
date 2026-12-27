import SwiftUI
import UniformTypeIdentifiers

private struct BrowserLaunchRequest: Identifiable {
    let id = UUID()
    let query: String
    let engine: BookSearchEngine
}

struct DiscoverImportView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(BookDownloadManager.self) private var downloadManager
    let onBookImported: (Book) -> Void

    private static let recentSearchesKey = "duoreader_recent_book_searches"

    // 0. Built-in Book Search Browser State
    @State private var searchBookQuery = ""
    @State private var selectedSearchEngine: BookSearchEngine = .bing
    @State private var recentBookSearches: [String] = UserDefaults.standard.stringArray(forKey: "duoreader_recent_book_searches") ?? []
    @State private var activeBrowserLaunch: BrowserLaunchRequest?

    // 1. Web TOC Crawler State
    @State private var webURLString = ""
    @State private var selectedRuleId = BookSourceRule.defaultGeneric.id
    @State private var customCategory = "网络抓取"
    @State private var isInspecting = false
    @State private var discoveredBook: DiscoveredWebBook?
    @State private var crawlStartText = "1"
    @State private var crawlEndText = "1"
    @State private var crawlConcurrency = 10
    @State private var forceBrowserRender = false

    // 2. Direct TXT / EPUB URL State
    @State private var directFileURLString = ""

    // 3. Local File Importer & Custom Rule Sheet
    @State private var showFileImporter = false
    @State private var showRuleEditor = false

    // 4. Status Feedback
    @State private var statusBanner: String?
    @State private var isErrorBanner = false

    private var selectedRule: BookSourceRule {
        store.bookSources.first(where: { $0.id == selectedRuleId }) ?? .defaultGeneric
    }

    private var parsedStartChapter: Int {
        guard let total = discoveredBook?.chapters.count, total > 0 else { return 1 }
        return max(1, min(total, Int(crawlStartText) ?? 1))
    }

    private var parsedEndChapter: Int {
        guard let total = discoveredBook?.chapters.count, total > 0 else { return 1 }
        return max(parsedStartChapter, min(total, Int(crawlEndText) ?? total))
    }

    var body: some View {
        NavigationStack {
            List {
                if let banner = statusBanner {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: isErrorBanner ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(isErrorBanner ? .red : .green)
                            Text(banner)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button { statusBanner = nil } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // PERSISTENT RESUMABLE CRAWL RECORDS & QUEUE SECTION
                if !downloadManager.jobs.isEmpty {
                    Section {
                        ForEach(downloadManager.jobs) { job in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top, spacing: 8) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(AudioPlayerEngine.toSimplified(job.title))
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)

                                        if !job.sourceURL.isEmpty {
                                            Text(job.sourceURL)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }

                                    Spacer()

                                    // Compact quick-link menu (Copy URL / Open in Built-in Browser)
                                    if !job.sourceURL.isEmpty {
                                        Menu {
                                            Button {
                                                UIPasteboard.general.string = job.sourceURL
                                                isErrorBanner = false
                                                statusBanner = "已复制抓取链接：\(job.sourceURL)"
                                            } label: {
                                                Label("复制原网址", systemImage: "doc.on.doc")
                                            }
                                            if job.sourceURL.hasPrefix("http") {
                                                Button {
                                                    activeBrowserLaunch = BrowserLaunchRequest(
                                                        query: job.sourceURL,
                                                        engine: selectedSearchEngine
                                                    )
                                                } label: {
                                                    Label("在内置浏览器打开", systemImage: "safari")
                                                }
                                                Button {
                                                    webURLString = job.sourceURL
                                                } label: {
                                                    Label("填入下方手动解析框", systemImage: "link")
                                                }
                                            }
                                        } label: {
                                            Image(systemName: "ellipsis.circle")
                                                .font(.body)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }

                                switch job.status {
                                case .downloading(let done, let total, let label):
                                    ProgressView(value: Double(done), total: Double(max(1, total)))
                                        .tint(Color.accentColor)
                                    HStack {
                                        Text("抓取中 \(done)/\(total) 章 · \(label)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Spacer()
                                        Button("暂停") {
                                            downloadManager.pauseJob(id: job.id)
                                        }
                                        .font(.caption.weight(.semibold))
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }

                                case .paused(let done, let total, let reason):
                                    ProgressView(value: Double(done), total: Double(max(1, total)))
                                        .tint(.orange)
                                    Text(reason)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                    HStack(spacing: 8) {
                                        Button {
                                            downloadManager.resumeJob(id: job.id, store: store)
                                        } label: {
                                            Label("继续抓取", systemImage: "play.fill")
                                                .font(.caption.weight(.bold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)

                                        if done > 0 && (job.kind == .webBook || job.kind == .repairWebBook) {
                                            Button {
                                                if let saved = downloadManager.savePartialToBookshelf(id: job.id, store: store) {
                                                    isErrorBanner = false
                                                    statusBanner = "已将已抓的 \(saved.chapters.count) 章先存入书架，随时可点「继续抓取」补完剩余章节！"
                                                }
                                            } label: {
                                                Text("先入书架 (\(done)章)")
                                                    .font(.caption.weight(.medium))
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }

                                case .failed(let done, let total, let msg):
                                    if total > 1 {
                                        ProgressView(value: Double(done), total: Double(max(1, total)))
                                            .tint(.red)
                                    }
                                    Text(msg)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                    HStack(spacing: 8) {
                                        Button {
                                            downloadManager.resumeJob(id: job.id, store: store)
                                        } label: {
                                            Label(done > 0 ? "继续补抓" : "重新抓取", systemImage: "arrow.clockwise")
                                                .font(.caption.weight(.bold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)

                                        if done > 0 && (job.kind == .webBook || job.kind == .repairWebBook) {
                                            Button {
                                                if let saved = downloadManager.savePartialToBookshelf(id: job.id, store: store) {
                                                    isErrorBanner = false
                                                    statusBanner = "已将已抓的 \(saved.chapters.count) 章先存入书架，后续可继续补抓缺失章。"
                                                }
                                            } label: {
                                                Text("先入书架 (\(done)章)")
                                                    .font(.caption.weight(.medium))
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }

                                case .cancelled(let done, let total):
                                    Text("已暂停（已保存 \(done)/\(total) 章）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Button {
                                        downloadManager.resumeJob(id: job.id, store: store)
                                    } label: {
                                        Label("继续抓取", systemImage: "play.fill")
                                            .font(.caption.weight(.bold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                case .completed(let bookTitle, let count):
                                    HStack {
                                        Label("《\(AudioPlayerEngine.toSimplified(bookTitle))》已完成（\(count) 章）", systemImage: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                        Spacer()
                                        if let book = store.books.first(where: { $0.id == job.bookId }) {
                                            Button("打开阅读") {
                                                onBookImported(book)
                                            }
                                            .font(.caption.weight(.semibold))
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                            .swipeActions(edge: .trailing) {
                                if !job.status.isDownloading {
                                    Button(role: .destructive) {
                                        downloadManager.deleteJob(id: job.id)
                                    } label: {
                                        Label("删除记录", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    } header: {
                        HStack(spacing: 10) {
                            Text("抓取记录与断点续传 (\(downloadManager.jobs.count))")
                            Spacer()
                            if downloadManager.resumableCount > 0 {
                                Button("全部继续") {
                                    downloadManager.resumeAllUnfinished(store: store)
                                }
                                .font(.caption.weight(.semibold))
                            }
                            if downloadManager.completedCount > 0 {
                                Button("清理已完成") {
                                    downloadManager.clearFinished()
                                }
                                .font(.caption)
                            }
                        }
                    } footer: {
                        Text("每抓完一章实时存盘。切去后台会自动保存进度并在返回时自动续传；即便关闭软件或被系统杀后台，重开 App 后记录、链接与已抓章节仍完整保留，随时可「继续抓取」或「先入书架」。左滑可删除单条记录。")
                    }
                }

                // SECTION 0: Built-In Book Search Browser
                Section {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("输入书名或作者，如：凡人修仙传…", text: $searchBookQuery)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                                .onSubmit { launchBookSearch(query: searchBookQuery) }
                            if !searchBookQuery.isEmpty {
                                Button {
                                    searchBookQuery = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Button {
                            launchBookSearch(query: searchBookQuery)
                        } label: {
                            Text("搜书")
                                .font(.subheadline.weight(.bold))
                                .padding(.horizontal, 6)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 8, trailing: 14))

                    Picker("搜索引擎", selection: $selectedSearchEngine) {
                        ForEach(BookSearchEngine.allCases) { eng in
                            Text(eng.rawValue).tag(eng)
                        }
                    }
                    .pickerStyle(.segmented)

                    if !recentBookSearches.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("最近搜过")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("清空") {
                                    recentBookSearches.removeAll()
                                    UserDefaults.standard.removeObject(forKey: Self.recentSearchesKey)
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(recentBookSearches, id: \.self) { term in
                                        Button {
                                            searchBookQuery = term
                                            launchBookSearch(query: term)
                                        } label: {
                                            Text(term)
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                                .foregroundStyle(Color.accentColor)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    Button {
                        activeBrowserLaunch = BrowserLaunchRequest(
                            query: searchBookQuery.trimmingCharacters(in: .whitespacesAndNewlines),
                            engine: selectedSearchEngine
                        )
                    } label: {
                        Label("打开内置搜书浏览器", systemImage: "safari.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                } header: {
                    Text("搜书浏览器（直接搜书名 · 一键全本抓取）")
                } footer: {
                    Text("输入书名后将在内置浏览器中直接检索，点进任意小说网站的详情页或目录页后，点击底部「抓取当前页全本」即可一键后台并发整理并入库书架。")
                }

                // SECTION 1: Web Novel TOC Scraper (DEFAULT FULL BOOK!)
                Section {
                    TextField("粘贴小说目录页网址（http:// 或 https://）", text: $webURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("书源解析规则", selection: $selectedRuleId) {
                        ForEach(store.bookSources) { rule in
                            Text(rule.name).tag(rule.id)
                        }
                    }

                    HStack {
                        Text("入库分类")
                        Spacer()
                        TextField("如 玄幻修仙", text: $customCategory)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 140)
                    }

                    HStack {
                        Text("后台并发数")
                        Spacer()
                        Picker("", selection: $crawlConcurrency) {
                            Text("6 路").tag(6)
                            Text("10 路 (推荐)").tag(10)
                            Text("16 路极速").tag(16)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }

                    Toggle("强制深度浏览器渲染（自动已支持反序/CSS缺字修复）", isOn: $forceBrowserRender)
                        .font(.caption)

                    Button {
                        inspectWebBook()
                    } label: {
                        HStack {
                            if isInspecting {
                                ProgressView().padding(.trailing, 6)
                                Text("正在解析目录（自动追踪分页）…")
                            } else {
                                Label("解析网页全部目录", systemImage: "magnifyingglass.circle.fill")
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .disabled(isInspecting || webURLString.trimmingCharacters(in: .whitespaces).isEmpty)

                    // Discovered book preview — direct ONE-TAP ALL CHAPTERS + custom range inputs!
                    if let found = discoveredBook {
                        VStack(alignment: .leading, spacing: 12) {
                            Divider()
                            VStack(alignment: .leading, spacing: 3) {
                                Text(found.title)
                                    .font(.headline)
                                Text("\(found.author) · 共识别全部 \(found.chapters.count) 章")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let first = found.chapters.first, let last = found.chapters.last {
                                    Text("首章：\(first.title)  →  末章：\(last.title)")
                                        .font(.caption2)
                                        .foregroundStyle(Color.accentColor)
                                        .lineLimit(2)
                                }
                            }

                            if !found.chapters.isEmpty {
                                // Primary 1-tap full-book button!
                                Button {
                                    startWebBookDownload(found, start: 1, end: found.chapters.count)
                                } label: {
                                    Label("一键后台下载全部 \(found.chapters.count) 章", systemImage: "arrow.down.circle.fill")
                                        .font(.subheadline.weight(.bold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                }
                                .buttonStyle(.borderedProminent)

                                // Quick range presets
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        rangePresetChip("全部 (\(found.chapters.count)章)", start: 1, end: found.chapters.count)
                                        if found.chapters.count > 100 {
                                            rangePresetChip("前 100 章", start: 1, end: 100)
                                            rangePresetChip("后 100 章", start: max(1, found.chapters.count - 99), end: found.chapters.count)
                                        }
                                        if found.chapters.count > 300 {
                                            rangePresetChip("前 300 章", start: 1, end: 300)
                                        }
                                    }
                                }

                                // Direct numeric range input (no more tapping +1 one by one!)
                                HStack(spacing: 10) {
                                    Text("自定义区间：第")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("1", text: $crawlStartText)
                                        .keyboardType(.numberPad)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 68)
                                    Text("至")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("\(found.chapters.count)", text: $crawlEndText)
                                        .keyboardType(.numberPad)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 78)
                                    Text("章")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                if parsedStartChapter != 1 || parsedEndChapter != found.chapters.count {
                                    Button {
                                        startWebBookDownload(found, start: parsedStartChapter, end: parsedEndChapter)
                                    } label: {
                                        Text("仅下载第 \(parsedStartChapter) - \(parsedEndChapter) 章（共 \(parsedEndChapter - parsedStartChapter + 1) 章）")
                                            .font(.caption.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            } else {
                                Text("未在该页面自动识别出章节目录，请粘贴「全部章节目录页」链接，或在下方新增自定义书源规则。")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("网页小说抓取整理（支持一键全本 & 后台并发）")
                } footer: {
                    Text("自动识别 UTF-8 / GB18030 / GBK、分页目录、章内「下一页」自动拼接，以及自动检测并修复 CSS 倒序/缺字排版；默认 10 路并发，点完即可切去阅读或后台运行。")
                }

                // SECTION 2: Local File & Direct TXT/EPUB URL
                Section {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("从「文件 / iCloud / 隔空投送」导入 TXT / EPUB", systemImage: "folder.badge.plus")
                            .font(.subheadline.weight(.medium))
                    }

                    HStack {
                        TextField("或粘贴 .txt / .epub 直链下载地址", text: $directFileURLString)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Button("后台下载") {
                            downloadDirectFile()
                        }
                        .font(.subheadline.weight(.semibold))
                        .disabled(directFileURLString.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text("本地导入与直链下载（自动智能分章）")
                }

                // SECTION 3: Custom Book Sources
                Section {
                    ForEach(store.bookSources) { rule in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.name).font(.subheadline.weight(.medium))
                            Text("域名：\(rule.hostPattern) · 编码：\(rule.encodingName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets {
                            let id = store.bookSources[i].id
                            if id != BookSourceRule.defaultGeneric.id {
                                store.bookSources.removeAll { $0.id == id }
                            }
                        }
                        store.saveBookSources()
                    }

                    Button {
                        showRuleEditor = true
                    } label: {
                        Label("新增自定义书源规则", systemImage: "plus.circle")
                    }
                } header: {
                    Text("书源规则管理")
                }
            }
            .navigationTitle("搜书与抓取")
            .fullScreenCover(item: $activeBrowserLaunch) { req in
                WebNovelBrowserView(
                    initialQuery: req.query,
                    initialEngine: req.engine,
                    selectedRule: selectedRule,
                    defaultCategory: customCategory.isEmpty ? "搜书抓取" : customCategory,
                    defaultConcurrency: crawlConcurrency
                ) { message in
                    isErrorBanner = false
                    statusBanner = message
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [
                    .plainText,
                    UTType(filenameExtension: "epub") ?? .data
                ],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    var lastBook: Book?
                    var count = 0
                    for url in urls {
                        if let parsed = try? BookImporterService.shared.importLocalFile(url: url, category: customCategory) {
                            store.addBook(parsed.book, chapterContents: parsed.chapters)
                            lastBook = parsed.book
                            count += 1
                        }
                    }
                    if let book = lastBook {
                        isErrorBanner = false
                        statusBanner = "已导入 \(count) 本书籍（最新：《\(book.title)》共 \(book.chapters.count) 章）"
                        onBookImported(book)
                    } else {
                        isErrorBanner = true
                        statusBanner = "导入失败，请确认文件为有效的 TXT 或 EPUB。"
                    }
                case .failure(let err):
                    isErrorBanner = true
                    statusBanner = err.localizedDescription
                }
            }
            .sheet(isPresented: $showRuleEditor) {
                BookSourceEditorSheet { newRule in
                    store.bookSources.append(newRule)
                    store.saveBookSources()
                    selectedRuleId = newRule.id
                }
            }
        }
    }

    @ViewBuilder
    private func rangePresetChip(_ title: String, start: Int, end: Int) -> some View {
        Button {
            crawlStartText = "\(start)"
            crawlEndText = "\(end)"
        } label: {
            Text(title)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func launchBookSearch(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            var updated = recentBookSearches.filter { $0 != trimmed }
            updated.insert(trimmed, at: 0)
            if updated.count > 12 { updated = Array(updated.prefix(12)) }
            recentBookSearches = updated
            UserDefaults.standard.set(updated, forKey: Self.recentSearchesKey)
        }
        activeBrowserLaunch = BrowserLaunchRequest(query: trimmed, engine: selectedSearchEngine)
    }

    private func inspectWebBook() {
        let trimmed = webURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlStr = trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: urlStr) else {
            isErrorBanner = true
            statusBanner = "请输入有效的网址。"
            return
        }

        isInspecting = true
        statusBanner = nil
        discoveredBook = nil
        let rule = selectedRule

        Task {
            do {
                let found = try await WebNovelScraperService.shared.inspectBookURL(url, rule: rule)
                await MainActor.run {
                    self.discoveredBook = found
                    self.crawlStartText = "1"
                    self.crawlEndText = "\(max(1, found.chapters.count))"
                    self.isInspecting = false
                }
            } catch {
                await MainActor.run {
                    self.isInspecting = false
                    self.isErrorBanner = true
                    self.statusBanner = "解析失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func startWebBookDownload(_ found: DiscoveredWebBook, start: Int, end: Int) {
        let safeStart = max(1, min(found.chapters.count, start))
        let safeEnd = max(safeStart, min(found.chapters.count, end))
        let slice = Array(found.chapters[(safeStart - 1)..<safeEnd])
        guard !slice.isEmpty else { return }

        let cat = customCategory.isEmpty ? "网络抓取" : customCategory
        downloadManager.startWebBookDownload(
            discovered: found,
            selectedChapters: slice,
            rule: selectedRule,
            category: cat,
            concurrency: crawlConcurrency,
            forceBrowserRender: forceBrowserRender,
            store: store
        )
        isErrorBanner = false
        statusBanner = "《\(found.title)》共 \(slice.count) 章已启动 \(crawlConcurrency) 路后台并发解析队列，可随时切去阅读或切入后台。"
        discoveredBook = nil
    }

    private func downloadDirectFile() {
        let trimmed = directFileURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            isErrorBanner = true
            statusBanner = "直链地址无效。"
            return
        }
        downloadManager.startDirectURLDownload(
            url: url,
            category: customCategory.isEmpty ? "网络下载" : customCategory,
            store: store
        )
        directFileURLString = ""
        isErrorBanner = false
        statusBanner = "直链书籍已加入后台下载与自动分章队列。"
    }
}

private struct BookSourceEditorSheet: View {
    let onSave: (BookSourceRule) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var hostPattern = ""
    @State private var chapterLinkRegex = ""
    @State private var contentContainerRegex = ""
    @State private var encodingName = "auto"

    var body: some View {
        NavigationStack {
            Form {
                Section("书源信息") {
                    TextField("规则名称（如 某公开文学站）", text: $name)
                    TextField("适用域名（如 example.com 或 *）", text: $hostPattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("网页编码", selection: $encodingName) {
                        Text("自动识别").tag("auto")
                        Text("UTF-8").tag("utf-8")
                        Text("GB18030 / GBK").tag("gb18030")
                    }
                }
                Section {
                    TextField("目录链接正则（留空自动识别）", text: $chapterLinkRegex)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("正文容器正则（留空自动提取）", text: $contentContainerRegex)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("高级正则规则（可选）")
                } footer: {
                    Text("目录正则需包含 2 个捕获组：(href) 与 (章节标题)；正文正则需包含 1 个捕获组：(正文HTML)。")
                }
            }
            .navigationTitle("新增自定义书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(BookSourceRule(
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            hostPattern: hostPattern.isEmpty ? "*" : hostPattern,
                            chapterLinkRegex: chapterLinkRegex,
                            contentContainerRegex: contentContainerRegex,
                            noiseLineKeywords: BookSourceRule.defaultGeneric.noiseLineKeywords,
                            encodingName: encodingName,
                            userAgent: BookSourceRule.defaultGeneric.userAgent
                        ))
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
