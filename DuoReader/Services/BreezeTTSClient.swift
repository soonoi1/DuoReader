import Foundation
import AVFoundation
import Observation

enum BreezeTTSError: LocalizedError {
    case invalidURL
    case serverError(Int, String)
    case emptyAudio
    case audioDecodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Windows AI 语音服务地址无效，请检查 IP/域名与端口。"
        case .serverError(let code, let detail): return "AI 语音服务返回错误 HTTP \(code)：\(detail)"
        case .emptyAudio: return "服务未返回有效音频数据。"
        case .audioDecodeFailed(let msg): return "音频解码/封装失败：\(msg)"
        }
    }
}

struct ConnectionTestResult {
    var success: Bool
    var message: String
    var sampleWAVData: Data?
    var latencySeconds: Double
}

final class BreezeTTSClient: @unchecked Sendable {
    static let shared = BreezeTTSClient()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 180
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {}

    func synthesizeChunk(
        text: String,
        profile: VoiceProfile,
        instructionOverride: String? = nil,
        refAudioURL: URL? = nil
    ) async throws -> (pcmInt16Mono: Data, sampleRate: Int) {
        guard let url = profile.fullEndpointURL else {
            throw BreezeTTSError.invalidURL
        }

        let effectiveInstruction = (instructionOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? instructionOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
            : profile.instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        let rawData: Data
        let response: URLResponse

        switch profile.engine {
        case .breezeTTS:
            let boundary = "DuoReaderBreeze-\(UUID().uuidString)"
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            if !profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                req.setValue("Bearer \(profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
            }

            var body = Data()
            func appendField(_ name: String, _ value: String) {
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
                body.append("\(value)\r\n".data(using: .utf8)!)
            }

            appendField("text", text)
            appendField("cfg_scale", String(format: "%.2f", profile.cfgScale))
            if !effectiveInstruction.isEmpty {
                appendField("instruction", effectiveInstruction)
            }
            if let seed = profile.seed {
                appendField("seed", "\(seed)")
            }
            if let refAudioURL, let refData = try? Data(contentsOf: refAudioURL), !refData.isEmpty {
                let filename = refAudioURL.lastPathComponent
                let mime = filename.lowercased().hasSuffix(".mp3") ? "audio/mpeg" : "audio/wav"
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"ref_audio\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
                body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
                body.append(refData)
                body.append("\r\n".data(using: .utf8)!)
                if !profile.refText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    appendField("ref_text", profile.refText.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            body.append("--\(boundary)--\r\n".data(using: .utf8)!)
            req.httpBody = body

            (rawData, response) = try await session.data(for: req)

        case .openAICompatible:
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                req.setValue("Bearer \(profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
            }

            var payload: [String: Any] = [
                "model": profile.modelName.isEmpty ? "tts-1" : profile.modelName,
                "input": text,
                "voice": profile.voiceName.isEmpty ? "onyx" : profile.voiceName,
                "response_format": profile.responseFormat.isEmpty ? "wav" : profile.responseFormat,
                "speed": profile.speechRate
            ]
            if !effectiveInstruction.isEmpty {
                payload["instructions"] = effectiveInstruction
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            (rawData, response) = try await session.data(for: req)

        case .localOpenSourceMale, .breezeRelay:
            throw BreezeTTSError.invalidURL
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errText = String(data: rawData.prefix(300), encoding: .utf8) ?? "未知服务端错误"
            throw BreezeTTSError.serverError(http.statusCode, errText)
        }
        guard !rawData.isEmpty else {
            throw BreezeTTSError.emptyAudio
        }

        let targetRate = profile.sampleRate > 0 ? profile.sampleRate : 24000
        let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
        return try normalizeToPCMInt16Mono(
            rawData: rawData,
            fallbackSampleRate: targetRate,
            contentType: contentType,
            forceRawPCM: profile.engine == .breezeTTS
        )
    }

    func testConnection(profile: VoiceProfile, refAudioURL: URL?) async -> ConnectionTestResult {
        let start = Date()
        do {
            let (pcm, rate) = try await synthesizeChunk(
                text: "折卷听书已成功连接您的 Windows 本地语音模型。",
                profile: profile,
                refAudioURL: refAudioURL
            )
            let elapsed = Date().timeIntervalSince(start)
            let duration = Double(pcm.count) / Double(rate * 2)
            let wav = Self.wrapPCMAsWAV(pcmData: pcm, sampleRate: rate, channels: 1, bitsPerSample: 16)
            return ConnectionTestResult(
                success: true,
                message: String(format: "连接成功！收到 %.1f 秒音频 (%d Hz)，耗时 %.2f 秒。", duration, rate, elapsed),
                sampleWAVData: wav,
                latencySeconds: elapsed
            )
        } catch {
            return ConnectionTestResult(
                success: false,
                message: error.localizedDescription,
                sampleWAVData: nil,
                latencySeconds: Date().timeIntervalSince(start)
            )
        }
    }

    func synthesizeChapter(
        bookId: String,
        chapterIndex: Int,
        chapter: ChapterContent,
        profile: VoiceProfile,
        customInstruction: String? = nil,
        refAudioURL: URL? = nil,
        outputFileURL: URL,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> ChapterAudioTrack {
        let paragraphs = chapter.paragraphs
        let totalParas = max(1, paragraphs.count)
        let targetSampleRate = profile.sampleRate > 0 ? profile.sampleRate : 24000
        let pauseSamples = max(0, (targetSampleRate * profile.paragraphPauseMs) / 1000)
        let silenceBytes = Data(repeating: 0, count: pauseSamples * 2)

        var stitchedPCM = Data()
        var currentSampleRate = targetSampleRate
        var segments: [AudioTimelineSegment] = []
        var currentTime: TimeInterval = 0

        for (pIdx, para) in paragraphs.enumerated() {
            try Task.checkCancellation()
            onProgress(pIdx, totalParas)

            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let subChunks = Self.splitLongParagraph(trimmed, maxLength: max(60, profile.maxCharsPerChunk))
            let segStart = currentTime

            for sub in subChunks {
                try Task.checkCancellation()
                let (chunkPCM, rate) = try await synthesizeChunk(
                    text: sub,
                    profile: profile,
                    instructionOverride: customInstruction,
                    refAudioURL: refAudioURL
                )
                if stitchedPCM.isEmpty {
                    currentSampleRate = rate
                }
                let alignedPCM = (rate != currentSampleRate)
                    ? resampleInt16Mono(chunkPCM, fromRate: rate, toRate: currentSampleRate)
                    : chunkPCM
                stitchedPCM.append(alignedPCM)
                currentTime += Double(alignedPCM.count) / Double(currentSampleRate * 2)
            }

            segments.append(AudioTimelineSegment(
                paragraphIndex: pIdx,
                startTime: segStart,
                endTime: currentTime,
                textPreview: String(trimmed.prefix(40))
            ))

            if pIdx + 1 < paragraphs.count && !silenceBytes.isEmpty {
                let actualSilence = (currentSampleRate == targetSampleRate)
                    ? silenceBytes
                    : Data(repeating: 0, count: max(0, (currentSampleRate * profile.paragraphPauseMs) / 1000) * 2)
                stitchedPCM.append(actualSilence)
                currentTime += Double(actualSilence.count) / Double(currentSampleRate * 2)
            }
        }

        onProgress(totalParas, totalParas)
        guard !stitchedPCM.isEmpty else { throw BreezeTTSError.emptyAudio }

        let wavData = Self.wrapPCMAsWAV(pcmData: stitchedPCM, sampleRate: currentSampleRate, channels: 1, bitsPerSample: 16)
        try wavData.write(to: outputFileURL, options: .atomic)

        return ChapterAudioTrack(
            bookId: bookId,
            chapterId: chapter.id,
            chapterIndex: chapterIndex,
            chapterTitle: chapter.title,
            profileName: profile.name,
            engine: profile.engine,
            audioFileName: outputFileURL.lastPathComponent,
            duration: currentTime,
            fileSizeBytes: Int64(wavData.count),
            createdAt: Date(),
            segments: segments
        )
    }

    private func normalizeToPCMInt16Mono(
        rawData: Data,
        fallbackSampleRate: Int,
        contentType: String = "",
        forceRawPCM: Bool = false
    ) throws -> (Data, Int) {
        if rawData.count >= 44,
           rawData[0] == 0x52, rawData[1] == 0x49, rawData[2] == 0x46, rawData[3] == 0x46,
           rawData[8] == 0x57, rawData[9] == 0x41, rawData[10] == 0x56, rawData[11] == 0x45 {
            if let parsed = parseWAVToMonoInt16(rawData) {
                return parsed
            }
            return try decodeCompressedAudioViaAVFoundation(rawData, ext: "wav", targetSampleRate: fallbackSampleRate)
        }

        let ct = contentType.lowercased()
        if forceRawPCM || ct.contains("audio/pcm") || ct.contains("audio/l16") {
            let evenCount = (rawData.count / 2) * 2
            return (rawData.prefix(evenCount), fallbackSampleRate)
        }

        let isID3 = rawData.count >= 3 && rawData[0] == 0x49 && rawData[1] == 0x44 && rawData[2] == 0x33
        let isMP3Sync = (ct.contains("audio/mpeg") || ct.contains("audio/mp3")) && rawData.count >= 2 && rawData[0] == 0xFF && (rawData[1] & 0xE0) == 0xE0
        let isFLAC = rawData.count >= 4 && rawData[0] == 0x66 && rawData[1] == 0x4C && rawData[2] == 0x61 && rawData[3] == 0x43
        let isOGG = rawData.count >= 4 && rawData[0] == 0x4F && rawData[1] == 0x67 && rawData[2] == 0x67 && rawData[3] == 0x53
        let isM4A = rawData.count >= 8 && rawData[4] == 0x66 && rawData[5] == 0x74 && rawData[6] == 0x79 && rawData[7] == 0x70

        if isID3 || isMP3Sync { return try decodeCompressedAudioViaAVFoundation(rawData, ext: "mp3", targetSampleRate: fallbackSampleRate) }
        if isFLAC { return try decodeCompressedAudioViaAVFoundation(rawData, ext: "flac", targetSampleRate: fallbackSampleRate) }
        if isM4A { return try decodeCompressedAudioViaAVFoundation(rawData, ext: "m4a", targetSampleRate: fallbackSampleRate) }
        if isOGG { return try decodeCompressedAudioViaAVFoundation(rawData, ext: "ogg", targetSampleRate: fallbackSampleRate) }

        let evenCount = (rawData.count / 2) * 2
        return (rawData.prefix(evenCount), fallbackSampleRate)
    }

    private func parseWAVToMonoInt16(_ data: Data) -> (Data, Int)? {
        let bytes = [UInt8](data)
        var offset = 12
        var sampleRate = 24000
        var channels = 1
        var bitsPerSample = 16
        var audioFormat = 1

        while offset + 8 <= bytes.count {
            let chunkID = String(bytes: bytes[offset..<(offset+4)], encoding: .ascii) ?? ""
            let chunkSize = Int(UInt32(bytes[offset+4]) | (UInt32(bytes[offset+5]) << 8) | (UInt32(bytes[offset+6]) << 16) | (UInt32(bytes[offset+7]) << 24))
            offset += 8
            if chunkID == "fmt " && offset + 16 <= bytes.count {
                audioFormat = Int(UInt16(bytes[offset]) | (UInt16(bytes[offset+1]) << 8))
                channels = Int(UInt16(bytes[offset+2]) | (UInt16(bytes[offset+3]) << 8))
                sampleRate = Int(UInt32(bytes[offset+4]) | (UInt32(bytes[offset+5]) << 8) | (UInt32(bytes[offset+6]) << 16) | (UInt32(bytes[offset+7]) << 24))
                bitsPerSample = Int(UInt16(bytes[offset+14]) | (UInt16(bytes[offset+15]) << 8))
            } else if chunkID == "data" {
                let end = min(bytes.count, offset + max(0, chunkSize))
                if audioFormat == 1 && channels == 1 && bitsPerSample == 16 {
                    let payload = Data(bytes[offset..<end])
                    return (payload.prefix((payload.count / 2) * 2), sampleRate)
                }
                return nil
            }
            offset += chunkSize + (chunkSize % 2)
        }
        return nil
    }

    private func decodeCompressedAudioViaAVFoundation(_ data: Data, ext: String, targetSampleRate: Int) throws -> (Data, Int) {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("duo_tts_\(UUID().uuidString).\(ext)")
        try data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let inputFile = try AVAudioFile(forReading: tempURL)
        let inputFormat = inputFile.processingFormat
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(targetSampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw BreezeTTSError.audioDecodeFailed("无法创建音频格式转换器")
        }

        let inputFrameCount = AVAudioFrameCount(inputFile.length)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputFrameCount) else {
            throw BreezeTTSError.audioDecodeFailed("内存缓冲分配失败")
        }
        try inputFile.read(into: inputBuffer)

        let ratio = Double(targetSampleRate) / inputFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 1024)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCapacity) else {
            throw BreezeTTSError.audioDecodeFailed("输出缓冲分配失败")
        }

        var error: NSError?
        var provided = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let error { throw BreezeTTSError.audioDecodeFailed(error.localizedDescription) }
        guard let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            throw BreezeTTSError.audioDecodeFailed("转换后的 PCM 数据为空")
        }
        return (Data(bytes: int16Ptr, count: Int(outputBuffer.frameLength) * 2), targetSampleRate)
    }

    private func resampleInt16Mono(_ data: Data, fromRate: Int, toRate: Int) -> Data {
        guard fromRate > 0, toRate > 0, fromRate != toRate else { return data }
        let sampleCount = data.count / 2
        guard sampleCount > 1 else { return data }

        let ratio = Double(toRate) / Double(fromRate)
        let outCount = max(1, Int(Double(sampleCount) * ratio))
        var outSamples = [Int16](repeating: 0, count: outCount)

        data.withUnsafeBytes { rawBuf in
            let src = rawBuf.bindMemory(to: Int16.self)
            for i in 0..<outCount {
                let srcPos = Double(i) / ratio
                let idx0 = min(sampleCount - 1, Int(srcPos))
                let idx1 = min(sampleCount - 1, idx0 + 1)
                let frac = srcPos - Double(idx0)
                let v = Double(src[idx0]) * (1.0 - frac) + Double(src[idx1]) * frac
                outSamples[i] = Int16(max(-32768, min(32767, Int(v.rounded()))))
            }
        }
        return outSamples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func wrapPCMAsWAV(pcmData: Data, sampleRate: Int, channels: Int, bitsPerSample: Int) -> Data {
        var header = Data()
        let byteRate = UInt32(sampleRate * channels * bitsPerSample / 8)
        let blockAlign = UInt16(channels * bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let riffSize = UInt32(36) + dataSize

        func appendUInt32LE(_ v: UInt32) {
            var le = v.littleEndian
            header.append(Data(bytes: &le, count: 4))
        }
        func appendUInt16LE(_ v: UInt16) {
            var le = v.littleEndian
            header.append(Data(bytes: &le, count: 2))
        }

        header.append("RIFF".data(using: .ascii)!)
        appendUInt32LE(riffSize)
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        appendUInt32LE(16)
        appendUInt16LE(1)
        appendUInt16LE(UInt16(channels))
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(byteRate)
        appendUInt16LE(blockAlign)
        appendUInt16LE(UInt16(bitsPerSample))
        header.append("data".data(using: .ascii)!)
        appendUInt32LE(dataSize)
        header.append(pcmData)
        return header
    }

    static func splitLongParagraph(_ text: String, maxLength: Int) -> [String] {
        guard text.count > maxLength else { return [text] }
        let separators = CharacterSet(charactersIn: "。！？；!?;…")
        var chunks: [String] = []
        var buffer = ""

        for ch in text {
            buffer.append(ch)
            let isSep = ch.unicodeScalars.allSatisfy { separators.contains($0) }
            if (isSep && buffer.count >= maxLength / 2) || buffer.count >= maxLength {
                chunks.append(buffer.trimmingCharacters(in: .whitespaces))
                buffer = ""
            }
        }
        let remainder = buffer.trimmingCharacters(in: .whitespaces)
        if !remainder.isEmpty {
            if let last = chunks.last, last.count + remainder.count <= maxLength + 30 {
                chunks[chunks.count - 1] = last + remainder
            } else {
                chunks.append(remainder)
            }
        }
        return chunks
    }
}

// MARK: - Local / Direct Chapter Dubbing Queue (Supports Direct Windows Breeze & On-Device Offline Male Models)

@Observable
@MainActor
final class DubbingQueueManager {
    var jobs: [ChapterDubJob] = []
    var isProcessing: Bool = false

    private var activeTask: Task<Void, Never>?

    func enqueue(
        book: Book,
        chapterIndices: [Int],
        profile: VoiceProfile,
        customInstruction: String? = nil,
        store: LibraryStore
    ) {
        for idx in chapterIndices {
            guard let meta = book.chapters[safe: idx] else { continue }
            if jobs.contains(where: { $0.bookId == book.id && $0.chapterId == meta.id && ($0.status == .queued || isGenerating($0.status)) }) {
                continue
            }
            jobs.append(ChapterDubJob(
                bookId: book.id,
                bookTitle: book.title,
                chapterIndex: idx,
                chapterId: meta.id,
                chapterTitle: meta.title,
                profileId: profile.id,
                profileName: profile.name,
                customInstruction: customInstruction,
                status: .queued
            ))
        }

        if !isProcessing {
            startProcessing(store: store)
        }
    }

    func enqueueOfflineMale(
        book: Book,
        chapterIndices: [Int],
        voice: OfflineMaleVoice,
        store: LibraryStore
    ) {
        for idx in chapterIndices {
            guard let meta = book.chapters[safe: idx] else { continue }
            if jobs.contains(where: { $0.bookId == book.id && $0.chapterId == meta.id && ($0.status == .queued || isGenerating($0.status)) }) {
                continue
            }
            jobs.append(ChapterDubJob(
                bookId: book.id,
                bookTitle: book.title,
                chapterIndex: idx,
                chapterId: meta.id,
                chapterTitle: meta.title,
                profileId: "offline_male::\(voice.id)",
                profileName: "离线男声 · \(voice.displayName)",
                customInstruction: nil,
                status: .queued
            ))
        }

        if !isProcessing {
            startProcessing(store: store)
        }
    }

    func cancelJob(id: String) {
        if let idx = jobs.firstIndex(where: { $0.id == id }) {
            if isGenerating(jobs[idx].status) {
                activeTask?.cancel()
            }
            jobs[idx].status = .cancelled
        }
    }

    func clearFinished() {
        jobs.removeAll { job in
            switch job.status {
            case .completed, .failed, .cancelled: return true
            case .queued, .generating: return false
            }
        }
    }

    private func isGenerating(_ status: DubJobStatus) -> Bool {
        if case .generating = status { return true }
        return false
    }

    private func startProcessing(store: LibraryStore) {
        isProcessing = true
        activeTask = Task {
            while let nextIdx = jobs.firstIndex(where: { $0.status == .queued }) {
                let job = jobs[nextIdx]
                guard let content = store.loadChapterContent(bookId: job.bookId, chapterId: job.chapterId) else {
                    jobs[nextIdx].status = .failed("未找到章节正文")
                    continue
                }

                let totalParas = max(1, content.paragraphs.count)
                jobs[nextIdx].status = .generating(completedParagraphs: 0, totalParagraphs: totalParas)

                let fileName = "\(job.chapterId)_\(Int(Date().timeIntervalSince1970)).wav"
                let outputURL = store.audioFileURL(bookId: job.bookId, audioFileName: fileName)

                do {
                    let track: ChapterAudioTrack
                    if job.profileId.hasPrefix("offline_male::") {
                        let vid = String(job.profileId.dropFirst("offline_male::".count))
                        guard let voice = store.availableOfflineMaleVoices.first(where: { $0.id == vid }) ?? store.selectedOfflineMaleVoice else {
                            throw LocalNeuralTTSError.modelFilesMissing("离线男声包")
                        }
                        track = try await LocalNeuralTTSEngine.shared.synthesizeChapterOffline(
                            bookId: job.bookId,
                            chapterIndex: job.chapterIndex,
                            chapter: content,
                            voice: voice,
                            outputFileURL: outputURL
                        ) { [weak self] done, total in
                            Task { @MainActor in
                                if let i = self?.jobs.firstIndex(where: { $0.id == job.id }) {
                                    self?.jobs[i].status = .generating(completedParagraphs: done, totalParagraphs: total)
                                }
                            }
                        }
                    } else {
                        guard let profile = store.voiceProfiles.first(where: { $0.id == job.profileId }) else {
                            throw BreezeTTSError.invalidURL
                        }
                        let refURL = store.referenceAudioURL(filename: profile.refAudioFilename)
                        track = try await BreezeTTSClient.shared.synthesizeChapter(
                            bookId: job.bookId,
                            chapterIndex: job.chapterIndex,
                            chapter: content,
                            profile: profile,
                            customInstruction: job.customInstruction,
                            refAudioURL: refURL,
                            outputFileURL: outputURL
                        ) { [weak self] done, total in
                            Task { @MainActor in
                                if let i = self?.jobs.firstIndex(where: { $0.id == job.id }) {
                                    self?.jobs[i].status = .generating(completedParagraphs: done, totalParagraphs: total)
                                }
                            }
                        }
                    }

                    if let old = store.audioTrack(bookId: job.bookId, chapterId: job.chapterId) {
                        try? FileManager.default.removeItem(at: store.audioFileURL(for: old))
                    }
                    store.registerAudioTrack(track)

                    if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                        jobs[i].status = .completed
                    }
                } catch is CancellationError {
                    try? FileManager.default.removeItem(at: outputURL)
                    if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                        jobs[i].status = .cancelled
                    }
                } catch {
                    try? FileManager.default.removeItem(at: outputURL)
                    if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                        jobs[i].status = .failed(error.localizedDescription)
                    }
                }
            }
            isProcessing = false
        }
    }
}
