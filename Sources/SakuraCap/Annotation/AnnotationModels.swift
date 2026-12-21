// [INPUT]: 依赖AppKit 颜色类型与 LucideIcon 工具图标。
// [OUTPUT]: 提供标注工具、马赛克样式与标注数据。
// [POS]: 标注模块的数据契约，由画布和各工具栏共用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

enum AnnotationTool: Int, CaseIterable, Identifiable {
    case select = 0, pen = 1, arrow = 2, rectangle = 3, ellipse = 4, text = 5,
         number = 6, mosaic = 7, crop = 8, magnifier = 9

    var id: Int { rawValue }

    var icon: LucideIcon {
        switch self {
        case .select: return .mousePointer2
        case .pen: return .pencil
        case .arrow: return .arrowUpRight
        case .rectangle: return .rectangleHorizontal
        case .ellipse: return .circle
        case .text: return .alignLeft
        case .number: return .listOrdered
        case .mosaic: return .grid3x3
        case .crop: return .crop
        case .magnifier: return .zoomIn
        }
    }

    var label: String {
        switch self {
        case .select: return L("选择标注")
        case .pen: return L("画笔")
        case .arrow: return L("箭头")
        case .rectangle: return L("矩形")
        case .text: return L("文字")
        case .number: return L("序号")
        case .mosaic: return L("马赛克")
        case .crop: return L("裁剪")
        case .magnifier: return L("放大镜")
        case .ellipse: return L("椭圆")
        }
    }

    /// Shared order keeps the shape tools together in every toolbar.
    static let toolbarCases: [AnnotationTool] = [
        .select, .pen, .arrow, .rectangle, .ellipse, .text, .number, .mosaic, .crop, .magnifier
    ]

    /// 直播覆盖层可用（裁剪只用于图片编辑）
    var availableLive: Bool { self != .crop && self != .magnifier }
}

enum ArrowStyle: Int, CaseIterable, Identifiable {
    case arrow = 0, line = 1

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .arrow: return L("箭头")
        case .line: return L("直线")
        }
    }
}

enum MosaicStyle: Int, CaseIterable, Identifiable {
    case pixelate, blur, hexagon

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .pixelate: return L("像素块")
        case .blur: return L("模糊")
        case .hexagon: return L("六边形")
        }
    }
}

/// 一条标注，坐标一律用「图片坐标（像素，左上原点）」，与显示缩放无关。
struct Annotation: Equatable {
    var tool: AnnotationTool
    var points: [CGPoint]
    var text: String = ""
    /// Width of a text box in source-image coordinates. Keeping this width
    /// with the annotation preserves the editor's soft wrapping after commit.
    var textWidth: CGFloat? = nil
    /// Explicit font size in source-image points. Older annotations fall back
    /// to their historical lineWidth-derived size when this is nil.
    var fontSize: CGFloat? = nil
    var color: NSColor
    /// Arrow annotations can be rendered as an arrowhead or a plain straight line.
    var arrowStyle: ArrowStyle = .arrow
    /// Diameter of a numbered step badge in source-image points. Older
    /// annotations fall back to the historical 36-point diameter.
    var numberSize: CGFloat? = nil
    var mosaicStyle: MosaicStyle = .pixelate
    var mosaicStrength: CGFloat = 4
    var lineWidth: CGFloat = 4
    /// Solid rectangle/ellipse mode. Old annotations default to outline.
    var isFilled: Bool = false

    static func == (lhs: Annotation, rhs: Annotation) -> Bool {
        lhs.tool == rhs.tool && lhs.points == rhs.points && lhs.text == rhs.text
            && lhs.textWidth == rhs.textWidth && lhs.fontSize == rhs.fontSize
            && lhs.arrowStyle == rhs.arrowStyle && lhs.numberSize == rhs.numberSize
            && lhs.mosaicStyle == rhs.mosaicStyle
            && lhs.mosaicStrength == rhs.mosaicStrength && lhs.lineWidth == rhs.lineWidth
            && lhs.isFilled == rhs.isFilled
            && lhs.color.isEqual(rhs.color)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
