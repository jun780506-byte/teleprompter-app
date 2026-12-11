import Foundation

// MARK: - 位置追踪器（直通快车道 + 确认队列快速滴出 + 零抢跑显示）
//
// Run 57 核心原则（指哪打哪：有把握就快、没把握就停，反应快、定位准，绝不超前）：
// 1. alignedPosition：对齐模块最新确认的权威全局位置（滑动窗口、语速采样、上下文提示以此为准）。
// 2. 直通快车道（snap）：新鲜（距上次确认 <= 1.0 秒、span <= 6 字）、高置信度（>= 0.90）、
//    连续紧贴（match.start <= alignedPosition + 1）的新确认直接 snapTo(alignedPosition)，
//    同步推进 drippedPosition 与 displayPosition，不进 confirmedQueue、不受滴出限速与帧步长约束。
// 3. confirmedQueue（确认队列）+ drippedPosition：滞后大段（> 6 字或 > 1.0 秒）、低置信、
//    非紧贴或重同步跳段仍走确认队列，按积压量分档快速滴出（积压>=8字 6.5字/秒、4~8字 5.5字/秒、更小至少4.0字/秒），
//    单帧 <= 0.35 字（20Hz），绝不跳字也不拖泥带水。
// 4. predictedPosition：继续保持受限短时微预测（<= 2.0 字、<= 0.5 秒、绝不跨句），
//    超过 0.5 秒无新确认立即归零；且 displayPosition 只跟 drippedPosition 走，不靠预测往前跑。
// 5. displayPosition：20Hz 平滑显示位置，只增不减，队列空且无新识别时原地停住不动。

struct TeleprompterTracker {
    struct ConfirmedSpan {
        let start: Int
        let end: Int
        let receivedAt: Date
        let isInstant: Bool
    }

    static let hardMaxDripRate: Double = 6.5       // 390 字/分（队列积压快速追赶硬上限）
    static let minBacklogDripRate: Double = 4.0    // 240 字/分（队列非空时的最低追赶速度）
    static let maxSingleFrameStep: Double = 0.35   // 20Hz 下单帧最多推进 0.35 字（覆盖 6.5 字/秒）
    static let maxLookaheadChars: Double = 2.0     // 预测最多超前 2 字
    static let maxLookaheadSeconds: Double = 0.5   // 超过 0.5 秒无新确认预测归零

    static let snapMinConfidence: Double = 0.90
    static let snapMaxSpanLength: Int = 6
    static let snapMaxIntervalSeconds: TimeInterval = 1.0

    /// 对齐器已确认的前沿位置（用于对齐窗口与语速估算）。
    private(set) var alignedPosition: Int = 0
    /// 从确认队列逐字释放出来的已确认显示目标（只增不减）。
    private(set) var drippedPosition: Double = 0
    /// 当前已逐字释放给显示的整数确认位置。
    var confirmedPosition: Int { Int(drippedPosition) }

    /// 短时微预测位置（严格限制 <= +2 字、<= 0.5 秒、不跨句，超时即归零）。
    private(set) var predictedPosition: Double = 0
    /// 最终显示位置：只跟随 drippedPosition，不靠预测往前跑。
    private(set) var displayPosition: Double = 0

    private(set) var confirmedQueue: [ConfirmedSpan] = []
    private(set) var lastConfirmTime: Date = Date()
    private(set) var lastSnapTime: Date = .distantPast
    private(set) var lastNewRecognitionTime: Date = Date()
    private(set) var currentSentenceIndex: Int = 0
    private(set) var currentCharIndex: Int = 0

    var pendingDripCount: Int {
        max(0, alignedPosition - Int(drippedPosition))
    }

    func isRecentSnap(at now: Date = Date(), within seconds: TimeInterval = 2.0) -> Bool {
        now.timeIntervalSince(lastSnapTime) <= seconds
    }

    /// 防死锁两步跳跃候选：遇到 > 30 字的非连续前向命中时先不直接跳，
    /// 记录为候选；只有后续连续独立识别持续在该处往后推进才确认重同步。
    private struct JumpCandidate {
        let targetPosition: Int
        let firstSeenAt: Date
        var confirmations: Int
        var latestEnd: Int
    }
    private var pendingJump: JumpCandidate?

    mutating func reset(to globalPosition: Int = 0, document: ScriptDocument) {
        let clamped = max(0, min(globalPosition, document.globalChars.count))
        confirmedQueue.removeAll()
        alignedPosition = clamped
        drippedPosition = Double(clamped)
        predictedPosition = Double(clamped)
        displayPosition = Double(clamped)
        lastConfirmTime = Date()
        lastSnapTime = .distantPast
        lastNewRecognitionTime = Date()
        pendingJump = nil
        syncDisplayIndices(document: document)
    }

    mutating func noteRecognitionActivity(now: Date = Date()) {
        lastNewRecognitionTime = now
    }

    enum ConfirmDecision {
        case accepted(match: AlignmentMatch, isResyncJump: Bool, isSnapped: Bool)
        case rejectedJump(jump: Int)
        case candidatePending(target: Int)
        case ignoredBehind
    }

    /// 根据对齐结果决定直通到位还是推入确认队列快速滴出。
    mutating func evaluateAlignment(
        match: AlignmentMatch,
        longMatchProvider: () -> AlignmentMatch?,
        document: ScriptDocument,
        now: Date = Date()
    ) -> ConfirmDecision {
        guard match.position > alignedPosition else {
            return .ignoredBehind
        }

        let jump = match.position - alignedPosition
        if jump <= 30 {
            pendingJump = nil
            // 直通快车道四条件：高置信 >= 0.90、连续紧贴 <= alignedPosition + 1、
            // 新鲜小段（span <= 6 字 且距上次确认 <= 1.0 秒）、不超前预测（只到 match.position）。
            let canSnap = match.confidence >= Self.snapMinConfidence
                && match.start <= alignedPosition + 1
                && jump <= Self.snapMaxSpanLength
                && now.timeIntervalSince(lastConfirmTime) <= Self.snapMaxIntervalSeconds
            if canSnap {
                if Double(alignedPosition) - drippedPosition <= 1.0 {
                    snapTo(match.position, document: document, now: now)
                    return .accepted(match: match, isResyncJump: false, isSnapped: true)
                } else {
                    // 前方仍有滞后大段正在滴出：不能直接清空队列跳字，标记为 instant 入队等待衔接释放。
                    enqueueConfirmed(upTo: match.position, isInstant: true, now: now)
                    return .accepted(match: match, isResyncJump: false, isSnapped: false)
                }
            }
            enqueueConfirmed(upTo: match.position, isInstant: false, now: now)
            return .accepted(match: match, isResyncJump: false, isSnapped: false)
        }

        // 跳跃 > 30 字：必须先区分“滞后回来一大段连续文本”与“真乱跳”，一律走滴出不直通
        // A) 尾部匹配本身从 alignedPosition 附近连续起始，且高置信度 -> 入队逐字滴出
        if match.start <= alignedPosition + 4, match.matchedLength >= 8, match.confidence >= 0.82 {
            pendingJump = nil
            enqueueConfirmed(upTo: match.position, isInstant: false, now: now)
            return .accepted(match: match, isResyncJump: false, isSnapped: false)
        }

        // B) 用更长识别片段（最近 120 字）检查是否从 alignedPosition 附近连续覆盖过来 -> 入队逐字滴出
        if let longMatch = longMatchProvider(),
           longMatch.position > alignedPosition,
           longMatch.start <= alignedPosition + 6,
           longMatch.position >= match.position - 4,
           longMatch.matchedLength >= 10,
           longMatch.confidence >= 0.82 {
            pendingJump = nil
            enqueueConfirmed(upTo: longMatch.position, isInstant: false, now: now)
            return .accepted(match: longMatch, isResyncJump: false, isSnapped: false)
        }

        // C) 非连续远距离命中：单次直接拒绝，防止乱跳；
        //    若用户真实跳段，经“连续推进一致”两步确认后跳过未读空白区，再对新段逐字释放。
        if let existing = pendingJump,
           match.start >= existing.targetPosition - 12,
           match.end > existing.latestEnd,
           match.matchedLength >= 8,
           match.confidence >= 0.84 {
            var updated = existing
            updated.confirmations += 1
            updated.latestEnd = match.end
            pendingJump = updated
            if updated.confirmations >= 2, now.timeIntervalSince(updated.firstSeenAt) >= 0.8 {
                pendingJump = nil
                resyncAndEnqueue(matchStart: match.start, matchEnd: match.position, document: document, now: now)
                return .accepted(match: match, isResyncJump: true, isSnapped: false)
            }
            return .candidatePending(target: match.position)
        } else if match.matchedLength >= 8, match.confidence >= 0.84 {
            pendingJump = JumpCandidate(
                targetPosition: match.position,
                firstSeenAt: now,
                confirmations: 1,
                latestEnd: match.end
            )
            return .rejectedJump(jump: jump)
        }

        return .rejectedJump(jump: jump)
    }

    /// 直通快车道：立即将 drippedPosition 与 displayPosition 同步到已确认位置，绝不超前。
    mutating func snapTo(_ newPosition: Int, document: ScriptDocument, now: Date = Date()) {
        let clamped = max(alignedPosition, min(newPosition, document.globalChars.count))
        confirmedQueue.removeAll()
        alignedPosition = clamped
        drippedPosition = Double(clamped)
        predictedPosition = Double(clamped)
        displayPosition = Double(clamped)
        lastConfirmTime = now
        lastSnapTime = now
        pendingJump = nil
        syncDisplayIndices(document: document)
    }

    /// 强行重同步（仅用于长时间卡死时在更宽窗口连续二次验证通过后的恢复，不计入直通）。
    mutating func forceResync(to position: Int, document: ScriptDocument, now: Date = Date()) {
        let clamped = max(alignedPosition, min(position, document.globalChars.count))
        confirmedQueue.removeAll()
        alignedPosition = clamped
        drippedPosition = Double(clamped)
        predictedPosition = Double(clamped)
        displayPosition = Double(clamped)
        lastConfirmTime = now
        pendingJump = nil
        syncDisplayIndices(document: document)
    }

    private mutating func enqueueConfirmed(upTo newPosition: Int, isInstant: Bool, now: Date) {
        guard newPosition > alignedPosition else { return }
        confirmedQueue.append(
            ConfirmedSpan(
                start: alignedPosition,
                end: newPosition,
                receivedAt: now,
                isInstant: isInstant
            )
        )
        alignedPosition = newPosition
        lastConfirmTime = now
    }

    private mutating func resyncAndEnqueue(matchStart: Int, matchEnd: Int, document: ScriptDocument, now: Date) {
        let cap = document.globalChars.count
        let clampedEnd = max(alignedPosition, min(matchEnd, cap))
        let safeStart = max(Int(drippedPosition), min(matchStart, clampedEnd))
        confirmedQueue.removeAll()
        drippedPosition = Double(safeStart)
        displayPosition = max(displayPosition, Double(safeStart))
        predictedPosition = drippedPosition
        alignedPosition = safeStart
        if clampedEnd > safeStart {
            confirmedQueue.append(
                ConfirmedSpan(start: safeStart, end: clampedEnd, receivedAt: now, isInstant: false)
            )
            alignedPosition = clampedEnd
        }
        lastConfirmTime = now
    }

    /// 20Hz（0.05s）确认队列释放与平滑显示推进。
    /// 返回值表示当前显示的句号或字号是否发生变化。
    @discardableResult
    mutating func stepDisplay(
        estimatedRate: Double,
        document: ScriptDocument,
        dt: Double = 0.05,
        now: Date = Date()
    ) -> Bool {
        let capPos = Double(document.globalChars.count)
        let hasBacklog = !confirmedQueue.isEmpty
        // 队列非空时按积压量分档追赶：积压越大滴得越快，最高 6.5 字/秒。
        // 注意不能只用 estimatedRate——语速估算上限 4.5 字/秒，只靠它滴速永远到不了 6.5，
        // 积压 8~15 字时会像 Run 56 一样拖 3~5 秒。显示上限仍是已确认位置，不会超前。
        let backlogChars = max(0.0, Double(alignedPosition) - drippedPosition)
        let backlogRate: Double
        if backlogChars >= 8 {
            backlogRate = Self.hardMaxDripRate          // 积压 >= 8 字：6.5 字/秒全力追赶
        } else if backlogChars >= 4 {
            backlogRate = 5.5                            // 积压 4~8 字：5.5 字/秒
        } else {
            backlogRate = max(Self.minBacklogDripRate, estimatedRate)
        }
        let dripRate = hasBacklog
            ? min(Self.hardMaxDripRate, backlogRate)
            : min(Self.hardMaxDripRate, max(SpeechRateEstimator.minRate, estimatedRate))
        let maxFrameStep = min(Self.maxSingleFrameStep, dripRate * dt)

        // 1) 确认队列逐字滴出（遇到队列末尾紧跟的 instant 小段则立即释放）
        while let head = confirmedQueue.first {
            let spanEnd = min(capPos, Double(head.end))
            if drippedPosition >= spanEnd - 0.0001 {
                drippedPosition = spanEnd
                if head.isInstant {
                    displayPosition = max(displayPosition, drippedPosition)
                    lastSnapTime = now
                }
                confirmedQueue.removeFirst()
                continue
            }
            if head.isInstant {
                drippedPosition = spanEnd
                displayPosition = max(displayPosition, drippedPosition)
                lastSnapTime = now
                confirmedQueue.removeFirst()
                continue
            }
            break
        }
        if let head = confirmedQueue.first {
            let spanEnd = min(capPos, Double(head.end))
            drippedPosition = min(spanEnd, drippedPosition + maxFrameStep)
            if drippedPosition >= spanEnd - 0.0001 {
                drippedPosition = spanEnd
                confirmedQueue.removeFirst()
                while let nextHead = confirmedQueue.first, nextHead.isInstant {
                    let nextEnd = min(capPos, Double(nextHead.end))
                    drippedPosition = max(drippedPosition, nextEnd)
                    displayPosition = max(displayPosition, drippedPosition)
                    lastSnapTime = now
                    confirmedQueue.removeFirst()
                }
            }
        }

        // 2) 短时微预测：继续收紧（<= 2.0 字、<= 0.5 秒、绝不跨出当前句），超时或无新识别立即归零
        let sinceConfirm = now.timeIntervalSince(lastConfirmTime)
        let sinceNewRecognition = now.timeIntervalSince(lastNewRecognitionTime)
        if confirmedQueue.isEmpty,
           sinceConfirm <= Self.maxLookaheadSeconds,
           sinceNewRecognition <= Self.maxLookaheadSeconds {
            let sentenceIdx = document.sentenceIndex(atDisplayPosition: drippedPosition)
            let sentenceEnd = sentenceIdx < document.sentences.count
                ? Double(document.sentences[sentenceIdx].endOffset)
                : capPos
            let lead = min(Self.maxLookaheadChars, dripRate * sinceConfirm)
            predictedPosition = min(capPos, sentenceEnd, drippedPosition + lead)
        } else {
            predictedPosition = drippedPosition
        }

        // 3) 显示只能由已确认识别驱动：displayPosition 只准跟着 drippedPosition 走，
        //    绝不靠 predictedPosition 往前跑，队列空且无新确认立刻原地停住。
        let target = min(capPos, max(displayPosition, drippedPosition))
        let diff = target - displayPosition
        if diff > 0.001 {
            let step = min(diff, maxFrameStep)
            displayPosition = min(capPos, displayPosition + step)
        }

        return syncDisplayIndices(document: document)
    }

    @discardableResult
    private mutating func syncDisplayIndices(document: ScriptDocument) -> Bool {
        let mapped = document.sentenceAndReadCount(atDisplayPosition: displayPosition)
        let changed = (mapped.sentenceIndex != currentSentenceIndex)
            || (mapped.readOriginalCharCount != currentCharIndex)
        currentSentenceIndex = mapped.sentenceIndex
        currentCharIndex = mapped.readOriginalCharCount
        return changed
    }
}
