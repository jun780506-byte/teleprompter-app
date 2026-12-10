import AVFoundation
import Foundation
import Speech

// MARK: - 智能跟读管理器（iOS Speech 框架，免费、系统自带）
//
// 流程：麦克风 -> AVAudioEngine -> SFSpeechRecognizer(zh-CN) 实时识别
// -> 把识别到的文字和稿子逐句做归一化匹配 -> 定位到当前句 -> 通知界面滚动高亮。
// 停顿就停（没新识别结果就不推进），读得快就跟得快，读错/跳词时重新定位。
// 识别不可用、没权限、没网（中文识别需联网或已下载语言模型）时，
// 调用方回落到匀速模式，不要卡住用户。
//
// 2026-12-10 真机教训（第三句卡死）：SFSpeechRecognizer 的识别任务
// 不是一直跑的——说一会儿、静一下、到约 1 分钟上限，任务自己就结束了，
// 旧代码在出错回调里直接 stopFollowing()，之后再也没人重启，跟读就
// 死在第三句第一个字上。所以这里改成：
//   1) 任务结束/出错时自动重启识别（只在“正在跟读”期间），位置不重置；
//   2) 超过 4 秒没新识别结果，看门狗也重启一次；
//   3) 匹配不再只认“从句首开始”：重启后新任务的识别文本从句中间开始，
//      旧匹配永远对不上。新匹配用“识别文本和稿子的最长公共子串”，
//      句中任何位置对上都算数，位置只往前、不往后退。

final class SpeechFollowManager: NSObject, ObservableObject {
    @Published var currentSentenceIndex: Int = 0
    @Published var isListening = false
    @Published var recognizedText = ""
    @Published var statusMessage = ""
    /// 最近一次成功跟读测到的语速（字/分钟），供匀速回落时参考
    @Published var measuredWordsPerMinute: Double = 240
    /// 句内当前读到的字数（归一化后的字符数，去标点），供逐字高亮用。
    /// 只在当前句内有效；换句时清零。估不准时宁可少报，也不要乱跳。
    @Published var currentCharIndex: Int = 0
    /// 诊断用（真机调试区实时显示）：总重启次数、最近一次停的原因。
    /// 之前跟读悄悄停了用户完全看不出来，这次必须在界面上说清楚。
    @Published var restartCount: Int = 0
    @Published var followState: String = "未开始"
    @Published var lastStopReason: String = ""
    /// 平滑跟读（仿芦笋思路，2026-12-10 重做；2026-12-10 Run 36 真机
    /// 教训后按 Gemini 诊断再修）：识别结果是唯一的位移驱动源，
    /// targetGlobalPosition 只由识别校准推进；smoothGlobalPosition
    /// 只是视觉插值，每 0.1 秒向 target 追、永远不超过 target，
    /// 绝对禁止脱离识别文本盲目累加——之前 smooth 定时器只要有
    /// 识别回调（哪怕是重复的旧文本）就按估算语速一直往前走，
    /// 人还在说第 1 句，代码以为到了第 6 句，这就是“幽灵快进”。
    /// 2.5 秒没新的识别文本（注意：是“新”字，不是任何回调），
    /// 视觉位置就不动。
    @Published var estimatedCharsPerSecond: Double = 4.0
    @Published var smoothGlobalPosition: Double = 0
    /// 识别驱动的目标位置（权威位置，只由 matchRecognizedText 推进，
    /// 只往前）。视觉位置 smooth 只能向它追赶，不能超过它。
    @Published var targetGlobalPosition: Double = 0
    /// 距上次“新”识别文本多少秒（诊断区显示）。只有识别文本
    /// 真的变长/变了才刷新；系统反复回放同一段旧文本不算新。
    @Published var secondsSinceNewText: Double = 0

    var isAvailable: Bool {
        SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) != nil
    }

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    private var sentences: [String] = []
    private var normalizedSentences: [String] = []
    private var lastMatchTime = Date()
    private var lastResultTime = Date()
    private var matchedCharacterCount = 0
    private var followStartTime: Date?
    /// 录像中用录像音频流喂识别（不用 AVAudioEngine 抢麦克风）。
    /// 切到这路后，AVAudioEngine 已停，只往同一个 recognitionRequest 里喂音频。
    private var usingExternalAudio = false
    /// 暂停启动 AVAudioEngine：点录像时跟读还没启动（语音识别授权还在
    /// 走流程），授权回调晚到、录像已经开始了，这时绝不能再启动引擎
    /// 抢麦克风——否则引擎和录像两路音频同时喂给同一个识别任务，
    /// 识别就乱了。停录后 startFollowing 会把它清掉，重新用麦克风跟读。
    private var engineSuspended = false

    /// 是否处在“正在跟读”期间（startFollowing 到 stopFollowing 之间）。
    /// 只有它是 true 时，任务结束/看门狗超时才自动重启；显式停掉就不重启。
    private var followingActive = false
    /// 识别任务代数：每次重启 +1，旧任务晚到的回调一律丢弃，
    /// 避免旧任务的出错回调又触发一次多余重启。
    private var recognitionGeneration = 0
    /// 看门狗：每 2 秒看一眼，超过 10 秒没新识别结果才考虑重启。
    /// 之前是 4 秒就重启，用户停顿想词几次就把任务反复拆了又建，
    /// 新任务文本从头开始、旧匹配全丢，还把熔断次数烧完。
    /// 现在只在任务真的可能死了时重启，单纯静音不算死。
    private var watchdogTimer: Timer?
    /// 连续“失败”重启计数：只有真正起不来/连续报错才计。
    /// 正常收尾（isFinal）、静音看门狗重启不计入——之前所有重启
    /// 都计入，读慢一点、停顿几次，8 次就用完，跟读永久停在第三段。
    /// 收到任何一次新的识别结果就清零。阈值放宽到 20 次。
    private var consecutiveFailedRestarts = 0
    /// 上一个任务最后识别到的归一化文本尾部：重启后新任务从句中开始，
    /// 保留它做匹配兜底，免得重启丢位置。
    private var preservedTail: String = ""
    private var lastRestartTime = Date.distantPast
    private var restartWorkItem: DispatchWorkItem?
    /// 平滑跟读的内部状态：上次校准到的全局位置、上次校准时间、
    /// 平滑推进定时器。重启识别时这些都不重置，平滑滚动在重启
    /// 空档里照常按实测语速走，续接无缝。
    /// （2026-12-10 Gemini 修复：平滑位置不再在重启空档里自己走，
    /// 它只能向 target 追赶；下面 target 相关状态见 targetGlobalPosition。）
    private var lastMatchedGlobalPosition: Double = 0
    private var lastMatchedTime = Date()
    private var smoothTimer: Timer?
    /// 上次收到“新”识别文本的时间（文本真的变了才刷新）。
    /// 旧代码用 lastResultTime：系统反复回放同一段旧文本也会刷新，
    /// 平滑定时器就永远以为“刚有新结果”，一直盲目往前走。
    private var lastNewResultTime = Date()
    /// 上一次识别回调的归一化文本，用来判断这次回调是不是新文本。
    private var lastRecognizedNormalized: String = ""
    /// 语速统计锚点：只在目标位置真正推进 >=1 秒后才算一次。
    /// 旧代码 dt 下限 0.1 秒、delta 是累计字数，字数/0.1 秒直接爆表
    /// （真机 379 字/分就是这么来的）。现在要求 dt >= 1.0 秒、
    /// delta <= 20 字才算，夹在 2.0~8.0 字/秒之间。
    private var speedAnchorTime = Date()
    private var speedAnchorPosition: Double = 0
    /// 本次重启是不是“报错引起的”：scheduleRestart 时带进来，
    /// restartRecognition 只对报错重启计熔断。
    private var pendingRestartIsError = false

    /// 录像时调用：阻止还没完成的授权回调在录像中途启动 AVAudioEngine。
    func setEngineSuspended(_ value: Bool) {
        engineSuspended = value
    }

    // MARK: - 启动 / 停止

    /// 录像开始时调用：把跟读从 AVAudioEngine 麦克风切到录像音频流。
    /// 预览和录像绝不共用同一个 recognitionRequest：切流时先
    /// endAudio、彻底释放旧任务，再建一个全新的（2026-12-10
    /// Gemini 诊断：AVCapture 音频时间戳不连续会让旧识别内部悄悄
    /// 重置、bestTranscription 被清空从头识别；两路音频交错喂给
    /// 同一个 request 也会污染识别。旧代码只换音频来源不重建任务，
    /// 录像一开识别就从第 1 句重新认、位置全乱）。
    /// 目标位置、语速、平滑位置都不重置，续着读。
    func switchToExternalAudio() {
        guard !usingExternalAudio else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        usingExternalAudio = true
        statusMessage = "录像中跟读：按你的语速跟。"
        guard followingActive else { return }
        // 彻底拆掉旧任务（代数 +1，旧任务晚到的回调一律丢弃），
        // 再建新的——不要复用旧 request。
        recognitionGeneration += 1
        restartWorkItem?.cancel()
        restartWorkItem = nil
        recognitionTask?.cancel()
        recognitionRequest?.endAudio()
        recognitionTask = nil
        recognitionRequest = nil
        lastRecognizedNormalized = ""
        beginRecognition()
    }

    /// 录像音频流的回调入口：CameraManager 把 AVCaptureAudioDataOutput
    /// 收到的每一帧转成 PCM 音频块后调这里，喂给同一个识别任务。
    /// 切流空档里 request 还没建好就丢弃这帧，不要喂给旧任务。
    func feedAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard usingExternalAudio, recognitionRequest != nil else { return }
        recognitionRequest?.append(buffer)
    }

    func startFollowing(sentences: [String]) {
        self.sentences = sentences
        self.normalizedSentences = sentences.map(Self.normalize)
        self.currentSentenceIndex = 0
        self.matchedCharacterCount = 0
        self.followStartTime = Date()
        self.lastMatchTime = Date()
        self.lastResultTime = Date()
        self.usingExternalAudio = false
        self.engineSuspended = false
        self.currentCharIndex = 0
        self.followingActive = true
        self.consecutiveFailedRestarts = 0
        self.restartCount = 0
        self.lastStopReason = ""
        self.preservedTail = ""
        self.followState = "正在启动…"
        self.smoothGlobalPosition = 0
        self.targetGlobalPosition = 0
        self.secondsSinceNewText = 0
        self.lastNewResultTime = Date()
        self.lastRecognizedNormalized = ""
        self.speedAnchorTime = Date()
        self.speedAnchorPosition = 0
        self.lastMatchedGlobalPosition = 0
        self.lastMatchedTime = Date()
        self.estimatedCharsPerSecond = 4.0
        self.startSmoothTimer()

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.followingActive else { return }
                guard status == .authorized else {
                    self.statusMessage = "语音识别权限未打开，跟读不可用，已自动切到匀速模式。"
                    self.followingActive = false
                    return
                }
                self.beginRecognition()
            }
        }
    }

    /// 回到开头：句序号、句内字数、平滑位置和目标位置四处一起清零。
    /// 只清前两处没用，下一次平滑 tick 会按旧平滑位置又拉回去。
    func resetToStart() {
        smoothGlobalPosition = 0
        targetGlobalPosition = 0
        lastMatchedGlobalPosition = 0
        speedAnchorPosition = 0
        speedAnchorTime = Date()
        lastNewResultTime = Date()
        lastRecognizedNormalized = ""
        currentSentenceIndex = 0
        currentCharIndex = 0
        estimatedCharsPerSecond = 4.0
    }

    /// 手动“重试跟读”：从当前句、当前字续上，不从头来。
    /// 熔断停了、或者用户觉得跟读卡住了，点一下就恢复。
    /// startFollowing 会把句序号清零，所以先记下来、调用后再恢复；
    /// 授权回调是异步的，beginRecognition 读到的是恢复后的位置。
    func retryFollowing() {
        let savedIndex = currentSentenceIndex
        let savedChar = currentCharIndex
        lastStopReason = ""
        followState = "手动重试中…"
        startFollowing(sentences: sentences)
        let index = min(savedIndex, max(sentences.count - 1, 0))
        currentSentenceIndex = index
        currentCharIndex = savedChar
        // 平滑位置也要恢复到同一处，否则下一次平滑 tick 会把
        // 句序号又拉回 0。startFollowing 把它清零了，这里补回来。
        // 目标位置也要一起恢复：视觉位置只能向目标追赶，目标丢了
        // 视觉就再也追不上了。
        smoothGlobalPosition = globalPosition(sentenceIndex: index, charIndex: savedChar)
        targetGlobalPosition = smoothGlobalPosition
        lastMatchedGlobalPosition = smoothGlobalPosition
        speedAnchorPosition = smoothGlobalPosition
        speedAnchorTime = Date()
    }

    private func beginRecognition() {
        guard followingActive else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable else {
            statusMessage = "语音识别当前不可用，已自动切到匀速模式。"
            lastStopReason = "语音识别不可用"
            followState = "已停：识别不可用"
            followingActive = false
            isListening = false
            return
        }
        // 录像已经开始、跟读还没启动时，授权回调晚到了也不启动引擎，
        // 避免引擎和录像两路音频同时喂识别；录像中用匀速回落顶着。
        guard !engineSuspended else {
            statusMessage = "录像中跟读暂不可用，已按你的语速匀速滚动。"
            return
        }
        self.recognizer = recognizer
        recognitionGeneration += 1
        let generation = recognitionGeneration

        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let request = recognitionRequest else { return }
        request.shouldReportPartialResults = true
        // 中文按任务上下文提示：把稿子从当前句开始的后 10 句当作上下文，
        // 提高识别准确率（重启后也一样，上下文跟着当前进度走）。
        let contextStart = min(currentSentenceIndex, max(sentences.count - 1, 0))
        request.contextualStrings = Array(sentences.dropFirst(contextStart).prefix(10))

        if !usingExternalAudio {
            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                self?.recognitionRequest?.append(buffer)
            }
            do {
                try audioEngine.start()
            } catch {
                statusMessage = "麦克风启动失败：\(error.localizedDescription)，已切到匀速模式。"
                lastStopReason = "麦克风启动失败"
                followState = "已停：麦克风失败"
                followingActive = false
                isListening = false
                return
            }
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            // 旧任务晚到的回调：已经重启过，丢弃，不处理、不重启。
            guard generation == self.recognitionGeneration else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                DispatchQueue.main.async {
                    guard generation == self.recognitionGeneration else { return }
                    self.recognizedText = text
                    // 只有文本真的变了才算“新识别结果”：系统会反复回放
                    // 同一段旧文本（尤其任务重启/分段提交后），旧代码每次
                    // 回调都刷新 lastResultTime，平滑定时器就永远以为刚有
                    // 新结果，一直盲目往前走。文本没变就不刷新、不匹配。
                    let normalized = Self.normalize(text)
                    let isNewText = normalized != self.lastRecognizedNormalized
                    if isNewText {
                        self.lastRecognizedNormalized = normalized
                        self.lastResultTime = Date()
                        self.lastNewResultTime = Date()
                        // 收到任何新结果就清零失败计数：能出结果就不算“起不来”。
                        self.consecutiveFailedRestarts = 0
                        self.preservedTail = String(normalized.suffix(120))
                        self.followState = "在听"
                        self.matchRecognizedText(text)
                    }
                    // 识别结果正常结束（说完一段停顿后系统收尾）：
                    // 任务马上就没了，不断跟读就立刻重启一个，别等看门狗。
                    // 注意：isFinal 的同一次回调里 error 也可能非空，那是
                    // 正常收尾的附带错误，不是真报错——这里直接 return，
                    // 别再走下面的 error 分支把它算成一次失败重启。
                    if result.isFinal {
                        self.scheduleRestart(delay: 0.3, isError: false)
                        return
                    }
                }
            }
            if error != nil {
                // 任务结束/出错是常态（静音收尾、到约 1 分钟上限、断网抖动）：
                // 不再直接停掉，自动重启，位置不重置。
                // 只有 error 单独出现（没有 isFinal 结果）才算一次失败重启。
                DispatchQueue.main.async {
                    guard generation == self.recognitionGeneration else { return }
                    // 如果刚收到过 isFinal，已经排了正常重启，别重复排。
                    if result?.isFinal == true { return }
                    self.lastStopReason = "识别任务结束/出错"
                    self.scheduleRestart(delay: 0.5, isError: true)
                }
            }
        }
        isListening = true
        lastResultTime = Date()
        followState = "在听"
        statusMessage = "跟读中：读到哪，词就滚到哪。"
        startWatchdog()
    }

    /// 停止跟读并彻底释放麦克风。
    /// 录像中切到外部音频流时，AVAudioEngine 早就停了，这里不再重复停它。
    func stopFollowing() {
        followingActive = false
        followState = "已停"
        smoothTimer?.invalidate()
        smoothTimer = nil
        if lastStopReason.isEmpty { lastStopReason = "手动停止" }
        restartWorkItem?.cancel()
        restartWorkItem = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        recognitionGeneration += 1
        if !usingExternalAudio {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        usingExternalAudio = false
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
        // 匀速回落的语速直接用平滑跟读的实测语速（已夹在 2~8 字/秒，
        // 即 120~480 字/分，再夹到 120~360）。旧代码用
        // matchedCharacterCount / 总用时：匹配回调里字数被重复计入，
        // 分母又小，算出来的语速会爆表，不要再用它。
        measuredWordsPerMinute = min(360.0, max(120.0, estimatedCharsPerSecond * 60.0))
    }

    // MARK: - 自动重启（任务结束 / 长时间没结果）

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening else { return }
            // 10 秒没“新”识别结果才重启：用户停顿想词 4 秒是常事，4 秒
            // 就重启会把任务反复拆了又建。重启也不重置位置，保留
            // preservedTail，续着读。注意用 lastNewResultTime：系统
            // 反复回放旧文本不算新，不能靠它续命。
            if Date().timeIntervalSince(self.lastNewResultTime) > 10.0 {
                self.lastStopReason = "10 秒没新识别结果"
                self.scheduleRestart(delay: 0.1, isError: false)
            }
        }
    }

    private func scheduleRestart(delay: TimeInterval, isError: Bool) {
        guard followingActive else { return }
        // 防抖：1 秒内不重复排队重启。
        if Date().timeIntervalSince(lastRestartTime) < 1.0, restartWorkItem != nil { return }
        restartWorkItem?.cancel()
        pendingRestartIsError = isError
        let workItem = DispatchWorkItem { [weak self] in
            self?.restartRecognition()
        }
        restartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func restartRecognition() {
        guard followingActive else { return }
        restartCount += 1
        // 熔断：只有连续“失败”重启才计。正常收尾、静音重启不计，
        // 阈值放宽到 20 次；收到任何新结果都会清零（见识别回调）。
        // 熔断后明确报原因，界面上有“重试跟读”按钮可以手动恢复，
        // 不要悄悄停。
        if pendingRestartIsError {
            consecutiveFailedRestarts += 1
        }
        pendingRestartIsError = false
        if consecutiveFailedRestarts > 20 {
            followingActive = false
            isListening = false
            lastStopReason = "连续 20 次识别都起不来（失败重启）"
            followState = "已停：连续失败，请点重试跟读"
            statusMessage = "跟读多次中断，已切到匀速模式，点“重试跟读”可再试一次。"
            return
        }
        lastRestartTime = Date()
        followState = "重启识别中…"
        // 只拆旧任务，不动句子、不动当前句和逐字位置，续着读。
        // preservedTail 留着：新任务第一批结果很短时，匹配还能用它兜底。
        // 新任务的文本从头开始认，lastRecognizedNormalized 清掉，
        // 否则新任务第一批文本和旧文本撞上会被当成“没新文本”。
        lastRecognizedNormalized = ""
        recognitionGeneration += 1
        recognitionTask?.cancel()
        recognitionRequest?.endAudio()
        recognitionTask = nil
        recognitionRequest = nil
        if !usingExternalAudio {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        beginRecognition()
    }

    // MARK: - 平滑跟读（仿芦笋：识别只校准，主滚动按语速平滑走）

    private var totalNormalizedLength: Double {
        Double(normalizedSentences.reduce(0) { $0 + $1.count })
    }

    private func globalPosition(sentenceIndex: Int, charIndex: Int) -> Double {
        var pos = 0.0
        for i in 0..<min(sentenceIndex, normalizedSentences.count) {
            pos += Double(normalizedSentences[i].count)
        }
        return pos + Double(charIndex)
    }

    private func startSmoothTimer() {
        smoothTimer?.invalidate()
        smoothTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening else { return }
            self.secondsSinceNewText = Date().timeIntervalSince(self.lastNewResultTime)
            // 视觉位置只能向目标位置追赶，永远不超过目标。
            // 目标是识别驱动的唯一位移源；视觉自己一字也不许往前加。
            // 差距超过 3 句：视觉和目标脱节了（之前是幽灵快进攒出来的，
            // 或是目标一次跳得太远），直接贴回去，不要无限积累。
            let gap = self.smoothGlobalPosition - self.targetGlobalPosition
            if gap > self.threeSentenceLength(after: self.targetGlobalPosition) {
                self.smoothGlobalPosition = self.targetGlobalPosition
                self.syncIndicesFromSmooth()
                return
            }
            let behind = self.targetGlobalPosition - self.smoothGlobalPosition
            if behind > self.threeSentenceLength(after: self.smoothGlobalPosition) {
                // 目标甩开视觉 3 句以上：贴到目标所在句的句首，
                // 不要让视觉在后面慢慢追 3 句。
                self.smoothGlobalPosition = self.targetGlobalPosition - self.sentenceLengthContaining(self.targetGlobalPosition)
                if self.smoothGlobalPosition < 0 { self.smoothGlobalPosition = 0 }
                self.syncIndicesFromSmooth()
                return
            }
            guard behind > 0 else { return }
            // 停顿就停：2.5 秒没“新”识别文本，视觉位置不动。
            // 注意是 lastNewResultTime，不是任何回调都刷新的 lastResultTime。
            guard Date().timeIntervalSince(self.lastNewResultTime) < 2.5 else { return }
            let total = self.totalNormalizedLength
            guard total > 0 else { return }
            // 每步最多走到目标，不能超过目标——这一步就是反幽灵快进的锁。
            let step = min(behind, self.estimatedCharsPerSecond * 0.1)
            self.smoothGlobalPosition = min(total, self.smoothGlobalPosition + step)
            self.syncIndicesFromSmooth()
        }
    }

    /// 从某个全局位置往后 3 句的总字数（用来判断视觉/目标是否脱节）。
    private func threeSentenceLength(after position: Double) -> Double {
        var remaining = position
        var count = 0
        var total = 0.0
        for sentence in normalizedSentences {
            let len = Double(sentence.count)
            if remaining >= len {
                remaining -= len
                continue
            }
            total += len - remaining
            remaining = 0
            count += 1
            if count >= 3 { break }
        }
        return max(total, 1.0)
    }

    /// 某个全局位置所在那句的字数。
    private func sentenceLengthContaining(_ position: Double) -> Double {
        var remaining = position
        for sentence in normalizedSentences {
            let len = Double(sentence.count)
            if remaining < len { return len }
            remaining -= len
        }
        return Double(normalizedSentences.last?.count ?? 0)
    }

    /// 把平滑位置换算回句序号/句内字数。位置只往前、不往后退。
    private func syncIndicesFromSmooth() {
        var remaining = smoothGlobalPosition
        var index = 0
        for (i, sentence) in normalizedSentences.enumerated() {
            let len = Double(sentence.count)
            if remaining < len || i == normalizedSentences.count - 1 {
                index = i
                currentCharIndex = max(0, min(sentence.count, Int(remaining)))
                currentSentenceIndex = index
                return
            }
            remaining -= len
        }
        currentSentenceIndex = max(0, normalizedSentences.count - 1)
        currentCharIndex = normalizedSentences.last?.count ?? 0
    }

    /// 识别校准：把识别算出的大概位置写进目标位置（target），
    /// 视觉位置 smooth 随后向它追赶。目标只往前、不往后退；
    /// 单次突进最多 15 个字——识别一次跳 5 句是假信号（比如重启后
    /// 文本从头开始认、子串在后面好几句里都对得上），15 字封顶，
    /// 下次校准再继续追，几次就追上了，不会一次飞到第 6 句。
    /// 语速只用长周期统计：目标真正推进了、且距上次统计锚点
    /// >= 1.0 秒、单次推进 <= 20 字才算一次，字数/时间，夹在
    /// 2.0~8.0 字/秒之间。旧代码 dt 下限 0.1 秒、delta 是累计字数，
    /// 5 个字/0.1 秒就敢算出 50 字/秒再夹到 7，379 字/分就是这么来的。
    private func calibrateToMatch(sentenceIndex: Int, charIndex: Int) {
        let matchedGlobal = globalPosition(sentenceIndex: sentenceIndex, charIndex: charIndex)
        guard matchedGlobal > targetGlobalPosition else {
            // 识别位置落后于目标：不往后退，语速也不更新。
            lastMatchedGlobalPosition = max(lastMatchedGlobalPosition, matchedGlobal)
            return
        }
        let now = Date()
        let delta = matchedGlobal - targetGlobalPosition
        // 单次突进封顶 15 字，剩下的下次校准再追。
        let cappedDelta = min(delta, 15.0)
        // 语速：长周期统计，dt >= 1.0 秒、delta <= 20 字才算。
        let dt = now.timeIntervalSince(speedAnchorTime)
        if dt >= 1.0, cappedDelta > 0, cappedDelta <= 20.0 {
            let instant = cappedDelta / dt
            let clamped = min(8.0, max(2.0, instant))
            estimatedCharsPerSecond = estimatedCharsPerSecond * 0.7 + clamped * 0.3
            speedAnchorTime = now
            speedAnchorPosition = targetGlobalPosition + cappedDelta
        }
        targetGlobalPosition += cappedDelta
        lastMatchedGlobalPosition = targetGlobalPosition
        lastMatchedTime = now
        // 注意：这里只改目标，不直接改句序号/句内字数。
        // 句序号一律从视觉位置 smooth 换算出来，视觉向目标追赶，
        // 追到了才换句——识别一次校准不会让界面瞬间跳句。
    }

    // MARK: - 匹配：识别文字 -> 当前句

    private func matchRecognizedText(_ text: String) {
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty, !normalizedSentences.isEmpty else { return }
        // 识别文本只取尾部 120 字。重启后新任务的第一批结果很短，
        // 把上一个任务的尾部也拼进来兜底，位置照样能续上。
        var tail = String(normalized.suffix(120))
        if tail.count < 6, !preservedTail.isEmpty {
            tail = String((preservedTail + normalized).suffix(120))
        }
        let current = min(currentSentenceIndex, normalizedSentences.count - 1)
        let currentSentence = normalizedSentences[current]

        // 候选位置：先算当前句的逐字进度（句中子串 + 容 1 字错，
        // 重启后从句中间开始也能续上）。这里只算候选，不直接改位置。
        var candSentence = current
        var candChar = currentCharIndex
        let progress = Self.substringProgress(recognizedTail: tail, sentence: currentSentence)
        if progress > candChar {
            candChar = min(progress, currentSentence.count)
        }
        // 当前句读完了：候选推到下一句开头。
        if candChar >= currentSentence.count, current < normalizedSentences.count - 1 {
            candSentence = current + 1
            candChar = 0
        } else {
            // 当前句没读完时才看下一句：只认顺序推进，跳到下一句
            // 要从句首连续对上至少 5 个字（容 1 字错），不要 2 个字就跳；
            // 整句都对上了才逐句连跳。常见词在后面好几句里都有，
            // 句中对上 2 个字就跳就是乱跳的根源。
            var target = candSentence
            var targetChar = candChar
            while target + 1 < normalizedSentences.count {
                let nextIndex = target + 1
                let nextSentence = normalizedSentences[nextIndex]
                if Self.substringProgress(recognizedTail: tail, sentence: nextSentence) >= nextSentence.count {
                    target = nextIndex
                    targetChar = 0
                    matchedCharacterCount += nextSentence.count
                    continue
                }
                let prefix = Self.fuzzyPrefixProgress(recognizedTail: tail, sentence: nextSentence)
                if prefix >= min(5, nextSentence.count) {
                    target = nextIndex
                    targetChar = prefix
                    matchedCharacterCount += prefix
                }
                break
            }
            candSentence = target
            candChar = targetChar
        }
        matchedCharacterCount += 1
        lastMatchTime = Date()
        // 识别只做校准：把候选位置交给平滑跟读做小幅修正，
        // 不直接跳句、不改 currentSentenceIndex/currentCharIndex。
        // 平滑位置只往前、不往后退，停顿就停、说快就快。
        calibrateToMatch(sentenceIndex: candSentence, charIndex: candChar)
    }

    /// 句首前缀对上了几个字：识别文本里出现了这句从第 1 个字开始、
    /// 连续的一段。允许 1 个字不同（同音字错），要求至少 3 字才算，
    /// 否则两个字碰巧撞上也会乱跳。只认句首，不认句中——
    /// 句中常见词在后面好几句里都有，句中对上 2 个字就跳就是乱跳的根源。
    /// （2026-12-10 补回：上一轮重写 matchRecognizedText 时把这个
    /// 函数定义误删了，只剩调用，Run #34/#35 因此编不过。）
    private static func fuzzyPrefixProgress(recognizedTail: String, sentence: String) -> Int {
        guard !sentence.isEmpty, !recognizedTail.isEmpty else { return 0 }
        let sentenceChars = Array(sentence)
        let tailChars = Array(recognizedTail)
        var best = 0
        for length in 1...sentenceChars.count {
            if recognizedTail.contains(String(sentenceChars.prefix(length))) {
                best = length
            } else { break }
        }
        for tStart in 0..<tailChars.count {
            var mismatches = 0
            var length = 0
            while length < sentenceChars.count, tStart + length < tailChars.count {
                if sentenceChars[length] != tailChars[tStart + length] {
                    mismatches += 1
                    if mismatches > 1 { break }
                }
                length += 1
                if length >= 3, length > best {
                    best = length
                }
            }
        }
        return best
    }

    /// 识别文本尾部和稿子这句的“最长公共子串”能推进到句内第几个字。
    /// 返回 p 表示：识别文本里出现了这句从第 p1 个字开始、到第 p 个字
    /// 的一段（p1 可以不是 0），读到的位置就是 p。
    /// 比如句是“很多人觉得成功靠的是天赋”，识别尾部是“成功靠的是天赋”，
    /// 子串从第 5 个字开始、到第 12 个字，返回 12（整句读完）。
    /// 旧的“只认句首前缀”在识别任务重启、文本从句中间开始时永远对不上，
    /// 跟读就卡死——这是第三句只亮一个“很”就停了的另一个原因。
    private static func substringProgress(recognizedTail: String, sentence: String) -> Int {
        guard !sentence.isEmpty, !recognizedTail.isEmpty else { return 0 }
        if recognizedTail.contains(sentence) { return sentence.count }
        let sentenceChars = Array(sentence)
        var best = 0
        // 从句首前缀优先：最常见的情况，先算出来当下限。
        var prefix = 0
        for length in 1...sentenceChars.count {
            if recognizedTail.contains(String(sentenceChars.prefix(length))) {
                prefix = length
            } else { break }
        }
        best = prefix
        // 再找句中子串：子串越长、结束位置越靠后，推进得越远。
        // 句子都很短（一般 < 60 字），尾部取 120 字，暴力比对完全够用。
        for start in 0..<sentenceChars.count {
            let maxLen = min(sentenceChars.count - start, recognizedTail.count)
            for length in stride(from: maxLen, through: 1, by: -1) {
                let end = start + length
                guard end > best else { break }
                if recognizedTail.contains(String(sentenceChars[start..<end])) {
                    best = end
                    break
                }
            }
        }
        // 容错：识别错 1 个同音字（“觉得”认成“觉的”）时，精确子串
        // 会断成两截，跟读就卡在那一个字上。允许 1 个字不同也算对上：
        // 句中任意位置起、识别文本任意位置起，往后比对，错 1 个字
        // 以内、连续对上至少 3 个字，就按走到句内第几个字算。
        // 要求至少 3 字才算，避免两个字碰巧撞上就乱跳。
        let tailChars = Array(recognizedTail)
        for sStart in 0..<sentenceChars.count {
            for tStart in 0..<tailChars.count {
                var mismatches = 0
                var length = 0
                while sStart + length < sentenceChars.count,
                      tStart + length < tailChars.count {
                    if sentenceChars[sStart + length] != tailChars[tStart + length] {
                        mismatches += 1
                        if mismatches > 1 { break }
                    }
                    length += 1
                    let end = sStart + length
                    if length >= 3, end > best {
                        best = end
                    }
                }
            }
        }
        return best
    }

    /// 归一化：去掉标点、空格，统一全半角，方便中文匹配
    static func normalize(_ text: String) -> String {
        var result = text
        let punctuation = CharacterSet(charactersIn: "，。！？、；：,.!?;: \n\t「」『』（）()《》\"'“”‘’·…—-")
        result = result.components(separatedBy: punctuation).joined()
        result = result.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? result
        return result
    }
}
