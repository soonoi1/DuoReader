import SwiftUI

enum AudiobookViewMode: String, CaseIterable, Identifiable {
    case readAlong = "边听边读"
    case purePlayer = "听书播放器"

    var id: String { rawValue }
}

/// Full Dedicated Audiobook Player Mode adapted for both iPhone Duo Outer (5.4") & Inner (7.6" Split)!
/// Supports live Voice/Timbre switching, Speed multiplier slider & presets, Engine/Model switching,
/// Read-Along synchronized scrolling, Sleep Timer, Auto-Next-Chapter, and Breeze Relay dispatch!
struct AudiobookPlayerView: View {
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(LibraryStore.self) private var store
    @Environment(ReaderSettings.self) private var settings
    @Environment(BreezeRelayStore.self) private var relayStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var viewMode: AudiobookViewMode = .readAlong
    @State private var showVoicePickerSheet = false
    @State private var showSpeedSheet = false
    @State private var showChaptersSheet = false
    @State private var showQuickBreezeSheet = false
    @State private var customBreezeInstruction = ""

    private var currentBook: Book? {
        guard let id = audioEngine.currentBookId else { return nil }
        return store.books.first(where: { $0.id == id })
    }

    private var currentChapterMeta: ChapterMeta? {
        currentBook?.chapters[safe: audioEngine.currentChapterIndex]
    }

    private var hasBreezeTrackForCurrent: Bool {
        guard let b = currentBook, let m = currentChapterMeta else { return false }
        return store.audioTrack(bookId: b.id, chapterId: m.id) != nil
    }

    private var theme: ReaderTheme { settings.theme }

    /// Ensures listening & read-along text is ALWAYS crisp Simplified Chinese (unless user explicitly picks Traditional)
    private func displayListeningText(_ text: String) -> String {
        settings.scriptMode == .traditional
            ? settings.scriptMode.convert(text)
            : ChineseScriptMode.simplified.convert(text)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let isExpanded = horizontalSizeClass == .regular || proxy.size.width >= 580

                ZStack {
                    theme.backgroundColor.ignoresSafeArea()

                    if viewMode == .readAlong {
                        if isExpanded {
                            // iPhone Duo 7.6" Unfolded: Side-by-Side Synced Reader + Tactile Player Deck!
                            HStack(spacing: 0) {
                                readAlongTextPane(isExpanded: true)
                                    .frame(width: proxy.size.width * 0.56)

                                Divider()

                                playerControlColumn(compact: false)
                                    .frame(width: proxy.size.width * 0.44)
                            }
                        } else {
                            // iPhone Duo 5.4" Outer: Top Synced Text + Bottom Tactile Player Console
                            VStack(spacing: 0) {
                                readAlongTextPane(isExpanded: false)
                                    .frame(maxHeight: .infinity)

                                Divider()

                                playerControlColumn(compact: true)
                                    .background(theme.secondarySurface.opacity(0.65))
                            }
                        }
                    } else {
                        // Pure Immersive Audiobook Player Mode
                        ScrollView {
                            purePlayerView(isExpanded: isExpanded)
                                .frame(minHeight: proxy.size.height)
                        }
                    }
                }
            }
            .preferredColorScheme(theme.isDark ? .dark : .light)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.headline)
                    }
                }
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $viewMode) {
                        ForEach(AudiobookViewMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 185)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showChaptersSheet = true
                    } label: {
                        Image(systemName: "list.bullet")
                    }
                }
            }
            .sheet(isPresented: $showVoicePickerSheet) {
                PlayerVoiceAndModelSheet()
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showSpeedSheet) {
                PlayerSpeedSheet()
                    .presentationDetents([.fraction(0.42)])
            }
            .sheet(isPresented: $showChaptersSheet) {
                if let book = currentBook {
                    PlayerChapterListSheet(book: book)
                }
            }
            .sheet(isPresented: $showQuickBreezeSheet) {
                if let book = currentBook, let meta = currentChapterMeta {
                    ChapterQuickDubSheet(
                        book: book,
                        chapterIndex: audioEngine.currentChapterIndex,
                        chapterMeta: meta,
                        customInstruction: $customBreezeInstruction
                    )
                    .presentationDetents([.medium, .large])
                }
            }
        }
    }

    // MARK: - Read-Along Synchronized Scrolling Text Pane

    @ViewBuilder
    private func readAlongTextPane(isExpanded: Bool) -> some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: CGFloat(settings.paragraphSpacing)) {
                    Text(displayListeningText(audioEngine.currentChapterTitle))
                        .font(settings.fontFamily.swiftUIFont(size: isExpanded ? 22 : 19, weight: .bold))
                        .foregroundStyle(theme.textColor)
                        .padding(.top, 14)
                        .padding(.bottom, 6)

                    ForEach(Array(audioEngine.currentParagraphsSnapshot.enumerated()), id: \.offset) { idx, para in
                        let isActive = (idx == audioEngine.currentParagraphIndex)
                        let simplifiedPara = displayListeningText(para)
                        let displayText = settings.firstLineIndent ? "\u{3000}\u{3000}" + simplifiedPara : simplifiedPara

                        Text(displayText)
                            .font(settings.fontFamily.swiftUIFont(size: settings.fontSize(isInnerDisplay: isExpanded)))
                            .foregroundStyle(isActive ? theme.textColor : theme.textColor.opacity(0.68))
                            .lineSpacing(settings.lineSpacing(isInnerDisplay: isExpanded))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, isActive ? 8 : 2)
                            .padding(.horizontal, isActive ? 10 : 2)
                            .background {
                                if isActive {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(theme.highlightFill)
                                        .overlay(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(theme.accentColor)
                                                .frame(width: 3.5)
                                                .padding(.vertical, 4)
                                        }
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                audioEngine.jumpToParagraph(idx)
                            }
                            .id(idx)
                    }

                    if let book = currentBook, audioEngine.currentChapterIndex + 1 < book.chapters.count {
                        HStack {
                            Spacer()
                            Label(
                                audioEngine.autoPlayNextChapter ? "本章读完将自动连播下一章" : "已关闭自动连播下一章",
                                systemImage: "forward.end"
                            )
                            .font(.caption)
                            .foregroundStyle(theme.secondaryTextColor)
                            Spacer()
                        }
                        .padding(.vertical, 20)
                    }
                }
                .padding(.horizontal, isExpanded ? 26 : 18)
                .padding(.bottom, 24)
            }
            .onChange(of: audioEngine.currentParagraphIndex) { _, newIdx in
                withAnimation(.easeInOut(duration: 0.35)) {
                    scrollProxy.scrollTo(newIdx, anchor: .center)
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    scrollProxy.scrollTo(audioEngine.currentParagraphIndex, anchor: .center)
                }
            }
        }
    }

    // MARK: - Pure Immersive Audiobook Player View

    @ViewBuilder
    private func purePlayerView(isExpanded: Bool) -> some View {
        VStack(spacing: isExpanded ? 24 : 18) {
            Spacer(minLength: 8)

            // Embossed Book Cover Artwork
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(hex: currentBook?.coverColorHex ?? "#7A3E1D"),
                                Color(hex: currentBook?.coverAccentHex ?? "#E2B659").opacity(0.85)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Rectangle()
                    .fill(Color.black.opacity(0.22))
                    .frame(width: 10)
                    .padding(.leading, 12)
                    .blur(radius: 2)

                VStack(spacing: 10) {
                    Image(systemName: audioEngine.playbackSource.isAI ? "waveform" : "person.wave.2.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.92))
                        .symbolEffect(.variableColor.iterative, isActive: audioEngine.isPlaying)

                    Text(displayListeningText(audioEngine.currentBookTitle))
                        .font(.system(size: 20, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)

                    if let author = currentBook?.author, !author.isEmpty {
                        Text(displayListeningText(author))
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .frame(width: isExpanded ? 190 : 156, height: isExpanded ? 245 : 204)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.24), radius: 18, y: 10)

            // Chapter Title & Live Subtitle
            VStack(spacing: 8) {
                Text(displayListeningText(audioEngine.currentChapterTitle))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(theme.textColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                Button {
                    showVoicePickerSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: audioEngine.playbackSource.isAI ? "sparkles" : "person.wave.2.fill")
                        Text(audioEngine.playbackSource.badgeTitle)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.accentColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(theme.accentColor.opacity(0.14), in: Capsule())
                }

                if !audioEngine.currentSpokenText.isEmpty {
                    Text(displayListeningText(audioEngine.currentSpokenText))
                        .font(settings.fontFamily.swiftUIFont(size: 14))
                        .foregroundStyle(theme.secondaryTextColor)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 24)
                        .padding(.top, 2)
                }
            }

            playerControlColumn(compact: false)
                .frame(maxWidth: 460)

            Spacer(minLength: 12)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Shared Tactile Player Controls Column (Used in Both Read-Along & Pure Player!)

    @ViewBuilder
    private func playerControlColumn(compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 16) {
            if let err = audioEngine.lastError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            // Progress Scrubber (Exact Time for Breeze AI Track / Exact Paragraph Scrubber for Live Neural Male!)
            VStack(spacing: 4) {
                if audioEngine.duration > 0 {
                    Slider(
                        value: Binding(
                            get: { audioEngine.currentTime },
                            set: { audioEngine.seek(to: $0) }
                        ),
                        in: 0...max(1, audioEngine.duration)
                    )
                    .tint(theme.accentColor)

                    HStack {
                        Text(formatTime(audioEngine.currentTime))
                        Spacer()
                        Text("第 \(audioEngine.currentParagraphIndex + 1)/\(max(1, audioEngine.totalParagraphs)) 段")
                        Spacer()
                        Text(formatTime(audioEngine.duration))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.secondaryTextColor)
                } else {
                    Slider(
                        value: Binding(
                            get: { Double(audioEngine.currentParagraphIndex) },
                            set: { audioEngine.jumpToParagraph(Int($0.rounded())) }
                        ),
                        in: 0...Double(max(1, audioEngine.totalParagraphs - 1))
                    )
                    .tint(theme.accentColor)

                    HStack {
                        Text("第 \(audioEngine.currentParagraphIndex + 1) 段")
                        Spacer()
                        Text(audioEngine.isBufferingOfflineVoice ? "神经男声合成中…" : audioEngine.playbackSource.badgeTitle)
                            .foregroundStyle(theme.accentColor)
                        Spacer()
                        Text("共 \(max(1, audioEngine.totalParagraphs)) 段")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(theme.secondaryTextColor)
                }
            }

            // Primary Transport Buttons
            HStack(spacing: compact ? 22 : 28) {
                Button { audioEngine.previousChapter() } label: {
                    Image(systemName: "backward.end.fill").font(compact ? .title3 : .title2)
                }
                .disabled(audioEngine.currentChapterIndex <= 0)

                Button { audioEngine.skipParagraph(delta: -1) } label: {
                    Image(systemName: "gobackward.15").font(compact ? .title3 : .title2)
                }

                Button {
                    audioEngine.togglePlayPause()
                } label: {
                    if audioEngine.isBufferingOfflineVoice {
                        ProgressView()
                            .scaleEffect(compact ? 1.15 : 1.35)
                            .frame(width: compact ? 48 : 60, height: compact ? 48 : 60)
                    } else {
                        Image(systemName: audioEngine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: compact ? 48 : 62))
                            .foregroundStyle(theme.accentColor)
                    }
                }

                Button { audioEngine.skipParagraph(delta: 1) } label: {
                    Image(systemName: "goforward.15").font(compact ? .title3 : .title2)
                }

                Button { audioEngine.nextChapter() } label: {
                    Image(systemName: "forward.end.fill").font(compact ? .title3 : .title2)
                }
                .disabled((currentBook?.chapters.count ?? 0) <= audioEngine.currentChapterIndex + 1)
            }
            .foregroundStyle(theme.textColor)

            // Tactile Feature Bar: 音色/模型 | 倍速 | 定时 | 自动下一章 | Breeze 配音
            HStack(spacing: 8) {
                playerPillButton(
                    icon: "person.wave.2.fill",
                    title: "音色/模型"
                ) {
                    showVoicePickerSheet = true
                }

                playerPillButton(
                    icon: "speedometer",
                    title: String(format: "%.2gx", audioEngine.playbackRate)
                ) {
                    showSpeedSheet = true
                }

                Menu {
                    ForEach(SleepTimerOption.allCases) { opt in
                        Button {
                            audioEngine.setSleepTimer(opt)
                        } label: {
                            Label(opt.label, systemImage: audioEngine.sleepTimerOption == opt ? "checkmark" : "moon.zzz")
                        }
                    }
                    Divider()
                    Button {
                        audioEngine.autoPlayNextChapter.toggle()
                    } label: {
                        Label(
                            audioEngine.autoPlayNextChapter ? "自动连播下一章：开" : "自动连播下一章：关",
                            systemImage: audioEngine.autoPlayNextChapter ? "checkmark.circle.fill" : "circle"
                        )
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 14, weight: .semibold))
                        Text(audioEngine.sleepTimerRemaining.map { formatTime($0) } ?? (audioEngine.sleepTimerOption == .off ? "定时" : audioEngine.sleepTimerOption.label))
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(theme.secondarySurface, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(theme.textColor)
                }

                playerPillButton(
                    icon: "sparkles",
                    title: hasBreezeTrackForCurrent ? "重配" : "Breeze"
                ) {
                    showQuickBreezeSheet = true
                }
            }
        }
        .padding(.horizontal, compact ? 16 : 20)
        .padding(.vertical, compact ? 12 : 16)
    }

    @ViewBuilder
    private func playerPillButton(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(theme.secondarySurface, in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(theme.textColor)
        }
        .buttonStyle(.plain)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - Live Voice & Model Switcher Sheet

private struct PlayerVoiceAndModelSheet: View {
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("语音模型策略（立即生效）") {
                    ForEach(PlayerEnginePreference.allCases) { pref in
                        Button {
                            audioEngine.switchEnginePreference(pref)
                        } label: {
                            HStack {
                                Text(pref.rawValue)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if audioEngine.enginePreference == pref {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }

                Section("切换离线开源中文男声音色（不中断当前章节）") {
                    ForEach(store.availableOfflineMaleVoices) { voice in
                        let selected = (store.selectedOfflineMaleVoice?.id == voice.id)
                        Button {
                            audioEngine.switchOfflineMaleVoice(voice)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(voice.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(voice.styleTag)
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    Text(voice.description)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("音色与模型调节")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Playback Speed Multiplier Sheet

private struct PlayerSpeedSheet: View {
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(\.dismiss) private var dismiss

    private let presets: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                VStack(spacing: 4) {
                    Text(String(format: "%.2fx 倍速", audioEngine.playbackRate))
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                    Text("支持最高 3.0x 变速不变调（边听边看与离线/Breeze 同步生效）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 10)

                Slider(
                    value: Binding(
                        get: { Double(audioEngine.playbackRate) },
                        set: { audioEngine.playbackRate = Float($0) }
                    ),
                    in: 0.65...3.0,
                    step: 0.05
                )
                .tint(Color.accentColor)
                .padding(.horizontal, 24)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                    ForEach(presets, id: \.self) { rate in
                        let active = abs(audioEngine.playbackRate - rate) < 0.02
                        Button(String(format: "%.2gx", rate)) {
                            audioEngine.playbackRate = rate
                        }
                        .font(.subheadline.weight(active ? .bold : .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(active ? Color.accentColor : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(active ? .white : .primary)
                    }
                }
                .padding(.horizontal, 20)

                Spacer()
            }
            .navigationTitle("语速调节（最高 3.0x）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Player Chapter Selector Sheet

private struct PlayerChapterListSheet: View {
    let book: Book
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                List(book.chapters) { ch in
                    let track = store.audioTrack(bookId: book.id, chapterId: ch.id)
                    let isCurrent = (ch.index == audioEngine.currentChapterIndex)
                    Button {
                        audioEngine.playChapter(book: book, chapterIndex: ch.index, startParagraph: 0)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            if isCurrent {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.accentColor)
                                    .frame(width: 3.5, height: 26)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(AudioPlayerEngine.toSimplified(ch.title))
                                    .font(.subheadline.weight(isCurrent ? .bold : .regular))
                                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                if let track {
                                    Label("已配音 · \(track.profileName)", systemImage: "waveform")
                                        .font(.caption2)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Spacer()
                            if isCurrent {
                                Image(systemName: "speaker.wave.2.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .id(ch.index)
                }
                .onAppear {
                    let target = audioEngine.currentChapterIndex
                    scrollProxy.scrollTo(target, anchor: .center)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        scrollProxy.scrollTo(target, anchor: .center)
                    }
                }
                .navigationTitle("播放目录 (\(book.chapters.count)章)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            withAnimation {
                                scrollProxy.scrollTo(audioEngine.currentChapterIndex, anchor: .center)
                            }
                        } label: {
                            Label("定位当前", systemImage: "scope")
                        }
                    }
                }
            }
        }
    }
}
