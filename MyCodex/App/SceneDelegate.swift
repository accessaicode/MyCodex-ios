import UIKit

@MainActor
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var environment: AppEnvironment?
    private var privacyCover: UIView?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") {
            Task { [weak self] in
                do { let environment = try await UIHarness.environment(); self?.install(scene: scene, environment: environment, options: options) }
                catch { assertionFailure("Unable to compose isolated UI fixtures") }
            }
            return
        }
        #endif
        Self.forgetPreviousInstallation()
        let environment = AppEnvironment()
        // The unit-test host must never ask for permission or register a simulator token.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            PushNotifications.shared.attach(environment)
        }
        install(scene: scene, environment: environment, options: options)
    }
    /// Keychain items outlive an uninstall on iOS, unlike Android app data. A fresh installation
    /// must not resume the previous one's Cloud session or targets. The device identity stays, so
    /// Cloud recognises this phone again after sign-in.
    private static func forgetPreviousInstallation() {
        let marker = "mycodex.installation.v2"
        guard !UserDefaults.standard.bool(forKey: marker) else { return }
        let store = KeychainSecretStore()
        var unavailable = false
        for account in [CloudSessionStore.account, DeviceRegistry.account, CloudClient.pinAccount] {
            do { try store.remove(account: account) }
            catch PersistenceError.temporarilyUnavailable { unavailable = true }
            catch { /* An item that cannot be removed is overwritten by the next sign-in. */ }
        }
        // A locked Keychain is retried on the next launch; otherwise the check runs once, so a
        // session created after this launch is never removed later.
        if !unavailable { UserDefaults.standard.set(true, forKey: marker) }
    }

    private func install(scene: UIWindowScene, environment: AppEnvironment, options: UIScene.ConnectionOptions) {
        let window = UIWindow(windowScene: scene)
        window.rootViewController = RootViewController(environment: environment)
        environment.preferences.apply(to: window)
        window.makeKeyAndVisible()
        self.window = window; self.environment = environment
        // Launched by a tapped notification, which may be delivered only after the targets are read.
        if options.notificationResponse != nil { environment.withdrawWake() }
        Task { await environment.start() }
    }
    func sceneWillResignActive(_ scene: UIScene) {
        guard let window, privacyCover == nil else { return }
        let cover = UIView(frame: window.bounds); cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]; cover.backgroundColor = .systemBackground
        let label = NativeUI.label("MyCodex", style: .title1); label.translatesAutoresizingMaskIntoConstraints = false; cover.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: cover.centerXAnchor), label.centerYAnchor.constraint(equalTo: cover.centerYAnchor)])
        window.addSubview(cover); privacyCover = cover
    }
    func sceneDidBecomeActive(_ scene: UIScene) { privacyCover?.removeFromSuperview(); privacyCover = nil }
    func sceneDidEnterBackground(_ scene: UIScene) {
        environment?.enterBackground()
        Task { await Diagnostics.shared.record(stage: .lifecycle, outcome: .cancelled) }
    }
    func sceneWillEnterForeground(_ scene: UIScene) {
        environment?.enterForeground()
        PushNotifications.shared.deliverPending()
        // Notifications may have been turned on or off in Settings meanwhile.
        if PushNotifications.shared.isAttached(to: environment) { Task { await PushNotifications.shared.activate() } }
        Task { await Diagnostics.shared.record(stage: .lifecycle, outcome: .started) }
    }
}
