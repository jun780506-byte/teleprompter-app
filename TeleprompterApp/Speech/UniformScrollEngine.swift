import Foundation

// MARK: - 匀速滚动引擎
//
// 按“字 / 分钟”线性推进全局归一化字符位置（与 ScriptDocument.globalChars 同一坐标系），
// 不受识别影响；用于“匀速滚动”模式以及跟读识别失效时的自动回落。
// 位置只增不减（除非手动 setPosition），到达稿件末尾自动停止。

struct UniformScrollEngine {
    private(set) var position: Double = 0
    private(set) var isRunning = false
    private(set) var isFinished = false
    /// 字 / 秒
    private(set) var charsPerSecond: Double = 3.0
    private var lastTick: Date?

    mutating func reset(to position: Double) {
        self.position = max(0, position)
        isRunning = false
        isFinished = false
        lastTick = nil
    }

    mutating func start(at position: Double, charsPerSecond rate: Double) {
        self.position = max(0, position)
        charsPerSecond = max(0.5, rate)
        isRunning = true
        isFinished = false
        lastTick = Date()
    }

    mutating func pause() {
        isRunning = false
        lastTick = nil
    }

    mutating func resume(at position: Double? = nil) {
        if let position { self.position = max(0, position) }
        guard !isFinished else { return }
        isRunning = true
        lastTick = Date()
    }

    mutating func setRate(charsPerSecond rate: Double) {
        charsPerSecond = max(0.5, rate)
    }

    mutating func setPosition(_ newPosition: Double) {
        position = max(0, newPosition)
        isFinished = false
        if isRunning { lastTick = Date() }
    }

    /// 推进一帧。limit 为稿件总字数；返回推进后的位置。
    /// 单帧 dt 上限 0.25 秒，防止 App 从后台回来时一次性跳过一大段。
    mutating func tick(limit: Double, now: Date = Date()) -> Double {
        guard isRunning else { return position }
        guard let last = lastTick else {
            lastTick = now
            return position
        }
        let dt = min(0.25, max(0, now.timeIntervalSince(last)))
        lastTick = now
        if position >= limit {
            isRunning = false
            isFinished = true
            return position
        }
        position = min(limit, position + charsPerSecond * dt)
        if position >= limit {
            isRunning = false
            isFinished = true
        }
        return position
    }
}
