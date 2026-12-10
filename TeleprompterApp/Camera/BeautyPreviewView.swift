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
        // 再显式缩放到 drawable 的像素尺寸，extent 严格等于
        // (0, 0, drawableW, drawableH)，然后按 bounds=extent 渲染。
        // 2026-12-10 Run #50 真机教训：以前这里只算了 cropRect 就
        // 直接 render(bounds: cropRect)，以为 CoreImage 会把这块
        // 区域拉伸铺满整个 texture——不会。render(bounds:) 是按像素
        // 1:1 画的，不自动缩放：1080x1920 的图（裁后约 887x1920）
        // 画进 1170x2532 的 texture，只占左上约 3/4，右边一条竖黑
        // 条、上下也有黑边，脸还被裁——截图就是这个样子。
        // 所以必须先把图缩放到 drawable 尺寸再 render，缩放这一步
        // 不能省，也不能指望 bounds 去做。
        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }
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
        let cropped = image.cropped(to: cropRect)
        // 显式矩阵，不用 concatenating/translatedBy 链式拼：
        // (minX, minY) -> (0, 0)，(maxX, maxY) -> (drawableW, drawableH)，
        // 一步到位，没有“先缩放后平移还是先平移后缩放”的歧义。
        let sx = drawableSize.width / cropRect.width
        let sy = drawableSize.height / cropRect.height
        let transform = CGAffineTransform(a: sx, b: 0, c: 0, d: sy,
                                           tx: -cropRect.minX * sx,
                                           ty: -cropRect.minY * sy)
        let scaled = cropped.transformed(by: transform)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        context.render(
            scaled,
            to: drawable.texture,
            commandBuffer: nil,
            bounds: CGRect(origin: .zero, size: drawableSize),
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
