import Foundation

// MARK: - 稿子模型（本地保存，关掉 App 也还在）

struct ParsedSentence: Equatable {
    let text: String
    /// 重点句：正文里用 **…** 包住、或以 # 开头的标题段
    let isEmphasized: Bool
}

// MARK: - 正文解析
//
// 1. 去掉富文本标记：**加粗**、# 标题井号（这些字符绝不进入对齐与高亮）。
// 2. 按句号/问号/感叹号/换行切句，句末标点保留在句内，读起来更自然。
// 3. 超过 45 字的长句再按逗号/分号/顿号拆短，防止单屏放不下、滚动跳跃过大。

enum ScriptParser {
    static let sentenceTerminators: Set<Character> = ["。", "！", "？", "!", "?"]
    static let clauseSeparators: Set<Character> = ["，", "；", ",", ";", "、"]
    static let trailingClosers: Set<Character> = ["”", "』", "」", "\"", "）", ")"]

    static func parse(_ text: String) -> [ParsedSentence] {
        // 1) 逐行去标记，得到（字符, 是否重点）序列，行与行之间用换行分隔
        var chars: [Character] = []
        var flags: [Bool] = []
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            var isHeading = false
            var body = line
            while body.hasPrefix("#") {
                isHeading = true
                body.removeFirst()
            }
            body = body.trimmingCharacters(in: .whitespaces)
            if body.isEmpty { continue }

            var inBold = isHeading
            var run = ""
            let arr = Array(body)
            var i = 0
            while i < arr.count {
                if arr[i] == "*", i + 1 < arr.count, arr[i + 1] == "*" {
                    for ch in run {
                        chars.append(ch)
                        flags.append(inBold)
                    }
                    run = ""
                    inBold.toggle()
                    i += 2
                    continue
                }
                run.append(arr[i])
                i += 1
            }
            for ch in run {
                chars.append(ch)
                flags.append(inBold)
            }
            chars.append("\n")
            flags.append(false)
        }

        // 2) 按句切分（保留句末标点及其后紧跟的收尾引号）
        var result: [ParsedSentence] = []
        let total = chars.count
        var start = 0
        var i = 0
        func flush(_ from: Int, _ to: Int) {
            var s = from
            var e = to
            while s < e, chars[s].isWhitespace { s += 1 }
            while e > s, chars[e - 1].isWhitespace { e -= 1 }
            guard e > s else { return }
            result.append(ParsedSentence(text: String(chars[s..<e]), isEmphasized: flags[s]))
        }
        while i < total {
            let ch = chars[i]
            if ch == "\n" {
                flush(start, i)
                start = i + 1
            } else if sentenceTerminators.contains(ch) {
                var end = i + 1
                while end < total,
                      sentenceTerminators.contains(chars[end]) || trailingClosers.contains(chars[end]) {
                    end += 1
                }
                flush(start, end)
                start = end
                i = end
                continue
            }
            i += 1
        }
        flush(start, total)

        // 3) 超长句拆短
        var final: [ParsedSentence] = []
        for sentence in result {
            if sentence.text.count > 45 {
                final.append(contentsOf: splitLong(sentence))
            } else {
                final.append(sentence)
            }
        }
        return final
    }

    /// 把超长句按逗号/分号/顿号拆短（分隔符留在前一段末尾），过短的片段并入前一段。
    private static func splitLong(_ sentence: ParsedSentence) -> [ParsedSentence] {
        var parts: [String] = []
        var current = ""
        for ch in sentence.text {
            current.append(ch)
            if clauseSeparators.contains(ch) {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        guard parts.count > 1 else { return [sentence] }

        var merged: [String] = []
        for part in parts {
            if part.count < 4, let last = merged.last {
                merged[merged.count - 1] = last + part
            } else {
                merged.append(part)
            }
        }
        return merged.map { ParsedSentence(text: $0, isEmphasized: sentence.isEmphasized) }
    }
}

// MARK: - 稿子

struct Script: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var text: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var isFavorite: Bool = false
    /// 模板分类（口播带货 / 探店 …），非模板稿为空
    var category: String = ""

    init(
        id: UUID = UUID(),
        title: String,
        text: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isFavorite: Bool = false,
        category: String = ""
    ) {
        self.id = id
        self.title = title
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isFavorite = isFavorite
        self.category = category
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, text, createdAt, updatedAt, isFavorite, category
    }

    /// 兼容旧版本 JSON（没有 createdAt / isFavorite / category 字段）
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "未命名稿子"
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? updatedAt
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        category = try container.decodeIfPresent(String.self, forKey: .category) ?? ""
    }

    /// 解析后的句子与重点标记（去掉 ** / # 标记，保留句末标点）
    var parsedSentences: [ParsedSentence] { ScriptParser.parse(text) }
    var sentences: [String] { parsedSentences.map { $0.text } }
    var emphasizedFlags: [Bool] { parsedSentences.map { $0.isEmphasized } }

    /// 段落（按换行切分，去掉空行；保留标记供编辑页目录显示）
    var paragraphs: [String] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 正文字数（不计空白与标记符号）
    var characterCount: Int {
        text
            .replacingOccurrences(of: "**", with: "")
            .filter { !$0.isWhitespace && $0 != "#" }
            .count
    }

    /// 预计时长（按 240 字/分估算）
    var estimatedSeconds: Int { estimatedSeconds(charsPerMinute: Script.readingCharsPerMinute) }

    func estimatedSeconds(charsPerMinute: Double) -> Int {
        let rate = max(60, min(300, charsPerMinute))
        return max(1, Int((Double(characterCount) / rate) * 60.0))
    }

    /// 时长文字，例如“1 分 20 秒”
    var estimatedDurationText: String {
        DurationFormatting.text(seconds: estimatedSeconds)
    }

    static let readingCharsPerMinute: Double = 240
}

// MARK: - 时长格式化

enum DurationFormatting {
    static func text(seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        if m == 0 { return "\(s) 秒" }
        if s == 0 { return "\(m) 分" }
        return "\(m) 分 \(s) 秒"
    }

    static func clock(seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - 稿子仓库：UserDefaults 存 JSON（简单、可靠、无需登录）

final class ScriptStore: ObservableObject {
    enum SortOrder: String, CaseIterable, Identifiable {
        case recentEdit = "最近编辑"
        case recentCreate = "创建时间"
        case title = "标题"
        case length = "字数"

        var id: String { rawValue }
    }

    @Published private(set) var scripts: [Script] = []

    private let storageKey = "com.liu.teleprompter.scripts.v1"
    private let defaults = UserDefaults.standard

    init() {
        load()
        if scripts.isEmpty {
            scripts = Self.sampleScripts()
            save()
        }
    }

    static func sampleScripts() -> [Script] {
        [
            Script(
                title: "示例稿：坚持做一件小事",
                text: """
                大家好，欢迎来到今天的分享。
                今天想和大家聊一聊，如何把一件小事坚持做下去。
                很多人觉得，成功靠的是天赋。其实真正拉开差距的，是每天重复的小习惯。
                第一，先把目标定小一点，小到今天就能做完，你才愿意开始。
                第二，给自己留一个固定的时间，时间一到就动手，不用等状态好。
                第三，别盯着结果，先盯着次数，做满三十次再回头看。
                坚持不是靠意志力硬撑，而是把小事变成习惯。谢谢大家。
                """
            ),
            Script(
                title: "示例稿：给老年朋友的话",
                text: """
                家人们，大家好。
                今天想跟大家聊聊孤独这个话题。
                孤独不是没有人陪，而是心里话没地方说。
                每天给自己安排一件小事，出门走一走，跟老朋友打个电话。
                咱们互相交流，互相学习，互相陪伴，一起把日子过得更好更充实，好不好？
                明天同一时间，咱们继续聊，不见不散，明天见！
                """
            ),
        ]
    }

    // MARK: - 增删改

    @discardableResult
    func add(title: String, text: String, category: String = "") -> Script {
        let script = Script(title: title.isEmpty ? "未命名稿子" : title, text: text, category: category)
        scripts.insert(script, at: 0)
        save()
        return script
    }

    func add(_ script: Script) {
        scripts.insert(script, at: 0)
        save()
    }

    func update(_ script: Script) {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        var updated = script
        updated.updatedAt = Date()
        scripts[index] = updated
        save()
    }

    func delete(at offsets: IndexSet) {
        scripts.remove(atOffsets: offsets)
        save()
    }

    func delete(_ script: Script) {
        scripts.removeAll { $0.id == script.id }
        save()
    }

    /// 标题是否重复，重复时自动加“副本”后缀
    @discardableResult
    func duplicate(_ script: Script) -> Script? {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return nil }
        let copy = Script(
            title: script.title + "（副本）",
            text: script.text,
            createdAt: Date(),
            updatedAt: Date(),
            isFavorite: false,
            category: script.category
        )
        scripts.insert(copy, at: index + 1)
        save()
        return copy
    }

    func toggleFavorite(_ script: Script) {
        setFavorite(script, isOn: !script.isFavorite)
    }

    func setFavorite(_ script: Script, isOn: Bool) {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        scripts[index].isFavorite = isOn
        // 收藏不改动 updatedAt（排序按编辑时间，收藏不该让稿件跳到最前）
        save()
    }

    // MARK: - 搜索与排序

    func search(_ query: String, in list: [Script]) -> [Script] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return list }
        return list.filter { $0.title.localizedCaseInsensitiveContains(key) || $0.text.localizedCaseInsensitiveContains(key) }
    }

    func sorted(_ list: [Script], by order: SortOrder) -> [Script] {
        switch order {
        case .recentEdit:
            return list.sorted { $0.updatedAt > $1.updatedAt }
        case .recentCreate:
            return list.sorted { $0.createdAt > $1.createdAt }
        case .title:
            return list.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
        case .length:
            return list.sorted { $0.characterCount > $1.characterCount }
        }
    }

    // MARK: - 持久化

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([Script].self, from: data)
        else { return }
        scripts = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(scripts) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
