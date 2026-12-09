import SwiftUI

// MARK: - 首页：稿子列表

struct ContentView: View {
    @EnvironmentObject private var store: ScriptStore
    @State private var showingEditor = false
    @State private var editingScript: Script?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("全部免费、无会员、无内购。App 内录像，提词只显示在你手机上，录出来的视频里没有提词。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("我的稿子") {
                    ForEach(store.scripts) { script in
                        NavigationLink {
                            RecorderView(script: script)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(script.title)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(script.text)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                Text("约 \(script.estimatedSeconds / 60) 分 \(script.estimatedSeconds % 60) 秒 · \(script.sentences.count) 句")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions {
                            Button("编辑") { editingScript = script }
                                .tint(.blue)
                            Button("删除", role: .destructive) { store.delete(script) }
                        }
                    }
                    .onDelete(perform: store.delete)
                }
            }
            .navigationTitle("提词器")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingEditor = true
                    } label: {
                        Label("新建稿子", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingEditor) {
                EditorView(script: nil)
            }
            .sheet(item: $editingScript) { script in
                EditorView(script: script)
            }
        }
    }
}
