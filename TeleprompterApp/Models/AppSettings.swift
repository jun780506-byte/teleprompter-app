import Foundation
import SwiftUI
import UIKit

// MARK: - 提词文字颜色（默认纯白；全工程绝不使用黄色）

enum PromptTextColor: String, CaseIterable, Identifiable, Codable {
    case white
    case ivory
    case sky

    var id: String { rawValue }

    var title: String {
        switch self {
        case .white: return "纯白"
        case .ivory: return "暖白"
        case .sky: return "浅蓝"
        }
    }

    var color: Color {
        switch self {
        case .white: return Color.white
        case .ivory: return StudioTheme.ivory
        case .sky: return Color(red: 0.80, green: 0.90, blue: 1.0)
        }
    }

    var uiColor: UIColor {
        switch self {
        case .white: return UIColor.white
        case .ivory: return UIColor(red: 0.97, green: 0.95, blue: 0.92, alpha: 1)
        case .sky: return UIColor(red: 0.80, green: 0.90, blue: 1.0, alpha: 1)
        }
    }
}

// MARK: - 全局设置（UserDefaults 持久化，全部本地、免费）
//
// 一个 ObservableObject 集中管理所有可调参数：提词显示、跟读/匀速、悬浮窗（画中画）、拍摄。
// 每个属性改动即保存，下次打开 App 自动恢复。

final class AppSettings: ObservableObject {
    // 提词显示
    @Published var fontSize: Double = 34 { didSet { save() } }
    @Published var lineSpacing: Double = 0.4 { didSet { save() } }
    @Published var letterSpacing: Double = 0 { didSet { save() } }
    @Published var textColor: PromptTextColor = .white { didSet { save() } }
    @Published var dimRead: Bool = true { didSet { save() } }
    @Published var mirrorText: Bool = false { didSet { save() } }
    /// 当前行在屏幕的高度位置（0.25 顶部 ~ 0.7 偏下）
    @Published var focalRatio: Double = 0.42 { didSet { save() } }
    /// 拍摄页提词窗背景不透明度
    @Published var panelOpacity: Double = 0.55 { didSet { save() } }
    @Published var doubleTapPause: Bool = true { didSet { save() } }
    @Published var showDiagnostics: Bool = false { didSet { save() } }

    // 跟读 / 匀速
    @Published var followModeDefault: Bool = true { didSet { save() } }
    /// 跟读灵敏度 0.5 ~ 1.5：影响识别断流重建、防死锁宽扫描的等待时间（越小越“沉得住气”，越大越快自救）
    @Published var followSensitivity: Double = 1.0 { didSet { save() } }
    /// 匀速速度（字/分钟），90 ~ 270
    @Published var uniformCharsPerMinute: Double = 180 { didSet { save() } }

    // 悬浮窗（画中画）
    @Published var pipFontSize: Double = 68 { didSet { save() } }
    @Published var pipBackgroundOpacity: Double = 0.72 { didSet { save() } }
    @Published var pipLineSpacing: Double = 0.4 { didSet { save() } }
    @Published var pipMargin: Double = 0.3 { didSet { save() } }
    @Published var pipMirror: Bool = false { didSet { save() } }

    // 拍摄
    @Published var videoQualityRaw: String = "1080p" { didSet { save() } }
    @Published var countdownSeconds: Int = 3 { didSet { save() } }
    @Published var beautyEnabled: Bool = true { didSet { save() } }
    @Published var beautyIntensity: Double = 0.4 { didSet { save() } }
    @Published var cameraMirror: Bool = true { didSet { save() } }

    static let speedRange: ClosedRange<Double> = 90...270

    private let storageKey = "com.liu.teleprompter.settings.v1"
    private let defaults = UserDefaults.standard
    private var isLoaded = false

    init() {
        load()
    }

    private struct Snapshot: Codable {
        var fontSize: Double = 34
        var lineSpacing: Double = 0.4
        var letterSpacing: Double = 0
        var textColor: String = "white"
        var dimRead: Bool = true
        var mirrorText: Bool = false
        var focalRatio: Double = 0.42
        var panelOpacity: Double = 0.55
        var doubleTapPause: Bool = true
        var showDiagnostics: Bool = false
        var followModeDefault: Bool = true
        var followSensitivity: Double = 1.0
        var uniformCharsPerMinute: Double = 180
        var pipFontSize: Double = 68
        var pipBackgroundOpacity: Double = 0.72
        var pipLineSpacing: Double = 0.4
        var pipMargin: Double = 0.3
        var pipMirror: Bool = false
        var videoQualityRaw: String = "1080p"
        var countdownSeconds: Int = 3
        var beautyEnabled: Bool = true
        var beautyIntensity: Double = 0.4
        var cameraMirror: Bool = true
    }

    private func load() {
        if let data = defaults.data(forKey: storageKey),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            fontSize = min(snapshot.fontSize, 38)
            lineSpacing = snapshot.lineSpacing
            letterSpacing = snapshot.letterSpacing
            textColor = PromptTextColor(rawValue: snapshot.textColor) ?? .white
            dimRead = snapshot.dimRead
            mirrorText = snapshot.mirrorText
            focalRatio = snapshot.focalRatio
            panelOpacity = snapshot.panelOpacity
            doubleTapPause = snapshot.doubleTapPause
            showDiagnostics = snapshot.showDiagnostics
            followModeDefault = snapshot.followModeDefault
            followSensitivity = snapshot.followSensitivity
            uniformCharsPerMinute = snapshot.uniformCharsPerMinute
            pipFontSize = snapshot.pipFontSize >= 100 ? 68 : snapshot.pipFontSize // 旧默认104过大，迁移
            pipBackgroundOpacity = snapshot.pipBackgroundOpacity
            pipLineSpacing = snapshot.pipLineSpacing
            pipMargin = snapshot.pipMargin
            pipMirror = snapshot.pipMirror
            videoQualityRaw = snapshot.videoQualityRaw
            countdownSeconds = snapshot.countdownSeconds
            beautyEnabled = snapshot.beautyEnabled
            beautyIntensity = snapshot.beautyIntensity
            cameraMirror = snapshot.cameraMirror
        }
        isLoaded = true
    }

    private func save() {
        guard isLoaded else { return }
        let snapshot = Snapshot(
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            letterSpacing: letterSpacing,
            textColor: textColor.rawValue,
            dimRead: dimRead,
            mirrorText: mirrorText,
            focalRatio: focalRatio,
            panelOpacity: panelOpacity,
            doubleTapPause: doubleTapPause,
            showDiagnostics: showDiagnostics,
            followModeDefault: followModeDefault,
            followSensitivity: followSensitivity,
            uniformCharsPerMinute: uniformCharsPerMinute,
            pipFontSize: pipFontSize,
            pipBackgroundOpacity: pipBackgroundOpacity,
            pipLineSpacing: pipLineSpacing,
            pipMargin: pipMargin,
            pipMirror: pipMirror,
            videoQualityRaw: videoQualityRaw,
            countdownSeconds: countdownSeconds,
            beautyEnabled: beautyEnabled,
            beautyIntensity: beautyIntensity,
            cameraMirror: cameraMirror
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: storageKey)
        }
    }

    // MARK: - 便捷范围

    var uniformCharsPerSecond: Double { uniformCharsPerMinute / 60.0 }
}
