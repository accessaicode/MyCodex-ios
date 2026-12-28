import Foundation
import UIKit

/// Shown when the Keychain session cannot be read (for example before the first unlock).
/// Mirrors Android `MyCodexApp` "读取 MyCodex 账号": targets and drafts stay; the user can read
/// again or sign in again.
@MainActor
final class AccountUnavailableViewController: UIViewController {
    static let message = "暂时无法读取本机登录信息。解锁手机后可以重试，已保存的目标和草稿会保留。"

    let environment: AppEnvironment
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let spinner = AccountUI.spinner()
    private var reloadButton: UIButton?
    private var signInButton: UIButton?
    private var reloading = false

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(nibName: nil, bundle: nil)
        title = "读取 MyCodex 账号"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        AccountUI.install(scroll, stack: stack, in: view)
        let text = NativeUI.label(Self.message)
        text.accessibilityIdentifier = "account.unavailable.message"
        let reload = AccountUI.button("重新读取", style: .primary, identifier: "account.unavailable.reload") { [weak self] in
            self?.reload()
        }
        let signIn = AccountUI.button("重新登录", identifier: "account.unavailable.signIn") { [weak self] in self?.signIn() }
        reloadButton = reload
        signInButton = signIn
        [text, reload, signIn, spinner].forEach(stack.addArrangedSubview)
    }

    private func render() {
        reloadButton?.isEnabled = !reloading
        signInButton?.isEnabled = !reloading
        if reloading { spinner.startAnimating() } else { spinner.stopAnimating() }
    }

    /// Reads the Keychain again. On success the root switches pages by itself; otherwise this page
    /// stays and the reason is read out again so VoiceOver users know the attempt finished.
    private func reload() {
        guard !reloading else { return }
        reloading = true
        render()
        let environment = environment
        Task { [weak self] in
            await environment.start()
            guard let self else { return }
            self.reloading = false
            self.render()
            if environment.accountUnavailable {
                UIAccessibility.post(notification: .announcement, argument: Self.message)
            }
        }
    }

    private func signIn() {
        guard !reloading else { return }
        navigationController?.pushViewController(CloudAccountViewController(environment: environment, purpose: .login), animated: true)
    }
}
