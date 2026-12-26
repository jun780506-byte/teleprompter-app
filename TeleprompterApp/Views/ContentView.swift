import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 首页：台词库（对标芦笋首页：列表、收藏、搜索、排序、新建、导入、模板）

struct ContentView: View {
    @EnvironmentObject private var store: ScriptStore
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var session: PrompterSession

    @State private var showingNewEditor = false
    @State private var editingScript: Script?
    @State private var actionScript: Script?
    @State private var deleteCandidate: Script?
    @State private var searchText = ""
    @State private var sortOrder: ScriptStore.SortOrder = .recentEdit
    @State private var favoritesOnly = false
    @State private var showingRecorderFor: Script?
    @State private var showingTemplates = false
    @State private var showingSettings = false
    @State private var showingImporter = false

    private var filteredScripts: [Script] {
        var list = store.scripts
        if favoritesOnly {
            list = list.filter { $0.isFavorite }
        }
        list = store.search(searchText, in: list)
        return store.sorted(list, by: sortOrder)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()
                RadialGradient(
                    colors: [StudioTheme.coral.opacity(0.16), Color.clear],
                    center: .topTrailing,
                    startRadius: 20,
                    endRadius: 360
                )
                .ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        headerBar
                        bigNewButton
                        toolRow
                        searchAndFilterRow
                        if store.scripts.isEmpty {
                            emptyStateCard
                        } else if filteredScripts.isEmpty {
                            noResultsCard
                        } else {
                            scriptList
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 120)
                }

                VStack(spacing: 0) {
                    PiPActiveBanner(
                        pip: session.engine.pip,
                        onReturn: { session.restoreInterface() },
                        onStop: { session.stopPiP() }
                    )
                    Spacer()
                }

                if let actionScript {
                    ScriptActionSheet(
                        script: actionScript,
                        onTeleprompter: {
                            self.actionScript = nil
                            session.openTeleprompter(script: actionScript, autoStartPiP: false)
                        },
                        onRecorder: {
                            self.actionScript = nil
                            showingRecorderFor = actionScript
                        },
                        onPiP: {
                            self.actionScript = nil
                            session.openTeleprompter(script: actionScript, autoStartPiP: true)
                        },
                        onEdit: {
                            self.actionScript = nil
                            editingScript = actionScript
                        },
                        onCopy: {
                            self.actionScript = nil
                            copyScript(actionScript)
                        },
                        onToggleFavorite: {
                            store.toggleFavorite(actionScript)
                        },
                        onDelete: {
                            self.actionScript = nil
                            deleteCandidate = actionScript
                        },
                        onClose: { self.actionScript = nil }
                    )
                    .zIndex(10)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .animation(.easeOut(duration: 0.22), value: actionScript?.id)
            .studioToast($session.toast)
            .sheet(isPresented: $showingNewEditor) {
                EditorView(script: nil)
            }
            .sheet(item: $editingScript) { script in
                EditorView(script: script)
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .sheet(isPresented: $showingTemplates) {
                TemplatePickerView()
            }
            .fullScreenCover(item: $showingRecorderFor) { script in
                RecorderView(script: script, engine: session.engine)
            }
            .fullScreenCover(item: $session.presentation) { item in
                TeleprompterView(script: item.script, autoStartPiP: item.autoStartPiP, engine: session.engine, pip: session.engine.pip)
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: importableTypes,
                onCompletion: handleFileImport
            )
            .confirmationDialog(
                "删除「\(deleteCandidate?.title ?? "")」？",
                isPresented: Binding(
                    get: { deleteCandidate != nil },
                    set: { if !$0 { deleteCandidate = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let target = deleteCandidate { store.delete(target) }
                    deleteCandidate = nil
                }
                Button("取消", role: .cancel) { deleteCandidate = nil }
            } message: {
                Text("删除后无法恢复，建议先「复制」一份备份。")
            }
        }
    }

    private var importableTypes: [UTType] {
        var types: [UTType] = [.plainText, .text, .rtf]
        if let docx = UTType(filenameExtension: "docx") { types.append(docx) }
        if let doc = UTType(filenameExtension: "doc") { types.append(doc) }
        if let md = UTType(filenameExtension: "md") { types.append(md) }
        return types
    }

    // MARK: - 顶部

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("TELEPROMPTER PRO")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(1.6)
                    .foregroundStyle(StudioTheme.coral)
                Text("台词库")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(StudioTheme.ivory)
            }
            Spacer()
            StudioIconButton(title: "设置", systemImage: "gearshape") {
                showingSettings = true
            }
        }
    }

    private var bigNewButton: some View {
        Button {
            showingNewEditor = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 24, weight: .bold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("新建台词")
                        .font(.system(size: 18, weight: .bold))
                    Text("粘贴或输入你的口播稿")
                        .font(.system(size: 12))
                        .opacity(0.85)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(StudioTheme.coralGradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: StudioTheme.coral.opacity(0.35), radius: 12, x: 0, y: 5)
        }
        .buttonStyle(.plain)
    }

    private var toolRow: some View {
        HStack(spacing: 10) {
            toolCard("导入文件", "doc.badge.arrow.up", "txt / Word") {
                showingImporter = true
            }
            toolCard("台词模板", "square.grid.2x2.fill", "五类行业") {
                showingTemplates = true
            }
            toolCard("粘贴导入", "doc.on.clipboard", "读剪贴板") {
                importFromPasteboard()
            }
        }
    }

    private func toolCard(_ title: String, _ icon: String, _ subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(StudioTheme.coral)
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioTheme.ivory)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.sand)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(StudioTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(StudioTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 搜索 / 排序 / 收藏筛选

    private var searchAndFilterRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(StudioTheme.sand)
                TextField("搜索标题或正文", text: $searchText)
                    .font(.system(size: 15))
                    .foregroundStyle(StudioTheme.ivory)
                    .tint(StudioTheme.coral)
                    .submitLabel(.search)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(StudioTheme.sand)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(StudioTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            HStack(spacing: 10) {
                Menu {
                    ForEach(ScriptStore.SortOrder.allCases) { order in
                        Button {
                            sortOrder = order
                        } label: {
                            if order == sortOrder {
                                Label(order.rawValue, systemImage: "checkmark")
                            } else {
                                Text(order.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 12, weight: .bold))
                        Text("排序：\(sortOrder.rawValue)")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(StudioTheme.ivory)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(StudioTheme.card, in: Capsule())
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { favoritesOnly.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: favoritesOnly ? "star.fill" : "star")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(favoritesOnly ? StudioTheme.coral : StudioTheme.sand)
                        Text("只看收藏")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(favoritesOnly ? StudioTheme.coral : StudioTheme.ivory)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(favoritesOnly ? StudioTheme.coral.opacity(0.16) : StudioTheme.card, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(favoritesOnly ? StudioTheme.coral.opacity(0.5) : StudioTheme.hairline, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Spacer()
                Text("\(filteredScripts.count) 篇")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioTheme.sand)
            }
        }
    }

    // MARK: - 列表

    private var scriptList: some View {
        LazyVStack(spacing: 12) {
            ForEach(filteredScripts) { script in
                ScriptCard(
                    script: script,
                    onOpen: { actionScript = script },
                    onEdit: { editingScript = script },
                    onToggleFavorite: { store.toggleFavorite(script) },
                    onCopy: { copyScript(script) },
                    onDelete: { deleteCandidate = script }
                )
            }
        }
    }

    private var emptyStateCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 34))
                .foregroundStyle(StudioTheme.coral)
            Text("还没有口播稿")
                .font(.headline)
                .foregroundStyle(StudioTheme.ivory)
            Text("点「新建台词」粘贴你的台词，或从「台词模板」套用一个。")
                .font(.footnote)
                .foregroundStyle(StudioTheme.sand)
                .multilineTextAlignment(.center)
            StudioBigButton(title: "创建第一篇稿子", systemImage: "plus") {
                showingNewEditor = true
            }
        }
        .frame(maxWidth: .infinity)
        .studioCard(cornerRadius: 20, padding: 28)
    }

    private var noResultsCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(StudioTheme.sand)
            Text(favoritesOnly && searchText.isEmpty ? "还没有收藏的稿件" : "没有找到相关稿件")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(StudioTheme.ivory)
            Text("换个关键词试试，或者新建一篇。")
                .font(.footnote)
                .foregroundStyle(StudioTheme.sand)
        }
        .frame(maxWidth: .infinity)
        .studioCard(cornerRadius: 20, padding: 24)
    }

    // MARK: - 导入 / 复制

    private func handleFileImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                let text = try ScriptImporter.importText(from: url)
                try saveImported(text, fallbackTitle: url.deletingPathExtension().lastPathComponent)
            } catch {
                session.toast = error.localizedDescription
            }
        case .failure(let error):
            session.toast = "导入失败：\(error.localizedDescription)"
        }
    }

    private func importFromPasteboard() {
        guard let raw = UIPasteboard.general.string,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            session.toast = "剪贴板里没有文字，先复制台词再试"
            return
        }
        let text = ScriptImporter.normalizePastedText(raw)
        let stamp = ScriptImporter.stampFormatter.string(from: Date())
        do {
            try saveImported(text, fallbackTitle: "粘贴导入 \(stamp)")
        } catch {
            session.toast = error.localizedDescription
        }
    }

    private func saveImported(_ text: String, fallbackTitle: String) throws {
        let normalized = ScriptImporter.normalizePastedText(text)
        guard !normalized.isEmpty else { throw ScriptImportError.empty }
        let title = ScriptImporter.makeTitle(from: normalized, fallback: fallbackTitle)
        let script = store.add(title: title, text: normalized)
        session.toast = "已导入「\(script.title)」"
    }

    private func copyScript(_ script: Script) {
        UIPasteboard.general.string = script.text
        session.toast = "正文已复制"
    }
}

// MARK: - 稿件卡片

private struct ScriptCard: View {
    let script: Script
    var onOpen: () -> Void
    var onEdit: () -> Void
    var onToggleFavorite: () -> Void
    var onCopy: () -> Void
    var onDelete: () -> Void

    private var snippet: String {
        script.text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "\n", with: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Button(action: onToggleFavorite) {
                    Image(systemName: script.isFavorite ? "star.fill" : "star")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(script.isFavorite ? StudioTheme.coral : StudioTheme.sand)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 5) {
                    Text(script.title)
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(StudioTheme.ivory)
                        .lineLimit(1)
                    Text(snippet)
                        .font(.system(size: 13))
                        .foregroundStyle(StudioTheme.sand)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 2)

                Menu {
                    Button(action: onEdit) { Label("编辑", systemImage: "square.and.pencil") }
                    Button(action: onCopy) { Label("复制正文", systemImage: "doc.on.doc") }
                    Button(action: onToggleFavorite) {
                        Label(script.isFavorite ? "取消收藏" : "收藏", systemImage: script.isFavorite ? "star.slash" : "star")
                    }
                    Button(role: .destructive, action: onDelete) { Label("删除", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(StudioTheme.ivory.opacity(0.85))
                        .frame(width: 30, height: 30)
                        .background(StudioTheme.cardElevated, in: Circle())
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(StudioTheme.coral)
                    .padding(.top, 8)
            }
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }

            Divider().overlay(StudioTheme.hairline)

            HStack(spacing: 12) {
                Label(script.estimatedDurationText, systemImage: "clock")
                Label("\(script.characterCount) 字", systemImage: "character.cursor.ibeam")
                if !script.category.isEmpty {
                    Label(script.category, systemImage: "tag")
                }
                Spacer()
                StudioIconButton(title: "编辑", systemImage: "square.and.pencil") { onEdit() }
            }
            .font(.system(size: 12))
            .foregroundStyle(StudioTheme.sand)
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
        .contextMenu {
            Button(action: onOpen) { Label("提词 / 拍摄", systemImage: "play.rectangle") }
            Button(action: onEdit) { Label("编辑", systemImage: "square.and.pencil") }
            Button(action: onCopy) { Label("复制正文", systemImage: "doc.on.doc") }
            Button(role: .destructive, action: onDelete) { Label("删除", systemImage: "trash") }
        }
    }
}
