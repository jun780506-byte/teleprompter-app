import AVFoundation
import SwiftUI
import UIKit

// MARK: - 拍摄页：App 内录制（全屏美颜预览 + 可拖动缩放的提词窗 + 对焦/曝光 + 倒计时）
//
// 结构：
//   底层：美颜后的全屏竖屏相机预览（CameraPreviewView，Metal 渲染，预览 = 成片）
//   中层：点按对焦层（提词窗之外的区域点击即对焦 + 曝光滑杆）
//   上层：提词窗（可拖动、双指缩放；SwiftUI 浮层，不进采集管线，成片完全无提词）
//         顶栏（返回 / 标题 / 录制计时 / 翻转 / 清晰度）与底部控制坞（美颜 / 提词设置 / 拍摄设置 / 暂停 / 回开头 / 快门）
// 页面锁定竖屏：相机管线固定输出竖屏 9:16 帧，保证成片方向正确；横屏请用「悬浮到原相机」。

struct RecorderView: View {
    let script: Script
    @ObservedObject var engine: PrompterEngine

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var session: PrompterSession
    @Environment(\.dismiss) private var dismiss

    @StateObject private var camera = CameraManager()

    private enum Panel: String, Identifiable {
        case beauty
        case display
        case camera
        var id: String { rawValue }
    }

    // 录制状态
    @State private var isRecording = false
    @State private var countdown: Int?
    @State private var countdownTask: Task<Void, Never>?
    @State private var recordSeconds = 0
    @State private var recordTimer: Timer?
    @State private var showSavedToast = false
    @State private var activePanel: Panel?
    @State private var hideControls = false

    // 提词窗
    @State private var screenSize: CGSize = .zero
    @State private var isWindowInitialized = false
    @State private var windowOrigin = CGPoint(x: 24, y: 150)
    @State private var windowSize = CGSize(width: 300, height: 280)
    @State private var dragStartOrigin: CGPoint?
    @State private var pinchStartSize: CGSize?

    // 对焦 / 曝光
    @State private var focusPoint: CGPoint?
    @State private var focusBoxVisible = false
    @State private var showExposureSlider = false
    @State private var exposureBias: Double = 0
    @State private var lastFocusTime = Date.distantPast

    private var safeTop: CGFloat {
        PiPTeleprompter.keyWindow?.safeAreaInsets.top ?? 20
    }

    private var qualityBinding: Binding<CameraManager.VideoQuality> {
        Binding<CameraManager.VideoQuality>(
            get: { camera.videoQuality },
            set: { camera.setQuality($0); settings.videoQualityRaw = $0.rawValue }
        )
    }

    private var modeBinding: Binding<PrompterEngine.Mode> {
        Binding<PrompterEngine.Mode>(
            get: { engine.mode },
            set: { engine.switchMode($0) }
        )
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreviewView(camera: camera)
                    .ignoresSafeArea()

                // 点按对焦层：提词窗和控制坞之外的区域
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        handleFocusTap(point)
                    }

                focusIndicator

                prompterWindow

                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 0)
                    if !hideControls {
                        bottomDock
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }

                if let countdown {
                    countdownOverlay(countdown)
                }

                if showSavedToast {
                    savedToast
                }

                if let panel = activePanel {
                    panelOverlay(panel)
                        .zIndex(15)
                }
            }
            .onAppear {
                screenSize = geo.size
                initializeWindowIfNeeded()
            }
            .onChange(of: geo.size) { _, newSize in
                screenSize = newSize
                windowOrigin = clampedOrigin(windowOrigin)
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.2), value: activePanel)
        .animation(.easeInOut(duration: 0.2), value: hideControls)
        .onAppear { handleAppear() }
        .onDisappear { handleDisappear() }
        .onChange(of: camera.lastSavedVideoURL) { _, newValue in
            if newValue != nil {
                withAnimation { showSavedToast = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    withAnimation { showSavedToast = false }
                }
            }
        }
        .overlay(alignment: .top) {
            if let error = camera.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(error)
                        .font(.footnote.weight(.medium))
                        .lineLimit(3)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(StudioTheme.crimson.opacity(0.92), in: Capsule())
                .foregroundStyle(.white)
                .padding(.top, safeTop + 60)
                .padding(.horizontal, 16)
                .onTapGesture { camera.errorMessage = nil }
            }
        }
    }

    // MARK: - 生命周期

    private func handleAppear() {
        if session.isPiPActive { session.stopPiP() }
        OrientationLock.lockToPortrait(true)

        engine.audioSource = .camera
        engine.settingsProvider = { [settings] in settings }
        engine.loadIfNeeded(script: script)
        engine.applySettings(settings)

        camera.beauty.enabled = settings.beautyEnabled
        camera.beauty.intensity = Float(settings.beautyIntensity)
        camera.mirrorMode = settings.cameraMirror
        if let quality = CameraManager.VideoQuality(rawValue: settings.videoQualityRaw) {
            camera.setQuality(quality)
        }

        let follow = engine.follow
        camera.onAudioSampleBuffer = { sample in
            follow.feedAudioSampleBuffer(sample)
        }
        camera.onAudioBuffer = { buffer in
            follow.feedAudioBuffer(buffer)
        }
        camera.checkPermissionAndStart()

        if !engine.isRunning {
            engine.start(mode: settings.followModeDefault ? .follow : .uniform)
        }
    }

    private func handleDisappear() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
        stopRecordTimer()
        camera.onAudioSampleBuffer = nil
        camera.onAudioBuffer = nil
        engine.setCountdownPaused(false)
        engine.stop()
        if camera.isRecording { camera.stopRecording() }
        camera.stopSession()
        OrientationLock.lockToPortrait(false)
    }

    private func initializeWindowIfNeeded() {
        guard !isWindowInitialized, screenSize.width > 0 else { return }
        isWindowInitialized = true
        let width = min(screenSize.width - 32, 340)
        let height = min(screenSize.height * 0.36, 320)
        windowSize = CGSize(width: width, height: height)
        windowOrigin = CGPoint(
            x: (screenSize.width - width) / 2,
            y: safeTop + 76
        )
    }

    private func clampedOrigin(_ point: CGPoint) -> CGPoint {
        guard screenSize.width > 0 else { return point }
        let maxX = max(8, screenSize.width - windowSize.width - 8)
        let minY = safeTop + 60
        let maxY = max(minY, screenSize.height - windowSize.height - 210)
        return CGPoint(x: min(max(8, point.x), maxX), y: min(max(minY, point.y), maxY))
    }

    // MARK: - 对焦 / 曝光

    private func handleFocusTap(_ point: CGPoint) {
        guard screenSize.width > 0 else { return }
        focusPoint = point
        camera.focus(at: point, inPreviewSize: screenSize)
        lastFocusTime = Date()
        exposureBias = Double(camera.currentExposureBias)
        withAnimation(.easeOut(duration: 0.2)) {
            focusBoxVisible = true
            showExposureSlider = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            withAnimation(.easeOut(duration: 0.3)) { focusBoxVisible = false }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            if Date().timeIntervalSince(lastFocusTime) > 4.5 {
                withAnimation(.easeOut(duration: 0.3)) { showExposureSlider = false }
            }
        }
    }

    private var focusIndicator: some View {
        Group {
            if let point = focusPoint {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(StudioTheme.ivory, lineWidth: 1.5)
                    .frame(width: 68, height: 68)
                    .scaleEffect(focusBoxVisible ? 1.0 : 1.35)
                    .opacity(focusBoxVisible ? 0.95 : 0)
                    .position(point)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - 提词窗（可拖动 / 可缩放）

    private var prompterWindow: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(StudioTheme.sand)
                Text("提词窗 · 拖动移动 · 双指缩放")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(StudioTheme.sand)
                    .lineLimit(1)
                Spacer(minLength: 4)
                PrompterPauseChip(engine: engine)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.4))
            .contentShape(Rectangle())
            .gesture(windowDragGesture)

            PrompterTextRepresentable(
                engine: engine,
                settings: settings,
                focalRatio: 0.35,
                onTap: { withAnimation(.easeInOut(duration: 0.2)) { hideControls.toggle() } },
                onDoubleTap: { engine.togglePause() },
                onPinch: nil
            )
        }
        .frame(width: windowSize.width, height: windowSize.height, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(settings.panelOpacity))
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(StudioTheme.hairline, lineWidth: 1)
        )
        .position(x: windowOrigin.x + windowSize.width / 2, y: windowOrigin.y + windowSize.height / 2)
        .simultaneousGesture(windowMagnifyGesture)
    }

    private var windowDragGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if dragStartOrigin == nil { dragStartOrigin = windowOrigin }
                guard let start = dragStartOrigin else { return }
                windowOrigin = clampedOrigin(
                    CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height)
                )
            }
            .onEnded { _ in
                dragStartOrigin = nil
            }
    }

    private var windowMagnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchStartSize == nil { pinchStartSize = windowSize }
                guard let start = pinchStartSize else { return }
                let scale = CGFloat(value.magnification)
                let newWidth = min(max(screenSize.width - 16, 180), max(180, start.width * scale))
                let newHeight = min(screenSize.height * 0.7, max(160, start.height * scale))
                windowSize = CGSize(width: newWidth, height: newHeight)
            }
            .onEnded { _ in
                pinchStartSize = nil
                windowOrigin = clampedOrigin(windowOrigin)
            }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 8) {
            StudioIconButton(title: "返回", systemImage: "chevron.left") { dismiss() }

            VStack(alignment: .leading, spacing: 2) {
                Text(script.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(StudioTheme.ivory)
                    .lineLimit(1)
                if isRecording {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(StudioTheme.crimson)
                            .frame(width: 7, height: 7)
                        Text(DurationFormatting.clock(seconds: recordSeconds))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                        Text("录制中 · 成片不含提词")
                            .font(.system(size: 10))
                            .foregroundStyle(StudioTheme.sand)
                    }
                } else {
                    Text("竖屏录制 · 成片不含提词")
                        .font(.system(size: 10))
                        .foregroundStyle(StudioTheme.sand)
                }
            }

            Spacer(minLength: 4)

            StudioIconButton(
                title: "翻转",
                systemImage: "arrow.triangle.2.circlepath.camera",
                disabled: isRecording || countdown != nil
            ) {
                camera.switchCamera()
            }

            Menu {
                Picker("清晰度", selection: qualityBinding) {
                    ForEach(CameraManager.VideoQuality.allCases) { quality in
                        Text(quality.rawValue).tag(quality)
                    }
                }
                .disabled(isRecording)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "video.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text(camera.videoQuality.rawValue)
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(StudioTheme.ivory)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(StudioTheme.card.opacity(0.78), in: Capsule())
                .overlay(Capsule().strokeBorder(StudioTheme.hairline, lineWidth: 1))
            }
            .disabled(isRecording)
        }
        .padding(.horizontal, 12)
        .padding(.top, safeTop + 6)
    }

    // MARK: - 底部控制坞

    private var bottomDock: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                dockTool("美颜", camera.beauty.enabled ? "sparkles" : "face.smiling", highlighted: activePanel == .beauty) {
                    togglePanel(.beauty)
                }
                dockTool("提词设置", "textformat.size", highlighted: activePanel == .display) {
                    togglePanel(.display)
                }
                dockTool("拍摄设置", "camera.filters", highlighted: activePanel == .camera) {
                    togglePanel(.camera)
                }
                dockTool(engine.isPaused ? "继续提词" : "暂停提词", engine.isPaused ? "play.fill" : "pause.fill") {
                    engine.togglePause()
                }
                dockTool("回开头", "arrow.counterclockwise") {
                    engine.resetToStart()
                }
            }

            if showExposureSlider {
                exposureSlider
                    .transition(.opacity)
            }

            PrompterProgressRow(engine: engine, trailingText: "")

            if settings.showDiagnostics, engine.mode == .follow {
                SpeechDiagnosticsBar(
                    follow: engine.follow,
                    diagnostics: engine.follow.diagnostics,
                    currentSentence: engine.currentSentenceIndex,
                    sentenceCount: engine.sentenceCount,
                    onRetry: { engine.retryFollow() }
                )
            }

            shutterButton

            Text("点画面任意处对焦；横屏拍摄请用「悬浮到原相机」")
                .font(.system(size: 10))
                .foregroundStyle(StudioTheme.sand)
                .frame(maxWidth: .infinity)
        }
        .padding(14)
        .studioPanel(cornerRadius: 24)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private var exposureSlider: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.min.fill")
                .font(.system(size: 13))
                .foregroundStyle(StudioTheme.sand)
            Slider(value: $exposureBias, in: -2...2, step: 0.1)
                .tint(StudioTheme.ivory)
                .onChange(of: exposureBias) { _, newValue in
                    camera.setExposureBias(Float(newValue))
                }
            Text(String(format: "%+.1f", exposureBias))
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(StudioTheme.ivory)
                .frame(width: 42)
            Button {
                exposureBias = 0
                camera.setExposureBias(0)
            } label: {
                Text("归零")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.coral)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.35), in: Capsule())
    }

    private func dockTool(_ title: String, _ icon: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(highlighted ? StudioTheme.coral : StudioTheme.ivory)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(highlighted ? StudioTheme.coral.opacity(0.16) : StudioTheme.cardElevated.opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(highlighted ? StudioTheme.coral.opacity(0.5) : StudioTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var shutterButton: some View {
        Button {
            toggleRecording()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                        .frame(width: 28, height: 28)
                    if isRecording {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white)
                            .frame(width: 12, height: 12)
                    } else if countdown != nil {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 18, height: 18)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(isRecording ? "停止录像" : (countdown != nil ? "取消倒计时" : "开始录像"))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                    Text(shutterSubtitle)
                        .font(.system(size: 11))
                        .opacity(0.85)
                        .lineLimit(1)
                }
                Spacer()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                isRecording || countdown != nil
                    ? AnyShapeStyle(StudioTheme.recordGradient)
                    : AnyShapeStyle(StudioTheme.coralGradient),
                in: Capsule()
            )
            .shadow(
                color: (isRecording ? StudioTheme.crimson : StudioTheme.coral).opacity(0.42),
                radius: 12, x: 0, y: 5
            )
        }
        .buttonStyle(.plain)
    }

    private var shutterSubtitle: String {
        if isRecording { return "录完自动保存到相册" }
        if settings.countdownSeconds > 0 { return "\(settings.countdownSeconds) 秒倒计时 · 保存到相册" }
        return "保存到相册 · 成片不含提词"
    }

    // MARK: - 倒计时 / 保存提示

    private func countdownOverlay(_ value: Int) -> some View {
        ZStack {
            Circle()
                .fill(StudioTheme.canvas.opacity(0.55))
                .frame(width: 170, height: 170)
            Circle()
                .strokeBorder(StudioTheme.coralGradient, lineWidth: 5)
                .frame(width: 170, height: 170)
            VStack(spacing: 4) {
                Text("\(value)")
                    .font(.system(size: 92, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text("准备开始")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioTheme.coral)
            }
        }
        .shadow(color: StudioTheme.coral.opacity(0.35), radius: 24)
        .allowsHitTesting(false)
    }

    private var savedToast: some View {
        VStack {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(StudioTheme.coral)
                Text("视频已保存到相册")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(StudioTheme.ivory)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .studioPanel(cornerRadius: 24)
            .padding(.top, safeTop + 60)
            Spacer()
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
        .allowsHitTesting(false)
    }

    // MARK: - 设置面板（美颜 / 提词设置 / 拍摄设置）

    private func togglePanel(_ panel: Panel) {
        withAnimation(.easeInOut(duration: 0.2)) {
            activePanel = activePanel == panel ? nil : panel
        }
    }

    private var panelTitle: String {
        switch activePanel {
        case .beauty: return "美颜调节"
        case .display: return "提词显示设置"
        case .camera: return "拍摄设置"
        case nil: return ""
        }
    }

    private func panelOverlay(_ panel: Panel) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { activePanel = nil }
                }
            VStack(spacing: 12) {
                HStack {
                    Text(panelTitle)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(StudioTheme.ivory)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { activePanel = nil }
                    } label: {
                        Text("完成")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(StudioTheme.coralGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                switch panel {
                case .beauty:
                    beautyContent
                case .display:
                    displayContent
                case .camera:
                    cameraContent
                }
            }
            .padding(16)
            .studioPanel(cornerRadius: 24)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var beautyContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioToggleRow(title: "美颜开关", subtitle: "预览和成片一起生效；关掉就是原画", isOn: $camera.beauty.enabled)
            StudioSliderRow(
                title: "总强度",
                valueText: "\(Int(camera.beauty.intensity * 100))%",
                value: Binding(
                    get: { Double(camera.beauty.intensity) },
                    set: { camera.beauty.intensity = Float($0); settings.beautyIntensity = $0 }
                ),
                range: 0...1,
                step: 0.05,
                disabled: !camera.beauty.enabled
            )
            StudioSliderRow(
                title: "磨皮",
                valueText: "\(Int(camera.beauty.smoothing * 100))%",
                value: Binding(
                    get: { Double(camera.beauty.smoothing) },
                    set: { camera.beauty.smoothing = Float($0) }
                ),
                range: 0...1,
                step: 0.05,
                disabled: !camera.beauty.enabled
            )
            StudioSliderRow(
                title: "美白 / 提亮",
                valueText: "\(Int(camera.beauty.brightening * 100))%",
                value: Binding(
                    get: { Double(camera.beauty.brightening) },
                    set: { camera.beauty.brightening = Float($0) }
                ),
                range: 0...1,
                step: 0.05,
                disabled: !camera.beauty.enabled
            )
            Text("只用 iOS 自带 CoreImage：轻微磨皮 + 提亮，不夸张、不变形。只在 App 内拍摄生效，原相机模式用原相机自身效果。")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.sand)
        }
    }

    private var displayContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioSliderRow(title: "字号", valueText: "\(Int(settings.fontSize)) pt", value: $settings.fontSize, range: 24...80)
            StudioSliderRow(title: "行距", valueText: "\(Int(settings.lineSpacing * 100))%", value: $settings.lineSpacing, range: 0...1.2, step: 0.05)
            StudioSliderRow(title: "字距", valueText: "\(Int(settings.letterSpacing)) pt", value: $settings.letterSpacing, range: 0...12)
            StudioSliderRow(title: "提词窗背景不透明度", valueText: "\(Int(settings.panelOpacity * 100))%", value: $settings.panelOpacity, range: 0...1, step: 0.05)
            StudioPickerRow(title: "文字颜色", options: PromptTextColor.allCases, label: { $0.title }, selection: $settings.textColor)
            StudioToggleRow(title: "已读字变暗", isOn: $settings.dimRead)
            StudioToggleRow(title: "文字镜像", subtitle: "文字左右翻转，配合物理提词器", isOn: $settings.mirrorText)
            StudioToggleRow(title: "双击暂停 / 继续", isOn: $settings.doubleTapPause)
        }
    }

    private var cameraContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioPickerRow(title: "清晰度", options: CameraManager.VideoQuality.allCases, label: { $0.rawValue }, selection: qualityBinding)
            StudioPickerRow(title: "倒计时", options: [0, 3, 5, 10], label: { $0 == 0 ? "关" : "\($0) 秒" }, selection: $settings.countdownSeconds)
            StudioToggleRow(
                title: "镜头镜像",
                subtitle: "预览和成片一起左右翻转",
                isOn: Binding(
                    get: { camera.mirrorMode },
                    set: { camera.mirrorMode = $0; settings.cameraMirror = $0 }
                )
            )
            StudioPickerRow(title: "提词模式", options: PrompterEngine.Mode.allCases, label: { $0.rawValue }, selection: modeBinding)
            if engine.mode == .uniform {
                StudioSliderRow(
                    title: "匀速速度",
                    valueText: "\(Int(settings.uniformCharsPerMinute)) 字/分",
                    value: $settings.uniformCharsPerMinute,
                    range: AppSettings.speedRange,
                    step: 5
                )
            }
            StudioToggleRow(title: "显示跟读诊断信息", isOn: $settings.showDiagnostics)
            Text("录制为竖屏 1080p / 4K，成片不含提词文字。横屏拍摄请返回首页选择「悬浮到原相机」。")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.sand)
        }
    }

    // MARK: - 录像控制

    private func toggleRecording() {
        if isRecording {
            camera.stopRecording()
            isRecording = false
            stopRecordTimer()
            return
        }
        if countdown != nil {
            countdownTask?.cancel()
            countdownTask = nil
            countdown = nil
            engine.setCountdownPaused(false)
            return
        }

        let seconds = settings.countdownSeconds
        engine.setCountdownPaused(true)
        withAnimation(.easeInOut(duration: 0.2)) { activePanel = nil }

        guard seconds > 0 else {
            beginRecording()
            return
        }
        countdownTask = Task { @MainActor in
            var remaining = seconds
            while remaining > 0 {
                countdown = remaining
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                remaining -= 1
            }
            countdown = nil
            countdownTask = nil
            beginRecording()
        }
    }

    private func beginRecording() {
        engine.setCountdownPaused(false)
        camera.startRecording()
        isRecording = true
        recordSeconds = 0
        startRecordTimer()
    }

    private func startRecordTimer() {
        stopRecordTimer()
        let timer = Timer(timeInterval: 1.0, repeats: true) { _ in
            recordSeconds += 1
        }
        RunLoop.main.add(timer, forMode: .common)
        recordTimer = timer
    }

    private func stopRecordTimer() {
        recordTimer?.invalidate()
        recordTimer = nil
    }
}
