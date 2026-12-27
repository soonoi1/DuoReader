import SwiftUI

struct BookDetailSheet: View {
    let bookId: String
    let onOpenReader: () -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(AudioPlayerEngine.self) private var audioEngine
    @Environment(DubbingQueueManager.self) private var dubbingManager
    @Environment(BreezeRelayStore.self) private var relayStore
    @Environment(BookDownloadManager.self) private var downloadManager
    @Environment(\.dismiss) private var dismiss

    @State private var editTitle = ""
    @State private var editAuthor = ""
    @State private var editCategory = ""
    @State private var editSummary = ""
    @State private var relayNotice: String?

    private var book: Book? {
        store.books.first(where: { $0.id == bookId })
    }

    var body: some View {
        NavigationStack {
            if let book {
                let tracks = store.tracksForBook(book.id)
                Form {
                    Section("书籍信息整理") {
                        TextField("书名", text: $editTitle)
                        TextField("作者", text: $editAuthor)
                        TextField("分类标签（如 玄幻/修仙/古典）", text: $editCategory)
                        TextField("简介", text: $editSummary, axis: .vertical)
                            .lineLimit(3...6)

                        Button("保存书籍信息修改") {
                            var updated = book
                            updated.title = editTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? book.title : editTitle
                            updated.author = editAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
                            updated.category = editCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未分类" : editCategory
                            updated.summary = editSummary
                            store.updateBook(updated)
                        }
                    }

                    Section("统计与配音缓存管理") {
                        LabeledContent("总章节数", value: "\(book.chapters.count) 章")
                        LabeledContent("总字数", value: "\(book.totalCharacters) 字")
                        LabeledContent("已缓存配音", value: "\(tracks.count) 章")
                        if let src = book.sourceName {
                            LabeledContent("来源", value: src)
                        }
                        if let srcURL = book.sourceURL, srcURL.hasPrefix("http") {
                            Button {
                                downloadManager.startRepairExistingWebBook(book: book, store: store)
                                relayNotice = "已启动后台深度排版修复（自动纠正目录倒序、文字反序、CSS 缺字及章内「下一页」截断）。"
                            } label: {
                                Label("重新解析修复本书排版与章节目录", systemImage: "wand.and.stars")
                            }
                        }
                        if !tracks.isEmpty {
                            Button(role: .destructive) {
                                store.clearBookAudioTracks(bookId: book.id)
                            } label: {
                                Label("仅清空本书的 \(tracks.count) 章配音缓存（保留文本）", systemImage: "waveform.slash")
                            }
                        }
                    }

                    Section {
                        let fromCurrentIndices = book.chapters.isEmpty
                            ? []
                            : Array(min(book.currentChapterIndex, book.chapters.count - 1)..<book.chapters.count)
                        let fromCurrentPlan = relayStore.planBatch(
                            book: book,
                            chapterIndices: fromCurrentIndices,
                            store: store,
                            skipExisting: true
                        )
                        let fullBookPlan = relayStore.planBatch(
                            book: book,
                            chapterIndices: Array(book.chapters.indices),
                            store: store,
                            skipExisting: true
                        )

                        Button {
                            Task {
                                await relayStore.submitChapters(
                                    book: book,
                                    chapterIndices: fromCurrentIndices,
                                    skipExisting: true,
                                    store: store
                                )
                                relayNotice = relayStore.lastStatusMessage ?? relayStore.lastErrorMessage
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(
                                    fromCurrentPlan.missingIndices.isEmpty
                                        ? "第 \(book.currentChapterIndex + 1) 章往后均已生成"
                                        : "从当前第 \(book.currentChapterIndex + 1) 章往后补全至末尾（\(fromCurrentPlan.missingIndices.count) 章）",
                                    systemImage: "server.rack"
                                )
                                .font(.subheadline.weight(.semibold))
                                if fromCurrentPlan.skippedTotalCount > 0 {
                                    Text("自动跳过已生成/排队中 \(fromCurrentPlan.skippedTotalCount) 章，仅补全缺失音频")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(book.chapters.isEmpty || relayStore.isSubmitting || fromCurrentPlan.missingIndices.isEmpty)

                        Button {
                            Task {
                                let indices = Array(book.chapters.indices)
                                await relayStore.submitChapters(
                                    book: book,
                                    chapterIndices: indices,
                                    skipExisting: true,
                                    store: store
                                )
                                relayNotice = relayStore.lastStatusMessage ?? relayStore.lastErrorMessage
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(
                                    fullBookPlan.missingIndices.isEmpty
                                        ? "全本 \(book.chapters.count) 章均已生成"
                                        : "全本查漏补缺至 Windows Breeze（补全 \(fullBookPlan.missingIndices.count) 章）",
                                    systemImage: "sparkles"
                                )
                                if fullBookPlan.skippedTotalCount > 0 {
                                    Text("自动跳过已有 \(fullBookPlan.skippedTotalCount) 章")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(book.chapters.isEmpty || relayStore.isSubmitting || fullBookPlan.missingIndices.isEmpty)

                        if let voice = store.selectedOfflineMaleVoice {
                            Button {
                                let start = book.currentChapterIndex
                                let end = min(book.chapters.count, start + 5)
                                let missingLocal = Array(start..<end).filter { idx in
                                    guard let meta = book.chapters[safe: idx] else { return false }
                                    return !store.hasValidLocalAudioTrack(bookId: book.id, chapterId: meta.id)
                                }
                                dubbingManager.enqueueOfflineMale(book: book, chapterIndices: missingLocal.isEmpty ? Array(start..<end) : missingLocal, voice: voice, store: store)
                            } label: {
                                Label("用本机开源男声（\(voice.displayName)）离线补全接下来 5 章", systemImage: "person.wave.2.fill")
                            }
                        }

                        if let relayNotice {
                            Text(relayNotice)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("批量有声书生成（自动跳过已生成）")
                    }

                    Section("章节管理（当前进度附近 · 左滑可删章）") {
                        let startIdx = max(0, book.currentChapterIndex - 10)
                        let endIdx = min(book.chapters.count, startIdx + 80)
                        let window = Array(book.chapters[startIdx..<endIdx])
                        ForEach(window) { ch in
                            let track = store.audioTrack(bookId: book.id, chapterId: ch.id)
                            let isCurrent = (ch.index == book.currentChapterIndex)
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(AudioPlayerEngine.toSimplified(ch.title))
                                        .font(.subheadline.weight(isCurrent ? .bold : .regular))
                                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                        .lineLimit(1)
                                    Text(track != nil ? "已配音 · \(track!.profileName)" : "第 \(ch.index + 1) 章 · \(ch.characterCount) 字\(isCurrent ? " · 当前进度" : "")")
                                        .font(.caption2)
                                        .foregroundStyle(track != nil || isCurrent ? Color.accentColor : .secondary)
                                }
                                Spacer()
                                if track != nil {
                                    Button {
                                        audioEngine.playChapter(book: book, chapterIndex: ch.index)
                                    } label: {
                                        Image(systemName: "play.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.deleteChapter(bookId: book.id, chapterId: ch.id)
                                } label: {
                                    Label("删章", systemImage: "trash")
                                }
                                if track != nil {
                                    Button {
                                        store.deleteAudioTrack(bookId: book.id, chapterId: ch.id)
                                    } label: {
                                        Label("删音频", systemImage: "waveform.slash")
                                    }
                                    .tint(.orange)
                                }
                            }
                        }
                        if book.chapters.count > 80 {
                            Text("已自动定位在您当前第 \(book.currentChapterIndex + 1) 章附近，完整目录请在阅读器内打开（支持自动定位）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section {
                        Button("开始阅读", action: onOpenReader)
                            .font(.headline)
                        Button("删除本书与本地所有缓存", role: .destructive) {
                            store.deleteBook(id: book.id)
                            dismiss()
                        }
                    }
                }
                .onAppear {
                    editTitle = book.title
                    editAuthor = book.author
                    editCategory = book.category
                    editSummary = book.summary
                    Task { await relayStore.refreshJobs() }
                }
                .navigationTitle("书籍管理")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
    }
}
