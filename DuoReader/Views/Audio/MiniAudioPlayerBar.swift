import SwiftUI

struct MiniAudioPlayerBar: View {
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @State private var showFullPlayer = false

    var body: some View {
        if audioEngine.isActiveSession {
            HStack(spacing: 12) {
                Image(systemName: audioEngine.playbackSource.isAI ? "waveform.circle.fill" : "headphones.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .symbolEffect(.variableColor.iterative, isActive: audioEngine.isPlaying)

                VStack(alignment: .leading, spacing: 2) {
                    Text(AudioPlayerEngine.toSimplified(audioEngine.currentBookTitle))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("\(AudioPlayerEngine.toSimplified(audioEngine.currentChapterTitle)) · \(String(format: "%.2gx", audioEngine.playbackRate)) · \(audioEngine.playbackSource.badgeTitle)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    audioEngine.togglePlayPause()
                } label: {
                    Image(systemName: audioEngine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.headline)
                        .frame(width: 34, height: 34)
                        .background(Color.accentColor.opacity(0.14), in: Circle())
                        .foregroundStyle(Color.accentColor)
                }

                Button {
                    audioEngine.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.6)
            }
            .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
            .contentShape(Rectangle())
            .onTapGesture {
                showFullPlayer = true
            }
            .fullScreenCover(isPresented: $showFullPlayer) {
                AudiobookPlayerView()
            }
        }
    }
}
