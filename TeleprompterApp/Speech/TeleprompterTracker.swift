import Foundation

// MARK: - 位置追踪器（三层严格分离）
//
// 1. confirmedPosition：唯一权威位置，仅由对齐模块在识别匹配成功时推进（或用户重置）。
// 2. predictedPosition：短时预测位置（最多超前 confirmed 3.5 字、最多持续 0.75 秒），
//    用于填补系统语音识别 300~600ms 的流式返回延迟；超过 0.75 秒没有新确认就原地停住。
// 3. displayPosition：显示平滑位置，只增不减（绝不回退或跳跃），以 20Hz 定时器逐字向目标追赶，
//    每个 tick 最多前进 0.45 字，确保逐字高亮严格连续、不跳字不闪烁。

struct TeleprompterTracker {
    private(set) var confirmedPosition: Int = 0
    private(set) var predictedPosition: Double = 0
    private(set) var displayPosition: Double = 0

    private(set) var lastConfirmTime: Date = Date()
    private(set) var currentSentenceIndex: Int = 0
    private(set) var currentCharIndex: Int = 0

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
        confirmedPosition = clamped
        predictedPosition = Double(clamped)
        displayPosition = Double(clamped)
        lastConfirmTime = Date()
        pendingJump = nil
        syncDisplayIndices(document: document)
    }

    enum ConfirmDecision {
        case accepted(match: AlignmentMatch, isResyncJump: Bool)
        case rejectedJump(jump: Int)
        case candidatePending(target: Int)
        case ignoredBehind
    }

    /// 根据对齐结果决定是否推进 `confirmedPosition`。
    mutating func evaluateAlignment(
        match: AlignmentMatch,
        longMatchProvider: () -> AlignmentMatch?,
        document: ScriptDocument,
        now: Date = Date()
    ) -> ConfirmDecision {
        guard match.position > confirmedPosition else {
            return .ignoredBehind
        }

        let jump = match.position - confirmedPosition
        if jump <= 30 {
            pendingJump = nil
            commitConfirmed(match.position, now: now)
            return .accepted(match: match, isResyncJump: false)
        }

        // 跳跃 > 30 字：必须先区分“滞后回来一大段连续文本”与“真乱跳”
        // A) 尾部匹配本身从 confirmed 附近连续起始，且高置信度
        if match.start <= confirmedPosition + 4, match.matchedLength >= 8, match.confidence >= 0.82 {
            pendingJump = nil
            commitConfirmed(match.position, now: now)
            return .accepted(match: match, isResyncJump: false)
        }

        // B) 用更长识别片段（最近 120 字）检查是否从 confirmed 附近连续覆盖过来
        if let longMatch = longMatchProvider(),
           longMatch.position > confirmedPosition,
           longMatch.start <= confirmedPosition + 6,
           longMatch.position >= match.position - 4,
           longMatch.matchedLength >= 10,
           longMatch.confidence >= 0.82 {
            pendingJump = nil
            commitConfirmed(longMatch.position, now: now)
            return .accepted(match: longMatch, isResyncJump: false)
        }

        // C) 非连续远距离命中：单次直接拒绝，防止乱跳；
        //    但若用户真实跳过了一整段，则通过“连续推进一致”两步验证后允许安全重同步，避免永久卡死。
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
                commitConfirmed(match.position, now: now)
                return .accepted(match: match, isResyncJump: true)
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

    /// 强行重同步（仅用于长时间卡死时在更宽窗口连续二次验证通过后的恢复）。
    mutating func forceResync(to position: Int, document: ScriptDocument, now: Date = Date()) {
        let clamped = max(confirmedPosition, min(position, document.globalChars.count))
        confirmedPosition = clamped
        predictedPosition = max(predictedPosition, Double(clamped))
        lastConfirmTime = now
        pendingJump = nil
    }

    private mutating func commitConfirmed(_ newPosition: Int, now: Date) {
        confirmedPosition = max(confirmedPosition, newPosition)
        predictedPosition = max(predictedPosition, Double(confirmedPosition))
        lastConfirmTime = now
    }

    /// 20Hz（0.05s）显示平滑推进。返回值表示当前显示的句号或字号是否发生变化。
    @discardableResult
    mutating func stepDisplay(
        estimatedRate: Double,
        document: ScriptDocument,
        dt: Double = 0.05,
        now: Date = Date()
    ) -> Bool {
        let sinceConfirm = now.timeIntervalSince(lastConfirmTime)
        let capPos = Double(document.globalChars.count)

        // 短时预测：最多超前 confirmed 3.5 字、最多持续 0.75 秒；
        // 注意：预测停住时不把 predictedPosition 往回拉到 displayPosition 之下，
        // 避免高亮倒退或抖动！
        let shortLookahead: Double
        if sinceConfirm <= 0.75 {
            let lead = min(3.5, estimatedRate * sinceConfirm)
            shortLookahead = Double(confirmedPosition) + lead
        } else {
            shortLookahead = Double(confirmedPosition)
        }

        let target = min(capPos, max(displayPosition, shortLookahead))
        predictedPosition = target

        let diff = target - displayPosition
        if diff > 0.02 {
            // 追赶速度分级但逐字平滑：
            // 小差距跟紧实测语速（rate * 1.25）；大滞后（滞后回来一大段）平滑加速追赶但不跨字跳变。
            let speedPerSec: Double
            if diff > 25 {
                speedPerSec = 9.0
            } else if diff > 12 {
                speedPerSec = 7.0
            } else if diff > 5 {
                speedPerSec = max(5.2, estimatedRate * 1.35)
            } else {
                speedPerSec = max(3.0, estimatedRate * 1.25)
            }
            // 单帧步长封顶 0.45 字（20Hz 下每次 Int(displayPosition) 最多 +1，严格逐字推进）
            let maxStep = min(0.45, speedPerSec * dt)
            let step = min(diff, maxStep)
            displayPosition = min(capPos, displayPosition + step)
        }

        return syncDisplayIndices(document: document)
    }

    @discardableResult
    private mutating func syncDisplayIndices(document: ScriptDocument) -> Bool {
        let mapped = document.sentenceAndReadCount(at: Int(displayPosition))
        let changed = (mapped.sentenceIndex != currentSentenceIndex)
            || (mapped.readOriginalCharCount != currentCharIndex)
        currentSentenceIndex = mapped.sentenceIndex
        currentCharIndex = mapped.readOriginalCharCount
        return changed
    }
}
