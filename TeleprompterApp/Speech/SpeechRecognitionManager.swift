import AVFoundation
import Foundation
import Speech

// MARK: - 语音识别任务生命周期与音频流管理
//
// 核心修复（针对 Run 36 / 50 / 53 / 54）：
// 1. 单一音频流驱动：优先直接接收 CameraManager 的 AVCaptureAudioDataOutput（预览和录像同一条流），
//    切换开录/停录不再重建识别任务、不抢麦克风、不丢音频帧。仅在无相机音频流入时才回落 AVAudioEngine。
// 2. 线程安全：requestLock 保护 activeRequest 与连续音频时钟 sessionAudioSeconds，消除跨队列读写竞态。
// 3. 无缝任务轮换：Apple 语音识别任务接近 1 分钟上限前（约 45 秒）主动平滑替换 request/task，
//    保留前任任务的 preservedTail（先保存再清空累计，不再被新任务覆盖），且不重置语速估算器。
// 4. generation 代数防串台：旧任务晚到的回调和报错一律丢弃。

final class SpeechRecognitionManager {
    struct ResultPayload {
        let fullText: String
        let recentNormalizedText: [Character]
        let audioTime: Double
        let isFinal: Bool
        let isNewText: Bool
        let generation: Int
        let sourceName: String
    }

    var onResult: ((ResultPayload) -> Void)?
    var onErrorRestartNeeded: ((String) -> Void)?
    var onStateChange: ((_ isListening: Bool, _ followState: String, _ statusMessage: String, _ stopReason: String?) -> Void)?

    private var recognizer: SFSpeechRecognizer?
    private var activeTask: SFSpeechRecognitionTask?
    private var activeRequest: SFSpeechAudioBufferRecognitionRequest?
    private let requestLock = NSLock()

    /// 唯一递增代数，旧任务回调直接忽略。
    private(set) var generation: Int = 0
    private(set) var isActive: Bool = false
    private(set) var usingExternalAudio: Bool = false
    private(set) var isPausedForCountdown: Bool = false

    /// 连续音频时钟（秒），跨任务轮换保持单调递增，供语速估算器计算稳定增量。
    private var sessionAudioSeconds: Double = 0
    private var lastExternalPTS: Double = 0
    private(set) var lastAudioPTS: Double = 0

    /// 当前任务内的累计原文，仅用于判定 `text != taskRecognizedText`（是否新结果）。
    private var taskRecognizedText: String = ""
    /// 上一任务结束前保存的归一化尾部（最多 80 字），供新任务刚起步字数不足时接续。
    private(set) var preservedTail: [Character] = []
    /// 当前任务最新归一化尾部（最多 200 字），在轮换前转存为 preservedTail。
    private var currentRecentNormalized: [Character] = []

    private(set) var taskStartTime: Date = Date()
    private(set) var lastNewResultTime: Date = Date()

    // 仅当无外部相机音频时才启用的麦克风回落引擎
    private let audioEngine = AVAudioEngine()
    private var engineRunning = false
    private var fallbackTimer: DispatchWorkItem?

    func resetSessionClockAndTail() {
        requestLock.lock()
        sessionAudioSeconds = 0
        lastExternalPTS = 0
        requestLock.unlock()
        lastAudioPTS = 0
        preservedTail = []
        currentRecentNormalized = []
        taskRecognizedText = ""
    }

    func setCountdownPaused(_ paused: Bool) {
        requestLock.lock()
        isPausedForCountdown = paused
        requestLock.unlock()
        if paused {
            // 倒计时期间清掉旧残余文本，避免“3-2-1”杂音带入新一轮开录
            preservedTail = []
            currentRecentNormalized = []
            taskRecognizedText = ""
        }
    }

    func start(contextualStrings: [String]) {
        // 手动拖动/跳句会反复调用 start：先把上一个任务干净地收掉（endAudio + cancel），
        // 避免旧任务残留累积；回落引擎（AVAudioEngine）不受影响，tap 会自动喂新 request。
        if activeTask != nil {
            teardownTask()
        }
        isActive = true
        usingExternalAudio = false
        lastNewResultTime = Date()

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                guard status == .authorized else {
                    self.isActive = false
                    self.onStateChange?(
                        false,
                        "已停：语音识别未授权",
                        "语音识别权限未打开，跟读不可用，已自动切到匀速模式。",
                        "语音识别未授权"
                    )
                    return
                }
                self.beginTask(contextualStrings: contextualStrings)
                // 如果 1.2 秒内没有收到相机音频流（例如用户没给相机权限），再启动 AVAudioEngine 回落
                self.scheduleFallbackEngineIfNeeded()
            }
        }
    }

    func stop() {
        isActive = false
        fallbackTimer?.cancel()
        fallbackTimer = nil
        teardownTask()
        stopAudioEngineIfNeeded()
        usingExternalAudio = false
        onStateChange?(false, "已停", "", "手动停止")
    }

    /// 平滑轮换识别任务（约 45 秒防衰减 / 自然收尾 / 报错重启），不中断音频流。
    func rotateTask(contextualStrings: [String], reason: String) {
        guard isActive else { return }
        // 先保存旧任务尾部，再清空当前任务文本累计，绝不被新任务覆盖！
        if !currentRecentNormalized.isEmpty {
            preservedTail = Array(currentRecentNormalized.suffix(80))
        }
        teardownTask()
        taskRecognizedText = ""
        currentRecentNormalized = []
        lastNewResultTime = Date()
        beginTask(contextualStrings: contextualStrings)
        _ = reason
    }

    // MARK: - 音频喂入（从 CameraManager audioOutputQueue 调用）

    func feedAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isActive else { return }

        if !usingExternalAudio {
            usingExternalAudio = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fallbackTimer?.cancel()
                self.fallbackTimer = nil
                self.stopAudioEngineIfNeeded()
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        var frameDuration = CMSampleBufferGetDuration(sampleBuffer).seconds
        if !(frameDuration > 0 && frameDuration < 1.0),
           let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
           asbd.pointee.mSampleRate > 0 {
            let fromSamples = Double(CMSampleBufferGetNumSamples(sampleBuffer)) / asbd.pointee.mSampleRate
            if fromSamples > 0 && fromSamples < 1.0 {
                frameDuration = fromSamples
            }
        }

        requestLock.lock()
        let paused = isPausedForCountdown
        if !paused {
            if frameDuration > 0 && frameDuration < 1.0 {
                sessionAudioSeconds += frameDuration
            } else if lastExternalPTS > 0, pts > lastExternalPTS, pts - lastExternalPTS < 1.0 {
                sessionAudioSeconds += pts - lastExternalPTS
            }
        }
        lastExternalPTS = pts
        let req = paused ? nil : activeRequest
        requestLock.unlock()

        lastAudioPTS = pts
        req?.appendAudioSampleBuffer(sampleBuffer)
    }

    func feedAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isActive else { return }

        if !usingExternalAudio {
            usingExternalAudio = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fallbackTimer?.cancel()
                self.fallbackTimer = nil
                self.stopAudioEngineIfNeeded()
            }
        }

        let duration = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)
        requestLock.lock()
        let paused = isPausedForCountdown
        if !paused, duration > 0, duration < 1.0 {
            sessionAudioSeconds += duration
        }
        let req = paused ? nil : activeRequest
        requestLock.unlock()

        req?.append(buffer)
    }

    func currentAudioTime() -> Double {
        requestLock.lock()
        let t = sessionAudioSeconds
        requestLock.unlock()
        return t
    }

    // MARK: - 内部任务管理（主队列串行）

    private func beginTask(contextualStrings: [String]) {
        guard isActive else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable else {
            isActive = false
            onStateChange?(
                false,
                "已停：识别不可用",
                "语音识别当前不可用，已自动切到匀速模式。",
                "语音识别不可用"
            )
            return
        }

        self.recognizer = recognizer
        generation += 1
        let gen = generation
        taskStartTime = Date()
        let sourceName = usingExternalAudio ? "相机音频" : "麦克风回落"

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
        }

        requestLock.lock()
        activeRequest = request
        requestLock.unlock()

        activeTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                let segTime = result.bestTranscription.segments.last.map { $0.timestamp + $0.duration } ?? 0
                DispatchQueue.main.async {
                    guard self.isActive, gen == self.generation else { return }
                    self.processCallback(
                        text: text,
                        segmentTime: segTime,
                        isFinal: isFinal,
                        generation: gen,
                        sourceName: sourceName
                    )
                }
            }
            if let error {
                let isFinal = (result?.isFinal == true)
                DispatchQueue.main.async {
                    guard self.isActive, gen == self.generation, !isFinal else { return }
                    self.onErrorRestartNeeded?("识别中断(\(error.localizedDescription))")
                }
            }
        }

        onStateChange?(true, "在听", "跟读中：读到哪，词就滚到哪。", nil)
    }

    private func processCallback(
        text: String,
        segmentTime: Double,
        isFinal: Bool,
        generation: Int,
        sourceName: String
    ) {
        let isNew = (text != taskRecognizedText)
        if isNew {
            taskRecognizedText = text
            lastNewResultTime = Date()
            // 只归一化最近 250 字原文，O(1) 有界开销，长文稿绝不衰减
            let boundedTail = String(text.suffix(250))
            let normalized = TextNormalizer.normalizeRecognized(boundedTail)
            currentRecentNormalized = Array(normalized.suffix(200))
        }

        let audioClock = max(currentAudioTime(), segmentTime)
        let payload = ResultPayload(
            fullText: text,
            recentNormalizedText: currentRecentNormalized,
            audioTime: audioClock,
            isFinal: isFinal,
            isNewText: isNew,
            generation: generation,
            sourceName: sourceName
        )
        onResult?(payload)
    }

    private func teardownTask() {
        generation += 1
        let oldTask = activeTask
        activeTask = nil

        requestLock.lock()
        let oldRequest = activeRequest
        activeRequest = nil
        requestLock.unlock()

        oldRequest?.endAudio()
        oldTask?.cancel()
    }

    // MARK: - AVAudioEngine 仅作回落（无相机音频流时）

    /// 音频中断结束 / 外部麦克风线路变化后重建回落引擎（主线程调用）：
    /// 先停掉旧引擎与 tap，再按当前输入格式重新装 tap 并启动；格式暂时无效时 1.2 秒后自动重试。
    func rebuildAudioEngine() {
        stopAudioEngineIfNeeded()
        fallbackTimer?.cancel()
        fallbackTimer = nil
        guard isActive, !usingExternalAudio else { return }
        startAudioEngineFallback()
        if !engineRunning {
            scheduleFallbackEngineIfNeeded()
        }
    }

    private func scheduleFallbackEngineIfNeeded() {
        fallbackTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, !self.usingExternalAudio, !self.engineRunning else { return }
            self.startAudioEngineFallback()
        }
        fallbackTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private func startAudioEngineFallback() {
        guard !usingExternalAudio, !engineRunning else { return }
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let duration = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)
            self.requestLock.lock()
            let paused = self.isPausedForCountdown
            if !paused, duration > 0, duration < 1.0 {
                self.sessionAudioSeconds += duration
            }
            let req = paused ? nil : self.activeRequest
            self.requestLock.unlock()
            req?.append(buffer)
        }

        do {
            try audioEngine.start()
            engineRunning = true
        } catch {
            onStateChange?(
                false,
                "已停：麦克风失败",
                "麦克风启动失败：\(error.localizedDescription)，已切到匀速模式。",
                "麦克风启动失败"
            )
        }
    }

    private func stopAudioEngineIfNeeded() {
        guard engineRunning else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        engineRunning = false
    }
}
