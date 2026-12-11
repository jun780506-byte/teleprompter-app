import AVFoundation
import SwiftUI

// MARK: - 录制页：暖光摄影棚提词台（Run 56 全新改版）
//
// 结构：
//   底层：美颜后全屏 9:16 相机预览（CameraPreviewView，不留黑边）
//   上层：SwiftUI 悬浮提词与摄影棚控制坞（不进 AVAssetWriter，成片完全无提词）
//   强调色：珊瑚朱红（StudioTheme.coral），绝不使用黄色或旧薄荷绿；提词字永远纯白。

struct RecorderView: View {
    let script: Script

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraManager()
    @StateObject private var follow = SpeechFollowManager()

    // 提词设置
    @State private var fontSize: Double = 36
    @State private var scrollSpeed: Double = 1.0        // 匀速倍率 0.5x ~ 2x
    @State private var backgroundOpacity: Double = 0.35
    @State private var mirrorMode = true
    @State private var followMode = true                // 默认智能跟读
    @State private var showSettings = false
    @State private var showBeauty = false

    // 状态
    @State private var currentIndex = 0
    @State private var isPaused = false
    @State private var countdown: Int? = nil
    @State private var countdownTask: Task<Void, Never>? = nil
    @State private var isRecording = false
    @State private var showSavedToast = false
    @State private var uniformTimer: Timer?

    private var sentences: [String] { script.sentences }

    var body: some View {
        ZStack {
            // 1) 美颜后的相机预览（全屏 9:16 铺满，上下无黑边）
            CameraPreviewView(camera: camera)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()

            // 2) 提词与摄影棚浮层（只显示，绝不进成片）
            VStack(spacing: 8) {
                topStudioBar

                // 跟读诊断区（独立子视图观察 diagnostics，避免高频触发全页重绘）
                if followMode {
                    SpeechDiagnosticsBar(
                        follow: follow,
                        diagnostics: follow.diagnostics,
                        currentIndex: currentIndex,
                        sentenceCount: sentences.count,
                        onRetry: {
                            stopUniformTimer()
                            isPaused = false
                            follow.retryFollowing()
                            currentIndex = follow.currentSentenceIndex
                        }
                    )
                    .padding(.horizontal, 12)
                }

                // 提词滚动区
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(Array(sentences.enumerated()), id: \.offset) { index, sentence in
                                let mode: SentenceRowView.HighlightMode = {
                                    if index > currentIndex { return .unread }
                                    if index < currentIndex { return .read }
                                    return .active(readCount: follow.currentCharIndex)
                                }()
                                SentenceRowView(
                                    sentence: sentence,
                                    mode: mode,
                                    fontSize: fontSize,
                                    accentColor: StudioTheme.coral
                                )
                                .equatable()
                                .id(index)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 100)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.black.opacity(backgroundOpacity))
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.horizontal, 10)
                    .onChange(of: currentIndex) { _, newValue in
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                    .onChange(of: follow.currentSentenceIndex) { _, newValue in
                        if followMode, !isPaused {
                            currentIndex = min(newValue, max(sentences.count - 1, 0))
                        }
                    }
                    .onChange(of: follow.isListening) { _, newValue in
                        if followMode, isRecording, !newValue, !isPaused {
                            startUniformTimerIfNeeded()
                        }
                    }
                }

                // 底部摄影棚控制坞
                bottomControlDock
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            if showBeauty {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .onTapGesture { showBeauty = false }
                VStack {
                    Spacer()
                    beautyPanel
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if showSettings {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .onTapGesture { showSettings = false }
                VStack {
                    Spacer()
                    settingsPanel
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let countdown {
                countdownOverlay(countdown)
            }

            if showSavedToast {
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
                    .padding(.top, 70)
                    Spacer()
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.2), value: showBeauty)
        .animation(.easeInOut(duration: 0.2), value: showSettings)
        .onAppear {
            mirrorMode = (camera.currentPosition == .front)
            camera.mirrorMode = mirrorMode
            // 全程由 CameraManager 的 AVCaptureAudioDataOutput 喂给跟读：
            // 预览和录像使用同一条音频流，开录/停录不再抢麦或中断识别任务。
            camera.onAudioSampleBuffer = { [weak follow] sample in
                follow?.feedAudioSampleBuffer(sample)
            }
            camera.onAudioBuffer = { [weak follow] buffer in
                follow?.feedAudioBuffer(buffer)
            }
            camera.checkPermissionAndStart()
            if followMode {
                follow.startFollowing(sentences: sentences)
            } else {
                startUniformTimerIfNeeded()
            }
        }
        .onDisappear {
            countdownTask?.cancel()
            countdownTask = nil
            stopUniformTimer()
            camera.onAudioSampleBuffer = nil
            camera.onAudioBuffer = nil
            follow.stopFollowing()
            if camera.isRecording { camera.stopRecording() }
            camera.stopSession()
        }
        .onChange(of: camera.currentPosition) { _, newValue in
            mirrorMode = (newValue == .front)
            camera.mirrorMode = mirrorMode
        }
        .onChange(of: camera.videoQuality) { _, newValue in
            camera.setQuality(newValue)
        }
        .onChange(of: mirrorMode) { _, newValue in
            camera.mirrorMode = newValue
        }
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
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(StudioTheme.crimson.opacity(0.92), in: Capsule())
                .foregroundStyle(.white)
                .padding(.top, 56)
                .padding(.horizontal, 16)
                .onTapGesture { camera.errorMessage = nil }
            }
        }
    }

    // MARK: - 顶部状态栏

    private var topStudioBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(StudioTheme.ivory)
                    .frame(width: 34, height: 34)
                    .background(StudioTheme.card.opacity(0.75), in: Circle())
                    .overlay(Circle().strokeBorder(StudioTheme.hairline, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(script.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioTheme.ivory)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Label(followMode ? "智能跟读" : "匀速滚动", systemImage: followMode ? "waveform" : "speedometer")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(StudioTheme.coral)
                    Text("·")
                        .foregroundStyle(StudioTheme.sand)
                    Text("\(min(currentIndex + 1, max(sentences.count, 1)))/\(sentences.count) 句")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(StudioTheme.sand)
                }
            }

            Spacer(minLength: 4)

            if camera.isRecording {
                HStack(spacing: 5) {
                    Circle()
                        .fill(StudioTheme.crimson)
                        .frame(width: 7, height: 7)
                    Text("录制中")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(StudioTheme.crimson.opacity(0.32), in: Capsule())
                .overlay(Capsule().strokeBorder(StudioTheme.crimson.opacity(0.7), lineWidth: 1))
            }

            Button {
                camera.switchCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isRecording ? StudioTheme.sand.opacity(0.45) : StudioTheme.ivory)
                    .frame(width: 34, height: 34)
                    .background(StudioTheme.card.opacity(0.75), in: Circle())
                    .overlay(Circle().strokeBorder(StudioTheme.hairline, lineWidth: 1))
            }
            .disabled(isRecording)

            Menu {
                Button("前置摄像头") {
                    if camera.currentPosition != .front { camera.switchCamera() }
                }
                .disabled(isRecording)
                Button("后置摄像头") {
                    if camera.currentPosition != .back { camera.switchCamera() }
                }
                .disabled(isRecording)
                Picker("清晰度", selection: $camera.videoQuality) {
                    ForEach(CameraManager.VideoQuality.allCases) { quality in
                        Text(quality.rawValue).tag(quality)
                    }
                }
                .disabled(isRecording)
            } label: {
                Text(camera.videoQuality.rawValue)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(isRecording ? StudioTheme.sand.opacity(0.45) : StudioTheme.ivory)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(StudioTheme.card.opacity(0.75), in: Capsule())
                    .overlay(Capsule().strokeBorder(StudioTheme.hairline, lineWidth: 1))
            }
            .disabled(isRecording)
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    // MARK: - 底部摄影棚控制坞

    private var bottomControlDock: some View {
        let progress = Double(min(max(currentIndex, 0) + 1, max(sentences.count, 1))) / Double(max(sentences.count, 1))

        return VStack(spacing: 12) {
            // 细长珊瑚进度条
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(StudioTheme.coralGradient)
                        .frame(width: max(8, geo.size.width * progress))
                        .animation(.easeOut(duration: 0.25), value: progress)
                }
            }
            .frame(height: 4)

            // 辅助功能按钮行
            HStack(spacing: 10) {
                dockToolButton(
                    title: isPaused ? "继续" : "暂停",
                    systemImage: isPaused ? "play.fill" : "pause.fill",
                    isHighlighted: isPaused
                ) {
                    isPaused.toggle()
                    follow.setUserPaused(isPaused)
                    if isPaused {
                        stopUniformTimer()
                    } else if !followMode || !follow.isListening {
                        startUniformTimerIfNeeded()
                    }
                }

                dockToolButton(
                    title: "回开头",
                    systemImage: "arrow.counterclockwise",
                    isHighlighted: false
                ) {
                    currentIndex = 0
                    follow.resetToStart()
                    if (!followMode || !follow.isListening), !isPaused {
                        startUniformTimerIfNeeded()
                    }
                }

                dockToolButton(
                    title: "美颜",
                    systemImage: camera.beauty.enabled ? "sparkles" : "face.smiling",
                    isHighlighted: camera.beauty.enabled || showBeauty
                ) {
                    showSettings = false
                    showBeauty.toggle()
                }

                dockToolButton(
                    title: "设置",
                    systemImage: "slider.horizontal.3",
                    isHighlighted: showSettings
                ) {
                    showBeauty = false
                    showSettings.toggle()
                }
            }

            // 主录制快门按钮
            Button {
                toggleRecording()
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.85), lineWidth: 2)
                            .frame(width: 24, height: 24)
                        if isRecording {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(Color.white)
                                .frame(width: 10, height: 10)
                        } else if countdown != nil {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        } else {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 14, height: 14)
                        }
                    }

                    Text(isRecording ? "停止录像" : (countdown != nil ? "取消倒计时" : "开始录像"))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    Capsule()
                        .fill(isRecording || countdown != nil ? AnyShapeStyle(StudioTheme.recordGradient) : AnyShapeStyle(StudioTheme.coralGradient))
                )
                .shadow(
                    color: (isRecording ? StudioTheme.crimson : StudioTheme.coral).opacity(0.42),
                    radius: 12, x: 0, y: 5
                )
            }
        }
        .padding(14)
        .studioPanel(cornerRadius: 24)
    }

    private func dockToolButton(
        title: String,
        systemImage: String,
        isHighlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(isHighlighted ? StudioTheme.coral : StudioTheme.ivory)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isHighlighted ? StudioTheme.coral.opacity(0.16) : StudioTheme.cardElevated.opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isHighlighted ? StudioTheme.coral.opacity(0.5) : StudioTheme.hairline, lineWidth: 1)
            )
        }
    }

    // MARK: - 美颜面板

    private var beautyPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("美颜调节", systemImage: "sparkles")
                    .font(.headline)
                    .foregroundStyle(StudioTheme.ivory)
                Spacer()
                Button("完成") { showBeauty = false }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(StudioTheme.coral)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(StudioTheme.coral.opacity(0.16), in: Capsule())
            }

            Toggle(isOn: $camera.beauty.enabled) {
                Text("美颜开关（一键关）")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(StudioTheme.ivory)
            }
            .tint(StudioTheme.coral)

            sliderRow(
                title: "总强度（默认 40%）",
                valueText: "\(Int(camera.beauty.intensity * 100))%",
                value: $camera.beauty.intensity,
                range: 0...1,
                step: 0.01,
                disabled: !camera.beauty.enabled
            )

            sliderRow(
                title: "磨皮",
                valueText: "\(Int(camera.beauty.smoothing * 100))%",
                value: $camera.beauty.smoothing,
                range: 0...1,
                step: 0.01,
                disabled: !camera.beauty.enabled
            )

            sliderRow(
                title: "美白 / 提亮",
                valueText: "\(Int(camera.beauty.brightening * 100))%",
                value: $camera.beauty.brightening,
                range: 0...1,
                step: 0.01,
                disabled: !camera.beauty.enabled
            )

            Text("只用 iOS 自带 CoreImage，不用收费 SDK。预览里看到的效果就是录出来的效果；关掉开关则完全不处理，画质和原相机一致。")
                .font(.caption)
                .foregroundStyle(StudioTheme.sand)
        }
        .padding(18)
        .studioPanel(cornerRadius: 24)
        .padding(.horizontal, 12)
        .padding(.bottom, 16)
    }

    // MARK: - 设置面板

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("提词台设置", systemImage: "slider.horizontal.3")
                    .font(.headline)
                    .foregroundStyle(StudioTheme.ivory)
                Spacer()
                Button("完成") { showSettings = false }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(StudioTheme.coral)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(StudioTheme.coral.opacity(0.16), in: Capsule())
            }

            Toggle(isOn: $followMode) {
                Text("智能跟读（默认开）")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(StudioTheme.ivory)
            }
            .tint(StudioTheme.coral)
            .onChange(of: followMode) { _, newValue in
                if newValue {
                    stopUniformTimer()
                    follow.startFollowing(sentences: sentences)
                } else {
                    follow.stopFollowing()
                    startUniformTimerIfNeeded()
                }
            }

            sliderRow(
                title: "提词字号",
                valueText: "\(Int(fontSize))pt",
                value: $fontSize,
                range: 24...72,
                step: 1,
                disabled: false
            )

            sliderRow(
                title: "匀速倍率（跟读失败时启用）",
                valueText: String(format: "%.1fx", scrollSpeed),
                value: $scrollSpeed,
                range: 0.5...2.0,
                step: 0.1,
                disabled: false
            )

            sliderRow(
                title: "提词背景不透明度",
                valueText: "\(Int(backgroundOpacity * 100))%",
                value: $backgroundOpacity,
                range: 0...1.0,
                step: 0.05,
                disabled: false
            )

            Toggle(isOn: $mirrorMode) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("镜像（预览和成片一起翻）")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(StudioTheme.ivory)
                    Text("所见即所得，提词文字永远正着读")
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.sand)
                }
            }
            .tint(StudioTheme.coral)

            if !follow.statusMessage.isEmpty {
                Text(follow.statusMessage)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.sand)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.cardElevated.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(18)
        .studioPanel(cornerRadius: 24)
        .padding(.horizontal, 12)
        .padding(.bottom, 16)
    }

    private func sliderRow<T: BinaryFloatingPoint>(
        title: String,
        valueText: String,
        value: Binding<T>,
        range: ClosedRange<T>,
        step: T.Stride,
        disabled: Bool
    ) -> some View where T.Stride: BinaryFloatingPoint {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(StudioTheme.ivory.opacity(disabled ? 0.45 : 0.92))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(disabled ? StudioTheme.sand : StudioTheme.coral)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(StudioTheme.cardElevated, in: Capsule())
            }
            Slider(value: value, in: range, step: step)
                .tint(StudioTheme.coral)
                .disabled(disabled)
        }
    }

    // MARK: - 3-2-1 倒计时浮层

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
    }

    // MARK: - 录像控制

    private func toggleRecording() {
        if isRecording {
            camera.stopRecording()
            isRecording = false
            stopUniformTimer()
            return
        }
        // 如果正在倒计时中再次点击，取消倒计时
        if countdown != nil {
            countdownTask?.cancel()
            countdownTask = nil
            countdown = nil
            follow.setCountdownPaused(false)
            return
        }

        stopUniformTimer()
        isPaused = false
        follow.setUserPaused(false)
        currentIndex = 0
        follow.resetToStart()
        follow.setCountdownPaused(true)

        countdownTask = Task { @MainActor in
            countdown = 3
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            countdown = 2
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            countdown = 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }

            countdown = nil
            countdownTask = nil
            follow.setCountdownPaused(false)
            camera.startRecording()
            isRecording = true

            if !followMode || !follow.isListening {
                startUniformTimerIfNeeded()
            }
        }
    }

    // MARK: - 匀速滚动（跟读失败或手动关闭时的回落）

    private func startUniformTimerIfNeeded() {
        stopUniformTimer()
        guard !sentences.isEmpty, !isPaused else { return }
        scheduleNextSentence()
    }

    private func scheduleNextSentence() {
        guard !isPaused, currentIndex < sentences.count else { return }
        let sentence = sentences[currentIndex]
        let measuredWPM = min(270.0, max(90.0, follow.measuredWordsPerMinute))
        let charsPerSecond = measuredWPM / 60.0 * scrollSpeed
        let seconds = max(1.0, Double(sentence.count) / charsPerSecond)
        uniformTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            guard !isPaused else { return }
            if currentIndex < sentences.count - 1 {
                currentIndex += 1
                scheduleNextSentence()
            }
        }
    }

    private func stopUniformTimer() {
        uniformTimer?.invalidate()
        uniformTimer = nil
    }
}

// MARK: - 独立诊断栏视图（隔离高频刷新，避免整页重建）

private struct SpeechDiagnosticsBar: View {
    @ObservedObject var follow: SpeechFollowManager
    @ObservedObject var diagnostics: SpeechDiagnostics
    let currentIndex: Int
    let sentenceCount: Int
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(follow.isListening ? StudioTheme.coral : StudioTheme.crimson)
                    .frame(width: 7, height: 7)
                Text("跟读：\(follow.followState)")
                    .fontWeight(.semibold)
                    .foregroundStyle(follow.isListening ? StudioTheme.ivory : StudioTheme.crimson)
                Text("第\(min(currentIndex + 1, max(sentenceCount, 1)))句·\(follow.currentCharIndex)字")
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
                .fill(StudioTheme.card.opacity(0.78))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(StudioTheme.hairline, lineWidth: 1)
        )
    }
}

// MARK: - 单句高亮行（Equatable 隔离重绘，白字不变色 + 珊瑚朱红底块逐字高亮）

private struct SentenceRowView: View, Equatable {
    enum HighlightMode: Equatable {
        case unread
        case read
        case active(readCount: Int)
    }

    let sentence: String
    let mode: HighlightMode
    let fontSize: Double
    let accentColor: Color

    static func == (lhs: SentenceRowView, rhs: SentenceRowView) -> Bool {
        lhs.sentence == rhs.sentence
            && lhs.mode == rhs.mode
            && lhs.fontSize == rhs.fontSize
            && lhs.accentColor == rhs.accentColor
    }

    private var isActive: Bool {
        if case .active = mode { return true }
        return false
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if isActive {
                Capsule()
                    .fill(accentColor)
                    .frame(width: 3.5)
                    .padding(.vertical, 4)
            }
            renderedText
                .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.9), radius: 2.5, x: 0, y: 1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isActive ? Color.black.opacity(0.24) : Color.clear)
        )
    }

    private var renderedText: Text {
        switch mode {
        case .unread:
            return Text(sentence)
        case .read:
            var attr = AttributedString(sentence)
            attr.backgroundColor = accentColor.opacity(0.26)
            attr.foregroundColor = .white
            return Text(attr)
        case .active(let readCount):
            let parts = splitSentence(sentence, readOriginalCount: readCount)
            var readAttr = AttributedString(parts.read)
            readAttr.backgroundColor = accentColor.opacity(0.28)
            var currentAttr = AttributedString(parts.current)
            currentAttr.backgroundColor = accentColor.opacity(0.92)
            let unreadAttr = AttributedString(parts.unread)
            var attr = readAttr + currentAttr + unreadAttr
            attr.foregroundColor = .white
            return Text(attr)
        }
    }

    /// 按原始字符数切分“已读 / 正在读的字 / 未读”，跳过标点决定当前高亮字。
    private func splitSentence(_ sentence: String, readOriginalCount: Int) -> (read: String, current: String, unread: String) {
        let chars = Array(sentence)
        guard !chars.isEmpty else { return ("", "", "") }
        let readEnd = min(max(readOriginalCount, 0), chars.count)
        let read = String(chars[0..<readEnd])
        guard readEnd < chars.count else { return (read, "", "") }

        // 找到 readEnd 之后第一个非标点字符作为“正在读的那个字”（它前面的标点顺带一起亮）
        var currentCharPos = readEnd
        while currentCharPos < chars.count, TextNormalizer.isIgnored(chars[currentCharPos]) {
            currentCharPos += 1
        }
        guard currentCharPos < chars.count else {
            return (String(chars), "", "")
        }
        let current = String(chars[readEnd...currentCharPos])
        let unreadStart = currentCharPos + 1
        let unread = unreadStart < chars.count ? String(chars[unreadStart...]) : ""
        return (read, current, unread)
    }
}
