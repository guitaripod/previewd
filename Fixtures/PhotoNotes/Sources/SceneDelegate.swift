import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let arguments = CommandLine.arguments
        let flawed = arguments.contains("--flawed")
        let root: UIViewController
        if screenName(in: arguments) == "settings" {
            root = SettingsViewController()
        } else {
            root = NotesViewController(flawed: flawed)
        }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UINavigationController(rootViewController: root)
        window.makeKeyAndVisible()
        self.window = window
    }

    private func screenName(in arguments: [String]) -> String {
        guard let index = arguments.firstIndex(of: "--screen"), index + 1 < arguments.count else {
            return "notes"
        }
        return arguments[index + 1]
    }
}
