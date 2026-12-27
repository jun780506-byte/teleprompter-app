import CoreImage
import Vision
import UIKit

/// 美颜处理管线：磨皮 → 祛痘祛斑（肤色/泛红遮罩内强力平滑+去红提亮，限脸部椭圆内）→ 美白/调色/滤镜 → 瘦脸/大眼/发际线/牙齿美白（内唇关键点）/亮眼（双眼关键点）
/// → 背景虚化（Vision 人像分割遮罩，人物清晰、背景高斯虚化仿单反）
final class BeautyEngine {
    private let ctx = CIContext(options: [.useSoftwareRenderer: false])
    private var lastLandmarks: [VNFaceObservation] = []
    private var personMask: CIImage?   // 最近一次人像分割遮罩（已对齐到帧 extent 的归一化坐标系，见 segmentPerson）
    private var frameCount = 0

    func process(_ input: CIImage, params: BeautyParams) -> CIImage {
        var img = input
        let extent = img.extent

        // 人脸检测隔帧跑，降低发热
        frameCount += 1
        if frameCount % 3 == 0, params.slimFace > 0.01 || params.bigEyes > 0.01 || params.hairline > 0.01 || params.blemish > 0.01 || params.teethWhiten > 0.01 || params.brightEyes > 0.01 {
            detectFaces(in: img)
        }
        // 人像分割隔帧跑（accurate 档保头发丝 + 半分辨率输入），遮罩帧间复用
        if params.bgBlur > 0.01 {
            if frameCount % 3 == 0 { segmentPerson(in: img) }
        } else {
            personMask = nil
        }

        // 1. 磨皮：模糊层与原图按强度混合，再叠一层锐化保细节
        if params.smooth > 0.01 {
            let radius = 2.0 + params.smooth * 10.0
            let blurred = img.clampedToExtent()
                .applyingGaussianBlur(sigma: radius)
                .cropped(to: extent)
            // 皮肤近似遮罩：用亮度+色度粗筛，避免背景一起糊
            if let mask = skinMask(img) {
                let blend = CIFilter(name: "CIBlendWithMask", parameters: [
                    kCIInputImageKey: blurred,
                    kCIInputBackgroundImageKey: img,
                    kCIInputMaskImageKey: mask
                ])?.outputImage?.cropped(to: extent)
                if let blend { img = blend }
            } else {
                img = blurred.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: img,
                    kCIInputTimeKey: 1.0 - params.smooth * 0.75
                ]).cropped(to: extent)
            }
            img = img.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 2.5,
                kCIInputIntensityKey: 0.35 + params.smooth * 0.3
            ]).cropped(to: extent)
        }

        // 1.5 祛痘祛斑：在脸部肤色区内叠加强平滑+去红层，痘印/斑点被周围肤色盖住
        if params.blemish > 0.01, !lastLandmarks.isEmpty {
            for face in lastLandmarks {
                img = removeBlemishes(img, face: face, strength: params.blemish, extent: extent)
            }
            img = img.cropped(to: extent)
        }

        // 2. 美白 + 滤镜 + 手动调色
        let f = params.filter.values
        let exposure = f.0 + params.whiten * 0.35 + params.brightness
        img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: f.1 * params.saturation,
            kCIInputContrastKey: f.2 * params.contrast,
            kCIInputBrightnessKey: params.whiten * 0.04
        ])
        let temp = 6500 + f.3 + params.warmth * 1200
        img = img.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500, y: 0),
            "inputTargetNeutral": CIVector(x: temp, y: 0)
        ])
        if params.whiten > 0.01 {
            // 高光提亮，皮肤更透
            img = img.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1.0,
                "inputShadowAmount": params.whiten * 0.45
            ])
        }
        img = img.cropped(to: extent)

        // 3. 瘦脸 / 大眼 / 发际线
        if !lastLandmarks.isEmpty {
            for face in lastLandmarks {
                img = reshape(img, face: face, params: params, extent: extent)
                if params.hairline > 0.01 {
                    img = lowerHairline(img, face: face, strength: params.hairline, extent: extent)
                }
                if params.teethWhiten > 0.01 {
                    img = whitenTeeth(img, face: face, strength: params.teethWhiten, extent: extent)
                }
                if params.brightEyes > 0.01 {
                    img = brightenEyes(img, face: face, strength: params.brightEyes, extent: extent)
                }
            }
            img = img.cropped(to: extent)
        }

        // 4. 背景虚化：人物（遮罩白区）保持清晰，背景高斯虚化，强度滑杆控制半径
        if params.bgBlur > 0.01, let mask = personMask {
            img = blurBackground(img, mask: mask, strength: params.bgBlur, extent: extent)
        }
        return img
    }


    // MARK: 祛痘祛斑 / 牙齿美白 / 亮眼

    private func blendMask(_ fg: CIImage, over bg: CIImage, mask: CIImage, extent: CGRect) -> CIImage {
        CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: fg,
            kCIInputBackgroundImageKey: bg,
            kCIInputMaskImageKey: mask
        ])?.outputImage?.cropped(to: extent) ?? bg
    }

    /// 关键点（人脸框内归一化）→ CIImage 像素矩形
    private func landmarkRect(_ points: [CGPoint], face: VNFaceObservation, extent: CGRect) -> CGRect? {
        guard !points.isEmpty else { return nil }
        let box = face.boundingBox
        let xs = points.map { (box.origin.x + $0.x * box.width) * extent.width + extent.origin.x }
        let ys = points.map { (box.origin.y + $0.y * box.height) * extent.height + extent.origin.y }
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
    }

    /// 祛痘祛斑：修正层 = 大半径模糊（抹平痘/斑的色块）+ 降饱和去红 + 阴影提亮（淡化深色斑），
    /// 只通过「肤色遮罩 × 脸部椭圆」合成，五官和背景不动；与原图再按比例溶解保留皮肤纹理，不假面。
    private func removeBlemishes(_ img: CIImage, face: VNFaceObservation,
                                 strength: Double, extent: CGRect) -> CIImage {
        let box = face.boundingBox
        let faceW = box.width * extent.width
        let faceH = box.height * extent.height
        let center = CGPoint(x: (box.origin.x + box.width / 2) * extent.width + extent.origin.x,
                             y: (box.origin.y + box.height / 2) * extent.height + extent.origin.y)

        var corrected = img.clampedToExtent()
            .applyingGaussianBlur(sigma: 3.0 + strength * faceW * 0.045)
            .cropped(to: extent)
        corrected = corrected.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.0 - strength * 0.38,   // 去红：痘的红、斑的褐都压下去
            kCIInputBrightnessKey: strength * 0.025,
            kCIInputContrastKey: 1.0 - strength * 0.06
        ])
        corrected = corrected.applyingFilter("CIHighlightShadowAdjust", parameters: [
            "inputHighlightAmount": 1.0,
            "inputShadowAmount": strength * 0.35            // 深色斑点提亮
        ]).cropped(to: extent)
        // 保留一点原图纹理
        corrected = corrected.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: img,
            kCIInputTimeKey: 0.45 - strength * 0.25
        ]).cropped(to: extent)

        // 肤色遮罩：alpha 通道承载遮罩值（CIBlendWithMask 看 alpha），泛红皮肤也纳入
        var skin = img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1.3, y: -0.45, z: -0.35, w: 0),
            "inputGVector": CIVector(x: 1.3, y: -0.45, z: -0.35, w: 0),
            "inputBVector": CIVector(x: 1.3, y: -0.45, z: -0.35, w: 0),
            "inputAVector": CIVector(x: 1.3, y: -0.45, z: -0.35, w: 0),
            "inputBiasVector": CIVector(x: -0.18, y: -0.18, z: -0.18, w: -0.18)
        ])
        skin = skin.clampedToExtent().applyingGaussianBlur(sigma: 5).cropped(to: extent)

        guard let faceMask = ellipseMask(extent: extent, center: center,
                                         size: CGSize(width: faceW * 0.92, height: faceH * 0.96),
                                         alpha: 0.35 + strength * 0.65) else { return img }
        // 遮罩相乘：只在脸内且是肤色处生效
        let mask = skin.applyingFilter("CIMultiplyCompositing", parameters: [
            kCIInputBackgroundImageKey: faceMask
        ]).cropped(to: extent)
        return blendMask(corrected, over: img, mask: mask, extent: extent)
    }

    /// 牙齿美白：内唇关键点围出牙齿区，椭圆羽化遮罩内降饱和（去黄）+提亮。
    /// 嘴没张开（内唇高度太小）时直接跳过，不会把嘴唇漂白。
    private func whitenTeeth(_ img: CIImage, face: VNFaceObservation,
                             strength: Double, extent: CGRect) -> CIImage {
        guard let pts = face.landmarks?.innerLips?.normalizedPoints,
              let rect = landmarkRect(pts, face: face, extent: extent) else { return img }
        let faceH = face.boundingBox.height * extent.height
        guard rect.height > faceH * 0.035, rect.width > faceH * 0.08 else { return img }

        var white = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.0 - strength * 0.60,   // 去黄
            kCIInputBrightnessKey: strength * 0.07,
            kCIInputContrastKey: 1.0 + strength * 0.05
        ])
        white = white.applyingFilter("CIExposureAdjust", parameters: [
            kCIInputEVKey: strength * 0.28
        ]).cropped(to: extent)

        // 遮罩比内唇略收，避免边缘溢到嘴唇
        guard let mask = ellipseMask(extent: extent,
                                     center: CGPoint(x: rect.midX, y: rect.midY),
                                     size: CGSize(width: rect.width * 0.92, height: rect.height * 0.88),
                                     alpha: 0.30 + strength * 0.70) else { return img }
        return blendMask(white, over: img, mask: mask, extent: extent)
    }

    /// 亮眼：双眼关键点椭圆内提亮+增饱和+锐化，眼神更透；遮罩收紧不溢到眼周皮肤。
    private func brightenEyes(_ img: CIImage, face: VNFaceObservation,
                              strength: Double, extent: CGRect) -> CIImage {
        guard let lm = face.landmarks else { return img }
        let faceW = face.boundingBox.width * extent.width
        var bright = img.applyingFilter("CIExposureAdjust", parameters: [
            kCIInputEVKey: strength * 0.32
        ])
        bright = bright.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.0 + strength * 0.35,   // 虹膜颜色更鲜明
            kCIInputBrightnessKey: strength * 0.02,
            kCIInputContrastKey: 1.0 + strength * 0.12      // 眼白/瞳孔对比拉开
        ])
        bright = bright.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 1.8,
            kCIInputIntensityKey: strength * 0.55
        ]).cropped(to: extent)

        var out = img
        for eye in [lm.leftEye, lm.rightEye] {
            guard let pts = eye?.normalizedPoints,
                  let rect = landmarkRect(pts, face: face, extent: extent) else { continue }
            let h = max(rect.height * 1.9, faceW * 0.055)
            guard let mask = ellipseMask(extent: extent,
                                         center: CGPoint(x: rect.midX, y: rect.midY),
                                         size: CGSize(width: rect.width * 1.08, height: h),
                                         alpha: 0.30 + strength * 0.65) else { continue }
            out = blendMask(bright, over: out, mask: mask, extent: extent)
        }
        return out
    }

    /// Vision 人像分割：半分辨率输入省算力，输出遮罩缩放回帧尺寸并羽化边缘。
    /// 画面里没人时遮罩近乎全黑，此时清掉缓存遮罩，避免整幅画面被虚化。
    private func segmentPerson(in image: CIImage) {
        let extent = image.extent
        let small = image.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .accurate   // 头发丝/肩颈边缘最细，隔帧跑摊薄开销
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(ciImage: small, options: [:])
        guard (try? handler.perform([req])) != nil,
              let buffer = req.results?.first?.pixelBuffer else { return }
        guard personCoverage(buffer) > 0.003 else { personMask = nil; return }

        var mask = CIImage(cvPixelBuffer: buffer)
        let sx = extent.width / max(mask.extent.width, 1)
        let sy = extent.height / max(mask.extent.height, 1)
        mask = mask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
        // 只轻微拉对比：遮罩的半透明灰阶就是头发丝/边缘的真实透明度，压太狠会抠出假硬边
        mask = mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1.15, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1.15, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1.15, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: -0.07, y: -0.07, z: -0.07, w: 0)
        ])
        // 小半径羽化只去锯齿，不糊掉发丝细节
        mask = mask.clampedToExtent()
            .applyingGaussianBlur(sigma: max(extent.width * 0.0018, 1.2))
            .cropped(to: extent)
        personMask = mask
    }

    /// 抽样统计遮罩里人物像素占比（每 16 像素取一），判断画面里有没有人
    private func personCoverage(_ buffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var hit = 0, total = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                if ptr[y * stride + x] > 127 { hit += 1 }
                total += 1
                x += 16
            }
            y += 16
        }
        return total > 0 ? Double(hit) / Double(total) : 0
    }

    /// 背景虚化仿单反，抠边自然三件套：
    /// 1) 背景底板先把人物区用重模糊色填掉再虚化，人物颜色不往外渗、边缘无光晕；
    /// 2) 渐进虚化：紧贴人物的一圈只轻虚、远处重虚，模拟景深过渡而不是一刀切；
    /// 3) 人物层用带半透明灰阶的原遮罩合成，头发丝的半透边缘保留。
    /// 半径随强度滑杆走（拉满约画面宽 3.5%），背景略提亮+降饱和更像焦外。
    private func blurBackground(_ img: CIImage, mask: CIImage,
                                strength: Double, extent: CGRect) -> CIImage {
        let sigma = 2.0 + strength * extent.width * 0.035
        func blurred(_ src: CIImage, _ s: Double) -> CIImage {
            src.clampedToExtent().applyingGaussianBlur(sigma: s).cropped(to: extent)
        }
        func blend(_ fg: CIImage, over bg: CIImage, mask m: CIImage) -> CIImage {
            CIFilter(name: "CIBlendWithMask", parameters: [
                kCIInputImageKey: fg,
                kCIInputBackgroundImageKey: bg,
                kCIInputMaskImageKey: m
            ])?.outputImage?.cropped(to: extent) ?? bg
        }
        // 膨胀遮罩：原遮罩大半径模糊，盖住人物及紧贴的一圈
        let dilated = blurred(mask, max(extent.width * 0.012, 6))
        // 背景底板：人物区换成重模糊色，之后再虚化就不会带出人物轮廓光晕
        let plate = blend(blurred(img, sigma * 1.6), over: img, mask: dilated)
        // 远背景重虚 + 近人物圈轻虚，中间靠膨胀遮罩的羽化渐变衔接
        var far = blurred(plate, sigma)
        far = far.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.0 - strength * 0.12,
            kCIInputBrightnessKey: strength * 0.015,
            kCIInputContrastKey: 1.0
        ]).cropped(to: extent)
        let near = blurred(plate, sigma * 0.35)
        let bg = blend(near, over: far, mask: dilated)
        // 人物清晰层盖回去，半透明发丝边缘与虚化背景自然交融
        return blend(img, over: bg, mask: mask)
    }

    private func detectFaces(in image: CIImage) {
        let req = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try? handler.perform([req])
        if let results = req.results, !results.isEmpty { lastLandmarks = results }
    }

    private func reshape(_ img: CIImage, face: VNFaceObservation, params: BeautyParams, extent: CGRect) -> CIImage {
        var out = img
        let box = face.boundingBox
        func pt(_ p: CGPoint) -> CIVector {
            // Vision 归一化坐标（左下原点）→ CIImage 像素坐标
            CIVector(x: (box.origin.x + p.x * box.width) * extent.width + extent.origin.x,
                     y: (box.origin.y + p.y * box.height) * extent.height + extent.origin.y)
        }
        let faceW = box.width * extent.width

        // 大眼：以双眼中心做凸起放大
        if params.bigEyes > 0.01, let lm = face.landmarks {
            for eye in [lm.leftEye, lm.rightEye] {
                guard let pts = eye?.normalizedPoints, !pts.isEmpty else { continue }
                let c = pts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
                let center = CGPoint(x: c.x / CGFloat(pts.count), y: c.y / CGFloat(pts.count))
                out = out.applyingFilter("CIBumpDistortion", parameters: [
                    kCIInputCenterKey: pt(center),
                    kCIInputRadiusKey: faceW * 0.16,
                    kCIInputScaleKey: params.bigEyes * 0.55
                ]).cropped(to: extent)
            }
        }
        // 瘦脸：沿下颌两侧向内收（pinch 负向收紧）
        if params.slimFace > 0.01, let contour = face.landmarks?.faceContour?.normalizedPoints, contour.count > 8 {
            let left = contour[2]
            let right = contour[contour.count - 3]
            for p in [left, right] {
                out = out.applyingFilter("CIPinchDistortion", parameters: [
                    kCIInputCenterKey: pt(p),
                    kCIInputRadiusKey: faceW * 0.42,
                    kCIInputScaleKey: -params.slimFace * 0.28
                ]).cropped(to: extent)
            }
        }
        return out
    }

    /// 发际线降低/填补：把发际线以上的头发纹理整体下移，覆盖上额头。
    /// 几何：人脸框顶 ≈ 原发际线，眉毛关键点定额头下界；下移量 = 强度 × 额高 × 0.55（上限不压眉）。
    /// 椭圆羽化遮罩只作用于额头上部带状区，头发颜色/纹理来自本人头发，不涂假色块。
    private func lowerHairline(_ img: CIImage, face: VNFaceObservation,
                               strength: Double, extent: CGRect) -> CIImage {
        let box = face.boundingBox
        let faceW = box.width * extent.width
        let centerX = (box.origin.x + box.width / 2) * extent.width + extent.origin.x
        let boxTopY = (box.origin.y + box.height) * extent.height + extent.origin.y

        // 眉毛 Y（Vision 归一化、左下原点）；取不到时用脸框高 22% 估额高
        var browY: CGFloat?
        if let lm = face.landmarks {
            let pts = [lm.leftEyebrow, lm.rightEyebrow]
                .compactMap { $0?.normalizedPoints }.flatMap { $0 }
            if !pts.isEmpty {
                let avg = pts.reduce(0) { $0 + $1.y } / CGFloat(pts.count)
                browY = (box.origin.y + avg * box.height) * extent.height + extent.origin.y
            }
        }
        let foreheadH = max(boxTopY - (browY ?? (boxTopY - box.height * extent.height * 0.22)), 10)
        let lower = foreheadH * 0.55 * CGFloat(strength)
        guard lower > 1 else { return img }

        // 头发层：原图下移 lower，并略压暗增加发量感
        var hair = img.transformed(by: CGAffineTransform(translationX: 0, y: -lower))
        hair = hair.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: -0.03 * strength,
            kCIInputSaturationKey: 1.0,
            kCIInputContrastKey: 1.0 + 0.04 * strength
        ])

        // 遮罩带：中心在新旧发际线之间，宽≈脸宽（盖住两侧鬓角），高=下移量+半个额高
        let bandCenterY = boxTopY - lower / 2
        let bandH = lower + foreheadH * 0.5
        guard let mask = ellipseMask(extent: extent,
                                     center: CGPoint(x: centerX, y: bandCenterY),
                                     size: CGSize(width: faceW * 0.94, height: bandH),
                                     alpha: 0.55 + 0.45 * strength) else { return img }
        let blended = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: hair,
            kCIInputBackgroundImageKey: img,
            kCIInputMaskImageKey: mask
        ])?.outputImage?.cropped(to: extent)
        return blended ?? img
    }

    /// 羽化椭圆遮罩：低分辨率绘制后放大+高斯模糊，逐帧开销小。center/size 为 CIImage 像素坐标（左下原点）。
    private func ellipseMask(extent: CGRect, center: CGPoint, size: CGSize, alpha: Double) -> CIImage? {
        let mw: CGFloat = 192
        let mh = max(mw * extent.height / max(extent.width, 1), 1)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: mw, height: mh))
        let ui = renderer.image { _ in
            UIColor.white.setFill()
            // CI 坐标（左下原点）→ UIKit 坐标（左上原点）
            let cx = (center.x - extent.origin.x) / extent.width * mw
            let cy = (1 - (center.y - extent.origin.y) / extent.height) * mh
            let w = size.width / extent.width * mw
            let h = size.height / extent.height * mh
            UIBezierPath(ovalIn: CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)).fill()
        }
        guard let cg = ui.cgImage else { return nil }
        var mask = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: extent.width / mw, y: extent.height / mh))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
        mask = mask.clampedToExtent()
            .applyingGaussianBlur(sigma: max(extent.width * 0.012, 4))
            .cropped(to: extent)
        if alpha < 0.999 {
            mask = mask.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)
            ]).cropped(to: extent)
        }
        return mask
    }

    /// 粗略肤色遮罩：色度范围筛选 + 羽化
    private func skinMask(_ img: CIImage) -> CIImage? {
        // 用颜色矩阵把肤色区域提亮成遮罩（近似，够用且快）
        let matrix: [CGFloat] = [
            1.4, -0.6, -0.4, 0,
            1.4, -0.6, -0.4, 0,
            1.4, -0.6, -0.4, 0,
            0, 0, 0, 1
        ]
        var m = img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: matrix[0], y: matrix[1], z: matrix[2], w: matrix[3]),
            "inputGVector": CIVector(x: matrix[4], y: matrix[5], z: matrix[6], w: matrix[7]),
            "inputBVector": CIVector(x: matrix[8], y: matrix[9], z: matrix[10], w: matrix[11]),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: -0.25, y: -0.25, z: -0.25, w: 0)
        ])
        m = m.clampedToExtent().applyingGaussianBlur(sigma: 6).cropped(to: img.extent)
        return m
    }

    func render(_ image: CIImage) -> UIImage? {
        guard let cg = ctx.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
