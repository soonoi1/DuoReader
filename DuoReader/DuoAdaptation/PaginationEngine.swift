import Foundation
import UIKit
import CoreText

struct PageParagraphSlice: Identifiable, Hashable {
    var id: String { "\(paragraphIndex)_\(charStart)" }
    var paragraphIndex: Int
    var text: String
    var isChapterTitle: Bool
    var isContinuation: Bool
    var charStart: Int
    var charLength: Int
}

struct ReaderPage: Identifiable, Hashable {
    var id: Int { pageIndex }
    var pageIndex: Int
    var charStart: Int
    var charLength: Int
    var slices: [PageParagraphSlice]

    var charEnd: Int { charStart + charLength }

    func contains(charOffset: Int) -> Bool {
        charOffset >= charStart && charOffset < max(charStart + 1, charEnd)
    }

    func contains(paragraphIndex: Int) -> Bool {
        slices.contains(where: { !$0.isChapterTitle && $0.paragraphIndex == paragraphIndex })
    }

    var firstParagraphIndex: Int {
        slices.first(where: { !$0.isChapterTitle })?.paragraphIndex ?? 0
    }

    var excerptText: String {
        slices.first(where: { !$0.isChapterTitle })?.text ?? slices.first?.text ?? ""
    }
}

enum PaginationEngine {

    struct Config: Equatable {
        var pageWidth: CGFloat
        var pageHeight: CGFloat
        var fontSize: CGFloat
        var lineSpacing: CGFloat
        var paragraphSpacing: CGFloat
        var fontFamily: ReaderFontFamily
        var firstLineIndent: Bool
        var scriptMode: ChineseScriptMode
    }

    /// Paginates a chapter using CoreText so pages fit cleanly inside any outer 5.4" or inner 7.6" spread column
    static func paginate(chapter: ChapterContent, config: Config) -> [ReaderPage] {
        let usableWidth = max(120, config.pageWidth)
        let usableHeight = max(160, config.pageHeight)

        let titleText = config.scriptMode.convert(chapter.title)
        let bodyFont = config.fontFamily.uiFont(size: config.fontSize, weight: .regular)
        let titleFont = config.fontFamily.uiFont(size: config.fontSize + 5, weight: .bold)

        let fullAttr = NSMutableAttributedString()

        struct ParagraphSpan {
            let paragraphIndex: Int // -1 for chapter title
            let isTitle: Bool
            let nsRange: NSRange
        }
        var spans: [ParagraphSpan] = []

        // 1. Chapter title block
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineSpacing = max(4, config.lineSpacing * 0.7)
        titleStyle.paragraphSpacing = config.paragraphSpacing + 14
        titleStyle.lineBreakMode = .byWordWrapping

        let titleStr = titleText + "\n"
        let titleStart = fullAttr.length
        fullAttr.append(NSAttributedString(string: titleStr, attributes: [
            .font: titleFont,
            .paragraphStyle: titleStyle
        ]))
        spans.append(ParagraphSpan(
            paragraphIndex: -1,
            isTitle: true,
            nsRange: NSRange(location: titleStart, length: (titleStr as NSString).length)
        ))

        // 2. Body paragraphs
        let bodyStyle = NSMutableParagraphStyle()
        bodyStyle.lineSpacing = config.lineSpacing
        bodyStyle.paragraphSpacing = config.paragraphSpacing
        bodyStyle.alignment = .justified
        bodyStyle.lineBreakMode = .byWordWrapping
        if config.firstLineIndent {
            bodyStyle.firstLineHeadIndent = config.fontSize * 2.0
        }

        for (idx, rawPara) in chapter.paragraphs.enumerated() {
            let converted = config.scriptMode.convert(rawPara)
            let isLast = (idx == chapter.paragraphs.count - 1)
            let piece = isLast ? converted : (converted + "\n")
            let start = fullAttr.length
            fullAttr.append(NSAttributedString(string: piece, attributes: [
                .font: bodyFont,
                .paragraphStyle: bodyStyle
            ]))
            spans.append(ParagraphSpan(
                paragraphIndex: idx,
                isTitle: false,
                nsRange: NSRange(location: start, length: (piece as NSString).length)
            ))
        }

        let totalLength = fullAttr.length
        guard totalLength > 0 else {
            return [ReaderPage(pageIndex: 0, charStart: 0, charLength: 0, slices: [])]
        }

        let framesetter = CTFramesetterCreateWithAttributedString(fullAttr)
        let frameRect = CGRect(x: 0, y: 0, width: usableWidth, height: usableHeight)
        let path = CGPath(rect: frameRect, transform: nil)
        let fullNSString = fullAttr.string as NSString

        var pages: [ReaderPage] = []
        var location = 0
        var pageIndex = 0
        var safetyCounter = 0

        while location < totalLength && safetyCounter < 2000 {
            safetyCounter += 1
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), path, nil)
            let visibleRange = CTFrameGetVisibleStringRange(frame)
            let length = max(1, visibleRange.length)
            let pageRange = NSRange(location: location, length: min(length, totalLength - location))

            // Slice paragraphs intersecting this page range
            var slices: [PageParagraphSlice] = []
            for span in spans {
                let intersection = NSIntersectionRange(pageRange, span.nsRange)
                if intersection.length > 0 {
                    let rawSlice = fullNSString.substring(with: intersection)
                    let trimmed = rawSlice.trimmingCharacters(in: .newlines)
                    if !trimmed.isEmpty {
                        slices.append(PageParagraphSlice(
                            paragraphIndex: span.paragraphIndex,
                            text: trimmed,
                            isChapterTitle: span.isTitle,
                            isContinuation: intersection.location > span.nsRange.location,
                            charStart: intersection.location,
                            charLength: intersection.length
                        ))
                    }
                }
            }

            pages.append(ReaderPage(
                pageIndex: pageIndex,
                charStart: pageRange.location,
                charLength: pageRange.length,
                slices: slices
            ))

            location += pageRange.length
            pageIndex += 1
        }

        return pages.isEmpty ? [ReaderPage(pageIndex: 0, charStart: 0, charLength: 0, slices: [])] : pages
    }

    static func pageIndex(forCharOffset offset: Int, in pages: [ReaderPage]) -> Int {
        guard !pages.isEmpty else { return 0 }
        if let match = pages.first(where: { $0.contains(charOffset: offset) }) {
            return match.pageIndex
        }
        return offset <= 0 ? 0 : pages.count - 1
    }

    static func pageIndex(forParagraphIndex paragraphIndex: Int, in pages: [ReaderPage]) -> Int? {
        pages.first(where: { $0.contains(paragraphIndex: paragraphIndex) })?.pageIndex
    }
}
