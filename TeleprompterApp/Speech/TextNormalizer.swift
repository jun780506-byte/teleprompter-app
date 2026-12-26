import Foundation

// MARK: - 文本规范化与同音字（拼音）缓存
//
// 职责：
// 1. 统一稿件与识别文本的标点过滤、全半角转换、数字转中文口语（100% 与逐字高亮共用忽略规则）。
// 2. 使用系统自带 StringTransform(.toLatin / .stripDiacritics) 生成无声调拼音并缓存，
//    不引入任何第三方库，供 ScriptAligner 做同音字容错。

enum TextNormalizer {
    /// 标点与空白符集合：不计入字数，对齐与逐字高亮严格共用同一套规则。
    /// 2026-12-27 新增 * 与 #：正文里的 **加粗** / # 标题标记即使漏进句子也不会被当成要读的字。
    static let ignoredCharacters: Set<Character> = Set(
        "，。！？、；：,.!?;: \n\t\r「」『』（）()《》〈〉\"'“”‘’·…—-–~～【】[]*#"
    )

    private static var pinyinCache: [Character: String] = [:]
    private static let cacheLock = NSLock()

    static func isIgnored(_ ch: Character) -> Bool {
        ignoredCharacters.contains(ch) || ch.isWhitespace || ch.isNewline
    }

    /// 归一化单字（保留 1 对 1 字符映射），用于对标已构建的稿件位置。
    static func normalizeSingleChar(_ ch: Character) -> Character {
        let str = String(ch)
        let half = str.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? str
        let lower = half.lowercased()
        if let first = lower.first {
            if let chineseDigit = singleDigitMap[first] {
                return chineseDigit
            }
            return first
        }
        return ch
    }

    private static let singleDigitMap: [Character: Character] = [
        "0": "零", "1": "一", "2": "二", "3": "三", "4": "四",
        "5": "五", "6": "六", "7": "七", "8": "八", "9": "九"
    ]

    /// 将文本归一化为“用于对齐的字符数组”及每个位置对应的原字符串 Character 下标。
    /// 保证数字（例如“30”、“25”）展开成中文读法（“三十”、“二十五”）时仍能精准回指原句字下标。
    static func normalizeWithMapping(_ text: String) -> (chars: [Character], originalIndices: [Int]) {
        let rawChars = Array(text)
        var outChars: [Character] = []
        var outIndices: [Int] = []
        outChars.reserveCapacity(rawChars.count)
        outIndices.reserveCapacity(rawChars.count)

        var i = 0
        while i < rawChars.count {
            let ch = rawChars[i]
            if isIgnored(ch) {
                i += 1
                continue
            }
            // 连续阿拉伯数字串（如 "30"、"2026"、"12"）整体转为中文口语读法，
            // 同时将展开后的每个汉字映射回对应的原数字字符下标。
            if let asciiDigit = asciiDigitValue(ch) {
                var j = i
                var digitIndices: [Int] = []
                var digits: [Int] = []
                while j < rawChars.count, let d = asciiDigitValue(rawChars[j]) {
                    digits.append(d)
                    digitIndices.append(j)
                    j += 1
                }
                let spoken = chineseSpokenDigits(digits)
                for (k, spokenChar) in spoken.enumerated() {
                    outChars.append(spokenChar)
                    let mappedIdx = digitIndices[min(k, digitIndices.count - 1)]
                    outIndices.append(mappedIdx)
                }
                i = j
                continue
            }

            outChars.append(normalizeSingleChar(ch))
            outIndices.append(i)
            i += 1
        }
        return (outChars, outIndices)
    }

    /// 归一化识别文本尾部（不需要反向映射）。
    static func normalizeRecognized(_ text: String) -> [Character] {
        normalizeWithMapping(text).chars
    }

    private static func asciiDigitValue(_ ch: Character) -> Int? {
        let half = String(ch).applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? String(ch)
        guard let scalar = half.unicodeScalars.first, half.count == 1 else { return nil }
        if scalar.value >= 48 && scalar.value <= 57 {
            return Int(scalar.value - 48)
        }
        return nil
    }

    private static let digitChars: [Character] = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]

    /// 把阿拉伯数字串转成常见中文读法（1~9999 按数值读，超长按逐位读）。
    private static func chineseSpokenDigits(_ digits: [Int]) -> [Character] {
        guard !digits.isEmpty else { return [] }
        if digits.count == 1 {
            return [digitChars[digits[0]]]
        }
        // 超过 4 位或以 0 开头（如年份 2026 除外也常逐位念，0123 逐位念）
        if digits.count > 4 || digits[0] == 0 {
            return digits.map { digitChars[$0] }
        }
        let value = digits.reduce(0) { $0 * 10 + $1 }
        if value == 0 { return ["零"] }
        if value >= 2000 && value <= 2099 {
            // 年份如 2026 常念“二零二六”
            return digits.map { digitChars[$0] }
        }
        var result: [Character] = []
        let units: [(Int, Character)] = [(1000, "千"), (100, "百"), (10, "十"), (1, " ")]
        var remainder = value
        var needZero = false
        for (unitValue, unitChar) in units {
            let q = remainder / unitValue
            remainder %= unitValue
            if q > 0 {
                if needZero {
                    result.append("零")
                    needZero = false
                }
                // 10~19 习惯念“十 / 十二”，不念“一十二”
                if !(unitValue == 10 && q == 1 && result.isEmpty) {
                    result.append(digitChars[q])
                }
                if unitChar != " " {
                    result.append(unitChar)
                }
            } else if !result.isEmpty && remainder > 0 {
                needZero = true
            }
        }
        return result
    }

    // MARK: - 同音字（无声调拼音）判定

    /// 预热稿件字符拼音缓存（建索引时调用一次即可，后续匹配全程 O(1) 查表）。
    static func warmPinyinCache(for chars: [Character]) {
        for ch in chars {
            _ = pinyin(for: ch)
        }
    }

    static func pinyin(for ch: Character) -> String {
        cacheLock.lock()
        if let cached = pinyinCache[ch] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let value: String
        if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, scalar.value < 128 {
            value = String(ch).lowercased()
        } else {
            let latin = String(ch).applyingTransform(.toLatin, reverse: false) ?? ""
            let stripped = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
            value = stripped.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        cacheLock.lock()
        // 上限控制：避免异常输入无限增长
        if pinyinCache.count > 8000 {
            pinyinCache.removeAll(keepingCapacity: true)
        }
        pinyinCache[ch] = value
        cacheLock.unlock()
        return value
    }

    /// 判断两个不同字符是否为同音字（或“二/两”常见口语等价）。
    static func areHomophones(_ a: Character, _ b: Character) -> Bool {
        if a == b { return false }
        if (a == "二" && b == "两") || (a == "两" && b == "二") { return true }
        let pa = pinyin(for: a)
        let pb = pinyin(for: b)
        guard !pa.isEmpty, !pb.isEmpty else { return false }
        return pa == pb
    }
}
