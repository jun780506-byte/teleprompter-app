import AVFoundation
import Foundation
import Speech

// MARK: - 智能跟读管理器（iOS Speech 框架，免费、系统自带）
//
// 流程：麦克风 -> AVAudioEngine -> SFSpeechRecognizer(zh-CN) 实时识别
// -> 把识别到的文字和稿子逐句做归一化匹配 -> 定位到当前句 -> 通知界面滚动高亮。
// 停顿就停（没新识别结果就不推进），读得快就跟得快，读错/跳词时用“最长公共
// 前缀 + 滑动窗口”重新定位。识别不可用、没权限、没网（中文识别需联网或已下载
// 语言模型）时，调用方回落到匀速模式，不要卡住用户。

final class SpeechFollowManager: NSObject, ObservableObject {
@Published var currentSentenceIndex: Int = 0
@Published var isListening = false
@Published var recognizedText = ""
@Published var statusMessage = ""
/// 最近一次成功跟读测到的语速（字/分钟），供画中画/匀速回落时参考
@Published var measuredWordsPerMinute: Double = 240

private var recognizer: SFSpeechRecognizer?
private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
private var recognitionTask: SFSpeechRecognitionTask?
private let audioEngine = AVAudioEngine()

private var sentences: [String] = []
private var normalizedSentences: [String] = []
private var lastMatchTime = Date()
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

/// 录像时调用：阻止还没完成的授权回调在录像中途启动 AVAudioEngine。
func setEngineSuspended(_ value: Bool) {
engineSuspended = value
}
/// 防跳确认：同一个目标句要连续两次识别都对上才推进，避免识别抖动乱跳
private var pendingIndex: Int?
private var pendingCount = 0

var isAvailable: Bool {
SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) != nil
}

// MARK: - 启动 / 停止

/// 录像开始时调用：把跟读从 AVAudioEngine 麦克风切到录像音频流。
/// 识别任务和 request 都不重建，当前句也不重置，只是换个音频来源，
/// 所以录像中跟读不断，继续按实际语速跟（说快它快、说慢它慢）。
func switchToExternalAudio() {
guard recognitionRequest != nil else { return }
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
self.usingExternalAudio = false
self.engineSuspended = false
self.pendingIndex = nil
self.pendingCount = 0

SFSpeechRecognizer.requestAuthorization { [weak self] status in
DispatchQueue.main.async {
guard let self else { return}
guard status == .authorized else {
self.statusMessage = "语音识别权限未打开，跟读不可用，已自动切到匀速模式。"
return
}
self.beginRecognition()
}
}
}

private func beginRecognition() {
guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
recognizer.isAvailable else {
statusMessage = "语音识别当前不可用，已自动切到匀速模式。"
return
}
// 录像已经开始、跟读还没启动时，授权回调晚到了也不启动引擎，
// 避免引擎和录像两路音频同时喂识别；录像中用匀速回落顶着。
guard !engineSuspended else {
statusMessage = "录像中跟读暂不可用，已按你的语速匀速滚动。"
return
}
self.recognizer = recognizer

recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
guard let request = recognitionRequest else { return}
request.shouldReportPartialResults = true
// 中文按任务上下文提示：把稿子前几句当作上下文，提高识别准确率
request.contextualStrings = Array(sentences.prefix(10))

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
return
}

recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
guard let self else { return}
if let result {
let text = result.bestTranscription.formattedString
DispatchQueue.main.async {
self.recognizedText = text
self.matchRecognizedText(text)
}
}
if error != nil {
DispatchQueue.main.async { self.stopFollowing()}
}
}
isListening = true
statusMessage = "跟读中：读到哪，词就滚到哪。"
}

/// 停止跟读并彻底释放麦克风。
/// 录像中切到外部音频流时，AVAudioEngine 早就停了，这里不再重复停它。
func stopFollowing() {
if !usingExternalAudio {
audioEngine.stop()
audioEngine.inputNode.removeTap(onBus: 0)
}
usingExternalAudio = false
pendingIndex = nil
pendingCount = 0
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

// MARK: - 匹配：识别文字 -> 当前句

private func matchRecognizedText(_ text: String) {
let normalized = Self.normalize(text)
guard !normalized.isEmpty, !normalizedSentences.isEmpty else { return }

// 策略：从当前句开始往后最多看 5 句，找识别文本尾部和哪句重叠最多。
// 读错一两个字不怕（用包含/前缀匹配），跳了一句也能直接跳过去重新定位。
let startIndex = min(currentSentenceIndex, normalizedSentences.count - 1)
var bestIndex = currentSentenceIndex
var bestScore = 0
for offset in 0..<min(5, normalizedSentences.count - startIndex) {
let index = startIndex + offset
let score = Self.matchScore(recognized: normalized, sentence: normalizedSentences[index])
if score > bestScore {
bestScore = score
bestIndex = index
}
}
// 灵活跟语速、防跳的推进规则：
// 1) 至少连续对上 3 个字才推进（原来 2 个字太灵敏，识别抖动就乱跳）；
// 2) 一次最多推一句，除非整句都对上了（跳句是真跳过了）；
// 3) 同一个目标句要连续两次识别都对上才推进，避免一次误识别就跳走。
// 这样说快它快（识别一到就推）、说慢它慢（没新识别就不推），不抢跑也不卡住。
let threshold = 3
guard bestScore >= threshold else {
pendingIndex = nil
pendingCount = 0
return
}
var targetIndex = bestIndex
if targetIndex > currentSentenceIndex + 1,
   bestScore < normalizedSentences[targetIndex].count {
targetIndex = currentSentenceIndex + 1
}
if targetIndex != currentSentenceIndex {
if pendingIndex == targetIndex {
pendingCount += 1
} else {
pendingIndex = targetIndex
pendingCount = 1
}
guard pendingCount >= 2 else { return }
pendingIndex = nil
pendingCount = 0
currentSentenceIndex = targetIndex
matchedCharacterCount += bestScore
lastMatchTime = Date()
} else {
pendingIndex = nil
pendingCount = 0
matchedCharacterCount += 1
lastMatchTime = Date()
}
_ = lastMatchTime
}

private static func matchScore(recognized: String, sentence: String) -> Int {
// 识别文本的尾部 40 字里，和该句开头连续相同的字数
let tail = String(recognized.suffix(40))
var score = 0
for (a, b) in zip(tail, sentence) {
if a == b { score += 1} else { break}
}
// 兜底：整句出现在识别文本里也算对上
if score == 0, !sentence.isEmpty, normalizedContains(recognized, sentence) {
return sentence.count
}
return score
}

private static func normalizedContains(_ text: String, _ sentence: String) -> Bool {
// 句子的前 6 个字连续出现在识别文本里
let prefix = String(sentence.prefix(6))
return prefix.count >= 4 && text.contains(prefix)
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
