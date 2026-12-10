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
    // 镜像不在这里翻：CameraManager 在 processVideoSampleBuffer 里
    // 对美颜后的图只翻一次（预览和录像用同一张翻过的图，所见即所得），
    // 这里再翻就翻两次、又反回去了。2026-12-10 镜像返工的教训。
    // 所以这个视图不再有 previewMirrored 属性。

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

        // 全屏铺满（aspectFill）：按视图比例从画面中间裁一块，
        // 刚好填满整个屏幕，上下不留黑条。
        // 2026-12-10 真机教训：以前这里算了 drawRect 却没用，render 时
        // 直接把整个屏幕尺寸当成“画面区域”传进去，超出了相机画面的
        // 实际范围，超出的部分就是黑的——上半屏 1/3 黑条就是这么来的。
        // 正确做法：bounds 必须是画面 extent 里的一块裁剪区，
        // CoreImage 会把这块区域铺满整个 texture。
        // 2026-12-10 全屏返工：CameraManager 在源头已经把帧归一化成
        // 竖屏 1080x1920（或 4K 2160x3840），这里拿到的 image 一定是
        // 竖屏图；aspectFill 只裁掉一点点左右或上下，铺满整个屏幕，
        // 预览和录像用的是同一张图，不会预览满了、录出来又带黑边。
        let drawableSize = view.drawableSize
        let imageRect = image.extent
        guard imageRect.width > 0, imageRect.height > 0,
              imageRect.width.isFinite, imageRect.height.isFinite else { return }
        let scale = max(drawableSize.width / imageRect.width,
                        drawableSize.height / imageRect.height)
        let cropWidth = drawableSize.width / scale
        let cropHeight = drawableSize.height / scale
        let cropRect = CGRect(
            x: imageRect.minX + (imageRect.width - cropWidth) / 2,
            y: imageRect.minY + (imageRect.height - cropHeight) / 2,
            width: cropWidth,
            height: cropHeight
        )
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        context.render(
            image,
            to: drawable.texture,
            commandBuffer: nil,
            bounds: cropRect,
            colorSpace: colorSpace
        )
        drawable.present()
    }
}

// MARK: - SwiftUI 包装

struct CameraPreviewView: UIViewRepresentable {
    @ObservedObject var camera: CameraManager
    // 镜像开关不传进来：翻转只在 CameraManager 里做一次，
    // 预览和录像共用翻过的图，所见即所得。

    func makeUIView(context: Context) -> BeautyPreviewView {
        let view = BeautyPreviewView()
        camera.previewView = view
        return view
    }

    func updateUIView(_ uiView: BeautyPreviewView, context: Context) {
        camera.previewView = uiView
    }
}
