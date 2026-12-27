import Foundation

enum VoiceEngineKind: String, CaseIterable, Codable, Identifiable {
    case localOpenSourceMale = "开源离线男声 (sherpa-onnx)"
    case breezeRelay = "Windows Breeze 中转批量"
    case breezeTTS = "Breeze TTS 2 (直连)"
    case openAICompatible = "通用 AI 语音 (OpenAI 兼容)"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .localOpenSourceMale: return "离线男声"
        case .breezeRelay: return "Breeze 中转"
        case .breezeTTS: return "Breeze 直连"
        case .openAICompatible: return "AI TTS"
        }
    }

    var iconName: String {
        switch self {
        case .localOpenSourceMale: return "person.wave.2.fill"
        case .breezeRelay: return "server.rack"
        case .breezeTTS: return "waveform.badge.mic"
        case .openAICompatible: return "cpu"
        }
    }

    var description: String {
        switch self {
        case .localOpenSourceMale:
            return "内置 GitHub 开源神经中文男声模型（Kokoro v1.1-zh 多男声 + Piper 超文男声），完全离线运行，彻底告别机械系统语音"
        case .breezeRelay:
            return "通过动态公网 IP / 局域网连接 Windows 中转服务端，手机派发整本或批量章节任务后即可锁屏，后台合成完毕随时一键拉取离线听"
        case .breezeTTS:
            return "直连 Windows 电脑运行的 Breeze TTS 2 (breeze_infer.api)，支持声音设计提示词、参考音频克隆与 24kHz PCM 合成"
        case .openAICompatible:
            return "兼容 Windows 本地 GPT-SoVITS / CosyVoice / Fish Speech / IndexTTS / Kokoro 或云端 /v1/audio/speech JSON 接口"
        }
    }

    // Backward-compatible migration from v1.0.0 (gracefully migrates removed system TTS rawValue)
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        if let exact = VoiceEngineKind(rawValue: raw) {
            self = exact
        } else if raw.contains("Breeze") && raw.contains("中转") {
            self = .breezeRelay
        } else if raw.contains("Breeze") {
            self = .breezeTTS
        } else if raw.contains("OpenAI") || raw.contains("通用") {
            self = .openAICompatible
        } else {
            self = .localOpenSourceMale
        }
    }
}

// MARK: - Open-Source Offline Chinese MALE Voice Packs (GitHub sherpa-onnx)

enum OfflineTTSModelArchitecture: String, Codable, Hashable {
    case kokoroV11Zh = "kokoro-v1_1-zh"
    case piperChaowen = "piper-chaowen"
    case vitsAishell3 = "vits-aishell3"
}

struct OfflineMaleVoicePack: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var githubRepo: String
    var license: String
    var architecture: OfflineTTSModelArchitecture
    var folderName: String
    var isBundled: Bool
    var approximateSizeMB: Int
    var summary: String
    var downloadURL: String?

    static let bundledPacks: [OfflineMaleVoicePack] = [
        OfflineMaleVoicePack(
            id: "pack-kokoro-v1_1-zh",
            name: "Kokoro v1.1-zh 开源神经男声包",
            githubRepo: "hexgrad/Kokoro-82M-v1.1-zh · k2-fsa/sherpa-onnx",
            license: "Apache-2.0",
            architecture: .kokoroV11Zh,
            folderName: "kokoro-v1_1-zh",
            isBundled: true,
            approximateSizeMB: 168,
            summary: "GitHub 高口碑 82M 神经中文语音模型（int8 量化），内置精选 8 款风格各异的纯中文男声（支持扩展 45 位 zm_* 男声）。",
            downloadURL: nil
        ),
        OfflineMaleVoicePack(
            id: "pack-piper-chaowen",
            name: "Piper 超文 · 极速中文男声包",
            githubRepo: "OHF-Voice/piper · k2-fsa/sherpa-onnx",
            license: "CC0",
            architecture: .piperChaowen,
            folderName: "piper-chaowen",
            isBundled: true,
            approximateSizeMB: 20,
            summary: "轻量级 VITS 中文男声模型（22kHz），iPhone 端推理速度极快、发热量极低，适合长时间离线连续听书。",
            downloadURL: nil
        )
    ]

    static let downloadableCatalog: [OfflineMaleVoicePack] = [
        OfflineMaleVoicePack(
            id: "pack-vits-aishell3",
            name: "AISHELL-3 开源中文多男声扩展包",
            githubRepo: "k2-fsa/sherpa-onnx (vits-icefall-zh-aishell3)",
            license: "Apache-2.0",
            architecture: .vitsAishell3,
            folderName: "vits-icefall-zh-aishell3",
            isBundled: false,
            approximateSizeMB: 30,
            summary: "来自 GitHub k2-fsa/sherpa-onnx 的轻量多说话人 VITS 模型，仅启用男声角色，下载保存在本地 Documents 中可随时删除。",
            downloadURL: "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/vits-icefall-zh-aishell3.tar.bz2"
        )
    ]
}

struct OfflineMaleVoice: Identifiable, Codable, Hashable {
    var id: String
    var packId: String
    var architecture: OfflineTTSModelArchitecture
    var speakerId: Int
    var speakerCode: String
    var displayName: String
    var styleTag: String
    var description: String

    static let curatedMaleVoices: [OfflineMaleVoice] = [
        // Kokoro v1.1-zh verified Chinese MALE speakers (sid 58...102 -> zm_009...zm_100)
        OfflineMaleVoice(
            id: "kokoro_zm_009",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 58,
            speakerCode: "zm_009",
            displayName: "沉稳说书 · 男声",
            styleTag: "Kokoro 男声",
            description: "音色厚实自然、停顿舒适，适合长篇玄幻修仙与历史演义。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_010",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 59,
            speakerCode: "zm_010",
            displayName: "清朗青年 · 男声",
            styleTag: "Kokoro 男声",
            description: "吐字干净利落，青年视角代入感强。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_014",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 63,
            speakerCode: "zm_014",
            displayName: "磁性低音 · 男声",
            styleTag: "Kokoro 男声",
            description: "偏低沉克制，适合悬疑、权谋与深夜听书。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_020",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 66,
            speakerCode: "zm_020",
            displayName: "温润儒雅 · 男声",
            styleTag: "Kokoro 男声",
            description: "语调温和从容，适合古典文学与慢节奏剧情流。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_030",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 69,
            speakerCode: "zm_030",
            displayName: "慷慨武侠 · 男声",
            styleTag: "Kokoro 男声",
            description: "中气十足，适合仙侠战斗、江湖豪情章节。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_050",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 77,
            speakerCode: "zm_050",
            displayName: "纪实旁白 · 男声",
            styleTag: "Kokoro 男声",
            description: "播音质感平稳清晰，长听不累耳。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_065",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 89,
            speakerCode: "zm_065",
            displayName: "沧桑老者 · 男声",
            styleTag: "Kokoro 男声",
            description: "自带岁月厚重感，适合古风评书与仙道传承。"
        ),
        OfflineMaleVoice(
            id: "kokoro_zm_091",
            packId: "pack-kokoro-v1_1-zh",
            architecture: .kokoroV11Zh,
            speakerId: 97,
            speakerCode: "zm_091",
            displayName: "爽朗少年 · 男声",
            styleTag: "Kokoro 男声",
            description: "声音轻快明亮，适合热血升级流。"
        ),
        // Piper Chaowen dedicated CC0 Chinese MALE voice
        OfflineMaleVoice(
            id: "piper_chaowen",
            packId: "pack-piper-chaowen",
            architecture: .piperChaowen,
            speakerId: 0,
            speakerCode: "chaowen",
            displayName: "超文 · 极速男声",
            styleTag: "Piper 极速",
            description: "CC0 开源超轻量中文男声，秒级合成、超低功耗。"
        )
    ]

    static let aishell3MaleVoices: [OfflineMaleVoice] = [
        OfflineMaleVoice(
            id: "aishell3_m_21",
            packId: "pack-vits-aishell3",
            architecture: .vitsAishell3,
            speakerId: 21,
            speakerCode: "aishell3_21",
            displayName: "北辰 · 轻量男声",
            styleTag: "AISHELL-3",
            description: "开源 AISHELL-3 精选男声角色，极速离线推理。"
        ),
        OfflineMaleVoice(
            id: "aishell3_m_66",
            packId: "pack-vits-aishell3",
            architecture: .vitsAishell3,
            speakerId: 66,
            speakerCode: "aishell3_66",
            displayName: "景明 · 轻量男声",
            styleTag: "AISHELL-3",
            description: "开源 AISHELL-3 沉稳男声角色。"
        )
    ]
}

// MARK: - Windows Breeze Async Relay Models

struct RelayVoiceAnchor: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var styleTag: String
    var instruction: String
    var refText: String
    var cfgScale: Double
    var seed: Int
    var duration: TimeInterval
    var isReady: Bool
    var isBuiltin: Bool

    static let fallbackBuiltins: [RelayVoiceAnchor] = [
        RelayVoiceAnchor(
            id: "fixed_storyteller",
            name: "沉稳说书男声（固定声纹）",
            styleTag: "固定男声 · 推荐",
            instruction: "声音低沉温暖、富有故事感和沧桑韵味的成熟中文男声，像专业有声书主播娓娓道来，咬字清晰，节奏沉稳。",
            refText: "书接上回，大千世界风云变幻，山河万里尽在眼前。无论前路多少坎坷，且听我娓娓道来。",
            cfgScale: 1.5,
            seed: 42,
            duration: 0,
            isReady: false,
            isBuiltin: true
        ),
        RelayVoiceAnchor(
            id: "fixed_magnetic",
            name: "低沉磁性男声（固定声纹）",
            styleTag: "固定男声 · 深夜",
            instruction: "低沉富有磁性的成熟男声，音色浑厚克制，吐字从容，适合修仙玄幻、权谋悬疑长篇有声书。",
            refText: "书接上回，大千世界风云变幻，山河万里尽在眼前。无论前路多少坎坷，且听我娓娓道来。",
            cfgScale: 1.5,
            seed: 108,
            duration: 0,
            isReady: false,
            isBuiltin: true
        ),
        RelayVoiceAnchor(
            id: "fixed_xianxia",
            name: "清朗青年男声（固定声纹）",
            styleTag: "固定男声 · 青年",
            instruction: "清朗沉静的青年中文男声，声音干净通透，语速平稳自然，带有书卷气与少年意气。",
            refText: "书接上回，大千世界风云变幻，山河万里尽在眼前。无论前路多少坎坷，且听我娓娓道来。",
            cfgScale: 1.5,
            seed: 256,
            duration: 0,
            isReady: false,
            isBuiltin: true
        )
    ]
}

struct BreezeRelayConfig: Codable, Equatable {
    var baseURL: String
    var lanURL: String
    var publicURL: String
    var ipv6URL: String
    var tunnelURL: String
    var discoveryURL: String
    var autoRouteEnabled: Bool

    var token: String
    var upstreamMode: String // "breeze" or "openai"
    var selectedVoiceAnchorId: String
    var defaultProfileName: String
    var defaultInstruction: String
    var cfgScale: Double
    var seed: Int?
    var refAudioFilename: String?
    var refText: String
    var maxCharsPerChunk: Int
    var paragraphPauseMs: Int

    static let defaultDiscoveryURL = ""
    static let defaultCloudRelayURL = ""

    static let `default` = BreezeRelayConfig(
        baseURL: "",
        lanURL: "",
        publicURL: "",
        ipv6URL: "",
        tunnelURL: defaultCloudRelayURL,
        discoveryURL: defaultDiscoveryURL,
        autoRouteEnabled: true,
        token: "",
        upstreamMode: "breeze",
        selectedVoiceAnchorId: "fixed_storyteller",
        defaultProfileName: "Breeze · 沉稳说书男声（固定声纹）",
        defaultInstruction: "保持参考音色，语速平稳自然，娓娓道来。",
        cfgScale: 1.5,
        seed: 42,
        refAudioFilename: nil,
        refText: "",
        maxCharsPerChunk: 160,
        paragraphPauseMs: 300
    )

    init(
        baseURL: String,
        lanURL: String = "",
        publicURL: String = "",
        ipv6URL: String = "",
        tunnelURL: String = defaultCloudRelayURL,
        discoveryURL: String = defaultDiscoveryURL,
        autoRouteEnabled: Bool = true,
        token: String,
        upstreamMode: String,
        selectedVoiceAnchorId: String,
        defaultProfileName: String,
        defaultInstruction: String,
        cfgScale: Double,
        seed: Int?,
        refAudioFilename: String?,
        refText: String,
        maxCharsPerChunk: Int,
        paragraphPauseMs: Int
    ) {
        self.baseURL = baseURL
        self.lanURL = lanURL
        self.publicURL = publicURL
        self.ipv6URL = ipv6URL
        self.tunnelURL = tunnelURL
        self.discoveryURL = discoveryURL
        self.autoRouteEnabled = autoRouteEnabled
        self.token = token
        self.upstreamMode = upstreamMode
        self.selectedVoiceAnchorId = selectedVoiceAnchorId
        self.defaultProfileName = defaultProfileName
        self.defaultInstruction = defaultInstruction
        self.cfgScale = cfgScale
        self.seed = seed
        self.refAudioFilename = refAudioFilename
        self.refText = refText
        self.maxCharsPerChunk = maxCharsPerChunk
        self.paragraphPauseMs = paragraphPauseMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BreezeRelayConfig.default
        let decodedBase = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? d.baseURL
        baseURL = decodedBase.contains("your-ddns.example.com") ? d.baseURL : decodedBase
        lanURL = try c.decodeIfPresent(String.self, forKey: .lanURL) ?? d.lanURL
        publicURL = try c.decodeIfPresent(String.self, forKey: .publicURL) ?? d.publicURL
        let rawV6 = try c.decodeIfPresent(String.self, forKey: .ipv6URL) ?? d.ipv6URL
        ipv6URL = rawV6
        let rawTunnel = try c.decodeIfPresent(String.self, forKey: .tunnelURL) ?? d.tunnelURL
        tunnelURL = (rawTunnel.isEmpty || rawTunnel.contains("trycloudflare.com")) ? d.tunnelURL : rawTunnel
        let rawDisc = try c.decodeIfPresent(String.self, forKey: .discoveryURL) ?? d.discoveryURL
        discoveryURL = rawDisc.isEmpty ? d.discoveryURL : rawDisc
        autoRouteEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoRouteEnabled) ?? true
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? d.token
        upstreamMode = try c.decodeIfPresent(String.self, forKey: .upstreamMode) ?? d.upstreamMode
        selectedVoiceAnchorId = try c.decodeIfPresent(String.self, forKey: .selectedVoiceAnchorId) ?? d.selectedVoiceAnchorId
        defaultProfileName = try c.decodeIfPresent(String.self, forKey: .defaultProfileName) ?? d.defaultProfileName
        defaultInstruction = try c.decodeIfPresent(String.self, forKey: .defaultInstruction) ?? d.defaultInstruction
        let rawCfg = try c.decodeIfPresent(Double.self, forKey: .cfgScale) ?? d.cfgScale
        cfgScale = min(rawCfg, 2.2)
        seed = try c.decodeIfPresent(Int.self, forKey: .seed) ?? d.seed
        refAudioFilename = try c.decodeIfPresent(String.self, forKey: .refAudioFilename)
        refText = try c.decodeIfPresent(String.self, forKey: .refText) ?? ""
        maxCharsPerChunk = try c.decodeIfPresent(Int.self, forKey: .maxCharsPerChunk) ?? d.maxCharsPerChunk
        paragraphPauseMs = try c.decodeIfPresent(Int.self, forKey: .paragraphPauseMs) ?? d.paragraphPauseMs
    }

    var normalizedBaseURL: String {
        Self.normalize(baseURL)
    }

    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// True if publicURL looks like a literal numeric IPv4 (so auto-discovery can safely update it when ISP rotates IP;
    /// if user entered a custom DDNS domain like home.example.com, preserve their custom domain!).
    static func isLiteralIPv4URL(_ raw: String) -> Bool {
        guard let host = URL(string: raw)?.host else { return true }
        return host.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
    }
}

struct RelayEndpointBeacon: Codable, Sendable {
    var lanURL: String?
    var ipv4URL: String?
    var ipv6URL: String?
    var tunnelURL: String?
    var updatedAt: String?
}

struct RelayHealthResponse: Codable {
    var ok: Bool
    var service: String?
    var upstreamURL: String?
    var ffmpegEnabled: Bool?
    var queued: Int?
    var generating: Int?
    var completed: Int?
    var failed: Int?
    var anchorCount: Int?
    var audioDir: String?
    var audioFileCount: Int?
    var audioDiskMB: Double?
    var retainDays: Int?
    var pulledRetainHours: Int?
    var maxCacheMB: Int?
    var lanURL: String?
    var ipv4URL: String?
    var ipv6URL: String?
    var tunnelURL: String?
}

struct RemoteRelayJob: Identifiable, Codable, Hashable {
    var id: String
    var batchId: String?
    var bookId: String
    var bookTitle: String
    var chapterId: String
    var chapterIndex: Int
    var chapterTitle: String
    var profileName: String
    var voiceAnchorId: String?
    var status: String // queued, generating, completed, failed, cancelled
    var completedParagraphs: Int
    var totalParagraphs: Int
    var errorMessage: String
    var audioFileName: String
    var duration: TimeInterval
    var fileSizeBytes: Int64
    var createdAt: String
    var updatedAt: String
}

// MARK: - Voice Profile (Windows Direct Breeze / OpenAI Compatible)

struct VoiceProfile: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var engine: VoiceEngineKind

    var baseURL: String
    var apiPath: String
    var apiKey: String

    var instruction: String
    var cfgScale: Double
    var seed: Int?
    var refAudioFilename: String?
    var refText: String
    var sampleRate: Int

    var modelName: String
    var voiceName: String
    var responseFormat: String

    var speechRate: Double
    var pitch: Double

    var maxCharsPerChunk: Int
    var paragraphPauseMs: Int

    var fullEndpointURL: URL? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedPath = apiPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else { return nil }
        let normalizedPath = trimmedPath.hasPrefix("/") ? trimmedPath : "/" + trimmedPath
        return URL(string: trimmedBase + normalizedPath)
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        engine: VoiceEngineKind,
        baseURL: String,
        apiPath: String,
        apiKey: String,
        instruction: String,
        cfgScale: Double,
        seed: Int?,
        refAudioFilename: String?,
        refText: String,
        sampleRate: Int,
        modelName: String,
        voiceName: String,
        responseFormat: String,
        speechRate: Double,
        pitch: Double,
        maxCharsPerChunk: Int,
        paragraphPauseMs: Int
    ) {
        self.id = id
        self.name = name
        self.engine = engine
        self.baseURL = baseURL
        self.apiPath = apiPath
        self.apiKey = apiKey
        self.instruction = instruction
        self.cfgScale = cfgScale
        self.seed = seed
        self.refAudioFilename = refAudioFilename
        self.refText = refText
        self.sampleRate = sampleRate
        self.modelName = modelName
        self.voiceName = voiceName
        self.responseFormat = responseFormat
        self.speechRate = speechRate
        self.pitch = pitch
        self.maxCharsPerChunk = maxCharsPerChunk
        self.paragraphPauseMs = paragraphPauseMs
    }

    // Upgrade-safe decoder preserving all v1.0.0 Windows presets
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Breeze 男声"
        engine = try c.decodeIfPresent(VoiceEngineKind.self, forKey: .engine) ?? .breezeTTS
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        apiPath = try c.decodeIfPresent(String.self, forKey: .apiPath) ?? "/v1/audio/speech"
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        instruction = try c.decodeIfPresent(String.self, forKey: .instruction) ?? ""
        cfgScale = try c.decodeIfPresent(Double.self, forKey: .cfgScale) ?? 4.0
        seed = try c.decodeIfPresent(Int.self, forKey: .seed)
        refAudioFilename = try c.decodeIfPresent(String.self, forKey: .refAudioFilename)
        refText = try c.decodeIfPresent(String.self, forKey: .refText) ?? ""
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate) ?? 24000
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? "breeze-tts-2"
        voiceName = try c.decodeIfPresent(String.self, forKey: .voiceName) ?? "storyteller"
        responseFormat = try c.decodeIfPresent(String.self, forKey: .responseFormat) ?? "pcm"
        speechRate = try c.decodeIfPresent(Double.self, forKey: .speechRate) ?? 1.0
        pitch = try c.decodeIfPresent(Double.self, forKey: .pitch) ?? 1.0
        maxCharsPerChunk = try c.decodeIfPresent(Int.self, forKey: .maxCharsPerChunk) ?? 160
        paragraphPauseMs = try c.decodeIfPresent(Int.self, forKey: .paragraphPauseMs) ?? 300
    }

    static let breezePresets: [VoiceProfile] = [
        VoiceProfile(
            id: "preset-breeze-storyteller",
            name: "Breeze · 沉稳说书男声",
            engine: .breezeTTS,
            baseURL: "",
            apiPath: "/v1/audio/speech",
            apiKey: "",
            instruction: "声音低沉温暖、富有故事感和沧桑韵味的中文男声，像专业有声书主播娓娓道来，断句自然，情绪克制有张力。",
            cfgScale: 4.0,
            seed: 42,
            refAudioFilename: nil,
            refText: "",
            sampleRate: 24000,
            modelName: "breeze-tts-2",
            voiceName: "storyteller",
            responseFormat: "pcm",
            speechRate: 1.0,
            pitch: 1.0,
            maxCharsPerChunk: 160,
            paragraphPauseMs: 320
        ),
        VoiceProfile(
            id: "preset-breeze-xianxia",
            name: "Breeze · 仙侠清朗男声",
            engine: .breezeTTS,
            baseURL: "",
            apiPath: "/v1/audio/speech",
            apiKey: "",
            instruction: "清朗沉静的青年男声，语速平稳，在对话与内心独白处富有细腻情感起伏，适合修仙玄幻群像小说朗读。",
            cfgScale: 4.0,
            seed: 108,
            refAudioFilename: nil,
            refText: "",
            sampleRate: 24000,
            modelName: "breeze-tts-2",
            voiceName: "xianxia",
            responseFormat: "pcm",
            speechRate: 1.0,
            pitch: 1.0,
            maxCharsPerChunk: 160,
            paragraphPauseMs: 300
        ),
        VoiceProfile(
            id: "preset-openai-windows",
            name: "Windows OpenAI 兼容男声",
            engine: .openAICompatible,
            baseURL: "",
            apiPath: "/v1/audio/speech",
            apiKey: "",
            instruction: "沉稳中文男声朗读小说",
            cfgScale: 4.0,
            seed: nil,
            refAudioFilename: nil,
            refText: "",
            sampleRate: 24000,
            modelName: "tts-1",
            voiceName: "onyx",
            responseFormat: "wav",
            speechRate: 1.0,
            pitch: 1.0,
            maxCharsPerChunk: 220,
            paragraphPauseMs: 280
        )
    ]
}

struct AudioTimelineSegment: Codable, Hashable, Identifiable {
    var id: Int { paragraphIndex }
    var paragraphIndex: Int
    var startTime: TimeInterval
    var endTime: TimeInterval
    var textPreview: String
}

struct ChapterAudioTrack: Identifiable, Codable, Hashable {
    var id: String { "\(bookId)_\(chapterId)" }
    var bookId: String
    var chapterId: String
    var chapterIndex: Int
    var chapterTitle: String
    var profileName: String
    var engine: VoiceEngineKind
    var audioFileName: String
    var duration: TimeInterval
    var fileSizeBytes: Int64
    var createdAt: Date
    var segments: [AudioTimelineSegment]
}

enum DubJobStatus: Equatable {
    case queued
    case generating(completedParagraphs: Int, totalParagraphs: Int)
    case completed
    case failed(String)
    case cancelled
}

struct ChapterDubJob: Identifiable {
    var id: String = UUID().uuidString
    var bookId: String
    var bookTitle: String
    var chapterIndex: Int
    var chapterId: String
    var chapterTitle: String
    var profileId: String
    var profileName: String
    var customInstruction: String?
    var status: DubJobStatus = .queued
}

enum SleepTimerOption: Int, CaseIterable, Identifiable {
    case off = 0
    case fifteen = 15
    case thirty = 30
    case fortyFive = 45
    case sixty = 60
    case endOfChapter = -1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .fifteen: return "15 分钟"
        case .thirty: return "30 分钟"
        case .fortyFive: return "45 分钟"
        case .sixty: return "60 分钟"
        case .endOfChapter: return "读完本章"
        }
    }
}
