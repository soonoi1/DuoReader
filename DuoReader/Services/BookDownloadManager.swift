import Foundation
import UIKit
import Observation

enum BookDownloadJobKind: String, Codable, Sendable {
    case webBook
    case repairWebBook
    case directURL
    case classic
}

enum BookDownloadJobStatus: Equatable, Codable, Sendable {
    case downloading(done: Int, total: Int, currentLabel: String)
    case paused(done: Int, total: Int, reason: String)
    case completed(bookTitle: String, chapterCount: Int)
    case failed(done: Int, total: Int, message: String)
    case cancelled(done: Int, total: Int)

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    var isResumable: Bool {
        switch self {
        case .paused, .failed, .cancelled:
            return true
        case .downloading, .completed:
            return false
        }
    }
}

struct BookDownloadJob: Identifiable, Codable, Sendable {
    var id: String = UUID().uuidString
    var kind: BookDownloadJobKind = .webBook
    var bookId: String
    var title: String
    var author: String = "网络作者"
    var summary: String = "从网页目录抓取整理"
    var sourceURL: String = ""
    var category: String = "网络抓取"
    var rule: BookSourceRule = .defaultGeneric
    var concurrency: Int = 10
    var forceBrowserRender: Bool = false
    var isRepairExistingBook: Bool = false
    var totalChapters: Int = 0
    var doneChapters: Int = 0
    var failedChapters: Int = 0
    var status: BookDownloadJobStatus
    var autoResumeOnForeground: Bool = false
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

private struct PersistedCrawledChapter: Codable, Sendable {
    var index: Int
    var meta: ChapterMeta
    var content: ChapterContent
}

/// Thread-safe on-disk checkpoint store for resumable web novel downloads.
/// Every completed chapter is written immediately to `Documents/DuoReaderData/crawl_jobs/<jobId>/chapters/<idx>.json`.
private struct CrawlCheckpointStorage: Sendable {
    let rootDir: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.rootDir = docs
            .appendingPathComponent("DuoReaderData", isDirectory: true)
            .appendingPathComponent("crawl_jobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    var indexFileURL: URL {
        rootDir.appendingPathComponent("jobs_index.json")
    }

    func jobDir(jobId: String) -> URL {
        rootDir.appendingPathComponent(jobId, isDirectory: true)
    }

    func manifestURL(jobId: String) -> URL {
        jobDir(jobId: jobId).appendingPathComponent("manifest.json")
    }

    func chaptersDir(jobId: String) -> URL {
        jobDir(jobId: jobId).appendingPathComponent("chapters", isDirectory: true)
    }

    func chapterFileURL(jobId: String, index: Int) -> URL {
        chaptersDir(jobId: jobId).appendingPathComponent(String(format: "%06d.json", index))
    }

    func loadJobsIndex() -> [BookDownloadJob] {
        guard let data = try? Data(contentsOf: indexFileURL) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([BookDownloadJob].self, from: data)) ?? []
    }

    func saveJobsIndex(_ jobs: [BookDownloadJob]) {
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(jobs) {
            try? data.write(to: indexFileURL, options: .atomic)
        }
    }

    func saveManifest(jobId: String, chapters: [DiscoveredChapterLink]) {
        let dir = jobDir(jobId: jobId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(chapters) {
            try? data.write(to: manifestURL(jobId: jobId), options: .atomic)
        }
    }

    func loadManifest(jobId: String) -> [DiscoveredChapterLink]? {
        guard let data = try? Data(contentsOf: manifestURL(jobId: jobId)) else { return nil }
        return try? JSONDecoder().decode([DiscoveredChapterLink].self, from: data)
    }

    func saveChapter(jobId: String, index: Int, meta: ChapterMeta, content: ChapterContent) {
        let dir = chaptersDir(jobId: jobId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let record = PersistedCrawledChapter(index: index, meta: meta, content: content)
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: chapterFileURL(jobId: jobId, index: index), options: .atomic)
        }
    }

    func loadSavedChapters(jobId: String) -> [Int: (ChapterMeta, ChapterContent)] {
        let dir = chaptersDir(jobId: jobId)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [:]
        }
        let dec = JSONDecoder()
        var map: [Int: (ChapterMeta, ChapterContent)] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let rec = try? dec.decode(PersistedCrawledChapter.self, from: data) else { continue }
            map[rec.index] = (rec.meta, rec.content)
        }
        return map
    }

    func countSavedChapters(jobId: String) -> Int {
        let dir = chaptersDir(jobId: jobId)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return 0
        }
        return files.filter { $0.pathExtension == "json" }.count
    }

    func removeChapterCheckpoints(jobId: String) {
        try? FileManager.default.removeItem(at: chaptersDir(jobId: jobId))
    }

    func removeJobDirectory(jobId: String) {
        try? FileManager.default.removeItem(at: jobDir(jobId: jobId))
    }
}

/// Persistent, resumable, background-safe Book Download & Organization Manager.
/// - Every crawl record, source URL, chapter manifest, and completed chapter is checkpointed to disk in real time.
/// - Cleanly pauses before iOS background suspension (preventing WKWebView / socket freezes) and auto-resumes on foreground!
/// - Survives force-quit or iOS overnight background termination with 1-tap "继续抓取" and "先入书架".
@Observable
@MainActor
final class BookDownloadManager {
    var jobs: [BookDownloadJob] = []

    private let storage = CrawlCheckpointStorage()
    private weak var attachedStore: LibraryStore?
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var activeRunTokens: [String: UUID] = [:]
    private var lastProgressAt: [String: Date] = [:]
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var bgStallWatchdogTask: Task<Void, Never>?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var isInBackground = false

    var activeCount: Int {
        jobs.filter { $0.status.isDownloading }.count
    }

    var resumableCount: Int {
        jobs.filter { $0.status.isResumable }.count
    }

    var completedCount: Int {
        jobs.filter { $0.status.isCompleted }.count
    }

    var activeOrResumableCount: Int {
        activeCount + resumableCount
    }

    init() {
        restorePersistedJobs()
        installLifecycleObservers()
    }

    func attachStore(_ store: LibraryStore) {
        self.attachedStore = store
    }

    // MARK: - Persistence & Cold-Start Recovery

    private func restorePersistedJobs() {
        var loaded = storage.loadJobsIndex()
        var mutated = false
        for i in loaded.indices {
            if loaded[i].status.isDownloading {
                let diskDone = max(loaded[i].doneChapters, storage.countSavedChapters(jobId: loaded[i].id))
                loaded[i].doneChapters = diskDone
                loaded[i].autoResumeOnForeground = false
                if loaded[i].kind == .webBook || loaded[i].kind == .repairWebBook {
                    loaded[i].status = .paused(
                        done: diskDone,
                        total: max(diskDone, loaded[i].totalChapters),
                        reason: "上次退出前已保存 \(diskDone)/\(max(diskDone, loaded[i].totalChapters)) 章，点击「继续抓取」断点续传"
                    )
                } else {
                    loaded[i].status = .paused(
                        done: diskDone,
                        total: max(1, loaded[i].totalChapters),
                        reason: "上次未下载完成，点击「继续抓取」重新开始"
                    )
                }
                loaded[i].updatedAt = Date()
                mutated = true
            }
        }
        jobs = loaded
        if mutated {
            storage.saveJobsIndex(jobs)
        }
    }

    private func persistIndex() {
        storage.saveJobsIndex(jobs)
    }

    // MARK: - Background / Foreground Anti-Freeze Lifecycle

    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        let bgObs = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidEnterBackground()
            }
        }
        let fgObs = nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleWillEnterForeground()
            }
        }
        lifecycleObservers = [bgObs, fgObs]
    }

    private func handleDidEnterBackground() {
        isInBackground = true
        persistIndex()
        guard !activeTasks.isEmpty else { return }

        beginBackgroundTaskIfNeeded()
        // Watchdog: if iOS freezes WKWebView or sockets early in background (no progress for 7s),
        // cleanly pause & save checkpoints BEFORE iOS forcibly suspends deadlocked continuations!
        bgStallWatchdogTask?.cancel()
        bgStallWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, self.isInBackground, !self.activeTasks.isEmpty else { return }
                let now = Date()
                let anyRecentProgress = self.activeTasks.keys.contains { jid in
                    if let last = self.lastProgressAt[jid] {
                        return now.timeIntervalSince(last) < 7.0
                    }
                    return false
                }
                if !anyRecentProgress {
                    self.pauseAllActiveForBackgroundSuspension()
                    return
                }
            }
        }
    }

    private func handleWillEnterForeground() {
        isInBackground = false
        bgStallWatchdogTask?.cancel()
        bgStallWatchdogTask = nil

        // Always reset stale WKWebView workers & keep-alive sockets after returning from background!
        WebPageContentRenderer.shared.resetPool()
        WebNovelScraperService.shared.resetNetworkConnections()

        // 1. Restart any job that stayed "downloading" across backgrounding so stale sockets can never hang!
        let stillActiveIds = Array(activeTasks.keys)
        for jid in stillActiveIds {
            activeRunTokens.removeValue(forKey: jid)
            activeTasks[jid]?.cancel()
            activeTasks.removeValue(forKey: jid)
            if let idx = jobs.firstIndex(where: { $0.id == jid }) {
                jobs[idx].autoResumeOnForeground = true
            }
        }

        // 2. Auto-resume every job that was suspended for backgrounding!
        let toResume = jobs.filter { $0.autoResumeOnForeground }.map(\.id)
        for jid in toResume {
            if let idx = jobs.firstIndex(where: { $0.id == jid }) {
                jobs[idx].autoResumeOnForeground = false
            }
            resumeJob(id: jid)
        }
        if !toResume.isEmpty {
            persistIndex()
        }
    }

    private func pauseAllActiveForBackgroundSuspension() {
        bgStallWatchdogTask?.cancel()
        bgStallWatchdogTask = nil

        let runningIds = Array(activeTasks.keys)
        for jid in runningIds {
            activeRunTokens.removeValue(forKey: jid)
            activeTasks[jid]?.cancel()
            activeTasks.removeValue(forKey: jid)
            if let idx = jobs.firstIndex(where: { $0.id == jid }) {
                let diskDone = max(jobs[idx].doneChapters, storage.countSavedChapters(jobId: jid))
                jobs[idx].doneChapters = diskDone
                jobs[idx].autoResumeOnForeground = true
                jobs[idx].status = .paused(
                    done: diskDone,
                    total: max(diskDone, jobs[idx].totalChapters),
                    reason: "切至后台已自动保存 \(diskDone)/\(max(diskDone, jobs[idx].totalChapters)) 章，返回 App 自动继续抓取"
                )
                jobs[idx].updatedAt = Date()
            }
        }
        WebPageContentRenderer.shared.resetPool()
        persistIndex()
        endBackgroundTaskNow()
    }

    // MARK: - Start New Crawl Jobs

    func startWebBookDownload(
        discovered: DiscoveredWebBook,
        selectedChapters: [DiscoveredChapterLink],
        rule: BookSourceRule,
        category: String,
        concurrency: Int = 10,
        forceBrowserRender: Bool = false,
        store: LibraryStore
    ) {
        attachedStore = store
        let jobId = UUID().uuidString
        let bookId = "web_\(UUID().uuidString.prefix(10))"
        let job = BookDownloadJob(
            id: jobId,
            kind: .webBook,
            bookId: bookId,
            title: discovered.title,
            author: discovered.author,
            summary: discovered.summary,
            sourceURL: discovered.sourceURL.absoluteString,
            category: category,
            rule: rule,
            concurrency: concurrency,
            forceBrowserRender: forceBrowserRender,
            isRepairExistingBook: false,
            totalChapters: selectedChapters.count,
            doneChapters: 0,
            failedChapters: 0,
            status: .downloading(done: 0, total: selectedChapters.count, currentLabel: "启动 \(concurrency) 路断点续传解析…")
        )
        jobs.insert(job, at: 0)
        storage.saveManifest(jobId: jobId, chapters: selectedChapters)
        persistIndex()

        launchResumableWebJob(jobId: jobId, store: store)
    }

    /// Re-inspects & re-downloads an existing web book using the upgraded CSS/JS visual layout engine
    /// (persisted & resumable if backgrounded or interrupted!).
    func startRepairExistingWebBook(
        book: Book,
        rule: BookSourceRule = .defaultGeneric,
        store: LibraryStore
    ) {
        guard let urlStr = book.sourceURL, URL(string: urlStr) != nil else { return }
        attachedStore = store
        let jobId = UUID().uuidString
        let job = BookDownloadJob(
            id: jobId,
            kind: .repairWebBook,
            bookId: book.id,
            title: "修复《\(book.title)》",
            author: book.author,
            summary: book.summary,
            sourceURL: urlStr,
            category: book.category,
            rule: rule,
            concurrency: 10,
            forceBrowserRender: true,
            isRepairExistingBook: true,
            totalChapters: max(1, book.chapters.count),
            doneChapters: 0,
            failedChapters: 0,
            status: .downloading(done: 0, total: max(1, book.chapters.count), currentLabel: "重新解析目录并深度修复排版…")
        )
        jobs.insert(job, at: 0)
        persistIndex()

        launchResumableWebJob(jobId: jobId, store: store)
    }

    func startClassicDownload(classic: PublicDomainClassic, store: LibraryStore) {
        attachedStore = store
        let jobId = UUID().uuidString
        let job = BookDownloadJob(
            id: jobId,
            kind: .classic,
            bookId: "classic_\(classic.id)",
            title: classic.title,
            author: classic.author,
            summary: classic.summary,
            sourceURL: "https://zh.wikisource.org/wiki/\(classic.wikiPrefix)",
            category: classic.category,
            totalChapters: classic.totalChapters,
            doneChapters: 0,
            status: .downloading(done: 0, total: classic.totalChapters, currentLabel: "连接维基文库…")
        )
        jobs.insert(job, at: 0)
        persistIndex()
        beginBackgroundTaskIfNeeded()
        lastProgressAt[jobId] = Date()

        let task = Task { [weak self] in
            do {
                let parsed = try await WebNovelScraperService.shared.downloadPublicDomainClassic(classic) { done, total, label in
                    Task { @MainActor in
                        self?.handleProgressUpdate(id: jobId, done: done, failed: 0, total: total, label: label)
                    }
                }
                await MainActor.run {
                    store.addBook(parsed.book, chapterContents: parsed.chapters)
                    self?.markJobCompleted(id: jobId, bookTitle: parsed.book.title, chapterCount: parsed.chapters.count)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.finishTaskHandle(id: jobId)
                }
            } catch {
                await MainActor.run {
                    self?.markJobFailed(id: jobId, message: error.localizedDescription)
                }
            }
        }
        activeTasks[jobId] = task
    }

    func startDirectURLDownload(url: URL, category: String, store: LibraryStore) {
        attachedStore = store
        let jobId = UUID().uuidString
        let title = url.lastPathComponent.isEmpty ? (url.host ?? "直链书籍") : url.lastPathComponent
        let job = BookDownloadJob(
            id: jobId,
            kind: .directURL,
            bookId: "direct_\(UUID().uuidString.prefix(10))",
            title: title,
            sourceURL: url.absoluteString,
            category: category,
            totalChapters: 1,
            doneChapters: 0,
            status: .downloading(done: 0, total: 1, currentLabel: "后台下载并解析分章…")
        )
        jobs.insert(job, at: 0)
        persistIndex()
        launchDirectURLJob(jobId: jobId, store: store)
    }

    // MARK: - Pause, Resume, Partial Save & Record Management

    func pauseJob(id: String) {
        activeRunTokens.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        lastProgressAt.removeValue(forKey: id)
        if let idx = jobs.firstIndex(where: { $0.id == id }) {
            let diskDone = max(jobs[idx].doneChapters, storage.countSavedChapters(jobId: id))
            jobs[idx].doneChapters = diskDone
            jobs[idx].autoResumeOnForeground = false
            jobs[idx].status = .paused(
                done: diskDone,
                total: max(diskDone, jobs[idx].totalChapters),
                reason: "已手动暂停（已保存 \(diskDone)/\(max(diskDone, jobs[idx].totalChapters)) 章），随时可继续抓取"
            )
            jobs[idx].updatedAt = Date()
            persistIndex()
        }
        endBackgroundTaskIfIdle()
    }

    /// Kept for compatibility with any caller; now cleanly pauses instead of destroying checkpoints!
    func cancelJob(id: String) {
        pauseJob(id: id)
    }

    func resumeJob(id: String, store: LibraryStore? = nil) {
        guard activeTasks[id] == nil else { return }
        guard let effectiveStore = store ?? attachedStore else { return }
        attachedStore = effectiveStore
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs[idx]
        guard !job.status.isCompleted else { return }

        jobs[idx].autoResumeOnForeground = false
        switch job.kind {
        case .webBook, .repairWebBook:
            launchResumableWebJob(jobId: id, store: effectiveStore)
        case .directURL:
            launchDirectURLJob(jobId: id, store: effectiveStore)
        case .classic:
            jobs[idx].status = .failed(done: job.doneChapters, total: job.totalChapters, message: "该历史记录不支持续传，请删除")
            persistIndex()
        }
    }

    func resumeAllUnfinished(store: LibraryStore? = nil) {
        let ids = jobs.filter { $0.status.isResumable && $0.kind != .classic }.map(\.id)
        for id in ids {
            resumeJob(id: id, store: store)
        }
    }

    /// Saves all currently checkpointed chapters into the bookshelf immediately (preserving the same bookId,
    /// so resuming and finishing the remaining chapters later seamlessly expands the exact same book!).
    @discardableResult
    func savePartialToBookshelf(id: String, store: LibraryStore) -> Book? {
        guard let job = jobs.first(where: { $0.id == id }),
              let sourceURL = URL(string: job.sourceURL) else { return nil }
        let saved = storage.loadSavedChapters(jobId: id)
        guard !saved.isEmpty else { return nil }
        let ordered = saved.keys.sorted().compactMap { saved[$0] }
        let cleanTitle = job.isRepairExistingBook
            ? job.title.replacingOccurrences(of: "修复《", with: "").replacingOccurrences(of: "》", with: "")
            : job.title
        let parsed = WebNovelScraperService.shared.assembleBook(
            bookId: job.bookId,
            title: cleanTitle,
            author: job.author,
            summary: job.summary,
            sourceURL: sourceURL,
            category: job.category,
            orderedResults: ordered
        )
        store.replaceBookContentsPreservingUserState(bookId: job.bookId, parsed: parsed)
        return store.books.first(where: { $0.id == job.bookId }) ?? parsed.book
    }

    func deleteJob(id: String) {
        activeRunTokens.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        lastProgressAt.removeValue(forKey: id)
        jobs.removeAll { $0.id == id }
        storage.removeJobDirectory(jobId: id)
        persistIndex()
        endBackgroundTaskIfIdle()
    }

    /// Clears ONLY completed records — NEVER wipes unfinished paused/failed crawl records!
    func clearFinished() {
        let toRemove = jobs.filter { $0.status.isCompleted }.map(\.id)
        for id in toRemove {
            storage.removeJobDirectory(jobId: id)
        }
        jobs.removeAll { $0.status.isCompleted }
        persistIndex()
    }

    // MARK: - Internal Resumable Runners

    private func launchResumableWebJob(jobId: String, store: LibraryStore) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobId }) else { return }
        let snapshot = jobs[idx]
        let savedChaptersMap = storage.loadSavedChapters(jobId: jobId)
        let savedCount = savedChaptersMap.count

        jobs[idx].doneChapters = savedCount
        jobs[idx].failedChapters = 0
        jobs[idx].status = .downloading(
            done: savedCount,
            total: max(1, snapshot.totalChapters),
            currentLabel: savedCount > 0 ? "断点续传中（已跳过已保存 \(savedCount) 章）…" : "正在启动并发抓取…"
        )
        jobs[idx].updatedAt = Date()
        persistIndex()

        beginBackgroundTaskIfNeeded()
        lastProgressAt[jobId] = Date()
        let runToken = UUID()
        activeRunTokens[jobId] = runToken

        let storageRef = self.storage
        let task = Task { [weak self] in
            guard let sourceURL = URL(string: snapshot.sourceURL) else {
                await MainActor.run {
                    guard self?.activeRunTokens[jobId] == runToken else { return }
                    self?.markJobFailed(id: jobId, runToken: runToken, message: "抓取链接无效，无法继续")
                }
                return
            }

            // Load persisted chapter manifest, or re-inspect TOC if killed before manifest was saved
            var manifest = storageRef.loadManifest(jobId: jobId)
            var resolvedTitle = snapshot.isRepairExistingBook
                ? snapshot.title.replacingOccurrences(of: "修复《", with: "").replacingOccurrences(of: "》", with: "")
                : snapshot.title
            var resolvedAuthor = snapshot.author
            var resolvedSummary = snapshot.summary

            if manifest == nil || manifest?.isEmpty == true {
                do {
                    let inspected = try await WebNovelScraperService.shared.inspectBookURL(sourceURL, rule: snapshot.rule)
                    guard !inspected.chapters.isEmpty else {
                        await MainActor.run {
                            guard self?.activeRunTokens[jobId] == runToken else { return }
                            self?.markJobFailed(id: jobId, runToken: runToken, message: "重新解析目录未找到章节，请检查链接")
                        }
                        return
                    }
                    manifest = inspected.chapters
                    if !snapshot.isRepairExistingBook {
                        resolvedTitle = inspected.title
                    }
                    if !inspected.author.isEmpty && inspected.author != "网络作者" {
                        resolvedAuthor = inspected.author
                    }
                    if !inspected.summary.isEmpty {
                        resolvedSummary = inspected.summary
                    }
                    storageRef.saveManifest(jobId: jobId, chapters: inspected.chapters)
                    await MainActor.run {
                        guard self?.activeRunTokens[jobId] == runToken else { return }
                        if let i = self?.jobs.firstIndex(where: { $0.id == jobId }) {
                            self?.jobs[i].totalChapters = inspected.chapters.count
                            self?.jobs[i].author = resolvedAuthor
                            self?.jobs[i].summary = resolvedSummary
                            self?.persistIndex()
                        }
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        self?.finishTaskHandle(id: jobId, runToken: runToken)
                    }
                    return
                } catch {
                    await MainActor.run {
                        guard self?.activeRunTokens[jobId] == runToken else { return }
                        self?.markJobFailed(id: jobId, runToken: runToken, message: "解析目录失败：\(error.localizedDescription)")
                    }
                    return
                }
            }

            guard let chaptersToCrawl = manifest, !chaptersToCrawl.isEmpty else {
                await MainActor.run {
                    guard self?.activeRunTokens[jobId] == runToken else { return }
                    self?.markJobFailed(id: jobId, runToken: runToken, message: "章节清单为空")
                }
                return
            }

            let discovered = DiscoveredWebBook(
                title: resolvedTitle,
                author: resolvedAuthor,
                summary: resolvedSummary,
                sourceURL: sourceURL,
                chapters: chaptersToCrawl
            )

            let outcome = await WebNovelScraperService.shared.downloadWebBookResumable(
                bookId: snapshot.bookId,
                discovered: discovered,
                selectedChapters: chaptersToCrawl,
                existingChapters: savedChaptersMap,
                rule: snapshot.rule,
                category: snapshot.category,
                concurrency: snapshot.concurrency,
                forceBrowserRender: snapshot.forceBrowserRender,
                onChapterSaved: { chIndex, meta, content in
                    // Immediately persist every single chapter to disk off the main thread!
                    storageRef.saveChapter(jobId: jobId, index: chIndex, meta: meta, content: content)
                },
                onProgress: { done, failed, total, label in
                    Task { @MainActor in
                        guard self?.activeRunTokens[jobId] == runToken else { return }
                        let prefix = snapshot.isRepairExistingBook ? "深度排版修复 · " : ""
                        self?.handleProgressUpdate(id: jobId, done: done, failed: failed, total: total, label: prefix + label)
                    }
                }
            )

            await MainActor.run {
                guard let self, self.activeRunTokens[jobId] == runToken else { return }
                self.finishTaskHandle(id: jobId, runToken: runToken)

                // If paused by user or background handler, preserve the already-updated paused state!
                if outcome.wasCancelled {
                    if let i = self.jobs.firstIndex(where: { $0.id == jobId }) {
                        let diskDone = max(outcome.completedCount, self.storage.countSavedChapters(jobId: jobId))
                        self.jobs[i].doneChapters = diskDone
                        if self.jobs[i].status.isDownloading {
                            self.jobs[i].status = .paused(
                                done: diskDone,
                                total: chaptersToCrawl.count,
                                reason: "已暂停（已保存 \(diskDone)/\(chaptersToCrawl.count) 章），可继续抓取"
                            )
                        }
                        self.jobs[i].updatedAt = Date()
                        self.persistIndex()
                    }
                    return
                }

                if outcome.failedIndices.isEmpty && !outcome.chapters.isEmpty {
                    let parsed = ParsedBookResult(book: outcome.book, chapters: outcome.chapters)
                    store.replaceBookContentsPreservingUserState(bookId: snapshot.bookId, parsed: parsed)
                    // Clean temporary per-chapter checkpoint files now that full book is safely in LibraryStore
                    self.storage.removeChapterCheckpoints(jobId: jobId)
                    self.markJobCompleted(id: jobId, runToken: runToken, bookTitle: outcome.book.title, chapterCount: outcome.chapters.count)
                } else {
                    // Partial completion with some failed chapters: keep ALL saved checkpoints on disk!
                    if let i = self.jobs.firstIndex(where: { $0.id == jobId }) {
                        self.jobs[i].doneChapters = outcome.completedCount
                        self.jobs[i].failedChapters = outcome.failedIndices.count
                        self.jobs[i].totalChapters = chaptersToCrawl.count
                        self.jobs[i].status = .failed(
                            done: outcome.completedCount,
                            total: chaptersToCrawl.count,
                            message: "已保存 \(outcome.completedCount)/\(chaptersToCrawl.count) 章，\(outcome.failedIndices.count) 章拉取失败，点「继续抓取」仅补抓缺失章"
                        )
                        self.jobs[i].updatedAt = Date()
                        self.persistIndex()
                    }
                }
            }
        }
        activeTasks[jobId] = task
    }

    private func launchDirectURLJob(jobId: String, store: LibraryStore) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobId }),
              let url = URL(string: jobs[idx].sourceURL) else { return }
        let category = jobs[idx].category
        jobs[idx].status = .downloading(done: 0, total: 1, currentLabel: "后台下载并解析分章…")
        jobs[idx].updatedAt = Date()
        persistIndex()

        beginBackgroundTaskIfNeeded()
        lastProgressAt[jobId] = Date()
        let runToken = UUID()
        activeRunTokens[jobId] = runToken

        let task = Task { [weak self] in
            do {
                let parsed = try await BookImporterService.shared.importDirectFileURL(url, category: category)
                await MainActor.run {
                    guard self?.activeRunTokens[jobId] == runToken else { return }
                    store.addBook(parsed.book, chapterContents: parsed.chapters)
                    if let i = self?.jobs.firstIndex(where: { $0.id == jobId }) {
                        self?.jobs[i].bookId = parsed.book.id
                    }
                    self?.markJobCompleted(id: jobId, runToken: runToken, bookTitle: parsed.book.title, chapterCount: parsed.chapters.count)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.finishTaskHandle(id: jobId, runToken: runToken)
                }
            } catch {
                await MainActor.run {
                    guard self?.activeRunTokens[jobId] == runToken else { return }
                    self?.markJobFailed(id: jobId, runToken: runToken, message: error.localizedDescription)
                }
            }
        }
        activeTasks[jobId] = task
    }

    // MARK: - State Helpers

    private func handleProgressUpdate(id: String, done: Int, failed: Int, total: Int, label: String) {
        lastProgressAt[id] = Date()
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[idx].status.isDownloading else { return }
        jobs[idx].doneChapters = done
        jobs[idx].failedChapters = failed
        jobs[idx].totalChapters = max(total, done)
        jobs[idx].status = .downloading(done: done, total: max(1, total), currentLabel: label)
        jobs[idx].updatedAt = Date()
        // Persist index snapshot periodically every 5 chapters so index stays fresh too
        if done % 5 == 0 || done == total {
            persistIndex()
        }
    }

    private func markJobCompleted(id: String, runToken: UUID? = nil, bookTitle: String, chapterCount: Int) {
        finishTaskHandle(id: id, runToken: runToken)
        if let idx = jobs.firstIndex(where: { $0.id == id }) {
            jobs[idx].title = bookTitle
            jobs[idx].doneChapters = chapterCount
            jobs[idx].totalChapters = chapterCount
            jobs[idx].failedChapters = 0
            jobs[idx].autoResumeOnForeground = false
            jobs[idx].status = .completed(bookTitle: bookTitle, chapterCount: chapterCount)
            jobs[idx].updatedAt = Date()
            persistIndex()
        }
    }

    private func markJobFailed(id: String, runToken: UUID? = nil, message: String) {
        finishTaskHandle(id: id, runToken: runToken)
        if let idx = jobs.firstIndex(where: { $0.id == id }) {
            let diskDone = max(jobs[idx].doneChapters, storage.countSavedChapters(jobId: id))
            jobs[idx].doneChapters = diskDone
            jobs[idx].autoResumeOnForeground = false
            jobs[idx].status = .failed(done: diskDone, total: max(1, jobs[idx].totalChapters), message: message)
            jobs[idx].updatedAt = Date()
            persistIndex()
        }
    }

    private func finishTaskHandle(id: String, runToken: UUID? = nil) {
        if let runToken, activeRunTokens[id] != runToken {
            return
        }
        activeRunTokens.removeValue(forKey: id)
        activeTasks.removeValue(forKey: id)
        lastProgressAt.removeValue(forKey: id)
        endBackgroundTaskIfIdle()
    }

    private func beginBackgroundTaskIfNeeded() {
        guard bgTaskId == .invalid else { return }
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "DuoBookDownload") { [weak self] in
            Task { @MainActor in
                // Gracefully pause & persist BEFORE iOS forcibly suspends network sockets / WKWebView!
                self?.pauseAllActiveForBackgroundSuspension()
            }
        }
    }

    private func endBackgroundTaskIfIdle() {
        if activeTasks.isEmpty {
            bgStallWatchdogTask?.cancel()
            bgStallWatchdogTask = nil
            endBackgroundTaskNow()
        }
    }

    private func endBackgroundTaskNow() {
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
    }
}
