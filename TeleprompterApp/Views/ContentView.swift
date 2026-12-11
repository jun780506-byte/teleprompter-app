import SwiftUI

// MARK: - 首页：暖光摄影棚稿件库（Run 56 全新改版）

struct ContentView: View {
    @EnvironmentObject private var store: ScriptStore
    @State private var showingEditor = false
    @State private var editingScript: Script?

    private var totalSeconds: Int {
        store.scripts.reduce(0) { $0 + $1.estimatedSeconds }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioTheme.canvas.ignoresSafeArea()

                // 顶部暖光氛围晕染
                RadialGradient(
                    colors: [StudioTheme.coral.opacity(0.18), Color.clear],
                    center: .topTrailing,
                    startRadius: 20,
                    endRadius: 360
                )
                .ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        headerBar
                        studioOverviewCard

                        HStack {
                            Text("口播稿件")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(StudioTheme.sand)
                                .textCase(.uppercase)
                            Spacer()
                            Text("点卡片直接开录")
                                .font(.caption)
                                .foregroundStyle(StudioTheme.sand.opacity(0.8))
                        }
                        .padding(.top, 4)

                        if store.scripts.isEmpty {
                            emptyStateCard
                        } else {
                            LazyVStack(spacing: 14) {
                                ForEach(Array(store.scripts.enumerated()), id: \.element.id) { index, script in
                                    scriptCard(script, index: index)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showingEditor) {
                EditorView(script: nil)
            }
            .sheet(item: $editingScript) { script in
                EditorView(script: script)
            }
        }
    }

    // MARK: - 顶部品牌栏

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text("TELEPROMPTER STUDIO")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(1.6)
                    .foregroundStyle(StudioTheme.coral)
                Text("提词器")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(StudioTheme.ivory)
            }

            Spacer()

            Button {
                showingEditor = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                    Text("新建稿子")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(StudioTheme.coralGradient, in: Capsule())
                .shadow(color: StudioTheme.coral.opacity(0.35), radius: 10, x: 0, y: 4)
            }
        }
    }

    // MARK: - 摄影棚概览条

    private var studioOverviewCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(StudioTheme.coral.opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(StudioTheme.coral)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("隐形提词 · 成片无字")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(StudioTheme.ivory)
                Text("全部免费无内购 · 逐字智能跟读 · 共 \(store.scripts.count) 篇稿件（约 \(formatDuration(totalSeconds))）")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.sand)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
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
    }

    // MARK: - 稿件卡片

    private func scriptCard(_ script: Script, index: Int) -> some View {
        NavigationLink {
            RecorderView(script: script)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Text(String(format: "%02d", index + 1))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioTheme.coral)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(StudioTheme.coral.opacity(0.15), in: Capsule())

                    VStack(alignment: .leading, spacing: 5) {
                        Text(script.title)
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(StudioTheme.ivory)
                            .lineLimit(1)
                        Text(script.text.replacingOccurrences(of: "\n", with: " "))
                            .font(.subheadline)
                            .foregroundStyle(StudioTheme.sand)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(StudioTheme.coral.opacity(0.9))
                }

                Divider()
                    .overlay(StudioTheme.hairline)

                HStack(spacing: 12) {
                    Label(formatDuration(script.estimatedSeconds), systemImage: "clock")
                    Label("\(script.sentences.count) 句", systemImage: "text.alignleft")
                    Label("\(script.text.count) 字", systemImage: "character.cursor.ibeam")

                    Spacer()

                    Button {
                        editingScript = script
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(StudioTheme.ivory.opacity(0.85))
                            .frame(width: 30, height: 30)
                            .background(StudioTheme.cardElevated, in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button(role: .destructive) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            store.delete(script)
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(StudioTheme.crimson.opacity(0.9))
                            .frame(width: 30, height: 30)
                            .background(StudioTheme.crimson.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .font(.caption)
                .foregroundStyle(StudioTheme.sand)
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(StudioTheme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(StudioTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                editingScript = script
            } label: {
                Label("编辑稿子", systemImage: "square.and.pencil")
            }
            Button(role: .destructive) {
                store.delete(script)
            } label: {
                Label("删除稿子", systemImage: "trash")
            }
        }
    }

    // MARK: - 空状态

    private var emptyStateCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 34))
                .foregroundStyle(StudioTheme.coral)
            Text("还没有口播稿")
                .font(.headline)
                .foregroundStyle(StudioTheme.ivory)
            Text("点击右上角“新建稿子”，粘贴你的台词即可开始提词录像。")
                .font(.footnote)
                .foregroundStyle(StudioTheme.sand)
                .multilineTextAlignment(.center)
            Button {
                showingEditor = true
            } label: {
                Text("创建第一篇稿子")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(StudioTheme.coralGradient, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(StudioTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(StudioTheme.hairline, lineWidth: 1)
        )
    }

    private func formatDuration(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        if m == 0 { return "\(s) 秒" }
        return "\(m) 分 \(s) 秒"
    }
}
