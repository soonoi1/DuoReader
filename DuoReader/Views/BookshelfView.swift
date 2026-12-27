import SwiftUI
import UniformTypeIdentifiers

struct BookshelfView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(BookDownloadManager.self) private var downloadManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let onOpenBook: (Book) -> Void
    let onOpenAudiobookPlayer: (Book) -> Void
    let onSwitchToImport: () -> Void

    @State private var searchText = ""
    @State private var selectedCategory = "全部"
    @State private var inspectingBook: Book?
    @State private var showFileImporter = false
    @State private var importAlertMessage: String?

    // Multi-select Book Management & Deletion
    @State private var isManaging = false
    @State private var selectedBookIds: Set<String> = []
    @State private var showConfirmBatchDelete = false

    private var filteredBooks: [Book] {
        store.sortedBooks.filter { book in
            let matchesCategory = (selectedCategory == "全部") || (book.category == selectedCategory)
            let matchesSearch = searchText.isEmpty
                || book.title.localizedCaseInsensitiveContains(searchText)
                || book.author.localizedCaseInsensitiveContains(searchText)
            return matchesCategory && matchesSearch
        }
    }

    private var heroBook: Book? {
        store.sortedBooks.first
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let isExpanded = horizontalSizeClass == .regular || proxy.size.width >= 560
                let columns = Array(
                    repeating: GridItem(.flexible(), spacing: isExpanded ? 20 : 14),
                    count: isExpanded ? 4 : 2
                )

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // Active Background Download OR Resumable Interrupted Crawl Banner
                        if let activeJob = downloadManager.jobs.first(where: { $0.status.isDownloading }),
                           case .downloading(let done, let total, let label) = activeJob.status {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text("后台并发解析《\(AudioPlayerEngine.toSimplified(activeJob.title))》：\(done)/\(total) 章")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Button("查看") { onSwitchToImport() }
                                        .font(.caption.weight(.semibold))
                                }
                                ProgressView(value: Double(done), total: Double(max(1, total)))
                                    .tint(Color.accentColor)
                                Text(label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .padding(.horizontal, isExpanded ? 24 : 16)
                        } else if let resumableJob = downloadManager.jobs.first(where: { $0.status.isResumable }) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: "pause.circle.fill")
                                        .foregroundStyle(.orange)
                                    Text("未完成抓取《\(AudioPlayerEngine.toSimplified(resumableJob.title))》：已保存 \(resumableJob.doneChapters)/\(max(1, resumableJob.totalChapters)) 章")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Button("继续抓取") {
                                        downloadManager.resumeJob(id: resumableJob.id, store: store)
                                    }
                                    .font(.caption.weight(.bold))
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                    Button("记录") { onSwitchToImport() }
                                        .font(.caption.weight(.semibold))
                                }
                                ProgressView(value: Double(resumableJob.doneChapters), total: Double(max(1, resumableJob.totalChapters)))
                                    .tint(.orange)
                            }
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .padding(.horizontal, isExpanded ? 24 : 16)
                        }

                        // Multi-select Batch Management Action Bar
                        if isManaging {
                            HStack(spacing: 12) {
                                Button(selectedBookIds.count == filteredBooks.count ? "取消全选" : "全选 (\(filteredBooks.count))") {
                                    if selectedBookIds.count == filteredBooks.count {
                                        selectedBookIds.removeAll()
                                    } else {
                                        selectedBookIds = Set(filteredBooks.map { $0.id })
                                    }
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)

                                Spacer()

                                Button(role: .destructive) {
                                    showConfirmBatchDelete = true
                                } label: {
                                    Label("删除已选 (\(selectedBookIds.count))", systemImage: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .disabled(selectedBookIds.isEmpty)
                            }
                            .padding(.horizontal, isExpanded ? 24 : 16)
                        }

                        // Hero Continue-Reading Card
                        if !isManaging, let hero = heroBook, searchText.isEmpty, selectedCategory == "全部" {
                            heroCard(book: hero, isExpanded: isExpanded)
                        }

                        // Category Filter Pills
                        if !store.allCategories.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    categoryPill("全部")
                                    ForEach(store.allCategories, id: \.self) { cat in
                                        categoryPill(cat)
                                    }
                                }
                                .padding(.horizontal, isExpanded ? 24 : 16)
                            }
                        }

                        // Shelf Grid
                        if filteredBooks.isEmpty {
                            ContentUnavailableView {
                                Label("书架空空如也", systemImage: "books.vertical")
                            } description: {
                                Text("点击右上角导入本地 TXT / EPUB，或前往「抓书导入」粘贴小说网址一键全本抓取。")
                            } actions: {
                                Button("去联网抓书 / 导入") { onSwitchToImport() }
                                    .buttonStyle(.borderedProminent)
                            }
                            .padding(.top, 40)
                        } else {
                            LazyVGrid(columns: columns, spacing: isExpanded ? 24 : 18) {
                                ForEach(filteredBooks) { book in
                                    bookGridCard(book: book)
                                }
                            }
                            .padding(.horizontal, isExpanded ? 24 : 16)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, audioEngine.isActiveSession ? 96 : 28)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("折卷书架")
            .searchable(text: $searchText, prompt: "搜索书名或作者")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.books.isEmpty {
                        Button(isManaging ? "完成" : "管理") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isManaging.toggle()
                                if !isManaging { selectedBookIds.removeAll() }
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("导入本地 TXT / EPUB", systemImage: "doc.badge.plus")
                        }
                        Button {
                            onSwitchToImport()
                        } label: {
                            Label("从网页抓取全部章节", systemImage: "globe")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [
                    .plainText,
                    UTType(filenameExtension: "epub") ?? .data
                ],
                allowsMultipleSelection: true
            ) { result in
                handleImportedFiles(result)
            }
            .sheet(item: $inspectingBook) { book in
                BookDetailSheet(bookId: book.id, onOpenReader: {
                    inspectingBook = nil
                    onOpenBook(book)
                })
            }
            .confirmationDialog(
                "确认删除选中的 \(selectedBookIds.count) 本书？",
                isPresented: $showConfirmBatchDelete,
                titleVisibility: .visible
            ) {
                Button("删除书籍与对应配音缓存", role: .destructive) {
                    store.deleteBooks(ids: selectedBookIds)
                    selectedBookIds.removeAll()
                    isManaging = false
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后不可恢复，但不会影响书架上的其他书籍和开源离线男声语音包。")
            }
            .alert("导入提示", isPresented: Binding(
                get: { importAlertMessage != nil },
                set: { if !$0 { importAlertMessage = nil } }
            )) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(importAlertMessage ?? "")
            }
        }
    }

    @ViewBuilder
    private func heroCard(book: Book, isExpanded: Bool) -> some View {
        let aiCount = store.tracksForBook(book.id).count
        HStack(spacing: isExpanded ? 22 : 14) {
            bookCoverView(book: book, width: isExpanded ? 92 : 76, height: isExpanded ? 126 : 104)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(book.lastReadAt == nil ? "推荐开卷" : "继续阅读")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())

                    if aiCount > 0 {
                        Label("\(aiCount)章 AI 配音", systemImage: "waveform")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Text(book.title)
                    .font(isExpanded ? .title2.weight(.bold) : .headline.weight(.bold))
                    .lineLimit(1)

                Text("\(book.author) · \(book.currentChapterTitle)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                ProgressView(value: book.progressFraction)
                    .tint(Color.accentColor)
                    .padding(.top, 2)

                HStack(spacing: 10) {
                    Button {
                        onOpenBook(book)
                    } label: {
                        Label("展开阅读", systemImage: "book.pages")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        audioEngine.playChapter(book: book, chapterIndex: book.currentChapterIndex)
                        onOpenAudiobookPlayer(book)
                    } label: {
                        Label("听书播放器", systemImage: "headphones")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            }

            Spacer(minLength: 0)
        }
        .padding(isExpanded ? 20 : 14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 10, y: 4)
        .padding(.horizontal, isExpanded ? 24 : 16)
    }

    @ViewBuilder
    private func bookGridCard(book: Book) -> some View {
        let aiCount = store.tracksForBook(book.id).count
        let isSelected = selectedBookIds.contains(book.id)

        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                bookCoverView(book: book, width: nil, height: 186)
                    .overlay {
                        if isManaging {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isSelected ? 3 : 1)
                        }
                    }

                VStack(alignment: .trailing, spacing: 4) {
                    if isManaging {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Color.accentColor : .white)
                            .background(Circle().fill(isSelected ? .white : .black.opacity(0.35)))
                    } else {
                        if book.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        if aiCount > 0 {
                            Label("\(aiCount)", systemImage: "waveform")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.9), in: Capsule())
                        }
                    }
                }
                .padding(8)
            }
            .onTapGesture {
                if isManaging {
                    if isSelected { selectedBookIds.remove(book.id) }
                    else { selectedBookIds.insert(book.id) }
                } else {
                    onOpenBook(book)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack {
                    Text(book.author)
                        .lineLimit(1)
                    Spacer()
                    Text("\(book.chapters.count)章")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                ProgressView(value: book.progressFraction)
                    .tint(Color.accentColor)
                    .scaleEffect(y: 0.7)
            }
        }
        .contextMenu {
            Button {
                onOpenBook(book)
            } label: {
                Label("立即阅读", systemImage: "book.pages")
            }
            Button {
                audioEngine.playChapter(book: book, chapterIndex: book.currentChapterIndex)
                onOpenAudiobookPlayer(book)
            } label: {
                Label("离线男声 / 听书播放器", systemImage: "headphones")
            }
            Button {
                inspectingBook = book
            } label: {
                Label("整理书籍、章节与配音", systemImage: "slider.horizontal.3")
            }
            Button {
                store.togglePin(bookId: book.id)
            } label: {
                Label(book.isPinned ? "取消置顶" : "置顶书架", systemImage: book.isPinned ? "pin.slash" : "pin")
            }
            Divider()
            Button(role: .destructive) {
                store.deleteBook(id: book.id)
            } label: {
                Label("删除本书", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func bookCoverView(book: Book, width: CGFloat?, height: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(hex: book.coverColorHex),
                            Color(hex: book.coverColorHex).opacity(0.78),
                            Color(hex: book.coverAccentHex).opacity(0.65)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Rectangle()
                .fill(Color.black.opacity(0.22))
                .frame(width: 8)
                .padding(.leading, 8)
                .blur(radius: 2)

            VStack(alignment: .leading, spacing: 6) {
                Text(book.category)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.16), in: Capsule())

                Spacer()

                Text(book.title)
                    .font(.system(size: width != nil ? 13 : 16, weight: .bold, design: .serif))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.72)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)

                Text(book.author)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: width == nil ? .infinity : width)
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color(hex: book.coverColorHex).opacity(0.28), radius: 8, y: 4)
    }

    @ViewBuilder
    private func categoryPill(_ title: String) -> some View {
        let selected = (selectedCategory == title)
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedCategory = title
            }
        } label: {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(selected ? Color.accentColor : Color(.secondarySystemGroupedBackground), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            var importedTitles: [String] = []
            var errors: [String] = []
            for url in urls {
                do {
                    let parsed = try BookImporterService.shared.importLocalFile(url: url)
                    store.addBook(parsed.book, chapterContents: parsed.chapters)
                    importedTitles.append("《\(parsed.book.title)》（\(parsed.chapters.count)章）")
                } catch {
                    errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            if !importedTitles.isEmpty {
                importAlertMessage = "已成功整理入库：\n" + importedTitles.joined(separator: "\n")
            } else if !errors.isEmpty {
                importAlertMessage = errors.joined(separator: "\n")
            }
        case .failure(let err):
            importAlertMessage = err.localizedDescription
        }
    }
}
