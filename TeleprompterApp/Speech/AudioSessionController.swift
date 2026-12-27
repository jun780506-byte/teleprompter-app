import AVFoundation
import Foundation

// MARK: - 音频会话管理（悬浮提词 / 后台跟读用）
//
// 配置：playAndRecord + voiceChat（系统对麦克风做回声消除与自动增益，利于语音识别）
//      + defaultToSpeaker + allowBluetooth（外接蓝牙麦可用）。
// 监听：AVAudioSession.interruptionNotification（被原相机等 App 抢占麦克风 / 释放）、
//      routeChangeNotification（外部麦断开、蓝牙耳机切换）。
// 所有回调统一在主线程派发，引擎只需在主线程处理。

final class AudioSessionController {
    static let shared = AudioSessionController()

    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?
    var onRouteChange: ((_ reasonText: String) -> Void)?

    private(set) var isInterruptionActive = false
    private(set) var lastRouteDescription = ""
    private(set) var isObserving = false
    private var observers: [NSObjectProtocol] = []
    private let lock = NSLock()

    private init() {}

    // MARK: - 激活 / 释放

    /// 激活“录音 + 语音识别”音频会话。成功返回 nil，失败返回中文错误说明。
    @discardableResult
    func activateForSpeech() -> String? {
        let session = AVAudioSession.sharedInstance()
        do {
            // 幂等：已经是目标类别时不要重复 setCategory——重复设置会广播
            // categoryChange 线路变化通知，若回调里再激活就形成死循环，
            // 识别任务被反复重建、跟读永远起不来（真机实测 bug）。
            if session.category != .playAndRecord || session.mode != .voiceChat {
                try session.setCategory(
                    .playAndRecord,
                    mode: .voiceChat,
                    options: [.defaultToSpeaker, .allowBluetooth]
                )
            }
            try session.setActive(true)
            lastRouteDescription = session.currentRoute.inputs.first?.portName ?? "内置麦克风"
            return nil
        } catch {
            return "麦克风启动失败：\(error.localizedDescription)"
        }
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - 监听

    func startObserving() {
        lock.lock()
        defer { lock.unlock() }
        guard !isObserving else { return }
        isObserving = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            self?.handleInterruption(note)
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            self?.handleRouteChange(note)
        })
    }

    func stopObserving() {
        lock.lock()
        defer { lock.unlock() }
        guard isObserving else { return }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        isObserving = false
    }

    // MARK: - 通知处理（主线程）

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw)
        else { return }
        switch type {
        case .began:
            isInterruptionActive = true
            onInterruptionBegan?()
        case .ended:
            isInterruptionActive = false
            let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            onInterruptionEnded?(options.contains(.shouldResume))
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        let session = AVAudioSession.sharedInstance()
        let inputName = session.currentRoute.inputs.first?.portName ?? "内置麦克风"
        var reasonText = "音频线路变化"
        if let info = note.userInfo,
           let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
           let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) {
            switch reason {
            case .oldDeviceUnavailable:
                reasonText = "外部麦克风已断开"
            case .newDeviceAvailable:
                reasonText = "已连接新的麦克风"
            default:
                // categoryChange 等多半是自己 setCategory 触发的，
                // 不是真线路变化，绝不能据此重建识别（会自触发死循环）。
                return
            }
        }
        lastRouteDescription = inputName
        onRouteChange?(reasonText)
    }
}
