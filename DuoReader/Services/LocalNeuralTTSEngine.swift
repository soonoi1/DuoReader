import Foundation
import SherpaOnnx

enum LocalNeuralTTSError: LocalizedError {
    case modelFilesMissing(String)
    case engineInitFailed(String)
    case synthesisFailed

    var errorDescription: String? {
        switch self {
        case .modelFilesMissing(let name):
            return "离线语音包「\(name)」文件不存在或已被删除，请在「AI 配音 → 离线男声包」中恢复或重新下载。"
        case .engineInitFailed(let detail):
            return "初始化开源语音引擎失败：\(detail)"
        case .synthesisFailed:
            return "离线语音合成未生成音频数据。"
        }
    }
}

/// On-device open-source Chinese MALE neural TTS engine powered by sherpa-onnx (Kokoro v1.1-zh + Piper Chaowen + optional AISHELL-3)
/// Zero iOS system AVSpeechSynthesizer usage!
final class LocalNeuralTTSEngine: @unchecked Sendable {
    static let shared = LocalNeuralTTSEngine()

    private let synthQueue = DispatchQueue(label: "org.example.duoreader.sherpa-tts", qos: .userInitiated)
    private var loadedArchitecture: OfflineTTSModelArchitecture?
    private var loadedFolderPath: String?
    private var ttsWrapper: SherpaOnnxOfflineTtsWrapper?

    private init() {}

    func unloadModel() {
        synthQueue.sync {
            ttsWrapper = nil
            loadedArchitecture = nil
            loadedFolderPath = nil
        }
    }

    /// Resolve folder path in Documents/TTSModels first (user-downloaded), then Bundle.main/TTSModels (bundled)
    func resolveModelDirectory(folderName: String) -> URL? {
        let fm = FileManager.default
        let docsModel = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TTSModels", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        if fm.fileExists(atPath: docsModel.path) {
            return docsModel
        }
        if let bundleRoot = Bundle.main.url(forResource: "TTSModels", withExtension: nil) {
            let bundled = bundleRoot.appendingPathComponent(folderName, isDirectory: true)
            if fm.fileExists(atPath: bundled.path) {
                return bundled
            }
        }
        return nil
    }

    func synthesizeParagraphWAV(
        text: String,
        voice: OfflineMaleVoice,
        speed: Float = 1.0
    ) async throws -> (wavData: Data, sampleRate: Int, duration: TimeInterval) {
        let cleaned = Self.sanitizeTextForChineseTTS(text)
        guard !cleaned.isEmpty else {
            let silence = Data(repeating: 0, count: 24000 / 5 * 2)
            let wav = BreezeTTSClient.wrapPCMAsWAV(pcmData: silence, sampleRate: 24000, channels: 1, bitsPerSample: 16)
            return (wav, 24000, 0.2)
        }

        return try await withCheckedThrowingContinuation { continuation in
            synthQueue.async {
                do {
                    let wrapper = try self.ensureLoaded(architecture: voice.architecture)
                    let clampedSpeed = max(0.55, min(2.0, speed))
                    var genConfig = SherpaOnnxGenerationConfigSwift()
                    genConfig.sid = voice.speakerId
                    genConfig.speed = clampedSpeed
                    genConfig.silenceScale = 0.2

                    let audio = wrapper.generateWithConfig(text: cleaned, config: genConfig, callback: nil, arg: nil)
                    let samples = audio.samples
                    let rate = Int(audio.sampleRate)
                    guard !samples.isEmpty, rate > 0 else {
                        throw LocalNeuralTTSError.synthesisFailed
                    }

                    let pcm = Self.floatSamplesToInt16PCM(samples)
                    let wav = BreezeTTSClient.wrapPCMAsWAV(pcmData: pcm, sampleRate: rate, channels: 1, bitsPerSample: 16)
                    let duration = Double(samples.count) / Double(rate)
                    continuation.resume(returning: (wav, rate, duration))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Batch synthesize an entire chapter completely offline on iPhone using the selected open-source male model
    func synthesizeChapterOffline(
        bookId: String,
        chapterIndex: Int,
        chapter: ChapterContent,
        voice: OfflineMaleVoice,
        speed: Float = 1.0,
        outputFileURL: URL,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> ChapterAudioTrack {
        let paragraphs = chapter.paragraphs
        let total = max(1, paragraphs.count)
        var stitchedPCM = Data()
        var sampleRate = 24000
        var currentTime: TimeInterval = 0
        var segments: [AudioTimelineSegment] = []

        for (idx, para) in paragraphs.enumerated() {
            try Task.checkCancellation()
            onProgress(idx, total)

            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let segStart = currentTime
            let chunks = BreezeTTSClient.splitLongParagraph(trimmed, maxLength: 130)
            for chunk in chunks {
                try Task.checkCancellation()
                let res = try await synthesizeParagraphWAV(text: chunk, voice: voice, speed: speed)
                if stitchedPCM.isEmpty {
                    sampleRate = res.sampleRate
                }
                // Strip 44-byte WAV header to append raw PCM
                if res.wavData.count > 44 {
                    let pcmSlice = res.wavData.dropFirst(44)
                    stitchedPCM.append(pcmSlice)
                    currentTime += Double(pcmSlice.count) / Double(sampleRate * 2)
                }
            }

            segments.append(AudioTimelineSegment(
                paragraphIndex: idx,
                startTime: segStart,
                endTime: currentTime,
                textPreview: String(trimmed.prefix(40))
            ))

            if idx + 1 < paragraphs.count {
                let silenceBytes = Data(repeating: 0, count: (sampleRate * 260 / 1000) * 2)
                stitchedPCM.append(silenceBytes)
                currentTime += Double(silenceBytes.count) / Double(sampleRate * 2)
            }
        }

        onProgress(total, total)
        guard !stitchedPCM.isEmpty else { throw LocalNeuralTTSError.synthesisFailed }

        let wav = BreezeTTSClient.wrapPCMAsWAV(pcmData: stitchedPCM, sampleRate: sampleRate, channels: 1, bitsPerSample: 16)
        try wav.write(to: outputFileURL, options: .atomic)

        return ChapterAudioTrack(
            bookId: bookId,
            chapterId: chapter.id,
            chapterIndex: chapterIndex,
            chapterTitle: chapter.title,
            profileName: "离线男声 · \(voice.displayName)",
            engine: .localOpenSourceMale,
            audioFileName: outputFileURL.lastPathComponent,
            duration: currentTime,
            fileSizeBytes: Int64(wav.count),
            createdAt: Date(),
            segments: segments
        )
    }

    // MARK: - Private Model Loader

    private func ensureLoaded(architecture: OfflineTTSModelArchitecture) throws -> SherpaOnnxOfflineTtsWrapper {
        let folderName: String
        switch architecture {
        case .kokoroV11Zh: folderName = "kokoro-v1_1-zh"
        case .piperChaowen: folderName = "piper-chaowen"
        case .vitsAishell3: folderName = "vits-icefall-zh-aishell3"
        }

        guard let dir = resolveModelDirectory(folderName: folderName) else {
            throw LocalNeuralTTSError.modelFilesMissing(folderName)
        }

        if loadedArchitecture == architecture, loadedFolderPath == dir.path, let existing = ttsWrapper {
            return existing
        }

        // Release previous model before loading the new one to keep iPhone RAM low
        ttsWrapper = nil
        loadedArchitecture = nil
        loadedFolderPath = nil

        let threads = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount))
        let wrapper: SherpaOnnxOfflineTtsWrapper

        switch architecture {
        case .kokoroV11Zh:
            let model = dir.appendingPathComponent("model.int8.onnx").path
            let voices = dir.appendingPathComponent("voices.bin").path
            let tokens = dir.appendingPathComponent("tokens.txt").path
            let lexUS = dir.appendingPathComponent("lexicon-us-en.txt").path
            let lexZH = dir.appendingPathComponent("lexicon-zh.txt").path
            let fsts = [
                dir.appendingPathComponent("phone-zh.fst").path,
                dir.appendingPathComponent("date-zh.fst").path,
                dir.appendingPathComponent("number-zh.fst").path
            ].filter { FileManager.default.fileExists(atPath: $0) }.joined(separator: ",")

            guard FileManager.default.fileExists(atPath: model),
                  FileManager.default.fileExists(atPath: voices),
                  FileManager.default.fileExists(atPath: tokens) else {
                throw LocalNeuralTTSError.modelFilesMissing("Kokoro v1.1-zh")
            }

            let kokoro = sherpaOnnxOfflineTtsKokoroModelConfig(
                model: model,
                voices: voices,
                tokens: tokens,
                lexicon: "\(lexUS),\(lexZH)"
            )
            let modelCfg = sherpaOnnxOfflineTtsModelConfig(
                kokoro: kokoro,
                numThreads: threads,
                debug: 0,
                provider: "cpu"
            )
            var ttsConfig = sherpaOnnxOfflineTtsConfig(
                model: modelCfg,
                ruleFsts: fsts,
                maxNumSentences: 2,
                silenceScale: 0.2
            )
            wrapper = SherpaOnnxOfflineTtsWrapper(config: &ttsConfig)

        case .piperChaowen:
            let model = dir.appendingPathComponent("zh_CN-chaowen-medium.onnx").path
            let tokens = dir.appendingPathComponent("tokens.txt").path
            let lexicon = dir.appendingPathComponent("lexicon.txt").path
            let fsts = [
                dir.appendingPathComponent("phone.fst").path,
                dir.appendingPathComponent("date.fst").path,
                dir.appendingPathComponent("number.fst").path
            ].filter { FileManager.default.fileExists(atPath: $0) }.joined(separator: ",")

            guard FileManager.default.fileExists(atPath: model),
                  FileManager.default.fileExists(atPath: tokens) else {
                throw LocalNeuralTTSError.modelFilesMissing("Piper 超文")
            }

            let vits = sherpaOnnxOfflineTtsVitsModelConfig(
                model: model,
                lexicon: lexicon,
                tokens: tokens
            )
            let modelCfg = sherpaOnnxOfflineTtsModelConfig(
                vits: vits,
                numThreads: threads,
                debug: 0,
                provider: "cpu"
            )
            var ttsConfig = sherpaOnnxOfflineTtsConfig(
                model: modelCfg,
                ruleFsts: fsts,
                maxNumSentences: 2,
                silenceScale: 0.2
            )
            wrapper = SherpaOnnxOfflineTtsWrapper(config: &ttsConfig)

        case .vitsAishell3:
            let model = dir.appendingPathComponent("model.onnx").path
            let tokens = dir.appendingPathComponent("tokens.txt").path
            let lexicon = dir.appendingPathComponent("lexicon.txt").path
            let fsts = [
                dir.appendingPathComponent("phone.fst").path,
                dir.appendingPathComponent("date.fst").path,
                dir.appendingPathComponent("number.fst").path,
                dir.appendingPathComponent("new_heteronym.fst").path
            ].filter { FileManager.default.fileExists(atPath: $0) }.joined(separator: ",")

            guard FileManager.default.fileExists(atPath: model),
                  FileManager.default.fileExists(atPath: tokens) else {
                throw LocalNeuralTTSError.modelFilesMissing("AISHELL-3")
            }

            let vits = sherpaOnnxOfflineTtsVitsModelConfig(
                model: model,
                lexicon: lexicon,
                tokens: tokens
            )
            let modelCfg = sherpaOnnxOfflineTtsModelConfig(
                vits: vits,
                numThreads: threads,
                debug: 0,
                provider: "cpu"
            )
            var ttsConfig = sherpaOnnxOfflineTtsConfig(
                model: modelCfg,
                ruleFsts: fsts,
                maxNumSentences: 2,
                silenceScale: 0.2
            )
            wrapper = SherpaOnnxOfflineTtsWrapper(config: &ttsConfig)
        }

        guard wrapper.tts != nil else {
            throw LocalNeuralTTSError.engineInitFailed(folderName)
        }
        self.ttsWrapper = wrapper
        self.loadedArchitecture = architecture
        self.loadedFolderPath = dir.path
        return wrapper
    }

    private static func floatSamplesToInt16PCM(_ samples: [Float]) -> Data {
        var ints = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            ints[i] = Int16(clamped * 32767.0)
        }
        return ints.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func sanitizeTextForChineseTTS(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .replacingOccurrences(of: "……", with: "。")
            .replacingOccurrences(of: "——", with: "，")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
