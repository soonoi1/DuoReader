import SwiftUI

struct TabletopControlDeck: View {
    let book: Book
    let chapterIndex: Int
    let chapterTitle: String
    let aiTrack: ChapterAudioTrack?
    let activeDubJob: ChapterDubJob?
    let settings: ReaderSettings
    let audioEngine: AudioPlayerEngine
    let onPrevPage: () -> Void
    let onNextPage: () -> Void
    let onPrevChapter: () -> Void
    let onNextChapter: () -> Void
    let onRequestAIDub: () -> Void
    let onOpenTOC: () -> Void

    private var theme: ReaderTheme { settings.theme }
    private var isPlayingThisChapter: Bool {
        audioEngine.currentBookId == book.id && audioEngine.currentChapterIndex == chapterIndex
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(AudioPlayerEngine.toSimplified(chapterTitle))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.textColor)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Image(systemName: aiTrack != nil ? "waveform.badge.mic" : "person.wave.2.fill")
                            .font(.caption2)
                        Text(aiTrack != nil ? "已配音 · \(aiTrack!.profileName)" : (isPlayingThisChapter ? audioEngine.playbackSource.badgeTitle : "开源离线男声就绪"))
                            .font(.caption)
                    }
                    .foregroundStyle(aiTrack != nil ? theme.accentColor : theme.secondaryTextColor)
                }

                Spacer()

                if let job = activeDubJob, case .generating(let done, let total) = job.status {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.75)
                        Text("合成中 \(done)/\(total)段")
                            .font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(theme.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(theme.accentColor.opacity(0.14), in: Capsule())
                } else {
                    Button(action: onRequestAIDub) {
                        Label(aiTrack == nil ? "Breeze 配音" : "重配本章", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(theme.accentColor, in: Capsule())
                    }
                }
            }

            if isPlayingThisChapter && audioEngine.duration > 0 {
                VStack(spacing: 4) {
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
                }
            } else {
                HStack {
                    Button(action: onPrevPage) {
                        Label("上一页", systemImage: "chevron.left")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(theme.secondarySurface, in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button(action: onNextPage) {
                        Label("下一页", systemImage: "chevron.right")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(theme.secondarySurface, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .foregroundStyle(theme.textColor)
            }

            HStack(spacing: 20) {
                Button(action: onPrevChapter) {
                    Image(systemName: "backward.end.fill").font(.title3)
                }
                .disabled(chapterIndex <= 0)

                Button { audioEngine.skipParagraph(delta: -1) } label: {
                    Image(systemName: "gobackward.15").font(.title3)
                }
                .disabled(!isPlayingThisChapter)

                Button {
                    if isPlayingThisChapter && (audioEngine.isPlaying || audioEngine.isPaused) {
                        audioEngine.togglePlayPause()
                    } else {
                        audioEngine.playChapter(book: book, chapterIndex: chapterIndex, startParagraph: 0)
                    }
                } label: {
                    if audioEngine.isBufferingOfflineVoice && isPlayingThisChapter {
                        ProgressView()
                            .scaleEffect(1.3)
                            .frame(width: 52, height: 52)
                    } else {
                        Image(systemName: (isPlayingThisChapter && audioEngine.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 52))
                            .foregroundStyle(theme.accentColor)
                    }
                }

                Button { audioEngine.skipParagraph(delta: 1) } label: {
                    Image(systemName: "goforward.15").font(.title3)
                }
                .disabled(!isPlayingThisChapter)

                Button(action: onNextChapter) {
                    Image(systemName: "forward.end.fill").font(.title3)
                }
                .disabled(chapterIndex + 1 >= book.chapters.count)
            }
            .foregroundStyle(theme.textColor)

            HStack(spacing: 12) {
                Menu {
                    ForEach([0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) { rate in
                        Button(String(format: "%.2gx", rate)) {
                            audioEngine.playbackRate = Float(rate)
                        }
                    }
                } label: {
                    Label(String(format: "%.2gx", audioEngine.playbackRate), systemImage: "gauge.with.dots.needle.50percent")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(theme.secondarySurface, in: Capsule())
                }

                Menu {
                    ForEach(SleepTimerOption.allCases) { opt in
                        Button(opt.label) { audioEngine.setSleepTimer(opt) }
                    }
                } label: {
                    Label(
                        audioEngine.sleepTimerRemaining.map { formatTime($0) } ?? audioEngine.sleepTimerOption.label,
                        systemImage: "moon.zzz"
                    )
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(theme.secondarySurface, in: Capsule())
                }

                Spacer()

                Button(action: onOpenTOC) {
                    Label("目录", systemImage: "list.bullet")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(theme.secondarySurface, in: Capsule())
                }
            }
            .foregroundStyle(theme.textColor)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.backgroundColor)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
