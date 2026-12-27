import Foundation
import AVFoundation
import MediaPlayer
import Observation

enum ActivePlaybackSource: Equatable {
    case none
    case aiTrack(profileName: String, engine: VoiceEngineKind)
    case offlineNeuralMale(voiceName: String, styleTag: String)

    var badgeTitle: String {
        switch self {
        case .none: return "未播放"
        case .aiTrack(let name, _): return name
        case .offlineNeuralMale(let name, let tag): return "\(tag) · \(name)"
        }
    }

    var isAI: Bool {
        if case .aiTrack = self { return true }
        return false
    }
}

enum PlayerEnginePreference: String, CaseIterable, Identifiable {
    case autoPreferBreeze = "智能优先 Breeze"
    case forceKokoro = "强制 Kokoro 男声"
    case forcePiper = "强制 Piper 极速"

    var id: String { rawValue }
}

/// Core Audio pitch-preserved high-speed player built on AVAudioEngine + AVAudioUnitTimePitch.
/// Unlike AVAudioPlayer (which Apple caps at 2.0x), AVAudioUnitTimePitch supports crisp,
/// pitch-preserved real-time playback from 0.5x up to 3.0x on both M4A (Breeze) and WAV (Kokoro/Piper)!
@MainActor
private final class HighSpeedAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()

    private var currentFile: AVAudioFile?
    private var connectedFormat: AVAudioFormat?
    private var seekFrameOffset: AVAudioFramePosition = 0
    private var savedPauseTime: TimeInterval = 0
    private var playbackToken: Int = 0
    private var isNodePlaying: Bool = false
    nonisolated(unsafe) private var configObserver: NSObjectProtocol?

    var onFinished: (() -> Void)?

    var rate: Float = 1.0 {
        didSet {
            let clamped = max(0.5, min(3.0, rate))
            timePitch.rate = clamped
            timePitch.pitch = 0.0
        }
    }

    var duration: TimeInterval {
        guard let file = currentFile else { return 0 }
        let sr = file.processingFormat.sampleRate
        return sr > 0 ? Double(file.length) / sr : 0
    }

    var currentTime: TimeInterval {
        guard let file = currentFile else { return 0 }
        let sr = file.processingFormat.sampleRate
        guard sr > 0 else { return 0 }
        if isNodePlaying,
           let nodeTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
            let frame = seekFrameOffset + playerTime.sampleTime
            return max(0, min(duration, Double(frame) / sr))
        }
        return max(0, min(duration, savedPauseTime))
    }

    init() {
        engine.attach(playerNode)
        engine.attach(timePitch)
        timePitch.rate = 1.0
        timePitch.pitch = 0.0

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleConfigurationChange()
            }
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func loadAndPlay(url: URL, startTime: TimeInterval = 0, rate: Float) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate > 0 else {
            throw NSError(domain: "HighSpeedAudioPlayer", code: -1, userInfo: [NSLocalizedDescriptionKey: "音频文件为空"])
        }

        playbackToken += 1
        playerNode.stop()
        isNodePlaying = false

        if connectedFormat == nil || connectedFormat != format {
            if engine.isRunning {
                engine.stop()
            }
            engine.disconnectNodeOutput(playerNode)
            engine.disconnectNodeOutput(timePitch)
            engine.connect(playerNode, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
            connectedFormat = format
        }

        self.currentFile = file
        self.rate = rate
        try scheduleAndPlay(file: file, fromTime: startTime)
    }

    func seek(to time: TimeInterval, autoResume: Bool) {
        guard let file = currentFile else { return }
        let clamped = max(0, min(duration, time))
        savedPauseTime = clamped
        if autoResume {
            try? scheduleAndPlay(file: file, fromTime: clamped)
        } else {
            playbackToken += 1
            playerNode.stop()
            isNodePlaying = false
            seekFrameOffset = AVAudioFramePosition(clamped * file.processingFormat.sampleRate)
        }
    }

    func pause() {
        savedPauseTime = currentTime
        isNodePlaying = false
        playerNode.pause()
    }

    func resume() {
        guard let file = currentFile else { return }
        if !engine.isRunning {
            try? engine.start()
        }
        timePitch.rate = max(0.5, min(3.0, rate))
        if playerNode.isPlaying {
            isNodePlaying = true
            return
        }
        // If engine was interrupted or stopped externally, reschedule seamlessly from savedPauseTime
        if playerNode.lastRenderTime == nil {
            try? scheduleAndPlay(file: file, fromTime: savedPauseTime)
        } else {
            playerNode.play()
            isNodePlaying = true
        }
    }

    func stop() {
        playbackToken += 1
        isNodePlaying = false
        savedPauseTime = 0
        seekFrameOffset = 0
        playerNode.stop()
        currentFile = nil
    }

    private func scheduleAndPlay(file: AVAudioFile, fromTime: TimeInterval) throws {
        let sr = file.processingFormat.sampleRate
        let startFrame = max(0, min(file.length - 1, AVAudioFramePosition(fromTime * sr)))
        let remaining = AVAudioFrameCount(max(1, file.length - startFrame))

        playbackToken += 1
        let myToken = playbackToken
        playerNode.stop()
        seekFrameOffset = startFrame
        savedPauseTime = Double(startFrame) / sr

        playerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: remaining,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackToken == myToken, self.isNodePlaying else { return }
                self.isNodePlaying = false
                self.savedPauseTime = self.duration
                self.onFinished?()
            }
        }

        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        timePitch.rate = max(0.5, min(3.0, rate))
        playerNode.play()
        isNodePlaying = true
    }

    private func handleConfigurationChange() {
        guard let file = currentFile else { return }
        let wasPlaying = isNodePlaying
        let pos = currentTime
        connectedFormat = nil
        if wasPlaying {
            try? loadAndPlay(url: file.url, startTime: pos, rate: rate)
        }
    }
}

/// Unified Audiobook Player:
/// 1. Plays cached Windows Breeze / Relay / Offline synthesized chapter audio tracks (WAV/M4A) with timeline sync
/// 2. Live pre-buffered offline neural synthesis using bundled GitHub open-source Chinese MALE models (Kokoro v1.1-zh / Piper Chaowen)
/// 3. Supports true real-time pitch-preserved playback speed up to 3.0x (0.65x ~ 3.0x)
/// 4. Automatically converts playback text & read-along display to Simplified Chinese!
/// 5. Cross-chapter look-ahead pre-buffering for gapless background & foreground auto-next-chapter!
@Observable
@MainActor
final class AudioPlayerEngine: NSObject {
    var isPlaying: Bool = false
    var isPaused: Bool = false
    var isBufferingOfflineVoice: Bool = false
    var lastError: String?

    var currentBookId: String?
    var currentBookTitle: String = ""
    var currentChapterIndex: Int = 0
    var currentChapterTitle: String = ""
    var currentParagraphIndex: Int = 0
    var totalParagraphs: Int = 0
    var currentParagraphsSnapshot: [String] = []

    var autoPlayNextChapter: Bool = true
    var enginePreference: PlayerEnginePreference = .autoPreferBreeze

    var playbackSource: ActivePlaybackSource = .none
    var playbackRate: Float = 1.0 {
        didSet {
            let clamped = max(0.5, min(3.0, playbackRate))
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            highSpeedPlayer.rate = clamped
            updateNowPlayingInfo()
        }
    }

    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0

    var sleepTimerOption: SleepTimerOption = .off
    var sleepTimerRemaining: TimeInterval?

    var currentSpokenText: String {
        currentParagraphsSnapshot[safe: currentParagraphIndex] ?? ""
    }

    var isActiveSession: Bool {
        currentBookId != nil && (isPlaying || isPaused || isBufferingOfflineVoice)
    }

    var onChapterAutoAdvanced: ((String, Int) -> Void)?

    private let highSpeedPlayer = HighSpeedAudioPlayer()
    private var previewPlayer: AVAudioPlayer?
    private var progressTimer: Timer?
    private var sleepTimer: Timer?
    private var interruptionObserver: NSObjectProtocol?
    private var tempChunkFlip = false

    private weak var libraryStore: LibraryStore?
    private var activeTrack: ChapterAudioTrack?
    private var activeParagraphs: [String] = []

    // Offline neural streaming state with intra-chapter & cross-chapter look-ahead pre-buffering!
    private var isLiveNeuralMode: Bool = false
    private var activeOfflineVoice: OfflineMaleVoice?
    private var neuralCursor: Int = 0
    private var neuralSessionToken: UUID = UUID()
    private var currentSynthTask: Task<Void, Never>?
    private var prefetchTask: Task<Data?, Never>?
    private var prefetchedParagraphIndex: Int?
    private var prefetchedWAVData: Data?

    // Cross-chapter prefetch cache so auto-next-chapter has 0ms gap even when locked!
    private var nextChapterPrefetchTask: Task<Data?, Never>?
    private var nextChapterPrefetchKey: String?
    private var nextChapterPrefetchWAV: Data?

    override init() {
        super.init()
        configureRemoteCommands()
        highSpeedPlayer.onFinished = { [weak self] in
            Task { @MainActor in
                self?.handleAudioSegmentFinished()
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let userInfo = note.userInfo,
                  let typeVal = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            let optionsVal = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                if type == .began {
                    if self.isPlaying { self.pause() }
                } else if type == .ended {
                    let opts = AVAudioSession.InterruptionOptions(rawValue: optionsVal)
                    if opts.contains(.shouldResume) && self.isPaused {
                        self.resume()
                    }
                }
            }
        }
    }

    func attachStore(_ store: LibraryStore) {
        self.libraryStore = store
    }

    nonisolated static func toSimplified(_ text: String) -> String {
        text.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? text
    }

    // MARK: - Start Playback

    func playChapter(
        book: Book,
        chapterIndex: Int,
        startParagraph: Int = 0,
        forceOfflineMaleVoice: Bool = false,
        overrideVoice: OfflineMaleVoice? = nil
    ) {
        guard let store = libraryStore,
              let meta = book.chapters[safe: chapterIndex],
              let content = store.loadChapterContent(bookId: book.id, chapterId: meta.id) else {
            return
        }

        // Preserve cross-chapter prefetched WAV if it matches this exact target chapter & paragraph 0!
        let targetPrefetchKey = "\(book.id)_\(chapterIndex)"
        let readyNextChapterWAV = (startParagraph == 0 && nextChapterPrefetchKey == targetPrefetchKey) ? nextChapterPrefetchWAV : nil

        stopInternal(clearMetadata: false)
        configureAudioSession()

        // Always normalize listening titles & paragraphs to Simplified Chinese for crisp read-along & Mandarin TTS!
        let simplifiedParas = content.paragraphs.map { Self.toSimplified($0) }

        self.lastError = nil
        self.currentBookId = book.id
        self.currentBookTitle = Self.toSimplified(book.title)
        self.currentChapterIndex = chapterIndex
        self.currentChapterTitle = Self.toSimplified(meta.title)
        self.activeParagraphs = simplifiedParas
        self.currentParagraphsSnapshot = simplifiedParas
        self.totalParagraphs = simplifiedParas.count
        self.currentParagraphIndex = max(0, min(startParagraph, max(0, simplifiedParas.count - 1)))

        // Persist book reading position immediately
        store.updateReadingProgress(bookId: book.id, chapterIndex: chapterIndex, charOffset: 0)

        let shouldUseBreezeTrack = !forceOfflineMaleVoice && overrideVoice == nil && enginePreference == .autoPreferBreeze
        if shouldUseBreezeTrack, let track = store.audioTrack(bookId: book.id, chapterId: meta.id) {
            let fileURL = store.audioFileURL(for: track)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                startCachedTrackPlayback(track: track, fileURL: fileURL, startParagraph: self.currentParagraphIndex)
                return
            }
        }

        let resolvedVoice: OfflineMaleVoice?
        if let overrideVoice {
            resolvedVoice = overrideVoice
        } else {
            switch enginePreference {
            case .forcePiper:
                resolvedVoice = store.availableOfflineMaleVoices.first(where: { $0.architecture == .piperChaowen }) ?? store.selectedOfflineMaleVoice
            case .forceKokoro:
                resolvedVoice = store.availableOfflineMaleVoices.first(where: { $0.id == store.selectedOfflineMaleVoiceId && $0.architecture == .kokoroV11Zh })
                    ?? store.availableOfflineMaleVoices.first(where: { $0.architecture == .kokoroV11Zh })
                    ?? store.selectedOfflineMaleVoice
            case .autoPreferBreeze:
                resolvedVoice = store.selectedOfflineMaleVoice
            }
        }

        guard let maleVoice = resolvedVoice else {
            self.lastError = "未启用任何离线男声语音包，请在「AI 配音 → 开源离线男声」中恢复语音包。"
            return
        }

        if let readyNextChapterWAV {
            self.prefetchedParagraphIndex = 0
            self.prefetchedWAVData = readyNextChapterWAV
        }
        startLiveOfflineNeuralPlayback(voice: maleVoice, fromParagraph: self.currentParagraphIndex)
    }

    // MARK: - Live Voice & Engine Switching Mid-Chapter

    func switchOfflineMaleVoice(_ voice: OfflineMaleVoice) {
        guard let store = libraryStore else { return }
        store.selectedOfflineMaleVoiceId = voice.id
        if voice.architecture == .piperChaowen {
            enginePreference = .forcePiper
        } else if enginePreference == .forcePiper {
            enginePreference = .autoPreferBreeze
        }

        guard let bookId = currentBookId,
              let book = store.books.first(where: { $0.id == bookId }) else { return }
        let resumePara = currentParagraphIndex
        playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: resumePara, forceOfflineMaleVoice: true, overrideVoice: voice)
    }

    func switchEnginePreference(_ pref: PlayerEnginePreference) {
        enginePreference = pref
        guard let store = libraryStore,
              let bookId = currentBookId,
              let book = store.books.first(where: { $0.id == bookId }) else { return }
        playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: currentParagraphIndex)
    }

    func jumpToParagraph(_ paragraphIndex: Int) {
        guard !activeParagraphs.isEmpty else { return }
        let target = max(0, min(activeParagraphs.count - 1, paragraphIndex))
        if !isLiveNeuralMode, let track = activeTrack {
            if let seg = track.segments.first(where: { $0.paragraphIndex >= target }) {
                highSpeedPlayer.seek(to: seg.startTime, autoResume: true)
                currentTime = seg.startTime
                currentParagraphIndex = seg.paragraphIndex
                isPlaying = true
                isPaused = false
                startProgressPolling()
                updateNowPlayingInfo()
            }
        } else if isLiveNeuralMode {
            highSpeedPlayer.stop()
            currentSynthTask?.cancel()
            clearPrefetch()
            neuralCursor = target
            currentParagraphIndex = target
            isPlaying = true
            isPaused = false
            neuralSessionToken = UUID()
            playNeuralParagraph(at: target, token: neuralSessionToken)
        }
    }

    private func startCachedTrackPlayback(track: ChapterAudioTrack, fileURL: URL, startParagraph: Int) {
        do {
            let startSec = track.segments.first(where: { $0.paragraphIndex >= startParagraph })?.startTime ?? 0
            try highSpeedPlayer.loadAndPlay(url: fileURL, startTime: startSec, rate: playbackRate)

            self.isLiveNeuralMode = false
            self.activeTrack = track
            self.duration = highSpeedPlayer.duration
            self.currentTime = startSec
            self.playbackSource = .aiTrack(profileName: track.profileName, engine: track.engine)
            self.isPlaying = true
            self.isPaused = false
            self.isBufferingOfflineVoice = false

            startProgressPolling()
            updateNowPlayingInfo()
        } catch {
            if let voice = libraryStore?.selectedOfflineMaleVoice {
                startLiveOfflineNeuralPlayback(voice: voice, fromParagraph: startParagraph)
            } else {
                lastError = "音频播放失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Live Pre-Buffered Offline Neural Male Playback (True 0.5x ~ 3.0x Real-Time Speed!)

    private func startLiveOfflineNeuralPlayback(voice: OfflineMaleVoice, fromParagraph index: Int) {
        guard !activeParagraphs.isEmpty else { return }
        let safeIdx = max(0, min(index, activeParagraphs.count - 1))
        self.isLiveNeuralMode = true
        self.activeOfflineVoice = voice
        self.activeTrack = nil
        self.neuralCursor = safeIdx
        self.currentParagraphIndex = safeIdx
        self.duration = 0
        self.currentTime = 0
        self.playbackSource = .offlineNeuralMale(voiceName: voice.displayName, styleTag: voice.styleTag)
        self.isPlaying = true
        self.isPaused = false
        self.neuralSessionToken = UUID()
        playNeuralParagraph(at: safeIdx, token: neuralSessionToken)
        updateNowPlayingInfo()
    }

    private func playNeuralParagraph(at index: Int, token: UUID) {
        guard token == neuralSessionToken else { return }
        guard index < activeParagraphs.count else {
            handleChapterFinished()
            return
        }
        guard let voice = activeOfflineVoice else { return }

        neuralCursor = index
        currentParagraphIndex = index

        let text = activeParagraphs[index].trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            playNeuralParagraph(at: index + 1, token: token)
            return
        }

        if prefetchedParagraphIndex == index, let readyWAV = prefetchedWAVData {
            clearPrefetch()
            playWAVChunkAndPrefetchNext(wavData: readyWAV, currentIndex: index, token: token)
            return
        }

        isBufferingOfflineVoice = true
        let activePrefetch = (prefetchedParagraphIndex == index) ? prefetchTask : nil
        clearPrefetch()

        currentSynthTask?.cancel()
        currentSynthTask = Task { [weak self] in
            guard let self else { return }
            do {
                let wavData: Data
                if let activePrefetch, let awaited = await activePrefetch.value {
                    wavData = awaited
                } else {
                    let result = try await LocalNeuralTTSEngine.shared.synthesizeParagraphWAV(
                        text: text,
                        voice: voice,
                        speed: 1.0
                    )
                    wavData = result.wavData
                }
                guard !Task.isCancelled, self.neuralSessionToken == token, self.isPlaying else { return }
                self.isBufferingOfflineVoice = false
                self.playWAVChunkAndPrefetchNext(wavData: wavData, currentIndex: index, token: token)
            } catch {
                guard !Task.isCancelled, self.neuralSessionToken == token else { return }
                self.isBufferingOfflineVoice = false
                self.isPlaying = false
                self.lastError = error.localizedDescription
            }
        }
    }

    private func playWAVChunkAndPrefetchNext(wavData: Data, currentIndex: Int, token: UUID) {
        guard token == neuralSessionToken, isPlaying else { return }
        do {
            // Write to alternating tiny temp file so AVAudioEngine plays at true 0.5x~3.0x pitch-preserved speed!
            tempChunkFlip.toggle()
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(tempChunkFlip ? "duoreader_live_a.wav" : "duoreader_live_b.wav")
            try wavData.write(to: tmpURL, options: .atomic)
            try highSpeedPlayer.loadAndPlay(url: tmpURL, startTime: 0, rate: playbackRate)
            updateNowPlayingInfo()

            let nextIdx = currentIndex + 1
            if nextIdx < activeParagraphs.count, let voice = activeOfflineVoice {
                let nextText = activeParagraphs[nextIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                if !nextText.isEmpty {
                    prefetchedParagraphIndex = nextIdx
                    prefetchedWAVData = nil
                    prefetchTask = Task {
                        guard let res = try? await LocalNeuralTTSEngine.shared.synthesizeParagraphWAV(
                            text: nextText,
                            voice: voice,
                            speed: 1.0
                        ) else { return nil }
                        await MainActor.run {
                            if self.neuralSessionToken == token && self.prefetchedParagraphIndex == nextIdx {
                                self.prefetchedWAVData = res.wavData
                            }
                        }
                        return res.wavData
                    }
                }
            } else if autoPlayNextChapter, let voice = activeOfflineVoice {
                prefetchFirstParagraphOfNextChapter(voice: voice, token: token)
            }
        } catch {
            playNeuralParagraph(at: currentIndex + 1, token: token)
        }
    }

    private func prefetchFirstParagraphOfNextChapter(voice: OfflineMaleVoice, token: UUID) {
        guard let store = libraryStore,
              let bookId = currentBookId,
              let book = store.books.first(where: { $0.id == bookId }),
              let nextMeta = book.chapters[safe: currentChapterIndex + 1],
              let nextContent = store.loadChapterContent(bookId: bookId, chapterId: nextMeta.id),
              let firstParaRaw = nextContent.paragraphs.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return
        }

        let firstPara = Self.toSimplified(firstParaRaw)
        let key = "\(bookId)_\(currentChapterIndex + 1)"
        nextChapterPrefetchTask?.cancel()
        nextChapterPrefetchKey = key
        nextChapterPrefetchWAV = nil
        nextChapterPrefetchTask = Task {
            guard let res = try? await LocalNeuralTTSEngine.shared.synthesizeParagraphWAV(
                text: firstPara,
                voice: voice,
                speed: 1.0
            ) else { return nil }
            await MainActor.run {
                if self.nextChapterPrefetchKey == key {
                    self.nextChapterPrefetchWAV = res.wavData
                }
            }
            return res.wavData
        }
    }

    private func clearPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedParagraphIndex = nil
        prefetchedWAVData = nil
    }

    // MARK: - Audition

    func auditionOfflineMaleVoice(_ voice: OfflineMaleVoice) async throws {
        configureAudioSession()
        let sampleText = "滚滚长江东逝水，浪花淘尽英雄。你好，我是折卷开源离线男声，祝你阅读愉快。"
        let res = try await LocalNeuralTTSEngine.shared.synthesizeParagraphWAV(text: sampleText, voice: voice, speed: 1.0)
        playPreviewWAV(res.wavData)
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else if isPaused {
            resume()
        }
    }

    func pause() {
        highSpeedPlayer.pause()
        isPlaying = false
        isPaused = true
        isBufferingOfflineVoice = false
        updateNowPlayingInfo()
    }

    func resume() {
        configureAudioSession()
        if !isLiveNeuralMode && activeTrack != nil {
            highSpeedPlayer.rate = playbackRate
            highSpeedPlayer.resume()
            isPlaying = true
            isPaused = false
            startProgressPolling()
            updateNowPlayingInfo()
            return
        }
        if isLiveNeuralMode {
            if highSpeedPlayer.duration > 0 && highSpeedPlayer.currentTime < highSpeedPlayer.duration - 0.05 {
                highSpeedPlayer.rate = playbackRate
                highSpeedPlayer.resume()
                isPlaying = true
                isPaused = false
                updateNowPlayingInfo()
            } else if !activeParagraphs.isEmpty {
                isPlaying = true
                isPaused = false
                neuralSessionToken = UUID()
                playNeuralParagraph(at: neuralCursor, token: neuralSessionToken)
                updateNowPlayingInfo()
            }
        }
    }

    func stop() {
        stopInternal(clearMetadata: true)
        cancelSleepTimer()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func seek(to time: TimeInterval) {
        guard !isLiveNeuralMode, activeTrack != nil else { return }
        let clamped = max(0, min(duration, time))
        highSpeedPlayer.seek(to: clamped, autoResume: isPlaying)
        currentTime = clamped
        syncParagraphFromTrackTime(clamped)
        updateNowPlayingInfo()
    }

    func skipParagraph(delta: Int) {
        guard !activeParagraphs.isEmpty else { return }
        let target = currentParagraphIndex + delta
        if target < 0 {
            previousChapter()
        } else if target >= activeParagraphs.count {
            nextChapter()
        } else {
            jumpToParagraph(target)
        }
    }

    func nextChapter() {
        guard let store = libraryStore,
              let bookId = currentBookId,
              let book = store.books.first(where: { $0.id == bookId }),
              currentChapterIndex + 1 < book.chapters.count else { return }
        let nextIdx = currentChapterIndex + 1
        playChapter(book: book, chapterIndex: nextIdx, startParagraph: 0)
        onChapterAutoAdvanced?(bookId, nextIdx)
    }

    func previousChapter() {
        guard let store = libraryStore,
              let bookId = currentBookId,
              let book = store.books.first(where: { $0.id == bookId }),
              currentChapterIndex > 0 else { return }
        let prevIdx = currentChapterIndex - 1
        playChapter(book: book, chapterIndex: prevIdx, startParagraph: 0)
        onChapterAutoAdvanced?(bookId, prevIdx)
    }

    func playPreviewWAV(_ data: Data) {
        configureAudioSession()
        previewPlayer?.stop()
        if let player = try? AVAudioPlayer(data: data) {
            previewPlayer = player
            player.play()
        }
    }

    // MARK: - Sleep Timer

    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerOption = option

        switch option {
        case .off, .endOfChapter:
            sleepTimerRemaining = nil
        default:
            sleepTimerRemaining = TimeInterval(option.rawValue * 60)
            sleepTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if let rem = self.sleepTimerRemaining {
                        if rem <= 1 {
                            self.pause()
                            self.cancelSleepTimer()
                        } else {
                            self.sleepTimerRemaining = rem - 1
                        }
                    }
                }
            }
        }
    }

    func cancelSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerOption = .off
        sleepTimerRemaining = nil
    }

    // MARK: - Private Helpers

    private func handleAudioSegmentFinished() {
        guard isPlaying else { return }
        if isLiveNeuralMode {
            let token = neuralSessionToken
            playNeuralParagraph(at: neuralCursor + 1, token: token)
        } else {
            handleChapterFinished()
        }
    }

    private func stopInternal(clearMetadata: Bool) {
        neuralSessionToken = UUID()
        currentSynthTask?.cancel()
        currentSynthTask = nil
        clearPrefetch()
        nextChapterPrefetchTask?.cancel()
        nextChapterPrefetchTask = nil
        nextChapterPrefetchKey = nil
        nextChapterPrefetchWAV = nil
        progressTimer?.invalidate()
        progressTimer = nil
        highSpeedPlayer.stop()
        activeTrack = nil
        isLiveNeuralMode = false
        isPlaying = false
        isPaused = false
        isBufferingOfflineVoice = false
        currentTime = 0
        duration = 0
        if clearMetadata {
            currentBookId = nil
            currentBookTitle = ""
            currentChapterTitle = ""
            playbackSource = .none
            activeParagraphs = []
            currentParagraphsSnapshot = []
        }
    }

    private func startProgressPolling() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isLiveNeuralMode, self.activeTrack != nil else { return }
                let nowT = self.highSpeedPlayer.currentTime
                self.currentTime = nowT
                self.duration = self.highSpeedPlayer.duration
                self.syncParagraphFromTrackTime(nowT)
            }
        }
    }

    private func syncParagraphFromTrackTime(_ time: TimeInterval) {
        guard let track = activeTrack, !track.segments.isEmpty else { return }
        if let seg = track.segments.last(where: { $0.startTime <= time }) {
            if currentParagraphIndex != seg.paragraphIndex {
                currentParagraphIndex = seg.paragraphIndex
            }
        }
    }

    private func handleChapterFinished() {
        if sleepTimerOption == .endOfChapter {
            cancelSleepTimer()
            pause()
            return
        }
        guard autoPlayNextChapter,
              let store = libraryStore,
              let bookId = currentBookId,
              let book = store.books.first(where: { $0.id == bookId }),
              currentChapterIndex + 1 < book.chapters.count else {
            isPlaying = false
            isPaused = false
            return
        }
        let nextIdx = currentChapterIndex + 1
        playChapter(book: book, chapterIndex: nextIdx, startParagraph: 0)
        onChapterAutoAdvanced?(bookId, nextIdx)
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP, .allowAirPlay])
        try? session.setActive(true)
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextChapter() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousChapter() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: posEvent.positionTime) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentChapterTitle,
            MPMediaItemPropertyAlbumTitle: currentBookTitle,
            MPMediaItemPropertyArtist: playbackSource.badgeTitle,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
