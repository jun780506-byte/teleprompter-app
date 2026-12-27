import AVFoundation
import CoreImage
import MetalKit
import Photos
import UIKit

// MARK: - 相机 + 录像管理器
//
// 关键设计（美颜要同时进预览和成片，必须走这条路）：
//   不用 AVCaptureMovieFileOutput（它录的是摄像头原始画面，改不了）。
//   用 AVCaptureVideoDataOutput 逐帧取画面 -> CoreImage 美颜 -> 两路输出：
//     1) 预览：把美颜后的 CIImage 交给 BeautyPreviewView（Metal 渲染），
//        用户在屏幕上看到的就是带美颜的效果；
//     2) 成片：把美颜后渲染出的像素缓冲通过 AVAssetWriter 写成 MP4，
//        录出来的视频自带美颜，不是只有预览好看。
//   音频走 AVCaptureAudioDataOutput，同样写进同一个 AVAssetWriter，音画同步。
//   提词文字是 SwiftUI 盖在预览上的图层，不进采集管线，所以成片里没有提词
//   （这就是“隐形提词”：录出来的视频干净，只有你自己看得到词）。

final class CameraManager: NSObject, ObservableObject {
    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var errorMessage: String?
    @Published var lastSavedVideoURL: URL?
    @Published var currentPosition: AVCaptureDevice.Position = .front
    @Published var videoQuality: VideoQuality = .hd1080p {
        didSet {
            stateLock.lock()
            _qualitySnapshot = videoQuality
            stateLock.unlock()
        }
    }

    /// 美颜设置。RecorderView 的滑块直接改这里，预览和录像共用同一份。
    @Published var beauty = BeautySettings.default {
        didSet {
            stateLock.lock()
            _beautySnapshot = beauty
            stateLock.unlock()
        }
    }

    /// 镜像开关（所见即所得，2026-12-10 返工后定版）：
    /// 开 = 预览翻、录出来的视频也翻；关 = 预览不翻、录出来也不翻。
    /// 翻转只在 processVideoSampleBuffer 里对美颜后的图做一次，
    /// 预览和写盘用的是同一张图，所以两边永远一致。
    /// 千万别再在别处翻：采集连接 isVideoMirrored、写盘 transform、
    /// 预览 draw 里再翻一次，都会和这里叠加翻两次、又反回去——
    /// 之前“开和关录出来都是反的”就是这么来的。
    @Published var mirrorMode = true {
        didSet {
            stateLock.lock()
            _mirrorSnapshot = mirrorMode
            stateLock.unlock()
        }
    }

    /// 录像音频流回调（首选）：录像时跟读不用 AVAudioEngine 抢麦克风，
    /// 而是直接拿 AVCaptureAudioDataOutput 的音频帧喂给语音识别。
    /// RecorderView 在开录时把它接上，停录时断开。
    /// 直接传 CMSampleBuffer：request.appendAudioSampleBuffer 本来
    /// 就是干这个的，不用自己转 PCM——转 PCM 会丢掉 PTS，还容易
    /// 把采样率/声道搞错。采样率、声道以 CMSampleBuffer 自带的
    /// 格式描述为准。注意：SFSpeech 不正确处理立体声 PCM，
    /// iPhone 内置麦克风是单声道，走这条路；非单声道时走下面的
    /// onAudioBuffer（PCM 回落）。
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    /// PCM 回落回调（非单声道音频时用）。
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?

    enum VideoQuality: String, CaseIterable, Identifiable {
        case hd1080p = "1080p"
        case hd4K = "4K"
        var id: String { rawValue }
        var sessionPreset: AVCaptureSession.Preset {
            switch self {
            case .hd1080p: return .hd1920x1080
            case .hd4K: return .hd4K3840x2160
            }
        }
        var width: Int { self == .hd4K ? 3840 : 1920 }
        var height: Int { self == .hd4K ? 2160 : 1080 }
    }

    // 预览视图由 BeautyPreviewView 持有，管理器只弱引用，避免循环引用。
    weak var previewView: BeautyPreviewView?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.liu.teleprompter.session")
    private let videoOutputQueue = DispatchQueue(label: "com.liu.teleprompter.video")
    private let audioOutputQueue = DispatchQueue(label: "com.liu.teleprompter.audio")

    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()

    private var ciContext: CIContext?
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var recordingURL: URL?
    private var sessionStartTime: CMTime?
    private var isWriting = false

    private let stateLock = NSLock()
    private var _beautySnapshot = BeautySettings.default
    private var _mirrorSnapshot = true
    private var _qualitySnapshot: VideoQuality = .hd1080p

    /// 正在停止录像：stopRecording 一开始就置位，视频/音频回调看到它就
    /// 立刻丢弃往 writer 写入的帧；随后 stopRecording 会等已在途的帧排空，
    /// 才调 finishWriting。
    private var isStopping = false

    /// 对焦/曝光坐标换算用的隐藏预览层（不加入任何视图，只做“屏幕点 → 摄像头感应点”的纯数学换算）
    private let conversionPreviewLayer: AVCaptureVideoPreviewLayer
    /// 当前曝光补偿（主线程读取，供滑杆回显）
    private(set) var currentExposureBias: Float = 0

    override init() {
        // Metal 优先（快、省电），没有 Metal 就回落 CPU
        if let device = MTLCreateSystemDefaultDevice() {
            ciContext = CIContext(mtlDevice: device)
        } else {
            ciContext = CIContext(options: [.useSoftwareRenderer: false])
        }
        conversionPreviewLayer = AVCaptureVideoPreviewLayer(session: session)
        conversionPreviewLayer.videoGravity = .resizeAspectFill
        super.init()
        configureConversionPreviewLayer()
    }

    // MARK: - 会话

    func checkPermissionAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            requestAudioPermissionAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    self?.requestAudioPermissionAndStart()
                } else {
                    DispatchQueue.main.async {
                        self?.errorMessage = "请在设置里打开相机权限，否则无法录像。"
                    }
                }
            }
        default:
            DispatchQueue.main.async {
                self.errorMessage = "相机权限未打开，请在设置里打开。"
            }
        }
    }

    private func requestAudioPermissionAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.startSession()
            }
        default:
            startSession()
        }
    }

    func startSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSession()
            self.session.startRunning()
            DispatchQueue.main.async { self.isSessionRunning = self.session.isRunning }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isRecording { self.stopRecording() }
            self.session.stopRunning()
            DispatchQueue.main.async { self.isSessionRunning = false }
        }
    }

    func switchCamera() {
        let nextPosition: AVCaptureDevice.Position = (currentPosition == .front) ? .back : .front
        currentPosition = nextPosition
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSession(position: nextPosition)
        }
    }

    func setQuality(_ quality: VideoQuality) {
        if videoQuality != quality {
            videoQuality = quality
        }
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(quality.sessionPreset) {
                self.session.sessionPreset = quality.sessionPreset
            }
            if let connection = self.videoDataOutput.connection(with: .video) {
                self.applyPortraitConnectionSettings(connection)
            }
            self.session.commitConfiguration()
        }
    }

    // MARK: - 对焦与曝光（点按预览画面的某一点）

    /// 对预览画面上的点对焦 + 测光。point 为预览视图坐标（左上角原点，像素 = 点）。
    /// 换算用隐藏的 AVCaptureVideoPreviewLayer 做“屏幕点 → 感应点”的纯数学换算，
    /// 与 Metal 预览一样按 aspectFill 裁剪；镜头镜像开启时先水平翻转 x。
    func focus(at point: CGPoint, inPreviewSize size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        stateLock.lock()
        let mirror = _mirrorSnapshot
        stateLock.unlock()

        var layerPoint = point
        if mirror {
            layerPoint.x = size.width - layerPoint.x
        }
        // init 时会话尚无输入、connection 可能为 nil，换算前再应用一次
        configureConversionPreviewLayer()
        conversionPreviewLayer.frame = CGRect(origin: .zero, size: size)
        let devicePoint = conversionPreviewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    }
                }
                device.unlockForConfiguration()
            } catch {
                DispatchQueue.main.async {
                    self.errorMessage = "对焦失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 曝光补偿（通常 -2 ~ +2，按设备实际范围夹取）
    func setExposureBias(_ bias: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device,
                  device.maxExposureTargetBias > device.minExposureTargetBias else { return }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, bias))
            device.setExposureTargetBias(clamped) { _ in
                DispatchQueue.main.async {
                    self.currentExposureBias = clamped
                }
            }
        }
    }

    /// 镜像 / 旋转是 AVCaptureConnection 的属性（不是预览层本身的）
    private func configureConversionPreviewLayer() {
        guard let connection = conversionPreviewLayer.connection else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
    }

    private func applyPortraitConnectionSettings(_ connection: AVCaptureConnection) {
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
        } else {
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
        }
        // 采集连接永远不镜像：帧就是传感器真实方向。
        // 镜像的唯一翻转点在 processVideoSampleBuffer（见 mirrorMode）。
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
    }

    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(
            .playAndRecord,
            mode: .videoRecording,
            options: [.defaultToSpeaker, .allowBluetooth]
        )
        try? audioSession.setActive(true)
    }

    private func configureSession(position: AVCaptureDevice.Position? = nil) {
        configureAudioSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        stateLock.lock()
        let activeQuality = _qualitySnapshot
        stateLock.unlock()
        let activePosition = position ?? currentPosition

        // 清掉旧输入/输出，重建（切换前后摄、改清晰度都走这里）
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        if session.canSetSessionPreset(activeQuality.sessionPreset) {
            session.sessionPreset = activeQuality.sessionPreset
        }

        // 视频输入
        guard let videoDevice = AVCaptureDevice.default(
            .builtInWideAngleCamera, for: .video, position: activePosition
        ), let videoDeviceInput = try? AVCaptureDeviceInput(device: videoDevice),
              session.canAddInput(videoDeviceInput) else {
            DispatchQueue.main.async { self.errorMessage = "找不到摄像头。" }
            return
        }
        session.addInput(videoDeviceInput)
        videoInput = videoDeviceInput

        // 音频输入（预览跟读和录像共享同一路 AVCaptureAudioDataOutput，彻底不抢麦克风）
        if let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioDeviceInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioDeviceInput) {
            session.addInput(audioDeviceInput)
            audioInput = audioDeviceInput
        }

        // 视频帧输出：逐帧处理才能加美颜
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoDataOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
        if session.canAddOutput(videoDataOutput) { session.addOutput(videoDataOutput) }
        if let connection = videoDataOutput.connection(with: .video) {
            applyPortraitConnectionSettings(connection)
        }

        // 音频帧输出
        audioDataOutput.setSampleBufferDelegate(self, queue: audioOutputQueue)
        if session.canAddOutput(audioDataOutput) { session.addOutput(audioDataOutput) }
    }

    // MARK: - 录像（美颜后的帧写进 AVAssetWriter）

    func startRecording() {
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("teleprompter-\(UUID().uuidString).mp4")
            self.recordingURL = url
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                self.stateLock.lock()
                let activeQuality = self._qualitySnapshot
                self.stateLock.unlock()
                // 竖屏：宽高互换（1080p 竖屏就是 1080x1920）
                let width = activeQuality.height
                let height = activeQuality.width
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: activeQuality == .hd4K ? 20_000_000 : 10_000_000
                    ]
                ]
                let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                videoInput.expectsMediaDataInRealTime = true
                // 写盘不翻转：镜像已经在 processVideoSampleBuffer 里
                // 对像素做过了（预览和录像同一张图），这里再翻就翻两次。
                // transform 永远 .identity。
                videoInput.transform = .identity
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: videoInput,
                    sourcePixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey as String: width,
                        kCVPixelBufferHeightKey as String: height
                    ]
                )
                let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 128_000
                ])
                audioInput.expectsMediaDataInRealTime = true
                if writer.canAdd(videoInput) { writer.add(videoInput) }
                if writer.canAdd(audioInput) { writer.add(audioInput) }
                self.assetWriter = writer
                self.videoWriterInput = videoInput
                self.audioWriterInput = audioInput
                self.pixelBufferAdaptor = adaptor
                self.sessionStartTime = nil
                self.isWriting = false
                self.isStopping = false
                DispatchQueue.main.async { self.isRecording = true }
            } catch {
                DispatchQueue.main.async { self.errorMessage = "开始录像失败：\(error.localizedDescription)" }
            }
        }
    }

    func stopRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.isRecording else { return }
            // 1) 先立“正在停止”旗：新到的视频/音频回调看到它就立刻丢弃，
            //    不再往 writer 里 append。（isRecording 是 @Published，
            //    只能在主线程改，这里不用它当停写信号。）
            self.isStopping = true
            // 2) 排空已在途的帧：视频/音频回调都在各自的串行队列上，
            //    空任务同步等到它们跑完才返回，之后不可能再有 append。
            //    回调里只有 main.async，不会回头等 sessionQueue，不会死锁。
            self.videoOutputQueue.sync {}
            self.audioOutputQueue.sync {}

            // 3) 拿到本地引用再清共享状态
            let writer = self.assetWriter
            let videoInput = self.videoWriterInput
            let audioInput = self.audioWriterInput
            let url = self.recordingURL
            let hadFrames = self.sessionStartTime != nil
            self.assetWriter = nil
            self.videoWriterInput = nil
            self.audioWriterInput = nil
            self.pixelBufferAdaptor = nil
            self.isWriting = false
            self.sessionStartTime = nil
            DispatchQueue.main.async { self.isRecording = false }

            guard let writer, let url else {
                self.isStopping = false
                return
            }
            // 4) 一帧都没写进来（刚点开始就点停止、或会话中途被切断）：
            //    writer 根本没 startWriting，直接取消，别拿空文件去存相册
            //    （无效视频传给 Photos 会抛异常闪退）。
            guard hadFrames, writer.status == .writing else {
                writer.cancelWriting()
                self.isStopping = false
                DispatchQueue.main.async {
                    self.errorMessage = "录像太短，没有录到画面，请重新录一段再保存。"
                }
                return
            }
            // 5) 先把输入标记完成，再收尾——苹果要求 finishWriting 前必须这么做，
            //    否则写出的文件可能缺 track、不完整。
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            writer.finishWriting { [weak self] in
                guard let self else { return }
                self.isStopping = false
                // 6) 写盘失败也别碰相册：只报错误，不拿坏文件去保存
                guard writer.status == .completed else {
                    DispatchQueue.main.async {
                        self.errorMessage = "保存失败：\(writer.error?.localizedDescription ?? "录像文件写坏了")，请重新录一段。"
                    }
                    return
                }
                self.saveVideoToPhotos(url: url)
            }
        }
    }

    private func saveVideoToPhotos(url: URL) {
        // 先验文件：写盘成功也可能只有音频轨/文件异常，无效视频传给
        // Photos 会在 performChanges 里抛异常闪退，绝不能直接调保存。
        // （修 2026-12-10 保存闪退的第二道防线）
        guard FileManager.default.fileExists(atPath: url.path),
              let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
              size.intValue > 0 else {
            DispatchQueue.main.async {
                self.errorMessage = "保存失败：录像文件是空的，请重新录一段。"
            }
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.errorMessage = "视频已保存在 App 沙盒，但没有相册权限，无法存到相册。"
                }
                return
            }
            // creationRequestForAssetFromVideo 在文件无效时返回 nil：
            // 记下来，失败时不把 lastSavedVideoURL 置位，避免界面
            // 误弹“视频已保存到相册”。
            var requestCreated = false
            PHPhotoLibrary.shared().performChanges({
                if PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) != nil {
                    requestCreated = true
                }
            }) { success, error in
                DispatchQueue.main.async {
                    if success, requestCreated {
                        self.lastSavedVideoURL = url
                        self.errorMessage = nil
                    } else {
                        self.errorMessage = "保存到相册失败：\(error?.localizedDescription ?? "视频文件无效")"
                    }
                }
            }
        }
    }

    // MARK: - 帧处理：美颜 -> 预览 + 写盘

    /// 竖屏目标尺寸（宽×高）：1080p 档是 1080x1920，4K 档是 2160x3840。
    /// 和 AVAssetWriter 的宽高是同一对数，预览和录像共用。
    private var portraitTargetSize: (width: Int, height: Int) {
        stateLock.lock()
        let q = _qualitySnapshot
        stateLock.unlock()
        return (q.height, q.width)
    }

    /// 把一帧归一化成竖屏目标尺寸（aspectFill 裁剪 + 缩放到目标尺寸，
    /// extent 永远是 (0, 0, 目标宽, 目标高)）。
    /// 根因：sessionPreset 是 16:9 横向（.hd1920x1080），
    /// AVCaptureVideoDataOutput 交出来的像素缓冲永远是 1920x1080 横向，
    /// connection.videoOrientation = .portrait 只改元数据、不改缓冲尺寸。
    /// 旧代码把这张横向图直接拿去预览裁剪、直接 render 进 1080x1920
    /// 的写盘缓冲：预览按横向图算裁剪、写盘按 1:1 往竖屏缓冲里贴，
    /// 两边都对不上竖屏 9:16，录出来带黑边、画面不完整、脸被裁。
    /// 所以在源头（美颜/虚化/镜像之前）就归一化成竖屏，之后美颜、
    /// 虚化 mask、镜像翻转、预览、写盘看到的都是同一张竖屏图，
    /// 预览满了录出来也满，录出来满了预览也满。
    private func portraitFrame(from image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0,
              extent.width.isFinite, extent.height.isFinite else { return image }
        let targetWidth = CGFloat(portraitTargetSize.width)
        let targetHeight = CGFloat(portraitTargetSize.height)
        let targetAspect = targetWidth / targetHeight
        // 已经是竖屏目标尺寸（或比例一致）且原点在 (0,0)：直接返回，
        // 不重复裁剪。原点也要查：之前这里不查原点，移位过的图
        // （见下面的矩阵说明）会被当成已归一化直接返回，移位就
        // 一直带到预览和写盘里。
        if abs(extent.width / extent.height - targetAspect) < 0.01,
           abs(extent.width - targetWidth) < 1.0,
           abs(extent.height - targetHeight) < 1.0,
           abs(extent.minX) < 1.0, abs(extent.minY) < 1.0 {
            return image
        }
        let imageAspect = extent.width / extent.height
        let cropRect: CGRect
        if imageAspect > targetAspect {
            // 横向来源：左右裁，留中间 9:16 的竖条，上下完整。
            let cropWidth = extent.height * targetAspect
            cropRect = CGRect(x: extent.minX + (extent.width - cropWidth) / 2,
                              y: extent.minY,
                              width: cropWidth,
                              height: extent.height)
        } else {
            // 纵向来源（比例比目标瘦）：上下裁，留中间。
            let cropHeight = extent.width / targetAspect
            cropRect = CGRect(x: extent.minX,
                              y: extent.minY + (extent.height - cropHeight) / 2,
                              width: extent.width,
                              height: cropHeight)
        }
        let cropped = image.cropped(to: cropRect)
        // 显式矩阵，不用 T(-minX).concatenating(S) 链式拼：
        // CGAffineTransform 的链式是后拼的先作用于点，旧写法是
        // “先按原尺寸缩放、再按未缩放的 minX 平移”，结果图整体
        // 向右平移了 minX*(scale-1)——1920x1080 横向源约 +510px，
        // 镜像后再翻成 -510px；extent 原点不在 (0,0)，预览裁剪
        // 和写盘 bounds 都跟着错位，画面偏一边、另一边留黑。
        // 显式矩阵一步到位：(minX, minY) -> (0, 0)，
        // (maxX, maxY) -> (目标宽, 目标高)。
        let sx = targetWidth / cropRect.width
        let sy = targetHeight / cropRect.height
        let transform = CGAffineTransform(a: sx, b: 0, c: 0, d: sy,
                                           tx: -cropRect.minX * sx,
                                           ty: -cropRect.minY * sy)
        return cropped.transformed(by: transform)
    }

    private func processVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        // 0) 先归一化成竖屏 1080x1920（或 4K 2160x3840）：之后的美颜、
        //    镜像、预览、写盘全部用这张竖屏图，方向只在这里定一次。
        let ciImage = portraitFrame(from: CIImage(cvPixelBuffer: pixelBuffer))
        // 1) 线程安全地读取美颜和镜像快照
        stateLock.lock()
        let beauty = _beautySnapshot
        let mirror = _mirrorSnapshot
        stateLock.unlock()

        var filtered = BeautyFilter.apply(to: ciImage, settings: beauty)

        // 1.5) 镜像（所见即所得的唯一翻转点）：开关开就把美颜后的图水平翻一次，
        // 预览和录像用的就是这张翻过的图，两边一致。
        if mirror {
            let minX = filtered.extent.minX
            let maxX = filtered.extent.maxX
            filtered = filtered.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1,
                                                                   tx: minX + maxX, ty: 0))
        }

        // 兜底：美颜滤镜可能让 extent 原点漂移，漂了就重新归一化一次，保证
        // 预览满、录出来也满，两边永远是同一张图。
        let targetRect = CGRect(x: 0, y: 0,
                                width: CGFloat(portraitTargetSize.width),
                                height: CGFloat(portraitTargetSize.height))
        if filtered.extent != targetRect {
            filtered = portraitFrame(from: filtered)
        }

        // 2) 预览：把美颜后的图交给 Metal 预览视图（每帧都刷新，用户看到的就是带美颜的）
        if let previewView {
            DispatchQueue.main.async { previewView.display(filtered) }
        }

        // 3) 录像：美颜后渲染成新的像素缓冲再写盘；没开美颜和镜像就直接写原帧，省 CPU
        guard !isStopping, isRecording, let writer = assetWriter,
              let videoInput = videoWriterInput,
              let adaptor = pixelBufferAdaptor else { return }

        if sessionStartTime == nil {
            sessionStartTime = presentationTime
            writer.startWriting()
            writer.startSession(atSourceTime: presentationTime)
            isWriting = true
        }
        guard isWriting, writer.status == .writing, videoInput.isReadyForMoreMediaData else { return }

        if (beauty.enabled && beauty.intensity > 0.001) || mirror {
            // 美颜/镜像/虚化任何一个开了，都要把处理过的图渲染出来再写盘；
            // 只有三者全关，才直接写原帧省 CPU。
            // 以前这里只看美颜开关：美颜关了镜像就丢了，录出来和预览
            // 不是一张图——这也是“镜像不管用”的原因之一。
            guard let context = ciContext,
                  let pool = adaptor.pixelBufferPool else { return }
            var outputBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer) == kCVReturnSuccess,
                  let outputBuffer else { return }
            // 注意：filtered 在源头已经归一化成竖屏目标尺寸
            // （1080x1920 或 4K 2160x3840），原点 (0,0)，和写盘缓冲
            // 尺寸完全一致；render(bounds:) 是 1:1 画的，所以
            // bounds=extent 正好铺满整个缓冲，不留黑边、不裁切。
            // （bounds 本身不会拉伸：尺寸对不上时黑边就是这么来的，
            // 见 BeautyPreviewView.draw 的 Run #50 教训。）
            context.render(filtered, to: outputBuffer,
                           bounds: filtered.extent,
                           colorSpace: CGColorSpaceCreateDeviceRGB())
            adaptor.append(outputBuffer, withPresentationTime: presentationTime)
        } else {
            adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
        }
    }

    private func processAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        // 音频流全程喂给语音识别（预览与录像共用同一路，不再和 AVAudioEngine 抢麦克风）
        if let handler = onAudioSampleBuffer, audioChannelCount(of: sampleBuffer) == 1 {
            handler(sampleBuffer)
        } else if let pcmHandler = onAudioBuffer,
                  let pcmBuffer = monoPCMBuffer(from: sampleBuffer) {
            pcmHandler(pcmBuffer)
        }

        guard !isStopping, isRecording, isWriting, let writer = assetWriter,
              let audioInput = audioWriterInput,
              writer.status == .writing, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sampleBuffer)
    }

    /// 该音频帧的声道数（格式描述里的 mChannelsPerFrame）。
    /// 拿不到就按 1 算——iPhone 内置麦克风就是单声道。
    private func audioChannelCount(of sampleBuffer: CMSampleBuffer) -> Int {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return 1 }
        return Int(asbd.pointee.mChannelsPerFrame)
    }

    /// 把多声道 AVCaptureAudioDataOutput 音频帧转为单声道 AVAudioPCMBuffer，供 SFSpeechRecognizer 使用。
    private func monoPCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let srcFormat = AVAudioFormat(streamDescription: asbd) else { return nil }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        let channels = max(1, Int(srcFormat.channelCount))
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: srcFormat.sampleRate,
            channels: 1,
            interleaved: false
        ), let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frameCount) else {
            return nil
        }
        monoBuffer.frameLength = frameCount

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength, dataPointerOut: &dataPointer
        )
        guard status == noErr, let srcRaw = dataPointer, let dst = monoBuffer.int16ChannelData else { return nil }

        if srcFormat.commonFormat == .pcmFormatInt16 {
            srcRaw.withMemoryRebound(to: Int16.self, capacity: Int(frameCount) * channels) { srcPtr in
                for i in 0..<Int(frameCount) {
                    dst[0][i] = srcPtr[i * channels]
                }
            }
            return monoBuffer
        } else if srcFormat.commonFormat == .pcmFormatFloat32 {
            srcRaw.withMemoryRebound(to: Float.self, capacity: Int(frameCount) * channels) { srcPtr in
                for i in 0..<Int(frameCount) {
                    let clamped = max(-1.0, min(1.0, srcPtr[i * channels]))
                    dst[0][i] = Int16(clamped * Float(Int16.max))
                }
            }
            return monoBuffer
        }
        return nil
    }
}

// MARK: - AVCapture 输出代理

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoDataOutput {
            processVideoSampleBuffer(sampleBuffer)
        } else if output === audioDataOutput {
            processAudioSampleBuffer(sampleBuffer)
        }
    }
}
