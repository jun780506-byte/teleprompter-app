import UIKit

// MARK: - 竖屏锁定（拍摄页用）
//
// App 其他页面允许横竖屏；拍摄页为了保证成片方向正确（相机管线固定输出竖屏 9:16 帧），
// 进入时锁定竖屏、离开时恢复。配合 TeleprompterAppApp 里的 AppDelegate
// application(_:supportedInterfaceOrientationsFor:) 生效。

enum OrientationLock {
    static var isLockedToPortrait = false

    static func lockToPortrait(_ lock: Bool) {
        isLockedToPortrait = lock
        let mask: UIInterfaceOrientationMask = lock ? .portrait : .allButUpsideDown
        DispatchQueue.main.async {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            for scene in scenes {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask), errorHandler: nil)
                scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }
}
