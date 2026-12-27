import SwiftUI

struct ReaderPageView: View {
    let page: ReaderPage
    let totalPages: Int
    let bookTitle: String
    let chapterTitle: String
    let bookProgress: Double
    let isRightSideOfSpread: Bool
    let hasAIAudio: Bool
    let activeTTSParagraphIndex: Int?
    let settings: ReaderSettings
    let isInnerDisplay: Bool
    let onLongPressPlayParagraph: ((Int) -> Void)?

    private var theme: ReaderTheme { settings.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Subtle editorial running header (no clock/Wi-Fi clutter!)
            HStack(spacing: 6) {
                Text(isRightSideOfSpread ? chapterTitle : bookTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.secondaryTextColor)
                    .lineLimit(1)

                Spacer()

                if hasAIAudio && !isRightSideOfSpread {
                    Label("AI 配音", systemImage: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.accentColor.opacity(0.12), in: Capsule())
                }
            }
            .frame(height: 20)
            .padding(.bottom, 6)

            // Main page text content — ZERO .onTapGesture on paragraphs so center/edge taps ALWAYS work!
            VStack(alignment: .leading, spacing: CGFloat(settings.paragraphSpacing)) {
                ForEach(page.slices) { slice in
                    if slice.isChapterTitle {
                        Text(slice.text)
                            .font(settings.fontFamily.swiftUIFont(size: settings.fontSize(isInnerDisplay: isInnerDisplay) + 5, weight: .bold))
                            .foregroundStyle(theme.textColor)
                            .lineSpacing(max(4, settings.lineSpacing(isInnerDisplay: isInnerDisplay) * 0.7))
                            .padding(.bottom, 8)
                    } else {
                        let isHighlighted = (activeTTSParagraphIndex == slice.paragraphIndex)
                        let displayText = (settings.firstLineIndent && !slice.isContinuation)
                            ? "\u{3000}\u{3000}" + slice.text
                            : slice.text

                        Text(displayText)
                            .font(settings.fontFamily.swiftUIFont(size: settings.fontSize(isInnerDisplay: isInnerDisplay), weight: .regular))
                            .foregroundStyle(theme.textColor)
                            .lineSpacing(settings.lineSpacing(isInnerDisplay: isInnerDisplay))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, isHighlighted ? 4 : 0)
                            .padding(.horizontal, isHighlighted ? 6 : 0)
                            .background {
                                if isHighlighted {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(theme.highlightFill)
                                        .overlay(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(theme.accentColor)
                                                .frame(width: 3)
                                                .padding(.vertical, 3)
                                        }
                                }
                            }
                            .contextMenu {
                                if let onLongPressPlayParagraph {
                                    Button {
                                        onLongPressPlayParagraph(slice.paragraphIndex)
                                    } label: {
                                        Label("从本段开始朗读", systemImage: "headphones")
                                    }
                                }
                            }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            // Minimal folio footer (page number & progress only — no redundant system clock)
            HStack {
                Text("\(page.pageIndex + 1) / \(max(1, totalPages))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.secondaryTextColor)
                Spacer()
                Text(String(format: "%.1f%%", bookProgress * 100))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.secondaryTextColor)
            }
            .frame(height: 18)
            .padding(.top, 6)
        }
    }
}
