import Foundation
import CoreImage

struct BeautyParams: Equatable {
    var smooth: Double = 0.55      // 磨皮 0...1
    var whiten: Double = 0.45      // 美白
    var slimFace: Double = 0.35    // 瘦脸
    var bigEyes: Double = 0.35     // 大眼
    var hairline: Double = 0.35    // 发际线（降低/填补）0...1
    var bgBlur: Double = 0.45      // 背景虚化（仿单反）0...1，0=关
    var blemish: Double = 0.50     // 祛痘祛斑 0...1
    var teethWhiten: Double = 0.40 // 牙齿美白 0...1
    var brightEyes: Double = 0.40  // 亮眼 0...1
    var brightness: Double = 0     // -0.3...0.3
    var saturation: Double = 1.05
    var contrast: Double = 1.02
    var warmth: Double = 0         // -1...1
    var filter: FilterPreset = .natural
}

enum FilterPreset: String, CaseIterable, Identifiable {
    case natural = "原图", clear = "清透", cream = "奶油", pink = "粉嫩"
    case warm = "暖阳", cool = "冷白", retro = "复古", mono = "黑白", vivid = "鲜艳"
    var id: String { rawValue }
    // exposure, saturation, contrast, temperature offset
    var values: (Double, Double, Double, Double) {
        switch self {
        case .natural: return (0, 1.0, 1.0, 0)
        case .clear:   return (0.08, 1.05, 0.98, -300)
        case .cream:   return (0.12, 0.92, 0.94, 400)
        case .pink:    return (0.10, 1.12, 0.97, 250)
        case .warm:    return (0.05, 1.10, 1.02, 900)
        case .cool:    return (0.09, 0.95, 1.0, -900)
        case .retro:   return (-0.02, 0.82, 1.06, 650)
        case .mono:    return (0.02, 0.0, 1.08, 0)
        case .vivid:   return (0.03, 1.30, 1.05, 100)
        }
    }
}

struct StickerItem: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var x: Double = 0.5   // relative 0...1
    var y: Double = 0.3
    var scale: Double = 1.0
    var rotation: Double = 0
}

let stickerLibrary = ["🌸","💗","✨","🎀","🐰","🐱","🌈","⭐","🍓","🧸","👑","💄","🕶️","🎧","🌙","☀️","❄️","🔥","💎","🦋"]
