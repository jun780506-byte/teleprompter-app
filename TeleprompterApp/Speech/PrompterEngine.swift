import AVFoundation
import Foundation

// MARK: - 提词引擎（统一驱动“智能跟读”与“匀速滚动”）
//
// 职责：
// 1. 持有稿件索引 ScriptDocument 与句子列表，向界面提供统一的显示位置 position（全局归一化字符浮点位置）、
//    当前句号 currentSentenceIndex 与当前字号 currentCharIndex。
// 2. 跟读模式：由 SpeechFollowManager（内含 Run 57 的“停就停、不超前、2 字就跟”刹车逻辑）驱动；
//    识别失效（未授权 / 不可用 / 麦克风被原相机占用）时自动回落到匀速滚动，麦克风恢复后自动重启跟读。
// 3. 匀速模式：由 UniformScrollEngine 按 90~270 字/分线性推进。
// 4. 20Hz 主定时器（Timer，.common 模式；Info.plist 开启 audio 后台模式时后台也会触发），
//    把最新状态推给界面与画中画悬浮窗。
//
// 高频字段 position / currentCharIndex 不是 @Published：PrompterTextView 用 CADisplayLink 轮询读取，
// 避免 20Hz 触发整页 SwiftUI 重绘（长稿不卡顿）。

final class PrompterEngine: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case follow = "智能跟读"
        case uniform = "匀速滚动"

        var id: String { rawValue }
    }

    /// 麦克风来源：.microphone = 提词页 / 悬浮（AVAudioEngine 回落引擎）；
    /// .camera = App 内拍摄（相机 AVCaptureAudioDataOutput 直接喂识别，音频会话由 CameraManager 配置）
    enum AudioSource {
        case microphone
        case camera
    }

    // MARK: - 低频发布（驱动 SwiftUI 状态栏、按钮）

    @Published private(set) var mode: Mode = .follow
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false
    @Published private(set) var isFinished = false
    /// 跟读模式下识别失效、当前以匀速滚动代替
    @Published private(set) var fallbackActive = false
    @Published private(set) var isInterruptionActive = false
    @Published private(set) var currentSentenceIndex = 0
    /// 0 ~ 1，按 1% 取整后发布（避免每帧刷新）
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusMessage = ""
    /// 需要用户看到的提示（识别失败、麦克风被占用、恢复等）
    @Published private(set) var notice: String?

    // MARK: - 高频字段（非发布，供 UIKit 视图轮询）

    private(set) var position: Double = 0
    private(set) var currentCharIndex = 0
    private(set) var sentences: [String] = []
    private(set) var emphasizedFlags: [Bool] = []
    private(set) var script: Script?

    let follow = SpeechFollowManager()
    let pip = PiPTeleprompter()

    var audioSource: AudioSource = .microphone
    var sensitivity: Double = 1.0
    /// 匀速速度（字 / 分钟），90 ~ 270
    var charsPerMinute: Double = 180
    var pipConfig = PiPDisplayConfig()
    /// 设置提供者：由页面在 onAppear 注入，引擎每个 tick 自动同步设置（不必逐项 onChange）
    var settingsProvider: (() -> AppSettings)?

    private var document = ScriptDocument(sentences: [])
    private var uniform = UniformScrollEngine()
    private var timer: Timer?
    private var listeningGraceDeadline = Date()
    private var isManualScrolling = false
    private var documentHash = 0

    init() {
        pip.onPauseRequested = { [weak self] in self?.setPaused(true) }
        pip.onResumeRequested = { [weak self] in self?.setPaused(false) }
        pip.onStarted = { [weak self] in self?.updatePipState() }
        AudioSessionController.shared.onInterruptionBegan = { [weak self] in
            self?.handleInterruptionBegan()
        }
        AudioSessionController.shared.onInterruptionEnded = { [weak self] shouldResume in
            self?.handleInterruptionEnded(shouldResume: shouldResume)
        }
        AudioSessionController.shared.onRouteChange = { [weak self] reason in
            self?.handleRouteChange(reason)
        }
    }

    deinit {
        timer?.invalidate()
        timer = nil
    }

    var isEmpty: Bool { sentences.isEmpty }
    var sentenceCount: Int { sentences.count }
    var isPiPActive: Bool { pip.isActive }

    // MARK: - 稿件加载

    /// 同一篇稿件且正文没变时保留当前位置；否则重建索引并回到开头
    func loadIfNeeded(script newScript: Script) {
        if let current = script, current.id == newScript.id, !sentences.isEmpty {
            if documentHash == newScript.text.hashValue {
                script = newScript
                return
            }
        }
        rebuild(newScript)
    }

    func load(script newScript: Script) {
        rebuild(newScript)
    }

    private func rebuild(_ newScript: Script) {
        if pip.isActive { pip.stop() }
        if isRunning { stop() }
        let parsed = newScript.parsedSentences
        sentences = parsed.map { $0.text }
        emphasizedFlags = parsed.map { $0.isEmphasized }
        document = ScriptDocument(sentences: sentences)
        script = newScript
        documentHash = newScript.text.hashValue
        position = 0
        currentCharIndex = 0
        uniform.reset(to: 0)
        currentSentenceIndex = 0
        progress = 0
        isFinished = false
        fallbackActive = false
        isInterruptionActive = false
        notice = nil
        statusMessage = ""
    }

    func applySettings(_ settings: AppSettings) {
        sensitivity = settings.followSensitivity
        charsPerMinute = min(AppSettings.speedRange.upperBound, max(AppSettings.speedRange.lowerBound, settings.uniformCharsPerMinute))
        follow.sensitivity = sensitivity
        pipConfig.fontSize = settings.pipFontSize
        pipConfig.lineSpacing = settings.pipLineSpacing
        pipConfig.margin = settings.pipMargin
        pipConfig.backgroundOpacity = settings.pipBackgroundOpacity
        pipConfig.mirror = settings.pipMirror
        pipConfig.dimRead = settings.dimRead
        if mode == .uniform {
            uniform.setRate(charsPerSecond: charsPerMinute / 60.0)
        }
    }

    private func refreshSettings() {
        if let settings = settingsProvider?() {
            applySettings(settings)
        }
    }

    // MARK: - 启停

    func start(mode newMode: Mode? = nil) {
        guard !sentences.isEmpty else { return }
        refreshSettings()
        if let newMode { mode = newMode }
        if isFinished {
            position = 0
            currentCharIndex = 0
            uniform.reset(to: 0)
            isFinished = false
        }
        isRunning = true
        notice = nil
        if audioSource == .microphone {
            if let error = AudioSessionController.shared.activateForSpeech() {
                notice = error
            }
        }
        AudioSessionController.shared.startObserving()
        switch mode {
        case .follow:
            startFollow(from: Int(position))
        case .uniform:
            startUniform(from: position)
        }
        applyPauseState()
        startTimerIfNeeded()
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
        uniform.pause()
        follow.stopFollowing()
        fallbackActive = false
        isManualScrolling = false
        if !pip.isActive {
            if audioSource == .microphone {
                AudioSessionController.shared.deactivate()
            }
            AudioSessionController.shared.stopObserving()
        }
        statusMessage = ""
        updatePipState()
    }

    func switchMode(_ newMode: Mode) {
        guard newMode != mode else { return }
        mode = newMode
        guard isRunning else { return }
        notice = nil
        if newMode == .follow {
            uniform.pause()
            fallbackActive = false
            startFollow(from: Int(position))
        } else {
            follow.stopFollowing()
            fallbackActive = false
            startUniform(from: position)
        }
        applyPauseState()
    }

    /// 识别失效回落到匀速后，用户手动点“重试跟读”
    func retryFollow() {
        guard isRunning, mode == .follow else { return }
        if audioSource == .microphone {
            if let error = AudioSessionController.shared.activateForSpeech() {
                notice = error
                return
            }
        }
        uniform.pause()
        startFollow(from: Int(position))
        applyPauseState()
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        applyPauseState()
        updatePipState()
    }

    func togglePause() {
        setPaused(!isPaused)
    }

    func resetToStart() {
        jump(toGlobalPosition: 0)
    }

    func jumpToNextSentence() {
        jump(toSentence: min(currentSentenceIndex + 1, max(0, sentences.count - 1)))
    }

    func jumpToPreviousSentence() {
        jump(toSentence: max(0, currentSentenceIndex - 1))
    }

    /// 跳到某句（charIndex 为该句内原始字符下标，默认句首）。
    /// 跟读模式下会以新位置为锚点重启识别；回落状态或匀速模式下只改匀速位置。
    func jump(toSentence index: Int, charIndex: Int = 0) {
        guard sentences.indices.contains(index) else { return }
        jump(toGlobalPosition: document.globalPosition(sentenceIndex: index, originalCharIndex: charIndex))
    }

    func jump(toGlobalPosition globalPosition: Int) {
        guard !sentences.isEmpty else { return }
        let cap = document.globalChars.count
        let clamped = min(max(0, globalPosition), cap)
        position = Double(clamped)
        isFinished = false
        isManualScrolling = false
        uniform.setPosition(position)
        if isRunning {
            if mode == .follow, !fallbackActive {
                startFollow(from: clamped)
            } else {
                uniform.start(at: position, charsPerSecond: uniformRate)
            }
            applyPauseState()
        }
        let mapped = document.sentenceAndReadCount(atDisplayPosition: position)
        publish(sentence: mapped.sentenceIndex, char: mapped.readOriginalCharCount)
    }

    // MARK: - 手动拖动

    func beginManualScroll() {
        isManualScrolling = true
    }

    func endManualScroll(sentence: Int, charIndex: Int) {
        isManualScrolling = false
        jump(toSentence: sentence, charIndex: charIndex)
    }

    // MARK: - 录制倒计时期间屏蔽识别（避免“3、2、1”被当成台词）

    func setCountdownPaused(_ paused: Bool) {
        follow.setCountdownPaused(paused)
    }

    // MARK: - 悬浮提词（画中画）

    func startPiP() {
        guard !sentences.isEmpty else {
            pip.errorMessage = "稿件是空的，无法悬浮提词。"
            return
        }
        if !isRunning { start() }
        refreshSettings()
        updatePipState()
        pip.start()
    }

    func stopPiP() {
        pip.stop()
    }

    // MARK: - 内部：跟读 / 匀速

    private var uniformRate: Double {
        if fallbackActive {
            let measured = follow.measuredWordsPerMinute
            return (measured >= 90 && measured <= 270 ? measured : charsPerMinute) / 60.0
        }
        return charsPerMinute / 60.0
    }

    private func startFollow(from globalPosition: Int) {
        let cap = document.globalChars.count
        let pos = min(max(0, globalPosition), cap)
        fallbackActive = false
        follow.sensitivity = sensitivity
        follow.startFollowing(sentences: sentences, initialPosition: pos)
        if isPaused { follow.setUserPaused(true) }
        position = Double(pos)
        listeningGraceDeadline = Date() + 3.0
        let mapped = document.sentenceAndReadCount(atDisplayPosition: position)
        publish(sentence: mapped.sentenceIndex, char: mapped.readOriginalCharCount)
    }

    private func startUniform(from startPosition: Double) {
        fallbackActive = false
        uniform.start(at: startPosition, charsPerSecond: charsPerMinute / 60.0)
        if isPaused { uniform.pause() }
        position = uniform.position
        let mapped = document.sentenceAndReadCount(atDisplayPosition: position)
        publish(sentence: mapped.sentenceIndex, char: mapped.readOriginalCharCount)
    }

    private func fallbackToUniform(reason: String) {
        guard !fallbackActive else { return }
        fallbackActive = true
        notice = reason
        follow.stopFollowing()
        let measured = follow.measuredWordsPerMinute
        let rate = (measured >= 90 && measured <= 270 ? measured : charsPerMinute) / 60.0
        uniform.start(at: position, charsPerSecond: rate)
        if isPaused { uniform.pause() }
        updatePipState()
    }

    private func applyPauseState() {
        follow.setUserPaused(isPaused)
        if isPaused {
            uniform.pause()
        } else if isRunning, mode == .uniform || fallbackActive {
            uniform.resume(at: position)
        }
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        uniform.pause()
        updatePipState()
    }

    // MARK: - 内部：20Hz 主定时器

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func tick() {
        guard isRunning, !sentences.isEmpty else { return }
        refreshSettings()
        let limit = Double(document.globalChars.count)

        switch mode {
        case .follow:
            if fallbackActive {
                if !isPaused, !isManualScrolling {
                    position = uniform.tick(limit: limit)
                }
                let mapped = document.sentenceAndReadCount(atDisplayPosition: position)
                publish(sentence: mapped.sentenceIndex, char: mapped.readOriginalCharCount)
                if uniform.isFinished { finish() }
            } else {
                if !isManualScrolling {
                    position = follow.displayPosition
                }
                publish(sentence: follow.currentSentenceIndex, char: follow.currentCharIndex)
                if !isPaused, !follow.isListening {
                    if Date() >= listeningGraceDeadline {
                        let reason = isInterruptionActive
                            ? "麦克风被其他 App 占用，已切到匀速滚动；释放后自动恢复跟读"
                            : "语音识别不可用，已切到匀速滚动；可点“重试跟读”"
                        fallbackToUniform(reason: reason)
                    }
                } else if follow.isListening {
                    listeningGraceDeadline = Date() + 1.5
                }
                if limit > 0, position >= limit, !isPaused {
                    finish()
                }
            }

        case .uniform:
            if !isPaused, !isManualScrolling {
                position = uniform.tick(limit: limit)
            }
            let mapped = document.sentenceAndReadCount(atDisplayPosition: position)
            publish(sentence: mapped.sentenceIndex, char: mapped.readOriginalCharCount)
            if uniform.isFinished { finish() }
        }

        updateStatusMessage()
    }

    private func publish(sentence rawSentence: Int, char rawChar: Int) {
        let sentence = min(max(0, rawSentence), max(0, sentences.count - 1))
        let char = max(0, rawChar)
        if currentSentenceIndex != sentence { currentSentenceIndex = sentence }
        if currentCharIndex != char { currentCharIndex = char }
        let limit = Double(max(1, document.globalChars.count))
        let coarse = min(1, (position / limit * 100).rounded() / 100)
        if abs(coarse - progress) > 0.0001 { progress = coarse }
        updatePipState()
    }

    private func updateStatusMessage() {
        let message: String
        if isFinished {
            message = "已读到结尾"
        } else if isPaused {
            message = "已暂停"
        } else {
            switch mode {
            case .follow:
                if fallbackActive {
                    message = notice ?? "匀速滚动中"
                } else if follow.isListening {
                    message = "跟读中 · 读到哪滚到哪，停就停"
                } else {
                    message = follow.followState.isEmpty ? "正在启动语音识别…" : follow.followState
                }
            case .uniform:
                message = "匀速滚动 · \(Int(charsPerMinute)) 字/分"
            }
        }
        if statusMessage != message { statusMessage = message }
    }

    // MARK: - 内部：画中画状态

    private var pipBadge: String {
        if isPaused { return "已暂停" }
        switch mode {
        case .follow:
            if fallbackActive { return "匀速 · 麦克风被占用" }
            if follow.isListening { return "跟读中 · \(Int(follow.measuredWordsPerMinute)) 字/分" }
            return "正在启动跟读…"
        case .uniform:
            return "匀速 · \(Int(charsPerMinute)) 字/分"
        }
    }

    private func updatePipState() {
        guard pip.isActive else { return }
        var state = PiPTextState()
        state.sentences = sentences
        state.currentSentence = currentSentenceIndex
        state.readCharCount = currentCharIndex
        state.isPaused = isPaused
        state.config = pipConfig
        state.badge = pipBadge
        pip.update(state)
    }

    // MARK: - 内部：音频中断 / 线路变化

    private func handleInterruptionBegan() {
        guard isRunning else { return }
        isInterruptionActive = true
        if mode == .follow {
            fallbackToUniform(reason: "麦克风被其他 App 占用，已切到匀速滚动；释放后自动恢复跟读")
        }
    }

    private func handleInterruptionEnded(shouldResume: Bool) {
        isInterruptionActive = false
        guard isRunning, mode == .follow else { return }
        guard shouldResume else {
            notice = "麦克风已释放，但系统未允许自动恢复，点“重试跟读”继续。"
            return
        }
        if audioSource == .microphone {
            if let error = AudioSessionController.shared.activateForSpeech() {
                notice = error
                return
            }
        }
        notice = "麦克风已恢复，正在重启跟读…"
        uniform.pause()
        startFollow(from: Int(position))
        applyPauseState()
    }

    private var lastRouteChangeHandledAt = Date.distantPast

    private func handleRouteChange(_ reason: String) {
        guard isRunning, audioSource == .microphone else { return }
        guard mode == .follow, !fallbackActive else { return }
        // 防抖：3 秒内只处理一次；且这里绝不重新 activateForSpeech，
        // 重新设置音频类别会再次广播线路变化，形成自触发死循环。
        let now = Date()
        guard now.timeIntervalSince(lastRouteChangeHandledAt) > 3 else { return }
        lastRouteChangeHandledAt = now
        notice = "\(reason)，正在恢复跟读…"
        follow.handleAudioRouteChange()
    }
}

// MARK: - ScriptDocument 便捷换算（不改动对齐与刹车逻辑）

extension ScriptDocument {
    /// 把“第 sentenceIndex 句的第 originalCharIndex 个原始字符”换算成全局归一化位置。
    func globalPosition(sentenceIndex: Int, originalCharIndex: Int) -> Int {
        guard sentences.indices.contains(sentenceIndex) else { return 0 }
        let sentence = sentences[sentenceIndex]
        if originalCharIndex <= 0 { return sentence.startOffset }
        var normalizedIndex = 0
        while normalizedIndex < sentence.originalIndices.count,
              sentence.originalIndices[normalizedIndex] < originalCharIndex {
            normalizedIndex += 1
        }
        return sentence.startOffset + normalizedIndex
    }
}
