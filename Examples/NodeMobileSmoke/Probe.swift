import Foundation
import UIKit

@main
@MainActor
final class ProbeApp: UIResponder, UIApplicationDelegate {}

@MainActor
final class ProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene,
              let script = Bundle.main.path(forResource: "probe", ofType: "cjs") else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        let report = URL.documentsDirectory.appendingPathComponent("result.json").path
        let thread = Thread {
            let parts = ["node", script, report].map { Array($0.utf8CString) }
            var bytes = parts.flatMap { $0 }
            bytes.withUnsafeMutableBufferPointer { storage in
                var cursor = storage.baseAddress!
                var argv = [UnsafeMutablePointer<CChar>?]()
                for part in parts {
                    argv.append(cursor)
                    cursor = cursor.advanced(by: part.count)
                }
                argv.append(nil)
                argv.withUnsafeMutableBufferPointer { ptr in
                    _ = node_start(Int32(parts.count), ptr.baseAddress!)
                }
            }
        }
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
    }
}
