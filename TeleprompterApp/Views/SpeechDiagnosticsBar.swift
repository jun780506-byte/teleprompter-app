import AVKit
import SwiftUI
import UIKit

// MARK: - 跟读诊断栏（独立子视图观察 diagnostics，避免高频刷新触发整页重绘）
//
// 默认隐藏（设置 › 显示跟读诊断信息 打开后显示），供排查“为什么没跟上”时查看：
// 识别状态、语速、最近识别文字、重启次数、停止原因、详细诊断行。

struct SpeechDiagnosticsBar: View {
    @ObservedObject var follow: SpeechFollowManager
    @ObservedObject var diagnostics: SpeechDiagnostics
    let currentSentence: Int
    let sentenceCount: Int
    var onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(follow.isListening ? StudioTheme.coral : StudioTheme.crimson)
                    .frame(width: 7, height: 7)
                Text("跟读：\(follow.followState)")
                    .fontWeight(.semibold)
                    .foregroundStyle(follow.isListening ? StudioTheme.ivory : StudioTheme.crimson)
                Text("第\(min(currentSentence + 1, max(sentenceCount, 1)))句·\(follow.currentCharIndex)字")
                Text("语速\(Int(diagnostics.estimatedCharsPerSecond * 60))字/分")
                Text("新识别\(Int(diagnostics.secondsSinceNewText))秒前")
                Text("重启\(diagnostics.restartCount)次")
                if !diagnostics.lastStopReason.isEmpty {
                    Text(diagnostics.lastStopReason)
                        .foregroundStyle(StudioTheme.crimson)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button(action: onRetry) {
                    Text("重试")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(StudioTheme.coralGradient, in: Capsule())
                }
            }
            .font(.system(size: 10, design: .monospaced))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(StudioTheme.ivory.opacity(0.9))

            Text("识别：\(diagnostics.recognizedTail.isEmpty ? "等待开口…" : diagnostics.recognizedTail)")
                .font(.system(size: 10))
                .foregroundStyle(StudioTheme.sand)
                .lineLimit(1)

            if !diagnostics.diagnosticLine.isEmpty {
                Text(diagnostics.diagnosticLine)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(StudioTheme.sand.opacity(0.8))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(StudioTheme.card.opacity(0.86))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(StudioTheme.hairline, lineWidth: 1)
        )
    }
}

// MARK: - 诊断信息文本（设置页“复制诊断信息”用）

enum DiagnosticsReport {
    static func build(engine: PrompterEngine) -> String {
        let follow = engine.follow
        let d = follow.diagnostics
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        var lines: [String] = []
        lines.append("提词器诊断信息 v\(version) (\(build))")
        lines.append("系统：iOS \(UIDevice.current.systemVersion)，机型：\(UIDevice.current.model)")
        lines.append("画中画支持：\(AVPictureInPictureController.isPictureInPictureSupported() ? "是" : "否")")
        lines.append("语音识别可用：\(follow.isAvailable ? "是" : "否")")
        lines.append("麦克风来源：\(engine.audioSource == .camera ? "相机音频" : "麦克风回落引擎")")
        lines.append("当前模式：\(engine.mode.rawValue)，运行中：\(engine.isRunning)，暂停：\(engine.isPaused)，回落匀速：\(engine.fallbackActive)")
        lines.append("句数：\(engine.sentenceCount)，当前句：\(engine.currentSentenceIndex + 1)，当前字：\(engine.currentCharIndex)")
        lines.append(String(format: "显示位置：%.1f，进度：%.0f%%", engine.position, engine.progress * 100))
        lines.append("跟读状态：\(follow.followState)，在听：\(follow.isListening)，测得语速：\(Int(follow.measuredWordsPerMinute)) 字/分")
        lines.append("最近识别：\(d.recognizedTail.isEmpty ? "（无）" : d.recognizedTail)")
        lines.append("重启次数：\(d.restartCount)，停止原因：\(d.lastStopReason.isEmpty ? "（无）" : d.lastStopReason)")
        lines.append(String(format: "估计字/秒：%.2f，距新识别：%.1f 秒", d.estimatedCharsPerSecond, d.secondsSinceNewText))
        if !d.diagnosticLine.isEmpty { lines.append("诊断行：\(d.diagnosticLine)") }
        lines.append("音频中断中：\(engine.isInterruptionActive)，当前麦克风：\(AudioSessionController.shared.lastRouteDescription)")
        if let error = engine.pip.errorMessage { lines.append("画中画错误：\(error)") }
        return lines.joined(separator: "\n")
    }
}
