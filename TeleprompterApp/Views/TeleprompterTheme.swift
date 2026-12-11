import SwiftUI

// MARK: - 暖光摄影棚视觉系统（Run 56 全新设计语言）
//
// 配色原则：
// - 主背景：深暖曜石炭（#121217）+ 顶部珊瑚暖光晕
// - 卡片层：磨砂石板灰（#1D1D24）+ 极细暖白描边
// - 强调色：珊瑚朱红（#F55940）——替代旧版薄荷绿，且绝不使用黄色
// - 提词文本：永远纯白（#FFFFFF），高亮仅改变文字底块（已读淡珊瑚、当前字深珊瑚）

enum StudioTheme {
    static let canvas = Color(red: 0.07, green: 0.07, blue: 0.09)
    static let card = Color(red: 0.12, green: 0.12, blue: 0.15)
    static let cardElevated = Color(red: 0.17, green: 0.17, blue: 0.21)

    /// 全 App 新强调色：珊瑚朱红（非旧薄荷绿，非黄色）
    static let coral = Color(red: 0.96, green: 0.35, blue: 0.25)
    static let coralDeep = Color(red: 0.82, green: 0.22, blue: 0.18)
    static let crimson = Color(red: 0.92, green: 0.18, blue: 0.26)

    static let ivory = Color(red: 0.97, green: 0.95, blue: 0.92)
    static let sand = Color(red: 0.66, green: 0.64, blue: 0.62)
    static let hairline = Color.white.opacity(0.11)

    static let coralGradient = LinearGradient(
        colors: [coral, coralDeep],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let recordGradient = LinearGradient(
        colors: [crimson, Color(red: 0.72, green: 0.12, blue: 0.20)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

/// 统一的摄影棚磨砂/暗色卡片容器修饰器
struct StudioPanelModifier: ViewModifier {
    var cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(StudioTheme.card.opacity(0.92))
                    .background(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.ultraThinMaterial)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(StudioTheme.hairline, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.45), radius: 20, x: 0, y: 10)
    }
}

extension View {
    func studioPanel(cornerRadius: CGFloat = 20) -> some View {
        modifier(StudioPanelModifier(cornerRadius: cornerRadius))
    }
}
