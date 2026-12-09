import SwiftUI

/// 提词器 App 入口
/// Bundle ID: com.liu.teleprompter
/// iOS 17.0+ / SwiftUI / 全部免费、无内购、无会员
@main
struct TeleprompterAppApp: App {
    @StateObject private var scriptStore = ScriptStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(scriptStore)
        }
    }
}
