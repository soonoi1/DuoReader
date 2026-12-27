import Foundation
import SwiftUI
import Observation

enum ReaderTheme: String, CaseIterable, Codable, Identifiable {
    case xuanPaper = "宣纸"
    case warmParchment = "古卷"
    case sageGreen = "青瓷"
    case duskInk = "墨夜"
    case pureOLED = "玄黑"

    var id: String { rawValue }

    var backgroundColor: Color {
        switch self {
        case .xuanPaper: return Color(hex: "#FBF8F1")
        case .warmParchment: return Color(hex: "#F2E6D0")
        case .sageGreen: return Color(hex: "#E5EFE4")
        case .duskInk: return Color(hex: "#1B1B1E")
        case .pureOLED: return Color(hex: "#08080A")
        }
    }

    var secondarySurface: Color {
        switch self {
        case .xuanPaper: return Color(hex: "#F3EDE0")
        case .warmParchment: return Color(hex: "#E7D7BA")
        case .sageGreen: return Color(hex: "#D7E6D5")
        case .duskInk: return Color(hex: "#26262B")
        case .pureOLED: return Color(hex: "#141418")
        }
    }

    var textColor: Color {
        switch self {
        case .xuanPaper: return Color(hex: "#231F1B")
        case .warmParchment: return Color(hex: "#32261A")
        case .sageGreen: return Color(hex: "#1E2D22")
        case .duskInk: return Color(hex: "#D9D6CE")
        case .pureOLED: return Color(hex: "#BDBAB2")
        }
    }

    var secondaryTextColor: Color {
        switch self {
        case .xuanPaper: return Color(hex: "#7A7065")
        case .warmParchment: return Color(hex: "#7E6C57")
        case .sageGreen: return Color(hex: "#59705E")
        case .duskInk: return Color(hex: "#8E8B84")
        case .pureOLED: return Color(hex: "#78756E")
        }
    }

    var accentColor: Color {
        switch self {
        case .xuanPaper, .warmParchment: return Color(hex: "#B83B2A")
        case .sageGreen: return Color(hex: "#2E6F4E")
        case .duskInk, .pureOLED: return Color(hex: "#E07A5F")
        }
    }

    var highlightFill: Color {
        switch self {
        case .xuanPaper: return Color(hex: "#C84B31").opacity(0.12)
        case .warmParchment: return Color(hex: "#A84323").opacity(0.14)
        case .sageGreen: return Color(hex: "#2E6F4E").opacity(0.14)
        case .duskInk: return Color(hex: "#E07A5F").opacity(0.20)
        case .pureOLED: return Color(hex: "#E07A5F").opacity(0.22)
        }
    }

    var isDark: Bool {
        self == .duskInk || self == .pureOLED
    }
}

enum ReaderFontFamily: String, CaseIterable, Codable, Identifiable {
    case songti = "宋体"
    case pingfang = "黑体"
    case kaiti = "楷体"
    case systemSerif = "衬线"

    var id: String { rawValue }

    func uiFont(size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        switch self {
        case .songti:
            if let f = UIFont(name: weight == .bold ? "STSongti-SC-Bold" : "STSongti-SC-Regular", size: size) {
                return f
            }
            if let f = UIFont(name: "Songti SC", size: size) { return f }
            return UIFont.systemFont(ofSize: size, weight: weight)
        case .pingfang:
            if let f = UIFont(name: weight == .bold ? "PingFangSC-Semibold" : "PingFangSC-Regular", size: size) {
                return f
            }
            return UIFont.systemFont(ofSize: size, weight: weight)
        case .kaiti:
            if let f = UIFont(name: weight == .bold ? "STKaitiSC-Bold" : "STKaitiSC-Regular", size: size) {
                return f
            }
            if let f = UIFont(name: "Kaiti SC", size: size) { return f }
            return UIFont.systemFont(ofSize: size, weight: weight)
        case .systemSerif:
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            if let desc = base.fontDescriptor.withDesign(.serif) {
                return UIFont(descriptor: desc, size: size)
            }
            return base
        }
    }

    func swiftUIFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        switch self {
        case .songti:
            return .custom(weight == .bold || weight == .semibold ? "STSongti-SC-Bold" : "STSongti-SC-Regular", size: size)
        case .pingfang:
            return .custom(weight == .bold || weight == .semibold ? "PingFangSC-Semibold" : "PingFangSC-Regular", size: size)
        case .kaiti:
            return .custom(weight == .bold || weight == .semibold ? "STKaitiSC-Bold" : "STKaitiSC-Regular", size: size)
        case .systemSerif:
            return .system(size: size, weight: weight, design: .serif)
        }
    }
}

enum DuoLayoutPreference: String, CaseIterable, Codable, Identifiable {
    case auto = "智能双屏"
    case forceSpread = "强制双页"
    case singlePage = "专注单页"
    case verticalScroll = "上下滚屏"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .auto: return "外屏单页，展开自动左右双页，横折自动桌面听书台"
        case .forceSpread: return "宽屏下始终以纸质书双页展开排版"
        case .singlePage: return "内外屏均使用单页大视野翻页"
        case .verticalScroll: return "连续滚动阅读，自动避让中缝折痕"
        }
    }
}

enum PageTurnMode: String, CaseIterable, Codable, Identifiable {
    case curl = "仿真"
    case cover = "覆盖"
    case slide = "平滑"
    case none = "无动画"
    case scroll = "滚屏"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .curl: return "3D 纸质书真实卷页动画（iPhone Duo 内屏支持沿中缝双页仿真翻页）"
        case .cover: return "经典覆盖翻页，手指跟手滑动并带纸页阴影"
        case .slide: return "左右平滑推拉切换页面"
        case .none: return "电纸书风格瞬时切页，零延迟更省电"
        case .scroll: return "上下连续滚动阅读，不分页"
        }
    }

    var iconName: String {
        switch self {
        case .curl: return "book.pages.fill"
        case .cover: return "square.stack.fill"
        case .slide: return "arrow.left.arrow.right"
        case .none: return "bolt.fill"
        case .scroll: return "arrow.up.arrow.down"
        }
    }
}

enum ChineseScriptMode: String, CaseIterable, Codable, Identifiable {
    case original = "原文"
    case simplified = "转简体"
    case traditional = "转繁体"

    var id: String { rawValue }

    func convert(_ text: String) -> String {
        switch self {
        case .original: return text
        case .simplified:
            return text.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? text
        case .traditional:
            return text.applyingTransform(.init("Simplified-Traditional"), reverse: false) ?? text
        }
    }
}

@Observable
final class ReaderSettings {
    var theme: ReaderTheme { didSet { save() } }
    var fontFamily: ReaderFontFamily { didSet { save() } }
    var outerFontSize: Double { didSet { save() } }
    var outerLineSpacing: Double { didSet { save() } }
    var innerFontSize: Double { didSet { save() } }
    var innerLineSpacing: Double { didSet { save() } }
    var paragraphSpacing: Double { didSet { save() } }
    var duoLayoutPreference: DuoLayoutPreference { didSet { save() } }
    var pageTurnMode: PageTurnMode { didSet { save() } }
    var showBookSpineShadow: Bool { didSet { save() } }
    var enableTabletopAudioDeck: Bool { didSet { save() } }
    var scriptMode: ChineseScriptMode { didSet { save() } }
    var keepScreenAwake: Bool { didSet { save() } }
    var firstLineIndent: Bool { didSet { save() } }

    private struct Storage: Codable {
        var theme: ReaderTheme?
        var fontFamily: ReaderFontFamily?
        var outerFontSize: Double?
        var outerLineSpacing: Double?
        var innerFontSize: Double?
        var innerLineSpacing: Double?
        var paragraphSpacing: Double?
        var duoLayoutPreference: DuoLayoutPreference?
        var pageTurnMode: PageTurnMode?
        var showBookSpineShadow: Bool?
        var enableTabletopAudioDeck: Bool?
        var scriptMode: ChineseScriptMode?
        var keepScreenAwake: Bool?
        var firstLineIndent: Bool?
    }

    private let defaultsKey = "DuoReader.ReaderSettings.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(Storage.self, from: data) {
            self.theme = decoded.theme ?? .xuanPaper
            self.fontFamily = decoded.fontFamily ?? .songti
            self.outerFontSize = decoded.outerFontSize ?? 18.0
            self.outerLineSpacing = decoded.outerLineSpacing ?? 8.0
            self.innerFontSize = decoded.innerFontSize ?? 19.5
            self.innerLineSpacing = decoded.innerLineSpacing ?? 10.0
            self.paragraphSpacing = decoded.paragraphSpacing ?? 12.0
            self.duoLayoutPreference = decoded.duoLayoutPreference ?? .auto
            self.pageTurnMode = decoded.pageTurnMode ?? .cover
            self.showBookSpineShadow = decoded.showBookSpineShadow ?? true
            self.enableTabletopAudioDeck = decoded.enableTabletopAudioDeck ?? true
            self.scriptMode = decoded.scriptMode ?? .simplified
            self.keepScreenAwake = decoded.keepScreenAwake ?? true
            self.firstLineIndent = decoded.firstLineIndent ?? true
        } else {
            self.theme = .xuanPaper
            self.fontFamily = .songti
            self.outerFontSize = 18.0
            self.outerLineSpacing = 8.0
            self.innerFontSize = 19.5
            self.innerLineSpacing = 10.0
            self.paragraphSpacing = 12.0
            self.duoLayoutPreference = .auto
            self.pageTurnMode = .cover
            self.showBookSpineShadow = true
            self.enableTabletopAudioDeck = true
            self.scriptMode = .simplified
            self.keepScreenAwake = true
            self.firstLineIndent = true
        }
    }

    func fontSize(isInnerDisplay: Bool) -> CGFloat {
        CGFloat(isInnerDisplay ? innerFontSize : outerFontSize)
    }

    func lineSpacing(isInnerDisplay: Bool) -> CGFloat {
        CGFloat(isInnerDisplay ? innerLineSpacing : outerLineSpacing)
    }

    private func save() {
        let storage = Storage(
            theme: theme,
            fontFamily: fontFamily,
            outerFontSize: outerFontSize,
            outerLineSpacing: outerLineSpacing,
            innerFontSize: innerFontSize,
            innerLineSpacing: innerLineSpacing,
            paragraphSpacing: paragraphSpacing,
            duoLayoutPreference: duoLayoutPreference,
            pageTurnMode: pageTurnMode,
            showBookSpineShadow: showBookSpineShadow,
            enableTabletopAudioDeck: enableTabletopAudioDeck,
            scriptMode: scriptMode,
            keepScreenAwake: keepScreenAwake,
            firstLineIndent: firstLineIndent
        )
        if let encoded = try? JSONEncoder().encode(storage) {
            UserDefaults.standard.set(encoded, forKey: defaultsKey)
        }
    }
}
