import SwiftUI
import UIKit

// MARK: - 提词文本视图配置

struct PrompterTextConfig: Equatable {
    var fontSize: CGFloat = 40
    /// 行距（倍数字号）
    var lineSpacing: CGFloat = 0.4
    /// 字距（pt）
    var letterSpacing: CGFloat = 0
    var textColor: UIColor = .white
    var highlightColor: UIColor = UIColor(red: 0.96, green: 0.35, blue: 0.25, alpha: 1)
    var dimRead: Bool = true
    /// 文字水平镜像（配合物理提词器）
    var mirror: Bool = false
    /// 当前行停靠的屏幕高度比例
    var focalRatio: CGFloat = 0.42
}

// MARK: - 提词文本视图（UITextView + TextKit 1）
//
// 为什么用 UITextView 而不是 SwiftUI ScrollView：
// - 长稿布局惰性、性能稳定；拖动滚动 + 惯性系统自带；
// - 用 NSTextStorage 属性做逐字底块高亮与已读变暗（iOS 的 NSLayoutManager 没有 macOS 的临时属性 API）；
// - 可精确取任意字符所在行的矩形 → 当前行始终停在“视线位置”，并用 CADisplayLink 平滑滚动。
// 通过 init(frame:textContainer:) 传入 TextKit 1 的 NSTextStorage / NSLayoutManager / NSTextContainer，
// UITextView 会沿用这套 TextKit 1 栈，layoutManager 可直接查询行矩形。
//
// 高频状态（位置 / 句号 / 字号）由 CADisplayLink 轮询 PrompterEngine 读取，不依赖 SwiftUI 刷新。

final class PrompterTextView: UIView, UITextViewDelegate, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onTap: (() -> Void)?
    var onDoubleTap: (() -> Void)?
    var onPinch: ((CGFloat) -> Void)?
    var onManualScrollBegan: (() -> Void)?
    /// 手动拖动结束后，视线位置对应的（句号, 句内字符下标）
    var onManualScrollEnded: ((Int, Int) -> Void)?
    var doubleTapEnabled = true

    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: CGSize(width: 1000, height: CGFloat.greatestFiniteMagnitude))
    private var textView: UITextView?
    private var displayLink: CADisplayLink?
    private weak var engine: PrompterEngine?
    private var config = PrompterTextConfig()

    private var builtScriptID: UUID?
    private var sentenceRanges: [NSRange] = []
    private var sentenceCharOffsets: [[Int]] = []
    private var sentenceCharacters: [[Character]] = []
    private var lastRenderedSentence = -1
    private var lastRenderedChar = -1
    /// 已变暗的句子数量：[0, lastDimmedSentence) 已读
    private var lastDimmedSentence = -1
    private var targetOffsetY: CGFloat = 0
    private var autoScrollEnabled = true
    private var isFollowingFinger = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func setup() {
        backgroundColor = .clear
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let tv = UITextView(frame: .zero, textContainer: textContainer)
        tv.backgroundColor = .clear
        tv.isEditable = false
        tv.isSelectable = false
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.showsVerticalScrollIndicator = false
        tv.indicatorStyle = .white
        tv.delegate = self
        tv.textContainerInset = .zero
        tv.contentInsetAdjustmentBehavior = .never
        tv.scrollsToTop = false
        tv.delaysContentTouches = false
        tv.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tv)
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: topAnchor),
            tv.bottomAnchor.constraint(equalTo: bottomAnchor),
            tv.leadingAnchor.constraint(equalTo: leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        textView = tv

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        doubleTap.cancelsTouchesInView = false
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.delegate = self
        singleTap.cancelsTouchesInView = false
        singleTap.require(toFail: doubleTap)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        tv.addGestureRecognizer(doubleTap)
        tv.addGestureRecognizer(singleTap)
        tv.addGestureRecognizer(pinch)
    }

    // MARK: - 配置（SwiftUI updateUIView 调用）

    func configure(engine newEngine: PrompterEngine, config newConfig: PrompterTextConfig) {
        engine = newEngine
        if builtScriptID != newEngine.script?.id || sentenceRanges.count != newEngine.sentences.count {
            rebuild(sentences: newEngine.sentences, flags: newEngine.emphasizedFlags, scriptID: newEngine.script?.id)
        }
        if newConfig != config {
            config = newConfig
            if textStorage.length > 0 { applyAttributes(flags: newEngine.emphasizedFlags) }
            textView?.transform = config.mirror ? CGAffineTransform(scaleX: -1, y: 1) : .identity
            lastRenderedSentence = -1
            lastRenderedChar = -1
            lastDimmedSentence = -1
            updateInsets()
        }
        attachDisplayLinkIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateInsets()
    }

    /// 顶部留出“视线位置”的高度，底部留出剩余高度：第一行和最后一行都能停在视线位置
    private func updateInsets() {
        guard let textView else { return }
        let focal = bounds.height * config.focalRatio
        let bottom = bounds.height - focal
        if abs(textView.contentInset.top - focal) > 0.5 || abs(textView.contentInset.bottom - bottom) > 0.5 {
            textView.contentInset.top = focal
            textView.contentInset.bottom = max(0, bottom)
            recomputeTarget()
        }
    }

    // MARK: - 内容构建

    private func rebuild(sentences: [String], flags: [Bool], scriptID: UUID?) {
        builtScriptID = scriptID
        sentenceRanges.removeAll(keepingCapacity: true)
        sentenceCharOffsets.removeAll(keepingCapacity: true)
        sentenceCharacters.removeAll(keepingCapacity: true)

        let attributed = NSMutableAttributedString()
        let plainStyle = baseAttributes(emphasized: false)
        for (index, sentence) in sentences.enumerated() {
            let characters = Array(sentence)
            var offsets: [Int] = []
            var utf16Index = 0
            for ch in characters {
                offsets.append(utf16Index)
                utf16Index += String(ch).utf16.count
            }
            sentenceCharOffsets.append(offsets)
            sentenceCharacters.append(characters)
            sentenceRanges.append(NSRange(location: attributed.length, length: utf16Index))
            attributed.append(NSAttributedString(string: sentence, attributes: plainStyle))
            attributed.append(NSAttributedString(string: "\n", attributes: plainStyle))
        }
        textStorage.setAttributedString(attributed)

        let boldFont = UIFont.systemFont(ofSize: config.fontSize, weight: .heavy)
        for (index, range) in sentenceRanges.enumerated() where index < flags.count && flags[index] {
            textStorage.addAttribute(.font, value: boldFont, range: range)
        }

        lastRenderedSentence = -1
        lastRenderedChar = -1
        lastDimmedSentence = -1
        updateInsets()
        if let textView {
            textView.setContentOffset(CGPoint(x: 0, y: -textView.contentInset.top), animated: false)
        }
        recomputeTarget()
    }

    private func baseAttributes(emphasized: Bool) -> [NSAttributedString.Key: Any] {
        let weight: UIFont.Weight = emphasized ? .heavy : .semibold
        let style = NSMutableParagraphStyle()
        style.lineSpacing = config.fontSize * config.lineSpacing
        style.paragraphSpacing = config.fontSize * 0.5
        style.lineBreakMode = .byWordWrapping
        style.alignment = .natural
        return [
            .font: UIFont.systemFont(ofSize: config.fontSize, weight: weight),
            .foregroundColor: config.textColor,
            .kern: NSNumber(value: Double(config.letterSpacing)),
            .paragraphStyle: style,
        ]
    }

    private func applyAttributes(flags: [Bool]) {
        let full = NSRange(location: 0, length: textStorage.length)
        guard full.length > 0 else { return }
        textStorage.addAttributes(baseAttributes(emphasized: false), range: full)
        textStorage.removeAttribute(.backgroundColor, range: full)
        let boldFont = UIFont.systemFont(ofSize: config.fontSize, weight: .heavy)
        for (index, range) in sentenceRanges.enumerated() where index < flags.count && flags[index] {
            textStorage.addAttribute(.font, value: boldFont, range: range)
        }
    }

    // MARK: - 高亮

    private func updateHighlight(sentence: Int, char: Int) {
        guard !sentenceRanges.isEmpty else { return }
        let s = min(max(0, sentence), sentenceRanges.count - 1)
        let full = NSRange(location: 0, length: textStorage.length)
        guard full.length > 0 else { return }

        // iOS 无 NSLayoutManager 临时属性，改写 textStorage 本身的属性，批量编辑只通知一次。
        // 注意：清已读变暗不能 removeAttribute(.foregroundColor)（会露出默认黑字），
        // 必须恢复成基础白字色 config.textColor；底块则可直接移除。
        textStorage.beginEditing()
        defer { textStorage.endEditing() }

        // 1) 已读句变暗（增量维护，避免每字全篇重设）
        if config.dimRead {
            if s < lastDimmedSentence || lastDimmedSentence < 0 {
                textStorage.addAttribute(.foregroundColor, value: config.textColor, range: full)
                lastDimmedSentence = 0
            }
            if s > lastDimmedSentence, lastDimmedSentence < sentenceRanges.count {
                let from = sentenceRanges[lastDimmedSentence].location
                let to = sentenceRanges[s].location
                if to > from {
                    textStorage.addAttribute(
                        .foregroundColor,
                        value: config.textColor.withAlphaComponent(0.42),
                        range: NSRange(location: from, length: to - from)
                    )
                }
                lastDimmedSentence = s
            }
        } else if lastDimmedSentence > 0 {
            textStorage.addAttribute(.foregroundColor, value: config.textColor, range: full)
            lastDimmedSentence = 0
        }

        // 2) 清掉上一句的底块，再给当前句上色
        if lastRenderedSentence >= 0, lastRenderedSentence != s, lastRenderedSentence < sentenceRanges.count {
            textStorage.removeAttribute(.backgroundColor, range: sentenceRanges[lastRenderedSentence])
        }
        let range = sentenceRanges[s]
        textStorage.removeAttribute(.backgroundColor, range: range)

        let offsets = sentenceCharOffsets[s]
        let characters = sentenceCharacters[s]
        let readCount = min(max(0, char), offsets.count)
        if readCount > 0 {
            let readLength = readCount < offsets.count ? offsets[readCount] : range.length
            if readLength > 0 {
                textStorage.addAttribute(
                    .backgroundColor,
                    value: config.highlightColor.withAlphaComponent(0.26),
                    range: NSRange(location: range.location, length: readLength)
                )
            }
        }
        // 正在读的字：已读部分之后第一个非标点字符（白字 + 实色底块）
        var currentIndex = readCount
        while currentIndex < characters.count, TextNormalizer.isIgnored(characters[currentIndex]) {
            currentIndex += 1
        }
        if currentIndex < characters.count {
            let start = offsets[currentIndex]
            let end = currentIndex + 1 < offsets.count ? offsets[currentIndex + 1] : range.length
            if end > start {
                textStorage.addAttribute(
                    .backgroundColor,
                    value: config.highlightColor,
                    range: NSRange(location: range.location + start, length: end - start)
                )
            }
        }

        lastRenderedSentence = s
        lastRenderedChar = char
    }

    // MARK: - 滚动

    private func locationOfCurrentCharacter() -> Int {
        guard let engine, sentenceRanges.indices.contains(engine.currentSentenceIndex) else { return -1 }
        let range = sentenceRanges[engine.currentSentenceIndex]
        let offsets = sentenceCharOffsets[engine.currentSentenceIndex]
        let c = min(max(0, engine.currentCharIndex), offsets.count)
        let offset = c < offsets.count ? offsets[c] : range.length
        return range.location + offset
    }

    private func lineRect(forCharacterLocation location: Int) -> CGRect {
        let clamped = min(max(0, location), max(0, textStorage.length - 1))
        let glyph = layoutManager.glyphIndexForCharacter(at: clamped)
        return layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    private func recomputeTarget() {
        guard let engine, let textView, textStorage.length > 0 else { return }
        let location = locationOfCurrentCharacter()
        guard location >= 0 else { return }
        let line0 = lineRect(forCharacterLocation: location)
        var target = line0.midY
        // 匀速模式下按浮点位置在“当前字”和“下一个字”所在行之间插值，滚动连续不断帧
        let pos = engine.position
        let fraction = pos - floor(pos)
        if fraction > 0.01, location + 1 < textStorage.length {
            let line1 = lineRect(forCharacterLocation: location + 1)
            if line1.midY != line0.midY {
                target = line0.midY + (line1.midY - line0.midY) * CGFloat(min(1, fraction))
            }
        }
        targetOffsetY = target + textView.contentInset.top - bounds.height * config.focalRatio
    }

    @objc private func handleDisplayLink() {
        guard let engine, let textView, autoScrollEnabled, !isFollowingFinger else { return }
        if engine.script?.id != builtScriptID || engine.sentences.count != sentenceRanges.count {
            rebuild(sentences: engine.sentences, flags: engine.emphasizedFlags, scriptID: engine.script?.id)
        }
        let sentence = engine.currentSentenceIndex
        let char = engine.currentCharIndex
        if sentence != lastRenderedSentence || char != lastRenderedChar {
            updateHighlight(sentence: sentence, char: char)
            recomputeTarget()
        }
        let current = textView.contentOffset.y
        let diff = targetOffsetY - current
        if abs(diff) > 0.5 {
            let step = abs(diff) < 1.5 ? diff : diff * 0.22
            textView.setContentOffset(CGPoint(x: 0, y: current + step), animated: false)
        }
    }

    private func attachDisplayLinkIfNeeded() {
        guard displayLink == nil, window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink))
        link.preferredFramesPerSecond = 60
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func detachDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            attachDisplayLinkIfNeeded()
        } else {
            detachDisplayLink()
        }
    }

    // MARK: - 手动拖动

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isFollowingFinger = true
        autoScrollEnabled = false
        onManualScrollBegan?()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishManualScroll() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finishManualScroll()
    }

    private func finishManualScroll() {
        isFollowingFinger = false
        autoScrollEnabled = true
        if let (sentence, char) = characterAtFocalLine() {
            lastRenderedSentence = -1
            lastRenderedChar = -1
            onManualScrollEnded?(sentence, char)
        }
    }

    /// 视线位置上正在显示的（句号, 句内字符下标）：按行矩形二分查找，长稿也只查十几次
    private func characterAtFocalLine() -> (sentence: Int, char: Int)? {
        guard let textView, textStorage.length > 0, !sentenceRanges.isEmpty else { return nil }
        let y = textView.contentOffset.y + bounds.height * config.focalRatio - textView.contentInset.top
        var lo = 0
        var hi = textStorage.length - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let rect = lineRect(forCharacterLocation: mid)
            if y < rect.minY {
                hi = mid - 1
            } else if y >= rect.maxY {
                lo = mid + 1
            } else {
                break
            }
        }
        var location = min(max(0, lo), textStorage.length - 1)
        if location < textStorage.length, (textStorage.string as NSString).character(at: location) == 10 {
            location = min(location + 1, textStorage.length - 1)
        }

        var sentenceIndex = sentenceRanges.count - 1
        for (index, range) in sentenceRanges.enumerated() {
            if location < range.location + range.length {
                sentenceIndex = index
                break
            }
        }
        let range = sentenceRanges[sentenceIndex]
        let offsets = sentenceCharOffsets[sentenceIndex]
        let offset = max(0, location - range.location)
        var charIndex = 0
        for (index, value) in offsets.enumerated() {
            if value <= offset {
                charIndex = index
            } else {
                break
            }
        }
        return (sentenceIndex, charIndex)
    }

    // MARK: - 手势

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        onTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        if doubleTapEnabled {
            onDoubleTap?()
        } else {
            onTap?()
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.state == .changed else { return }
        onPinch?(gesture.scale)
        gesture.scale = 1
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

// MARK: - SwiftUI 包装

struct PrompterTextRepresentable: UIViewRepresentable {
    let engine: PrompterEngine
    @ObservedObject var settings: AppSettings
    /// 当前行位置（nil 则用全局设置）
    var focalRatio: Double?
    var onTap: () -> Void
    var onDoubleTap: () -> Void
    var onPinch: ((CGFloat) -> Void)?

    func makeUIView(context: Context) -> PrompterTextView {
        let view = PrompterTextView(frame: .zero)
        wire(view)
        view.configure(engine: engine, config: makeConfig())
        return view
    }

    func updateUIView(_ uiView: PrompterTextView, context: Context) {
        wire(uiView)
        uiView.configure(engine: engine, config: makeConfig())
    }

    private func wire(_ view: PrompterTextView) {
        view.onTap = onTap
        view.onDoubleTap = onDoubleTap
        view.onPinch = onPinch
        view.doubleTapEnabled = settings.doubleTapPause
        let engine = self.engine
        view.onManualScrollBegan = {
            engine.beginManualScroll()
        }
        view.onManualScrollEnded = { sentence, char in
            engine.endManualScroll(sentence: sentence, charIndex: char)
        }
    }

    private func makeConfig() -> PrompterTextConfig {
        var config = PrompterTextConfig()
        config.fontSize = CGFloat(settings.fontSize)
        config.lineSpacing = CGFloat(settings.lineSpacing)
        config.letterSpacing = CGFloat(settings.letterSpacing)
        config.textColor = settings.textColor.uiColor
        config.dimRead = settings.dimRead
        config.mirror = settings.mirrorText
        config.focalRatio = CGFloat(focalRatio ?? settings.focalRatio)
        return config
    }
}
