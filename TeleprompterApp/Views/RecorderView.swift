import AVFoundation
import SwiftUI

// MARK: - 录制页：相机预览（带美颜）+ 悬浮提词（不进成片）
//
// 布局：整屏是美颜后的相机预览；提词文字以半透明条浮在预览上方，
// 是 SwiftUI 图层，不进 AVAssetWriter，所以录出来的视频里没有提词。

struct RecorderView: View {
    let script: Script

    @StateObject private var camera = CameraManager()
    @StateObject private var follow = SpeechFollowManager()

    // 提词设置
    @State private var fontSize: Double = 36
    @State private var scrollSpeed: Double = 1.0        // 匀速倍率 0.5x ~ 2x
    @State private var backgroundOpacity: Double = 0.35
    @State private var mirrorMode = true
    /// 全 App 统一的强调色：薄荷青绿（白字不变色，只加高亮块）。
    private let accentColor = Color(red: 0.16, green: 0.65, blue: 0.55)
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

            // 2) 提词浮层（只显示，不录制）
            VStack(spacing: 0) {
                // 顶部状态条
                HStack {
                    Label(followMode ? "智能跟读" : "匀速滚动", systemImage: followMode ? "waveform" : "speedometer")
                    Spacer()
                    if camera.isRecording {
                        Label("录制中", systemImage: "record.circle.fill")
                            .foregroundStyle(.red)
                    }
                    Text("\(min(currentIndex + 1, max(sentences.count, 1)))/\(sentences.count)")
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.25))

                // 跟读诊断区（独立子视图观察 diagnostics，避免每 0.5 秒触发全页重绘）
                if followMode {
                    SpeechDiagnosticsBar(
                        follow: follow,
                        diagnostics: follow.diagnostics,
                        currentIndex: currentIndex,
                        sentenceCount: sentences.count,
                        accentColor: accentColor,
                        onRetry: {
                            stopUniformTimer()
                            follow.retryFollowing()
                            currentIndex = follow.currentSentenceIndex
                        }
                    )
                }

                // 提词滚动区
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 18) {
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
                                    accentColor: accentColor
                                )
                                .equatable()
                                .id(index)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 120)
                    }
                    .background(Color.black.opacity(backgroundOpacity))
                    .onChange(of: currentIndex) { _, newValue in
                        withAnimation(.easeInOut(duration: 0.45)) {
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

                Spacer()

                // 底部控制条
                VStack(spacing: 0) {
                    ProgressView(
                        value: Double(max(currentIndex, 0) + 1),
                        total: Double(max(sentences.count, 1))
                    )
                    .tint(accentColor)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                    HStack(spacing: 12) {
                        Button {
                            isPaused.toggle()
                            if isPaused {
                                stopUniformTimer()
                            } else if !followMode || !follow.isListening {
                                startUniformTimerIfNeeded()
                            }
                        } label: {
                            Label(isPaused ? "继续" : "暂停", systemImage: isPaused ? "play.fill" : "pause.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)

                        Button {
                            currentIndex = 0
                            follow.resetToStart()
                            if (!followMode || !follow.isListening), !isPaused {
                                startUniformTimerIfNeeded()
                            }
                        } label: {
                            Label("回开头", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)

                        Button {
                            showBeauty.toggle()
                        } label: {
                            Label("美颜", systemImage: camera.beauty.enabled ? "face.smiling.fill" : "face.smiling")
                        }
                        .buttonStyle(.bordered)
                        .tint(camera.beauty.enabled ? accentColor : .white)

                        Button {
                            showSettings.toggle()
                        } label: {
                            Label("设置", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                    Button {
                        toggleRecording()
                    } label: {
                        HStack {
                            Image(systemName: isRecording ? "stop.fill" : "video.fill")
                            Text(isRecording ? "停止录像" : "开始录像")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isRecording ? .red : accentColor)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
                }
                .background(
                    LinearGradient(
                        gradient: Gradient(colors: [Color.black.opacity(0.0), Color.black.opacity(0.55)]),
                        startPoint: .top, endPoint: .bottom
                    )
                )
            }

            if showBeauty {
                beautyPanel
            }
            if showSettings {
                settingsPanel
            }
            if let countdown {
                Text("\(countdown)")
                    .font(.system(size: 120, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(radius: 10)
            }
            if showSavedToast {
                Text("视频已保存到相册")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.8))
                    .foregroundStyle(.white)
                    .cornerRadius(20)
                    .offset(y: -120)
            }
        }
        .navigationTitle(script.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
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
                    Image(systemName: "camera.fill")
                }
            }
        }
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
                showSavedToast = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showSavedToast = false }
            }
        }
        .overlay(alignment: .top) {
            if let error = camera.errorMessage {
                Text(error)
                    .font(.footnote)
                    .padding(8)
                    .background(Color.red.opacity(0.85))
                    .foregroundStyle(.white)
                    .cornerRadius(8)
                    .padding(.top, 60)
                    .onTapGesture { camera.errorMessage = nil }
            }
        }
    }

    // MARK: - 美颜面板

    private var beautyPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("美颜").font(.headline)
                Spacer()
                Button("关闭面板") { showBeauty = false }
                    .font(.subheadline)
            }
            Toggle("美颜开关（一键关）", isOn: $camera.beauty.enabled)
            VStack(alignment: .leading, spacing: 4) {
                Text("总强度：\(Int(camera.beauty.intensity * 100))%（默认 40%）")
                Slider(value: $camera.beauty.intensity, in: 0...1, step: 0.01)
                    .tint(accentColor)
                    .disabled(!camera.beauty.enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("磨皮：\(Int(camera.beauty.smoothing * 100))%")
                Slider(value: $camera.beauty.smoothing, in: 0...1, step: 0.01)
                    .tint(accentColor)
                    .disabled(!camera.beauty.enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("美白 / 提亮：\(Int(camera.beauty.brightening * 100))%")
                Slider(value: $camera.beauty.brightening, in: 0...1, step: 0.01)
                    .tint(accentColor)
                    .disabled(!camera.beauty.enabled)
            }
            Text("只用 iOS 自带 CoreImage，不用收费 SDK。预览里看到的效果就是录出来的效果；关掉开关则完全不处理，画质和原相机一致。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(.systemBackground))
        .cornerRadius(16)
        .shadow(radius: 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 180)
    }

    // MARK: - 设置面板

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("提词设置").font(.headline)
                Spacer()
                Button("关闭") { showSettings = false }
                    .font(.subheadline)
            }
            Toggle("智能跟读（默认开）", isOn: $followMode)
                .onChange(of: followMode) { _, newValue in
                    if newValue {
                        stopUniformTimer()
                        follow.startFollowing(sentences: sentences)
                    } else {
                        follow.stopFollowing()
                        startUniformTimerIfNeeded()
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text("字号：\(Int(fontSize))")
                Slider(value: $fontSize, in: 24...72, step: 1)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("匀速：\(String(format: "%.1fx", scrollSpeed))（跟读失败时用这个速度）")
                Slider(value: $scrollSpeed, in: 0.5...2.0, step: 0.1)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("提词背景不透明度：\(Int(backgroundOpacity * 100))%（0%=全透明）")
                Slider(value: $backgroundOpacity, in: 0...1.0, step: 0.05)
            }
            Toggle("镜像（预览和录像一起翻，看到什么样、存下来就什么样；文字永远正着读）", isOn: $mirrorMode)
            if !follow.statusMessage.isEmpty {
                Text(follow.statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(.systemBackground))
        .cornerRadius(16)
        .shadow(radius: 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 180)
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
        let measuredWPM = min(330.0, max(120.0, follow.measuredWordsPerMinute))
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
    let accentColor: Color
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("跟读：\(follow.followState)")
                    .foregroundStyle(follow.isListening ? accentColor : .red)
                Text("第\(min(currentIndex + 1, max(sentenceCount, 1)))句·\(follow.currentCharIndex)字")
                Text("语速\(Int(diagnostics.estimatedCharsPerSecond * 60))字/分")
                Text("新识别\(Int(diagnostics.secondsSinceNewText))秒前")
                Text("重启\(diagnostics.restartCount)次")
                if !diagnostics.lastStopReason.isEmpty {
                    Text(diagnostics.lastStopReason)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
                Spacer()
                Button("重试", action: onRetry)
                    .foregroundStyle(accentColor)
            }
            .font(.system(size: 10))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.5))

            Text("识别：\(diagnostics.recognizedTail)")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.75))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.5))

            if !diagnostics.diagnosticLine.isEmpty {
                Text(diagnostics.diagnosticLine)
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.5))
            }
        }
    }
}

// MARK: - 单句高亮行（Equatable 隔离重绘，长文稿只刷新当前句）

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

    var body: some View {
        renderedText
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .cornerRadius(8)
    }

    private var renderedText: Text {
        switch mode {
        case .unread:
            return Text(sentence)
        case .read:
            var attr = AttributedString(sentence)
            attr.backgroundColor = accentColor.opacity(0.28)
            attr.foregroundColor = .white
            return Text(attr)
        case .active(let readCount):
            let parts = splitSentence(sentence, readOriginalCount: readCount)
            var readAttr = AttributedString(parts.read)
            readAttr.backgroundColor = accentColor.opacity(0.28)
            var currentAttr = AttributedString(parts.current)
            currentAttr.backgroundColor = accentColor.opacity(0.85)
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
