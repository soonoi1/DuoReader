import SwiftUI
import Observation

enum DuoHingeAxis: Equatable {
    case none
    case vertical   // Book-style left/right fold
    case horizontal // Tabletop / laptop top-bottom fold
}

enum DuoHingePosture: String, Equatable {
    case closed = "外屏闭合"
    case partiallyOpen = "半折叠态"
    case fullyOpen = "全展大屏"
    case unavailable = "标准屏幕"
}

enum DuoReaderLayoutMode: Equatable {
    case singlePage
    case dualPageSpread(leftWidth: CGFloat, gutterWidth: CGFloat, rightWidth: CGFloat, isBookFolded: Bool)
    case tabletopAudioDeck(topHeight: CGFloat, hingeHeight: CGFloat, bottomHeight: CGFloat)
    case verticalScroll
}

struct DuoGeometrySnapshot: Equatable {
    var size: CGSize = .zero
    var horizontalSizeClass: UserInterfaceSizeClass? = nil
    var hingePosture: DuoHingePosture = .unavailable
    var hingeAngleDegrees: Double = 180.0
    var divisionFrame: CGRect? = nil
    var isDivisionActive: Bool = false
    var occlusionFrames: [CGRect] = []

    /// True when running on iPhone Duo's unfolded 7.6" inner display (or iPad-sized canvas)
    var isInnerExpanded: Bool {
        if horizontalSizeClass == .regular { return true }
        return min(size.width, size.height) >= 540 || size.width >= 560
    }

    var hingeAxis: DuoHingeAxis {
        guard let div = divisionFrame, div.width > 0 || div.height > 0 else {
            // Even when fully flat on iPhone Duo, infer natural center axis when expanded
            if isInnerExpanded {
                return size.width >= size.height ? .vertical : .vertical
            }
            return .none
        }
        // A vertical hinge spans top-to-bottom (height > width); horizontal hinge spans left-to-right (width > height)
        if div.height > div.width {
            return .vertical
        } else if div.width > div.height {
            return .horizontal
        }
        return size.width >= size.height ? .vertical : .horizontal
    }

    var statusBadgeText: String {
        switch hingePosture {
        case .partiallyOpen:
            if hingeAxis == .horizontal {
                return String(format: "桌面听书态 %.0f°", hingeAngleDegrees)
            } else {
                return String(format: "折卷书本态 %.0f°", hingeAngleDegrees)
            }
        case .fullyOpen:
            return "内屏展开 · 双页"
        case .closed:
            return "外屏单手"
        case .unavailable:
            return isInnerExpanded ? "大屏双页" : "单页阅读"
        }
    }

    func resolveLayoutMode(
        preference: DuoLayoutPreference,
        enableTabletopDeck: Bool,
        manualTabletopPreview: Bool = false
    ) -> DuoReaderLayoutMode {
        if preference == .verticalScroll {
            return .verticalScroll
        }

        // 1. Tabletop / Flex Mode: Horizontal hinge partially folded (or user toggled tabletop deck preview)
        let isHorizontalHalfFold = (hingePosture == .partiallyOpen && hingeAxis == .horizontal && hingeAngleDegrees > 55 && hingeAngleDegrees < 165)
        if enableTabletopDeck && (isHorizontalHalfFold || (manualTabletopPreview && isInnerExpanded)) {
            let hingeH: CGFloat
            let topH: CGFloat
            if let div = divisionFrame, div.width > div.height, div.minY > 120, div.maxY < size.height - 120 {
                hingeH = max(18, div.height + 16)
                topH = max(180, div.minY - 8)
            } else {
                hingeH = 22
                topH = max(200, (size.height - hingeH) * 0.56)
            }
            let bottomH = max(180, size.height - topH - hingeH)
            return .tabletopAudioDeck(topHeight: topH, hingeHeight: hingeH, bottomHeight: bottomH)
        }

        // 2. Single-page preference or compact outer 5.4" screen
        if preference == .singlePage || !isInnerExpanded {
            return .singlePage
        }

        // 3. Dual-page book spread on iPhone Duo's 7.6" unfolded inner display!
        // Compute exact left/right column widths respecting `ReservedRegion.Kind.division` so zero text touches the crease!
        let minGutter: CGFloat = (hingePosture == .partiallyOpen) ? 44 : 34
        let gutterWidth: CGFloat
        let leftWidth: CGFloat
        let rightWidth: CGFloat

        if let div = divisionFrame, div.height >= div.width, div.midX > size.width * 0.25, div.midX < size.width * 0.75 {
            gutterWidth = max(minGutter, div.width + 24)
            let center = div.midX
            leftWidth = max(160, center - gutterWidth / 2)
            rightWidth = max(160, size.width - (center + gutterWidth / 2))
        } else {
            gutterWidth = minGutter
            let half = max(160, (size.width - gutterWidth) / 2)
            leftWidth = half
            rightWidth = half
        }

        return .dualPageSpread(
            leftWidth: leftWidth,
            gutterWidth: gutterWidth,
            rightWidth: rightWidth,
            isBookFolded: hingePosture == .partiallyOpen
        )
    }
}

// MARK: - iOS 27.1+ Native Hinge & ReservedRegion SwiftUI Helpers

struct DuoHingeObserverModifier: ViewModifier {
    let onUpdate: (DuoHingePosture, Double) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.onHingeChange(isEnabled: true) { _, newContext in
                guard let hinge = newContext.hinge else {
                    onUpdate(.unavailable, 180.0)
                    return
                }
                let posture: DuoHingePosture
                switch hinge.status {
                case .closed:
                    posture = .closed
                case .partiallyOpen:
                    posture = .partiallyOpen
                case .fullyOpen:
                    posture = .fullyOpen
                default:
                    posture = .fullyOpen
                }
                onUpdate(posture, hinge.angle.degrees)
            }
        } else {
            content
        }
    }
}

extension View {
    func observeDuoHinge(_ onUpdate: @escaping (DuoHingePosture, Double) -> Void) -> some View {
        modifier(DuoHingeObserverModifier(onUpdate: onUpdate))
    }
}

extension GeometryProxy {
    func duoDivisionRegion() -> (frame: CGRect?, isActive: Bool) {
        if #available(iOS 27.1, *) {
            let regions = self.reservedRegions(kind: .division, options: [.includeInactive])
            if let first = regions.first {
                return (first.frame, first.isActive)
            }
        }
        return (nil, false)
    }

    func duoOcclusionFrames() -> [CGRect] {
        if #available(iOS 27.1, *) {
            return self.reservedRegions(kind: .occlusion).map { $0.frame }
        }
        return []
    }
}
