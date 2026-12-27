import AVFoundation
import CoreImage
import UIKit
import Photos

final class CameraManager: NSObject, ObservableObject {
    @Published var preview: UIImage?
    @Published var isFront = true
    @Published var flashOn = false
    @Published var mirrorOn = true   // 镜像开关：开=前置预览/拍照左右翻转如照镜子（默认开）；关=所见即真实方向，文字不反
    @Published var isRecording = false
    @Published var authorized = true

    var params = BeautyParams()
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "beauty.camera")
    private let engine = BeautyEngine()
    private var videoInput: AVCaptureDeviceInput?
    private var movieOutput = AVCaptureMovieFileOutput()
    private var lastFrame: CIImage?
    private let ciCtx = CIContext()

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
            DispatchQueue.main.async { self?.authorized = ok }
            if ok { self?.queue.async { self?.configure() } }
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080
        addInput(front: true)
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(out) { session.addOutput(out) }
        if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        session.commitConfiguration()
        session.startRunning()
    }

    private func addInput(front: Bool) {
        if let old = videoInput { session.removeInput(old) }
        let pos: AVCaptureDevice.Position = front ? .front : .back
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input) else { return }
        session.addInput(input)
        videoInput = input
        if let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic),
           session.inputs.contains(where: { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }) == false,
           session.canAddInput(micIn) { session.addInput(micIn) }
    }

    func flip() {
        isFront.toggle()
        queue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            self.addInput(front: self.isFront)
            self.session.commitConfiguration()
        }
    }

    /// 拍照：取当前美颜帧 + 贴纸合成，存相册
    func capturePhoto(stickers: [StickerItem], completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self, let frame = self.lastFrame,
                  let base = self.engine.render(self.engine.process(frame, params: self.params)) else {
                DispatchQueue.main.async { completion(false) }; return
            }
            let final = StickerRenderer.compose(base: base, stickers: stickers)
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async { completion(false) }; return
                }
                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: final)
                } completionHandler: { ok, _ in
                    DispatchQueue.main.async { completion(ok) }
                }
            }
        }
    }

    func toggleRecord() {
        if isRecording { movieOutput.stopRecording(); return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("beauty-\(Int(Date().timeIntervalSince1970)).mov")
        movieOutput.startRecording(to: url, recordingDelegate: self)
        isRecording = true
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buf = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var img = CIImage(cvPixelBuffer: buf)
        // 竖屏方向修正 + 前置镜像（受镜像开关控制，预览与拍照一致；后置不镜像）
        img = img.oriented(.right)
        if isFront && mirrorOn { img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            .transformed(by: CGAffineTransform(translationX: img.extent.width, y: 0)) }
        lastFrame = img
        let processed = engine.process(img, params: params)
        if let ui = engine.render(processed) {
            DispatchQueue.main.async { [weak self] in self?.preview = ui }
        }
    }
}

extension CameraManager: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async { self.isRecording = false }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
        }
    }
}

enum StickerRenderer {
    static func compose(base: UIImage, stickers: [StickerItem]) -> UIImage {
        let size = base.size
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            base.draw(in: CGRect(origin: .zero, size: size))
            for s in stickers {
                let fontSize = size.width * 0.14 * s.scale
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: fontSize)]
                let str = s.text as NSString
                let ts = str.size(withAttributes: attrs)
                let origin = CGPoint(x: s.x * size.width - ts.width / 2,
                                     y: s.y * size.height - ts.height / 2)
                str.draw(at: origin, withAttributes: attrs)
            }
        }
    }
}
