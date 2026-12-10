import AVFoundation
import SwiftUI

// MARK: - 录制页：相机预览（带美颜）+ 悬浮提词（不进成片）
//
// 布局：整屏是美颜后的相机预览；提词文字以黑底半透明条浮在预览上方，
// 是 SwiftUI 图层，不进 AVAssetWriter，所以录出来的视频里没有提词。
// 这就是本 App 替代“盖在原相机上”的正确做法：iOS 不允许任何 App 悬浮
// 盖在苹果原相机 App 上面，所以 App 内自己录像，画质用同一颗摄像头传感器，
// 1080p / 4K 可选，成片存到相册。

struct RecorderView: View {
    let script: Script

    @StateObject private var camera = CameraManager()
    @StateObject private var follow = SpeechFollowManager()

    // 提词设置
    @State private var fontSize: Double = 36
    @State private var scrollSpeed: Double = 1.0        // 匀速倍率 0.5x ~ 2x
    // 提词条背景不透明度 0...1，0 = 全透明，默认 0.35（半透明，看得见人又看得清字）
    @State private var backgroundOpacity: Double = 0.35
    // 镜像预览开关：所见即所得——开 = 预览翻、录出来的视频也翻；
    // 关 = 预览不翻、录出来也不翻。开关直接写给 CameraManager.mirrorMode，
    // 翻转只在 CameraManager 里做一次，预览和录像共用翻过的图。
    // 前摄默认开（和原相机自拍预览一致），后摄默认关；切换前后摄时
    // 按新摄像头重置为默认值。
    @State private var mirrorMode = true
    /// 全 App 统一的强调色：薄荷青绿。2026-12-10 真机反馈黄色太难看，
    /// 高亮、进度条、录像按钮、滑块全部换成这个色，全 App 不再用黄色。
    private let accentColor = Color(red: 0.16, green: 0.65, blue: 0.55)
    @State private var followMode = true                // 默认智能跟读
    @State private var showSettings = false
    @State private var showBeauty = false

    // 状态
    @State private var currentIndex = 0
    @State private var isPaused = false
    @State private var countdown: Int? = nil
    @State private var isRecording = false
    @State private var showSavedToast = false
    @State private var uniformTimer: Timer?

    private var sentences: [String] { script.sentences }

    var body: some View {
        ZStack {
            // 1) 美颜后的相机预览（全屏铺满，上下无黑边）
            // 帧给满整个屏幕：GeometryReader 不用也行，frame max 撑满即可；
            // 真正的全屏在 BeautyPreviewView.draw() 里按 aspectFill 裁剪，
            // 画面铺满 texture。提词和按钮是盖在上面的图层，不进成片。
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

                // 跟读诊断区（2026-12-10 真机返工：跟读悄悄停了用户看不出来，
                // 这次必须在界面上实时显示，截图回来就能看到底是哪一步停了。
                // 默认开，字小、不挡提词。）
                if followMode {
                    HStack(spacing: 6) {
                        Text("跟读：\(follow.followState)")
                            .foregroundStyle(follow.isListening ? accentColor : .red)
                        Text("第\(min(currentIndex + 1, max(sentences.count, 1)))句·\(follow.currentCharIndex)字")
                        Text("语速\(Int(follow.estimatedCharsPerSecond * 60))字/分")
                        Text("新识别\(Int(follow.secondsSinceNewText))秒前")
                        Text("重启\(follow.restartCount)次")
                        if !follow.lastStopReason.isEmpty {
                            Text("停：\(follow.lastStopReason)")
                                .foregroundStyle(.red)
                        }
                        Spacer()
                        Button("重试跟读") {
                            stopUniformTimer()
                            follow.retryFollowing()
                            currentIndex = follow.currentSentenceIndex
                        }
                        .foregroundStyle(accentColor)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.5))
                    Text("识别：\(String(follow.recognizedText.suffix(20)))")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.5))
                    // 诊断日志最新一行：每次识别回调的时间、generation、
                    // 音频来源、PTS、累计音频秒数、partial/final、识别文本
                    // 长度、匹配起点、置信度、confirmed/predicted/display、
                    // 估算语速。截图回来就能看到底是哪一步停了。
                    if !follow.diagnosticLine.isEmpty {
                        Text(follow.diagnosticLine)
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.5))
                    }
                }

                // 提词滚动区
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 18) {
                            ForEach(Array(sentences.enumerated()), id: \.offset) { index, sentence in
                                // 逐字高亮（2026-12-10 真机反馈：不要整句变颜色，黄色太难看）：
                                // 字体颜色全是白字不变，只给读到的字加高亮背景——
                                // 已读的字是很淡的薄荷绿，正在读的那个字是深一点
                                // 的薄荷青绿，没读到的字不高亮。全 App 不再用黄色。
                                highlightedSentence(sentence, index: index)
                                    .font(.system(size: fontSize, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .cornerRadius(8)
                                    .id(index)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 120)
                    }
                    .background(Color.black.opacity(backgroundOpacity))
                    // 注意：这里以前用横向翻转变换翻转提词文字，是 bug——
                    // 文字被翻成反字、人物却不动。提词文字永远不翻转，
                    // 镜像只由 CameraManager 在像素层面翻一次（预览和
                    // 录像共用翻过的图），这里不要再翻。
                    .onChange(of: currentIndex) { _, newValue in
                        // 滚动放平滑：0.8 秒缓动，跟着说话走，不跳
                        withAnimation(.easeInOut(duration: 0.8)) {
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                    .onChange(of: follow.currentSentenceIndex) { _, newValue in
                        if followMode, !isPaused {
                            currentIndex = min(newValue, max(sentences.count - 1, 0))
                        }
                    }
                    .onChange(of: follow.isListening) { _, newValue in
                        // 录像中跟读万一挂了（识别出错/断网），别让提词卡住：
                        // 立刻回落到按实测语速的匀速滚动，顶到录完为止
                        if followMode, isRecording, !newValue, !isPaused {
                            startUniformTimerIfNeeded()
                        }
                    }
                }

                Spacer()

                // 底部控制条：进度条 + 小按钮 + 录像主按钮。
                // 2026-12-10 真机反馈按钮压在脸上：下面垫一层从下往上
                // 渐淡的黑色，让控制条看起来是贴在画面底部的操作区，
                // 人脸别往这个区域靠（提词滚动区在上面）。
                VStack(spacing: 0) {
                    // 进度条
                    ProgressView(value: Double(max(currentIndex, 0) + 1),
                                 total: Double(max(sentences.count, 1)))
                        .tint(accentColor)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)

                    // 底部大按钮（单手操作）
                    HStack(spacing: 12) {
                        Button {
                            isPaused.toggle()
                            if isPaused { stopUniformTimer() } else { startUniformTimerIfNeeded() }
                        } label: {
                            Label(isPaused ? "继续" : "暂停", systemImage: isPaused ? "play.fill" : "pause.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)

                        Button {
                            currentIndex = 0
                            follow.resetToStart()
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

                    // 录制主按钮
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
                    .foregroundStyle(isRecording ? .white : .white)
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

            // 美颜面板（从底部弹出）
            if showBeauty {
                beautyPanel
            }
            // 设置面板
            if showSettings {
                settingsPanel
            }
            // 3-2-1 倒计时
            if let countdown {
                Text("\(countdown)")
                    .font(.system(size: 120, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(radius: 10)
            }
            // 保存提示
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
                    Button("前置摄像头") { if camera.currentPosition != .front { camera.switchCamera() } }
                    Button("后置摄像头") { if camera.currentPosition != .back { camera.switchCamera() } }
                    Picker("清晰度", selection: $camera.videoQuality) {
                        ForEach(CameraManager.VideoQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    .onChange(of: camera.videoQuality) { _, newValue in
                        camera.setQuality(newValue)
                    }
                } label: {
                    Image(systemName: "camera.fill")
                }
            }
        }
        .onAppear {
            // 前摄默认镜像开，后摄默认镜像关（和原相机一致）
            mirrorMode = (camera.currentPosition == .front)
            camera.mirrorMode = mirrorMode
            camera.checkPermissionAndStart()
            if followMode { follow.startFollowing(sentences: sentences) }
            else { startUniformTimerIfNeeded() }
        }
        .onDisappear {
            stopUniformTimer()
            follow.stopFollowing()
            if camera.isRecording { camera.stopRecording() }
            camera.stopSession()
        }
        // 切换前后摄时，镜像开关重置为新摄像头的默认值：
        // 前摄开（自拍预览镜像），后摄关（真实方向）
        .onChange(of: camera.currentPosition) { _, newValue in
            mirrorMode = (newValue == .front)
            camera.mirrorMode = mirrorMode
        }
        // 镜像开关一动，立刻同步给 CameraManager：预览和录像一起翻，
        // 所见即所得。以前开关只改了本地变量、没告诉 CameraManager，
        // 录像那边根本不知道——这也是镜像“怎么调都没用”的原因之一。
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

    // MARK: - 美颜面板：开关 + 总强度 0-100%（默认 50%）+ 磨皮/美白分项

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
                Text("总强度：\(Int(camera.beauty.intensity * 100))%（默认 50%）")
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
            Toggle("背景虚化（只模糊背景，人物保持清晰）", isOn: $camera.backgroundBlur.enabled)
            if camera.backgroundBlur.enabled {
                VStack(alignment: .leading, spacing: 4) {
                    Text("虚化强度：\(Int(camera.backgroundBlur.intensity * 100))%")
                    Slider(value: $camera.backgroundBlur.intensity, in: 0...1, step: 0.05)
                        .tint(accentColor)
                }
                Text("用人像分割做的近似虚化，不是真单反光学虚化，边缘可能有点毛边；虚化可能有点卡，关掉就好。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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

    // MARK: - 逐字高亮：白字不变，只给读到的字加高亮背景
    //
    // 已读的字：很淡的薄荷青绿（28%）；正在读的那个字：深一点的
    // 薄荷青绿（85%）；没读到的字：不高亮。字体颜色全是白字，不变色。
    // 位置来自 SpeechFollowManager.currentCharIndex（归一化字数，去标点），
    // 这里再按原句里的标点位置换算回原字，标点本身不计入字数、跟着前后字走。
    // 位置估不准时宁可少高亮几个字，也不要乱跳：readCount 超出句长就按整句算。

    private func highlightedSentence(_ sentence: String, index: Int) -> Text {
        // 未读的句：一个字都不亮，直接返回整句白字。
        // 之前 readCount=0 也会进 splitSentence，它把第一个实字当成
        // “正在读的那个字”返回，所以每句没读到的句首字都亮着
        // （“坚持不是靠意志力硬撑”的“坚”、“第三，别盯着结果…”的“满”
        // 都是这么亮的）。只有当前句才有“正在读的那个字”。
        if index > currentIndex {
            return Text(sentence)
        }
        let readCount: Int
        if index < currentIndex {
            readCount = Int.max  // 已经读过的句：整句都是已读高亮
        } else {
            readCount = follow.currentCharIndex
        }
        let parts = splitSentence(sentence, readNormalizedCount: readCount)
        // 用 AttributedString 拼三段（不能用 Text + Text：带背景的 Text
        // 拼不起来，而且 HStack 拼三段长句换行会断）。一段一个背景色，
        // 整句一个 Text，换行正常。
        var readAttr = AttributedString(parts.read)
        readAttr.backgroundColor = accentColor.opacity(0.28)
        var currentAttr = AttributedString(parts.current)
        currentAttr.backgroundColor = accentColor.opacity(0.85)
        let unreadAttr = AttributedString(parts.unread)
        var attr = readAttr + currentAttr + unreadAttr
        attr.foregroundColor = .white
        return Text(attr)
    }

    /// 把一句按“已读 / 正在读的那个字 / 未读”切成三段。
    /// readNormalizedCount 是归一化字数（去标点，和跟读管理器里的一致）。
    private func splitSentence(_ sentence: String, readNormalizedCount: Int) -> (read: String, current: String, unread: String) {
        let chars = Array(sentence)
        guard !chars.isEmpty else { return ("", "", "") }
        let punctuation = "，。！？、；：,.!?;: \n\t「」『』（）()《》\"'“”‘’·…—-"
        var countedIndices: [Int] = []
        for (i, ch) in chars.enumerated() where !punctuation.contains(ch) {
            countedIndices.append(i)
        }
        let total = countedIndices.count
        let readCount = min(max(readNormalizedCount, 0), total)
        var readEnd = 0
        if readCount > 0 { readEnd = countedIndices[readCount - 1] + 1 }
        let read = String(chars[0..<readEnd])
        guard readCount < total else { return (read, "", "") }
        // 正在读的那个字：readCount 之后第一个实字，它前面的标点也一起高亮
        let currentIndexInChars = countedIndices[readCount]
        let current = String(chars[readEnd...currentIndexInChars])
        let unreadStart = currentIndexInChars + 1
        let unread = unreadStart < chars.count ? String(chars[unreadStart...]) : ""
        return (read, current, unread)
    }

    // MARK: - 录像：跟读不断，录像时也按实际语速跟

    private func toggleRecording() {
        if isRecording {
            camera.stopRecording()
            // 断开录像音频流喂给跟读的通道
            camera.onAudioSampleBuffer = nil
            camera.onAudioBuffer = nil
            isRecording = false
            // 停录后提词也停住，别让匀速定时器继续往后滚
            stopUniformTimer()
            // 停录后恢复录像前的跟读（重新用麦克风），从当前句续上，
            // 不要从头来。走 retryFollowing：它会恢复句序号、句内字数
            // 和平滑位置三处，直接 startFollowing 只恢复句序号，
            // 平滑 tick 会把位置又拉回 0。
            if followMode {
                follow.stopFollowing()
                follow.currentSentenceIndex = min(currentIndex, max(sentences.count - 1, 0))
                follow.currentCharIndex = 0
                follow.retryFollowing()
            }
            return
        }
        // 录像前不停止跟读：倒计时结束、开录的同时，把跟读切到录像音频流
        // （录像的 AVCaptureAudioDataOutput 直接喂给语音识别，不用
        // AVAudioEngine 再抢麦克风，所以录像中跟读也能继续工作，
        // 说快它快、说慢它慢；以前是停跟读改固定 240 字/分钟匀速，
        // 所以老比他快一拍。）
        stopUniformTimer()
        currentIndex = 0
        follow.resetToStart()
        // 3-2-1 倒计时（用 Task + MainActor，避免 Timer 闭包改不到 @State 的问题）
        Task { @MainActor in
            countdown = 3
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            countdown = 2
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            countdown = 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            countdown = nil
            if followMode, follow.isListening {
                // 跟读已经在听：切到录像音频流，继续按实际语速跟。
                // CMSampleBuffer 直接喂识别（appendAudioSampleBuffer），
                // 不自己转 PCM——转 PCM 会丢 PTS、还容易搞错采样率/声道。
                // 非单声道时 CameraManager 会自动走 PCM 回落。
                camera.onAudioSampleBuffer = { [weak follow] sample in
                    follow?.feedAudioSampleBuffer(sample)
                }
                camera.onAudioBuffer = { [weak follow] buffer in
                    follow?.feedAudioBuffer(buffer)
                }
                follow.switchToExternalAudio()
            } else if followMode {
                // 跟读还没启动（授权还在走）：不切外部音频，也不让
                // 晚到的授权回调在录像中途启动引擎抢麦克风；
                // 录像中先按实测语速匀速走，停录后恢复正常跟读
                follow.setEngineSuspended(true)
            }
            camera.startRecording()
            isRecording = true
            // 只有跟读确实没在听（没权限/识别挂了）时，才回落到匀速，
            // 匀速用录像前测到的实际语速，不用固定 240 字/分钟
            if !followMode || !follow.isListening {
                startUniformTimerIfNeeded()
            }
        }
    }

    // MARK: - 匀速滚动（跟读失败时的回落）

    private func startUniformTimerIfNeeded() {
        stopUniformTimer()
        guard !sentences.isEmpty, !isPaused else { return }
        scheduleNextSentence()
    }

    private func scheduleNextSentence() {
        guard !isPaused, currentIndex < sentences.count else { return }
        let sentence = sentences[currentIndex]
        // 匀速回落的速度用实测语速，不用固定 240 字/分钟：
        // 跟读开始前按 240 算，录过一段后按测到的实际语速算，
        // 夹在 150~300 字/分钟之间，再乘速度倍率
        let measuredWPM = min(300.0, max(150.0, follow.measuredWordsPerMinute))
        let charsPerSecond = measuredWPM / 60.0 * scrollSpeed
        let seconds = max(1.0, Double(sentence.count) / charsPerSecond)
        uniformTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            guard !isPaused else { return }
            if currentIndex < sentences.count - 1 {
                currentIndex += 1
                follow.currentCharIndex = 0
                scheduleNextSentence()
            }
        }
    }

    private func stopUniformTimer() {
        uniformTimer?.invalidate()
        uniformTimer = nil
    }
}
