import CoreText
import Foundation
import UIKit

// MARK: - 画中画悬浮窗：文本渲染器（CoreText → BGRA CVPixelBuffer）
//
// 每帧把“上一句 / 当前句 / 下一句”画进 1280x720 的 BGRA 像素缓冲，供 AVSampleBufferDisplayLayer 显示。
// 风格与 App 内一致：文字纯白、当前字有珊瑚色高亮底块（不用黄色）、已读字变暗、深色半透明背景（尽力而为）。
// 只用 CoreGraphics / CoreText，不依赖 UIKit 的视图层级，因此 App 退到后台也能照常渲染。

struct PiPDisplayConfig: Equatable {
    /// 字号（720p 像素），72 ~ 168
    var fontSize: Double = 104
    /// 行距（倍数字号），0 ~ 1.2
    var lineSpacing: Double = 0.4
    /// 边距，0 ~ 1（映射到 24 ~ 160 像素）
    var margin: Double = 0.3
    /// 背景不透明度 0 ~ 1
    var backgroundOpacity: Double = 0.72
    /// 文字水平镜像（配合物理提词器使用）
    var mirror: Bool = false
    /// 已读字变暗
    var dimRead: Bool = true
}

struct PiPTextState: Equatable {
    var sentences: [String] = []
    var currentSentence: Int = 0
    /// 当前句已读的原始字符数（与 SpeechFollowManager.currentCharIndex 同义）
    var readCharCount: Int = 0
    /// 左上角状态小字，例如“跟读中”“匀速 180 字/分”
    var badge: String = ""
    var isPaused: Bool = false
    var config: PiPDisplayConfig = PiPDisplayConfig()
}

enum PiPTextViewRenderer {
    static let width = 1280
    static let height = 720
    static let highlightColor = UIColor(red: 0.96, green: 0.35, blue: 0.25, alpha: 1)

    /// 把一帧状态画进像素缓冲（内部负责加锁 / 解锁）。固定 16:9，系统按悬浮窗大小自动缩放。
    static func render(_ state: PiPTextState, into pixelBuffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }

        let config = state.config
        let w = CGFloat(width)
        let h = CGFloat(height)

        // 背景：深色半透明（尽力而为：系统画中画是否尊重 alpha 由系统决定，不保证透明）
        let opacity = CGFloat(min(1, max(0.05, config.backgroundOpacity)))
        context.setFillColor(UIColor.black.withAlphaComponent(opacity).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.interpolationQuality = .high
        context.textMatrix = .identity

        let margin = 24 + 136 * CGFloat(min(1, max(0, config.margin)))
        let fontSize = CGFloat(min(168, max(56, config.fontSize)))

        // 顶部状态小字：在镜像变换之前画，保证永远正向可读
        if !state.badge.isEmpty {
            let badgeFont = CTFontCreateWithName("PingFangSC-Regular" as CFString, 26, nil)
            let badgeLine = CTLineCreateWithAttributedString(
                NSAttributedString(string: state.badge, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): badgeFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): UIColor.white.withAlphaComponent(0.8).cgColor,
                ])
            )
            context.textPosition = CGPoint(x: margin, y: h - 46)
            CTLineDraw(badgeLine, context)
        }

        context.saveGState()
        if config.mirror {
            context.translateBy(x: w, y: 0)
            context.scaleBy(x: -1, y: 1)
        }
        drawSentences(context, state: state, margin: margin, fontSize: fontSize)
        context.restoreGState()
    }

    // MARK: - 句子窗口

    private static func drawSentences(_ context: CGContext, state: PiPTextState, margin: CGFloat, fontSize: CGFloat) {
        let sentences = state.sentences
        guard !sentences.isEmpty else { return }
        let current = min(max(0, state.currentSentence), sentences.count - 1)
        let currentText = sentences[current]
        let previousText = current > 0 ? sentences[current - 1] : ""
        let nextText = current + 1 < sentences.count ? sentences[current + 1] : ""

        // 当前句拆成：已读 / 正在读的字（连同其前面的标点）/ 未读
        let currentChars = Array(currentText)
        let readCount = min(max(0, state.readCharCount), currentChars.count)
        let readPart = readCount > 0 ? String(currentChars[0..<readCount]) : ""
        var currentIndex = readCount
        while currentIndex < currentChars.count, TextNormalizer.isIgnored(currentChars[currentIndex]) {
            currentIndex += 1
        }
        let currentPart: String
        let unreadPart: String
        if currentIndex < currentChars.count {
            currentPart = String(currentChars[readCount...currentIndex])
            unreadPart = currentIndex + 1 < currentChars.count ? String(currentChars[(currentIndex + 1)...]) : ""
        } else {
            currentPart = readCount < currentChars.count ? String(currentChars[readCount...]) : ""
            unreadPart = ""
        }
        let hasCurrentChar = currentIndex < currentChars.count

        let readAlpha: CGFloat = state.config.dimRead ? 0.42 : 0.9
        let window = NSMutableAttributedString()
        if !previousText.isEmpty {
            window.append(attributed(previousText, fontSize: fontSize, alpha: 0.45, config: state.config))
            window.append(attributed("\n", fontSize: fontSize, alpha: 1, config: state.config))
        }
        if !readPart.isEmpty {
            window.append(attributed(readPart, fontSize: fontSize, alpha: readAlpha, config: state.config))
        }
        let currentCharLocation = window.length
        if !currentPart.isEmpty {
            window.append(attributed(currentPart, fontSize: fontSize, alpha: 1, config: state.config))
        }
        if !unreadPart.isEmpty {
            window.append(attributed(unreadPart, fontSize: fontSize, alpha: 1, config: state.config))
        }
        window.append(attributed("\n", fontSize: fontSize, alpha: 1, config: state.config))
        if !nextText.isEmpty {
            window.append(attributed(nextText, fontSize: fontSize, alpha: 0.78, config: state.config))
        }
        guard window.length > 0 else { return }

        let index = min(currentCharLocation, window.length - 1)
        let framesetter = CTFramesetterCreateWithAttributedString(window)
        let textWidth = CGFloat(width) - margin * 2
        let framePath = CGPath(rect: CGRect(x: margin, y: 0, width: textWidth, height: 4000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: window.length), framePath, nil)

        let lineCount = CTFrameGetLines(frame, nil)
        guard lineCount > 0 else { return }
        var lineRefs = [Unmanaged<CTLine>?](repeating: nil, count: lineCount)
        CTFrameGetLines(frame, &lineRefs)
        var origins = [CGPoint](repeating: .zero, count: lineCount)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: lineCount), &origins)
        let lines = lineRefs.compactMap { $0?.takeUnretainedValue() }
        guard lines.count == lineCount else { return }

        // 找到“正在读的字”所在的那一行
        var currentLineIndex = lines.count - 1
        for (i, line) in lines.enumerated() {
            let range = CTLineGetStringRange(line)
            if index >= range.location && index < range.location + range.length {
                currentLineIndex = i
                break
            }
            if range.location > index {
                currentLineIndex = max(0, i - 1)
                break
            }
        }

        let line = lines[currentLineIndex]
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let origin = origins[currentLineIndex]
        // 让当前行始终停在画面垂直居中：上一句在上方淡出，下一句在下方等待
        let lineCenter = origin.y + (ascent - descent) / 2
        let shift = CGFloat(height) / 2 - lineCenter

        context.saveGState()
        context.translateBy(x: 0, y: shift)

        if hasCurrentChar {
            let lineRange = CTLineGetStringRange(line)
            let x0 = origin.x + CGFloat(CTLineGetOffsetForStringIndex(line, index, nil))
            let nextIndex = index + 1
            let x1: CGFloat
            if nextIndex < lineRange.location + lineRange.length {
                x1 = origin.x + CGFloat(CTLineGetOffsetForStringIndex(line, nextIndex, nil))
            } else {
                x1 = origin.x + lineWidth
            }
            let rect = CGRect(
                x: x0 - 3,
                y: origin.y - descent - 3,
                width: max(x1 - x0, fontSize * 0.55) + 6,
                height: ascent + descent + 6
            )
            context.setFillColor(highlightColor.cgColor)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil))
            context.fillPath()
        }

        for (i, lineToDraw) in lines.enumerated() {
            context.textPosition = origins[i]
            CTLineDraw(lineToDraw, context)
        }
        context.restoreGState()
    }

    private static func attributed(_ text: String, fontSize: CGFloat, alpha: CGFloat, config: PiPDisplayConfig) -> NSAttributedString {
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, fontSize, nil)
        let color = UIColor.white.withAlphaComponent(alpha)
        var alignment = CTTextAlignment.left
        var lineSpacing = fontSize * CGFloat(min(1.2, max(0, config.lineSpacing)))
        var paragraphSpacing = fontSize * 0.55
        var lineBreak = CTLineBreakMode.byWordWrapping
        let settings = [
            CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: &alignment),
            CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: &lineSpacing),
            CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: &paragraphSpacing),
            CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: &lineBreak),
        ]
        let style = CTParagraphStyleCreate(settings, settings.count)
        return NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
        ])
    }
}
