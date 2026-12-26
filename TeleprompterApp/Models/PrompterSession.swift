import Foundation

// MARK: - 提词会话（App 级单例，持有提词引擎，贯穿首页 / 提词页 / 悬浮窗）
//
// 为什么放在 App 级：画中画悬浮期间用户会离开提词页、回到首页甚至切到别的 App，
// 引擎与悬浮窗必须比任何一个页面活得久。页面只负责显示与操作。

struct TeleprompterPresentation: Identifiable, Equatable {
    let id: UUID
    let script: Script
    let autoStartPiP: Bool
}

final class PrompterSession: ObservableObject {
    @Published var presentation: TeleprompterPresentation?
    /// 全局一次性提示（导入成功、复制成功等）
    @Published var toast: String?

    let engine = PrompterEngine()

    init() {
        engine.pip.onStopRequested = { [weak self] in
            // 用户在系统悬浮窗上点了关闭
            self?.handlePiPClosedBySystem()
        }
        engine.pip.onRestoreRequested = { [weak self] in
            self?.restoreInterface()
        }
    }

    var isPiPActive: Bool { engine.pip.isActive }

    // MARK: - 页面跳转

    func openTeleprompter(script: Script, autoStartPiP: Bool) {
        presentation = TeleprompterPresentation(id: UUID(), script: script, autoStartPiP: autoStartPiP)
    }

    /// 系统悬浮窗“回到 App”按钮：把提词页重新打开，并保证悬浮卡在最上层
    func restoreInterface() {
        guard let script = engine.script else { return }
        if presentation == nil {
            presentation = TeleprompterPresentation(id: UUID(), script: script, autoStartPiP: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.engine.pip.bringHostViewToFront()
        }
    }

    // MARK: - 悬浮控制

    /// 用户在 App 内点“停止悬浮”
    func stopPiP() {
        engine.pip.stop()
        if presentation == nil { engine.stop() }
    }

    private func handlePiPClosedBySystem() {
        if presentation == nil { engine.stop() }
    }

    func showToast(_ message: String) {
        toast = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            if self?.toast == message { self?.toast = nil }
        }
    }
}
