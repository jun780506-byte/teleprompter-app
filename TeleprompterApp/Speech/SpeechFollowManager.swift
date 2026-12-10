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
    /// 平滑跟读（仿芦笋思路，2026-12-10 重做）：
    /// 不再靠“对上几个字就跳一句”推进。识别结果只用来估算当前
    /// 语速和大概位置，主滚动用平滑速度跟随：smoothGlobalPosition
    /// 是全稿归一化总字数里的平滑位置（浮点），每 0.1 秒按实测语速
    /// 前进，停顿（2.5 秒没新结果）就停、说快就快；识别校准只做
    /// 小幅修正，不跳句、不乱跳。currentSentenceIndex /
    /// currentCharIndex 一律从这个平滑位置换算出来，不再由匹配直接改。
    @Published var estimatedCharsPerSecond: Double = 4.0
    @Published var smoothGlobalPosition: Double = 0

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
    private var lastMatchedGlobalPosition: Double = 0
    private var lastMatchedTime = Date()
    private var smoothTimer: Timer?
    /// 本次重启是不是“报错引起的”：scheduleRestart 时带进来，
    /// restartRecognition 只对报错重启计熔断。
    private var pendingRestartIsError = false

    /// 录像时调用：阻止还没完成的授权回调在录像中途启动 AVAudioEngine。
    func setEngineSuspended(_ value: Bool) {
        engineSuspended = value
    }

    // MARK: - 启动 / 停止

    /// 录像开始时调用：把跟读从 AVAudioEngine 麦克风切到录像音频流。
    /// 识别任务和 request 都不重建，当前句也不重置，只是换个音频来源，
    /// 所以录像中跟读不断，继续按实际语速跟（说快它快、说慢它慢）。
    func switchToExternalAudio() {
        // 不管 recognitionRequest 是不是刚好在重启的空档里，都先把
        // 外部音频模式立起来：这样重启的 beginRecognition 看到
        // usingExternalAudio 是 true，就不会再启动 AVAudioEngine
        // 抢麦克风；feedAudioBuffer 收到新 request 后自然续上。
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        usingExternalAudio = true
        statusMessage = "录像中跟读：按你的语速跟。"
    }

    /// 录像音频流的回调入口：CameraManager 把 AVCaptureAudioDataOutput
    /// 收到的每一帧转成 PCM 音频块后调这里，喂给同一个识别任务。
    func feedAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard usingExternalAudio else { return }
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

    /// 回到开头：句序号、句内字数和平滑位置三处一起清零。
    /// 只清前两处没用，下一次平滑 tick 会按旧平滑位置又拉回去。
    func resetToStart() {
        smoothGlobalPosition = 0
        lastMatchedGlobalPosition = 0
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
        smoothGlobalPosition = globalPosition(sentenceIndex: index, charIndex: savedChar)
        lastMatchedGlobalPosition = smoothGlobalPosition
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
                    self.lastResultTime = Date()
                    // 收到任何新结果就清零失败计数：能出结果就不算“起不来”。
                    // 之前只在匹配推进时才清零，识别正常但暂时没对上稿子
                    // 也会把熔断烧完。
                    self.consecutiveFailedRestarts = 0
                    self.preservedTail = String(Self.normalize(text).suffix(120))
                    self.followState = "在听"
                    self.matchRecognizedText(text)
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
        // 测速：用已匹配字数 / 用时估算语速，夹在 120~360 字/分钟之间，
        /// 供录像回落到匀速时用（不再用固定 240 字/分钟）
        if let start = followStartTime, matchedCharacterCount > 0 {
            let minutes = max(0.05, Date().timeIntervalSince(start) / 60.0)
            measuredWordsPerMinute = min(360.0, max(120.0, Double(matchedCharacterCount) / minutes))
        }
    }

    // MARK: - 自动重启（任务结束 / 长时间没结果）

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening else { return }
            // 10 秒没新识别结果才重启：用户停顿想词 4 秒是常事，4 秒
            // 就重启会把任务反复拆了又建。重启也不重置位置，保留
            // preservedTail，续着读。
            if Date().timeIntervalSince(self.lastResultTime) > 10.0 {
                self.lastStopReason = "10 秒没识别结果"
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
            // 停顿就停：2.5 秒没新识别结果，平滑位置不动，等用户接着读。
            // 说快就快：按实测语速前进，语速是识别校准出来的，不是固定值。
            guard Date().timeIntervalSince(self.lastResultTime) < 2.5 else { return }
            let total = self.totalNormalizedLength
            guard total > 0 else { return }
            self.smoothGlobalPosition = min(total, self.smoothGlobalPosition + self.estimatedCharsPerSecond * 0.1)
            self.syncIndicesFromSmooth()
        }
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

    /// 识别校准：只做小幅修正，不跳句。matchedGlobal 是识别算出的
    /// 大概位置；差距 <= 3 个字直接贴上去，差距大就按一半、每次
    /// 最多 10 个字追过去，几次校准后自然追上；永远不往后退。
    /// 同时用这次校准的位移/用时更新实测语速（指数平滑，夹在
    /// 1.0~7.0 字/秒之间，即 60~420 字/分钟）。
    private func calibrateToMatch(sentenceIndex: Int, charIndex: Int) {
        let matchedGlobal = globalPosition(sentenceIndex: sentenceIndex, charIndex: charIndex)
        guard matchedGlobal > smoothGlobalPosition else {
            // 识别位置落后于平滑位置：不往后退，只更新语速参考。
            lastMatchedGlobalPosition = max(lastMatchedGlobalPosition, matchedGlobal)
            return
        }
        let now = Date()
        let dt = max(0.1, now.timeIntervalSince(lastMatchedTime))
        let delta = matchedGlobal - lastMatchedGlobalPosition
        if delta > 0, delta < 100 {
            let instant = delta / dt
            let clamped = min(7.0, max(1.0, instant))
            estimatedCharsPerSecond = estimatedCharsPerSecond * 0.7 + clamped * 0.3
        }
        lastMatchedGlobalPosition = matchedGlobal
        lastMatchedTime = now
        let gap = matchedGlobal - smoothGlobalPosition
        if gap <= 3 {
            smoothGlobalPosition = matchedGlobal
        } else {
            smoothGlobalPosition += min(gap * 0.5, 10.0)
        }
        syncIndicesFromSmooth()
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
