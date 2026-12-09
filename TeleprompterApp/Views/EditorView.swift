import SwiftUI

// MARK: - 稿子编辑器（新建 / 修改，保存即进本地列表）

struct EditorView: View {
    @EnvironmentObject private var store: ScriptStore
    @Environment(\.dismiss) private var dismiss

    var script: Script?

    @State private var title: String = ""
    @State private var text: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("标题") {
                    TextField("例如：今天的口播稿", text: $title)
                }
                Section("正文（粘贴你的稿子）") {
                    TextEditor(text: $text)
                        .frame(minHeight: 320)
                        .font(.body)
                }
                Section {
                    Text("字数：\(text.count) 字，读完预计约 \(max(1, text.count / 4)) 秒（按 240 字/分钟估算）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(script == nil ? "新建稿子" : "编辑稿子")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let script {
                            var updated = script
                            updated.title = title.isEmpty ? "未命名稿子" : title
                            updated.text = text
                            store.update(updated)
                        } else {
                            store.add(title: title, text: text)
                        }
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                title = script?.title ?? ""
                text = script?.text ?? ""
            }
        }
    }
}
