import UIKit

/// Chooses between account loading, the unreadable-account page, sign-in and the main shell.
/// Mirrors Android `MyCodexApp`: without a session the app shows only the account forms.
@MainActor
final class RootViewController: UIViewController {
    enum Mode: Equatable { case loading, unavailable, signIn, main }
    let environment: AppEnvironment
    private let push: PushNotifications
    private(set) var mode: Mode?
    private var child: UIViewController?
    private var accountRevision: UInt64 = 0

    init(environment: AppEnvironment = AppEnvironment(), push: PushNotifications = .shared) {
        self.environment = environment; self.push = push; super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("Use init(environment:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: .environmentChanged, object: environment)
        update()
    }

    var mainShell: MainTabBarController? { child as? MainTabBarController }

    @objc private func update() {
        let next: Mode = !environment.accountLoaded ? .loading
            : environment.accountUnavailable ? .unavailable
            : environment.signedIn ? .main : .signIn
        // Pages, unfinished pairing actions and sheets belong to one account and device.
        guard next != mode || accountRevision != environment.accountRevision else { return }
        accountRevision = environment.accountRevision
        mode = next
        let controller: UIViewController
        switch next {
        case .loading:
            let loading = UIViewController()
            loading.view.backgroundColor = .systemBackground
            var config = UIContentUnavailableConfiguration.loading()
            config.text = "正在读取 MyCodex 账号"
            loading.contentUnavailableConfiguration = config
            controller = loading
        case .unavailable:
            controller = UINavigationController(rootViewController: AccountUnavailableViewController(environment: environment))
        case .signIn:
            controller = UINavigationController(rootViewController: CloudAccountViewController(environment: environment, purpose: .login))
        case .main:
            controller = MainTabBarController(environment: environment)
        }
        replace(with: controller)
        if next == .main { startPush() }
    }

    private func replace(with controller: UIViewController) {
        // Sheets and alerts belong to the page being replaced, for example the work menu, the
        // target switcher or an invitation when Cloud signs the account out.
        if presentedViewController != nil { dismiss(animated: false) }
        if let child {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
        child = controller
        setNeedsStatusBarAppearanceUpdate()
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    override var childForStatusBarStyle: UIViewController? { child }

    /// Push belongs to the signed-in shell: permission is asked when it first appears, and a
    /// tapped reminder opens like one from 任务提醒 (an invitation opens 我的电脑).
    private func startPush() {
        guard push.isAttached(to: environment) else { return }
        push.open = { [weak self] route in
            guard let shell = self?.mainShell, shell.isSettled else { return false }
            switch route {
            case .notice(let notice): shell.openNotice(notice)
            case .invitation: shell.open(.computers)
            }
            return true
        }
        push.isShowing = { [weak self] notice in self?.mainShell?.isShowingConversation(notice) == true }
        mainShell?.onSettled = { [push] in push.deliverPending() }
        // The shell may already have settled while it was added (targets read before it existed).
        push.deliverPending()
        Task { [push] in await push.activate() }
    }
}
