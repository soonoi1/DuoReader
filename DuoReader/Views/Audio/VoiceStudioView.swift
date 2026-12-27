import SwiftUI
import UniformTypeIdentifiers

struct VoiceStudioView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(DubbingQueueManager.self) private var dubbingManager
    @Environment(BreezeRelayStore.self) private var relayStore

    @State private var studioTab: Int = 0 // 0 = 开源离线男声, 1 = Windows 中转批量, 2 = 缓存与直连管理

    // Audition state
    @State private var auditioningVoiceId: String?
    @State private var auditionError: String?

    // Relay batch dispatch & queue management state
    @State private var selectedBookId: String = ""
    @State private var relayStartText: String = "1"
    @State private var relayEndText: String = "10"
    @State private var relaySkipExisting: Bool = true
    @State private var relayCustomInstruction: String = ""
    @State private var showRelayGuide = false
    @State private var showRelayRefPicker = false
    @State private var expandedRelayBookIds: Set<String> = []
    @State private var showConfirmClearCompleted = false
    @State private var showConfirmClearHistory = false
    @State private var showCreateAnchorSheet = false
    @State private var showUploadAnchorSheet = false
    @State private var newAnchorName = ""
    @State private var newAnchorInstruction = "沉稳富有磁性的中文男声，语速平稳，娓娓道来，适合长篇玄幻修仙听书。"
    @State private var uploadAnchorName = ""
    @State private var uploadAnchorRefText = ""
    @State private var uploadAnchorFileURL: URL?
    @State private var showAnchorFileImporter = false

    // Direct profile editor & audition
    @State private var editingProfile: VoiceProfile?
    @State private var isCreatingNewProfile = false
    @State private var auditioningProfileId: String?
    @State private var directAuditionMessage: String?
    @State private var showConfirmClearAllAudio = false

    private var selectedBook: Book? {
        store.books.first(where: { $0.id == selectedBookId }) ?? store.books.first
    }

    private var parsedRelayStart: Int {
        guard let total = selectedBook?.chapters.count, total > 0 else { return 1 }
        return max(1, min(total, Int(relayStartText) ?? 1))
    }

    private var parsedRelayEnd: Int {
        guard let total = selectedBook?.chapters.count, total > 0 else { return 1 }
        return max(parsedRelayStart, min(total, Int(relayEndText) ?? total))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("工作台", selection: $studioTab) {
                    Text("开源离线男声").tag(0)
                    Text("Breeze 中转").tag(1)
                    Text("管理与缓存").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if studioTab == 0 {
                    offlineMaleVoicesList
                } else if studioTab == 1 {
                    windowsRelayList
                } else {
                    cacheAndDirectManagementList
                }
            }
            .navigationTitle("AI 配音与语音包")
            .onAppear {
                if selectedBookId.isEmpty, let first = store.books.first {
                    selectedBookId = first.id
                    relayStartText = "\(min(max(1, first.currentChapterIndex + 1), max(1, first.chapters.count)))"
                    relayEndText = "\(max(1, first.chapters.count))"
                }
            }
            .onChange(of: selectedBookId) { _, _ in
                if let b = selectedBook {
                    relayStartText = "\(min(max(1, b.currentChapterIndex + 1), max(1, b.chapters.count)))"
                    relayEndText = "\(max(1, b.chapters.count))"
                }
            }
            .onChange(of: studioTab) { _, newTab in
                if newTab == 1 {
                    Task {
                        await relayStore.refreshAnchors()
                        await relayStore.refreshJobs()
                    }
                }
            }
            .sheet(item: $editingProfile) { profile in
                VoiceProfileEditorSheet(profile: profile, isNew: isCreatingNewProfile) { saved in
                    store.upsertVoiceProfile(saved)
                }
            }
            .sheet(isPresented: $showRelayGuide) {
                WindowsRelayGuideSheet()
            }
            .sheet(isPresented: $showCreateAnchorSheet) {
                NavigationStack {
                    Form {
                        Section("新固定音色名称") {
                            TextField("例如：洪亮评书男声", text: $newAnchorName)
                        }
                        Section {
                            TextField("输入音色风格描述（仅在首次生成样本时生效，生成后永久锁定声纹）", text: $newAnchorInstruction, axis: .vertical)
                                .lineLimit(3...6)
                        } header: {
                            Text("声音设计描述")
                        } footer: {
                            Text("Windows 端会先用 Breeze 生成一段 8 秒标准声纹样本并永久保存，后续所有章节都将克隆锁定这段声纹，彻底解决前后音色漂移问题。")
                        }
                    }
                    .navigationTitle("生成并锁定新固定音色")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showCreateAnchorSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("生成并锁定") {
                                let name = newAnchorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "自定义固定男声" : newAnchorName.trimmingCharacters(in: .whitespacesAndNewlines)
                                let inst = newAnchorInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
                                showCreateAnchorSheet = false
                                Task {
                                    await relayStore.generateNewAnchor(name: name, instruction: inst, audioEngine: audioEngine)
                                }
                            }
                            .disabled(relayStore.isGeneratingAnchor)
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showUploadAnchorSheet) {
                NavigationStack {
                    Form {
                        Section("固定音色信息") {
                            TextField("音色名称（例如：我喜欢的播音男声）", text: $uploadAnchorName)
                            Button {
                                showAnchorFileImporter = true
                            } label: {
                                Label(uploadAnchorFileURL?.lastPathComponent ?? "选择本地参考音频 (.wav / .m4a / .mp3，5~15秒最佳)", systemImage: "waveform.badge.plus")
                            }
                            TextField("参考音频里说的准确文字 (ref_text，必填)", text: $uploadAnchorRefText, axis: .vertical)
                                .lineLimit(2...5)
                        }
                        Section {
                            Text("上传一次后将永久保存在你的 Windows 固定音色库中，之后手机随时点选即可统一全书声纹。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("上传音频保存为固定音色")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showUploadAnchorSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("上传并锁定") {
                                guard let url = uploadAnchorFileURL else { return }
                                let name = uploadAnchorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "克隆固定男声" : uploadAnchorName.trimmingCharacters(in: .whitespacesAndNewlines)
                                let text = uploadAnchorRefText.trimmingCharacters(in: .whitespacesAndNewlines)
                                showUploadAnchorSheet = false
                                Task {
                                    await relayStore.uploadCustomAnchor(name: name, refText: text, audioURL: url, audioEngine: audioEngine)
                                }
                            }
                            .disabled(uploadAnchorFileURL == nil || uploadAnchorRefText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .fileImporter(
                        isPresented: $showAnchorFileImporter,
                        allowedContentTypes: [.audio, .wav, .mpeg4Audio, .mp3]
                    ) { result in
                        if case .success(let url) = result {
                            uploadAnchorFileURL = url
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .fileImporter(
                isPresented: $showRelayRefPicker,
                allowedContentTypes: [.audio, .wav, .mpeg4Audio, .mp3]
            ) { result in
                if case .success(let url) = result,
                   let stored = try? store.importReferenceAudio(from: url) {
                    relayStore.config.refAudioFilename = stored
                }
            }
            .confirmationDialog("清空全部已完成的队列记录？", isPresented: $showConfirmClearCompleted, titleVisibility: .visible) {
                Button("清空全部已完成记录 (\(relayStore.completedJobsCount))", role: .destructive) {
                    Task { await relayStore.clearCompletedJobs() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清理 Windows 中转服务器上的已完成记录与临时文件，不会影响你已经拉取到手机的离线音频。")
            }
            .confirmationDialog("清除全部历史队列记录？", isPresented: $showConfirmClearHistory, titleVisibility: .visible) {
                Button("清除全部历史记录 (\(relayStore.historyJobsCount))", role: .destructive) {
                    Task { await relayStore.clearHistoryJobs() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清空所有已完成、失败和已取消的历史记录，正在排队或合成中的任务不受影响。")
            }
            .confirmationDialog("清空全部已缓存的章节音频？", isPresented: $showConfirmClearAllAudio, titleVisibility: .visible) {
                Button("全部清空（不影响书籍与语音包）", role: .destructive) {
                    store.deleteAllAudioTracks()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: - TAB 0: GitHub Open-Source Offline Chinese MALE Voices (Zero System TTS!)

    private var offlineMaleVoicesList: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "person.wave.2.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 40, height: 40)
                        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("GitHub 开源神经网络中文男声")
                            .font(.subheadline.weight(.semibold))
                        Text("由 sherpa-onnx 本地离线驱动（已彻底移除机械系统语音，仅保留精选男声）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if let err = auditionError {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }

            Section {
                if store.availableOfflineMaleVoices.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("当前没有启用的离线男声，可点击下方一键恢复内置开源男声包。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("恢复内置开源男声包") {
                            store.restoreBundledVoicePacks()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ForEach(store.availableOfflineMaleVoices) { voice in
                        let isSelected = (store.selectedOfflineMaleVoice?.id == voice.id)
                        HStack(spacing: 12) {
                            Button {
                                store.selectedOfflineMaleVoiceId = voice.id
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(voice.displayName)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text(voice.styleTag)
                                                .font(.caption2.weight(.medium))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                                .foregroundStyle(Color.accentColor)
                                        }
                                        Text(voice.description)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            Button {
                                runAudition(voice)
                            } label: {
                                if auditioningVoiceId == voice.id {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                        .frame(width: 48, height: 28)
                                } else {
                                    Text("试听")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color(.secondarySystemFill), in: Capsule())
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(auditioningVoiceId != nil)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.removeOfflineVoice(id: voice.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("选择默认离线听书男声（左滑可删除单个音色）")
            }

            Section {
                ForEach(store.installedVoicePacks) { pack in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(pack.name)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("~\(pack.approximateSizeMB) MB")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text("\(pack.githubRepo) · \(pack.license)")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                            Text(pack.summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.removeOfflineVoicePack(packId: pack.id)
                        } label: {
                            Label("删除语音包", systemImage: "trash")
                        }
                    }
                }

                if store.hasRemovedBundledPacksOrVoices {
                    Button {
                        store.restoreBundledVoicePacks()
                    } label: {
                        Label("恢复全部内置开源男声语音包", systemImage: "arrow.counterclockwise")
                    }
                }
            } header: {
                Text("已安装的开源男声语音包（左滑可管理/删除）")
            } footer: {
                Text("App 更新升级时会自动保留您已下载的书籍、配音与语音包管理配置，不会清空数据。")
            }
        }
    }

    // MARK: - TAB 1: Windows Breeze Async Public-IP Relay Studio

    private var windowsRelayList: some View {
        @Bindable var relay = relayStore
        return List {
            // 1. Smart Network-Aware Multi-Route Relay Connection Card
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "server.rack")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Windows 智能多路中转合成")
                                .font(.headline)
                            Text("请在下方填写自建中转地址与访问令牌")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Live network environment + active route status pill
                    HStack(spacing: 8) {
                        Label(relayStore.networkKind.rawValue, systemImage: relayStore.networkKind.iconName)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color(.secondarySystemFill), in: Capsule())

                        if let route = relayStore.activeRoute {
                            Label("\(route.kind.rawValue) (\(route.latencyMs)ms)", systemImage: route.kind.iconName)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.14), in: Capsule())
                        } else {
                            Text("待自动匹配最佳通道")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("按网络环境自动匹配线路（含动态公网 IP 追踪）", isOn: $relay.config.autoRouteEnabled)
                        .font(.caption.weight(.medium))

                    if !relay.config.autoRouteEnabled {
                        TextField("https://relay.example.org", text: $relay.config.baseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                    }

                    DisclosureGroup("多线路地址与动态公网 IP 信标配置") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("家里局域网地址 (Wi-Fi 优先)").font(.caption2).foregroundStyle(.secondary)
                            TextField("http://192.0.2.1:7890", text: $relay.config.lanURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)

                            Text("动态公网 IPv6 直连地址（自动更新）").font(.caption2).foregroundStyle(.secondary)
                            TextField("https://[2001:db8::1]", text: $relay.config.ipv6URL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)

                            Text("动态公网 IPv4 / 自定义 DDNS 地址").font(.caption2).foregroundStyle(.secondary)
                            TextField("https://relay.example.org", text: $relay.config.publicURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)

                            Text("动态公网 IP 自动发现信标 URL（家里 IP 变化自动同步）").font(.caption2).foregroundStyle(.secondary)
                            TextField("https://example.org/beacon.json", text: $relay.config.discoveryURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)

                            Text("自建 HTTPS 中转地址").font(.caption2).foregroundStyle(.secondary)
                            TextField("https://relay.example.org", text: $relay.config.tunnelURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)

                            Text("中转访问 Token（与 Windows --token 一致）").font(.caption2).foregroundStyle(.secondary)
                            SecureField("填写自建中转访问令牌", text: $relay.config.token)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)

                    HStack(spacing: 10) {
                        Button {
                            Task { await relayStore.testRelayConnection() }
                        } label: {
                            if relayStore.isRefreshing {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Label("自动匹配最佳通道", systemImage: "antenna.radiowaves.left.and.right")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(relayStore.isRefreshing)

                        Button {
                            showRelayGuide = true
                        } label: {
                            Label("部署与公网说明", systemImage: "terminal")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                    }

                    if let ok = relayStore.lastStatusMessage {
                        Label(ok, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if let err = relayStore.lastErrorMessage {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 4)
            }

            // 2. Fixed Voice Anchor Library (Locks 100% Consistent Timbre Across ALL Chapters!)
            Section {
                ForEach(relayStore.voiceAnchors) { anchor in
                    let isSelected = (relay.config.selectedVoiceAnchorId == anchor.id)
                    HStack(spacing: 10) {
                        Button {
                            relay.config.selectedVoiceAnchorId = anchor.id
                            relay.config.defaultProfileName = "Breeze · \(anchor.name)"
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(anchor.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(anchor.styleTag)
                                            .font(.caption2.weight(.medium))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    Text(anchor.isReady
                                         ? String(format: "已锁定永久声纹样本 (%.1f秒) · 全书每段每章音色统一", anchor.duration)
                                         : "首次使用自动在 Windows 生成并永久锁定声纹样本")
                                        .font(.caption2)
                                        .foregroundStyle(anchor.isReady ? .green : .secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            Task { await relayStore.auditionAnchor(anchor, audioEngine: audioEngine) }
                        } label: {
                            if relayStore.auditioningAnchorId == anchor.id {
                                ProgressView()
                                    .scaleEffect(0.8)
                                    .frame(width: 44, height: 26)
                            } else {
                                Text("试听")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color(.secondarySystemFill), in: Capsule())
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(relayStore.auditioningAnchorId != nil)
                    }
                    .swipeActions(edge: .trailing) {
                        if !anchor.isBuiltin {
                            Button(role: .destructive) {
                                Task { await relayStore.deleteCustomAnchor(anchor) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        Button {
                            Task { await relayStore.regenerateAnchor(anchor, audioEngine: audioEngine) }
                        } label: {
                            Label("重抽音色", systemImage: "dice")
                        }
                        .tint(.orange)
                    }
                }

                if relayStore.isGeneratingAnchor {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.85)
                        Text("Windows 显卡正在生成并锁定固定声纹样本…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        newAnchorName = ""
                        showCreateAnchorSheet = true
                    } label: {
                        Label("新建固定男声", systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(relayStore.isGeneratingAnchor)

                    Button {
                        uploadAnchorName = ""
                        uploadAnchorRefText = ""
                        uploadAnchorFileURL = nil
                        showUploadAnchorSheet = true
                    } label: {
                        Label("上传音频锁定", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(relayStore.isGeneratingAnchor)
                }

                DisclosureGroup("高级参数微调（固定音色建议保持默认）") {
                    Picker("上游引擎", selection: $relay.config.upstreamMode) {
                        Text("Breeze TTS 2").tag("breeze")
                        Text("OpenAI 兼容").tag("openai")
                    }
                    .pickerStyle(.segmented)

                    TextField("辅助情绪指令 (instruction)", text: $relay.config.defaultInstruction, axis: .vertical)
                        .lineLimit(1...3)

                    HStack {
                        Text("音色保真 CFG Scale（越低越贴近固定声纹）")
                            .font(.caption)
                        Spacer()
                        Text(String(format: "%.1f", relay.config.cfgScale))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $relay.config.cfgScale, in: 1.0...2.2, step: 0.1)

                    HStack {
                        Text("Seed")
                        Spacer()
                        TextField("42", value: $relay.config.seed, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                }
                .font(.caption)
            } header: {
                Text("Breeze 固定音色库（解决音色不统一，左滑可重抽/删除）")
            } footer: {
                Text("中转服务已启用永久声纹锚点锁定（ref_audio + ref_text + 低 CFG）：每段每章都引用同一份标准声纹样本，不再出现前后换声。")
            }

            // 3. Batch Submit Chapters to Windows Relay (Auto-Skip Existing + Gap-Fill Forward!)
            if let book = selectedBook {
                let requestedIndices = book.chapters.isEmpty ? [] : Array((parsedRelayStart - 1)..<parsedRelayEnd)
                let batchPlan = relayStore.planBatch(
                    book: book,
                    chapterIndices: requestedIndices,
                    store: store,
                    skipExisting: relaySkipExisting
                )
                let localCachedCount = store.tracksForBook(book.id).count
                let remoteExistingCount = relayStore.remoteActiveOrCompletedChapterIds(for: book.id).count

                Section {
                    Picker("选择小说", selection: $selectedBookId) {
                        ForEach(store.books) { b in
                            Text("\(b.title) (\(b.chapters.count)章)").tag(b.id)
                        }
                    }

                    Text("当前读到第 \(book.currentChapterIndex + 1) 章 · 手机已缓存 \(localCachedCount) 章 · 电脑已有/队列 \(remoteExistingCount) 章")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    // Smart forward gap-filling quick range chips!
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            relayRangeChip(
                                "当前起至末尾",
                                start: min(book.chapters.count, book.currentChapterIndex + 1),
                                end: book.chapters.count
                            )
                            relayGapFillChip("往后补 10 章", book: book, targetMissing: 10)
                            relayGapFillChip("往后补 30 章", book: book, targetMissing: 30)
                            relayGapFillChip("往后补 50 章", book: book, targetMissing: 50)
                            relayRangeChip("全本查漏补缺", start: 1, end: book.chapters.count)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("章节区间：第")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("1", text: $relayStartText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 66)
                        Text("至")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("\(book.chapters.count)", text: $relayEndText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 76)
                        Text("章")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("自动跳过已生成章节（智能补全缺失音频）", isOn: $relaySkipExisting)
                        .font(.subheadline)

                    // Live gap-fill preview banner
                    if !book.chapters.isEmpty {
                        if relaySkipExisting && batchPlan.missingIndices.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(
                                    "区间第 \(parsedRelayStart)–\(parsedRelayEnd) 章均已生成或在队列中（手机 \(batchPlan.skippedLocalCount) · 电脑 \(batchPlan.skippedRemoteCount)），无需重复合成。",
                                    systemImage: "checkmark.seal.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(.green)

                                if let nextMissing = relayStore.firstMissingChapterNumber(
                                    book: book,
                                    fromStartIndex: parsedRelayEnd,
                                    store: store
                                ) {
                                    Button {
                                        relayStartText = "\(nextMissing)"
                                        let nextEnd = relayStore.suggestedEndChapterForMissingCount(
                                            book: book,
                                            fromStartIndex: nextMissing - 1,
                                            targetMissingCount: 10,
                                            store: store
                                        )
                                        relayEndText = "\(nextEnd)"
                                    } label: {
                                        Label("顺延定位到后续首个缺章（第 \(nextMissing) 章起补 10 章）", systemImage: "arrow.right.circle.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        } else if relaySkipExisting && batchPlan.skippedTotalCount > 0 {
                            Label(
                                "所选 \(batchPlan.requestedIndices.count) 章：自动跳过已有 \(batchPlan.skippedTotalCount) 章（手机 \(batchPlan.skippedLocalCount) · 电脑 \(batchPlan.skippedRemoteCount)）→ 将自动补全 \(batchPlan.missingIndices.count) 章（首个待补：第 \(batchPlan.firstMissingChapterNumber ?? parsedRelayStart) 章）",
                                systemImage: "sparkles"
                            )
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        } else {
                            Text("本次将合成第 \(parsedRelayStart)–\(parsedRelayEnd) 章，共 \(batchPlan.missingIndices.count) 章。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    TextField("本次批量专属情绪指令（留空则用上方默认）", text: $relayCustomInstruction, axis: .vertical)
                        .lineLimit(1...3)

                    Button {
                        Task {
                            await relayStore.submitChapters(
                                book: book,
                                chapterIndices: requestedIndices,
                                instructionOverride: relayCustomInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : relayCustomInstruction,
                                skipExisting: relaySkipExisting,
                                store: store
                            )
                        }
                    } label: {
                        HStack {
                            if relayStore.isSubmitting {
                                ProgressView().padding(.trailing, 6)
                                Text("正在校验并派发至 Windows 中转…")
                            } else if relaySkipExisting && batchPlan.missingIndices.isEmpty {
                                Label("区间内章节已全部生成", systemImage: "checkmark.circle.fill")
                            } else if relaySkipExisting && batchPlan.skippedTotalCount > 0 {
                                Label("跳过已有 \(batchPlan.skippedTotalCount) 章 · 自动补全 \(batchPlan.missingIndices.count) 章", systemImage: "paperplane.fill")
                            } else {
                                Label("派发 \(batchPlan.missingIndices.count) 章至 Windows 后台批量合成", systemImage: "paperplane.fill")
                            }
                        }
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(book.chapters.isEmpty || relayStore.isSubmitting || (relaySkipExisting && batchPlan.missingIndices.isEmpty))
                } header: {
                    Text("向 Windows 派发离线批量合成任务（自动跳过已生成）")
                } footer: {
                    Text("支持从任意中间章节往后批量生成，默认自动跳过手机已缓存及 Windows 已完成/排队中的章节，仅自动补全缺失或失败的音频素材；如需覆盖重配，关闭上方开关即可。")
                }
            }

            // 4. Remote Windows Queue (Grouped & Collapsible by Book + Clear Completed & Clear History!)
            Section {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            Task {
                                await relayStore.refreshAnchors()
                                await relayStore.refreshJobs()
                            }
                        } label: {
                            Label("刷新队列", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            Task { await relayStore.pullAllCompleted(store: store) }
                        } label: {
                            Label("拉取全部已完成", systemImage: "arrow.down.to.line")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(relayStore.completedJobsCount == 0)
                    }

                    HStack(spacing: 8) {
                        Button(role: .destructive) {
                            showConfirmClearCompleted = true
                        } label: {
                            Label("清空已完成 (\(relayStore.completedJobsCount))", systemImage: "checkmark.circle.badge.xmark")
                                .font(.caption.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(relayStore.completedJobsCount == 0)

                        Button(role: .destructive) {
                            showConfirmClearHistory = true
                        } label: {
                            Label("清除历史队列 (\(relayStore.historyJobsCount))", systemImage: "trash")
                                .font(.caption.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(relayStore.historyJobsCount == 0)
                    }
                }
                .padding(.vertical, 2)

                if relayStore.groupedJobsByBook.isEmpty {
                    Text("暂无远程任务，连接中转服务后点「刷新队列」或派发新任务。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(relayStore.groupedJobsByBook) { group in
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { expandedRelayBookIds.contains(group.bookId) },
                                set: { isExp in
                                    if isExp { expandedRelayBookIds.insert(group.bookId) }
                                    else { expandedRelayBookIds.remove(group.bookId) }
                                }
                            )
                        ) {
                            // Per-book quick actions inside the expanded folder
                            HStack(spacing: 8) {
                                if group.completedCount > 0 {
                                    Button("拉取本书 (\(group.completedCount))") {
                                        Task { await relayStore.pullCompletedForBook(bookId: group.bookId, store: store) }
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .buttonStyle(.borderedProminent)

                                    Button("清空已完成", role: .destructive) {
                                        Task { await relayStore.clearCompletedJobs(bookId: group.bookId) }
                                    }
                                    .font(.caption2.weight(.medium))
                                    .buttonStyle(.bordered)
                                }
                                if group.historyCount > 0 {
                                    Button("清本书历史", role: .destructive) {
                                        Task { await relayStore.clearHistoryJobs(bookId: group.bookId) }
                                    }
                                    .font(.caption2.weight(.medium))
                                    .buttonStyle(.bordered)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 4)

                            ForEach(group.jobs) { job in
                                let alreadyLocal = store.audioTrack(bookId: job.bookId, chapterId: job.chapterId) != nil
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(AudioPlayerEngine.toSimplified(job.chapterTitle))
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        switch job.status {
                                        case "queued":
                                            Text("Windows 排队中 · \(job.profileName)")
                                                .font(.caption2).foregroundStyle(.secondary)
                                        case "generating":
                                            VStack(alignment: .leading, spacing: 3) {
                                                ProgressView(value: Double(job.completedParagraphs), total: Double(max(1, job.totalParagraphs)))
                                                    .tint(Color.accentColor)
                                                Text("合成中：\(job.completedParagraphs)/\(job.totalParagraphs) 段 · \(job.profileName)")
                                                    .font(.caption2.monospacedDigit()).foregroundStyle(Color.accentColor)
                                            }
                                        case "completed":
                                            Text("已完成 · \(formatDuration(job.duration)) · \(ByteCountFormatter.string(fromByteCount: job.fileSizeBytes, countStyle: .file))\(alreadyLocal ? " · 已存本地" : "")")
                                                .font(.caption2)
                                                .foregroundStyle(alreadyLocal ? .green : .secondary)
                                        case "failed":
                                            Text("失败：\(job.errorMessage)")
                                                .font(.caption2).foregroundStyle(.red).lineLimit(2)
                                        case "cancelled":
                                            Text("已取消")
                                                .font(.caption2).foregroundStyle(.secondary)
                                        default:
                                            Text(job.status).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }

                                    Spacer()

                                    if job.status == "completed" {
                                        if relayStore.pullingJobIds.contains(job.id) {
                                            ProgressView().scaleEffect(0.8)
                                        } else {
                                            Button(alreadyLocal ? "重拉" : "拉取") {
                                                Task { await relayStore.pullJob(job, store: store) }
                                            }
                                            .font(.caption.weight(.semibold))
                                            .buttonStyle(.bordered)
                                        }
                                    } else if job.status == "queued" || job.status == "generating" {
                                        Button("取消", role: .destructive) {
                                            Task { await relayStore.cancelRemoteJob(job) }
                                        }
                                        .font(.caption)
                                        .buttonStyle(.bordered)
                                    }
                                }
                                .padding(.vertical, 2)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        Task { await relayStore.deleteRemoteJob(job) }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("《\(group.bookTitle)》")
                                        .font(.subheadline.weight(.bold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("共 \(group.totalCount) 章")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                HStack(spacing: 8) {
                                    if group.completedCount > 0 {
                                        Label("\(group.completedCount) 完成", systemImage: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                    if group.activeCount > 0 {
                                        Label("\(group.activeCount) 进行中", systemImage: "bolt.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    if group.failedCount > 0 {
                                        Label("\(group.failedCount) 失败", systemImage: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.red)
                                    }
                                }
                                .font(.caption2.weight(.medium))

                                if let gen = group.generatingJob {
                                    ProgressView(value: Double(gen.completedParagraphs), total: Double(max(1, gen.totalParagraphs)))
                                        .tint(Color.accentColor)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            } header: {
                Text("Windows 中转队列（按书折叠 · 共 \(relayStore.groupedJobsByBook.count) 本 / \(relayStore.remoteJobs.count) 章）")
            }
        }
    }

    // MARK: - TAB 2: Cache, Local Dub Queue, Reference Audio & Direct Profiles Management

    private var cacheAndDirectManagementList: some View {
        let allTracks = store.audioTracks.values.sorted { $0.createdAt > $1.createdAt }
        let refs = store.listReferenceAudioFilenames()

        return List {
            if !dubbingManager.jobs.isEmpty {
                Section {
                    ForEach(dubbingManager.jobs) { job in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(job.bookTitle) · \(job.chapterTitle)").font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(job.profileName).font(.caption2).foregroundStyle(.secondary)
                                switch job.status {
                                case .queued: Text("排队中…").font(.caption2).foregroundStyle(.secondary)
                                case .generating(let d, let t):
                                    ProgressView(value: Double(d), total: Double(max(1, t))).tint(Color.accentColor)
                                    Text("合成中 \(d)/\(t) 段").font(.caption2).foregroundStyle(Color.accentColor)
                                case .completed: Text("已完成").font(.caption2).foregroundStyle(.green)
                                case .failed(let e): Text("失败：\(e)").font(.caption2).foregroundStyle(.red)
                                case .cancelled: Text("已取消").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if case .queued = job.status {
                                Button("取消") { dubbingManager.cancelJob(id: job.id) }.font(.caption)
                            } else if case .generating = job.status {
                                Button("停止", role: .destructive) { dubbingManager.cancelJob(id: job.id) }.font(.caption)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("本机合成队列")
                        Spacer()
                        Button("清理") { dubbingManager.clearFinished() }.font(.caption)
                    }
                }
            }

            // Cached Offline Chapter Audiobooks
            Section {
                if allTracks.isEmpty {
                    Text("手机本地暂无已缓存的章节配音音频。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(allTracks) { track in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(track.chapterTitle)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text("\(track.profileName) · \(formatDuration(track.duration)) · \(ByteCountFormatter.string(fromByteCount: track.fileSizeBytes, countStyle: .file))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                if let b = store.books.first(where: { $0.id == track.bookId }) {
                                    audioEngine.playChapter(book: b, chapterIndex: track.chapterIndex)
                                }
                            } label: {
                                Image(systemName: "play.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteAudioTrack(bookId: track.bookId, chapterId: track.chapterId)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }

                    Button(role: .destructive) {
                        showConfirmClearAllAudio = true
                    } label: {
                        Label("清空全部离线配音缓存 (\(ByteCountFormatter.string(fromByteCount: store.totalAudioCacheBytes, countStyle: .file)))", systemImage: "trash")
                    }
                }
            } header: {
                Text("本地已缓存有声章节 (\(allTracks.count))")
            }

            // Reference Audio Files Management
            if !refs.isEmpty {
                Section("声音克隆参考音频（左滑删除）") {
                    ForEach(refs, id: \.self) { filename in
                        Label(filename, systemImage: "waveform")
                            .font(.caption)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.deleteReferenceAudio(filename: filename)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                }
            }

            // Direct LAN Profiles Management (with direct 1-tap Breeze preset audition!)
            Section("局域网直连 AI 预设（支持一键试听、编辑或左滑删除）") {
                if let msg = directAuditionMessage {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ForEach(store.voiceProfiles) { profile in
                    HStack(spacing: 10) {
                        Button {
                            isCreatingNewProfile = false
                            editingProfile = profile
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                Text(profile.baseURL).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        Button {
                            auditionDirectProfile(profile)
                        } label: {
                            if auditioningProfileId == profile.id {
                                ProgressView().scaleEffect(0.75).frame(width: 44, height: 26)
                            } else {
                                Text("试听")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color(.secondarySystemFill), in: Capsule())
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(auditioningProfileId != nil)
                    }
                }
                .onDelete { offsets in
                    for i in offsets {
                        store.deleteVoiceProfile(id: store.voiceProfiles[i].id)
                    }
                }

                Button {
                    isCreatingNewProfile = true
                    editingProfile = VoiceProfile(
                        name: "新 Breeze 直连男声",
                        engine: .breezeTTS,
                        baseURL: "",
                        apiPath: "/v1/audio/speech",
                        apiKey: "",
                        instruction: "沉稳自然的中文男声，富有叙事感。",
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
                        paragraphPauseMs: 300
                    )
                } label: {
                    Label("新增直连 AI 语音预设", systemImage: "plus.circle")
                }
            }
        }
    }

    @ViewBuilder
    private func relayRangeChip(_ title: String, start: Int, end: Int) -> some View {
        Button(title) {
            relayStartText = "\(max(1, start))"
            relayEndText = "\(max(max(1, start), end))"
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func relayGapFillChip(_ title: String, book: Book, targetMissing: Int) -> some View {
        Button(title) {
            let start1 = parsedRelayStart
            let end1 = relayStore.suggestedEndChapterForMissingCount(
                book: book,
                fromStartIndex: start1 - 1,
                targetMissingCount: targetMissing,
                store: store
            )
            relayStartText = "\(start1)"
            relayEndText = "\(max(start1, end1))"
            relaySkipExisting = true
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.16), in: Capsule())
        .foregroundStyle(Color.accentColor)
        .buttonStyle(.plain)
    }

    private func runAudition(_ voice: OfflineMaleVoice) {
        auditioningVoiceId = voice.id
        auditionError = nil
        Task {
            do {
                try await audioEngine.auditionOfflineMaleVoice(voice)
                await MainActor.run { auditioningVoiceId = nil }
            } catch {
                await MainActor.run {
                    auditioningVoiceId = nil
                    auditionError = error.localizedDescription
                }
            }
        }
    }

    private func auditionDirectProfile(_ profile: VoiceProfile) {
        auditioningProfileId = profile.id
        directAuditionMessage = "正在通过 \(profile.name) 合成试听音频…"
        let refURL = store.referenceAudioURL(filename: profile.refAudioFilename)
        Task {
            let res = await BreezeTTSClient.shared.testConnection(profile: profile, refAudioURL: refURL)
            await MainActor.run {
                auditioningProfileId = nil
                directAuditionMessage = res.message
                if let wav = res.sampleWAVData {
                    audioEngine.playPreviewWAV(wav)
                }
            }
        }
    }

    private func formatDuration(_ sec: TimeInterval) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d分%02d秒", s / 60, s % 60)
    }
}

// MARK: - Direct Voice Profile Editor Sheet

struct VoiceProfileEditorSheet: View {
    @State var profile: VoiceProfile
    let isNew: Bool
    let onSave: (VoiceProfile) -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(\.dismiss) private var dismiss

    @State private var isTesting = false
    @State private var testResult: ConnectionTestResult?
    @State private var showRefAudioPicker = false
    @State private var refImportError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("基本配置") {
                    TextField("预设名称", text: $profile.name)
                    Picker("引擎协议", selection: $profile.engine) {
                        Text(VoiceEngineKind.breezeTTS.rawValue).tag(VoiceEngineKind.breezeTTS)
                        Text(VoiceEngineKind.openAICompatible.rawValue).tag(VoiceEngineKind.openAICompatible)
                    }
                }
                Section("Windows 服务地址") {
                    TextField("https://tts.example.org/v1/audio/speech", text: $profile.baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("/v1/audio/speech", text: $profile.apiPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("API Key（可留空）", text: $profile.apiKey)
                }
                if profile.engine == .breezeTTS {
                    Section("Breeze TTS 2 参数") {
                        TextField("声音指令 (instruction)", text: $profile.instruction, axis: .vertical)
                            .lineLimit(2...5)
                        HStack {
                            Text("CFG Scale")
                            Spacer()
                            Text(String(format: "%.1f", profile.cfgScale)).foregroundStyle(.secondary)
                        }
                        Slider(value: $profile.cfgScale, in: 1.0...8.0, step: 0.5)
                        HStack {
                            Text("Seed")
                            Spacer()
                            TextField("42", value: $profile.seed, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                        }
                        Button { showRefAudioPicker = true } label: {
                            Label(profile.refAudioFilename == nil ? "选择参考音频 (.wav/.m4a)" : "已选：\(profile.refAudioFilename!)", systemImage: "folder.badge.plus")
                        }
                        TextField("参考音文本 (ref_text)", text: $profile.refText)
                        if let err = refImportError {
                            Text(err).font(.caption).foregroundStyle(.red)
                        }
                    }
                } else {
                    Section("OpenAI 兼容参数") {
                        TextField("Model", text: $profile.modelName)
                        TextField("Voice", text: $profile.voiceName)
                        TextField("指令 (instructions)", text: $profile.instruction)
                    }
                }
                Section("连通测试") {
                    Button {
                        isTesting = true
                        testResult = nil
                        let snap = profile
                        let refURL = store.referenceAudioURL(filename: snap.refAudioFilename)
                        Task {
                            let res = await BreezeTTSClient.shared.testConnection(profile: snap, refAudioURL: refURL)
                            await MainActor.run {
                                isTesting = false
                                testResult = res
                                if let wav = res.sampleWAVData { audioEngine.playPreviewWAV(wav) }
                            }
                        }
                    } label: {
                        if isTesting { ProgressView() } else { Label("测试直连并试听", systemImage: "play.circle") }
                    }
                    .disabled(isTesting)
                    if let res = testResult {
                        Text(res.message).font(.caption).foregroundStyle(res.success ? .green : .red)
                    }
                }
            }
            .navigationTitle(isNew ? "新增预设" : "编辑预设")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(profile)
                        dismiss()
                    }
                    .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .fileImporter(isPresented: $showRefAudioPicker, allowedContentTypes: [.audio, .wav, .mpeg4Audio, .mp3]) { result in
                switch result {
                case .success(let url):
                    do {
                        profile.refAudioFilename = try store.importReferenceAudio(from: url)
                        refImportError = nil
                    } catch {
                        refImportError = error.localizedDescription
                    }
                case .failure(let err):
                    refImportError = err.localizedDescription
                }
            }
        }
    }
}

// MARK: - Windows Relay Setup Guide Sheet

private struct WindowsRelayGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copiedBreeze = false
    @State private var copiedRelay = false

    private let breezeCmd = "python -m breeze_infer.api BreezeBlue/breeze-tts-2 --host 127.0.0.1 --port 7860"
    private let relayCmd = "start_relay.bat"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stepBlock(
                        num: "1",
                        title: "在 Windows 本机启动 Breeze TTS 2",
                        detail: "仅监听 127.0.0.1，避免直接把推理端口暴露到公网：",
                        code: breezeCmd,
                        copied: copiedBreeze
                    ) {
                        UIPasteboard.general.string = breezeCmd
                        copiedBreeze = true
                    }

                    stepBlock(
                        num: "2",
                        title: "启动工程内附带的 Windows 中转脚本",
                        detail: "将 Mac 工程里的 WindowsBreezeRelay 文件夹复制到 Windows 电脑，零依赖直接运行（也支持双击 start_relay.bat）：",
                        code: relayCmd,
                        copied: copiedRelay
                    ) {
                        UIPasteboard.general.string = relayCmd
                        copiedRelay = true
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("3. 外网访问")
                            .font(.subheadline.weight(.semibold))
                        Text("请为自建服务配置 HTTPS 或使用受信任的私有网络。请勿将明文 HTTP 服务直接暴露到公网。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Windows 公网中转部署指南")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("明白了") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func stepBlock(num: String, title: String, detail: String, code: String, copied: Bool, onCopy: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(num). \(title)").font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Text(code).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                Button(action: onCopy) {
                    Label(copied ? "已复制" : "复制命令", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
