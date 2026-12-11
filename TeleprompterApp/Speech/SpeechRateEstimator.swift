import Foundation

// MARK: - 语速估算器（仅用音频时间轴与最近数秒增量）
//
// 原则：
// 1. 绝不使用“识别回调墙钟间隔”当分母，绝不使用“累计总字数 / 总时长”。
// 2. 仅使用来自音频缓冲（numSamples / sampleRate 或 PTS 增量）的单调音频时间轴 `sessionAudioTime`。
// 3. 1 秒内的突发分段确认合并成同一采样点，只取时间跨度 >= 2 秒、合理区间内的采样对做中值滤波。
// 4. 语速只用于“短时预测（< 0.8s）与匀速回落”，不是位置主驱动力。

struct SpeechRateEstimator {
    private struct Sample {
        let audioTime: Double
        var position: Double
    }

    private var samples: [Sample] = []
    /// 默认 3.0 字/秒（180 字/分），稳重适配中文口播，绝不抢跑。
    private(set) var rate: Double = 3.0

    static let minRate: Double = 1.5   // 90 字/分（慢速清晰口播）
    static let maxRate: Double = 4.5   // 270 字/分（较快口播）

    mutating func reset() {
        samples.removeAll()
        rate = 3.0
    }

    mutating func add(audioTime: Double, position: Double) {
        guard audioTime.isFinite, audioTime >= 0 else { return }
        // 若外部时钟回退（例如完全重启跟读），清空旧采样以免跨时钟计算
        if let last = samples.last, audioTime < last.audioTime - 0.5 {
            samples.removeAll()
        }

        if let lastIdx = samples.indices.last,
           audioTime - samples[lastIdx].audioTime < 1.0 {
            // 同一秒内成批返回的确认：合并到当前采样点，杜绝突发假高语速
            samples[lastIdx].position = max(samples[lastIdx].position, position)
        } else {
            samples.append(Sample(audioTime: audioTime, position: position))
        }

        // 只保留最近 8 秒滑动窗口
        samples.removeAll { audioTime - $0.audioTime > 8.0 }
        guard samples.count >= 2 else { return }

        var rates: [Double] = []
        for i in 1..<samples.count {
            let dt = samples[i].audioTime - samples[i - 1].audioTime
            let dp = samples[i].position - samples[i - 1].position
            if dt >= 2.0, dp > 0 {
                let r = dp / dt
                // 丢弃成段滞后回来导致的瞬时 > 5.5 字/秒异常峰值
                if r <= 5.5 {
                    rates.append(r)
                }
            }
        }

        if let first = samples.first, let last = samples.last {
            let dt = last.audioTime - first.audioTime
            let dp = last.position - first.position
            if dt >= 2.0, dp > 0 {
                let r = dp / dt
                if r <= 5.5 {
                    rates.append(r)
                }
            }
        }

        guard !rates.isEmpty else { return }
        rates.sort()
        let median = rates[rates.count / 2]
        rate = min(Self.maxRate, max(Self.minRate, median))
    }
}
