import CoreImage
import Foundation

// MARK: - 美颜设置（全部免费，只用 iOS 自带 CoreImage，不用任何第三方 SDK）
//
// 诚实说明：CoreImage 没有“一键美颜”这种现成滤镜，也做不到收费 SDK
// 那种基于人脸分割、只磨皮不磨眼睛/嘴唇的精细效果。
// 这里用的是免费可行的近似做法，效果是“磨皮 + 美白/提亮”：
//   磨皮：高斯模糊 + 原图按强度混合（CIMix），强度低时只去轻微噪点，
//         保留轮廓；强度高时更光滑。
//   美白/提亮：CIExposureAdjust 提曝光 + CIColorControls 微调亮度/饱和度。
// 优点：实时、免费、不联网、不上传人脸；缺点：磨皮会轻微影响画面细节，
//       不能像收费 SDK 那样只对皮肤区域生效。这是免费方案的固有限制。

struct BeautySettings: Equatable {
    /// 总开关，一键关就是 enabled = false
    var enabled: Bool = true
    /// 总强度 0...1，对应界面上的 0-100% 滑块，默认 0.5（中等）
    var intensity: Float = 0.5
    /// 磨皮分量 0...1，默认 0.6
    var smoothing: Float = 0.6
    /// 美白/提亮分量 0...1，默认 0.5
    var brightening: Float = 0.5

    static let off = BeautySettings(enabled: false, intensity: 0, smoothing: 0, brightening: 0)
    static let `default` = BeautySettings(enabled: true, intensity: 0.5, smoothing: 0.6, brightening: 0.5)
}

// MARK: - 背景虚化设置（免费方案：iOS Vision 人像分割）
//
// 诚实说明：这不是真单反光学虚化。做法是 Vision 把人抠出来（mask），
// 只把背景高斯模糊，人保持清晰。免费、系统自带、不联网。
// 限制：边缘可能有点毛边；分割每帧做很耗 CPU，所以只隔帧更新 mask，
// 还是觉得卡就关掉开关，关掉就是原画，一点不受影响。
struct BackgroundBlurSettings: Equatable {
    /// 总开关，默认关
    var enabled: Bool = false
    /// 虚化强度 0...1，默认 0.5
    var intensity: Float = 0.5

    static let off = BackgroundBlurSettings(enabled: false, intensity: 0)
    static let `default` = BackgroundBlurSettings(enabled: false, intensity: 0.5)
}

enum BeautyFilter {
    /// 背景虚化：mask 里白色是人、黑色是背景。CIBlendWithMask 让
    /// 白色区域显示清晰原图、黑色区域显示模糊图，人清晰、背景虚化。
    static func applyBackgroundBlur(to image: CIImage, mask: CIImage?, intensity: Float) -> CIImage {
        guard intensity > 0.001, let mask else { return image }
        let blurred = image
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(6.0 + 14.0 * intensity))
            .cropped(to: image.extent)
        guard let blend = CIFilter(name: "CIBlendWithMask") else { return image }
        blend.setValue(image, forKey: kCIInputImageKey)
        blend.setValue(blurred, forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        return blend.outputImage ?? image
    }

    /// 对一帧 CIImage 应用美颜。enabled 为 false 或 intensity 为 0 时原样返回，
    /// 不做任何拷贝，录像和预览都不受影响。
    static func apply(to image: CIImage, settings: BeautySettings) -> CIImage {
        guard settings.enabled, settings.intensity > 0.001 else { return image }

        var result = image
        let intensity = settings.intensity

        // 1) 磨皮：模糊图与原图按强度混合
        let smoothAmount = settings.smoothing * intensity
        if smoothAmount > 0.001 {
            // sigma 2~8：强度越大越光滑；clampedToExtent 避免边缘黑边
            let blurred = image
                .clampedToExtent()
                .applyingGaussianBlur(sigma: Double(2.0 + 6.0 * smoothAmount))
                .cropped(to: image.extent)
            if let mix = CIFilter(name: "CIMix") {
                mix.setValue(blurred, forKey: kCIInputImageKey)
                mix.setValue(result, forKey: kCIInputBackgroundImageKey)
                // 混合比例上限 0.55：再高眼睛、头发都会糊，只磨皮不磨五官做不到，
                // 但把上限压住可以保住大部分细节。
                mix.setValue(Double(smoothAmount * 0.55), forKey: kCIInputAmountKey)
                if let mixed = mix.outputImage {
                    result = mixed
                }
            } else {
                result = blurred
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
