import SwiftUI

// MARK: - 鏆栧厜鎽勫奖妫氳瑙夌郴缁燂紙Run 56 鍏ㄦ柊璁捐璇█锛?//
// 閰嶈壊鍘熷垯锛?// - 涓昏儗鏅細娣辨殩鏇滅煶鐐紙#121217锛? 椤堕儴鐝婄憵鏆栧厜鏅?// - 鍗＄墖灞傦細纾ㄧ爞鐭虫澘鐏帮紙#1D1D24锛? 鏋佺粏鏆栫櫧鎻忚竟
// - 寮鸿皟鑹诧細鐝婄憵鏈辩孩锛?F55940锛夆€斺€旀浛浠ｆ棫鐗堣杽鑽风豢锛屼笖缁濅笉浣跨敤榛勮壊
// - 鎻愯瘝鏂囨湰锛氭案杩滅函鐧斤紙#FFFFFF锛夛紝楂樹寒浠呮敼鍙樻枃瀛楀簳鍧楋紙宸茶娣＄強鐟氥€佸綋鍓嶅瓧娣辩強鐟氾級

enum StudioTheme {
    static let canvas = Color(red: 0.07, green: 0.07, blue: 0.09)
    static let card = Color(red: 0.12, green: 0.12, blue: 0.15)
    static let cardElevated = Color(red: 0.17, green: 0.17, blue: 0.21)

    /// 鍏?App 鏂板己璋冭壊锛氱強鐟氭湵绾紙闈炴棫钖勮嵎缁匡紝闈為粍鑹诧級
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

/// 缁熶竴鐨勬憚褰辨纾ㄧ爞/鏆楄壊鍗＄墖瀹瑰櫒淇グ鍣?struct StudioPanelModifier: ViewModifier {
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
