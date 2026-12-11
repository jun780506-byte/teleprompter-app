import Foundation

// MARK: - 稿子模型（本地保存，关掉 App 也还在）

struct Script: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var text: String
    var updatedAt: Date = Date()

    /// 把正文按句切分，供跟读定位和高亮使用；超长无句号段落按逗号拆分，防止单屏无法滚动
    var sentences: [String] {
        let separators = CharacterSet(charactersIn: "。！？!?\n")
        let raw = text
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var result: [String] = []
        let subSeparators = CharacterSet(charactersIn: "，；,;")
        for item in raw {
            if item.count > 45 {
                let parts = item
                    .components(separatedBy: subSeparators)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if parts.count > 1 {
                    result.append(contentsOf: parts)
                    continue
                }
            }
            result.append(item)
        }
        return result
    }

    var estimatedSeconds: Int {
        // 按中文口播约 240 字/分钟估算
        max(1, Int(Double(text.count) / 240.0 * 60.0))
    }
}

// MARK: - 稿子仓库：UserDefaults 存 JSON（简单、可靠、无需登录）

final class ScriptStore: ObservableObject {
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

    func add(title: String, text: String) {
        scripts.insert(Script(title: title.isEmpty ? "未命名稿子" : title, text: text), at: 0)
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
