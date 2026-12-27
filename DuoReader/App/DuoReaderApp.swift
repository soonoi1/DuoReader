import SwiftUI

@main
struct DuoReaderApp: App {
    @State private var libraryStore = LibraryStore()
    @State private var readerSettings = ReaderSettings()
    @State private var audioEngine = AudioPlayerEngine()
    @State private var dubbingManager = DubbingQueueManager()
    @State private var downloadManager = BookDownloadManager()
    @State private var relayStore = BreezeRelayStore()

    @State private var openURLMessage: String?

    var body: some Scene {
        WindowGroup {
            RootContentView()
                .environment(libraryStore)
                .environment(readerSettings)
                .environment(audioEngine)
                .environment(dubbingManager)
                .environment(downloadManager)
                .environment(relayStore)
                .onAppear {
                    audioEngine.attachStore(libraryStore)
                    downloadManager.attachStore(libraryStore)
                }
                .onOpenURL { url in
                    do {
                        let parsed = try BookImporterService.shared.importLocalFile(url: url, category: "分享导入")
                        libraryStore.addBook(parsed.book, chapterContents: parsed.chapters)
                        openURLMessage = "已成功导入《\(parsed.book.title)》（共 \(parsed.chapters.count) 章）至折卷书架！"
                    } catch {
                        openURLMessage = "导入文件失败：\(error.localizedDescription)"
                    }
                }
                .alert("文件导入", isPresented: Binding(
                    get: { openURLMessage != nil },
                    set: { if !$0 { openURLMessage = nil } }
                )) {
                    Button("好的", role: .cancel) {}
                } message: {
                    Text(openURLMessage ?? "")
                }
        }
    }
}
