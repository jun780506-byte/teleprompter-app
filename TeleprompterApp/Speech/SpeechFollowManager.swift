import AVFoundation
import Foundation
import Speech

// MARK: - 智能跟读门面控制器
//
// 协调四层模块：
//   SpeechRecognitionManager（唯一驱动，负责生命周期与无断流音频接收）
//   -> ScriptAligner（全局字符索引 + 滚动窗口局部对齐 + 防死锁校验）
//   -> SpeechRateEstimator（仅音频时间轴最近 8 秒增量中值语速）
//   -> TeleprompterTracker（confirmed / predicted / display 三位分离，20Hz 逐字平滑）
//
// 诊断数据独立发布在 `diagnostics`（SpeechDiagnostics）中，避免诊断秒数跳变
// 每 0.1 秒触发 RecorderView 整页重绘导致长稿件卡顿。

final class SpeechDiagnostics: ObservableObject {
    @Published var recognizedTail: String = ""
    @Published var secondsSinceNewText: Double = 0
    @Published var restartCount: Int = 0
    @Published var lastStopReason: String = ""
    @Published var estimatedCharsPerSecond: Double = 3.0
    @Published var diagnosticLine: String = ""
}

final class SpeechFollowManager: ObservableObject {
    @Published var currentSentenceIndex: Int = 0
    @Published var currentCharIndex: Int = 0
    @Published var isListening: Bool = false
    @Published var followState: String = "未开始"
    @Published var statusMessage: String = ""
    @Published var measuredWordsPerMinute: Double = 180

    /// 跟读灵敏度 0.5 ~ 1.5（默认 1.0）：只影响“识别断流重建”“防死锁宽扫描”的等待时间，
    /// 不改变对齐阈值、直通快车道与刹车预测（停就停、不超前、2 字就跟）。
    var sensitivity: Double = 1.0

    /// 当前显示位置（全局归一化字符浮点位置），供提词页平滑滚动按 20Hz 轮询读取；非发布属性。
    private(set) var displayPosition: Double = 0

    let diagnostics = SpeechDiagnostics()

    var isAvailable: Bool {
        SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) != nil
    }

    private let recognitionManager = SpeechRecognitionManager()
    private var document = ScriptDocument(sentences: [])
    private var rawSentences: [String] = []
    private var rateEstimator = SpeechRateEstimator()
    private var tracker = TeleprompterTracker()

    private var followingActive = false
    private var isUserPaused = false
    private var displayTimer: Timer?
    private var watchdogTimer: Timer?
    private var restartWorkItem: DispatchWorkItem?

    private var followStartTime = Date()
    private var lastRestartTime = Date.distantPast
    private var lastDiagnosticsFlush = Date.distantPast
    private var consecutiveFailedRestarts = 0
    private var lastRestartReason = ""

    private var lastMatchStart: Int = -1
    private var lastMatchLength: Int = 0
    private var lastMatchConfidence: Double = 0

    /// 连续有语音识别但窗口没匹配到推进的时间，用于防死锁兜底重同步
    private var lastConfirmedProgressTime = Date()
    private var stuckResyncCandidate: (position: Int, seenAt: Date)?

    init() {
        wireRecognitionCallbacks()
    }

    deinit {
        displayTimer?.invalidate()
        watchdogTimer?.invalidate()
        restartWorkItem?.cancel()
    }

    private func wireRecognitionCallbacks() {
        recognitionManager.onResult = { [weak self] payload in
            self?.handleRecognitionPayload(payload)
        }
        recognitionManager.onErrorRestartNeeded = { [weak self] reason in
            self?.diagnostics.lastStopReason = reason
            self?.scheduleRestart(delay: 0.4, isError: true, reason: reason)
        }
        recognitionManager.onStateChange = { [weak self] listening, state, message, stopReason in
            guard let self else { return }
            if self.isListening != listening { self.isListening = listening }
            if self.followState != state { self.followState = state }
            if !message.isEmpty, self.statusMessage != message { self.statusMessage = message }
            if let stopReason { self.diagnostics.lastStopReason = stopReason }
        }
    }

    // MARK: - 外部控制接口

    func startFollowing(sentences: [String], initialPosition: Int = 0) {
        rawSentences = sentences
        document = ScriptDocument(sentences: sentences)
        rateEstimator.reset()
        tracker.reset(to: initialPosition, document: document)
        syncPublishedIndices()

        followingActive = true
        isUserPaused = false
        followStartTime = Date()
        lastConfirmedProgressTime = Date()
        stuckResyncCandidate = nil
        consecutiveFailedRestarts = 0
        lastRestartReason = ""
        lastMatchStart = -1
        lastMatchLength = 0
        lastMatchConfidence = 0

        measuredWordsPerMinute = rateEstimator.rate * 60.0
        followState = "正在启动…"
        diagnostics.restartCount = 0
        diagnostics.lastStopReason = ""
        diagnostics.recognizedTail = ""
        diagnostics.estimatedCharsPerSecond = rateEstimator.rate
        diagnostics.diagnosticLine = ""

        recognitionManager.resetSessionClockAndTail()
        recognitionManager.start(contextualStrings: upcomingContextualStrings())
        startDisplayTimer()
        startWatchdogTimer()
    }

    func stopFollowing() {
        followingActive = false
        isUserPaused = false
        displayTimer?.invalidate()
        displayTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        restartWorkItem?.cancel()
        restartWorkItem = nil
        recognitionManager.stop()
        measuredWordsPerMinute = min(270.0, max(90.0, rateEstimator.rate * 60.0))
    }

    func resetToStart() {
        rateEstimator.reset()
        tracker.reset(to: 0, document: document)
        lastConfirmedProgressTime = Date()
        stuckResyncCandidate = nil
        measuredWordsPerMinute = rateEstimator.rate * 60.0
        diagnostics.estimatedCharsPerSecond = rateEstimator.rate
        syncPublishedIndices()
    }

    func retryFollowing() {
        let savedPos = max(tracker.alignedPosition, Int(tracker.displayPosition))
        diagnostics.lastStopReason = ""
        followState = "手动重试中…"
        startFollowing(sentences: rawSentences, initialPosition: savedPos)
    }

    func setUserPaused(_ paused: Bool) {
        guard isUserPaused != paused else { return }
        isUserPaused = paused
        if paused {
            followState = "已暂停"
        } else if followingActive {
            followState = isListening ? "在听" : followState
            lastConfirmedProgressTime = Date()
            tracker.noteRecognitionActivity()
            if Date().timeIntervalSince(recognitionManager.taskStartTime) >= 40.0 {
                scheduleRestart(delay: 0.05, isError: false, reason: "恢复后平滑轮换")
            }
        }
    }

    func setCountdownPaused(_ paused: Bool) {
        recognitionManager.setCountdownPaused(paused)
        if !paused, followingActive {
            recognitionManager.rotateTask(
                contextualStrings: upcomingContextualStrings(),
                reason: "倒计时结束重置"
            )
        }
    }

    func feedAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        recognitionManager.feedAudioSampleBuffer(sampleBuffer)
    }

    func feedAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        recognitionManager.feedAudioBuffer(buffer)
    }

    // MARK: - 识别驱动与窗口对齐

    private func handleRecognitionPayload(_ payload: SpeechRecognitionManager.ResultPayload) {
        guard followingActive else { return }

        if payload.isNewText, !isUserPaused {
            consecutiveFailedRestarts = 0
            tracker.noteRecognitionActivity()
            diagnostics.recognizedTail = String(payload.fullText.suffix(24))
            alignAndAdvance(normalizedRecent: payload.recentNormalizedText, audioTime: payload.audioTime)
        }

        updateDiagnosticsLine(payload: payload)

        if payload.isFinal {
            scheduleRestart(delay: 0.2, isError: false, reason: "识别自然收尾")
        }
    }

    private func alignAndAdvance(normalizedRecent: [Character], audioTime: Double) {
        let confirmed = tracker.alignedPosition
        guard confirmed < document.globalChars.count else { return }

        // 识别尾部取最近 36 字；刚重启且新任务不足 8 字时拼接上一段保存的尾部兜底，不中断对齐
        var tail = Array(normalizedRecent.suffix(36))
        if tail.count < 8, !recognitionManager.preservedTail.isEmpty {
            let merged = recognitionManager.preservedTail + normalizedRecent
            tail = Array(merged.suffix(36))
        }
        guard !tail.isEmpty else { return }

        // 在 confirmed 附近窗口（前 20 字、后 120 字）做局部对齐
        // 用户习惯定制（2026-12-11“定制点，别卡了”）：对上 2 个字就跟，全程都开，不只开头；
        // 对齐器内部已要求匹配起点紧贴 confirmed（globalStart <= confirmed + 1）且零错字、高置信度，
        // 所以常开也不会乱跳；真正的大跳（>30 字）仍走 Tracker 的两步确认防呆。
        let allowImmediatePrefix = true
        guard let match = ScriptAligner.align(
            recognizedTail: tail,
            globalChars: document.globalChars,
            windowStart: confirmed - 20,
            windowEnd: confirmed + 120,
            confirmed: confirmed,
            allowShortImmediatePrefix: allowImmediatePrefix
        ) else {
            lastMatchStart = -1
            lastMatchLength = 0
            lastMatchConfidence = 0
            tryAntiDeadlockWideScanIfNeeded(tail: tail, audioTime: audioTime)
            return
        }

        lastMatchStart = match.start
        lastMatchLength = match.matchedLength
        lastMatchConfidence = match.confidence

        let decision = tracker.evaluateAlignment(
            match: match,
            longMatchProvider: { [weak self] in
                guard let self else { return nil }
                let longTail = Array((self.recognitionManager.preservedTail + normalizedRecent).suffix(120))
                return ScriptAligner.align(
                    recognizedTail: longTail,
                    globalChars: self.document.globalChars,
                    windowStart: confirmed - 20,
                    windowEnd: confirmed + 120,
                    confirmed: confirmed,
                    allowShortImmediatePrefix: false
                )
            },
            document: document
        )

        switch decision {
        case .accepted(let acceptedMatch, _, let isSnapped):
            lastConfirmedProgressTime = Date()
            stuckResyncCandidate = nil
            diagnostics.lastStopReason = ""
            if isSnapped {
                syncPublishedIndices()
            }
            rateEstimator.add(audioTime: audioTime, position: Double(tracker.alignedPosition))
            diagnostics.estimatedCharsPerSecond = rateEstimator.rate
            measuredWordsPerMinute = min(270.0, max(90.0, rateEstimator.rate * 60.0))
            lastMatchStart = acceptedMatch.start
            lastMatchLength = acceptedMatch.matchedLength
            lastMatchConfidence = acceptedMatch.confidence

        case .rejectedJump(let jump):
            diagnostics.lastStopReason = "待确认前跳 \(jump) 字"

        case .candidatePending:
            break

        case .ignoredBehind:
            break
        }
    }

    /// 兜底防死锁：若用户连续说话超过 6 秒、持续有新识别文本，但常规窗口（+120 字内）完全无匹配
    /// （例如用户直接跳读了一大段超出 120 字），在后方 +100~+420 字范围做一次高置信度二次确认重同步。
    private func tryAntiDeadlockWideScanIfNeeded(tail: [Character], audioTime: Double) {
        let now = Date()
        // 灵敏度 1.0 基准 6 秒，范围 0.5~1.5 → 4~12 秒
        let stuckDelay = 6.0 / max(0.5, min(1.5, sensitivity))
        guard tail.count >= 10,
              now.timeIntervalSince(lastConfirmedProgressTime) > stuckDelay else { return }

        let confirmed = tracker.alignedPosition
        guard let wideMatch = ScriptAligner.align(
            recognizedTail: tail,
            globalChars: document.globalChars,
            windowStart: confirmed + 100,
            windowEnd: confirmed + 420,
            confirmed: confirmed + 100,
            allowShortImmediatePrefix: false
        ),
        wideMatch.matchedLength >= 10,
        wideMatch.confidence >= 0.86 else { return }

        if let candidate = stuckResyncCandidate,
           wideMatch.start >= candidate.position - 12,
           wideMatch.end > candidate.position,
           now.timeIntervalSince(candidate.seenAt) >= 0.8 {
            tracker.forceResync(to: wideMatch.position, document: document, now: now)
            rateEstimator.add(audioTime: audioTime, position: Double(tracker.alignedPosition))
            syncPublishedIndices()
            lastConfirmedProgressTime = now
            stuckResyncCandidate = nil
            diagnostics.lastStopReason = "已跨段重同步"
        } else {
            stuckResyncCandidate = (wideMatch.position, now)
        }
    }

    // MARK: - 20Hz 平滑显示定时器

    private func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening else { return }
            let now = Date()
            if !self.isUserPaused {
                let changed = self.tracker.stepDisplay(
                    estimatedRate: self.rateEstimator.rate,
                    document: self.document,
                    dt: 0.05,
                    now: now
                )
                // 显示位置每帧同步（浮点），句号/字号只在变化时发布，避免高频触发 SwiftUI 重绘
                self.displayPosition = self.tracker.displayPosition
                if changed {
                    self.syncPublishedIndices()
                }
            }
            // 诊断计时每秒只刷新 2 次，绝不每帧触发布局重排
            if now.timeIntervalSince(self.lastDiagnosticsFlush) >= 0.5 {
                self.lastDiagnosticsFlush = now
                self.diagnostics.secondsSinceNewText = now.timeIntervalSince(self.recognitionManager.lastNewResultTime)
            }
        }
    }

    private func syncPublishedIndices() {
        displayPosition = tracker.displayPosition
        if currentSentenceIndex != tracker.currentSentenceIndex {
            currentSentenceIndex = tracker.currentSentenceIndex
        }
        if currentCharIndex != tracker.currentCharIndex {
            currentCharIndex = tracker.currentCharIndex
        }
    }

    // MARK: - 音频线路变化恢复（外部麦克风断开 / 蓝牙切换，由 AudioSessionController 主线程回调）

    /// 线路变化后重建 AVAudioEngine 回落引擎并轮换识别任务（保留当前位置与语速，不回到开头）。
    private var lastRouteChangeAt = Date.distantPast

    func handleAudioRouteChange() {
        guard followingActive else { return }
        // 防抖 + 不计入连续失败：线路变化恢复不是识别失败，
        // 否则几次线路抖动就会把跟读打停（真机实测）。
        let now = Date()
        guard now.timeIntervalSince(lastRouteChangeAt) > 3 else { return }
        lastRouteChangeAt = now
        recognitionManager.rebuildAudioEngine()
        diagnostics.lastStopReason = "音频线路变化，已重建识别"
        scheduleRestart(delay: 0.2, isError: false, reason: "音频线路变化恢复")
    }

    // MARK: - 看门狗与平滑任务轮换

    private func startWatchdogTimer() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening, !self.isUserPaused else { return }
            let now = Date()

            // 1) 接近 Apple 识别任务 1 分钟硬上限前，45 秒主动平滑轮换（不掉音频、不重置语速）
            if now.timeIntervalSince(self.recognitionManager.taskStartTime) >= 45.0 {
                self.scheduleRestart(delay: 0.05, isError: false, reason: "45秒平滑轮换防衰减")
                return
            }

            // 2) 超过 10 秒（灵敏度 1.0 基准，范围 0.5~1.5 → 6.7~20 秒）完全没收到新识别结果，做一次轻量任务重建恢复
            let silenceLimit = 10.0 / max(0.5, min(1.5, sensitivity))
            if now.timeIntervalSince(self.recognitionManager.lastNewResultTime) > silenceLimit,
               !self.recognitionManager.isPausedForCountdown {
                self.diagnostics.lastStopReason = "10秒无新识别，已重建任务"
                self.scheduleRestart(delay: 0.1, isError: false, reason: "看门狗:10秒无新识别")
            }
        }
    }

    private func scheduleRestart(delay: TimeInterval, isError: Bool, reason: String) {
        guard followingActive else { return }
        if Date().timeIntervalSince(lastRestartTime) < 1.0, restartWorkItem != nil { return }
        restartWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.followingActive else { return }
            self.restartWorkItem = nil
            if isError {
                self.consecutiveFailedRestarts += 1
                if self.consecutiveFailedRestarts > 20 {
                    self.followingActive = false
                    self.isListening = false
                    self.diagnostics.lastStopReason = "连续 20 次识别起不来"
                    self.followState = "已停：连续失败，请点重试"
                    self.statusMessage = "跟读多次中断，已切到匀速模式，点“重试跟读”可恢复。"
                    self.recognitionManager.stop()
                    return
                }
            }
            self.lastRestartTime = Date()
            self.diagnostics.restartCount += 1
            self.lastRestartReason = reason
            self.recognitionManager.rotateTask(
                contextualStrings: self.upcomingContextualStrings(),
                reason: reason
            )
        }
        restartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func upcomingContextualStrings() -> [String] {
        let idx = document.sentenceIndex(at: tracker.alignedPosition)
        return Array(rawSentences.dropFirst(idx).prefix(12))
    }

    private func updateDiagnosticsLine(payload: SpeechRecognitionManager.ResultPayload) {
        let elapsed = Date().timeIntervalSince(followStartTime)
        let modeTag = tracker.isRecentSnap() ? "瞬" : "滴"
        let restartInfo = diagnostics.restartCount > 0
            ? " 重启\(diagnostics.restartCount)次(\(lastRestartReason))"
            : ""
        diagnostics.diagnosticLine = String(
            format: "%.1fs g%d %@ 音频%.1fs %@ 尾%d @%d+%d %.2f %@ 确%d/滴%.1f/显%.1f 队%d %.1f字/秒%@",
            elapsed,
            payload.generation,
            payload.sourceName,
            payload.audioTime,
            payload.isFinal ? "final" : (payload.isNewText ? "新" : "复"),
            payload.fullText.count,
            lastMatchStart,
            lastMatchLength,
            lastMatchConfidence,
            modeTag,
            tracker.alignedPosition,
            tracker.drippedPosition,
            tracker.displayPosition,
            tracker.pendingDripCount,
            rateEstimator.rate,
            restartInfo
        )
    }
}
