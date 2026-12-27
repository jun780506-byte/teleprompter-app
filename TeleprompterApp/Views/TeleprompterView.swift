import SwiftUI
import UIKit

// MARK: - 提词页：全屏看词（智能跟读 / 匀速滚动），并作为“悬浮到原相机”的入口
//
// 结构：
//   底层 PrompterTextRepresentable（UITextView，平滑滚动、逐字底块、已读变暗、手动拖动、双指缩放）
//   上层 控制浮层（顶部：返回 / 标题 / 悬浮到原相机 / 设置；底部控制坞：模式、暂停、回开头、速度、进度、状态）
//   轻点屏幕隐藏/显示按钮；双击暂停/继续（设置可关）；蓝牙键盘/遥控器：空格暂停，方向键切句。

struct TeleprompterView: View {
    let script: Script
    let autoStartPiP: Bool
    @ObservedObject var engine: PrompterEngine
    @ObservedObject var pip: PiPTeleprompter

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var session: PrompterSession
    @Environment(\.dismiss) private var dismiss

    @State private var showControls = true
    @State private var showSettingsSheet = false
    @State private var showGuide = false

    private var modeBinding: Binding<PrompterEngine.Mode> {
        Binding<PrompterEngine.Mode>(
            get: { engine.mode },
            set: { engine.switchMode($0) }
        )
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PrompterTextRepresentable(
                engine: engine,
                settings: settings,
                onTap: { toggleControls() },
                onDoubleTap: { engine.togglePause() },
                onPinch: { scale in applyPinch(scale) }
            )
            .ignoresSafeArea()

            if showControls {
                controlsOverlay
                    .transition(.opacity)
            }

            if showGuide {
                PiPGuideOverlay {
                    withAnimation(.easeOut(duration: 0.2)) { showGuide = false }
                }
                .transition(.opacity)
                .zIndex(20)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showControls)
        .onAppear { handleAppear() }
        .onDisappear {
            if !engine.isPiPActive { engine.stop() }
        }
        .onChange(of: pip.isPictureInPictureActive) { _, isActive in
            if isActive {
                withAnimation(.easeOut(duration: 0.25)) { showGuide = true }
            }
        }
        .onKeyPress(.space) {
            engine.togglePause()
            return .handled
        }
        .onKeyPress(.upArrow) {
            engine.jumpToPreviousSentence()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            engine.jumpToPreviousSentence()
            return .handled
        }
        .onKeyPress(.downArrow) {
            engine.jumpToNextSentence()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            engine.jumpToNextSentence()
            return .handled
        }
        .sheet(isPresented: $showSettingsSheet) {
            TeleprompterSettingsSheet(engine: engine, pip: pip) {
                showSettingsSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { startPiP() }
            }
        }
    }

    // MARK: - 生命周期

    private func handleAppear() {
        engine.audioSource = .microphone
        engine.settingsProvider = { [settings] in settings }
        engine.loadIfNeeded(script: script)
        engine.applySettings(settings)
        if autoStartPiP {
            if !engine.isRunning { engine.start() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { startPiP() }
        } else if !engine.isRunning {
            engine.start(mode: settings.followModeDefault ? .follow : .uniform)
        }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls.toggle()
        }
    }

    private func applyPinch(_ scale: CGFloat) {
        let newSize = min(80, max(22, settings.fontSize * Double(scale)))
        settings.fontSize = newSize.rounded()
    }

    private func startPiP() {
        guard !engine.isPiPActive else { return }
        if !engine.isRunning { engine.start() }
        engine.startPiP()
    }

    // MARK: - 控制浮层

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            bottomDock
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            StudioIconButton(title: "返回", systemImage: "chevron.left") { dismiss() }

            VStack(alignment: .leading, spacing: 2) {
                Text(script.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioTheme.ivory)
                    .lineLimit(1)
                SentenceCounterLabel(engine: engine)
            }

            Spacer(minLength: 4)

            if pip.isActive {
                StudioIconButton(title: "停止悬浮", systemImage: "pip.exit", tint: .white, background: StudioTheme.crimson) {
                    session.stopPiP()
                }
            } else {
                StudioIconButton(title: "悬浮到原相机", systemImage: "pip.enter", tint: .white, background: StudioTheme.sky) {
                    startPiP()
                }
            }

            StudioIconButton(title: "设置", systemImage: "slider.horizontal.3") {
                showSettingsSheet = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var bottomDock: some View {
        VStack(spacing: 12) {
            StudioSegmentPicker(
                options: PrompterEngine.Mode.allCases,
                label: { $0.rawValue },
                systemImage: { $0 == .follow ? "waveform" : "speedometer" },
                selection: modeBinding
            )

            if let notice = engine.notice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(StudioTheme.coral)
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.ivory)
                        .lineLimit(3)
                    Spacer(minLength: 4)
                    if engine.mode == .follow {
                        Button {
                            engine.retryFollow()
                        } label: {
                            Text("重试跟读")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(StudioTheme.coralGradient, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(StudioTheme.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            HStack(spacing: 10) {
                dockTool("回开头", "arrow.counterclockwise") { engine.resetToStart() }
                dockTool("上一句", "chevron.up") { engine.jumpToPreviousSentence() }
                PlayPauseButton(engine: engine)
                dockTool("下一句", "chevron.down") { engine.jumpToNextSentence() }
                dockTool(engine.isRunning ? "停止" : "开始", engine.isRunning ? "stop.fill" : "play.fill") {
                    if engine.isRunning {
                        engine.stop()
                    } else {
                        engine.start()
                    }
                }
            }

            if engine.mode == .uniform {
                StudioSliderRow(
                    title: "匀速速度",
                    valueText: "\(Int(settings.uniformCharsPerMinute)) 字/分",
                    value: $settings.uniformCharsPerMinute,
                    range: AppSettings.speedRange,
                    step: 5
                )
            }

            PrompterProgressRow(engine: engine)
            StatusRow(engine: engine, pip: pip)

            if settings.showDiagnostics, engine.mode == .follow {
                SpeechDiagnosticsBar(
                    follow: engine.follow,
                    diagnostics: engine.follow.diagnostics,
                    currentSentence: engine.currentSentenceIndex,
                    sentenceCount: engine.sentenceCount,
                    onRetry: { engine.retryFollow() }
                )
            }
        }
        .padding(14)
        .studioPanel(cornerRadius: 24)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func dockTool(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(StudioTheme.ivory)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(StudioTheme.cardElevated.opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(StudioTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 小部件（各自观察引擎，避免整页重绘）

private struct SentenceCounterLabel: View {
    @ObservedObject var engine: PrompterEngine

    var body: some View {
        Text("第 \(min(engine.currentSentenceIndex + 1, max(engine.sentenceCount, 1))) / \(max(engine.sentenceCount, 1)) 句")
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(StudioTheme.sand)
            .lineLimit(1)
    }
}

private struct PlayPauseButton: View {
    @ObservedObject var engine: PrompterEngine

    var body: some View {
        Button {
            engine.togglePause()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: engine.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 18, weight: .bold))
                Text(engine.isPaused ? "继续" : "暂停")
                    .font(.system(size: 12, weight: .bold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(StudioTheme.coralGradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct StatusRow: View {
    @ObservedObject var engine: PrompterEngine
    @ObservedObject var pip: PiPTeleprompter

    private var statusColor: Color {
        if engine.isPaused { return StudioTheme.sand }
        if engine.mode == .follow, !engine.fallbackActive {
            return engine.follow.isListening ? StudioTheme.coral : StudioTheme.crimson
        }
        return StudioTheme.sky
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(engine.statusMessage.isEmpty ? "就绪" : engine.statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.sand)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if pip.isActive {
                    Label(pip.isPictureInPictureActive ? "悬浮中" : (pip.isStarting ? "悬浮启动中" : "悬浮待启动"), systemImage: "pip.enter")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioTheme.sky)
                        .lineLimit(1)
                }
            }

            if let message = pip.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.crimson)
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.ivory)
                        .lineLimit(4)
                    Spacer(minLength: 4)
                    Button {
                        pip.retryStart()
                    } label: {
                        Text("重试")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(StudioTheme.skyGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(StudioTheme.crimson.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}

// MARK: - 悬浮启动引导（动画提示）

struct PiPGuideOverlay: View {
    var onDismiss: () -> Void
    @State private var pulse = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(StudioTheme.sky.opacity(0.18))
                        .frame(width: 112, height: 112)
                        .scaleEffect(pulse ? 1.18 : 1.0)
                    Image(systemName: "pip.enter")
                        .font(.system(size: 46, weight: .bold))
                        .foregroundStyle(StudioTheme.sky)
                    Image(systemName: "hand.draw")
                        .font(.system(size: 28))
                        .foregroundStyle(.white)
                        .offset(x: 42, y: 40)
                        .scaleEffect(pulse ? 1.12 : 1.0)
                }
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        pulse = true
                    }
                }

                Text("悬浮提词窗已出现")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(StudioTheme.ivory)

                VStack(alignment: .leading, spacing: 10) {
                    guideStep("1", "回到手机桌面，打开苹果「相机」App")
                    guideStep("2", "点录像开始拍摄，提词小窗会一直悬浮在画面上")
                    guideStep("3", "拖动小窗换位置，双指捏合放大缩小")
                    guideStep("4", "录完回到本 App，点「停止悬浮」")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text("注意：原相机模式没有美颜，画质与效果由苹果相机决定。录制时麦克风会被相机占用，跟读自动切为匀速，录完自动恢复。")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.sand)
                    .multilineTextAlignment(.center)

                StudioBigButton(title: "知道了，去录视频", systemImage: "camera.fill", action: onDismiss)
            }
            .padding(22)
            .studioPanel(cornerRadius: 26)
            .padding(.horizontal, 28)
        }
    }

    private func guideStep(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(StudioTheme.skyGradient, in: Circle())
            Text(text)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(StudioTheme.ivory)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 悬浮中横幅（首页 / 其他页顶部显示）

struct PiPActiveBanner: View {
    @ObservedObject var pip: PiPTeleprompter
    var onReturn: () -> Void
    var onStop: () -> Void

    var body: some View {
        if pip.isActive {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(StudioTheme.sky)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pip.isPictureInPictureActive ? "悬浮提词中" : (pip.isStarting ? "正在启动悬浮窗…" : "悬浮提词待启动"))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(StudioTheme.ivory)
                        Text(pip.errorMessage ?? "现在可以去打开苹果「相机」App 录制，提词会一直悬浮在画面上。")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.sand)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if pip.errorMessage != nil {
                        Button {
                            pip.retryStart()
                        } label: {
                            Text("重试")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(StudioTheme.skyGradient, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button(action: onReturn) {
                        Text("回到提词")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(StudioTheme.coralGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button(action: onStop) {
                        Text("停止悬浮")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(StudioTheme.ivory)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(StudioTheme.crimson.opacity(0.8), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .studioPanel(cornerRadius: 18)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - 提词设置面板

struct TeleprompterSettingsSheet: View {
    @ObservedObject var engine: PrompterEngine
    @ObservedObject var pip: PiPTeleprompter
    var onStartPiP: () -> Void

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    private var focalText: String {
        if settings.focalRatio < 0.34 { return "靠上" }
        if settings.focalRatio > 0.56 { return "靠下" }
        return "居中"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()
                ScrollView(.vertical, showsIndicators: false) {
                    settingsContent
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .onAppear { engine.settingsProvider = { [settings] in settings } }
            .onChange(of: settings.pipFontSize) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.pipBackgroundOpacity) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.pipLineSpacing) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.pipMargin) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.pipMirror) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.dimRead) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.followSensitivity) { _, _ in engine.applySettings(settings) }
            .onChange(of: settings.uniformCharsPerMinute) { _, _ in engine.applySettings(settings) }
        }
    }

    // body 拆成子视图，避免单个表达式太复杂导致编译器无法在合理时间内类型检查
    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            StudioSheetHeader(title: "提词设置", subtitle: "字号、行距、透明度、镜像、悬浮窗") {
                dismiss()
            }
            displaySection
            pipSection
            followSection
            tipsText
        }
        .padding(16)
    }

    private var displaySection: some View {
        section("显示") {
            StudioSliderRow(title: "字号", valueText: "\(Int(settings.fontSize)) pt", value: $settings.fontSize, range: 24...80)
            StudioSliderRow(title: "行距", valueText: "\(Int(settings.lineSpacing * 100))%", value: $settings.lineSpacing, range: 0...1.2, step: 0.05)
            StudioSliderRow(title: "字距", valueText: "\(Int(settings.letterSpacing)) pt", value: $settings.letterSpacing, range: 0...12)
            StudioSliderRow(title: "当前行位置", valueText: focalText, value: $settings.focalRatio, range: 0.25...0.7, step: 0.01)
            StudioPickerRow(title: "文字颜色", options: PromptTextColor.allCases, label: { $0.title }, selection: $settings.textColor)
            StudioToggleRow(title: "已读字变暗", subtitle: "读过的字淡化，眼睛更容易找到当前字", isOn: $settings.dimRead)
            StudioToggleRow(title: "文字镜像", subtitle: "文字左右翻转，配合物理提词器使用", isOn: $settings.mirrorText)
            StudioSliderRow(title: "拍摄页提词窗背景", valueText: "\(Int(settings.panelOpacity * 100))%", value: $settings.panelOpacity, range: 0...1, step: 0.05)
        }
    }

    private var pipSection: some View {
        section("悬浮窗（原相机模式）") {
            StudioSliderRow(title: "悬浮窗字号", valueText: "\(Int(settings.pipFontSize))", value: $settings.pipFontSize, range: 44...120)
            StudioSliderRow(title: "悬浮窗背景不透明度", valueText: "\(Int(settings.pipBackgroundOpacity * 100))%", value: $settings.pipBackgroundOpacity, range: 0.05...1, step: 0.05)
            StudioSliderRow(title: "悬浮窗行距", valueText: "\(Int(settings.pipLineSpacing * 100))%", value: $settings.pipLineSpacing, range: 0...1.2, step: 0.05)
            StudioSliderRow(title: "悬浮窗边距", valueText: "\(Int(settings.pipMargin * 100))%", value: $settings.pipMargin, range: 0...1, step: 0.05)
            StudioToggleRow(title: "悬浮窗文字镜像", isOn: $settings.pipMirror)
            if !pip.isActive {
                StudioBigButton(title: "悬浮到原相机", systemImage: "pip.enter", style: .tinted(StudioTheme.sky), action: onStartPiP)
            }
        }
    }

    private var followSection: some View {
        section("跟读与操作") {
            // subtitle 必须按成员顺序写在 valueText 之前，写到 step 后面会让类型检查超时
            StudioSliderRow(
                title: "跟读灵敏度",
                subtitle: "只影响识别中断后的自救速度，不改变“停就停、不超前”",
                valueText: sensitivityText,
                value: $settings.followSensitivity,
                range: 0.5...1.5,
                step: 0.05
            )
            StudioSliderRow(title: "匀速速度", valueText: "\(Int(settings.uniformCharsPerMinute)) 字/分", value: $settings.uniformCharsPerMinute, range: AppSettings.speedRange, step: 5)
            StudioToggleRow(title: "双击暂停 / 继续", subtitle: "在提词画面上双击", isOn: $settings.doubleTapPause)
            StudioToggleRow(title: "显示跟读诊断信息", subtitle: "排查“为什么没跟上”时打开", isOn: $settings.showDiagnostics)
        }
    }

    private var tipsText: some View {
        Text("小技巧：在提词画面双指捏合可随时缩放字号；上下拖动可手动滚动，松手后跟读会从新位置继续；连接蓝牙键盘时，空格暂停、方向键切句。")
            .font(.system(size: 12))
            .foregroundStyle(StudioTheme.sand)
            .padding(.horizontal, 4)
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
