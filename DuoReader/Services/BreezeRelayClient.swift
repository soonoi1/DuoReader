import Foundation
import Network
import Observation

enum RelayNetworkKind: String, Sendable {
    case wifi = "Wi-Fi"
    case cellular = "5G / 蜂窝网络"
    case other = "网络已连接"
    case offline = "未联网"

    var iconName: String {
        switch self {
        case .wifi: return "wifi"
        case .cellular: return "antenna.radiowaves.left.and.right"
        case .other: return "network"
        case .offline: return "wifi.slash"
        }
    }
}

enum RelayRouteKind: String, Sendable {
    case lan = "家里局域网直连"
    case publicIPv6 = "动态公网 IPv6 直连"
    case publicIPv4 = "动态公网 IPv4 / DDNS"
    case tunnel = "自建 HTTPS 中转"
    case custom = "手动指定地址"

    var iconName: String {
        switch self {
        case .lan: return "house.fill"
        case .publicIPv6: return "bolt.horizontal.circle.fill"
        case .publicIPv4: return "globe.asia.australia.fill"
        case .tunnel: return "lock.shield.fill"
        case .custom: return "link"
        }
    }
}

struct ResolvedRelayRoute: Equatable, Sendable {
    var kind: RelayRouteKind
    var baseURL: String
    var latencyMs: Int
}

enum BreezeRelayError: LocalizedError {
    case invalidURL
    case unauthorized
    case httpError(Int, String)
    case decodingError
    case allRoutesUnreachable(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "中转服务地址无效，请检查局域网或公网地址配置。"
        case .unauthorized:
            return "Token 校验失败（HTTP 401），请确认与 Windows 中转服务的 --token 一致。"
        case .httpError(let code, let body):
            return "中转服务返回 HTTP \(code)：\(body)"
        case .decodingError:
            return "无法解析中转服务返回的数据。"
        case .allRoutesUnreachable(let detail):
            return "自动匹配所有线路均未连通（\(detail)）。请确认家里 Windows 电脑处于开机联网状态，稍等几秒后重试。"
        }
    }
}

struct RelayBatchPlan: Sendable {
    let requestedIndices: [Int]
    let missingIndices: [Int]
    let skippedLocalCount: Int
    let skippedRemoteCount: Int

    var skippedTotalCount: Int { skippedLocalCount + skippedRemoteCount }
    var firstMissingChapterNumber: Int? { missingIndices.first.map { $0 + 1 } }
    var lastMissingChapterNumber: Int? { missingIndices.last.map { $0 + 1 } }
}

struct RelayBookGroup: Identifiable {
    var id: String { bookId }
    var bookId: String
    var bookTitle: String
    var jobs: [RemoteRelayJob]

    var totalCount: Int { jobs.count }
    var completedCount: Int { jobs.filter { $0.status == "completed" }.count }
    var activeCount: Int { jobs.filter { $0.status == "queued" || $0.status == "generating" }.count }
    var failedCount: Int { jobs.filter { $0.status == "failed" }.count }
    var historyCount: Int { jobs.filter { $0.status == "completed" || $0.status == "failed" || $0.status == "cancelled" }.count }
    var generatingJob: RemoteRelayJob? { jobs.first(where: { $0.status == "generating" }) }
}

final class BreezeRelayClient: Sendable {
    static let shared = BreezeRelayClient()

    private let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.allowsCellularAccess = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    private init() {}

    private func makeRequest(url: URL, method: String = "GET", token: String, timeout: TimeInterval = 40) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    // MARK: - Dynamic Public IP Beacon Discovery & Multi-Route Racing

    /// Pulls the latest dynamic home LAN / IPv4 / IPv6 / HTTPS tunnel endpoints published by Windows!
    func fetchDynamicBeacon(discoveryURL: String) async -> RelayEndpointBeacon? {
        let trimmed = discoveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Build candidate URLs (if it's a GitHub Gist raw URL, also include the GitHub Gist API fallback so CDN never lags!)
        var urlsToTry: [URL] = []
        let ts = Int(Date().timeIntervalSince1970)
        if let rawURL = URL(string: trimmed.contains("?") ? "\(trimmed)&t=\(ts)" : "\(trimmed)?t=\(ts)") {
            urlsToTry.append(rawURL)
        }
        if let gistId = extractGitHubGistId(from: trimmed),
           let apiURL = URL(string: "https://api.github.com/gists/\(gistId)?t=\(ts)") {
            urlsToTry.append(apiURL)
        }

        for candidate in urlsToTry {
            var req = URLRequest(url: candidate, timeoutInterval: 8)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("DuoReader/1.0.8", forHTTPHeaderField: "User-Agent")
            if candidate.host == "api.github.com" {
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            }
            guard let (data, resp) = try? await probeSession.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else { continue }

            // Direct JSON beacon format
            if let direct = try? JSONDecoder().decode(RelayEndpointBeacon.self, from: data),
               (direct.lanURL != nil || direct.ipv4URL != nil || direct.ipv6URL != nil || direct.tunnelURL != nil) {
                return direct
            }
            // GitHub Gist API envelope: { "files": { "duoreader_endpoints.json": { "content": "{...}" } } }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let files = obj["files"] as? [String: Any] {
                for (_, val) in files {
                    if let fileDict = val as? [String: Any],
                       let content = fileDict["content"] as? String,
                       let contentData = content.data(using: .utf8),
                       let parsed = try? JSONDecoder().decode(RelayEndpointBeacon.self, from: contentData) {
                        return parsed
                    }
                }
            }
        }
        return nil
    }

    private func extractGitHubGistId(from urlStr: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"(?:gist\.githubusercontent\.com/[^/]+/|api\.github\.com/gists/|gist\.github\.com/[^/]+/)([0-9a-f]{16,40})"#) else {
            return nil
        }
        let ns = urlStr as NSString
        guard let m = regex.firstMatch(in: urlStr, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    func probeSingleRoute(kind: RelayRouteKind, baseURL: String, token: String, timeout: TimeInterval) async -> (ResolvedRelayRoute, RelayHealthResponse)? {
        let normalized = BreezeRelayConfig.normalize(baseURL)
        guard !normalized.isEmpty, let url = URL(string: "\(normalized)/api/health") else { return nil }
        let start = Date()
        let req = makeRequest(url: url, token: token, timeout: timeout)
        do {
            let (data, resp) = try await probeSession.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 {
                // Server IS reachable even if token mismatches — surface quickly
                let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
                return (
                    ResolvedRelayRoute(kind: kind, baseURL: normalized, latencyMs: ms),
                    RelayHealthResponse(ok: false, service: "AUTH_401")
                )
            }
            guard (200...299).contains(http.statusCode),
                  let health = try? JSONDecoder().decode(RelayHealthResponse.self, from: data),
                  health.ok else { return nil }
            let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
            return (ResolvedRelayRoute(kind: kind, baseURL: normalized, latencyMs: ms), health)
        } catch {
            return nil
        }
    }

    /// Races a list of candidate routes concurrently and returns the FIRST healthy route!
    func raceRoutes(_ candidates: [(RelayRouteKind, String)], token: String, timeout: TimeInterval) async -> (ResolvedRelayRoute, RelayHealthResponse)? {
        var seen = Set<String>()
        let unique = candidates.compactMap { (kind, raw) -> (RelayRouteKind, String)? in
            let norm = BreezeRelayConfig.normalize(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { return nil }
            return (kind, norm)
        }
        guard !unique.isEmpty else { return nil }

        return await withTaskGroup(of: (ResolvedRelayRoute, RelayHealthResponse)?.self) { group in
            for (kind, urlStr) in unique {
                group.addTask {
                    await self.probeSingleRoute(kind: kind, baseURL: urlStr, token: token, timeout: timeout)
                }
            }
            for await result in group {
                if let hit = result {
                    group.cancelAll()
                    return hit
                }
            }
            return nil
        }
    }

    // MARK: - Core API Methods (Accept Resolved Base URL!)

    func checkHealth(baseURL: String, token: String, timeout: TimeInterval = 12) async throws -> RelayHealthResponse {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/health") else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, token: token, timeout: timeout)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
        guard let decoded = try? JSONDecoder().decode(RelayHealthResponse.self, from: data) else {
            throw BreezeRelayError.decodingError
        }
        return decoded
    }

    func fetchAnchors(baseURL: String, token: String) async throws -> [RelayVoiceAnchor] {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/anchors") else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, token: token, timeout: 15)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
        struct Resp: Codable { let anchors: [RelayVoiceAnchor] }
        guard let decoded = try? JSONDecoder().decode(Resp.self, from: data) else {
            throw BreezeRelayError.decodingError
        }
        return decoded.anchors
    }

    func fetchAnchorAudio(baseURL: String, anchorId: String, token: String) async throws -> Data {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/anchors/\(anchorId)/audio") else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, token: token, timeout: 180)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
        return data
    }

    func generateAnchor(
        baseURL: String,
        token: String,
        name: String,
        instruction: String,
        regenerateId: String? = nil
    ) async throws -> RelayVoiceAnchor {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/anchors/generate") else {
            throw BreezeRelayError.invalidURL
        }
        var body: [String: Any] = ["name": name, "instruction": instruction]
        if let regenerateId, !regenerateId.isEmpty { body["id"] = regenerateId }
        var req = makeRequest(url: url, method: "POST", token: token, timeout: 180)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
        struct Resp: Codable { let anchor: RelayVoiceAnchor }
        guard let decoded = try? JSONDecoder().decode(Resp.self, from: data) else {
            throw BreezeRelayError.decodingError
        }
        return decoded.anchor
    }

    func uploadAnchor(
        baseURL: String,
        token: String,
        name: String,
        refText: String,
        audioURL: URL
    ) async throws -> RelayVoiceAnchor {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/anchors/upload") else {
            throw BreezeRelayError.invalidURL
        }
        let accessed = audioURL.startAccessingSecurityScopedResource()
        defer { if accessed { audioURL.stopAccessingSecurityScopedResource() } }
        let raw = try Data(contentsOf: audioURL)
        let body: [String: Any] = [
            "name": name,
            "refText": refText,
            "fileName": audioURL.lastPathComponent,
            "audioBase64": raw.base64EncodedString()
        ]
        var req = makeRequest(url: url, method: "POST", token: token, timeout: 90)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
        struct Resp: Codable { let anchor: RelayVoiceAnchor }
        guard let decoded = try? JSONDecoder().decode(Resp.self, from: data) else {
            throw BreezeRelayError.decodingError
        }
        return decoded.anchor
    }

    func deleteAnchor(baseURL: String, anchorId: String, token: String) async throws {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/anchors/\(anchorId)") else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, method: "DELETE", token: token, timeout: 15)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
    }

    func submitBatch(
        baseURL: String,
        book: Book,
        chapters: [(index: Int, content: ChapterContent)],
        config: BreezeRelayConfig,
        anchorName: String?,
        instructionOverride: String?,
        refAudioURL: URL?,
        skipExisting: Bool = true
    ) async throws -> (batchId: String, count: Int, skippedCount: Int) {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/jobs/batch") else {
            throw BreezeRelayError.invalidURL
        }

        let effectiveInstruction = (instructionOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? instructionOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
            : config.defaultInstruction

        let chapterPayloads: [[String: Any]] = chapters.map { item in
            [
                "chapterId": item.content.id,
                "chapterIndex": item.index,
                "title": AudioPlayerEngine.toSimplified(item.content.title),
                "paragraphs": item.content.paragraphs.map { AudioPlayerEngine.toSimplified($0) }
            ]
        }

        let resolvedProfileName: String
        if let anchorName, !anchorName.isEmpty {
            resolvedProfileName = "Breeze · \(anchorName)"
        } else {
            resolvedProfileName = config.defaultProfileName.isEmpty ? "Windows Breeze" : config.defaultProfileName
        }

        var payload: [String: Any] = [
            "bookId": book.id,
            "bookTitle": AudioPlayerEngine.toSimplified(book.title),
            "profileName": resolvedProfileName,
            "engineMode": config.upstreamMode,
            "voiceAnchorId": config.selectedVoiceAnchorId.isEmpty ? "fixed_storyteller" : config.selectedVoiceAnchorId,
            "instruction": effectiveInstruction,
            "cfgScale": min(config.cfgScale, 2.0),
            "refText": config.refText,
            "maxCharsPerChunk": config.maxCharsPerChunk,
            "paragraphPauseMs": config.paragraphPauseMs,
            "skipExisting": skipExisting,
            "chapters": chapterPayloads
        ]
        if let seed = config.seed {
            payload["seed"] = seed
        }
        if let refAudioURL, let refData = try? Data(contentsOf: refAudioURL), !refData.isEmpty,
           !config.refText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["refAudioBase64"] = refData.base64EncodedString()
            payload["refAudioName"] = refAudioURL.lastPathComponent
        }

        var req = makeRequest(url: url, method: "POST", token: config.token, timeout: 90)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)

        struct BatchResp: Codable {
            let batchId: String
            let count: Int
            let skippedCount: Int?
        }
        guard let parsed = try? JSONDecoder().decode(BatchResp.self, from: data) else {
            throw BreezeRelayError.decodingError
        }
        return (parsed.batchId, parsed.count, parsed.skippedCount ?? 0)
    }

    func fetchJobs(baseURL: String, token: String, bookId: String? = nil) async throws -> [RemoteRelayJob] {
        let norm = BreezeRelayConfig.normalize(baseURL)
        var urlStr = "\(norm)/api/jobs"
        if let bookId, !bookId.isEmpty {
            urlStr += "?bookId=\(bookId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? bookId)"
        }
        guard let url = URL(string: urlStr) else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, token: token, timeout: 20)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)

        struct JobsResp: Codable { let jobs: [RemoteRelayJob] }
        guard let parsed = try? JSONDecoder().decode(JobsResp.self, from: data) else {
            throw BreezeRelayError.decodingError
        }
        return parsed.jobs
    }

    func clearJobs(baseURL: String, scope: String, bookId: String? = nil, token: String) async throws -> Int {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/jobs/clear") else {
            throw BreezeRelayError.invalidURL
        }
        var body: [String: Any] = ["scope": scope]
        if let bookId, !bookId.isEmpty { body["bookId"] = bookId }
        var req = makeRequest(url: url, method: "POST", token: token, timeout: 25)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
        struct ClearResp: Codable { let deletedCount: Int }
        return (try? JSONDecoder().decode(ClearResp.self, from: data))?.deletedCount ?? 0
    }

    func cancelJob(baseURL: String, jobId: String, token: String) async throws {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/jobs/\(jobId)/cancel") else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, method: "POST", token: token, timeout: 15)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
    }

    func deleteJob(baseURL: String, jobId: String, token: String) async throws {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let url = URL(string: "\(norm)/api/jobs/\(jobId)") else {
            throw BreezeRelayError.invalidURL
        }
        let req = makeRequest(url: url, method: "DELETE", token: token, timeout: 15)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validateHTTP(resp, data: data)
    }

    func downloadCompletedAudio(
        baseURL: String,
        job: RemoteRelayJob,
        token: String
    ) async throws -> (audioData: Data, ext: String, segments: [AudioTimelineSegment]) {
        let norm = BreezeRelayConfig.normalize(baseURL)
        guard let audioURL = URL(string: "\(norm)/api/jobs/\(job.id)/audio"),
              let timelineURL = URL(string: "\(norm)/api/jobs/\(job.id)/timeline") else {
            throw BreezeRelayError.invalidURL
        }

        let audioReq = makeRequest(url: audioURL, token: token, timeout: 180)
        let (audioData, audioResp) = try await URLSession.shared.data(for: audioReq)
        try validateHTTP(audioResp, data: audioData)

        let ext = (job.audioFileName as NSString).pathExtension.lowercased()
        let finalExt = ext.isEmpty ? "m4a" : ext

        var segments: [AudioTimelineSegment] = []
        let tlReq = makeRequest(url: timelineURL, token: token, timeout: 20)
        if let (tlData, tlResp) = try? await URLSession.shared.data(for: tlReq),
           let http = tlResp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
            struct TLResp: Codable { let segments: [AudioTimelineSegment] }
            if let decoded = try? JSONDecoder().decode(TLResp.self, from: tlData) {
                segments = decoded.segments
            }
        }
        return (audioData, finalExt, segments)
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 401 {
            throw BreezeRelayError.unauthorized
        }
        if !(200...299).contains(http.statusCode) {
            let msg = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw BreezeRelayError.httpError(http.statusCode, msg)
        }
    }
}

@Observable
@MainActor
final class BreezeRelayStore {
    var config: BreezeRelayConfig {
        didSet { saveConfig() }
    }
    var remoteJobs: [RemoteRelayJob] = []
    var voiceAnchors: [RelayVoiceAnchor] = RelayVoiceAnchor.fallbackBuiltins

    // Live network & smart auto-route telemetry
    var networkKind: RelayNetworkKind = .wifi
    var activeRoute: ResolvedRelayRoute?
    var lastBeaconSyncAt: String?

    var isRefreshing = false
    var isSubmitting = false
    var isGeneratingAnchor = false
    var auditioningAnchorId: String?
    var pullingJobIds: Set<String> = []
    var lastStatusMessage: String?
    var lastErrorMessage: String?

    private let defaultsKey = "DuoReader.BreezeRelayConfig.v1"
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "org.example.duoreader.netmonitor")
    private var lastRouteVerifiedAt: Date = .distantPast

    var selectedAnchor: RelayVoiceAnchor? {
        voiceAnchors.first(where: { $0.id == config.selectedVoiceAnchorId }) ?? voiceAnchors.first
    }

    var effectiveDisplayURL: String {
        activeRoute?.baseURL ?? config.normalizedBaseURL
    }

    var groupedJobsByBook: [RelayBookGroup] {
        var bucket: [String: [RemoteRelayJob]] = [:]
        var latestByBook: [String: String] = [:]
        for job in remoteJobs {
            bucket[job.bookId, default: []].append(job)
            if let existing = latestByBook[job.bookId] {
                if job.updatedAt > existing { latestByBook[job.bookId] = job.updatedAt }
            } else {
                latestByBook[job.bookId] = job.updatedAt
            }
        }
        return bucket.map { bookId, list in
            let sorted = list.sorted {
                if $0.chapterIndex != $1.chapterIndex { return $0.chapterIndex < $1.chapterIndex }
                return $0.createdAt > $1.createdAt
            }
            let title = AudioPlayerEngine.toSimplified(sorted.first?.bookTitle ?? "未知小说")
            return RelayBookGroup(bookId: bookId, bookTitle: title, jobs: sorted)
        }.sorted { a, b in
            (latestByBook[a.bookId] ?? "") > (latestByBook[b.bookId] ?? "")
        }
    }

    var completedJobsCount: Int {
        remoteJobs.filter { $0.status == "completed" }.count
    }

    var historyJobsCount: Int {
        remoteJobs.filter { $0.status == "completed" || $0.status == "failed" || $0.status == "cancelled" }.count
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           var decoded = try? JSONDecoder().decode(BreezeRelayConfig.self, from: data) {
            if decoded.baseURL.contains("your-ddns.example.com") {
                decoded.baseURL = BreezeRelayConfig.default.baseURL
            }
            if decoded.selectedVoiceAnchorId.isEmpty {
                decoded.selectedVoiceAnchorId = "fixed_storyteller"
            }
            if decoded.discoveryURL.isEmpty {
                decoded.discoveryURL = BreezeRelayConfig.defaultDiscoveryURL
            }
            if decoded.tunnelURL.isEmpty || decoded.tunnelURL.contains("trycloudflare.com") {
                decoded.tunnelURL = BreezeRelayConfig.defaultCloudRelayURL
            }
            self.config = decoded
        } else {
            self.config = .default
        }
        startNetworkMonitor()
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let kind: RelayNetworkKind
            if path.status != .satisfied {
                kind = .offline
            } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                kind = .wifi
            } else if path.usesInterfaceType(.cellular) {
                kind = .cellular
            } else {
                kind = .other
            }
            Task { @MainActor in
                guard let self else { return }
                let changed = (self.networkKind != kind)
                self.networkKind = kind
                if changed {
                    // Network changed (e.g. walked outside Wi-Fi -> 5G!): clear cached route & warm up the new best route!
                    self.activeRoute = nil
                    self.lastRouteVerifiedAt = .distantPast
                    if kind != .offline && self.config.autoRouteEnabled {
                        Task {
                            _ = try? await self.resolveActiveRoute(forceReprobe: true)
                        }
                    }
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    private func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    // MARK: - Smart Network-Aware Route Resolver (LAN vs Dynamic Public IPv6 / IPv4 / Tunnel!)

    func resolveActiveRoute(forceReprobe: Bool = false) async throws -> (ResolvedRelayRoute, RelayHealthResponse?) {
        // Manual fixed-URL override mode
        if !config.autoRouteEnabled {
            let norm = config.normalizedBaseURL
            guard !norm.isEmpty else { throw BreezeRelayError.invalidURL }
            let route = ResolvedRelayRoute(kind: .custom, baseURL: norm, latencyMs: 0)
            activeRoute = route
            return (route, nil)
        }

        // Reuse recently verified healthy route (< 90s old) unless forced
        if !forceReprobe, let cached = activeRoute, Date().timeIntervalSince(lastRouteVerifiedAt) < 90 {
            return (cached, nil)
        }

        let token = config.token

        // 1. On Wi-Fi: try home LAN FIRST with snappy 1.2s timeout -> ~10ms instant connect at home!
        if networkKind == .wifi || networkKind == .other {
            let lanTarget = config.lanURL.isEmpty ? config.baseURL : config.lanURL
            if let (route, health) = await BreezeRelayClient.shared.probeSingleRoute(
                kind: .lan,
                baseURL: lanTarget,
                token: token,
                timeout: 1.2
            ) {
                if health.service == "AUTH_401" { throw BreezeRelayError.unauthorized }
                applyHealthyRoute(route, health: health)
                return (route, health)
            }
        }

        // Probe configured remote routes.
        let externalCandidates: [(RelayRouteKind, String)] = [
            (.tunnel, config.tunnelURL),
            (.publicIPv6, config.ipv6URL),
            (.publicIPv4, config.publicURL)
        ]
        if let (route, health) = await BreezeRelayClient.shared.raceRoutes(externalCandidates, token: token, timeout: 6.5) {
            if health.service == "AUTH_401" { throw BreezeRelayError.unauthorized }
            applyHealthyRoute(route, health: health)
            return (route, health)
        }

        // 3. Fallback: pull dynamic IP beacon (if configured & reachable) and re-race!
        if let beacon = await BreezeRelayClient.shared.fetchDynamicBeacon(discoveryURL: config.discoveryURL) {
            mergeBeaconEndpoints(beacon)
            var refreshedCandidates: [(RelayRouteKind, String)] = [
                (.tunnel, config.tunnelURL),
                (.publicIPv6, config.ipv6URL),
                (.publicIPv4, config.publicURL)
            ]
            if networkKind == .wifi {
                refreshedCandidates.append((.lan, config.lanURL))
            }
            if let (route, health) = await BreezeRelayClient.shared.raceRoutes(refreshedCandidates, token: token, timeout: 6.5) {
                if health.service == "AUTH_401" { throw BreezeRelayError.unauthorized }
                applyHealthyRoute(route, health: health)
                return (route, health)
            }
        }

        // 4. Final fallback: try custom baseURL if different from above
        let fallback = config.normalizedBaseURL
        if !fallback.isEmpty,
           let (route, health) = await BreezeRelayClient.shared.probeSingleRoute(kind: .custom, baseURL: fallback, token: token, timeout: 4.5) {
            if health.service == "AUTH_401" { throw BreezeRelayError.unauthorized }
            applyHealthyRoute(route, health: health)
            return (route, health)
        }

        // 5. Distinguish "cloud relay reachable but home Windows PC is asleep/offline (HTTP 502/503)"
        if await isCloudGatewayAliveButHomePCDead(cloudURL: config.tunnelURL.isEmpty ? BreezeRelayConfig.defaultCloudRelayURL : config.tunnelURL) {
            throw BreezeRelayError.allRoutesUnreachable("HTTPS 中转已连通，但家里 Windows 电脑目前处于关机/休眠或未联网状态")
        }

        let summary = "当前网络：\(networkKind.rawValue)；已尝试局域网、自建 HTTPS 中转与公网直连"
        throw BreezeRelayError.allRoutesUnreachable(summary)
    }

    private func isCloudGatewayAliveButHomePCDead(cloudURL: String) async -> Bool {
        let norm = BreezeRelayConfig.normalize(cloudURL)
        guard !norm.isEmpty, let url = URL(string: "\(norm)/api/health") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse {
            return http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504
        }
        return false
    }

    private func applyHealthyRoute(_ route: ResolvedRelayRoute, health: RelayHealthResponse) {
        activeRoute = route
        lastRouteVerifiedAt = Date()
        config.baseURL = route.baseURL
        // Opportunistically learn fresh dynamic IPv4 / IPv6 / Tunnel from Windows /api/health while connected!
        if let lan = health.lanURL, !lan.isEmpty { config.lanURL = lan }
        if let v4 = health.ipv4URL, !v4.isEmpty, BreezeRelayConfig.isLiteralIPv4URL(config.publicURL) || config.publicURL.isEmpty {
            config.publicURL = v4
        }
        if let v6 = health.ipv6URL, !v6.isEmpty { config.ipv6URL = v6 }
        if let tun = health.tunnelURL, !tun.isEmpty {
            if !tun.contains("trycloudflare.com") || config.tunnelURL.isEmpty {
                config.tunnelURL = tun
            }
        }
    }

    private func mergeBeaconEndpoints(_ beacon: RelayEndpointBeacon) {
        if let lan = beacon.lanURL, !lan.isEmpty { config.lanURL = lan }
        if let v4 = beacon.ipv4URL, !v4.isEmpty, BreezeRelayConfig.isLiteralIPv4URL(config.publicURL) || config.publicURL.isEmpty {
            config.publicURL = v4
        }
        if let v6 = beacon.ipv6URL, !v6.isEmpty { config.ipv6URL = v6 }
        if let tun = beacon.tunnelURL, !tun.isEmpty {
            if !tun.contains("trycloudflare.com") || config.tunnelURL.isEmpty {
                config.tunnelURL = tun
            }
        }
        lastBeaconSyncAt = beacon.updatedAt
    }

    /// Executes any Relay API call on the optimal route; if network switched mid-session, auto re-resolves & retries once!
    private func withAutoRoute<T>(_ operation: (String) async throws -> T) async throws -> T {
        let (route, _) = try await resolveActiveRoute(forceReprobe: false)
        do {
            return try await operation(route.baseURL)
        } catch let err as BreezeRelayError {
            throw err
        } catch {
            // Network drop / interface switch / dynamic IP rotation -> force full re-probe + beacon sync and retry!
            activeRoute = nil
            lastRouteVerifiedAt = .distantPast
            let (freshRoute, _) = try await resolveActiveRoute(forceReprobe: true)
            return try await operation(freshRoute.baseURL)
        }
    }

    // MARK: - High-Level Actions (All Automatically Network-Aware!)

    func testRelayConnection() async {
        isRefreshing = true
        lastErrorMessage = nil
        lastStatusMessage = nil
        do {
            let (route, probedHealth) = try await resolveActiveRoute(forceReprobe: true)
            let health: RelayHealthResponse
            if let probedHealth {
                health = probedHealth
            } else {
                health = try await BreezeRelayClient.shared.checkHealth(baseURL: route.baseURL, token: config.token)
            }
            let codec = (health.ffmpegEnabled == true) ? "AAC M4A 压缩" : "WAV 24kHz"
            let anc = health.anchorCount ?? voiceAnchors.count
            var cacheNote = ""
            if let mb = health.audioDiskMB {
                let cnt = health.audioFileCount ?? 0
                let retainH = health.pulledRetainHours ?? 24
                let retainD = health.retainDays ?? 7
                cacheNote = String(format: " · 电脑缓存 %.1fMB(%d文件，拉取后%dh/过期%d天自动清)", mb, cnt, retainH, retainD)
            }
            lastStatusMessage = "已通过【\(route.kind.rawValue)】连通 (\(route.latencyMs)ms)！固定音色 \(anc) 个 · 队列：合成中 \(health.generating ?? 0) / 排队 \(health.queued ?? 0) / 已完成 \(health.completed ?? 0)（\(codec)）\(cacheNote)"
            await refreshAnchors()
            await refreshJobs()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        isRefreshing = false
    }

    func refreshAnchors() async {
        if let list = try? await withAutoRoute({ baseURL in
            try await BreezeRelayClient.shared.fetchAnchors(baseURL: baseURL, token: config.token)
        }), !list.isEmpty {
            voiceAnchors = list
            if !list.contains(where: { $0.id == config.selectedVoiceAnchorId }), let first = list.first {
                config.selectedVoiceAnchorId = first.id
            }
        }
    }

    func auditionAnchor(_ anchor: RelayVoiceAnchor, audioEngine: AudioPlayerEngine) async {
        guard auditioningAnchorId == nil else { return }
        auditioningAnchorId = anchor.id
        lastErrorMessage = nil
        do {
            let wav = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.fetchAnchorAudio(baseURL: baseURL, anchorId: anchor.id, token: config.token)
            }
            audioEngine.playPreviewWAV(wav)
            await refreshAnchors()
        } catch {
            lastErrorMessage = "试听固定音色失败：\(error.localizedDescription)"
        }
        auditioningAnchorId = nil
    }

    func generateNewAnchor(name: String, instruction: String, audioEngine: AudioPlayerEngine) async {
        isGeneratingAnchor = true
        lastErrorMessage = nil
        do {
            let created = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.generateAnchor(
                    baseURL: baseURL,
                    token: config.token,
                    name: name,
                    instruction: instruction
                )
            }
            await refreshAnchors()
            config.selectedVoiceAnchorId = created.id
            config.defaultProfileName = "Breeze · \(created.name)"
            lastStatusMessage = "已生成并锁定固定音色「\(created.name)」，之后所有章节都会统一使用该声纹！"
            if let wav = try? await withAutoRoute({ baseURL in
                try await BreezeRelayClient.shared.fetchAnchorAudio(baseURL: baseURL, anchorId: created.id, token: config.token)
            }) {
                audioEngine.playPreviewWAV(wav)
            }
        } catch {
            lastErrorMessage = "生成固定音色失败：\(error.localizedDescription)"
        }
        isGeneratingAnchor = false
    }

    func regenerateAnchor(_ anchor: RelayVoiceAnchor, audioEngine: AudioPlayerEngine) async {
        isGeneratingAnchor = true
        lastErrorMessage = nil
        do {
            let updated = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.generateAnchor(
                    baseURL: baseURL,
                    token: config.token,
                    name: anchor.name,
                    instruction: anchor.instruction,
                    regenerateId: anchor.id
                )
            }
            await refreshAnchors()
            lastStatusMessage = "已重新抽卡并锁定「\(updated.name)」的新声纹！"
            if let wav = try? await withAutoRoute({ baseURL in
                try await BreezeRelayClient.shared.fetchAnchorAudio(baseURL: baseURL, anchorId: updated.id, token: config.token)
            }) {
                audioEngine.playPreviewWAV(wav)
            }
        } catch {
            lastErrorMessage = "重新生成失败：\(error.localizedDescription)"
        }
        isGeneratingAnchor = false
    }

    func uploadCustomAnchor(name: String, refText: String, audioURL: URL, audioEngine: AudioPlayerEngine) async {
        isGeneratingAnchor = true
        lastErrorMessage = nil
        do {
            let created = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.uploadAnchor(
                    baseURL: baseURL,
                    token: config.token,
                    name: name,
                    refText: refText,
                    audioURL: audioURL
                )
            }
            await refreshAnchors()
            config.selectedVoiceAnchorId = created.id
            config.defaultProfileName = "Breeze · \(created.name)"
            lastStatusMessage = "已永久保存克隆固定音色「\(created.name)」，所有章节都将锁定此音色！"
            if let wav = try? await withAutoRoute({ baseURL in
                try await BreezeRelayClient.shared.fetchAnchorAudio(baseURL: baseURL, anchorId: created.id, token: config.token)
            }) {
                audioEngine.playPreviewWAV(wav)
            }
        } catch {
            lastErrorMessage = "上传固定音色失败：\(error.localizedDescription)"
        }
        isGeneratingAnchor = false
    }

    func deleteCustomAnchor(_ anchor: RelayVoiceAnchor) async {
        do {
            try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.deleteAnchor(baseURL: baseURL, anchorId: anchor.id, token: config.token)
            }
            await refreshAnchors()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func refreshJobs() async {
        isRefreshing = true
        do {
            remoteJobs = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.fetchJobs(baseURL: baseURL, token: config.token)
            }
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        isRefreshing = false
    }

    /// Active or already-completed chapter IDs currently on Windows for a given book.
    /// Failed / cancelled chapters are intentionally excluded so auto-fill regenerates them!
    func remoteActiveOrCompletedChapterIds(for bookId: String) -> Set<String> {
        Set(
            remoteJobs
                .filter { job in
                    job.bookId == bookId && (job.status == "queued" || job.status == "generating" || job.status == "completed")
                }
                .map(\.chapterId)
        )
    }

    /// Computes which chapters in `chapterIndices` already have generated audio (locally or on Windows)
    /// and which missing chapters need to be synthesized.
    func planBatch(
        book: Book,
        chapterIndices: [Int],
        store: LibraryStore,
        skipExisting: Bool = true
    ) -> RelayBatchPlan {
        var seen = Set<Int>()
        let normalized = chapterIndices
            .filter { $0 >= 0 && $0 < book.chapters.count && seen.insert($0).inserted }
            .sorted()

        guard skipExisting else {
            return RelayBatchPlan(
                requestedIndices: normalized,
                missingIndices: normalized,
                skippedLocalCount: 0,
                skippedRemoteCount: 0
            )
        }

        let remoteIds = remoteActiveOrCompletedChapterIds(for: book.id)
        var missing: [Int] = []
        var skippedLocal = 0
        var skippedRemote = 0

        for idx in normalized {
            let meta = book.chapters[idx]
            if store.hasValidLocalAudioTrack(bookId: book.id, chapterId: meta.id) {
                skippedLocal += 1
            } else if remoteIds.contains(meta.id) {
                skippedRemote += 1
            } else {
                missing.append(idx)
            }
        }

        return RelayBatchPlan(
            requestedIndices: normalized,
            missingIndices: missing,
            skippedLocalCount: skippedLocal,
            skippedRemoteCount: skippedRemote
        )
    }

    /// Starting from `fromStartIndex` (0-based), scans forward through the book, automatically skipping
    /// chapters that already have generated audio (local or remote), and returns the 1-based end chapter
    /// number needed to cover `targetMissingCount` ungenerated chapters (clamped to end of book).
    func suggestedEndChapterForMissingCount(
        book: Book,
        fromStartIndex: Int,
        targetMissingCount: Int,
        store: LibraryStore
    ) -> Int {
        guard !book.chapters.isEmpty else { return 1 }
        let start = max(0, min(book.chapters.count - 1, fromStartIndex))
        let remoteIds = remoteActiveOrCompletedChapterIds(for: book.id)
        var foundMissing = 0
        var lastMissingIdx = start
        for idx in start..<book.chapters.count {
            let meta = book.chapters[idx]
            let hasLocal = store.hasValidLocalAudioTrack(bookId: book.id, chapterId: meta.id)
            let hasRemote = remoteIds.contains(meta.id)
            if !hasLocal && !hasRemote {
                foundMissing += 1
                lastMissingIdx = idx
                if foundMissing >= targetMissingCount {
                    return lastMissingIdx + 1
                }
            }
        }
        return book.chapters.count
    }

    /// Returns the 1-based chapter number of the first ungenerated chapter at or after `fromStartIndex`, or nil if all remaining chapters are generated.
    func firstMissingChapterNumber(
        book: Book,
        fromStartIndex: Int,
        store: LibraryStore
    ) -> Int? {
        guard !book.chapters.isEmpty else { return nil }
        let start = max(0, min(book.chapters.count - 1, fromStartIndex))
        let remoteIds = remoteActiveOrCompletedChapterIds(for: book.id)
        for idx in start..<book.chapters.count {
            let meta = book.chapters[idx]
            if !store.hasValidLocalAudioTrack(bookId: book.id, chapterId: meta.id),
               !remoteIds.contains(meta.id) {
                return idx + 1
            }
        }
        return nil
    }

    func submitChapters(
        book: Book,
        chapterIndices: [Int],
        instructionOverride: String? = nil,
        skipExisting: Bool = true,
        store: LibraryStore
    ) async {
        isSubmitting = true
        lastErrorMessage = nil
        lastStatusMessage = nil

        // Sync remote queue first when auto-skipping so already-queued/completed Windows jobs are accurately skipped!
        if skipExisting {
            if let latest = try? await withAutoRoute({ baseURL in
                try await BreezeRelayClient.shared.fetchJobs(baseURL: baseURL, token: config.token)
            }) {
                remoteJobs = latest
            }
        }

        let plan = planBatch(book: book, chapterIndices: chapterIndices, store: store, skipExisting: skipExisting)
        guard !plan.requestedIndices.isEmpty else {
            lastErrorMessage = "所选章节为空，无法提交。"
            isSubmitting = false
            return
        }

        if skipExisting && plan.missingIndices.isEmpty {
            lastStatusMessage = "所选 \(plan.requestedIndices.count) 章均已有听书音频或在队列中（手机已缓存 \(plan.skippedLocalCount) 章 · Windows 已有 \(plan.skippedRemoteCount) 章），已全部自动跳过，无需重复生成！"
            isSubmitting = false
            return
        }

        var payloads: [(index: Int, content: ChapterContent)] = []
        for idx in plan.missingIndices {
            guard let meta = book.chapters[safe: idx],
                  let content = store.loadChapterContent(bookId: book.id, chapterId: meta.id) else { continue }
            payloads.append((idx, content))
        }
        guard !payloads.isEmpty else {
            lastErrorMessage = "待补全的章节正文为空，无法提交。"
            isSubmitting = false
            return
        }

        let refURL = store.referenceAudioURL(filename: config.refAudioFilename)
        let anchorName = selectedAnchor?.name

        do {
            let res = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.submitBatch(
                    baseURL: baseURL,
                    book: book,
                    chapters: payloads,
                    config: config,
                    anchorName: anchorName,
                    instructionOverride: instructionOverride,
                    refAudioURL: refURL,
                    skipExisting: skipExisting
                )
            }
            let voiceLabel = anchorName ?? "固定男声"
            let routeLabel = activeRoute?.kind.rawValue ?? "自动通道"
            let totalRemoteSkipped = plan.skippedRemoteCount + res.skippedCount
            let totalSkipped = plan.skippedLocalCount + totalRemoteSkipped
            if res.count == 0 {
                lastStatusMessage = "所选章节均已存在于 Windows 队列或手机本地（共跳过 \(totalSkipped) 章），无需重复合成！"
            } else if totalSkipped > 0 {
                let firstCh = plan.firstMissingChapterNumber ?? (payloads.first!.index + 1)
                let lastCh = plan.lastMissingChapterNumber ?? (payloads.last!.index + 1)
                lastStatusMessage = "已通过【\(routeLabel)】锁定「\(voiceLabel)」：自动跳过已生成 \(totalSkipped) 章（手机 \(plan.skippedLocalCount) · 电脑 \(totalRemoteSkipped)），自动补全派发 \(res.count) 章（第 \(firstCh)–\(lastCh) 章区间）！"
            } else {
                lastStatusMessage = "已通过【\(routeLabel)】锁定「\(voiceLabel)」派发 \(res.count) 章至 Windows 后台合成！可锁屏随时拉取。"
            }
            await refreshJobs()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        isSubmitting = false
    }

    func pullJob(_ job: RemoteRelayJob, store: LibraryStore) async {
        guard job.status == "completed", !pullingJobIds.contains(job.id) else { return }
        pullingJobIds.insert(job.id)
        defer { pullingJobIds.remove(job.id) }

        do {
            let downloaded = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.downloadCompletedAudio(baseURL: baseURL, job: job, token: config.token)
            }
            let fileName = "\(job.chapterId)_relay_\(Int(Date().timeIntervalSince1970)).\(downloaded.ext)"
            let destURL = store.audioFileURL(bookId: job.bookId, audioFileName: fileName)
            try downloaded.audioData.write(to: destURL, options: .atomic)

            if let old = store.audioTrack(bookId: job.bookId, chapterId: job.chapterId) {
                try? FileManager.default.removeItem(at: store.audioFileURL(for: old))
            }

            let track = ChapterAudioTrack(
                bookId: job.bookId,
                chapterId: job.chapterId,
                chapterIndex: job.chapterIndex,
                chapterTitle: AudioPlayerEngine.toSimplified(job.chapterTitle),
                profileName: job.profileName,
                engine: .breezeRelay,
                audioFileName: fileName,
                duration: job.duration,
                fileSizeBytes: Int64(downloaded.audioData.count),
                createdAt: Date(),
                segments: downloaded.segments
            )
            store.registerAudioTrack(track)
            lastStatusMessage = "已拉取《\(AudioPlayerEngine.toSimplified(job.chapterTitle))》到手机离线书库！"
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "拉取失败：\(error.localizedDescription)"
        }
    }

    func pullAllCompleted(store: LibraryStore) async {
        let ready = remoteJobs.filter { job in
            job.status == "completed" && store.audioTrack(bookId: job.bookId, chapterId: job.chapterId)?.engine != .breezeRelay
        }
        guard !ready.isEmpty else {
            lastStatusMessage = "所有已完成的章节都已拉取到手机了。"
            return
        }
        for job in ready {
            await pullJob(job, store: store)
        }
        lastStatusMessage = "已批量拉取 \(ready.count) 个已完成章节到手机离线听书！"
    }

    func pullCompletedForBook(bookId: String, store: LibraryStore) async {
        let ready = remoteJobs.filter { job in
            job.bookId == bookId && job.status == "completed" && !store.hasValidLocalAudioTrack(bookId: job.bookId, chapterId: job.chapterId, requireBreeze: true)
        }
        guard !ready.isEmpty else {
            lastStatusMessage = "本书已完成的远程章节均已拉取到手机了。"
            return
        }
        for job in ready {
            await pullJob(job, store: store)
        }
        lastStatusMessage = "已拉取本书 \(ready.count) 个已完成章节到手机！"
    }

    func clearCompletedJobs(bookId: String? = nil) async {
        do {
            let deleted = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.clearJobs(baseURL: baseURL, scope: "completed", bookId: bookId, token: config.token)
            }
            lastStatusMessage = "已清空 \(deleted) 条已完成队列记录（不影响已拉取到手机的本地音频）。"
            lastErrorMessage = nil
            await refreshJobs()
        } catch {
            lastErrorMessage = "清空已完成失败：\(error.localizedDescription)"
        }
    }

    func clearHistoryJobs(bookId: String? = nil) async {
        do {
            let deleted = try await withAutoRoute { baseURL in
                try await BreezeRelayClient.shared.clearJobs(baseURL: baseURL, scope: "history", bookId: bookId, token: config.token)
            }
            lastStatusMessage = "已清除 \(deleted) 条历史队列记录（已完成/失败/已取消），进行中的任务不受影响。"
            lastErrorMessage = nil
            await refreshJobs()
        } catch {
            lastErrorMessage = "清除历史队列失败：\(error.localizedDescription)"
        }
    }

    func cancelRemoteJob(_ job: RemoteRelayJob) async {
        _ = try? await withAutoRoute { baseURL in
            try await BreezeRelayClient.shared.cancelJob(baseURL: baseURL, jobId: job.id, token: config.token)
        }
        await refreshJobs()
    }

    func deleteRemoteJob(_ job: RemoteRelayJob) async {
        _ = try? await withAutoRoute { baseURL in
            try await BreezeRelayClient.shared.deleteJob(baseURL: baseURL, jobId: job.id, token: config.token)
        }
        remoteJobs.removeAll { $0.id == job.id }
    }
}
