import SwiftUI
import UIKit

/// 提词器 App 入口
/// Bundle ID: com.liu.teleprompter
/// iOS 17.0+ / SwiftUI / 全部免费、无内购、无会员、无第三方 SDK

/// 用途只有一个：拍摄页需要锁定竖屏（成片方向正确），其他页面允许横竖屏。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationLock.isLockedToPortrait ? .portrait : .allButUpsideDown
    }
}

@main
struct TeleprompterAppApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var scriptStore = ScriptStore()
    @StateObject private var appSettings = AppSettings()
    @StateObject private var session = PrompterSession()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(scriptStore)
                .environmentObject(appSettings)
                .environmentObject(session)
        }
    }
}
