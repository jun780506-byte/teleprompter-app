import SwiftUI
import UIKit

// MARK: - 设置页（跟读灵敏度、双击暂停、默认字号速度、教程、诊断信息复制）

struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var session: PrompterSession
    @Environment(\.dismiss) private var dismiss
    @State private var showingTutorial = false

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()
                if showingTutorial {
                    TutorialView {
                        withAnimation(.easeInOut(duration: 0.2)) { showingTutorial = false }
                    }
                    .transition(.opacity)
                } else {
                    mainContent
                        .transition(.opacity)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .studioToast($session.toast)
        }
    }

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    private var mainContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                StudioSheetHeader(title: "设置", subtitle: "全部保存在本机，随时可改") {
                    dismiss()
                }

                section("跟读与速度") {
                    StudioPickerRow(
                        title: "默认提词模式",
                        subtitle: "进入提词页时默认使用",
                        options: [true, false],
                        label: { $0 ? "智能跟读" : "匀速滚动" },
                        selection: $settings.followModeDefault
                    )
                    StudioSliderRow(
                        title: "跟读灵敏度",
                        subtitle: "只影响识别中断后的自救速度，不改变“停就停、不超前”",
                        valueText: sensitivityText,
                        value: $settings.followSensitivity,
                        range: 0.5...1.5,
                        step: 0.05
                    )
                    StudioSliderRow(
                        title: "匀速速度",
                        valueText: "\(Int(settings.uniformCharsPerMinute)) 字/分",
                        value: $settings.uniformCharsPerMinute,
                        range: AppSettings.speedRange,
                        step: 5
                    )
                }

                section("显示默认值") {
                    StudioSliderRow(title: "默认字号", valueText: "\(Int(settings.fontSize)) pt", value: $settings.fontSize, range: 24...80)
                    StudioSliderRow(title: "默认行距", valueText: "\(Int(settings.lineSpacing * 100))%", value: $settings.lineSpacing, range: 0...1.2, step: 0.05)
                    StudioToggleRow(title: "双击暂停 / 继续", subtitle: "在提词画面上双击", isOn: $settings.doubleTapPause)
                    StudioToggleRow(title: "显示跟读诊断信息", subtitle: "排查“为什么没跟上”时打开", isOn: $settings.showDiagnostics)
                }

                section("悬浮提词（画中画）") {
                    StudioSliderRow(title: "悬浮窗字号", valueText: "\(Int(settings.pipFontSize))", value: $settings.pipFontSize, range: 44...120)
                    StudioSliderRow(title: "悬浮窗背景不透明度", valueText: "\(Int(settings.pipBackgroundOpacity * 100))%", value: $settings.pipBackgroundOpacity, range: 0.05...1, step: 0.05)
                    StudioSliderRow(title: "悬浮窗行距", valueText: "\(Int(settings.pipLineSpacing * 100))%", value: $settings.pipLineSpacing, range: 0...1.2, step: 0.05)
                    StudioSliderRow(title: "悬浮窗边距", valueText: "\(Int(settings.pipMargin * 100))%", value: $settings.pipMargin, range: 0...1, step: 0.05)
                    StudioToggleRow(title: "悬浮窗文字镜像", isOn: $settings.pipMirror)
                    StudioBigButton(title: "悬浮到原相机 · 使用教程", systemImage: "book.fill", style: .tinted(StudioTheme.sky)) {
                        withAnimation(.easeInOut(duration: 0.2)) { showingTutorial = true }
                    }
                }

                section("拍摄（App 内录制）") {
                    StudioPickerRow(title: "默认清晰度", options: ["1080p", "4K"], label: { $0 }, selection: $settings.videoQualityRaw)
                    StudioPickerRow(title: "倒计时", options: [0, 3, 5, 10], label: { $0 == 0 ? "关" : "\($0) 秒" }, selection: $settings.countdownSeconds)
                    StudioToggleRow(title: "美颜（仅 App 内拍摄有效）", subtitle: "原相机模式用原相机自身效果", isOn: $settings.beautyEnabled)
                    StudioSliderRow(title: "美颜强度", valueText: "\(Int(settings.beautyIntensity * 100))%", value: $settings.beautyIntensity, range: 0...1, step: 0.05, disabled: !settings.beautyEnabled)
                    StudioToggleRow(title: "镜头镜像", subtitle: "预览和成片一起左右翻转", isOn: $settings.cameraMirror)
                }

                section("关于与诊断") {
                    HStack {
                        Text("版本").font(.system(size: 15, weight: .medium)).foregroundStyle(StudioTheme.ivory)
                        Spacer()
                        Text(appVersion).font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(StudioTheme.sand)
                    }
                    StudioBigButton(title: "复制诊断信息", systemImage: "doc.on.doc", style: .secondary) {
                        UIPasteboard.general.string = DiagnosticsReport.build(engine: session.engine)
                        session.toast = "诊断信息已复制，可粘贴给开发者"
                    }
                    Text("全部免费、本地保存、无内购、无会员、不引入第三方 SDK。稿件只存在这台手机的 App 里，不上传服务器。")
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.sand)
                }
            }
            .padding(16)
        }
    }

    private var sensitivityText: String {
        let value = settings.followSensitivity
        if value < 0.8 { return "沉稳 \(Int(value * 100))%" }
        if value > 1.2 { return "敏捷 \(Int(value * 100))%" }
        return "标准 \(Int(value * 100))%"
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioSectionTitle(title: title)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard(cornerRadius: 18, padding: 14)
    }
}

// MARK: - 教程页：怎么悬浮到原相机（图文步骤）

struct TutorialView: View {
    var onBack: () -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    StudioIconButton(title: "返回设置", systemImage: "chevron.left", action: onBack)
                    Spacer()
                }
                Text("悬浮到原相机 · 使用教程")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(StudioTheme.ivory)
                Text("用苹果「相机」录视频，提词悬浮在画面上。靠的是系统「画中画」，全程免费，不需要电脑，也不需要越狱。")
                    .font(.system(size: 13))
                    .foregroundStyle(StudioTheme.sand)

                step("doc.text", StudioTheme.coral, "第一步：选稿件", "首页点一篇稿件，在弹出的面板里选「悬浮到原相机」。还没有稿件就先点「新建台词」或「台词模板」。")
                step("mic.fill", StudioTheme.coral, "第二步：允许权限", "第一次使用会请求「麦克风」和「语音识别」权限，都请点允许。智能跟读靠它们听你读到哪。")
                step("pip.enter", StudioTheme.sky, "第三步：悬浮窗出现", "屏幕上出现一个小窗，里面就是提词。可以拖动换位置，双指捏合放大缩小（大小和位置由系统控制）。")
                step("camera.fill", StudioTheme.coral, "第四步：打开苹果相机", "回到手机桌面，打开「相机」App，切到视频，点红色按钮录制。悬浮窗会一直盖在画面上，不会出现在录出来的视频里。")
                step("waveform", StudioTheme.coral, "第五步：开始念稿", "智能跟读：读到哪滚到哪，停就停。相机录制时会占用麦克风，此时自动切为匀速滚动，录完自动恢复跟读。")
                step("checkmark.circle.fill", StudioTheme.sky, "第六步：回到本 App 停止", "录完回到提词器，点「停止悬浮」。视频已经保存在苹果相册里。")

                VStack(alignment: .leading, spacing: 10) {
                    Text("先说清楚的限制")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(StudioTheme.ivory)
                    bullet("悬浮窗的大小、形状由系统画中画决定，App 只能决定里面显示什么。")
                    bullet("美颜只在 App 内拍摄有效；原相机模式用原相机自己的效果，界面已明确标注。")
                    bullet("后台持续跟读依赖「audio」后台模式；原相机录制期间麦克风被占用，自动切匀速。")
                    bullet("中文语音识别需要联网或已下载中文模型（iOS 系统限制），不可用时自动回落匀速。")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .studioCard(cornerRadius: 18, padding: 16)
            }
            .padding(16)
        }
    }

    private func step(_ icon: String, _ tint: Color, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(tint.opacity(0.16))
                    .frame(width: 48, height: 48)
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(StudioTheme.ivory)
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(StudioTheme.sand)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .studioCard(cornerRadius: 18, padding: 14)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(StudioTheme.coral)
                .frame(width: 6, height: 6)
                .padding(.top, 6)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.sand)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
