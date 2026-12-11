import CoreImage
import Foundation

// MARK: - 美颜设置（全部免费，只用 iOS 自带 CoreImage，不用任何第三方 SDK）
//
// 诚实说明：CoreImage 没有基于人脸皮肤分割的付费级磨皮滤镜。
// 这里采用免费实时方案（高斯模糊 + 原图按上限 0.55 混合 + 轻微提亮），
// 默认强度控制在 40%（30-50% 区间内），既保留五官和头发细节，
// 又能柔和肤质；关掉开关则完全不处理，原画直出。
//
// 背景虚化说明：经评估，系统 Vision 人像分割在 1080p/4K 实时录像中
// 无法同时做到高帧率流畅与发丝边缘干净（隔帧缓存会拖影、高画质分割会卡顿发烫），
// 因此按要求不硬上卡顿、边缘糊的背景虚化版本。

struct BeautySettings: Equatable {
    /// 总开关，一键关就是 enabled = false
    var enabled: Bool = true
    /// 总强度 0...1，对应界面上的 0-100% 滑块，默认 0.4（40%，位于 30-50% 建议区间）
    var intensity: Float = 0.4
    /// 磨皮分量 0...1，默认 0.6
    var smoothing: Float = 0.6
    /// 美白/提亮分量 0...1，默认 0.5
    var brightening: Float = 0.5

    static let off = BeautySettings(enabled: false, intensity: 0, smoothing: 0, brightening: 0)
    static let `default` = BeautySettings(enabled: true, intensity: 0.4, smoothing: 0.6, brightening: 0.5)
}

enum BeautyFilter {
    /// 对一帧 CIImage 应用美颜。enabled 为 false 或 intensity 为 0 时原样返回，
    /// 不做任何拷贝，录像和预览都不受影响。
    static func apply(to image: CIImage, settings: BeautySettings) -> CIImage {
        guard settings.enabled, settings.intensity > 0.001 else { return image }

        var result = image
        let intensity = settings.intensity

        // 1) 磨皮：模糊图与原图按强度混合，混合上限严格压在 0.55 以内
        let smoothAmount = settings.smoothing * intensity
        if smoothAmount > 0.001 {
            let blurred = image
                .clampedToExtent()
                .applyingGaussianBlur(sigma: Double(2.0 + 6.0 * smoothAmount))
                .cropped(to: image.extent)
            let mixWeight = Double(min(0.55, smoothAmount * 0.55))
            if let mix = CIFilter(name: "CIMix") {
                mix.setValue(blurred, forKey: kCIInputImageKey)
                mix.setValue(result, forKey: kCIInputBackgroundImageKey)
                mix.setValue(mixWeight, forKey: kCIInputAmountKey)
                if let mixed = mix.outputImage {
                    result = mixed
                }
            } else if let dissolve = CIFilter(name: "CIDissolveTransition") {
                dissolve.setValue(result, forKey: kCIInputImageKey)
                dissolve.setValue(blurred, forKey: kCIInputTargetImageKey)
                dissolve.setValue(mixWeight, forKey: kCIInputTimeKey)
                if let mixed = dissolve.outputImage {
                    result = mixed
                }
            }
        }

        // 2) 美白/提亮：提曝光 + 微调亮度/饱和度
        let brightAmount = settings.brightening * intensity
        if brightAmount > 0.001 {
            if let exposure = CIFilter(name: "CIExposureAdjust") {
                exposure.setValue(result, forKey: kCIInputImageKey)
                exposure.setValue(Double(0.28 * brightAmount), forKey: kCIInputEVKey)
                if let exposed = exposure.outputImage { result = exposed }
            }
            if let controls = CIFilter(name: "CIColorControls") {
                controls.setValue(result, forKey: kCIInputImageKey)
                controls.setValue(Double(0.07 * brightAmount), forKey: kCIInputBrightnessKey)
                controls.setValue(Double(1.0 + 0.06 * brightAmount), forKey: kCIInputSaturationKey)
                controls.setValue(1.0, forKey: kCIInputContrastKey)
                if let adjusted = controls.outputImage { result = adjusted }
            }
        }

        return result
    }
}
