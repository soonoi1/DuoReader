import Foundation
import Observation
import SwiftUI

private struct VoicePackPreferences: Codable {
    var selectedOfflineMaleVoiceId: String
    var removedVoiceIds: [String]
    var removedPackIds: [String]
}

@Observable
@MainActor
final class LibraryStore {
    var books: [Book] = []
    var bookSources: [BookSourceRule] = []
    var voiceProfiles: [VoiceProfile] = []
    var audioTracks: [String: ChapterAudioTrack] = [:]
    var selectedProfileId: String = VoiceProfile.breezePresets.first?.id ?? "preset-breeze-storyteller"

    // Offline Open-Source Chinese MALE Voice Pack management (persisted across app updates!)
    var selectedOfflineMaleVoiceId: String = "kokoro_zm_009" {
        didSet { saveVoicePackPrefs() }
    }
    var removedOfflineVoiceIds: Set<String> = []
    var removedPackIds: Set<String> = []

    private let fm = FileManager.default
    private var chapterCache: [String: ChapterContent] = [:]
    private let seededKey = "DuoReader.DidSeedStarterBooks.v1"

    var documentsDir: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    var libraryDir: URL {
        documentsDir.appendingPathComponent("Library", isDirectory: true)
    }
    var chaptersRootDir: URL {
        libraryDir.appendingPathComponent("chapters", isDirectory: true)
    }
    var audiobooksDir: URL {
        documentsDir.appendingPathComponent("Audiobooks", isDirectory: true)
    }
    var voiceRefsDir: URL {
        documentsDir.appendingPathComponent("VoiceRefs", isDirectory: true)
    }
    var userTTSModelsDir: URL {
        documentsDir.appendingPathComponent("TTSModels", isDirectory: true)
    }

    private var booksFileURL: URL { libraryDir.appendingPathComponent("books.json") }
    private var sourcesFileURL: URL { libraryDir.appendingPathComponent("sources.json") }
    private var profilesFileURL: URL { libraryDir.appendingPathComponent("voice_profiles.json") }
    private var voicePackPrefsFileURL: URL { libraryDir.appendingPathComponent("voice_pack_prefs.json") }
    private var tracksFileURL: URL { audiobooksDir.appendingPathComponent("tracks.json") }

    init() {
        ensureDirectories()
        loadAll()
        // Never overwrite or re-seed books if user already initialized library in an earlier version!
        let hasBooksFile = fm.fileExists(atPath: booksFileURL.path)
        let alreadySeeded = UserDefaults.standard.bool(forKey: seededKey)
        if !alreadySeeded && !hasBooksFile && books.isEmpty {
            seedStarterBooksIfNeeded()
            UserDefaults.standard.set(true, forKey: seededKey)
        } else if hasBooksFile && !alreadySeeded {
            UserDefaults.standard.set(true, forKey: seededKey)
        }
    }

    private func ensureDirectories() {
        for dir in [libraryDir, chaptersRootDir, audiobooksDir, voiceRefsDir, userTTSModelsDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Upgrade-Safe Loading & Saving

    private func loadAll() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let data = try? Data(contentsOf: booksFileURL),
           let loaded = try? decoder.decode([Book].self, from: data) {
            self.books = loaded
        }

        if let data = try? Data(contentsOf: sourcesFileURL),
           let loaded = try? decoder.decode([BookSourceRule].self, from: data),
           !loaded.isEmpty {
            self.bookSources = loaded
        } else {
            self.bookSources = [BookSourceRule.defaultGeneric]
            saveBookSources()
        }

        if let data = try? Data(contentsOf: profilesFileURL),
           let loaded = try? decoder.decode([VoiceProfile].self, from: data) {
            // Migrate smoothly: drop any removed legacy system-voice preset while preserving ALL user Breeze/OpenAI presets
            let migrated = loaded.filter { p in
                p.id != "preset-system-zh" && p.engine != .localOpenSourceMale
            }
            if !migrated.isEmpty {
                self.voiceProfiles = migrated
            } else {
                self.voiceProfiles = VoiceProfile.breezePresets
            }
            saveVoiceProfiles()
        } else {
            self.voiceProfiles = VoiceProfile.breezePresets
            saveVoiceProfiles()
        }

        if let savedSelected = UserDefaults.standard.string(forKey: "DuoReader.SelectedVoiceProfileId"),
           voiceProfiles.contains(where: { $0.id == savedSelected }) {
            self.selectedProfileId = savedSelected
        } else {
            self.selectedProfileId = voiceProfiles.first?.id ?? "preset-breeze-storyteller"
        }

        if let data = try? Data(contentsOf: voicePackPrefsFileURL),
           let prefs = try? JSONDecoder().decode(VoicePackPreferences.self, from: data) {
            self.selectedOfflineMaleVoiceId = prefs.selectedOfflineMaleVoiceId
            self.removedOfflineVoiceIds = Set(prefs.removedVoiceIds)
            self.removedPackIds = Set(prefs.removedPackIds)
        }

        if let data = try? Data(contentsOf: tracksFileURL),
           let loaded = try? decoder.decode([ChapterAudioTrack].self, from: data) {
            var dict: [String: ChapterAudioTrack] = [:]
            for t in loaded {
                let fileURL = audioFileURL(for: t)
                if fm.fileExists(atPath: fileURL.path) {
                    dict[t.id] = t
                }
            }
            self.audioTracks = dict
        }
    }

    func saveBooks() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(books) {
            try? data.write(to: booksFileURL, options: .atomic)
        }
    }

    func saveBookSources() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(bookSources) {
            try? data.write(to: sourcesFileURL, options: .atomic)
        }
    }

    func saveVoiceProfiles() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(voiceProfiles) {
            try? data.write(to: profilesFileURL, options: .atomic)
        }
        UserDefaults.standard.set(selectedProfileId, forKey: "DuoReader.SelectedVoiceProfileId")
    }

    func saveVoicePackPrefs() {
        let prefs = VoicePackPreferences(
            selectedOfflineMaleVoiceId: selectedOfflineMaleVoiceId,
            removedVoiceIds: Array(removedOfflineVoiceIds),
            removedPackIds: Array(removedPackIds)
        )
        if let data = try? JSONEncoder().encode(prefs) {
            try? data.write(to: voicePackPrefsFileURL, options: .atomic)
        }
    }

    func saveAudioTracks() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let list = Array(audioTracks.values)
        if let data = try? encoder.encode(list) {
            try? data.write(to: tracksFileURL, options: .atomic)
        }
    }

    // MARK: - Offline Open-Source Chinese MALE Voice Packs Management

    var installedVoicePacks: [OfflineMaleVoicePack] {
        var packs: [OfflineMaleVoicePack] = []
        for p in OfflineMaleVoicePack.bundledPacks {
            if !removedPackIds.contains(p.id),
               LocalNeuralTTSEngine.shared.resolveModelDirectory(folderName: p.folderName) != nil {
                packs.append(p)
            }
        }
        for p in OfflineMaleVoicePack.downloadableCatalog {
            let dir = userTTSModelsDir.appendingPathComponent(p.folderName, isDirectory: true)
            if fm.fileExists(atPath: dir.path) {
                packs.append(p)
            }
        }
        return packs
    }

    var availableOfflineMaleVoices: [OfflineMaleVoice] {
        let activePackIds = Set(installedVoicePacks.map { $0.id })
        var all = OfflineMaleVoice.curatedMaleVoices
        if activePackIds.contains("pack-vits-aishell3") {
            all.append(contentsOf: OfflineMaleVoice.aishell3MaleVoices)
        }
        return all.filter { voice in
            activePackIds.contains(voice.packId) && !removedOfflineVoiceIds.contains(voice.id)
        }
    }

    var selectedOfflineMaleVoice: OfflineMaleVoice? {
        availableOfflineMaleVoices.first(where: { $0.id == selectedOfflineMaleVoiceId })
            ?? availableOfflineMaleVoices.first
    }

    func removeOfflineVoice(id: String) {
        removedOfflineVoiceIds.insert(id)
        if selectedOfflineMaleVoiceId == id {
            selectedOfflineMaleVoiceId = availableOfflineMaleVoices.first?.id ?? ""
        }
        saveVoicePackPrefs()
    }

    func removeOfflineVoicePack(packId: String) {
        LocalNeuralTTSEngine.shared.unloadModel()
        if let dlPack = OfflineMaleVoicePack.downloadableCatalog.first(where: { $0.id == packId }) {
            let dir = userTTSModelsDir.appendingPathComponent(dlPack.folderName, isDirectory: true)
            try? fm.removeItem(at: dir)
        } else {
            removedPackIds.insert(packId)
        }
        if !availableOfflineMaleVoices.contains(where: { $0.id == selectedOfflineMaleVoiceId }) {
            selectedOfflineMaleVoiceId = availableOfflineMaleVoices.first?.id ?? ""
        }
        saveVoicePackPrefs()
    }

    func restoreBundledVoicePacks() {
        removedPackIds.removeAll()
        removedOfflineVoiceIds.removeAll()
        if selectedOfflineMaleVoiceId.isEmpty {
            selectedOfflineMaleVoiceId = "kokoro_zm_009"
        }
        saveVoicePackPrefs()
    }

    var hasRemovedBundledPacksOrVoices: Bool {
        !removedPackIds.isEmpty || !removedOfflineVoiceIds.isEmpty
    }

    // MARK: - Starter Books Seeding (First Install Only)

    private func seedStarterBooksIfNeeded() {
        guard let url = Bundle.main.url(forResource: "StarterBooks", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let payloads = try? JSONDecoder().decode([StarterBookPayload].self, from: data) else {
            return
        }

        for payload in payloads {
            var metas: [ChapterMeta] = []
            var contents: [ChapterContent] = []
            for (idx, ch) in payload.chapters.enumerated() {
                let chId = String(format: "ch_%04d", idx + 1)
                let paras = Self.splitParagraphs(ch.content)
                let charCount = paras.reduce(0) { $0 + $1.count }
                metas.append(ChapterMeta(
                    id: chId,
                    index: idx,
                    title: ch.title,
                    sourceURL: payload.sourceURL,
                    characterCount: charCount,
                    isDownloaded: true
                ))
                contents.append(ChapterContent(
                    id: chId,
                    title: ch.title,
                    paragraphs: paras,
                    sourceURL: payload.sourceURL
                ))
            }
            let book = Book(
                id: payload.id,
                title: payload.title,
                author: payload.author,
                category: payload.category,
                summary: payload.summary,
                coverColorHex: payload.coverColorHex,
                coverAccentHex: payload.coverAccentHex,
                sourceURL: payload.sourceURL,
                sourceName: "维基文库公版精校",
                addedAt: Date(),
                lastReadAt: nil,
                isPinned: false,
                chapters: metas,
                currentChapterIndex: 0,
                currentCharOffset: 0,
                bookmarks: []
            )
            addBook(book, chapterContents: contents)
        }
    }

    // MARK: - Book CRUD, Batch Management & Deletion

    func addBook(_ book: Book, chapterContents: [ChapterContent]) {
        let bookDir = chaptersRootDir.appendingPathComponent(book.id, isDirectory: true)
        try? fm.createDirectory(at: bookDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        for content in chapterContents {
            let fileURL = bookDir.appendingPathComponent("\(content.id).json")
            if let data = try? encoder.encode(content) {
                try? data.write(to: fileURL, options: .atomic)
            }
            chapterCache["\(book.id)_\(content.id)"] = content
        }

        if let existingIdx = books.firstIndex(where: { $0.id == book.id }) {
            books[existingIdx] = book
        } else {
            books.insert(book, at: 0)
        }
        saveBooks()
    }

    func updateBook(_ book: Book) {
        if let idx = books.firstIndex(where: { $0.id == book.id }) {
            books[idx] = book
            saveBooks()
        }
    }

    func replaceChapter(bookId: String, chapterIndex: Int, meta: ChapterMeta, content: ChapterContent) {
        guard let bIdx = books.firstIndex(where: { $0.id == bookId }),
              books[bIdx].chapters.indices.contains(chapterIndex) else { return }
        let bookDir = chaptersRootDir.appendingPathComponent(bookId, isDirectory: true)
        try? fm.createDirectory(at: bookDir, withIntermediateDirectories: true)
        let fileURL = bookDir.appendingPathComponent("\(content.id).json")
        if let data = try? JSONEncoder().encode(content) {
            try? data.write(to: fileURL, options: .atomic)
        }
        chapterCache["\(bookId)_\(content.id)"] = content
        books[bIdx].chapters[chapterIndex] = meta
        saveBooks()
    }

    func replaceBookContentsPreservingUserState(bookId: String, parsed: ParsedBookResult) {
        guard let idx = books.firstIndex(where: { $0.id == bookId }) else {
            addBook(parsed.book, chapterContents: parsed.chapters)
            return
        }
        let existing = books[idx]
        let bookDir = chaptersRootDir.appendingPathComponent(bookId, isDirectory: true)
        try? fm.removeItem(at: bookDir)
        try? fm.createDirectory(at: bookDir, withIntermediateDirectories: true)
        for key in chapterCache.keys where key.hasPrefix("\(bookId)_") {
            chapterCache.removeValue(forKey: key)
        }

        let encoder = JSONEncoder()
        for content in parsed.chapters {
            let fileURL = bookDir.appendingPathComponent("\(content.id).json")
            if let data = try? encoder.encode(content) {
                try? data.write(to: fileURL, options: .atomic)
            }
            chapterCache["\(bookId)_\(content.id)"] = content
        }

        var updated = existing
        updated.title = parsed.book.title
        if !parsed.book.author.isEmpty && parsed.book.author != "网络作者" {
            updated.author = parsed.book.author
        }
        updated.chapters = parsed.book.chapters
        updated.currentChapterIndex = min(existing.currentChapterIndex, max(0, parsed.book.chapters.count - 1))
        updated.currentCharOffset = 0
        books[idx] = updated
        saveBooks()
    }

    func deleteBook(id: String) {
        books.removeAll { $0.id == id }
        let bookDir = chaptersRootDir.appendingPathComponent(id, isDirectory: true)
        try? fm.removeItem(at: bookDir)
        let audioDir = audiobooksDir.appendingPathComponent(id, isDirectory: true)
        try? fm.removeItem(at: audioDir)

        for key in audioTracks.keys where key.hasPrefix("\(id)_") {
            audioTracks.removeValue(forKey: key)
        }
        for key in chapterCache.keys where key.hasPrefix("\(id)_") {
            chapterCache.removeValue(forKey: key)
        }
        saveBooks()
        saveAudioTracks()
    }

    func deleteBooks(ids: Set<String>) {
        for id in ids {
            deleteBook(id: id)
        }
    }

    func deleteChapter(bookId: String, chapterId: String) {
        guard let bIdx = books.firstIndex(where: { $0.id == bookId }) else { return }
        books[bIdx].chapters.removeAll { $0.id == chapterId }
        for i in books[bIdx].chapters.indices {
            books[bIdx].chapters[i].index = i
        }
        if books[bIdx].currentChapterIndex >= books[bIdx].chapters.count {
            books[bIdx].currentChapterIndex = max(0, books[bIdx].chapters.count - 1)
            books[bIdx].currentCharOffset = 0
        }
        let chFile = chaptersRootDir.appendingPathComponent(bookId, isDirectory: true).appendingPathComponent("\(chapterId).json")
        try? fm.removeItem(at: chFile)
        chapterCache.removeValue(forKey: "\(bookId)_\(chapterId)")
        deleteAudioTrack(bookId: bookId, chapterId: chapterId)
        saveBooks()
    }

    func clearBookAudioTracks(bookId: String) {
        let audioDir = audiobooksDir.appendingPathComponent(bookId, isDirectory: true)
        try? fm.removeItem(at: audioDir)
        for key in audioTracks.keys where key.hasPrefix("\(bookId)_") {
            audioTracks.removeValue(forKey: key)
        }
        saveAudioTracks()
    }

    func deleteAllAudioTracks() {
        for track in audioTracks.values {
            try? fm.removeItem(at: audioFileURL(for: track))
        }
        audioTracks.removeAll()
        saveAudioTracks()
    }

    func togglePin(bookId: String) {
        guard let idx = books.firstIndex(where: { $0.id == bookId }) else { return }
        books[idx].isPinned.toggle()
        saveBooks()
    }

    func updateReadingProgress(bookId: String, chapterIndex: Int, charOffset: Int) {
        guard let idx = books.firstIndex(where: { $0.id == bookId }) else { return }
        books[idx].currentChapterIndex = max(0, min(chapterIndex, max(0, books[idx].chapters.count - 1)))
        books[idx].currentCharOffset = max(0, charOffset)
        books[idx].lastReadAt = Date()
        saveBooks()
    }

    func toggleBookmark(bookId: String, chapterIndex: Int, chapterTitle: String, charOffset: Int, excerpt: String) {
        guard let idx = books.firstIndex(where: { $0.id == bookId }) else { return }
        if let existing = books[idx].bookmarks.firstIndex(where: { $0.chapterIndex == chapterIndex && abs($0.charOffset - charOffset) < 120 }) {
            books[idx].bookmarks.remove(at: existing)
        } else {
            let cleanExcerpt = String(excerpt.prefix(80)).replacingOccurrences(of: "\n", with: " ")
            books[idx].bookmarks.insert(
                BookmarkItem(chapterIndex: chapterIndex, chapterTitle: chapterTitle, charOffset: charOffset, excerpt: cleanExcerpt),
                at: 0
            )
        }
        saveBooks()
    }

    func removeBookmark(bookId: String, bookmarkId: String) {
        guard let idx = books.firstIndex(where: { $0.id == bookId }) else { return }
        books[idx].bookmarks.removeAll { $0.id == bookmarkId }
        saveBooks()
    }

    func loadChapterContent(bookId: String, chapterId: String) -> ChapterContent? {
        let cacheKey = "\(bookId)_\(chapterId)"
        if let cached = chapterCache[cacheKey] {
            return cached
        }
        let fileURL = chaptersRootDir
            .appendingPathComponent(bookId, isDirectory: true)
            .appendingPathComponent("\(chapterId).json")
        guard let data = try? Data(contentsOf: fileURL),
              let content = try? JSONDecoder().decode(ChapterContent.self, from: data) else {
            return nil
        }
        chapterCache[cacheKey] = content
        return content
    }

    // MARK: - Categories & Sorting

    var allCategories: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for book in books {
            if !book.category.isEmpty && seen.insert(book.category).inserted {
                result.append(book.category)
            }
        }
        return result
    }

    var sortedBooks: [Book] {
        books.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            let dateA = a.lastReadAt ?? a.addedAt
            let dateB = b.lastReadAt ?? b.addedAt
            return dateA > dateB
        }
    }

    // MARK: - Voice Profiles, Reference Audios & Chapter Audio Tracks

    var activeVoiceProfile: VoiceProfile {
        voiceProfiles.first(where: { $0.id == selectedProfileId })
            ?? voiceProfiles.first
            ?? VoiceProfile.breezePresets[0]
    }

    func upsertVoiceProfile(_ profile: VoiceProfile) {
        if let idx = voiceProfiles.firstIndex(where: { $0.id == profile.id }) {
            voiceProfiles[idx] = profile
        } else {
            voiceProfiles.append(profile)
        }
        saveVoiceProfiles()
    }

    func deleteVoiceProfile(id: String) {
        voiceProfiles.removeAll { $0.id == id }
        if selectedProfileId == id {
            selectedProfileId = voiceProfiles.first?.id ?? ""
        }
        saveVoiceProfiles()
    }

    func selectVoiceProfile(id: String) {
        selectedProfileId = id
        UserDefaults.standard.set(id, forKey: "DuoReader.SelectedVoiceProfileId")
    }

    func importReferenceAudio(from sourceURL: URL) throws -> String {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        let ext = sourceURL.pathExtension.isEmpty ? "wav" : sourceURL.pathExtension.lowercased()
        let fileName = "ref_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).\(ext)"
        let dest = voiceRefsDir.appendingPathComponent(fileName)
        let data = try Data(contentsOf: sourceURL)
        try data.write(to: dest, options: .atomic)
        return fileName
    }

    func listReferenceAudioFilenames() -> [String] {
        (try? fm.contentsOfDirectory(atPath: voiceRefsDir.path))?.sorted() ?? []
    }

    func deleteReferenceAudio(filename: String) {
        try? fm.removeItem(at: voiceRefsDir.appendingPathComponent(filename))
        for i in voiceProfiles.indices where voiceProfiles[i].refAudioFilename == filename {
            voiceProfiles[i].refAudioFilename = nil
        }
        saveVoiceProfiles()
    }

    func referenceAudioURL(filename: String?) -> URL? {
        guard let filename, !filename.isEmpty else { return nil }
        let url = voiceRefsDir.appendingPathComponent(filename)
        return fm.fileExists(atPath: url.path) ? url : nil
    }

    func audioTrack(bookId: String, chapterId: String) -> ChapterAudioTrack? {
        audioTracks["\(bookId)_\(chapterId)"]
    }

    /// Returns true if a chapter already has a valid locally-cached audio track whose file exists on disk.
    func hasValidLocalAudioTrack(bookId: String, chapterId: String, requireBreeze: Bool = false) -> Bool {
        guard let track = audioTrack(bookId: bookId, chapterId: chapterId) else { return false }
        if requireBreeze && track.engine != .breezeRelay && track.engine != .breezeTTS {
            return false
        }
        return fm.fileExists(atPath: audioFileURL(for: track).path)
    }

    func audioFileURL(for track: ChapterAudioTrack) -> URL {
        audiobooksDir
            .appendingPathComponent(track.bookId, isDirectory: true)
            .appendingPathComponent(track.audioFileName)
    }

    func audioFileURL(bookId: String, audioFileName: String) -> URL {
        let dir = audiobooksDir.appendingPathComponent(bookId, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(audioFileName)
    }

    func registerAudioTrack(_ track: ChapterAudioTrack) {
        audioTracks[track.id] = track
        saveAudioTracks()
    }

    func deleteAudioTrack(bookId: String, chapterId: String) {
        let key = "\(bookId)_\(chapterId)"
        if let track = audioTracks.removeValue(forKey: key) {
            try? fm.removeItem(at: audioFileURL(for: track))
            saveAudioTracks()
        }
    }

    func tracksForBook(_ bookId: String) -> [ChapterAudioTrack] {
        audioTracks.values
            .filter { $0.bookId == bookId }
            .sorted { $0.chapterIndex < $1.chapterIndex }
    }

    var totalAudioCacheBytes: Int64 {
        audioTracks.values.reduce(0) { $0 + $1.fileSizeBytes }
    }

    // MARK: - Helpers

    nonisolated static func splitParagraphs(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}"))) }
            .filter { !$0.isEmpty }
    }

    nonisolated static func coverPalette(for title: String) -> (String, String) {
        let palettes: [(String, String)] = [
            ("#7A3E1D", "#E2B659"),
            ("#1F364D", "#D96B43"),
            ("#2E4A3E", "#C8A96A"),
            ("#4E2A3F", "#E6B89C"),
            ("#3A3552", "#D49A6A"),
            ("#5A3A28", "#D98A4E"),
            ("#243B4A", "#7EBDC2"),
            ("#632626", "#E0A458")
        ]
        let hash = abs(title.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        return palettes[hash % palettes.count]
    }
}
