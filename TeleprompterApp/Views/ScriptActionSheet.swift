import SwiftUI

// MARK: - 稿件操作底部面板（点稿件后弹出：提词 / 拍摄 / 悬浮到原相机 / 编辑 / 复制 / 收藏 / 删除）

struct ScriptActionSheet: View {
    let script: Script
    var onTeleprompter: () -> Void
    var onRecorder: () -> Void
    var onPiP: () -> Void
    var onEdit: () -> Void
    var onCopy: () -> Void
    var onToggleFavorite: () -> Void
    var onDelete: () -> Void
    var onClose: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.58)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 12) {
                Capsule()
                    .fill(Color.white.opacity(0.3))
                    .frame(width: 42, height: 5)
                    .padding(.top, 10)

                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(script.title)
                            .font(.system(size: 19, weight: .bold, design: .rounded))
                            .foregroundStyle(StudioTheme.ivory)
                            .lineLimit(2)
                        Text("\(script.characterCount) 字 · 预计 \(script.estimatedDurationText) · \(script.sentences.count) 句")
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.sand)
                    }
                    Spacer(minLength: 6)
                    Button(action: onToggleFavorite) {
                        Image(systemName: script.isFavorite ? "star.fill" : "star")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(script.isFavorite ? StudioTheme.coral : StudioTheme.sand)
                            .frame(width: 36, height: 36)
                            .background(StudioTheme.cardElevated, in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                StudioBigButton(
                    title: "开始提词",
                    systemImage: "text.alignleft",
                    subtitle: "全屏看词，智能跟读或匀速滚动",
                    style: .primary,
                    action: onTeleprompter
                )

                HStack(spacing: 10) {
                    StudioBigButton(
                        title: "开始拍摄",
                        systemImage: "camera.fill",
                        subtitle: "App 内录制 · 带美颜",
                        style: .secondary,
                        action: onRecorder
                    )
                    StudioBigButton(
                        title: "悬浮到原相机",
                        systemImage: "pip.enter",
                        subtitle: "原相机录制 · 无美颜",
                        style: .tinted(StudioTheme.sky),
                        action: onPiP
                    )
                }

                HStack(spacing: 8) {
                    smallButton("编辑", "square.and.pencil", tint: StudioTheme.ivory, action: onEdit)
                    smallButton("复制", "doc.on.doc", tint: StudioTheme.ivory, action: onCopy)
                    smallButton(script.isFavorite ? "取消收藏" : "收藏", script.isFavorite ? "star.fill" : "star", tint: StudioTheme.ivory, action: onToggleFavorite)
                    smallButton("删除", "trash", tint: StudioTheme.crimson, action: onDelete)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            .studioPanel(cornerRadius: 28)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func smallButton(_ title: String, _ icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(StudioTheme.cardElevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 台词模板选择页

struct TemplatePickerView: View {
    @EnvironmentObject private var store: ScriptStore
    @EnvironmentObject private var session: PrompterSession
    @Environment(\.dismiss) private var dismiss
    @State private var selectedCategory = ScriptTemplates.categories.first ?? ""

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        StudioSheetHeader(title: "台词模板", subtitle: "选一个套用，再改成你的内容（【】里是要替换的地方）") {
                            dismiss()
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(ScriptTemplates.categories, id: \.self) { category in
                                    let isSelected = category == selectedCategory
                                    Button {
                                        selectedCategory = category
                                    } label: {
                                        Text(category)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(isSelected ? .white : StudioTheme.ivory)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 8)
                                            .background(
                                                isSelected ? AnyShapeStyle(StudioTheme.coralGradient) : AnyShapeStyle(StudioTheme.cardElevated),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        ForEach(ScriptTemplates.templates(in: selectedCategory)) { template in
                            templateCard(template)
                        }
                    }
                    .padding(16)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .studioToast($session.toast)
        }
    }

    private func templateCard(_ template: ScriptTemplate) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(template.title)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(StudioTheme.ivory)
                Spacer()
                Text(template.category)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.coral)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(StudioTheme.coral.opacity(0.15), in: Capsule())
            }
            Text(template.summary)
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.sand)
            Text(template.text)
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.ivory.opacity(0.7))
                .lineLimit(4)
                .multilineTextAlignment(.leading)
            StudioBigButton(title: "套用这个模板", systemImage: "square.and.pencil", style: .tinted(StudioTheme.coral)) {
                let script = store.add(title: template.title, text: template.text, category: template.category)
                session.toast = "已创建「\(script.title)」，点卡片 › 编辑 改成你的内容"
                dismiss()
            }
        }
        .studioCard(cornerRadius: 18, padding: 16)
    }
}
