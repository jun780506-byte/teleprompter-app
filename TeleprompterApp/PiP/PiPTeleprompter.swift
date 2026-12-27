import AVFoundation
import AVKit
import UIKit

// MARK: - 悬浮提词（画中画）控制器
//
// 用 iOS 15+ 的 AVPictureInPictureController + ContentSource(sampleBufferDisplayLayer:playbackDelegate:)
// 把提词文字逐帧渲染成 CMSampleBuffer（BGRA，约 15fps）喂给 AVSampleBufferDisplayLayer，
// 系统把它显示成可拖动、可缩放的悬浮窗，能盖在苹果「相机」等任何 App 上面。
//
// 关键实现点：
// 1. AVSampleBufferDisplayLayer 必须挂在可见视图层级里：这里挂在一个始终贴在窗口上的小“悬浮卡”里
//    （PiPHostView），不随任何 SwiftUI 页面销毁；用户离开提词页悬浮也不会断。
// 2. App 退到后台后 CADisplayLink 会停，所以渲染用 DispatchSourceTimer 跑在独立串行队列上，
//    配合 Info.plist 的 UIBackgroundModes = audio，后台也能持续喂帧。
// 3. playbackDelegate 正确实现：setPlaying（悬浮窗上的播放/暂停按钮）、isPlaybackPaused、
//    timeRangeForPlayback（返回无穷区间，覆盖所有帧的 PTS）、didTransitionToRenderSize（固定 720p，由系统缩放）。
// 4. 启动失败（设备不支持、系统画中画关闭、其他 App 正占用画中画）给出中文提示并支持重试。

// MARK: - 悬浮卡（承载 displayLayer，并提供“停止悬浮”按钮）

final class PiPHostView: UIView {
    let previewView = UIView()
    private let badgeLabel = UILabel()
    private let stopButton = UIButton(type: .system)

    var onStop: (() -> Void)?
    var onTap: (() -> Void)?
    var onLayout: ((CGRect) -> Void)?

    static let size = CGSize(width: 172, height: 148)

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = UIColor(red: 0.10, green: 0.10, blue: 0.13, alpha: 0.94)
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.5
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 6)

        previewView.backgroundColor = .black
        previewView.layer.cornerRadius = 8
        previewView.layer.cornerCurve = .continuous
        previewView.clipsToBounds = true
        addSubview(previewView)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        previewView.addGestureRecognizer(tap)

        badgeLabel.text = "悬浮提词中 · 点此返回"
        badgeLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        badgeLabel.textColor = UIColor(white: 1, alpha: 0.85)
        badgeLabel.adjustsFontSizeToFitWidth = true
        badgeLabel.minimumScaleFactor = 0.7
        addSubview(badgeLabel)

        stopButton.setTitle("停止悬浮", for: .normal)
        stopButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .bold)
        stopButton.setTitleColor(.white, for: .normal)
        stopButton.backgroundColor = UIColor(red: 0.96, green: 0.35, blue: 0.25, alpha: 1)
        stopButton.layer.cornerRadius = 14
        stopButton.layer.cornerCurve = .continuous
        stopButton.addTarget(self, action: #selector(handleStop), for: .touchUpInside)
        addSubview(stopButton)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset: CGFloat = 8
        let previewWidth = bounds.width - inset * 2
        let previewHeight = previewWidth * 9 / 16
        previewView.frame = CGRect(x: inset, y: inset, width: previewWidth, height: previewHeight)
        let rowY = previewView.frame.maxY + 8
        let rowHeight = bounds.height - rowY - 6
        stopButton.frame = CGRect(x: bounds.width - inset - 92, y: rowY, width: 92, height: rowHeight)
        badgeLabel.frame = CGRect(x: inset + 2, y: rowY, width: bounds.width - inset * 2 - 92 - 8, height: rowHeight)
        onLayout?(previewView.bounds)
    }

    @objc private func handleStop() {
        onStop?()
    }

    @objc private func handleTap() {
        onTap?()
    }
}

// MARK: - 画中画控制器

final class PiPTeleprompter: NSObject, ObservableObject {
    /// 悬浮模式已开启（含启动中），悬浮卡已贴在窗口上
    @Published private(set) var isActive = false
    /// 系统悬浮窗正在显示
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var isStarting = false
    /// 中文错误提示（nil 表示无错误）
    @Published var errorMessage: String?

    var onPauseRequested: (() -> Void)?
    var onResumeRequested: (() -> Void)?
    /// 用户在系统悬浮窗上点了关闭（X）
    var onStopRequested: (() -> Void)?
    /// 用户在系统悬浮窗上点了“回到 App”
    var onRestoreRequested: (() -> Void)?
    var onStarted: (() -> Void)?

    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var hostView: PiPHostView?
    private var pixelBufferPool: CVPixelBufferPool?
    private let renderQueue = DispatchQueue(label: "com.liu.teleprompter.pip.render")
    private var renderTimer: DispatchSourceTimer?
    private let stateLock = NSLock()
    private var latestState = PiPTextState()

    private var retryWorkItem: DispatchWorkItem?
    private var timeoutWorkItem: DispatchWorkItem?
    private var startAttempts = 0
    private var hasRequestedStart = false
    private var isStoppingByApp = false

    deinit {
        renderTimer?.cancel()
        renderTimer = nil
    }

    // MARK: - 对外接口（均在主线程调用）

    /// 推送最新文本状态（引擎 20Hz 调用；内部只保存快照，渲染线程按 15fps 读取）
    func update(_ state: PiPTextState) {
        stateLock.lock()
        latestState = state
        stateLock.unlock()
    }

    /// 开启悬浮提词。失败时 errorMessage 为中文说明，可调用 retryStart() 重试。
    func start() {
        guard !isActive else { return }
        errorMessage = nil
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            errorMessage = "这台设备不支持画中画（悬浮窗），无法悬浮到原相机。请用 App 内拍摄，或换一台支持画中画的 iPhone。"
            return
        }
        guard let window = PiPTeleprompter.keyWindow else {
            errorMessage = "悬浮窗启动失败：找不到应用窗口。请回到 App 页面后重试。"
            return
        }

        isActive = true
        isStarting = true
        startAttempts = 0
        hasRequestedStart = false

        if hostView == nil {
            let bottomInset = window.safeAreaInsets.bottom
            let origin = CGPoint(
                x: 12,
                y: max(window.safeAreaInsets.top + 60, window.bounds.height - bottomInset - PiPHostView.size.height - 190)
            )
            let host = PiPHostView(frame: CGRect(origin: origin, size: PiPHostView.size))
            host.onStop = { [weak self] in
                guard let self else { return }
                self.stop()
                self.onStopRequested?()
            }
            host.onTap = { [weak self] in
                self?.onRestoreRequested?()
            }
            host.onLayout = { [weak self] rect in
                guard let self else { return }
                self.displayLayer.frame = rect
            }
            displayLayer.videoGravity = .resizeAspect
            host.previewView.layer.addSublayer(displayLayer)
            window.addSubview(host)
            // 先强制布局，保证 displayLayer 有非零尺寸再启动画中画
            host.layoutIfNeeded()
            displayLayer.frame = host.previewView.bounds
            hostView = host
        }

        // 先同步渲染一帧，让 displayLayer 在启动画中画前就有内容
        renderQueue.sync { [weak self] in
            guard let self else { return }
            _ = self.ensurePixelBufferPool()
            self.renderFrame()
        }
        startRenderTimer()

        createControllerAndStart()
    }

    /// 重试启动画中画（上次失败后）
    func retryStart() {
        guard isActive else { return }
        errorMessage = nil
        isStarting = true
        startAttempts = 0
        hasRequestedStart = false
        if controller == nil {
            createControllerAndStart()
        } else {
            attemptStart()
        }
    }

    /// 停止悬浮提词（关闭系统悬浮窗、移除悬浮卡、停止渲染）
    func stop() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        stopRenderTimer()
        possibleObservation = nil

        if let controller {
            if controller.isPictureInPictureActive {
                isStoppingByApp = true
                controller.stopPictureInPicture()
            }
            self.controller = nil
        }
        isPictureInPictureActive = false
        isStarting = false
        hasRequestedStart = false
        isActive = false
        errorMessage = nil

        displayLayer.flushAndRemoveImage()
        hostView?.removeFromSuperview()
        hostView = nil
    }

    /// 把悬浮卡带到窗口最上层（例如新页面被 present 之后）
    func bringHostViewToFront() {
        guard let hostView, let window = hostView.window else { return }
        window.bringSubviewToFront(hostView)
    }

    // MARK: - 启动流程

    private func createControllerAndStart() {
        guard isActive, let hostView, hostView.window != nil else {
            fail("悬浮窗启动失败：悬浮卡没有显示出来，请回到 App 页面后点“重试”。")
            return
        }
        displayLayer.frame = hostView.previewView.bounds

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        // App 退到后台时自动进入画中画（用户切到「相机」App 时悬浮窗保持）
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.controller = controller

        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, change in
            guard let self, self.isActive, !self.isPictureInPictureActive, !self.hasRequestedStart else { return }
            if change.newValue == true {
                self.attemptStart()
            }
        }
        attemptStart()
    }

    private func attemptStart() {
        guard let controller, isActive, !isPictureInPictureActive, !hasRequestedStart else { return }
        if controller.isPictureInPicturePossible {
            hasRequestedStart = true
            controller.startPictureInPicture()
            scheduleStartTimeout()
        } else {
            startAttempts += 1
            if startAttempts > 6 {
                fail("画中画暂时不可用：请到「设置 › 通用 › 画中画」确认已打开，并关闭其他正在画中画的 App，然后点“重试”。")
                return
            }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retryWorkItem = nil
                self.attemptStart()
            }
            retryWorkItem?.cancel()
            retryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
        }
    }

    private func scheduleStartTimeout() {
        timeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.isStarting else { return }
            self.hasRequestedStart = false
            self.fail("画中画启动超时。请点“重试”；如果反复失败，请确认系统画中画开关已打开。")
        }
        timeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: item)
    }

    private func fail(_ message: String) {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        isStarting = false
        hasRequestedStart = false
        errorMessage = message
    }

    static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first(where: { $0.activationState == .foregroundActive })
        if let key = active?.keyWindow { return key }
        if let key = scenes.compactMap({ $0.keyWindow }).first { return key }
        return scenes.flatMap { $0.windows }.first
    }

    // MARK: - 渲染（renderQueue）

    private func startRenderTimer() {
        stopRenderTimer()
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: 1.0 / 15.0, leeway: .milliseconds(12))
        timer.setEventHandler { [weak self] in
            self?.renderFrame()
        }
        timer.resume()
        renderTimer = timer
    }

    private func stopRenderTimer() {
        renderTimer?.cancel()
        renderTimer = nil
    }

    private func ensurePixelBufferPool() -> CVPixelBufferPool? {
        if let pixelBufferPool { return pixelBufferPool }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: PiPTextViewRenderer.width,
            kCVPixelBufferHeightKey as String: PiPTextViewRenderer.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary,
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let created = pool else { return nil }
        pixelBufferPool = created
        return created
    }

    private func renderFrame() {
        stateLock.lock()
        let state = latestState
        stateLock.unlock()

        guard let pool = ensurePixelBufferPool() else { return }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let pixelBuffer = buffer
        else { return }

        PiPTextViewRenderer.render(state, into: pixelBuffer)

        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        ) == noErr, let format = formatDescription else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let readyBuffer = sampleBuffer else { return }

        // 每帧立即显示（悬浮窗是实时内容，不按时间轴排队）
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(readyBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first.setValue(true, forKey: kCMSampleAttachmentKey_DisplayImmediately as String)
        }

        try? displayLayer.enqueue(readyBuffer)
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PiPTeleprompter: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isStarting = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil
        isStarting = false
        isPictureInPictureActive = true
        errorMessage = nil
        onStarted?()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        hasRequestedStart = false
        isStarting = false
        errorMessage = "画中画启动失败：\(error.localizedDescription)。请关闭其他 App 的画中画后点“重试”。"
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {}

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPictureInPictureActive = false
        hasRequestedStart = false
        if isStoppingByApp {
            isStoppingByApp = false
            return
        }
        // 用户在系统悬浮窗上点了关闭：整体停止悬浮模式
        stop()
        onStopRequested?()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        onRestoreRequested?()
        completionHandler(true)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate（系统驱动悬浮窗播放状态）

extension PiPTeleprompter: AVPictureInPictureSampleBufferPlaybackDelegate {
    /// 悬浮窗上的播放 / 暂停按钮
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if playing {
                self.onResumeRequested?()
            } else {
                self.onPauseRequested?()
            }
        }
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestState.isPaused
    }

    /// 覆盖所有帧时间戳的无穷区间，系统始终认为“有内容可播”
    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    /// 系统快进/快退按钮：提词无时间轴可跳，直接回调完成
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }

    /// 悬浮窗大小变化（用户缩放 / 全屏）：固定 720p 渲染由系统缩放，无需重建缓冲
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        // 预留：若将来按渲染尺寸切换清晰度，可在此重建像素缓冲池
    }
}
