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
/// 句内当前读到的字数（归一化后的字符数，去标点），供逐字高亮用。
/// 只在当前句内有效；换句时清零。估不准时宁可少报，也不要乱跳。
@Published var currentCharIndex: Int = 0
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
self.currentCharIndex = 0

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

// 灵敏度调高（2026-12-10 真机反馈：上一轮防跳做过头，3 个字 +
// 确认两次才推，跟不上他说话）：
// 1) 对上 2 个字就推进，同一句内对上 1 个字也更新逐字位置；
// 2) 取消“确认两次才推”，识别一出结果就立刻更新，不等下一轮；
// 3) 往前看 8 句、识别尾部取 80 字，读得快、跳了一句也能跟上。
// 防乱跳只留两道底线：一次最多推一句（除非整句都对上了），
// 且目标句必须是识别文本里真实出现的该句开头，不是随便两个字。
let startIndex = min(currentSentenceIndex, normalizedSentences.count - 1)
let tail = String(normalized.suffix(80))
var bestIndex = currentSentenceIndex
var bestScore = 0
for offset in 0..<min(8, normalizedSentences.count - startIndex) {
let index = startIndex + offset
let score = Self.prefixMatchLength(recognizedTail: tail, sentence: normalizedSentences[index])
if score > bestScore {
bestScore = score
bestIndex = index
}
}
// 同一句内的逐字位置：哪怕没推到下一句，也先把当前句读到的字数报出去，
// 高亮马上跟着走，不等换句。
if bestIndex == currentSentenceIndex {
let progress = Self.prefixMatchLength(recognizedTail: tail, sentence: normalizedSentences[currentSentenceIndex])
if progress > 0 {
currentCharIndex = min(progress, normalizedSentences[currentSentenceIndex].count)
matchedCharacterCount += 1
lastMatchTime = Date()
}
return
}
guard bestScore >= 2 else { return }
var targetIndex = bestIndex
if targetIndex > currentSentenceIndex + 1,
   bestScore < normalizedSentences[targetIndex].count {
targetIndex = currentSentenceIndex + 1
}
currentSentenceIndex = targetIndex
// 换句后逐字位置要在新句里重新算（被截到只推一句时，bestScore 是
// 更后面那句的分数，不能直接拿来当新句的已读字数，否则高亮会乱跳）
let targetProgress = Self.prefixMatchLength(recognizedTail: tail, sentence: normalizedSentences[targetIndex])
if targetProgress >= normalizedSentences[targetIndex].count {
currentCharIndex = 0
} else {
currentCharIndex = targetProgress
}
matchedCharacterCount += bestScore
lastMatchTime = Date()
_ = lastMatchTime
}

/// 该句开头连续多少个字出现在识别文本尾部（最长前缀匹配）。
/// 比如识别尾部是“…今天天气很好”，句是“天气很好我们出门”，返回 4。
/// 识别抖动、读错一两个字时，前面连续对上的部分照样能算出来，灵敏度高。
private static func prefixMatchLength(recognizedTail: String, sentence: String) -> Int {
guard !sentence.isEmpty, !recognizedTail.isEmpty else { return 0 }
if recognizedTail.contains(sentence) { return sentence.count }
var best = 0
for length in 1...sentence.count {
let prefix = String(sentence.prefix(length))
if recognizedTail.contains(prefix) { best = length } else { break }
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
