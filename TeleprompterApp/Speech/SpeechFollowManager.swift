import AVFoundation
import Foundation
import Speech

// MARK: - 智能跟读管理器（2026-12-10 按 ChatGPT 诊断全文重构）
//
// 之前几轮的 Bug 核心不是识别不准，而是把三样东西混在一起了：
//   音频时间、识别文本位置、提词器显示位置。
// 位置预测器失控：没有可靠识别结果时仍按估算语速持续推进，
// 379 字/分 = 6.32 字/秒，每 0.1 秒前进 0.632 字，30 秒没有效识别
// 就能跑 190 字——人还在说第 1 句，代码以为到了第 6 句。
// 语速也算错了：charCount 用的是识别文本总长度不是新增字符，
// partial result 是累计文本、每次回调都重复累加；elapsedTime 用
// 回调到达时间不是音频时间；重启后时间基准重置但字符数没重置。
//
// 重构后的三层分工（单文件内分类型实现，不新增文件，免得
// GitHub 网页上传多文件容易出错）：
//   AudioInputManager 的职责在 CameraManager / 本类的音频入口：
//     统一音频输入，单一来源；预览用 AVAudioEngine，录像用
//     AVCaptureAudioDataOutput，切换时先停旧输入、停旧任务、
//     建新 request/task、重置该任务文本累计，再开始新音频输入，
//     只保留全局稿件进度（confirmedPosition）。
//   SpeechRecognitionManager（本类前半部分）：管理 request/task
//     生命周期，串行队列（主队列），generation ID 丢弃旧任务回调，
//     endAudio 后绝不复用旧 request。
//   ScriptAligner（本文件内）：识别文本与稿件对齐。全局稿件字符
//     索引 ScriptSentence{startOffset,endOffset}，统一用
//     [Character] 下标，不混 String.count / UTF-16 / UTF-8。
//     识别文本先规范化，再做滚动窗口 + 最长公共连续匹配 + 模糊容错，
//     只在当前确认位置附近窗口（前 20 字、后 120 字）找匹配，
//     匹配长度 >= 5、置信度 >= 0.75、位置只往前；单次跳跃 <= 30 字
//     直接接受，大跳要看是不是从确认位置连续接上的（置信度
//     >= 0.9 且匹配从确认位置附近连续覆盖过来），是就接受、
//     不是才拒绝——识别滞后几秒回来一大段是正常情况，不是乱跳。
//     Run #54：识别文本本身会错——同音字、漏字、错字（“坚持不是靠
//     意志力硬撑”听成“坚持不懈是靠毅力”）。逐字跟读不能死抠一字
//     不差：匹配按编辑距离容错，错字/漏字/多字合计不超过约 1/3
//     就算对上（置信度仍 >= 0.75），不要因为一两个字对不上就
//     卡住或乱跳。
//   SpeechRateEstimator（本文件内）：语速用识别 segment 的
//     timestamp/duration（音频时间）计算，保存最近 8 秒 segment，
//     去重、低置信度过滤，用新增稳定字符 / 音频时间差，中值滤波，
//     夹在 2.0~5.0 字/秒（240~300 字/分是正常口播上限）。
//     Run #54 根因：识别是成段回来的，一批 20 字在 0.5 秒内分两次
//     回调确认，旧代码拿“20 字 / 0.5 秒回调间隔”算出 40 字/秒再
//     夹到 8.0——480 字/分就是这么来的，8.0 恰好卡在旧上限上。
//     新做法：音频时间 1 秒内多次确认合并成同一个采样点（只更新
//     位置、不新增采样）；语速只用时间跨度 >= 2 秒的采样对算，
//     单对算出来 > 5 字/秒的直接丢弃（成段回来的批量假象，不参与
//     中值）；任务重启时估算器清零重算，旧任务的速率不带到新任务。
//   TeleprompterTracker（本类后半部分，三个位置分开）：
//     confirmedPosition（权威，只由对齐推进）、
//     predictedPosition（最多超前 confirmed 8 个字、最多预测 1 秒，
//     没识别就停）、displayPosition（显示平滑，逐字推进、追赶速度
//     按差距分级但最高 6 字/秒，确认位置可以跳、显示位置绝不跳）。
//     Run #54：旧显示追赶差距 > 30 字按 20 字/秒冲、> 10 字按
//     10 字/秒冲，差距超 3 句还直接贴到句首——识别成段回来，显示
//     就成段跳，看起来一跳一跳的。新做法：显示只按 3~6 字/秒追，
//     高亮逐字走，不整句一起亮、不贴句首。
//   语速只负责短时间预测，动画只负责平滑显示，估算语速再也不是
//   主驱动力。识别文本和当前稿件位置不一致时，禁止预测器继续前进。
//   重启原因记进诊断行：下次截图一眼看出重启是识别自然收尾、
//   报错、还是看门狗误判，重启时位置和 preservedTail 不丢，
//   语速估算器清零重算。
//
// MARK: - 灵敏度随时间衰减（Run #54 用户补充，优先级最高）
//
//   现象：刚开始还行，越到后边跟读越不灵敏；9 句话、不到 1 分钟
//   的短稿就这样，几分钟的长稿肯定更乱。根因不在语速数字，在
//   “越攒越长”的三样东西：
//   1) 识别任务越跑越久：SFSpeech 的 partial 结果延迟随任务内音频
//      累积而变大，任务跑到约 1 分钟上限还会自己断。以前只在它断了
//      / 6 秒没新识别时才重启，等于越往后越拖。修法：任务每跑满
//      30 秒主动、平滑重建一次（看门狗里判），重建只换 request/task，
//      confirmed/predicted/display 和 preservedTail 都保留，位置不丢。
//   2) 识别文本越攒越长：bestTranscription 是累计全文，每次回调都
//      对全文做归一化（O(n) 且 n 一直涨），@Published 的 recognizedText
//      也是全文、每次回调都触发界面比对。修法：匹配只归一化最近
//      400 字原文（尾部 40/160 字对齐完全够用），界面显示只留
//      最近 200 字；全文只用来判断“文本变没变”。
//   3) 对齐窗口本身不随稿长增长：窗口一直是确认位置附近前 20、后
//      120 字，计算量恒定，这一项不是衰减源，保持不动；语速估算也已
//      经只用最近 8 秒窗口（见上），不吃累计平均。
//   验收标准：短稿从头到尾灵敏度不衰减，几分钟长稿也一样稳。

// MARK: - ScriptSentence：全局稿件字符索引

struct ScriptSentence {
    let text: String
    let normalized: String
    let chars: [Character]
    let startOffset: Int
    var endOffset: Int { startOffset + chars.count }
}

// MARK: - ScriptAligner：识别文本与稿件对齐

enum ScriptAligner {
    /// 归一化：去掉标点、空格，统一全半角，方便中文匹配。
    static func normalize(_ text: String) -> String {
        var result = text
        let punctuation = CharacterSet(charactersIn: "，。！？、；：,.!?;: \n\t「」『』（）()《》\"'“”‘’·…—-")
        result = result.components(separatedBy: punctuation).joined()
        result = result.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? result
        return result
    }

    /// 在 confirmed 附近窗口（前 20 字、后 120 字）里找识别尾部和
    /// 稿件的最长公共连续匹配（模糊容错：同音错字、漏字、多字都容）。
    /// 返回匹配在全局稿件里的结束位置、匹配长度、置信度。
    /// 匹配长度 >= 5 且置信度 >= 0.75 才算对上，否则返回 nil。
    /// 位置只由调用方决定是否接受（只往前；单次跳跃 <= 30 字直接
    /// 接受，大跳要看是不是从确认位置连续接上的，见 alignAndConfirm）。
    /// 窗口后沿 120 字：识别滞后几秒回来一大段时，匹配终点可能
    /// 在确认位置 80 字以外，窗口太窄会直接对不上。
    /// 容错规则（Run #54：识别文本本身会错，不能死抠一字不差）：
    /// 一次匹配里错字、漏字（稿件有、识别少）、多字（识别多、稿件少）
    /// 合计不超过约 1/3（至少容 2 个错），错字按字算、漏/多字按跳过
    /// 的那个字算；置信度 = 匹配长度 / (匹配长度 + 错误数)，仍要求
    /// >= 0.75。例：“坚持不是靠意志力硬撑”认成“坚持不懈是靠毅力”，
    /// 10 字里 3 个错，置信度 0.77，能对上、不卡住。
    static func align(recognizedTail: [Character],
                      globalChars: [Character],
                      confirmed: Int) -> (position: Int, length: Int, confidence: Double)? {
        let windowStart = max(0, confirmed - 20)
        let windowEnd = min(globalChars.count, confirmed + 120)
        guard windowEnd > windowStart, !recognizedTail.isEmpty else { return nil }
        var bestLength = 0
        var bestEnd = confirmed
        var bestErrors = 0
        var bestEndsAtTailEnd = false
        for g in windowStart..<windowEnd {
            for t in 0..<recognizedTail.count {
                var gi = g
                var ti = t
                var len = 0
                var errors = 0
                // 逐字走：对上就吃掉；对不上先看是不是漏/多了一个字
                // （跳过一边的一个字能续上），再看错字预算够不够。
                while gi < windowEnd, ti < recognizedTail.count {
                    if globalChars[gi] == recognizedTail[ti] {
                        gi += 1; ti += 1; len += 1
                    } else {
                        let allowed = max(2, len / 3)
                        guard errors < allowed else { break }
                        // 漏字：稿件多一个字，识别少了它——跳过稿件这字。
                        if gi + 1 < windowEnd, globalChars[gi + 1] == recognizedTail[ti] {
                            gi += 1; len += 1; errors += 1
                        // 多字：识别多一个字，稿件没有——跳过识别这字。
                        } else if ti + 1 < recognizedTail.count, recognizedTail[ti + 1] == globalChars[gi] {
                            ti += 1; errors += 1
                        // 错字/同音字：两边各吃一个字，记一个错。
                        } else {
                            gi += 1; ti += 1; len += 1; errors += 1
                        }
                    }
                    if len >= 5 {
                        // 平局时优先“吃到识别尾部末尾”的匹配：尾部末尾
                        // 才是最新的话，中间重复出现的旧词不算。
                        let endsAtTailEnd = (ti == recognizedTail.count)
                        let score = len * 2 + (endsAtTailEnd ? 1 : 0)
                        let bestScore = bestLength * 2 + (bestEndsAtTailEnd ? 1 : 0)
                        if score > bestScore {
                            bestLength = len
                            bestEnd = gi
                            bestErrors = errors
                            bestEndsAtTailEnd = endsAtTailEnd
                        }
                    }
                }
            }
        }
        guard bestLength >= 5 else { return nil }
        let confidence = Double(bestLength) / Double(bestLength + bestErrors)
        guard confidence >= 0.75 else { return nil }
        return (bestEnd, bestLength, confidence)
    }
}

// MARK: - SpeechRateEstimator：语速只用音频时间算

struct SpeechRateEstimator {
    /// 最近 8 秒的（音频时间，确认位置）采样点。
    private var samples: [(audioTime: Double, position: Double)] = []
    /// 默认 3.5 字/秒 = 210 字/分，正常口播的中段速度。
    private(set) var rate: Double = 3.5

    mutating func reset() {
        samples.removeAll()
        rate = 3.5
    }

    /// 每次对齐确认推进时调一次。音频时间来自识别 segment 的
    /// timestamp（音频时间轴），不是回调到达的墙钟时间。
    /// 任务重启后音频时钟会归零：新时间比旧采样小就清空重算，
    /// 不要把两个任务的时间混在一起算语速。
    /// Run #54 根因：识别是成段回来的，一批 20 字在 1 秒内分两次
    /// 回调确认，旧代码拿“20 字 / 0.5 秒”算出 40 字/秒再夹到 8.0。
    /// 新做法有三道关：
    ///   1) 合并采样：音频时间比上个采样点前进不到 1 秒，只更新
    ///      该采样点的位置（同一批字符），不新增采样点——批量
    ///      到达的字符只按一批算，不按两次算；
    ///   2) 只用跨度 >= 2 秒的采样对算语速，短间隔的直接不要；
    ///   3) 单对算出来 > 5 字/秒的直接丢弃（成段回来的批量假象），
    ///      不参与中值；最终结果夹在 2.0~5.0 字/秒（120~300 字/分），
    ///      正常人读稿到不了 480 字/分。
    mutating func add(audioTime: Double, position: Double) {
        if let last = samples.last, audioTime < last.audioTime - 0.5 {
            samples.removeAll()
        }
        if let lastIndex = samples.indices.last,
           audioTime - samples[lastIndex].audioTime < 1.0 {
            // 同一批字符在 1 秒内分多次确认：只更新位置，不新增采样。
            samples[lastIndex].position = max(samples[lastIndex].position, position)
        } else {
            samples.append((audioTime: audioTime, position: position))
        }
        samples.removeAll { audioTime - $0.audioTime > 8.0 }
        guard samples.count >= 2 else { return }
        var rates: [Double] = []
        for i in 1..<samples.count {
            let dt = samples[i].audioTime - samples[i - 1].audioTime
            let dp = samples[i].position - samples[i - 1].position
            // 跨度 >= 2 秒才算；单对 > 5 字/秒是批量假象，直接丢弃。
            if dt >= 2.0, dp > 0 {
                let r = dp / dt
                if r <= 5.0 { rates.append(r) }
            }
        }
        // 首尾跨度也算一个（中值滤波的输入之一），同样要 >= 2 秒、
        // <= 5 字/秒才算数。
        if let first = samples.first, let last = samples.last {
            let dt = last.audioTime - first.audioTime
            let dp = last.position - first.position
            if dt >= 2.0, dp > 0 {
                let r = dp / dt
                if r <= 5.0 { rates.append(r) }
            }
        }
        guard !rates.isEmpty else { return }
        rates.sort()
        let median = rates[rates.count / 2]
        rate = min(5.0, max(2.0, median))
    }
}

// MARK: - SpeechFollowManager

final class SpeechFollowManager: NSObject, ObservableObject {
    @Published var currentSentenceIndex: Int = 0
    @Published var isListening = false
    @Published var recognizedText = ""
    @Published var statusMessage = ""
    /// 匀速回落用的语速（字/分钟），来自语速估算器，不是固定值。
    @Published var measuredWordsPerMinute: Double = 240
    /// 句内当前读到的字数（归一化后的字符数，去标点），供逐字高亮用。
    /// 只在当前句内有效；换句时清零。估不准时宁可少报，也不要乱跳。
    @Published var currentCharIndex: Int = 0
    /// 诊断用（真机调试区实时显示）：总重启次数、最近一次停的原因。
    @Published var restartCount: Int = 0
    @Published var followState: String = "未开始"
    @Published var lastStopReason: String = ""
    /// 实测语速（字/秒），只供短时间预测和诊断显示，不是主驱动力。
    @Published var estimatedCharsPerSecond: Double = 3.5
    /// 距上次“新”识别文本多少秒（诊断区显示）。
    @Published var secondsSinceNewText: Double = 0
    /// 每次识别回调的诊断行：时间、generation、音频来源、PTS、
    /// 累计音频秒数、partial/final、识别文本长度、匹配起点、
    /// 置信度、confirmed/predicted/display、估算语速。
    @Published var diagnosticLine: String = ""
    /// 三个位置分开（诊断区可看）：confirmed 是权威，predicted
    /// 最多超前 confirmed 8 个字，display 是平滑后的显示位置。
    @Published private(set) var confirmedPosition: Int = 0
    @Published private(set) var predictedPosition: Double = 0
    @Published private(set) var displayPosition: Double = 0

    var isAvailable: Bool {
        SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) != nil
    }

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    private var sentences: [String] = []
    private var scriptSentences: [ScriptSentence] = []
    private var globalChars: [Character] = []

    /// 录像中用录像音频流喂识别（不用 AVAudioEngine 抢麦克风）。
    private var usingExternalAudio = false
    /// 暂停启动 AVAudioEngine：点录像时跟读还没启动（语音识别授权还在
    /// 走流程），授权回调晚到、录像已经开始了，这时绝不能再启动引擎
    /// 抢麦克风。停录后 startFollowing 会把它清掉，重新用麦克风跟读。
    private var engineSuspended = false

    /// 是否处在“正在跟读”期间（startFollowing 到 stopFollowing 之间）。
    /// 只有它是 true 时，任务结束/看门狗超时才自动重启；显式停掉就不重启。
    private var followingActive = false
    /// 识别任务代数：每次重启 +1，旧任务晚到的回调一律丢弃，
    /// 避免旧任务的出错回调又触发一次多余重启。
    private var recognitionGeneration = 0
    /// 当前音频来源：预览用 AVAudioEngine，录像用 AVCapture。
    /// 切换来源必须重建 request/task，不能复用。
    private enum AudioSource { case mic, capture }
    private var audioSource: AudioSource = .mic
    /// 看门狗：每 2 秒看一眼，超过 6 秒没“新”识别结果才考虑重启。
    /// 只在任务真的可能死了时重启，单纯静音不算死。
    /// （Run #50 查账：4 秒没新识别、重启 0 次不是看门狗坏了，
    /// 是阈值 10 秒还没到；这次收到 6 秒，让真卡死时早点恢复。
    /// 用户停顿想词 6 秒也会触发一次重启，但重启不重置位置、
    /// 保留 preservedTail，续着读，代价只是一次重建。）
    private var watchdogTimer: Timer?
    /// 显示平滑定时器：每 0.1 秒把 display 向 predicted 追赶。
    private var displayTimer: Timer?
    /// 连续“失败”重启计数：只有真正起不来/连续报错才计。
    /// 正常收尾（isFinal）、静音看门狗重启不计；收到任何一次新
    /// 识别结果就清零。阈值 20 次。
    private var consecutiveFailedRestarts = 0
    /// 上一个任务最后识别到的归一化文本尾部：重启后新任务从句中开始，
    /// 保留它做匹配兜底，免得重启丢位置。
    private var preservedTail: String = ""
    private var lastRestartTime = Date.distantPast
    private var restartWorkItem: DispatchWorkItem?
    /// 本次重启是不是“报错引起的”：scheduleRestart 时带进来，
    /// restartRecognition 只对报错重启计熔断。
    private var pendingRestartIsError = false
    /// 本次重启是谁触发的（识别自然收尾 / 识别报错 / 6 秒没新识别 /
    /// 8 秒没推进）：scheduleRestart 时带进来，restartRecognition
    /// 记到 lastRestartReason，进诊断行。
    private var pendingRestartReason = ""
    /// 最近一次重启的原因（诊断区显示），重启时位置和 preservedTail
    /// 不丢，只记原因。
    private var lastRestartReason = ""

    /// 上次收到“新”识别文本的时间（文本真的变了才刷新）。
    /// 系统反复回放同一段旧文本不算新，不能靠它续命。
    private var lastNewResultTime = Date()
    /// 上次确认推进的时间（墙钟）：predicted 最多据此预测 1 秒。
    private var lastConfirmTime = Date()
    /// 该任务累计的识别文本（每次回调是累计文本，拿它判断新旧，
    /// 不要拿总长度去算语速——partial 全文每次回调都重复累加）。
    private var taskRecognizedText = ""
    /// 该任务累计的音频秒数（录像链路用 CMSampleBuffer 的 PTS /
    /// duration 累加，建立独立音频时间轴）。
    private var taskAudioSeconds: Double = 0
    /// 最近一帧录像音频的 PTS（秒），诊断用。
    private var lastAudioPTS: Double = 0
    private var rateEstimator = SpeechRateEstimator()
    private var followStartTime = Date()
    /// 最近一次对齐的结果（诊断日志用）：匹配在全局稿件里的
    /// 起点、长度、置信度。对不上时起点 -1、置信度 0。
    private var lastMatchStart: Int = -1
    private var lastMatchLength: Int = 0
    private var lastMatchConfidence: Double = 0
    /// 当前任务开始的墙钟时间：任务跑满 30 秒就主动重建防衰减
    /// （见看门狗）。beginRecognition 里刷新。
    private var taskStartTime = Date()
    /// 最近一次回调的归一化文本（只含原文最近 400 字，有界、不会
    /// 越攒越长）：供对齐和看门狗进度重试用。全文归一化是 O(n) 且
    /// n 随录音一直涨，是灵敏度衰减的根因之一，改掉它。
    private var recentNormalizedText = ""

    /// 录像时调用：阻止还没完成的授权回调在录像中途启动 AVAudioEngine。
    func setEngineSuspended(_ value: Bool) {
        engineSuspended = value
    }

    // MARK: - 启动 / 停止

    /// 录像开始时调用：把跟读从 AVAudioEngine 麦克风切到录像音频流。
    /// 严格按生命周期走：先停旧音频输入（引擎）、停旧任务、
    /// 建新 request/task、重置该任务文本累计，再开始新音频输入。
    /// 预览和录像绝不共用同一个 recognitionRequest：AVCapture
    /// 音频时间戳不连续会让旧识别内部悄悄重置、bestTranscription
    /// 被清空从头识别；两路音频交错喂给同一个 request 也会污染识别。
    /// 只保留全局稿件进度（confirmedPosition 等三个位置都不重置）。
    func switchToExternalAudio() {
        guard !usingExternalAudio else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        usingExternalAudio = true
        audioSource = .capture
        statusMessage = "录像中跟读：按你的语速跟。"
        guard followingActive else { return }
        teardownRecognitionTask()
        resetTaskAccumulators()
        beginRecognition()
    }

    /// 录像音频流的回调入口（首选）：CameraManager 把
    /// AVCaptureAudioDataOutput 收到的每一帧 CMSampleBuffer 直接
    /// 交给识别，不要自己转 PCM——request.appendAudioSampleBuffer
    /// 本来就是干这个的，转 PCM 会丢掉 PTS、还容易把采样率/声道搞错。
    /// 录像链路的采样率/声道以 CMSampleBuffer 自带的格式描述为准。
    /// 注意：SFSpeech 不正确处理立体声 PCM，CameraManager 只在
    /// 单声道时走这条路，非单声道走 PCM 回落（feedAudioBuffer）。
    func feedAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard usingExternalAudio, let request = recognitionRequest else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        // 累计音频秒数（Run #50 真机：50.5 秒了音频还是 0.0s，
        // PTS 却在走，语速和“几秒没识别”的判断都跟着错）。
        // 根因：采集音频缓冲的 CMSampleBufferGetDuration 常为无效值，
        // 旧代码只认它，累加永远是 0。
        // 三档回落，只计一次：采样点数/采样率 -> duration -> PTS 差值。
        var frameDuration = CMSampleBufferGetDuration(sampleBuffer).seconds
        if !(frameDuration > 0 && frameDuration < 1.0),
           let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
           asbd.pointee.mSampleRate > 0 {
            let fromSamples = Double(CMSampleBufferGetNumSamples(sampleBuffer)) / asbd.pointee.mSampleRate
            if fromSamples > 0 && fromSamples < 1.0 { frameDuration = fromSamples }
        }
        if frameDuration > 0, frameDuration < 1.0 {
            taskAudioSeconds += frameDuration
        } else if lastAudioPTS > 0, pts > lastAudioPTS, pts - lastAudioPTS < 1.0 {
            // PTS 是绝对时间（20 万秒量级），差值才是帧长。
            taskAudioSeconds += pts - lastAudioPTS
        }
        lastAudioPTS = pts
        request.appendAudioSampleBuffer(sampleBuffer)
    }

    /// PCM 回落入口（非单声道音频时 CameraManager 走这里）。
    /// 同样只喂当前任务的 request，切流空档里 request 还没建好
    /// 就丢弃这帧，不要喂给旧任务。
    func feedAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard usingExternalAudio, let request = recognitionRequest else { return }
        let duration = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)
        if duration > 0, duration < 1.0 {
            taskAudioSeconds += duration
        }
        request.append(buffer)
    }

    func startFollowing(sentences: [String]) {
        self.sentences = sentences
        // 建立全局稿件字符索引：统一用 [Character] 下标，不混
        // String.count / UTF-16 / UTF-8。三个位置都是这个索引里的偏移。
        var offset = 0
        var built: [ScriptSentence] = []
        for sentence in sentences {
            let normalized = ScriptAligner.normalize(sentence)
            let chars = Array(normalized)
            built.append(ScriptSentence(text: sentence, normalized: normalized, chars: chars, startOffset: offset))
            offset += chars.count
        }
        self.scriptSentences = built
        self.globalChars = Array(built.flatMap { $0.chars })
        self.currentSentenceIndex = 0
        self.currentCharIndex = 0
        self.confirmedPosition = 0
        self.predictedPosition = 0
        self.displayPosition = 0
        self.followStartTime = Date()
        self.lastNewResultTime = Date()
        self.lastConfirmTime = Date()
        self.usingExternalAudio = false
        self.audioSource = .mic
        self.engineSuspended = false
        self.followingActive = true
        self.consecutiveFailedRestarts = 0
        self.restartCount = 0
        self.lastRestartReason = ""
        self.lastStopReason = ""
        self.preservedTail = ""
        self.followState = "正在启动…"
        self.estimatedCharsPerSecond = 3.5
        self.rateEstimator.reset()
        self.measuredWordsPerMinute = 210
        self.taskRecognizedText = ""
        self.taskAudioSeconds = 0
        self.lastAudioPTS = 0
        self.diagnosticLine = ""
        self.startDisplayTimer()

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.followingActive else { return }
                guard status == .authorized else {
                    self.statusMessage = "语音识别权限未打开，跟读不可用，已自动切到匀速模式。"
                    self.followState = "已停：语音识别未授权"
                    self.followingActive = false
                    self.displayTimer?.invalidate()
                    self.displayTimer = nil
                    return
                }
                self.beginRecognition()
            }
        }
    }

    /// 回到开头：句序号、句内字数和三个位置一起清零。
    func resetToStart() {
        confirmedPosition = 0
        predictedPosition = 0
        displayPosition = 0
        rateEstimator.reset()
        estimatedCharsPerSecond = 3.5
        currentSentenceIndex = 0
        currentCharIndex = 0
        syncIndicesFromDisplay()
    }

    /// 手动“重试跟读”：从当前确认位置续上，不从头来。
    /// 熔断停了、或者用户觉得跟读卡住了，点一下就恢复。
    func retryFollowing() {
        let savedConfirmed = confirmedPosition
        lastStopReason = ""
        followState = "手动重试中…"
        startFollowing(sentences: sentences)
        confirmedPosition = min(savedConfirmed, globalChars.count)
        predictedPosition = Double(confirmedPosition)
        displayPosition = Double(confirmedPosition)
        lastConfirmTime = Date()
        syncIndicesFromDisplay()
    }

    // MARK: - 识别任务生命周期（串行：只在主队列上建/拆任务）

    /// 只拆旧任务，不动全局稿件进度（confirmed/predicted/display
    /// 和语速估算器都不重置），续着读。
    private func teardownRecognitionTask() {
        recognitionGeneration += 1
        restartWorkItem?.cancel()
        restartWorkItem = nil
        recognitionTask?.cancel()
        recognitionRequest?.endAudio()
        recognitionTask = nil
        recognitionRequest = nil
    }

    /// 重置“该任务”的累计量：文本累计、音频秒数、PTS。
    /// endAudio 后的 request 不能再追加，旧任务的文本累计也不能
    /// 带到新任务里——否则新任务一上来就以为已经认了几百字。
    /// recentNormalizedText 也清掉：新任务的识别文本从头开始攒，
    /// 旧任务的尾部只留 preservedTail（归一化后 120 字）做兜底。
    private func resetTaskAccumulators() {
        taskRecognizedText = ""
        recentNormalizedText = ""
        taskAudioSeconds = 0
        lastAudioPTS = 0
    }

    private func beginRecognition() {
        guard followingActive else { return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable else {
            statusMessage = "语音识别当前不可用，已自动切到匀速模式。"
            lastStopReason = "语音识别不可用"
            followState = "已停：识别不可用"
            followingActive = false
            displayTimer?.invalidate()
            displayTimer = nil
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
        let sourceName = audioSource == .capture ? "录像音频" : "麦克风"
        // 新任务计时起点：跑满 30 秒看门狗会主动重建防衰减。
        taskStartTime = Date()

        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let request = recognitionRequest else { return }
        request.shouldReportPartialResults = true
        // 中文按任务上下文提示：把稿子从当前确认句开始的后 10 句
        // 当作上下文，提高识别准确率（重启后也一样，上下文跟着进度走）。
        let confirmedSentence = sentenceIndex(at: confirmedPosition)
        request.contextualStrings = Array(sentences.dropFirst(confirmedSentence).prefix(10))

        if audioSource == .mic {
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
            // 旧任务晚到的回调：已经重启/切流过，generation 对不上，
            // 一律丢弃，不处理、不重启、不记日志。
            guard generation == self.recognitionGeneration else { return }
            if let result {
                DispatchQueue.main.async {
                    guard generation == self.recognitionGeneration else { return }
                    self.handleRecognitionResult(result, generation: generation, sourceName: sourceName)
                }
            }
            if error != nil {
                // 任务结束/出错是常态（静音收尾、到约 1 分钟上限、断网抖动）。
                // 只有 error 单独出现（没有 isFinal 结果）才算一次失败重启。
                DispatchQueue.main.async {
                    guard generation == self.recognitionGeneration else { return }
                    if result?.isFinal == true { return }
                    self.lastStopReason = "识别任务结束/出错"
                    self.scheduleRestart(delay: 0.5, isError: true, reason: "识别报错")
                }
            }
        }
        isListening = true
        followState = "在听"
        statusMessage = "跟读中：读到哪，词就滚到哪。"
        startWatchdog()
    }

    /// 每次识别回调的处理（主队列）：只认“新”文本，只认对齐，
    /// 识别文本和当前稿件位置不一致时，禁止预测器继续前进。
    private func handleRecognitionResult(_ result: SFSpeechRecognitionResult,
                                         generation: Int,
                                         sourceName: String) {
        let text = result.bestTranscription.formattedString
        // 界面只显示最近 20 字（RecorderView 取 suffix(20)），这里也只
        // 留最近 200 字：全文塞进 @Published 每次回调都触发界面比对，
        // 文越长越慢，是灵敏度衰减的根因之一。全文只留在 taskRecognizedText
        // 里判断“文本变没变”，不进界面、不进匹配。
        recognizedText = String(text.suffix(200))
        // 音频时间：segment 的 timestamp/duration 是音频时间轴，
        // 不是回调到达的墙钟时间。没有 segment 就用该任务累计的
        // 音频秒数（录像链路按 PTS/采样点数累加）。
        // Run #50 真机：segment 时间经常是 0（空 segment 或刚起步），
        // 而旧代码只认 segment，诊断“音频 0.0s”、语速估算也跟着
        // 停在默认值 3.5 字/秒。取两者的最大值：哪个在走就信哪个，
        // 两个都不走时才停在 0。
        let segmentTime = result.bestTranscription.segments.last.map { $0.timestamp + $0.duration } ?? 0
        let audioTime = max(segmentTime, taskAudioSeconds)
        // 只有文本真的变了才算“新识别结果”：partial 是累计文本，
        // 系统会反复回放同一段旧文本，旧代码每次回调都刷新时间、
        // 还拿总长度去算语速，语速就是这么爆表的。
        let isNewText = text != taskRecognizedText
        if isNewText {
            taskRecognizedText = text
            lastNewResultTime = Date()
            // 收到任何新结果就清零失败计数：能出结果就不算“起不来”。
            consecutiveFailedRestarts = 0
            // 滑动窗口：只归一化原文最近 400 字做匹配。旧代码对全文
            // 归一化，O(n) 且 n 随录音一直涨，越往后每次回调越慢；
            // 对齐本来就只用尾部 40 字、长尾重对也只用后 160 字，
            // 400 字原文绰绰有余，匹配结果和全文归一化完全一致。
            let recentNormalized = ScriptAligner.normalize(String(text.suffix(400)))
            recentNormalizedText = recentNormalized
            preservedTail = String(recentNormalized.suffix(120))
            followState = "在听"
            alignAndConfirm(normalizedText: recentNormalized,
                             audioTime: audioTime,
                             isFinal: result.isFinal,
                             sourceName: sourceName)
        }
        logDiagnostic(textLength: text.count,
                      audioTime: audioTime,
                      isFinal: result.isFinal,
                      isNewText: isNewText,
                      generation: generation,
                      sourceName: sourceName)
        // 识别结果正常结束（说完一段停顿后系统收尾）：任务马上就没了，
        // 不断跟读就立刻重启一个，别等看门狗。isFinal 同一次回调里
        // error 也可能非空，那是正常收尾的附带错误，不是真报错。
        if result.isFinal {
            scheduleRestart(delay: 0.3, isError: false, reason: "识别自然收尾")
        }
    }

    // MARK: - 对齐确认：识别文本 -> confirmedPosition（唯一权威）

    private func alignAndConfirm(normalizedText: String,
                                 audioTime: Double,
                                 isFinal: Bool,
                                 sourceName: String) {
        // 识别文本只取尾部 40 字。重启后新任务的第一批结果很短，
        // 把上一个任务的尾部也拼进来兜底，位置照样能续上。
        var tail = Array(normalizedText.suffix(40))
        if tail.count < 6, !preservedTail.isEmpty {
            tail = Array((preservedTail + normalizedText).suffix(40))
        }
        guard let match = ScriptAligner.align(recognizedTail: tail,
                                              globalChars: globalChars,
                                              confirmed: confirmedPosition) else {
            // 对不上：确认位置不动，预测器也不许前进——识别文本和
            // 当前稿件位置不一致时，禁止预测器继续前进。
            lastMatchStart = -1
            lastMatchLength = 0
            lastMatchConfidence = 0
            lastStopReason = "识别没对上稿子，位置不动"
            return
        }
        lastMatchStart = match.position - match.length
        lastMatchLength = match.length
        lastMatchConfidence = match.confidence
        // 位置只往前。
        guard match.position > confirmedPosition else { return }
        // 单次跳跃：<= 30 字直接接受；> 30 字不能一刀切拒绝——
        // Run #50 真机：确认 92、匹配 @109+25=134，跳 42 字、置信度
        // 0.96，照旧规则被拒，高亮就卡死在 92 不动了。而这 42 字
        // 是“识别滞后 4 秒回来一大段”的正常情况，不是乱跳。
        // 分两档放行，都要求高置信度 + 从确认位置连续接上：
        //   A) 尾部匹配本身就是从确认位置附近连续开始的
        //      （匹配起点 <= 确认位置 + 2），置信度 >= 0.9：接受。
        //   B) 尾部匹配起点在确认位置后面（滞后回来时尾部只剩后
        //      半段，起点 109 在确认 92 后面 17 字）：拿更长的识别
        //      文本（后 160 字）重对一次。长文本如果从确认位置
        //      附近连续覆盖到新位置（匹配起点 <= 确认位置 + 5，
        //      且覆盖了确认位置），就是滞后回来的连续文本，接受；
        //      真乱跳（跳到不相干的句子）长文本对不上起点，照样拒绝。
        let jump = match.position - confirmedPosition
        if jump > 30 {
            let matchStart = match.position - match.length
            let directContinuation = matchStart <= confirmedPosition + 2
                && match.confidence >= 0.90
            if directContinuation {
                acceptMatch(match, audioTime: audioTime)
                return
            }
            if let longMatch = longContinuationMatch(normalizedText: normalizedText) {
                acceptMatch(longMatch, audioTime: audioTime)
                return
            }
            lastStopReason = "识别跳跃 \(jump) 字 > 30，已拒绝"
            return
        }
        acceptMatch(match, audioTime: audioTime)
    }

    /// 用更长的识别文本（后 160 字，基本是本任务至今的全文）重对一次，
    /// 只认“从确认位置连续接上”的大跳：匹配起点 <= 确认位置 + 5
    /// （匹配段覆盖了确认位置，或紧挨着它开始）、置信度 >= 0.9、
    /// 长度 >= 10。起点远在确认位置后面的，一律不认——那才是真乱跳。
    private func longContinuationMatch(normalizedText: String) -> (position: Int, length: Int, confidence: Double)? {
        let longTail = Array(normalizedText.suffix(160))
        guard let match = ScriptAligner.align(recognizedTail: longTail,
                                              globalChars: globalChars,
                                              confirmed: confirmedPosition) else { return nil }
        let matchStart = match.position - match.length
        guard match.position > confirmedPosition,
              matchStart <= confirmedPosition + 5,
              match.confidence >= 0.90,
              match.length >= 10 else { return nil }
        return match
    }

    /// 确认一次对齐：推进 confirmed、刷新预测/语速/诊断，清掉停的原因。
    private func acceptMatch(_ match: (position: Int, length: Int, confidence: Double),
                             audioTime: Double) {
        lastMatchStart = match.position - match.length
        lastMatchLength = match.length
        lastMatchConfidence = match.confidence
        confirmedPosition = match.position
        lastConfirmTime = Date()
        lastStopReason = ""
        predictedPosition = Double(confirmedPosition)
        // 语速：新增稳定字符 / 音频时间差，中值滤波，夹在 2~5 字/秒。
        rateEstimator.add(audioTime: audioTime, position: Double(confirmedPosition))
        estimatedCharsPerSecond = rateEstimator.rate
        measuredWordsPerMinute = min(300.0, max(120.0, rateEstimator.rate * 60.0))
    }

    /// 诊断日志：每次识别回调记一行。只保留最近 50 行在内存里，
    /// 界面上显示最新一行，截图回来就能看到底是哪一步停了。
    private func logDiagnostic(textLength: Int,
                               audioTime: Double,
                               isFinal: Bool,
                               isNewText: Bool,
                               generation: Int,
                               sourceName: String) {
        let elapsed = Date().timeIntervalSince(followStartTime)
        let restartInfo = restartCount > 0 ? String(format: " 重启%d次(%@)", restartCount, lastRestartReason) : ""
        let line = String(format: "%.1fs gen%d %@ PTS%.1f 音频%.1fs %@ 文%d字 匹配@%d+%d 置信%.2f 确认%d 预测%.0f 显示%.0f 语速%.1f字/秒%@",
                          elapsed, generation, sourceName, lastAudioPTS, audioTime,
                          isFinal ? "final" : (isNewText ? "新" : "重复"),
                          textLength, lastMatchStart, lastMatchLength, lastMatchConfidence,
                          confirmedPosition, predictedPosition, displayPosition,
                          estimatedCharsPerSecond, restartInfo)
        diagnosticLine = line
        diagnosticLog.append(line)
        if diagnosticLog.count > 50 { diagnosticLog.removeFirst(diagnosticLog.count - 50) }
    }

    private var diagnosticLog: [String] = []

    /// 停止跟读并彻底释放麦克风。
    /// 录像中切到外部音频流时，AVAudioEngine 早就停了，这里不再重复停它。
    func stopFollowing() {
        followingActive = false
        followState = "已停"
        displayTimer?.invalidate()
        displayTimer = nil
        if lastStopReason.isEmpty { lastStopReason = "手动停止" }
        restartWorkItem?.cancel()
        restartWorkItem = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        teardownRecognitionTask()
        if !usingExternalAudio {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        usingExternalAudio = false
        audioSource = .mic
        isListening = false
        // 匀速回落的语速用语速估算器（已夹在 2~5 字/秒）。
        measuredWordsPerMinute = min(300.0, max(120.0, estimatedCharsPerSecond * 60.0))
    }

    // MARK: - 自动重启（任务结束 / 长时间没新结果 / 定期重建防衰减）

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening else { return }
            // 6 秒没“新”识别结果才重启：用户停顿想词是常事，
            // 4 秒就重启会把任务反复拆了又建。重启也不重置位置，
            // 保留 preservedTail，续着读。注意用 lastNewResultTime：
            // 系统反复回放旧文本不算新，不能靠它续命。
            if Date().timeIntervalSince(self.lastNewResultTime) > 6.0 {
                self.lastStopReason = "6 秒没新识别结果"
                self.scheduleRestart(delay: 0.1, isError: false, reason: "看门狗:6秒没新识别")
                return
            }
            // 定期重建防衰减（Run #54 最高优）：识别任务越跑越久，
            // partial 结果延迟越大、离约 1 分钟上限越近，灵敏度就是
            // 这么随时间衰减的。任务每跑满 30 秒主动重建一次，不等
            // 它自己断：只换 request/task，confirmed/predicted/display
            // 和 preservedTail 都保留，位置不丢；重建间隔 30 秒，中间
            // 的识别空档不到半秒。长稿读 3 分钟会重建约 6 次，诊断行
            // 里能看到每次的原因。用户停顿想词时也会重建一次，代价
            // 只是重建本身，续读不受影响。
            if Date().timeIntervalSince(self.taskStartTime) > 30.0 {
                self.lastStopReason = "识别任务已跑 30 秒，定期重建防衰减"
                self.scheduleRestart(delay: 0.1, isError: false, reason: "定期重建防衰减")
                return
            }
            // 进度看门狗：识别文本一直在来、位置却 8 秒没推进
            // （反复被拒、高亮卡住——就是 Run #50 的样子），
            // 先用最近文本再对一次长尾，还对不上才重启任务。
            // 用户光停顿想词时不会触发：那时新文本也不来。
            // 注意：这里用 recentNormalizedText（有界的最近 400 字），
            // 不要再对全文归一化——全文越攒越长，越往后越慢。
            if Date().timeIntervalSince(self.lastConfirmTime) > 8.0,
               Date().timeIntervalSince(self.lastNewResultTime) <= 8.0,
               !self.recentNormalizedText.isEmpty {
                self.alignAndConfirm(normalizedText: self.recentNormalizedText,
                                     audioTime: self.taskAudioSeconds,
                                     isFinal: false,
                                     sourceName: self.audioSource == .capture ? "录像音频" : "麦克风")
                if Date().timeIntervalSince(self.lastConfirmTime) > 8.0 {
                    self.lastStopReason = "8 秒位置没推进"
                    self.scheduleRestart(delay: 0.1, isError: false, reason: "看门狗:8秒没推进")
                }
            }
        }
    }

    private func scheduleRestart(delay: TimeInterval, isError: Bool, reason: String = "") {
        guard followingActive else { return }
        // 防抖：1 秒内不重复排队重启。
        if Date().timeIntervalSince(lastRestartTime) < 1.0, restartWorkItem != nil { return }
        restartWorkItem?.cancel()
        pendingRestartIsError = isError
        pendingRestartReason = reason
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
        // 阈值 20 次；收到任何新结果都会清零（见识别回调）。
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
        // 记下这次重启是谁触发的，进诊断行：下次截图一眼看出是
        // 识别自然收尾、报错、还是看门狗（6 秒没新识别 / 8 秒没推进）。
        // Run #53 只看到“重启 1 次、gen5”，不知道是谁触发的。
        lastRestartReason = pendingRestartReason.isEmpty ? "未注明" : pendingRestartReason
        pendingRestartReason = ""
        followState = "重启识别中…"
        // 新任务给一个全新的静默宽限：不重置的话，看门狗下次
        // tick（2 秒后）看到 lastNewResultTime 还是 6 秒前，
        // 会立刻又排一次重启，死循环每 2 秒拆建一次任务。
        // lastConfirmTime 不重置：位置没推进就是没推进，别假装有进度。
        lastNewResultTime = Date()
        // 语速估算器清零重算：新任务的音频时钟从 0 开始，旧任务的
        // 采样点和速率（比如卡在上限的 8.0）绝不能带到新任务里，
        // 否则新任务一上来、位置刚续上就又算出爆表语速。
        // 只清估算器，不动全局稿件进度（confirmed/predicted/display
        // 和 preservedTail 都保留，续着读）。
        rateEstimator.reset()
        estimatedCharsPerSecond = rateEstimator.rate
        measuredWordsPerMinute = rateEstimator.rate * 60.0
        // 只拆旧任务、重置该任务累计量，不动全局稿件进度和语速。
        teardownRecognitionTask()
        resetTaskAccumulators()
        // 麦克风模式：重启前先停引擎、拆 tap，beginRecognition
        // 会重新装 tap、重新启动；不停的话重复 start 可能冲突。
        // 录像模式不用动引擎（早就停了，音频走 AVCapture）。
        if audioSource == .mic {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        beginRecognition()
    }

    // MARK: - TeleprompterTracker：confirmed / predicted / display 三个位置分开

    private func sentenceIndex(at globalPosition: Int) -> Int {
        for (i, sentence) in scriptSentences.enumerated() {
            if globalPosition < sentence.endOffset { return i }
        }
        return max(0, scriptSentences.count - 1)
    }

    /// 把显示位置换算回句序号/句内字数。位置只往前、不往后退。
    private func syncIndicesFromDisplay() {
        let pos = Int(displayPosition)
        var index = 0
        var char = 0
        for (i, sentence) in scriptSentences.enumerated() {
            if pos < sentence.endOffset || i == scriptSentences.count - 1 {
                index = i
                char = max(0, min(sentence.chars.count, pos - sentence.startOffset))
                break
            }
        }
        currentSentenceIndex = index
        currentCharIndex = char
    }

    /// 显示平滑定时器（每 0.1 秒）：display 逐字向 predicted 追赶。
    /// predicted 最多超前 confirmed 8 个字、最多预测 1 秒没识别就停；
    /// 超过 1 秒没确认推进，predicted 就回到 confirmed，display
    /// 随后也停在 confirmed，不会自己往前跑。
    /// Run #54：旧追赶差距 > 30 字按 20 字/秒冲、> 10 字按 10 字/秒冲，
    /// 差距超 3 句还直接贴到句首——识别成段回来（一次确认跳 20 字），
    /// 显示就成段跳，看起来一跳一跳的，不像芦笋逐字走。
    /// 新做法：确认位置可以跳，显示位置绝不跳。追赶速度按差距分级，
    /// 但最高只到 6 字/秒（正常口播上限 5 字/秒再多留一点追赶余量），
    /// 高亮经 displayPosition 换算，逐字亮、不整句一起亮、不贴句首。
    /// 代价：一次确认跳 40 字，显示要 7 秒左右才追上——但这 40 字
    /// 本来就是用户过去几秒已经读过的，显示按正常语速补走才是对的，
    /// 冲过去反而超前、和嘴对不上。
    private func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.followingActive, self.isListening else { return }
            self.secondsSinceNewText = Date().timeIntervalSince(self.lastNewResultTime)
            let sinceConfirm = Date().timeIntervalSince(self.lastConfirmTime)
            if sinceConfirm <= 1.0 {
                // 最多预测 1 秒：confirmed + 语速×时间，再夹到 +8 字。
                self.predictedPosition = min(Double(self.confirmedPosition) + 8.0,
                                             Double(self.confirmedPosition) + self.estimatedCharsPerSecond * sinceConfirm)
            } else {
                // 超过 1 秒没确认推进：预测停，回到 confirmed。
                self.predictedPosition = Double(self.confirmedPosition)
            }
            // display 向 predicted 逐字追赶，速度按差距分级、封顶 6 字/秒。
            if self.displayPosition > self.predictedPosition {
                self.displayPosition = self.predictedPosition
            } else {
                let diff = self.predictedPosition - self.displayPosition
                if diff < 0.05 {
                    self.displayPosition = self.predictedPosition
                } else {
                    // 差距越大追得越快，但绝不冲：> 20 字 6 字/秒，
                    // > 10 字 5 字/秒，> 5 字 4 字/秒，小差距 3 字/秒。
                    // 每 tick 最多前进 0.6 字，高亮约每两三 tick 亮一字。
                    let maxStep: Double
                    if diff > 20 { maxStep = 0.6 }       // 6 字/秒
                    else if diff > 10 { maxStep = 0.5 }  // 5 字/秒
                    else if diff > 5 { maxStep = 0.4 }   // 4 字/秒
                    else { maxStep = 0.3 }               // 3 字/秒
                    let step = min(diff * 0.35, maxStep)
                    self.displayPosition += step
                }
            }
            self.syncIndicesFromDisplay()
        }
    }
}
