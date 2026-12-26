import Foundation

// MARK: - 全局稿件字符索引与滑动窗口对齐
//
// 职责：
// 1. 建立全局字符索引 ScriptDocument，统一用归一化后的 [Character] 下标，同时保留
//    到原始句子字符下标的精确映射（originalIndices），保证逐字高亮不漂移。
// 2. 实现基于半全局/局部动态规划（Banded Local DP）的滚动窗口对齐：
//    - 窗口：confirmed 前 20 字 ~ 后 120 字；
//    - 支持错字、漏字、多字及系统拼音同音字容错；
//    - 严格区分“识别滞后回来一大段连续文本”（顺延接纳）与“无关乱跳”（拒绝）；
//    - 对真正跳跃的防死锁两步确认机制：单次疑似跳字先挂起，连续两次以上独立推进一致
//      命中同一前向区域才放行，彻底解决 Run 50/54 中“一次拒跳后永久卡死”的死锁问题。

struct ScriptSentence {
    let text: String
    let chars: [Character]
    let originalIndices: [Int]
    let startOffset: Int

    var endOffset: Int { startOffset + chars.count }

    /// 将全局字符偏移映射为本句内原始字符数组下标（供高亮分段使用）。
    func originalCharCount(forGlobalPosition globalPos: Int) -> Int {
        let normalizedCount = max(0, min(chars.count, globalPos - startOffset))
        guard normalizedCount > 0 else { return 0 }
        let lastOriginalIndex = originalIndices[normalizedCount - 1]
        return lastOriginalIndex + 1
    }
}

struct ScriptDocument {
    let sentences: [ScriptSentence]
    let globalChars: [Character]

    init(sentences rawSentences: [String]) {
        var offset = 0
        var built: [ScriptSentence] = []
        built.reserveCapacity(rawSentences.count)
        for sentence in rawSentences {
            let mapped = TextNormalizer.normalizeWithMapping(sentence)
            built.append(
                ScriptSentence(
                    text: sentence,
                    chars: mapped.chars,
                    originalIndices: mapped.originalIndices,
                    startOffset: offset
                )
            )
            offset += mapped.chars.count
        }
        self.sentences = built
        self.globalChars = built.flatMap { $0.chars }
        TextNormalizer.warmPinyinCache(for: self.globalChars)
    }

    func sentenceIndex(at globalPosition: Int) -> Int {
        for (i, sentence) in sentences.enumerated() {
            if globalPosition < sentence.endOffset {
                return i
            }
        }
        return max(0, sentences.count - 1)
    }

    func sentenceAndReadCount(at globalPosition: Int) -> (sentenceIndex: Int, readOriginalCharCount: Int) {
        sentenceAndReadCount(atDisplayPosition: Double(globalPosition))
    }

    /// 按显示位置（浮点）计算当前句号与本句已读原字符数。
    /// 严格按句推进：停在句末边界（clamped == sentence.endOffset）时仍留在本句末尾，
    /// 绝不提前切到下一句或提前亮下一句首字；只有进入下一句（> sentence.endOffset）才切换。
    func sentenceAndReadCount(atDisplayPosition displayPosition: Double) -> (sentenceIndex: Int, readOriginalCharCount: Int) {
        guard !sentences.isEmpty else { return (0, 0) }
        let clamped = max(0.0, min(displayPosition, Double(globalChars.count)))
        let intPos = Int(clamped)

        for (i, sentence) in sentences.enumerated() {
            let isLast = (i == sentences.count - 1)
            if isLast {
                return (i, sentence.originalCharCount(forGlobalPosition: intPos))
            }
            guard !sentence.chars.isEmpty else { continue }
            if clamped < Double(sentence.endOffset) {
                return (i, sentence.originalCharCount(forGlobalPosition: intPos))
            }
            if clamped == Double(sentence.endOffset) {
                return (i, sentence.text.count)
            }
        }
        return (0, 0)
    }

    func sentenceIndex(atDisplayPosition displayPosition: Double) -> Int {
        guard !sentences.isEmpty else { return 0 }
        let clamped = max(0.0, min(displayPosition, Double(globalChars.count)))
        for (i, sentence) in sentences.enumerated() {
            if i == sentences.count - 1 { return i }
            guard !sentence.chars.isEmpty else { continue }
            if clamped <= Double(sentence.endOffset) {
                return i
            }
        }
        return max(0, sentences.count - 1)
    }
}

struct AlignmentMatch {
    let start: Int
    let end: Int
    let exactMatches: Int
    let homophoneMatches: Int
    let errorCount: Int
    let confidence: Double

    var matchedLength: Int { exactMatches + homophoneMatches }
    var position: Int { end }
}

enum ScriptAligner {
    /// 在指定全局区间 `[windowStart, windowEnd)` 内用局部动态规划把 `recognizedTail`
    /// 对齐到稿件，优先匹配延伸至 `recognizedTail` 最末 0~2 字的最新语音。
    static func align(
        recognizedTail: [Character],
        globalChars: [Character],
        windowStart: Int,
        windowEnd: Int,
        confirmed: Int,
        allowShortImmediatePrefix: Bool = false
    ) -> AlignmentMatch? {
        let wStart = max(0, windowStart)
        let wEnd = min(globalChars.count, windowEnd)
        let wLen = wEnd - wStart
        let tLen = recognizedTail.count
        guard wLen > 0, tLen > 0 else { return nil }

        // DP 矩阵尺寸：(wLen + 1) x (tLen + 1)，常规窗口 140x36 仅 ~5000 次运算，耗时 < 0.1ms
        let cols = tLen + 1
        let totalCells = (wLen + 1) * cols

        var scores = [Double](repeating: 0, count: totalCells)
        var startI = [Int](repeating: 0, count: totalCells)
        var startJ = [Int](repeating: 0, count: totalCells)
        var exactArr = [Int](repeating: 0, count: totalCells)
        var homoArr = [Int](repeating: 0, count: totalCells)
        var errArr = [Int](repeating: 0, count: totalCells)

        for i in 0...wLen {
            let idx = i * cols
            startI[idx] = i
            startJ[idx] = 0
        }
        for j in 0...tLen {
            startI[j] = 0
            startJ[j] = j
        }

        for i in 1...wLen {
            let gChar = globalChars[wStart + i - 1]
            let row = i * cols
            let prevRow = (i - 1) * cols

            for j in 1...tLen {
                let tChar = recognizedTail[j - 1]
                let cell = row + j

                let isExact = (gChar == tChar)
                let isHomo = !isExact && TextNormalizer.areHomophones(gChar, tChar)

                let diagReward: Double
                if isExact {
                    diagReward = 2.0
                } else if isHomo {
                    diagReward = 1.25
                } else {
                    diagReward = -1.5
                }

                let diagCell = prevRow + (j - 1)
                let upCell = prevRow + j
                let leftCell = row + (j - 1)

                let diagScore = scores[diagCell] + diagReward
                let upScore = scores[upCell] - 1.65    // 漏字（稿件有、识别少）
                let leftScore = scores[leftCell] - 1.65 // 多字（识别多、稿件少）

                var best = 0.0
                var sI = i
                var sJ = j
                var ex = 0
                var hm = 0
                var er = 0

                if diagScore > best {
                    best = diagScore
                    sI = startI[diagCell]
                    sJ = startJ[diagCell]
                    ex = exactArr[diagCell] + (isExact ? 1 : 0)
                    hm = homoArr[diagCell] + (isHomo ? 1 : 0)
                    er = errArr[diagCell] + ((isExact || isHomo) ? 0 : 1)
                }
                if upScore > best {
                    best = upScore
                    sI = startI[upCell]
                    sJ = startJ[upCell]
                    ex = exactArr[upCell]
                    hm = homoArr[upCell]
                    er = errArr[upCell] + 1
                }
                if leftScore > best {
                    best = leftScore
                    sI = startI[leftCell]
                    sJ = startJ[leftCell]
                    ex = exactArr[leftCell]
                    hm = homoArr[leftCell]
                    er = errArr[leftCell] + 1
                }

                scores[cell] = best
                startI[cell] = sI
                startJ[cell] = sJ
                exactArr[cell] = ex
                homoArr[cell] = hm
                errArr[cell] = er
            }
        }

        // 只考虑覆盖到识别尾部末尾（距末尾 <= 2 字）的对齐终点，避免被早先重复词条拉住
        let minTailEnd = max(1, tLen - 2)
        var bestCandidate: (score: Double, match: AlignmentMatch)?

        for i in 1...wLen {
            let row = i * cols
            for j in minTailEnd...tLen {
                let cell = row + j
                let rawScore = scores[cell]
                guard rawScore > 0 else { continue }

                let sI = startI[cell]
                let sJ = startJ[cell]
                let ex = exactArr[cell]
                let hm = homoArr[cell]
                let er = errArr[cell]
                let matched = ex + hm

                let globalStart = wStart + sI
                let globalEnd = wStart + i
                let spanLen = max(globalEnd - globalStart, j - sJ)
                guard spanLen > 0 else { continue }

                let effectiveMatches = Double(ex) + 0.85 * Double(hm)
                let confidence = min(1.0, effectiveMatches / Double(spanLen))

                // 常规要求 >= 5 字、置信度 >= 0.75（且至少 3 个精确字）；
                // 用户习惯定制（2026-12-11“定制点，别卡了”）：对上 2 个字就跟，不等整句、不等多次确认。
                // 在紧贴 confirmed 起步时，允许 >= 2 个连续精确字直接启动（仍要求零错字且置信度 >= 0.90）。
                let isImmediatePrefix = allowShortImmediatePrefix
                    && globalStart <= confirmed + 1
                    && ex >= 2
                    && er == 0
                    && confidence >= 0.90

                if !isImmediatePrefix {
                    guard matched >= 5, ex >= 3, confidence >= 0.75 else { continue }
                }

                // 综合评分：匹配得分 + 末尾贴合奖励 - 远距离轻微惩罚（平局时优先靠近 confirmed）
                let recencyBonus = Double(j == tLen ? 1.2 : (j == tLen - 1 ? 0.4 : 0.0))
                let jumpDist = max(0, globalEnd - confirmed)
                let distancePenalty = Double(jumpDist) * 0.02
                let finalScore = rawScore + recencyBonus - distancePenalty

                if bestCandidate == nil || finalScore > bestCandidate!.score {
                    bestCandidate = (
                        finalScore,
                        AlignmentMatch(
                            start: globalStart,
                            end: globalEnd,
                            exactMatches: ex,
                            homophoneMatches: hm,
                            errorCount: er,
                            confidence: confidence
                        )
                    )
                }
            }
        }

        return bestCandidate?.match
    }
}
