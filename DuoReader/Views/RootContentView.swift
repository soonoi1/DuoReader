import SwiftUI

enum MainTab: Hashable {
    case bookshelf
    case discover
    case voiceStudio
}

struct RootContentView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(DubbingQueueManager.self) private var dubbingManager
    @Environment(BookDownloadManager.self) private var downloadManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var selectedTab: MainTab = .bookshelf
    @State private var activeReadingBook: Book?
    @State private var showAudiobookPlayer = false

    var body: some View {
        GeometryReader { proxy in
            let isOuterCompact = (horizontalSizeClass != .regular && min(proxy.size.width, proxy.size.height) < 540)

            ZStack(alignment: .bottom) {
                TabView(selection: $selectedTab) {
                    Tab("书架", systemImage: "books.vertical.fill", value: MainTab.bookshelf) {
                        BookshelfView(
                            onOpenBook: { book in
                                activeReadingBook = book
                            },
                            onOpenAudiobookPlayer: { _ in
                                showAudiobookPlayer = true
                            },
                            onSwitchToImport: {
                                selectedTab = .discover
                            }
                        )
                    }

                    Tab("搜书抓取", systemImage: "safari.fill", value: MainTab.discover) {
                        DiscoverImportView { importedBook in
                            selectedTab = .bookshelf
                            activeReadingBook = importedBook
                        }
                    }
                    .badge(downloadManager.activeOrResumableCount)

                    Tab("AI 配音", systemImage: "waveform.badge.mic", value: MainTab.voiceStudio) {
                        VoiceStudioView()
                    }
                    .badge(activeDubbingCount)
                }
                .tabViewStyle(.sidebarAdaptable)

                // Persistent floating mini audiobook player bar
                if audioEngine.isActiveSession && activeReadingBook == nil {
                    MiniAudioPlayerBar()
                        .padding(.bottom, 54)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // Hide status bar (clock & Wi-Fi) on iPhone Duo outer display to reclaim the right-side space!
            .statusBarHidden(isOuterCompact)
        }
        .tint(Color(hex: "#B83B2A"))
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-AutoOpenReader"), activeReadingBook == nil {
                activeReadingBook = store.sortedBooks.first
            }
            #endif
        }
        .fullScreenCover(item: $activeReadingBook) { book in
            DuoReaderView(bookId: book.id)
        }
        .fullScreenCover(isPresented: $showAudiobookPlayer) {
            AudiobookPlayerView()
        }
    }

    private var activeDubbingCount: Int {
        dubbingManager.jobs.filter { job in
            switch job.status {
            case .queued, .generating: return true
            default: return false
            }
        }.count
    }
}
