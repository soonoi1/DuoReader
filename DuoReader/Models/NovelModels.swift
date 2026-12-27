import Foundation
import SwiftUI

struct Book: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var author: String
    var category: String
    var summary: String
    var coverColorHex: String
    var coverAccentHex: String
    var sourceURL: String?
    var sourceName: String?
    var addedAt: Date
    var lastReadAt: Date?
    var isPinned: Bool
    var chapters: [ChapterMeta]
    var currentChapterIndex: Int
    var currentCharOffset: Int
    var bookmarks: [BookmarkItem]

    var progressFraction: Double {
        guard !chapters.isEmpty else { return 0 }
        let base = Double(currentChapterIndex) / Double(chapters.count)
        let chapterWeight = 1.0 / Double(chapters.count)
        let currentLen = max(1, chapters[safe: currentChapterIndex]?.characterCount ?? 1)
        let inChapter = min(1.0, Double(currentCharOffset) / Double(currentLen))
        return min(1.0, max(0.0, base + chapterWeight * inChapter))
    }

    var currentChapterTitle: String {
        chapters[safe: currentChapterIndex]?.title ?? "未开始阅读"
    }

    var totalCharacters: Int {
        chapters.reduce(0) { $0 + $1.characterCount }
    }
}

struct ChapterMeta: Identifiable, Codable, Hashable {
    var id: String
    var index: Int
    var title: String
    var sourceURL: String?
    var characterCount: Int
    var isDownloaded: Bool
}

struct ChapterContent: Codable, Hashable {
    var id: String
    var title: String
    var paragraphs: [String]
    var sourceURL: String?

    var fullText: String {
        paragraphs.joined(separator: "\n\n")
    }
}

struct BookmarkItem: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var chapterIndex: Int
    var chapterTitle: String
    var charOffset: Int
    var excerpt: String
    var note: String?
    var createdAt: Date = Date()
}

struct BookSourceRule: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var hostPattern: String
    var chapterLinkRegex: String
    var contentContainerRegex: String
    var noiseLineKeywords: [String]
    var encodingName: String // "auto", "utf-8", "gb18030"
    var userAgent: String

    static let defaultGeneric = BookSourceRule(
        id: "builtin-generic",
        name: "通用智能识别（自动适配大多数小说站）",
        hostPattern: "*",
        chapterLinkRegex: "",
        contentContainerRegex: "",
        noiseLineKeywords: [
            "请收藏本站", "手机版阅读网址", "笔趣阁", "最新章节", "加入书签",
            "投推荐票", "上一章", "下一章", "返回目录", "章节目录", "本章未完",
            "点击下一页继续阅读", "天才一秒记住", "无弹窗"
        ],
        encodingName: "auto",
        userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1"
    )
}

struct StarterBookPayload: Codable {
    struct StarterChapter: Codable {
        let title: String
        let content: String
    }
    let id: String
    let title: String
    let author: String
    let category: String
    let summary: String
    let coverColorHex: String
    let coverAccentHex: String
    let sourceURL: String?
    let chapters: [StarterChapter]
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b, a: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b, a) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF, 255)
        case 8:
            (r, g, b, a) = ((int >> 24) & 0xFF, (int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b, a) = (120, 62, 29, 255)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}
