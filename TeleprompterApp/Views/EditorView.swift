import SwiftUI
import UIKit

// MARK: - 编辑页目录跳段请求（token 保证同一段可重复触发）

struct EditorParagraphScrollRequest: Equatable {
    let paragraphIndex: Int
    let token: Int
}

private struct OutlineItem: Identifiable {
    let index: Int
    let preview: String
    let isHeading: Bool
    var id: Int { index }
}

// MARK: - 稿子编辑器（标题 + 正文、目录跳段、加粗标记、套用模板、实时字数）

struct EditorView: View {
    @EnvironmentObject private var store: ScriptStore
    @EnvironmentObject private var session: PrompterSession
    @Environment(\.dismiss) private var dismiss

    var script: Script?

    @State private var title = ""
    @State private var text = ""
    @State private var category = ""
    @State private var boldRequest = 0
    @State private var scrollRequest: EditorParagraphScrollRequest?
    @State private var showOutline = false
    @State private var replaceTemplate: ScriptTemplate?
    @State private var hasLoaded = false

    private var isBodyEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()
                VStack(spacing: 12) {
                    topBar
                    titleCard
                    toolBar
                    editorArea
                    statsBar
                }
                .padding(16)
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .studioToast($session.toast)
            .onAppear { loadIfNeeded() }
            .confirmationDialog(
                "套用模板「\(replaceTemplate?.title ?? "")」",
                isPresented: Binding(
                    get: { replaceTemplate != nil },
                    set: { if !$0 { replaceTemplate = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("替换当前正文", role: .destructive) { applyTemplate(replaceTemplate) }
                Button("追加到正文末尾") { appendTemplate(replaceTemplate) }
                Button("取消", role: .cancel) { replaceTemplate = nil }
            } message: {
                Text("替换会丢掉现在写的内容；追加会保留。")
            }
        }
    }

    // MARK: - 顶栏 / 标题

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Text("取消")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(StudioTheme.sand)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(StudioTheme.card, in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            Text(script == nil ? "新建台词" : "编辑台词")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(StudioTheme.ivory)

            Spacer()

            Button {
                save()
            } label: {
                Text("保存")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(
                        isBodyEmpty ? AnyShapeStyle(StudioTheme.cardElevated) : AnyShapeStyle(StudioTheme.coralGradient),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .disabled(isBodyEmpty)
            .opacity(isBodyEmpty ? 0.5 : 1)
        }
    }

    private var titleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("标题")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(StudioTheme.coral)
            TextField("例如：今天的口播分享", text: $title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(StudioTheme.ivory)
                .tint(StudioTheme.coral)
                .submitLabel(.done)
        }
        .studioCard(cornerRadius: 16, padding: 12)
    }

    // MARK: - 工具行

    private var toolBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(ScriptTemplates.categories, id: \.self) { category in
                    Menu(category) {
                        ForEach(ScriptTemplates.templates(in: category)) { template in
                            Button(template.title) {
                                replaceTemplate = template
                            }
                        }
                    }
                }
            } label: {
                toolChip("套用模板", "square.grid.2x2")
            }

            Button {
                boldRequest += 1
            } label: {
                toolChip("加粗标记", "bold")
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showOutline.toggle() }
            } label: {
                toolChip(showOutline ? "收起目录" : "目录跳段", "list.bullet")
            }
            .buttonStyle(.plain)

            Spacer()
        }
    }

    private func toolChip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(StudioTheme.ivory)
        .padding(.horizontal, 11)
        .frame(height: 34)
        .background(StudioTheme.card, in: Capsule())
        .overlay(Capsule().strokeBorder(StudioTheme.hairline, lineWidth: 1))
    }

    // MARK: - 正文编辑区 + 目录面板

    private var editorArea: some View {
        ZStack(alignment: .trailing) {
            ParagraphEditorView(text: $text, boldRequest: boldRequest, scrollRequest: scrollRequest)
                .studioCard(cornerRadius: 18, padding: 6)
            if showOutline {
                outlinePanel
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showOutline)
    }

    private var outlinePanel: some View {
        let items = outlineItems
        return VStack(alignment: .leading, spacing: 0) {
            Text("目录（\(items.count) 段）")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(StudioTheme.sand)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        Button {
                            scrollRequest = EditorParagraphScrollRequest(
                                paragraphIndex: item.index,
                                token: Int(Date().timeIntervalSince1970 * 1000)
                            )
                            withAnimation(.easeInOut(duration: 0.2)) { showOutline = false }
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Text("\(item.index + 1)")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(item.isHeading ? StudioTheme.coral : StudioTheme.sand)
                                    .frame(width: 24, alignment: .trailing)
                                Text(item.preview)
                                    .font(.system(size: 12, weight: item.isHeading ? .bold : .regular))
                                    .foregroundStyle(item.isHeading ? StudioTheme.ivory : StudioTheme.sand)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .frame(width: 224)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(StudioTheme.cardElevated.opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(StudioTheme.hairline, lineWidth: 1)
        )
    }

    /// 段落目录：按换行切分、跳过空行；行首 # 为标题段
    private var outlineItems: [OutlineItem] {
        var items: [OutlineItem] = []
        var paragraphIndex = 0
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let isHeading = trimmed.hasPrefix("#")
            let preview = trimmed
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                .trimmingCharacters(in: .whitespaces)
            items.append(OutlineItem(index: paragraphIndex, preview: String(prefixLimited(preview, 20)), isHeading: isHeading))
            paragraphIndex += 1
        }
        return items
    }

    private func prefixLimited(_ text: String, _ limit: Int) -> String {
        String(text.prefix(limit))
    }

    // MARK: - 统计栏

    private var statsBar: some View {
        let live = Script(title: title, text: text)
        let sentenceCount = live.sentences.count
        return HStack(spacing: 14) {
            Label("\(live.characterCount) 字", systemImage: "character")
            Label("\(sentenceCount) 句", systemImage: "text.alignleft")
            Label("约 \(live.estimatedDurationText)", systemImage: "timer")
            Spacer()
            Text("按 \(Int(Script.readingCharsPerMinute)) 字/分")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.sand.opacity(0.8))
                .lineLimit(1)
        }
        .font(.system(size: 12))
        .foregroundStyle(StudioTheme.sand)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(StudioTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 动作

    private func loadIfNeeded() {
        guard !hasLoaded else { return }
        hasLoaded = true
        title = script?.title ?? ""
        text = script?.text ?? ""
        category = script?.category ?? ""
    }

    private func applyTemplate(_ template: ScriptTemplate?) {
        guard let template else {
            replaceTemplate = nil
            return
        }
        text = template.text
        category = template.category
        if title.isEmpty { title = template.title }
        replaceTemplate = nil
        session.toast = "已套用模板「\(template.title)」"
    }

    private func appendTemplate(_ template: ScriptTemplate?) {
        guard let template else {
            replaceTemplate = nil
            return
        }
        if text.isEmpty {
            text = template.text
        } else {
            text = text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + template.text
        }
        replaceTemplate = nil
        session.toast = "已追加模板「\(template.title)」"
    }

    private func save() {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty
            ? ScriptImporter.makeTitle(from: text, fallback: "未命名稿子")
            : trimmedTitle
        if let script {
            var updated = script
            updated.title = finalTitle
            updated.text = text
            if !category.isEmpty { updated.category = category }
            store.update(updated)
            session.toast = "已更新「\(finalTitle)」"
        } else {
            store.add(title: finalTitle, text: text, category: category)
            session.toast = "已保存「\(finalTitle)」"
        }
        dismiss()
    }
}

// MARK: - 正文编辑框（UITextView：支持“把选中文字加 ** 标记”与“滚动到某段”）

struct ParagraphEditorView: UIViewRepresentable {
    @Binding var text: String
    var boldRequest: Int
    var scrollRequest: EditorParagraphScrollRequest?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.backgroundColor = .clear
        textView.font = .systemFont(ofSize: 18, weight: .regular)
        textView.textColor = UIColor(red: 0.97, green: 0.95, blue: 0.92, alpha: 1)
        textView.tintColor = UIColor(red: 0.96, green: 0.35, blue: 0.25, alpha: 1)
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.delegate = context.coordinator
        textView.text = text
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if uiView.text != text {
            uiView.text = text
        }
        if context.coordinator.lastBoldRequest != boldRequest {
            context.coordinator.lastBoldRequest = boldRequest
            context.coordinator.wrapSelection(in: uiView)
        }
        if let scrollRequest, context.coordinator.lastScrollToken != scrollRequest.token {
            context.coordinator.lastScrollToken = scrollRequest.token
            context.coordinator.scrollToParagraph(scrollRequest.paragraphIndex, in: uiView)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ParagraphEditorView
        var lastBoldRequest = 0
        var lastScrollToken = -1

        init(parent: ParagraphEditorView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
        }

        /// 把选中文字包上 **…**；没有选中则插入“**加粗文字**”并选中它
        func wrapSelection(in textView: UITextView) {
            let range = textView.selectedRange
            let ns = textView.text as NSString
            let selected = ns.substring(with: range)
            let inner = selected.isEmpty ? "加粗文字" : selected
            let replacement = "**\(inner)**"
            textView.textStorage.replaceCharacters(in: range, with: replacement)
            textView.selectedRange = NSRange(location: range.location + 2, length: (inner as NSString).length)
            parent.text = textView.text
        }

        /// 滚动到第 paragraphIndex 个非空段落（与编辑页目录编号一致）
        func scrollToParagraph(_ paragraphIndex: Int, in textView: UITextView) {
            let ns = textView.text as NSString
            var current = 0
            var location = 0
            while location < ns.length {
                let lineRange = ns.lineRange(for: NSRange(location: location, length: 0))
                let line = ns.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty {
                    if current == paragraphIndex {
                        textView.scrollRangeToVisible(NSRange(location: lineRange.location, length: 0))
                        return
                    }
                    current += 1
                }
                location = lineRange.location + lineRange.length
            }
        }
    }
}
