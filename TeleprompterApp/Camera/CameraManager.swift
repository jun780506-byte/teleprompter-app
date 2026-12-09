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
    @Published var videoQuality: VideoQuality = .hd1080p

    /// 美颜设置。RecorderView 的滑块直接改这里，预览和录像共用同一份。
    @Published var beauty = BeautySettings.default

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
            // 前摄预览镜像，成片不镜像（和系统相机一致）
            connection.isVideoMirrored = (currentPosition == .front)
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
                let isFront = self.currentPosition == .front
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
                // 前摄成片不镜像，和系统相机一致
                videoInput.transform = isFront
                    ? CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: CGFloat(-width), y: 0)
                    : .identity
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
                DispatchQueue.main.async { self.isRecording = true }
            } catch {
                DispatchQueue.main.async { self.errorMessage = "开始录像失败：\(error.localizedDescription)" }
            }
        }
    }

    func stopRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.isRecording else { return }
            let writer = self.assetWriter
            let url = self.recordingURL
            self.isRecording = false
            self.assetWriter = nil
            self.videoWriterInput = nil
            self.audioWriterInput = nil
            self.pixelBufferAdaptor = nil
            self.isWriting = false
            DispatchQueue.main.async { self.isRecording = false }
            writer?.finishWriting { [weak self] in
                guard let self, let url else { return }
                self.saveVideoToPhotos(url: url)
            }
        }
    }

    private func saveVideoToPhotos(url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.errorMessage = "视频已保存在 App 沙盒，但没有相册权限，无法存到相册。"
                    self.lastSavedVideoURL = url
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        self.lastSavedVideoURL = url
                        self.errorMessage = nil
                    } else {
                        self.errorMessage = "保存到相册失败：\(error?.localizedDescription ?? "未知错误")"
                        self.lastSavedVideoURL = url
                    }
                }
            }
        }
    }

    // MARK: - 帧处理：美颜 -> 预览 + 写盘

    private func processVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        // 1) 先取当前美颜设置（主线程改滑块，这里只读）
        let beauty = self.beauty
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let filtered = BeautyFilter.apply(to: ciImage, settings: beauty)

        // 2) 预览：把美颜后的图交给 Metal 预览视图（每帧都刷新，用户看到的就是带美颜的）
        if let previewView {
            DispatchQueue.main.async { previewView.display(filtered) }
        }

        // 3) 录像：美颜后渲染成新的像素缓冲再写盘；没开美颜就直接写原帧，省 CPU
        guard isRecording, let writer = assetWriter,
              let videoInput = videoWriterInput,
              let adaptor = pixelBufferAdaptor else { return }

        if sessionStartTime == nil {
            sessionStartTime = presentationTime
            writer.startWriting()
            writer.startSession(atSourceTime: presentationTime)
            isWriting = true
        }
        guard isWriting, writer.status == .writing, videoInput.isReadyForMoreMediaData else { return }

        if beauty.enabled, beauty.intensity > 0.001 {
            guard let context = ciContext,
                  let pool = adaptor.pixelBufferPool else { return }
            var outputBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer) == kCVReturnSuccess,
                  let outputBuffer else { return }
            // 注意：竖屏下 CIImage 的 extent 是横向的，渲染时按目标宽高裁剪；
            // 这里用 context.render 到整块缓冲，方向由 videoInput.transform 修正。
            context.render(filtered, to: outputBuffer)
            adaptor.append(outputBuffer, withPresentationTime: presentationTime)
        } else {
            adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
        }
    }

    private func processAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isRecording, isWriting, let writer = assetWriter,
              let audioInput = audioWriterInput,
              writer.status == .writing, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sampleBuffer)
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
