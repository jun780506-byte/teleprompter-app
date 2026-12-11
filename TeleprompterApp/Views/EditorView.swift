import SwiftUI

// MARK: - 稿子编辑器（Run 56 暗色创作台改版）

struct EditorView: View {
    @EnvironmentObject private var store: ScriptStore
    @Environment(\.dismiss) private var dismiss

    var script: Script?

    @State private var title: String = ""
    @State private var text: String = ""

    private var isBodyEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var estimatedSentenceCount: Int {
        Script(title: title, text: text).sentences.count
    }

    private var estimatedSeconds: Int {
        max(1, Int(Double(text.count) / 180.0 * 60.0))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()

                VStack(spacing: 14) {
                    // 顶部操作栏
                    HStack {
                        Button("取消") { dismiss() }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(StudioTheme.sand)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(StudioTheme.card, in: Capsule())

                        Spacer()

                        Text(script == nil ? "新建稿子" : "编辑稿子")
                            .font(.headline)
                            .foregroundStyle(StudioTheme.ivory)

                        Spacer()

                        Button("保存") {
                            saveScript()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(
                            Capsule().fill(isBodyEmpty ? AnyShapeStyle(StudioTheme.cardElevated) : AnyShapeStyle(StudioTheme.coralGradient))
                        )
                        .disabled(isBodyEmpty)
                        .opacity(isBodyEmpty ? 0.5 : 1.0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    // 标题输入卡
                    VStack(alignment: .leading, spacing: 8) {
                        Text("稿件标题")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.coral)
                        TextField("例如：今天的口播分享", text: $title)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(StudioTheme.ivory)
                            .tint(StudioTheme.coral)
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(StudioTheme.card)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(StudioTheme.hairline, lineWidth: 1)
                    )
                    .padding(.horizontal, 16)

                    // 正文输入卡
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("口播正文")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(StudioTheme.coral)
                            Spacer()
                            if !text.isEmpty {
                                Button("清空") {
                                    text = ""
                                }
                                .font(.caption)
                                .foregroundStyle(StudioTheme.sand)
                            }
                        }

                        ZStack(alignment: .topLeading) {
                            if text.isEmpty {
                                Text("在这里粘贴或输入台词……\n系统会按句号、问号、感叹号或换行自动分句，支持逐字智能跟读。")
                                    .font(.body)
                                    .foregroundStyle(StudioTheme.sand.opacity(0.55))
                                    .padding(.top, 8)
                                    .padding(.leading, 4)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: $text)
                                .scrollContentBackground(.hidden)
                                .font(.body)
                                .foregroundStyle(StudioTheme.ivory)
                                .tint(StudioTheme.coral)
                                .frame(maxHeight: .infinity)
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(StudioTheme.card)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(StudioTheme.hairline, lineWidth: 1)
                    )
                    .padding(.horizontal, 16)

                    // 实时字数与时长统计栏
                    HStack(spacing: 16) {
                        Label("\(text.count) 字", systemImage: "character")
                        Label("\(estimatedSentenceCount) 句", systemImage: "text.alignleft")
                        Label("约 \(estimatedSeconds) 秒", systemImage: "timer")
                        Spacer()
                        Text("按 180 字/分估算")
                            .font(.caption2)
                            .foregroundStyle(StudioTheme.sand.opacity(0.75))
                    }
                    .font(.caption)
                    .foregroundStyle(StudioTheme.sand)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(StudioTheme.card)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(StudioTheme.hairline, lineWidth: 1)
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .onAppear {
                title = script?.title ?? ""
                text = script?.text ?? ""
            }
        }
    }

    private func saveScript() {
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
}
