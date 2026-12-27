import SwiftUI

struct DuoReaderView: View {
    let bookId: String
    @Environment(LibraryStore.self) private var store
    @Environment(ReaderSettings.self) private var settings
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(DubbingQueueManager.self) private var dubbingManager
    @Environment(BreezeRelayStore.self) private var relayStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var currentChapterIndex: Int = 0
    @State private var currentCharOffset: Int = 0
    @State private var currentPageIndex: Int = 0
    @State private var chapterContent: ChapterContent?
    @State private var pages: [ReaderPage] = []
    @State private var lastLayoutKey: String = ""

    // Interactive Cover / Slide page-turn drag state
    @State private var dragOffsetX: CGFloat = 0

    // iPhone Duo posture & hardware hinge tracking
    @State private var duoSnapshot = DuoGeometrySnapshot()
    @State private var manualTabletopMode = false

    // Continuous seamless multi-chapter vertical scroll state
    @State private var scrollLoadedChapterIndices: [Int] = []
    @State private var scrollChapterContents: [Int: ChapterContent] = [:]

    // Overlay chrome & sheets
    @State private var showControls = false
    @State private var showSettingsSheet = false
    @State private var showTOCSheet = false
    @State private var showQuickDubSheet = false
    @State private var showAudiobookPlayer = false
    @State private var isRepairingChapter = false
    @State private var repairNotice: String?
    @State private var chapterCustomInstruction = ""

    private var book: Book? {
        store.books.first(where: { $0.id == bookId })
    }

    private var currentChapterMeta: ChapterMeta? {
        book?.chapters[safe: currentChapterIndex]
    }

    private var currentChapterTrack: ChapterAudioTrack? {
        guard let meta = currentChapterMeta else { return nil }
        return store.audioTrack(bookId: bookId, chapterId: meta.id)
    }

    private var currentChapterDubJob: ChapterDubJob? {
        guard let meta = currentChapterMeta else { return nil }
        return dubbingManager.jobs.last(where: { $0.bookId == bookId && $0.chapterId == meta.id })
    }

    private var activeTTSParagraphIndex: Int? {
        guard audioEngine.currentBookId == bookId,
              audioEngine.currentChapterIndex == currentChapterIndex,
              (audioEngine.isPlaying || audioEngine.isPaused || audioEngine.isBufferingOfflineVoice) else {
            return nil
        }
        return audioEngine.currentParagraphIndex
    }

    private var theme: ReaderTheme { settings.theme }

    private var effectiveLayoutPreference: DuoLayoutPreference {
        if settings.pageTurnMode == .scroll { return .verticalScroll }
        return settings.duoLayoutPreference
    }

    var body: some View {
        // FULL-BLEED GeometryReader ignoring container safe areas so iPhone Duo outer display
        // reclaims 100% of the right-side clock/Wi-Fi status bar area!
        GeometryReader { fullProxy in
            let division = fullProxy.duoDivisionRegion()
            let occlusions = fullProxy.duoOcclusionFrames()
            let snapshot = DuoGeometrySnapshot(
                size: fullProxy.size,
                horizontalSizeClass: horizontalSizeClass,
                hingePosture: duoSnapshot.hingePosture,
                hingeAngleDegrees: duoSnapshot.hingeAngleDegrees,
                divisionFrame: division.frame,
                isDivisionActive: division.isActive,
                occlusionFrames: occlusions
            )
            let layoutMode = snapshot.resolveLayoutMode(
                preference: effectiveLayoutPreference,
                enableTabletopDeck: settings.enableTabletopAudioDeck,
                manualTabletopPreview: manualTabletopMode
            )

            // On outer display: reclaim right status bar completely & use crisp balanced vertical margins
            let topPad: CGFloat = snapshot.isInnerExpanded ? max(16, fullProxy.safeAreaInsets.top * 0.5) : 14
            let bottomPad: CGFloat = snapshot.isInnerExpanded ? max(16, fullProxy.safeAreaInsets.bottom * 0.5) : 16

            ZStack {
                theme.backgroundColor

                if let book {
                    Group {
                        switch layoutMode {
                        case .singlePage:
                            pagedSurface(
                                book: book,
                                snapshot: snapshot,
                                isSpread: false,
                                leftWidth: snapshot.size.width,
                                gutterWidth: 0,
                                rightWidth: 0,
                                isBookFolded: false,
                                topPad: topPad,
                                bottomPad: bottomPad
                            )

                        case .dualPageSpread(let leftW, let gutterW, let rightW, let isBookFolded):
                            pagedSurface(
                                book: book,
                                snapshot: snapshot,
                                isSpread: true,
                                leftWidth: leftW,
                                gutterWidth: gutterW,
                                rightWidth: rightW,
                                isBookFolded: isBookFolded,
                                topPad: topPad,
                                bottomPad: bottomPad
                            )

                        case .tabletopAudioDeck(let topH, let hingeH, let bottomH):
                            tabletopDeckReader(
                                book: book,
                                snapshot: snapshot,
                                topHeight: topH,
                                hingeHeight: hingeH,
                                bottomHeight: bottomH,
                                topPad: topPad
                            )

                        case .verticalScroll:
                            verticalScrollReader(book: book, snapshot: snapshot, topPad: topPad, bottomPad: bottomPad)
                        }
                    }

                    // Always-reachable ultra-subtle floating Menu pill (guarantees menu access at EVERY angle & screen!)
                    if !showControls {
                        VStack {
                            HStack {
                                Spacer()
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) { showControls = true }
                                } label: {
                                    Image(systemName: "line.3.horizontal")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(theme.secondaryTextColor)
                                        .frame(width: 34, height: 28)
                                        .background(theme.secondarySurface.opacity(0.65), in: Capsule())
                                }
                                .accessibilityLabel("打开阅读菜单")
                                .padding(.top, topPad)
                                .padding(.trailing, 14)
                            }
                            Spacer()
                        }
                    }

                    // Full Minimalist Top & Bottom Reader Chrome
                    if showControls {
                        readerChromeOverlay(book: book, snapshot: snapshot, layoutMode: layoutMode, safeInsets: fullProxy.safeAreaInsets)
                            .transition(.opacity)
                    }
                } else {
                    ContentUnavailableView("未找到该书籍", systemImage: "book.closed")
                }
            }
            .onAppear {
                updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad)
            }
            .onChange(of: fullProxy.size) { _, _ in
                updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad)
            }
            .onChange(of: horizontalSizeClass) { _, _ in
                updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad)
            }
            .onChange(of: settings.innerFontSize) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.outerFontSize) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.innerLineSpacing) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.outerLineSpacing) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.paragraphSpacing) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.fontFamily) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.firstLineIndent) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.scriptMode) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.duoLayoutPreference) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: settings.pageTurnMode) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: manualTabletopMode) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad, force: true) }
            .onChange(of: duoSnapshot.hingePosture) { _, _ in updateSnapshotAndPaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad) }
        }
        .ignoresSafeArea()
        .observeDuoHinge { posture, angle in
            duoSnapshot.hingePosture = posture
            duoSnapshot.hingeAngleDegrees = angle
        }
        // ALWAYS hide status bar (no clock, no Wi-Fi) so outer screen right edge is 100% usable!
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
            if let b = book {
                currentChapterIndex = b.currentChapterIndex
                currentCharOffset = b.currentCharOffset
                loadChapter(index: currentChapterIndex, targetCharOffset: currentCharOffset)
            }
            audioEngine.onChapterAutoAdvanced = { advancedBookId, nextIdx in
                if advancedBookId == bookId {
                    loadChapter(index: nextIdx, targetCharOffset: 0)
                }
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            persistProgress()
        }
        .onChange(of: audioEngine.currentParagraphIndex) { _, newParaIdx in
            guard audioEngine.currentBookId == bookId,
                  audioEngine.currentChapterIndex == currentChapterIndex,
                  let targetPage = PaginationEngine.pageIndex(forParagraphIndex: newParaIdx, in: pages) else { return }

            let mode = duoSnapshot.resolveLayoutMode(
                preference: effectiveLayoutPreference,
                enableTabletopDeck: settings.enableTabletopAudioDeck,
                manualTabletopPreview: manualTabletopMode
            )
            if case .dualPageSpread = mode {
                let spreadStart = (targetPage / 2) * 2
                if currentPageIndex != spreadStart {
                    withAnimation(.easeInOut(duration: 0.22)) { currentPageIndex = spreadStart }
                    syncOffsetFromCurrentPage()
                }
            } else if currentPageIndex != targetPage {
                withAnimation(.easeInOut(duration: 0.22)) { currentPageIndex = targetPage }
                syncOffsetFromCurrentPage()
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            ReaderSettingsSheet(settings: settings, isInnerDisplay: duoSnapshot.isInnerExpanded)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showTOCSheet) {
            if let book {
                ReaderTOCSheet(
                    book: book,
                    currentChapterIndex: currentChapterIndex,
                    onSelectChapter: { idx in
                        loadChapter(index: idx, targetCharOffset: 0)
                        showTOCSheet = false
                    },
                    onSelectBookmark: { bm in
                        loadChapter(index: bm.chapterIndex, targetCharOffset: bm.charOffset)
                        showTOCSheet = false
                    }
                )
            }
        }
        .sheet(isPresented: $showQuickDubSheet) {
            if let book, let meta = currentChapterMeta {
                ChapterQuickDubSheet(
                    book: book,
                    chapterIndex: currentChapterIndex,
                    chapterMeta: meta,
                    customInstruction: $chapterCustomInstruction
                )
                .presentationDetents([.medium, .large])
            }
        }
        .fullScreenCover(isPresented: $showAudiobookPlayer) {
            AudiobookPlayerView()
        }
    }

    // MARK: - Unified Paged Surface Supporting ALL 4 Paged Turn Modes (Curl / Cover / Slide / None)

    @ViewBuilder
    private func pagedSurface(
        book: Book,
        snapshot: DuoGeometrySnapshot,
        isSpread: Bool,
        leftWidth: CGFloat,
        gutterWidth: CGFloat,
        rightWidth: CGFloat,
        isBookFolded: Bool,
        topPad: CGFloat,
        bottomPad: CGFloat
    ) -> some View {
        let renderKey = "\(currentChapterIndex)_\(pages.count)_\(Int(snapshot.size.width))x\(Int(snapshot.size.height))_\(theme.rawValue)_\(settings.fontSize(isInnerDisplay: snapshot.isInnerExpanded))_\(activeTTSParagraphIndex ?? -1)_\(isSpread)"

        if settings.pageTurnMode == .curl {
            // 3D Paper Page-Curl Mode (Real UIPageViewController with .mid spine on iPhone Duo unfolded!)
            PageCurlContainerView(
                pageCount: max(1, pages.count),
                currentPageIndex: Binding(
                    get: { currentPageIndex },
                    set: { newVal in
                        currentPageIndex = isSpread ? (newVal / 2) * 2 : newVal
                        syncOffsetFromCurrentPage()
                    }
                ),
                isDualSpread: isSpread,
                backgroundColor: UIColor(theme.backgroundColor),
                renderKey: renderKey,
                pageBuilder: { pageIdx in
                    curlSingleLeaf(
                        book: book,
                        pageIndex: pageIdx,
                        isSpread: isSpread,
                        topPad: topPad,
                        bottomPad: bottomPad,
                        isInnerDisplay: snapshot.isInnerExpanded
                    )
                },
                onTapCenter: {
                    withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                },
                onReachPreviousChapter: {
                    if currentChapterIndex > 0 {
                        loadChapter(index: currentChapterIndex - 1, targetCharOffset: 0, jumpToLastPage: true)
                    }
                },
                onReachNextChapter: {
                    if currentChapterIndex + 1 < book.chapters.count {
                        loadChapter(index: currentChapterIndex + 1, targetCharOffset: 0)
                    }
                }
            )
            .id("curl_\(isSpread)_\(Int(snapshot.size.width))x\(Int(snapshot.size.height))")
        } else {
            // Cover / Slide / None interactive paged surface
            let step = isSpread ? 2 : 1
            let currIdx = isSpread ? (currentPageIndex / 2) * 2 : currentPageIndex
            let nextIdx = currIdx + step
            let prevIdx = currIdx - step

            ZStack {
                // Underlying page for Cover / Slide animations
                if settings.pageTurnMode == .cover || settings.pageTurnMode == .slide {
                    if dragOffsetX < 0 && nextIdx < pages.count {
                        pageFrame(
                            book: book,
                            startIndex: nextIdx,
                            snapshot: snapshot,
                            isSpread: isSpread,
                            leftWidth: leftWidth,
                            gutterWidth: gutterWidth,
                            rightWidth: rightWidth,
                            isBookFolded: isBookFolded,
                            topPad: topPad,
                            bottomPad: bottomPad
                        )
                        .offset(x: settings.pageTurnMode == .slide ? snapshot.size.width + dragOffsetX : 0)
                    } else if dragOffsetX > 0 && prevIdx >= 0 {
                        pageFrame(
                            book: book,
                            startIndex: prevIdx,
                            snapshot: snapshot,
                            isSpread: isSpread,
                            leftWidth: leftWidth,
                            gutterWidth: gutterWidth,
                            rightWidth: rightWidth,
                            isBookFolded: isBookFolded,
                            topPad: topPad,
                            bottomPad: bottomPad
                        )
                        .offset(x: settings.pageTurnMode == .slide ? -snapshot.size.width + dragOffsetX : 0)
                    }
                }

                // Active foreground page
                pageFrame(
                    book: book,
                    startIndex: currIdx,
                    snapshot: snapshot,
                    isSpread: isSpread,
                    leftWidth: leftWidth,
                    gutterWidth: gutterWidth,
                    rightWidth: rightWidth,
                    isBookFolded: isBookFolded,
                    topPad: topPad,
                    bottomPad: bottomPad
                )
                .background(theme.backgroundColor)
                .shadow(
                    color: (settings.pageTurnMode == .cover && abs(dragOffsetX) > 2) ? .black.opacity(0.28) : .clear,
                    radius: 14,
                    x: dragOffsetX < 0 ? 8 : -8
                )
                .offset(x: (settings.pageTurnMode == .none) ? 0 : dragOffsetX)
            }
            .contentShape(Rectangle())
            // Bulletproof 26% Left / 48% Center (Menu) / 26% Right tap zone — NEVER hijacked!
            .gesture(
                SpatialTapGesture(coordinateSpace: .local)
                    .onEnded { value in
                        let ratio = value.location.x / max(1, snapshot.size.width)
                        if ratio < 0.26 {
                            animatePageTurn(step: -step, isSpread: isSpread, width: snapshot.size.width)
                        } else if ratio > 0.74 {
                            animatePageTurn(step: step, isSpread: isSpread, width: snapshot.size.width)
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                        }
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 16)
                    .onChanged { val in
                        guard abs(val.translation.width) > abs(val.translation.height) * 0.8 else { return }
                        if settings.pageTurnMode != .none {
                            dragOffsetX = val.translation.width
                        }
                    }
                    .onEnded { val in
                        guard abs(val.translation.width) > abs(val.translation.height) * 0.8 else {
                            withAnimation(.easeOut(duration: 0.18)) { dragOffsetX = 0 }
                            return
                        }
                        if val.translation.width < -45 {
                            animatePageTurn(step: step, isSpread: isSpread, width: snapshot.size.width)
                        } else if val.translation.width > 45 {
                            animatePageTurn(step: -step, isSpread: isSpread, width: snapshot.size.width)
                        } else {
                            withAnimation(.spring(duration: 0.22)) { dragOffsetX = 0 }
                        }
                    }
            )
        }
    }

    @ViewBuilder
    private func curlSingleLeaf(
        book: Book,
        pageIndex: Int,
        isSpread: Bool,
        topPad: CGFloat,
        bottomPad: CGFloat,
        isInnerDisplay: Bool
    ) -> some View {
        let isRight = isSpread && (pageIndex % 2 == 1)
        ZStack {
            theme.backgroundColor
            if let page = pages[safe: pageIndex] {
                ReaderPageView(
                    page: page,
                    totalPages: pages.count,
                    bookTitle: book.title,
                    chapterTitle: currentChapterMeta?.title ?? "",
                    bookProgress: book.progressFraction,
                    isRightSideOfSpread: isRight,
                    hasAIAudio: currentChapterTrack != nil,
                    activeTTSParagraphIndex: activeTTSParagraphIndex,
                    settings: settings,
                    isInnerDisplay: isInnerDisplay,
                    onLongPressPlayParagraph: { pIdx in
                        audioEngine.playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: pIdx)
                    }
                )
                .padding(.leading, isSpread ? (isRight ? 18 : 26) : 18)
                .padding(.trailing, isSpread ? (isRight ? 26 : 18) : 18)
                .padding(.top, topPad)
                .padding(.bottom, bottomPad)
            } else {
                endOfChapterColophon(book: book)
            }
        }
    }

    @ViewBuilder
    private func pageFrame(
        book: Book,
        startIndex: Int,
        snapshot: DuoGeometrySnapshot,
        isSpread: Bool,
        leftWidth: CGFloat,
        gutterWidth: CGFloat,
        rightWidth: CGFloat,
        isBookFolded: Bool,
        topPad: CGFloat,
        bottomPad: CGFloat
    ) -> some View {
        if isSpread {
            let leftPage = pages[safe: startIndex] ?? ReaderPage(pageIndex: 0, charStart: 0, charLength: 0, slices: [])
            let rightPage = pages[safe: startIndex + 1]

            HStack(spacing: 0) {
                ReaderPageView(
                    page: leftPage,
                    totalPages: pages.count,
                    bookTitle: book.title,
                    chapterTitle: currentChapterMeta?.title ?? "",
                    bookProgress: book.progressFraction,
                    isRightSideOfSpread: false,
                    hasAIAudio: currentChapterTrack != nil,
                    activeTTSParagraphIndex: activeTTSParagraphIndex,
                    settings: settings,
                    isInnerDisplay: true,
                    onLongPressPlayParagraph: { pIdx in
                        audioEngine.playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: pIdx)
                    }
                )
                .padding(.leading, 26)
                .padding(.trailing, 10)
                .padding(.top, topPad)
                .padding(.bottom, bottomPad)
                .frame(width: leftWidth, height: snapshot.size.height)

                // Central Duo Hinge Gutter
                ZStack {
                    if settings.showBookSpineShadow {
                        LinearGradient(
                            colors: [
                                Color.clear,
                                Color.black.opacity(theme.isDark ? (isBookFolded ? 0.45 : 0.25) : (isBookFolded ? 0.14 : 0.07)),
                                Color.black.opacity(theme.isDark ? (isBookFolded ? 0.55 : 0.30) : (isBookFolded ? 0.18 : 0.09)),
                                Color.clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
                    Rectangle()
                        .fill(theme.secondaryTextColor.opacity(isBookFolded ? 0.25 : 0.12))
                        .frame(width: 0.5)
                }
                .frame(width: gutterWidth, height: snapshot.size.height)

                Group {
                    if let rightPage {
                        ReaderPageView(
                            page: rightPage,
                            totalPages: pages.count,
                            bookTitle: book.title,
                            chapterTitle: currentChapterMeta?.title ?? "",
                            bookProgress: book.progressFraction,
                            isRightSideOfSpread: true,
                            hasAIAudio: currentChapterTrack != nil,
                            activeTTSParagraphIndex: activeTTSParagraphIndex,
                            settings: settings,
                            isInnerDisplay: true,
                            onLongPressPlayParagraph: { pIdx in
                                audioEngine.playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: pIdx)
                            }
                        )
                    } else {
                        endOfChapterColophon(book: book)
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 26)
                .padding(.top, topPad)
                .padding(.bottom, bottomPad)
                .frame(width: rightWidth, height: snapshot.size.height)
            }
        } else {
            // FULL-BLEED OUTER SCREEN SINGLE PAGE (reclaims entire right-side status bar area!)
            let safePage = pages[safe: startIndex] ?? ReaderPage(pageIndex: 0, charStart: 0, charLength: 0, slices: [])
            ReaderPageView(
                page: safePage,
                totalPages: pages.count,
                bookTitle: book.title,
                chapterTitle: currentChapterMeta?.title ?? "",
                bookProgress: book.progressFraction,
                isRightSideOfSpread: false,
                hasAIAudio: currentChapterTrack != nil,
                activeTTSParagraphIndex: activeTTSParagraphIndex,
                settings: settings,
                isInnerDisplay: snapshot.isInnerExpanded,
                onLongPressPlayParagraph: { pIdx in
                    audioEngine.playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: pIdx)
                }
            )
            .padding(.horizontal, snapshot.isInnerExpanded ? 32 : 18)
            .padding(.top, topPad)
            .padding(.bottom, bottomPad)
            .frame(width: snapshot.size.width, height: snapshot.size.height)
        }
    }

    @ViewBuilder
    private func endOfChapterColophon(book: Book) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "book.closed.fill")
                .font(.system(size: 30))
                .foregroundStyle(theme.secondaryTextColor.opacity(0.6))
            Text("本章完")
                .font(settings.fontFamily.swiftUIFont(size: 20, weight: .semibold))
                .foregroundStyle(theme.secondaryTextColor)
            if currentChapterIndex + 1 < book.chapters.count {
                Button {
                    loadChapter(index: currentChapterIndex + 1, targetCharOffset: 0)
                } label: {
                    Label("继续阅读下一章", systemImage: "arrow.right")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(theme.accentColor, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tabletop / Flex Audio Deck

    @ViewBuilder
    private func tabletopDeckReader(
        book: Book,
        snapshot: DuoGeometrySnapshot,
        topHeight: CGFloat,
        hingeHeight: CGFloat,
        bottomHeight: CGFloat,
        topPad: CGFloat
    ) -> some View {
        let safePage = pages[safe: currentPageIndex] ?? ReaderPage(pageIndex: 0, charStart: 0, charLength: 0, slices: [])
        VStack(spacing: 0) {
            ReaderPageView(
                page: safePage,
                totalPages: pages.count,
                bookTitle: book.title,
                chapterTitle: currentChapterMeta?.title ?? "",
                bookProgress: book.progressFraction,
                isRightSideOfSpread: false,
                hasAIAudio: currentChapterTrack != nil,
                activeTTSParagraphIndex: activeTTSParagraphIndex,
                settings: settings,
                isInnerDisplay: true,
                onLongPressPlayParagraph: { pIdx in
                    audioEngine.playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: pIdx)
                }
            )
            .padding(.horizontal, 28)
            .padding(.top, topPad)
            .padding(.bottom, 8)
            .frame(height: topHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
            }

            HStack {
                Rectangle().fill(theme.secondaryTextColor.opacity(0.2)).frame(height: 0.5)
                Text(snapshot.hingePosture == .partiallyOpen ? String(format: "折卷桌面听书台 · %.0f°", snapshot.hingeAngleDegrees) : "折卷桌面听书台")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.secondaryTextColor)
                    .fixedSize()
                Rectangle().fill(theme.secondaryTextColor.opacity(0.2)).frame(height: 0.5)
            }
            .padding(.horizontal, 24)
            .frame(height: hingeHeight)
            .background(theme.secondarySurface.opacity(0.55))

            TabletopControlDeck(
                book: book,
                chapterIndex: currentChapterIndex,
                chapterTitle: currentChapterMeta?.title ?? "",
                aiTrack: currentChapterTrack,
                activeDubJob: currentChapterDubJob,
                settings: settings,
                audioEngine: audioEngine,
                onPrevPage: { turnPageImmediate(step: -1, isSpread: false) },
                onNextPage: { turnPageImmediate(step: 1, isSpread: false) },
                onPrevChapter: { if currentChapterIndex > 0 { loadChapter(index: currentChapterIndex - 1, targetCharOffset: 0) } },
                onNextChapter: { if currentChapterIndex + 1 < book.chapters.count { loadChapter(index: currentChapterIndex + 1, targetCharOffset: 0) } },
                onRequestAIDub: { showQuickDubSheet = true },
                onOpenTOC: { showTOCSheet = true }
            )
            .frame(height: bottomHeight)
        }
    }

    // MARK: - Seamless Continuous Multi-Chapter Vertical Scroll Mode

    @ViewBuilder
    private func verticalScrollReader(book: Book, snapshot: DuoGeometrySnapshot, topPad: CGFloat, bottomPad: CGFloat) -> some View {
        let loadedIndices: [Int] = scrollLoadedChapterIndices.isEmpty ? [currentChapterIndex] : scrollLoadedChapterIndices

        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: CGFloat(settings.paragraphSpacing)) {
                    // Optional top trigger to load previous chapter seamlessly without sudden jump
                    if let firstIdx = loadedIndices.first, firstIdx > 0 {
                        Button {
                            loadChapter(index: firstIdx - 1, targetCharOffset: 0)
                        } label: {
                            Label("载入上一章：\(book.chapters[safe: firstIdx - 1]?.title ?? "")", systemImage: "arrow.up.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(theme.secondaryTextColor)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(theme.secondarySurface.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, topPad + 6)
                    }

                    ForEach(loadedIndices, id: \.self) { chIdx in
                        if let content = scrollChapterContent(book: book, index: chIdx) {
                            VStack(alignment: .leading, spacing: CGFloat(settings.paragraphSpacing)) {
                                if chIdx != loadedIndices.first {
                                    HStack(spacing: 10) {
                                        Rectangle().fill(theme.secondaryTextColor.opacity(0.22)).frame(height: 0.5)
                                        Text("第 \(chIdx + 1) 章")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(theme.secondaryTextColor)
                                        Rectangle().fill(theme.secondaryTextColor.opacity(0.22)).frame(height: 0.5)
                                    }
                                    .padding(.top, 26)
                                    .padding(.bottom, 6)
                                }

                                Text(settings.scriptMode.convert(content.title))
                                    .font(settings.fontFamily.swiftUIFont(size: settings.fontSize(isInnerDisplay: snapshot.isInnerExpanded) + 6, weight: .bold))
                                    .foregroundStyle(theme.textColor)
                                    .padding(.top, chIdx == loadedIndices.first ? topPad + 8 : 4)
                                    .padding(.bottom, 8)
                                    .id("ch_header_\(chIdx)")
                                    .onAppear {
                                        syncActiveScrollChapter(book: book, index: chIdx, content: content)
                                    }

                                ForEach(Array(content.paragraphs.enumerated()), id: \.offset) { pIdx, para in
                                    let isHighlighted = (audioEngine.currentBookId == bookId
                                        && audioEngine.currentChapterIndex == chIdx
                                        && (audioEngine.isPlaying || audioEngine.isPaused || audioEngine.isBufferingOfflineVoice)
                                        && audioEngine.currentParagraphIndex == pIdx)
                                    let converted = settings.scriptMode.convert(para)
                                    let display = settings.firstLineIndent ? "\u{3000}\u{3000}" + converted : converted

                                    Text(display)
                                        .font(settings.fontFamily.swiftUIFont(size: settings.fontSize(isInnerDisplay: snapshot.isInnerExpanded)))
                                        .foregroundStyle(theme.textColor)
                                        .lineSpacing(settings.lineSpacing(isInnerDisplay: snapshot.isInnerExpanded))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.vertical, isHighlighted ? 6 : 0)
                                        .padding(.horizontal, isHighlighted ? 8 : 0)
                                        .background(isHighlighted ? theme.highlightFill : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                        .id("\(chIdx)_\(pIdx)")
                                        .contextMenu {
                                            Button {
                                                audioEngine.playChapter(book: book, chapterIndex: chIdx, startParagraph: pIdx)
                                                showAudiobookPlayer = true
                                            } label: {
                                                Label("从本段开始听书", systemImage: "headphones")
                                            }
                                        }
                                        .onAppear {
                                            if pIdx == 0 || pIdx == content.paragraphs.count / 2 {
                                                syncActiveScrollChapter(book: book, index: chIdx, content: content)
                                            }
                                            if pIdx >= max(0, content.paragraphs.count - 3) {
                                                appendNextScrollChapterIfNeeded(book: book, after: chIdx)
                                            }
                                        }
                                }

                                // Auto-load next chapter sentinel seamlessly when reaching chapter end!
                                Color.clear
                                    .frame(height: 8)
                                    .onAppear {
                                        appendNextScrollChapterIfNeeded(book: book, after: chIdx)
                                    }
                            }
                        }
                    }

                    // End-of-book footer when no more chapters remain
                    if let lastIdx = loadedIndices.last, lastIdx + 1 >= book.chapters.count {
                        VStack(spacing: 8) {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(theme.accentColor.opacity(0.75))
                            Text("已阅读至本书最新章节末尾")
                                .font(.caption)
                                .foregroundStyle(theme.secondaryTextColor)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .padding(.bottom, bottomPad + 40)
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.8)
                            Text("正在无缝衔接下一章…")
                                .font(.caption)
                                .foregroundStyle(theme.secondaryTextColor)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .padding(.bottom, bottomPad + 20)
                    }
                }
                .padding(.horizontal, snapshot.isInnerExpanded ? 44 : 18)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
                }
            }
            .onChange(of: audioEngine.currentParagraphIndex) { _, pIdx in
                if audioEngine.currentBookId == bookId {
                    let targetCh = audioEngine.currentChapterIndex
                    if !scrollLoadedChapterIndices.contains(targetCh) {
                        ensureScrollChapterLoaded(book: book, index: targetCh)
                    }
                    withAnimation { scrollProxy.scrollTo("\(targetCh)_\(pIdx)", anchor: .center) }
                }
            }
        }
    }

    private func scrollChapterContent(book: Book, index: Int) -> ChapterContent? {
        if let cached = scrollChapterContents[index] { return cached }
        guard let meta = book.chapters[safe: index] else { return nil }
        return store.loadChapterContent(bookId: bookId, chapterId: meta.id)
    }

    private func ensureScrollChapterLoaded(book: Book, index: Int) {
        guard let meta = book.chapters[safe: index] else { return }
        if scrollChapterContents[index] == nil,
           let content = store.loadChapterContent(bookId: bookId, chapterId: meta.id) {
            scrollChapterContents[index] = content
        }
        if !scrollLoadedChapterIndices.contains(index) {
            scrollLoadedChapterIndices.append(index)
            scrollLoadedChapterIndices.sort()
        }
    }

    private func appendNextScrollChapterIfNeeded(book: Book, after chIdx: Int) {
        let nextIdx = chIdx + 1
        guard nextIdx < book.chapters.count,
              !scrollLoadedChapterIndices.contains(nextIdx),
              let meta = book.chapters[safe: nextIdx] else { return }
        if let nextContent = store.loadChapterContent(bookId: bookId, chapterId: meta.id) {
            scrollChapterContents[nextIdx] = nextContent
            scrollLoadedChapterIndices.append(nextIdx)
            // Keep memory tidy if user scrolls through dozens of chapters continuously
            if scrollLoadedChapterIndices.count > 24 {
                let dropIdx = scrollLoadedChapterIndices.removeFirst()
                if dropIdx != currentChapterIndex {
                    scrollChapterContents.removeValue(forKey: dropIdx)
                }
            }
        }
    }

    private func syncActiveScrollChapter(book: Book, index: Int, content: ChapterContent) {
        if currentChapterIndex != index {
            currentChapterIndex = index
            currentCharOffset = 0
            chapterContent = content
            persistProgress()
        }
    }

    // MARK: - Minimalist Floating Reader Chrome

    @ViewBuilder
    private func readerChromeOverlay(
        book: Book,
        snapshot: DuoGeometrySnapshot,
        layoutMode: DuoReaderLayoutMode,
        safeInsets: EdgeInsets
    ) -> some View {
        let isBookmarked = book.bookmarks.contains(where: { $0.chapterIndex == currentChapterIndex && abs($0.charOffset - currentCharOffset) < 120 })
        let isPlayingThis = audioEngine.currentBookId == bookId && audioEngine.currentChapterIndex == currentChapterIndex && audioEngine.isPlaying

        ZStack {
            // Tap empty middle region to dismiss controls smoothly
            Color.black.opacity(0.001)
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.18)) { showControls = false }
                }

            VStack(spacing: 0) {
                // Top Bar
                HStack(spacing: 10) {
                    Button {
                        persistProgress()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.headline)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(snapshot.statusBadgeText)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(theme.accentColor)
                            Text("· \(settings.pageTurnMode.rawValue)翻页")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if let src = currentChapterMeta?.sourceURL, src.hasPrefix("http") {
                        Button {
                            repairCurrentChapter(book: book)
                        } label: {
                            if isRepairingChapter {
                                ProgressView()
                                    .scaleEffect(0.75)
                                    .frame(width: 34, height: 34)
                                    .background(.ultraThinMaterial, in: Circle())
                            } else {
                                Image(systemName: "wand.and.stars")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 34, height: 34)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                        }
                        .disabled(isRepairingChapter)
                        .accessibilityLabel("重新解析修复本章排版")
                    }

                    Button {
                        showQuickDubSheet = true
                    } label: {
                        Label(currentChapterTrack == nil ? "Breeze 配音" : "重配", systemImage: "waveform.badge.mic")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(theme.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(theme.accentColor)
                    }

                    Button {
                        let excerpt = pages[safe: currentPageIndex]?.excerptText ?? currentChapterMeta?.title ?? ""
                        store.toggleBookmark(
                            bookId: bookId,
                            chapterIndex: currentChapterIndex,
                            chapterTitle: currentChapterMeta?.title ?? "",
                            charOffset: currentCharOffset,
                            excerpt: excerpt
                        )
                    } label: {
                        Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                            .font(.headline)
                            .foregroundStyle(isBookmarked ? theme.accentColor : .primary)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, max(16, safeInsets.top))
                .padding(.bottom, 10)
                .background(.ultraThinMaterial)

                Spacer()

                // Bottom Bar
                VStack(spacing: 12) {
                    if let repairNotice {
                        Text(repairNotice)
                            .font(.caption2)
                            .foregroundStyle(theme.accentColor)
                            .lineLimit(2)
                    }
                    if let err = audioEngine.lastError {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }

                    // Chapter & Page Scrubber
                    HStack(spacing: 12) {
                        Button("上一章") {
                            if currentChapterIndex > 0 {
                                loadChapter(index: currentChapterIndex - 1, targetCharOffset: 0)
                            }
                        }
                        .font(.caption.weight(.medium))
                        .disabled(currentChapterIndex <= 0)

                        Slider(
                            value: Binding(
                                get: { Double(currentPageIndex) },
                                set: { newVal in
                                    let idx = Int(newVal.rounded())
                                    if case .dualPageSpread = layoutMode {
                                        currentPageIndex = (idx / 2) * 2
                                    } else {
                                        currentPageIndex = idx
                                    }
                                    syncOffsetFromCurrentPage()
                                }
                            ),
                            in: 0...Double(max(1, pages.count - 1))
                        )
                        .tint(theme.accentColor)

                        Button("下一章") {
                            if currentChapterIndex + 1 < book.chapters.count {
                                loadChapter(index: currentChapterIndex + 1, targetCharOffset: 0)
                            }
                        }
                        .font(.caption.weight(.medium))
                        .disabled(currentChapterIndex + 1 >= book.chapters.count)
                    }

                    // Quick Action Buttons (including direct 翻页模式 quick menu!)
                    HStack {
                        chromeActionButton(title: "目录", icon: "list.bullet") {
                            showTOCSheet = true
                        }
                        Spacer()
                        chromeActionButton(
                            title: isPlayingThis ? "听书播放器" : "听书模式",
                            icon: isPlayingThis ? "waveform.circle.fill" : "headphones",
                            highlighted: isPlayingThis
                        ) {
                            if audioEngine.currentBookId != bookId || audioEngine.currentChapterIndex != currentChapterIndex || (!audioEngine.isPlaying && !audioEngine.isPaused) {
                                let startPara = pages[safe: currentPageIndex]?.firstParagraphIndex ?? 0
                                audioEngine.playChapter(book: book, chapterIndex: currentChapterIndex, startParagraph: startPara)
                            }
                            showControls = false
                            showAudiobookPlayer = true
                        }
                        Spacer()
                        Menu {
                            ForEach(PageTurnMode.allCases) { mode in
                                Button {
                                    settings.pageTurnMode = mode
                                } label: {
                                    Label(mode.rawValue + "翻页", systemImage: settings.pageTurnMode == mode ? "checkmark" : mode.iconName)
                                }
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: settings.pageTurnMode.iconName)
                                    .font(.system(size: 18, weight: .medium))
                                Text(settings.pageTurnMode.rawValue)
                                    .font(.caption2)
                            }
                            .foregroundStyle(.primary)
                            .frame(minWidth: 54)
                        }
                        Spacer()
                        if snapshot.isInnerExpanded {
                            chromeActionButton(
                                title: manualTabletopMode ? "还原双页" : "听书台",
                                icon: manualTabletopMode ? "book.pages" : "rectangle.split.1x2",
                                highlighted: manualTabletopMode
                            ) {
                                withAnimation(.spring(duration: 0.3)) { manualTabletopMode.toggle() }
                            }
                            Spacer()
                        }
                        chromeActionButton(title: "排版", icon: "textformat.size") {
                            showSettingsSheet = true
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, max(16, safeInsets.bottom))
                .background(.ultraThinMaterial)
            }
        }
    }

    @ViewBuilder
    private func chromeActionButton(title: String, icon: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                Text(title)
                    .font(.caption2)
            }
            .foregroundStyle(highlighted ? theme.accentColor : .primary)
            .frame(minWidth: 54)
        }
    }

    // MARK: - Helpers, Pagination & Page Turning

    private func topOcclusionClearance(occlusions: [CGRect], height: CGFloat) -> CGFloat {
        let topOnes = occlusions.filter { $0.minY < height * 0.15 }
        if let maxBottom = topOnes.map({ $0.maxY }).max(), maxBottom > 0 {
            return max(22, maxBottom + 8)
        }
        return 22
    }

    private func animatePageTurn(step: Int, isSpread: Bool, width: CGFloat) {
        if showControls {
            withAnimation(.easeInOut(duration: 0.15)) { showControls = false }
        }
        let curr = isSpread ? (currentPageIndex / 2) * 2 : currentPageIndex
        let next = curr + step

        if settings.pageTurnMode == .none {
            dragOffsetX = 0
            turnPageImmediate(step: step, isSpread: isSpread)
            return
        }

        if next < 0 || next >= pages.count {
            withAnimation(.easeOut(duration: 0.18)) { dragOffsetX = 0 }
            turnPageImmediate(step: step, isSpread: isSpread)
            return
        }

        let targetOffset: CGFloat = step > 0 ? -width : width
        withAnimation(.easeOut(duration: 0.22)) {
            dragOffsetX = targetOffset
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            dragOffsetX = 0
            currentPageIndex = isSpread ? (next / 2) * 2 : next
            syncOffsetFromCurrentPage()
        }
    }

    private func turnPageImmediate(step: Int, isSpread: Bool) {
        if showControls {
            withAnimation(.easeInOut(duration: 0.15)) { showControls = false }
        }
        guard let book else { return }
        let nextIdx = currentPageIndex + step
        if nextIdx < 0 {
            if currentChapterIndex > 0 {
                loadChapter(index: currentChapterIndex - 1, targetCharOffset: 0, jumpToLastPage: true)
            }
        } else if nextIdx >= pages.count {
            if currentChapterIndex + 1 < book.chapters.count {
                loadChapter(index: currentChapterIndex + 1, targetCharOffset: 0)
            }
        } else {
            currentPageIndex = isSpread ? (nextIdx / 2) * 2 : nextIdx
            syncOffsetFromCurrentPage()
        }
    }

    private func loadChapter(index: Int, targetCharOffset: Int, jumpToLastPage: Bool = false) {
        guard let book, let meta = book.chapters[safe: index] else { return }
        currentChapterIndex = index
        currentCharOffset = targetCharOffset
        let loaded = store.loadChapterContent(bookId: bookId, chapterId: meta.id)
        chapterContent = loaded
        scrollChapterContents = loaded.map { [index: $0] } ?? [:]
        scrollLoadedChapterIndices = [index]
        lastLayoutKey = ""
        let mode = duoSnapshot.resolveLayoutMode(
            preference: effectiveLayoutPreference,
            enableTabletopDeck: settings.enableTabletopAudioDeck,
            manualTabletopPreview: manualTabletopMode
        )
        repaginate(snapshot: duoSnapshot, layoutMode: mode, topPad: 22, bottomPad: 18, jumpToLastPage: jumpToLastPage)
        persistProgress()
    }

    private func repairCurrentChapter(book: Book) {
        guard let meta = book.chapters[safe: currentChapterIndex] else { return }
        let nextURL = book.chapters[safe: currentChapterIndex + 1]?.sourceURL.flatMap { URL(string: $0) }
        isRepairingChapter = true
        repairNotice = "正在用深度渲染重新抓取本章（修复倒序/缺字/下一页）…"
        Task {
            do {
                let (newMeta, newContent) = try await WebNovelScraperService.shared.refetchSingleChapter(
                    meta: meta,
                    nextChapterURL: nextURL
                )
                await MainActor.run {
                    store.replaceChapter(bookId: book.id, chapterIndex: currentChapterIndex, meta: newMeta, content: newContent)
                    loadChapter(index: currentChapterIndex, targetCharOffset: 0)
                    isRepairingChapter = false
                    repairNotice = "本章已重新解析修复（共 \(newMeta.characterCount) 字）"
                }
            } catch {
                await MainActor.run {
                    isRepairingChapter = false
                    repairNotice = "本章修复失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func updateSnapshotAndPaginate(
        snapshot: DuoGeometrySnapshot,
        layoutMode: DuoReaderLayoutMode,
        topPad: CGFloat,
        bottomPad: CGFloat,
        force: Bool = false
    ) {
        duoSnapshot = snapshot
        guard snapshot.size.width > 50, snapshot.size.height > 50 else { return }
        let key = "\(Int(snapshot.size.width))x\(Int(snapshot.size.height))_\(layoutMode)_\(settings.fontSize(isInnerDisplay: snapshot.isInnerExpanded))_\(settings.lineSpacing(isInnerDisplay: snapshot.isInnerExpanded))_\(settings.fontFamily.rawValue)_\(settings.scriptMode.rawValue)_\(currentChapterIndex)"
        if !force && key == lastLayoutKey { return }
        lastLayoutKey = key
        repaginate(snapshot: snapshot, layoutMode: layoutMode, topPad: topPad, bottomPad: bottomPad)
    }

    private func repaginate(
        snapshot: DuoGeometrySnapshot,
        layoutMode: DuoReaderLayoutMode,
        topPad: CGFloat,
        bottomPad: CGFloat,
        jumpToLastPage: Bool = false
    ) {
        guard let chapter = chapterContent, snapshot.size.width > 50, snapshot.size.height > 50 else { return }

        let columnWidth: CGFloat
        let columnHeight: CGFloat
        let verticalChrome = topPad + bottomPad + 92

        switch layoutMode {
        case .singlePage:
            let hPad: CGFloat = snapshot.isInnerExpanded ? 64 : 36
            columnWidth = max(160, snapshot.size.width - hPad)
            columnHeight = max(180, snapshot.size.height - verticalChrome)
        case .dualPageSpread(let leftW, _, let rightW, _):
            columnWidth = max(150, min(leftW, rightW) - 38)
            columnHeight = max(180, snapshot.size.height - verticalChrome)
        case .tabletopAudioDeck(let topH, _, _):
            columnWidth = max(180, snapshot.size.width - 56)
            columnHeight = max(110, topH - topPad - 62)
        case .verticalScroll:
            columnWidth = max(160, snapshot.size.width - 36)
            columnHeight = max(180, snapshot.size.height - verticalChrome)
        }

        let config = PaginationEngine.Config(
            pageWidth: columnWidth,
            pageHeight: columnHeight,
            fontSize: settings.fontSize(isInnerDisplay: snapshot.isInnerExpanded),
            lineSpacing: settings.lineSpacing(isInnerDisplay: snapshot.isInnerExpanded),
            paragraphSpacing: CGFloat(settings.paragraphSpacing),
            fontFamily: settings.fontFamily,
            firstLineIndent: settings.firstLineIndent,
            scriptMode: settings.scriptMode
        )

        let newPages = PaginationEngine.paginate(chapter: chapter, config: config)
        self.pages = newPages

        let targetIdx = jumpToLastPage
            ? max(0, newPages.count - 1)
            : PaginationEngine.pageIndex(forCharOffset: currentCharOffset, in: newPages)

        if case .dualPageSpread = layoutMode {
            self.currentPageIndex = (targetIdx / 2) * 2
        } else {
            self.currentPageIndex = targetIdx
        }
        syncOffsetFromCurrentPage()
    }

    private func syncOffsetFromCurrentPage() {
        if let p = pages[safe: currentPageIndex] {
            currentCharOffset = p.charStart
            persistProgress()
        }
    }

    private func persistProgress() {
        store.updateReadingProgress(bookId: bookId, chapterIndex: currentChapterIndex, charOffset: currentCharOffset)
    }
}

// MARK: - Chapter & Bookmark Drawer (Auto-Scrolls Directly to Current Reading Chapter!)

private struct ReaderTOCSheet: View {
    let book: Book
    let currentChapterIndex: Int
    let onSelectChapter: (Int) -> Void
    let onSelectBookmark: (BookmarkItem) -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(ReaderSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Int = 0
    @State private var searchText = ""
    @State private var isReversedOrder = false

    private var displayedChapters: [ChapterMeta] {
        let base = searchText.isEmpty
            ? book.chapters
            : book.chapters.filter {
                $0.title.localizedCaseInsensitiveContains(searchText)
                    || AudioPlayerEngine.toSimplified($0.title).localizedCaseInsensitiveContains(searchText)
            }
        return isReversedOrder ? base.reversed() : base
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                VStack(spacing: 0) {
                    Picker("", selection: $tab) {
                        Text("章节目录 (\(book.chapters.count))").tag(0)
                        Text("书签 (\(book.bookmarks.count))").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                    if tab == 0 {
                        List(displayedChapters) { ch in
                            let track = store.audioTrack(bookId: book.id, chapterId: ch.id)
                            let isCurrent = (ch.index == currentChapterIndex)
                            Button {
                                onSelectChapter(ch.index)
                            } label: {
                                HStack(spacing: 10) {
                                    if isCurrent {
                                        RoundedRectangle(cornerRadius: 2)
                                            .fill(Color.accentColor)
                                            .frame(width: 3.5, height: 28)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(settings.scriptMode.convert(ch.title))
                                            .font(.subheadline.weight(isCurrent ? .bold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                        HStack(spacing: 8) {
                                            Text("第 \(ch.index + 1) 章 · \(ch.characterCount) 字")
                                            if let track {
                                                Label(track.profileName, systemImage: "waveform")
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Text("当前")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor, in: Capsule())
                                    }
                                }
                            }
                            .id(ch.index)
                        }
                        .searchable(text: $searchText, prompt: "搜索章节")
                        .onAppear {
                            scrollToCurrent(proxy: scrollProxy, animated: false)
                        }
                        .onChange(of: searchText) { _, newVal in
                            if newVal.isEmpty {
                                scrollToCurrent(proxy: scrollProxy, animated: false)
                            }
                        }
                        .onChange(of: isReversedOrder) { _, _ in
                            scrollToCurrent(proxy: scrollProxy, animated: false)
                        }
                    } else {
                        if book.bookmarks.isEmpty {
                            ContentUnavailableView("暂无书签", systemImage: "bookmark", description: Text("阅读时轻点屏幕中央或右上角按钮呼出菜单即可添加书签。"))
                        } else {
                            List {
                                ForEach(book.bookmarks) { bm in
                                    Button { onSelectBookmark(bm) } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(settings.scriptMode.convert(bm.chapterTitle)).font(.subheadline.weight(.semibold))
                                            Text(settings.scriptMode.convert(bm.excerpt)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                }
                                .onDelete { idxSet in
                                    for i in idxSet {
                                        store.removeBookmark(bookId: book.id, bookmarkId: book.bookmarks[i].id)
                                    }
                                }
                            }
                        }
                    }
                }
                .navigationTitle(settings.scriptMode.convert(book.title))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                    if tab == 0 {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button {
                                scrollToCurrent(proxy: scrollProxy, animated: true)
                            } label: {
                                Label("定位当前", systemImage: "scope")
                            }
                            Button {
                                isReversedOrder.toggle()
                            } label: {
                                Image(systemName: "arrow.up.arrow.down")
                            }
                            .accessibilityLabel(isReversedOrder ? "切换正序" : "切换倒序")
                        }
                    }
                }
            }
        }
    }

    private func scrollToCurrent(proxy: ScrollViewProxy, animated: Bool) {
        let jump = {
            if animated {
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(currentChapterIndex, anchor: .center)
                }
            } else {
                proxy.scrollTo(currentChapterIndex, anchor: .center)
            }
        }
        jump()
        // Re-apply after initial List layout settles so large 1000+ chapter books always land dead-center!
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            jump()
        }
    }
}

// MARK: - Per-Chapter Quick Dubbing Sheet (Supports Windows Relay Async Batch + Offline Male Synthesis!)

struct ChapterQuickDubSheet: View {
    let book: Book
    let chapterIndex: Int
    let chapterMeta: ChapterMeta
    @Binding var customInstruction: String

    @Environment(LibraryStore.self) private var store
    @Environment(DubbingQueueManager.self) private var dubbingManager
    @Environment(BreezeRelayStore.self) private var relayStore
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(\.dismiss) private var dismiss

    @State private var batchStartText: String = ""
    @State private var batchEndText: String = ""
    @State private var skipExisting: Bool = true
    @State private var dispatchMode: Int = 0 // 0 = Windows Relay Batch, 1 = On-Device Offline Male
    @State private var resultTip: String?

    private var startIdx1Based: Int {
        let parsed = Int(batchStartText) ?? (chapterIndex + 1)
        return max(1, min(book.chapters.count, parsed))
    }

    private var endIdx1Based: Int {
        let parsed = Int(batchEndText) ?? startIdx1Based
        return max(startIdx1Based, min(book.chapters.count, parsed))
    }

    var body: some View {
        let requestedIndices = book.chapters.isEmpty ? [] : Array((startIdx1Based - 1)..<endIdx1Based)
        let batchPlan = relayStore.planBatch(
            book: book,
            chapterIndices: requestedIndices,
            store: store,
            skipExisting: skipExisting
        )
        let offlineTargetIndices: [Int] = skipExisting
            ? requestedIndices.filter { idx in
                guard let meta = book.chapters[safe: idx] else { return false }
                return !store.hasValidLocalAudioTrack(bookId: book.id, chapterId: meta.id)
            }
            : requestedIndices

        NavigationStack {
            Form {
                Section("选择生成范围（支持从中间章节往后补全）") {
                    LabeledContent("当前阅读", value: "第 \(chapterIndex + 1) 章 · \(AudioPlayerEngine.toSimplified(chapterMeta.title))")

                    HStack(spacing: 8) {
                        Text("起始第")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("\(chapterIndex + 1)", text: $batchStartText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 68)
                        Text("至 第")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("\(chapterIndex + 1)", text: $batchEndText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 74)
                        Text("章（共 \(book.chapters.count) 章）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            quickCountPill("仅本章", start: chapterIndex + 1, end: chapterIndex + 1)
                            quickGapFillPill("往后补 10 章", targetMissing: 10)
                            quickGapFillPill("往后补 30 章", targetMissing: 30)
                            quickGapFillPill("往后补 50 章", targetMissing: 50)
                            quickCountPill("往后至末尾", start: startIdx1Based, end: book.chapters.count)
                        }
                    }

                    Toggle("自动跳过已生成章节（自动补全缺失音频）", isOn: $skipExisting)
                        .font(.subheadline)

                    if dispatchMode == 0 && !book.chapters.isEmpty {
                        if skipExisting && batchPlan.missingIndices.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(
                                    "第 \(startIdx1Based)–\(endIdx1Based) 章均已生成或在队列中（手机 \(batchPlan.skippedLocalCount) · 电脑 \(batchPlan.skippedRemoteCount)），无需重复合成。",
                                    systemImage: "checkmark.seal.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(.green)

                                if let nextMissing = relayStore.firstMissingChapterNumber(
                                    book: book,
                                    fromStartIndex: endIdx1Based,
                                    store: store
                                ) {
                                    Button {
                                        batchStartText = "\(nextMissing)"
                                        let nextEnd = relayStore.suggestedEndChapterForMissingCount(
                                            book: book,
                                            fromStartIndex: nextMissing - 1,
                                            targetMissingCount: 10,
                                            store: store
                                        )
                                        batchEndText = "\(nextEnd)"
                                    } label: {
                                        Label("跳到后续首个未生成章（第 \(nextMissing) 章起补 10 章）", systemImage: "arrow.right.circle.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        } else if skipExisting && batchPlan.skippedTotalCount > 0 {
                            Label(
                                "区间共 \(batchPlan.requestedIndices.count) 章：自动跳过已有 \(batchPlan.skippedTotalCount) 章（手机 \(batchPlan.skippedLocalCount) · 电脑 \(batchPlan.skippedRemoteCount)）→ 实际补全 \(batchPlan.missingIndices.count) 章（首缺：第 \(batchPlan.firstMissingChapterNumber ?? startIdx1Based) 章）",
                                systemImage: "sparkles"
                            )
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        }
                    }

                    if let existing = store.audioTrack(bookId: book.id, chapterId: chapterMeta.id) {
                        HStack {
                            Label("本章已有离线音轨：\(existing.profileName)", systemImage: "checkmark.seal.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            Spacer()
                            Button("播放") {
                                audioEngine.playChapter(book: book, chapterIndex: chapterIndex)
                                dismiss()
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                Section("配音方式") {
                    Picker("合成引擎", selection: $dispatchMode) {
                        Text("Windows Breeze 公网中转").tag(0)
                        Text("本机开源离线男声").tag(1)
                    }
                    .pickerStyle(.segmented)

                    if dispatchMode == 0 {
                        HStack(spacing: 10) {
                            Picker("锁定固定音色", selection: Binding(
                                get: { relayStore.config.selectedVoiceAnchorId },
                                set: { newId in
                                    relayStore.config.selectedVoiceAnchorId = newId
                                    if let anc = relayStore.voiceAnchors.first(where: { $0.id == newId }) {
                                        relayStore.config.defaultProfileName = "Breeze · \(anc.name)"
                                    }
                                }
                            )) {
                                ForEach(relayStore.voiceAnchors) { anchor in
                                    Text(anchor.name).tag(anchor.id)
                                }
                            }

                            if let activeAnchor = relayStore.selectedAnchor {
                                Button {
                                    Task {
                                        await relayStore.auditionAnchor(activeAnchor, audioEngine: audioEngine)
                                        if let err = relayStore.lastErrorMessage {
                                            resultTip = err
                                        }
                                    }
                                } label: {
                                    if relayStore.auditioningAnchorId == activeAnchor.id {
                                        ProgressView().scaleEffect(0.75)
                                    } else {
                                        Label("试听", systemImage: "speaker.wave.2.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(relayStore.auditioningAnchorId != nil)
                            }
                        }

                        LabeledContent("智能通道", value: relayStore.activeRoute?.kind.rawValue ?? "自动匹配（\(relayStore.networkKind.rawValue)）")
                            .font(.caption)
                        TextField("可选：辅助情绪指令（留空保持固定声纹自然朗读）", text: $customInstruction, axis: .vertical)
                            .lineLimit(2...4)
                    } else if let voice = store.selectedOfflineMaleVoice {
                        LabeledContent("当前男声", value: "\(voice.displayName) (\(voice.styleTag))")
                    }
                }

                if let resultTip {
                    Section {
                        Text(resultTip).font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section {
                    if dispatchMode == 0 {
                        Button {
                            Task {
                                await relayStore.submitChapters(
                                    book: book,
                                    chapterIndices: requestedIndices,
                                    instructionOverride: customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customInstruction,
                                    skipExisting: skipExisting,
                                    store: store
                                )
                                resultTip = relayStore.lastStatusMessage ?? relayStore.lastErrorMessage
                            }
                        } label: {
                            if skipExisting && batchPlan.missingIndices.isEmpty {
                                Label("所选区间均已生成，无需重复派发", systemImage: "checkmark.circle.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                            } else if skipExisting && batchPlan.skippedTotalCount > 0 {
                                Label("跳过已有 \(batchPlan.skippedTotalCount) 章 · 自动补全 \(batchPlan.missingIndices.count) 章", systemImage: "server.rack")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Label("派发 \(batchPlan.missingIndices.count) 章至 Windows 后台批量合成", systemImage: "server.rack")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .disabled(relayStore.isSubmitting || (skipExisting && batchPlan.missingIndices.isEmpty))
                    } else {
                        Button {
                            guard let voice = store.selectedOfflineMaleVoice, !offlineTargetIndices.isEmpty else { return }
                            dubbingManager.enqueueOfflineMale(book: book, chapterIndices: offlineTargetIndices, voice: voice, store: store)
                            dismiss()
                        } label: {
                            Label(
                                offlineTargetIndices.isEmpty
                                    ? "所选区间本地均已有音频"
                                    : "用本机开源男声离线合成 \(offlineTargetIndices.count) 章",
                                systemImage: "person.wave.2.fill"
                            )
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                        }
                        .disabled(store.selectedOfflineMaleVoice == nil || offlineTargetIndices.isEmpty)
                    }
                }
            }
            .onAppear {
                if batchStartText.isEmpty {
                    batchStartText = "\(chapterIndex + 1)"
                }
                if batchEndText.isEmpty {
                    if store.hasValidLocalAudioTrack(bookId: book.id, chapterId: chapterMeta.id) {
                        let nextEnd = relayStore.suggestedEndChapterForMissingCount(
                            book: book,
                            fromStartIndex: chapterIndex,
                            targetMissingCount: 10,
                            store: store
                        )
                        batchEndText = "\(nextEnd)"
                    } else {
                        batchEndText = "\(chapterIndex + 1)"
                    }
                }
                Task {
                    await relayStore.refreshAnchors()
                    await relayStore.refreshJobs()
                }
            }
            .navigationTitle("章节批量配音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func quickCountPill(_ title: String, start: Int, end: Int) -> some View {
        Button(title) {
            batchStartText = "\(max(1, start))"
            batchEndText = "\(max(max(1, start), end))"
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func quickGapFillPill(_ title: String, targetMissing: Int) -> some View {
        Button(title) {
            let start1 = startIdx1Based
            let end1 = relayStore.suggestedEndChapterForMissingCount(
                book: book,
                fromStartIndex: start1 - 1,
                targetMissingCount: targetMissing,
                store: store
            )
            batchStartText = "\(start1)"
            batchEndText = "\(max(start1, end1))"
            skipExisting = true
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.16), in: Capsule())
        .foregroundStyle(Color.accentColor)
        .buttonStyle(.plain)
    }
}
