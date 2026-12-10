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
    /// 看门狗：每 2 秒看一眼，超过 4 秒没新识别结果就重启一次。
    private var watchdogTimer: Timer?
    /// 连续重启计数：有一次成功匹配就清零；短时间内重启太多次
    /// （比如麦克风被占、一直报错），就停下来报状态、交给匀速回落，
    /// 别无限循环重启。
    private var consecutiveRestarts = 0
    private var lastRestartTime = Date.distantPast
    private var restartWorkItem: DispatchWorkItem?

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
        self.consecutiveRestarts = 0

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

    private func beginRecognition() {
        guard followingActive else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable else {
            statusMessage = "语音识别当前不可用，已自动切到匀速模式。"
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
                    self.matchRecognizedText(text)
                    // 识别结果正常结束（说完一段停顿后系统收尾）：
                    // 任务马上就没了，不断跟读就立刻重启一个，别等看门狗。
                    if result.isFinal {
                        self.scheduleRestart(delay: 0.3)
                    }
                }
            }
            if error != nil {
                // 任务结束/出错是常态（静音收尾、到约 1 分钟上限、断网抖动）：
                // 不再直接停掉，自动重启，位置不重置。
                DispatchQueue.main.async {
                    guard generation == self.recognitionGeneration else { return }
                    self.scheduleRestart(delay: 0.5)
                }
            }
        }
        isListening = true
        lastResultTime = Date()
        statusMessage = "跟读中：读到哪，词就滚到哪。"
        startWatchdog()
    }

    /// 停止跟读并彻底释放麦克风。
    /// 录像中切到外部音频流时，AVAudioEngine 早就停了，这里不再重复停它。
    func stopFollowing() {
        followingActive = false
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
            // 超过 4 秒没新识别结果：任务可能已经悄悄结束，重启一次。
            // 用户只是在停顿想词，重启也无害——新任务继续听，句中匹配
            // 能从他接着读的地方续上，不会从头再来。
            if Date().timeIntervalSince(self.lastResultTime) > 4.0 {
                self.scheduleRestart(delay: 0.1)
            }
        }
    }

    private func scheduleRestart(delay: TimeInterval) {
        guard followingActive else { return }
        // 防抖：1 秒内不重复排队重启。
        if Date().timeIntervalSince(lastRestartTime) < 1.0, restartWorkItem != nil { return }
        restartWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.restartRecognition()
        }
        restartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func restartRecognition() {
        guard followingActive else { return }
        // 熔断：短时间连续重启超过 8 次，说明一直起不来（麦克风被占、
        // 一直报错），停下来交给匀速回落，别无限循环。
        consecutiveRestarts += 1
        if consecutiveRestarts > 8 {
            followingActive = false
            isListening = false
            statusMessage = "跟读多次中断，已切到匀速模式，点暂停再点继续可重试跟读。"
            return
        }
        lastRestartTime = Date()
        // 只拆旧任务，不动句子、不动当前句和逐字位置，续着读。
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

    // MARK: - 匹配：识别文字 -> 当前句

    private func matchRecognizedText(_ text: String) {
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty, !normalizedSentences.isEmpty else { return }
        // 识别文本只取尾部 120 字：够覆盖当前句和前后几句，又不会因为
        // 前面读过的内容干扰当前句的匹配。
        let tail = String(normalized.suffix(120))
        let current = min(currentSentenceIndex, normalizedSentences.count - 1)
        let currentSentence = normalizedSentences[current]

        // 1) 先更新当前句的逐字位置：用“最长公共子串”算，句中任何位置
        //    对上都算数——重启后新任务的文本从句中间开始也能续上。
        //    位置只往前、不往后退，避免识别抖动让高亮来回跳。
        let progress = Self.substringProgress(recognizedTail: tail, sentence: currentSentence)
        if progress > currentCharIndex {
            currentCharIndex = min(progress, currentSentence.count)
            matchedCharacterCount += 1
            consecutiveRestarts = 0
            lastMatchTime = Date()
        }
        // 当前句读完了：推进到下一句，逐字位置清零。
        if currentCharIndex >= currentSentence.count {
            if current < normalizedSentences.count - 1 {
                currentSentenceIndex = current + 1
                currentCharIndex = 0
                lastMatchTime = Date()
            }
            return
        }

        // 2) 往后看 8 句：读得快、跳了一句也能跟上。
        //    只有整句都对上了才允许一次跳过一句以上；否则最多推一句，
        //    防止两个字对上就乱跳。
        for offset in 1..<min(8, normalizedSentences.count - current) {
            let index = current + offset
            let sentence = normalizedSentences[index]
            let score = Self.substringProgress(recognizedTail: tail, sentence: sentence)
            guard score >= 2 else { continue }
            if score >= sentence.count {
                currentSentenceIndex = index
                currentCharIndex = 0
                matchedCharacterCount += score
                consecutiveRestarts = 0
                lastMatchTime = Date()
            } else if offset == 1 {
                currentSentenceIndex = index
                currentCharIndex = score
                matchedCharacterCount += score
                consecutiveRestarts = 0
                lastMatchTime = Date()
            }
            return
        }
        _ = lastMatchTime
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
