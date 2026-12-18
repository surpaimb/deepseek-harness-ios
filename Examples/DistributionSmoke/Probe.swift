import Foundation
import UIKit

@main
@MainActor
final class StandaloneSDKProbeApp: UIResponder, UIApplicationDelegate {
}

@MainActor
final class StandaloneSDKProbeSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        let screen = UIViewController()
        screen.view.backgroundColor = .systemBackground
        let status = UILabel()
        status.text = "DSH ACP"
        status.translatesAutoresizingMaskIntoConstraints = false
        screen.view.addSubview(status)
        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: screen.view.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: screen.view.centerYAnchor),
        ])
        window.rootViewController = screen
        window.makeKeyAndVisible()
        self.window = window
        let phase = ProcessInfo.processInfo.environment["DSH_DISTRIBUTION_PHASE"]
            .flatMap(StandaloneACPProbe.Phase.init(rawValue:))
            ?? CommandLine.arguments.dropFirst().compactMap(StandaloneACPProbe.Phase.init(rawValue:)).first
        guard let phase else { return }
        Task { status.text = await StandaloneACPProbe.run(directory: .documentsDirectory, phase: phase) }
    }
}
