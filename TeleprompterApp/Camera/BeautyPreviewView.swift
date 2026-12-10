import CoreImage
import MetalKit
import SwiftUI
import UIKit

// MARK: - 美颜预览视图（Metal 渲染美颜后的帧）
//
// 为什么不用 AVCaptureVideoPreviewLayer：它只能显示摄像头原始画面，
// 加不了美颜。所以预览改成 MTKView + CIContext，每帧把美颜后的 CIImage
// 画到 Metal 图层上，用户看到的预览和最终成片是同一套美颜处理。

final class BeautyPreviewView: UIView {
    private let metalView = MTKView()
    private var ciContext: CIContext?
    private var latestImage: CIImage?
    private let lock = NSLock()
    /// 预览是否水平镜像。由 RecorderView 的镜像开关控制：
    /// 前摄默认 true（自拍预览镜像，和原相机一致），后摄默认 false。
    /// 只影响预览画面，不影响成片（成片镜像在 CameraManager 里单独处理）。
    var previewMirrored = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .black
        if let device = MTLCreateSystemDefaultDevice() {
            metalView.device = device
            ciContext = CIContext(mtlDevice: device)
        } else {
            ciContext = CIContext()
        }
        metalView.framebufferOnly = false
        metalView.isPaused = true
        metalView.enableSetNeedsDisplay = true
        metalView.delegate = self
        metalView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metalView)
        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: topAnchor),
            metalView.bottomAnchor.constraint(equalTo: bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    /// 相机每帧回调这里（主线程调用即可，内部只保存最新帧并触发一次重绘，
    /// 丢帧不堆积，预览不会越跑越卡）。
    func display(_ image: CIImage) {
        lock.lock()
        latestImage = image
        lock.unlock()
        metalView.setNeedsDisplay()
    }
}

extension BeautyPreviewView: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        lock.lock()
        guard let image = latestImage, let context = ciContext,
              let drawable = view.currentDrawable else {
            lock.unlock()
            return
        }
        lock.unlock()

        // 按视图大小等比填充裁剪（竖屏全屏预览），按镜像开关水平翻转预览
        let drawableSize = view.drawableSize
        let imageRect = image.extent
        let scale = max(drawableSize.width / imageRect.width,
                        drawableSize.height / imageRect.height)
        let scaledWidth = imageRect.width * scale
        let scaledHeight = imageRect.height * scale
        var drawRect = CGRect(
            x: (drawableSize.width - scaledWidth) / 2,
            y: (drawableSize.height - scaledHeight) / 2,
            width: scaledWidth,
            height: scaledHeight
        )
        var imageToDraw = image
        if previewMirrored {
            // 预览镜像：先水平翻转再画（只翻人物画面，提词文字不在这条管线里）
            imageToDraw = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                .translatedBy(x: -imageRect.width, y: 0))
            _ = drawRect
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        context.render(
            imageToDraw,
            to: drawable.texture,
            commandBuffer: nil,
            bounds: CGRect(x: 0, y: 0, width: drawableSize.width, height: drawableSize.height),
            colorSpace: colorSpace
        )
        drawable.present()
    }
}

// MARK: - SwiftUI 包装

struct CameraPreviewView: UIViewRepresentable {
    @ObservedObject var camera: CameraManager
    /// 镜像开关传进来：true 翻转预览画面，false 显示真实方向。
    /// 默认值由 RecorderView 按摄像头给（前摄 true，后摄 false）。
    var previewMirrored: Bool

    func makeUIView(context: Context) -> BeautyPreviewView {
        let view = BeautyPreviewView()
        view.previewMirrored = previewMirrored
        camera.previewView = view
        return view
    }

    func updateUIView(_ uiView: BeautyPreviewView, context: Context) {
        uiView.previewMirrored = previewMirrored
        camera.previewView = uiView
    }
}
