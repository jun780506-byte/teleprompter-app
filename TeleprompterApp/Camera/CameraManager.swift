import AVFoundation
import CoreImage
import MetalKit
import Photos
import UIKit
import Vision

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
    @Published var videoQuality: VideoQuality = .hd1080p

    /// 美颜设置。RecorderView 的滑块直接改这里，预览和录像共用同一份。
    @Published var beauty = BeautySettings.default

    /// 镜像开关（所见即所得，2026-12-10 返工后定版）：
    /// 开 = 预览翻、录出来的视频也翻；关 = 预览不翻、录出来也不翻。
    /// 翻转只在 processVideoSampleBuffer 里对美颜后的图做一次，
    /// 预览和写盘用的是同一张图，所以两边永远一致。
    /// 千万别再在别处翻：采集连接 isVideoMirrored、写盘 transform、
    /// 预览 draw 里再翻一次，都会和这里叠加翻两次、又反回去——
    /// 之前“开和关录出来都是反的”就是这么来的。
    @Published var mirrorMode = true

    /// 背景虚化设置（Vision 人像分割，默认关）。预览和录像共用同一份。
    @Published var backgroundBlur = BackgroundBlurSettings.default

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

    /// 背景虚化用人像分割：只隔 3 帧更新一次 mask（每帧做太耗 CPU，
    /// 会卡、发热），中间帧复用上一次的 mask。mask 和原图是同一帧
    /// 的像素缓冲对齐的；镜像翻转在虚化之后做，翻的是合成好的整张图，
    /// 所以 mask 不会错位。
    private lazy var personSegmentationRequest: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        return request
    }()
    private var cachedPersonMask: CIImage?
    private var videoFrameCounter = 0
    /// 正在停止录像：stopRecording 一开始就置位，视频/音频回调看到它就
    /// 立刻丢弃帧，不再往 writer 里 append；随后 stopRecording 会等
    /// 已在途的帧排空，才调 finishWriting。
    /// （修 2026-12-10 保存闪退：原来 stop 时正在 render/append 的帧
    /// 会撞上 finishWriting，AVFoundation 直接抛异常闪退。）
    private var isStopping = false

    override init() {
        super.init()
        // Metal 优先（快、省电），没有 Metal 就回落 CPU
        if let device = MTLCreateSystemDefaultDevice() {
            ciContext = CIContext(mtlDevice: device)
        } else {
            ciContext = CIContext(options: [.useSoftwareRenderer: false])
        }
    }

    // MARK: - 会话

    func checkPermissionAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted { self?.startSession() }
                else {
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
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentPosition = (self.currentPosition == .front) ? .back : .front
            self.configureSession()
        }
        DispatchQueue.main.async { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func setQuality(_ quality: VideoQuality) {
        videoQuality = quality
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(quality.sessionPreset) {
                self.session.sessionPreset = quality.sessionPreset
            }
            self.session.commitConfiguration()
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // 清掉旧输入/输出，重建（切换前后摄、改清晰度都走这里）
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        if session.canSetSessionPreset(videoQuality.sessionPreset) {
            session.sessionPreset = videoQuality.sessionPreset
        }

        // 视频输入
        guard let videoDevice = AVCaptureDevice.default(
            .builtInWideAngleCamera, for: .video, position: currentPosition
        ), let videoDeviceInput = try? AVCaptureDeviceInput(device: videoDevice),
              session.canAddInput(videoDeviceInput) else {
            DispatchQueue.main.async { self.errorMessage = "找不到摄像头。" }
            return
        }
        session.addInput(videoDeviceInput)
        videoInput = videoDeviceInput

        // 音频输入（跟读和录音都要用麦克风，录像时跟读会先停掉再开录，见 RecorderView）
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
            connection.videoOrientation = .portrait
            // 采集连接永远不镜像：帧就是传感器真实方向。
            // 镜像的唯一翻转点在 processVideoSampleBuffer（见 mirrorMode），
            // 预览和录像共用翻过的图，所见即所得。
            connection.isVideoMirrored = false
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
                // 竖屏：宽高互换（1080p 竖屏就是 1080x1920）
                let width = self.videoQuality.height
                let height = self.videoQuality.width
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: self.videoQuality == .hd4K ? 20_000_000 : 10_000_000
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
        (videoQuality.height, videoQuality.width)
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
        //    虚化、镜像、预览、写盘全部用这张竖屏图，方向只在这里定一次。
        let ciImage = portraitFrame(from: CIImage(cvPixelBuffer: pixelBuffer))
        // 1) 先取当前美颜设置（主线程改滑块，这里只读）
        let beauty = self.beauty
        var filtered = BeautyFilter.apply(to: ciImage, settings: beauty)

        // 1.5) 背景虚化（开关默认关）：用人像分割抠出人，只模糊背景。
        // 分割只隔 3 帧更新一次 mask，中间帧复用；分割失败就用上一次
        // 的 mask，实在没有 mask 就不虚化，不影响正常录像。
        if backgroundBlur.enabled, backgroundBlur.intensity > 0.001 {
            videoFrameCounter += 1
            if videoFrameCounter % 3 == 0 {
                let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
                try? handler.perform([personSegmentationRequest])
                if let observation = personSegmentationRequest.results?.first as? VNPixelBufferObservation {
                    let maskBuffer = observation.pixelBuffer
                    let mask = CIImage(cvPixelBuffer: maskBuffer)
                    let scaleX = filtered.extent.width / mask.extent.width
                    let scaleY = filtered.extent.height / mask.extent.height
                    cachedPersonMask = mask.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                }
            }
            filtered = BeautyFilter.applyBackgroundBlur(to: filtered, mask: cachedPersonMask, intensity: backgroundBlur.intensity)
        }

        // 1.6) 镜像（所见即所得的唯一翻转点）：开关开就把美颜+虚化后
        // 的图水平翻一次，预览和录像用的就是这张翻过的图，两边一致。
        // 注意顺序：必须在背景虚化之后翻——虚化的人像 mask 是按原图
        // 对齐的，先翻再虚化 mask 就错位了。
        // 注意美颜关时也要翻：下面写盘那路以前只在美颜开时才渲染
        // filtered、美颜关时直接写原帧，镜像就丢了。现在翻过的图
        // 只要开了镜像就走渲染写盘（见下面的 needsRender）。
        if mirrorMode {
            // 显式矩阵：x -> (minX + maxX) - x，extent 原地左右翻，
            // 原点不动。旧写法 S(-1).translatedBy(-width) 同样有
            // 链式顺序问题，移位过的图翻完原点更偏。
            let minX = filtered.extent.minX
            let maxX = filtered.extent.maxX
            filtered = filtered.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1,
                                                                   tx: minX + maxX, ty: 0))
        }

        // 兜底：美颜/虚化滤镜可能让 extent 原点漂移（CIMix 等输出
        // extent 不保证回原点）；预览和写盘都要求 extent 严格等于
        // (0, 0, 目标宽, 目标高），漂了就重新归一化一次，保证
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

        // 3) 录像：美颜后渲染成新的像素缓冲再写盘；没开美颜就直接写原帧，省 CPU
        //    isStopping 置位后（正在停止）立刻丢弃，不再 append——
        //    否则这帧可能撞上 finishWriting 而闪退。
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

        if (beauty.enabled && beauty.intensity > 0.001) || mirrorMode
            || (backgroundBlur.enabled && backgroundBlur.intensity > 0.001) {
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
        // 录像音频流喂跟读：开录时 RecorderView 把 onAudioSampleBuffer
        // 接上，这里把每一帧 CMSampleBuffer 直接交给语音识别，跟读就不用
        // AVAudioEngine 再抢麦克风，录像中也能按实际语速跟。
        // 单声道直接喂（appendAudioSampleBuffer）；非单声道才转 PCM
        // 回落——SFSpeech 不正确处理立体声 PCM。
        // 正在停止时不喂，避免喂给已经收尾的识别任务。
        if !isStopping {
            if let handler = onAudioSampleBuffer, audioChannelCount(of: sampleBuffer) == 1 {
                handler(sampleBuffer)
            } else if let pcmHandler = onAudioBuffer,
                      let pcmBuffer = pcmBuffer(from: sampleBuffer) {
                pcmHandler(pcmBuffer)
            }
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

    /// 把 AVCaptureAudioDataOutput 的音频帧转成 AVAudioPCMBuffer，
    /// 供 SFSpeechRecognizer 用。采集到的一般是 16 位 PCM 单声道。
    /// 注意：不用 CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer，
    /// 那个函数在 Swift 里要求一串参数标签，写错就编不过（#25 就是
    /// 这么挂的）；直接从 CMBlockBuffer 取连续数据指针，标签明确，
    /// 取不到就返回 nil，跟读回落到匀速，不影响录像。
    private func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let audioFormat = AVAudioFormat(streamDescription: asbd) else { return nil }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: frameCount),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        pcmBuffer.frameLength = frameCount
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard status == noErr, let src = dataPointer else { return nil }
        if let dst = pcmBuffer.int16ChannelData {
            memcpy(dst[0], src, min(totalLength, Int(frameCount) * MemoryLayout<Int16>.size * Int(audioFormat.channelCount)))
        } else if let dst = pcmBuffer.floatChannelData {
            memcpy(dst[0], src, min(totalLength, Int(frameCount) * MemoryLayout<Float>.size * Int(audioFormat.channelCount)))
        } else {
            return nil
        }
        return pcmBuffer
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
