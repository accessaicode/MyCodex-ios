import UIKit

/// A computer asks to pair with this phone. Mirrors the Android invitation dialog in
/// `MyCodexApp`; a sheet is used instead of an alert so the error can appear in place and
/// both choices stay disabled while the answer is being sent. Closing the sheet defers the
/// request without answering it.
@MainActor
final class ComputerInvitationViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private(set) var peer: CloudPeer
    private let onRespond: @MainActor (CloudPeer, Bool) -> Void
    private let onDefer: @MainActor (CloudPeer) -> Void
    private let messageLabel = UILabel()
    private let errorLabel = UILabel()
    private let allowButton = UIButton(configuration: .accentFilled())
    private let rejectButton = UIButton(configuration: .gray())
    private var closeItem: UIBarButtonItem?
    private(set) var busy = false

    /// The navigation sheet to present; its root is the returned invitation controller.
    static func sheet(peer: CloudPeer, onRespond: @escaping @MainActor (CloudPeer, Bool) -> Void,
                      onDefer: @escaping @MainActor (CloudPeer) -> Void) -> (UINavigationController, ComputerInvitationViewController) {
        let controller = ComputerInvitationViewController(peer: peer, onRespond: onRespond, onDefer: onDefer)
        let navigation = UINavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = [.medium(), .large()]
        navigation.sheetPresentationController?.prefersGrabberVisible = true
        navigation.presentationController?.delegate = controller
        return (navigation, controller)
    }

    private init(peer: CloudPeer, onRespond: @escaping @MainActor (CloudPeer, Bool) -> Void,
                 onDefer: @escaping @MainActor (CloudPeer) -> Void) {
        self.peer = peer
        self.onRespond = onRespond
        self.onDefer = onDefer
        super.init(nibName: nil, bundle: nil)
        title = "电脑请求连接"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let close = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in self?.deferAndClose() })
        close.accessibilityIdentifier = "invitation.close"
        navigationItem.leftBarButtonItem = close
        closeItem = close

        for label in [messageLabel, errorLabel] {
            label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
        }
        messageLabel.textColor = .label
        messageLabel.accessibilityIdentifier = "invitation.message"
        errorLabel.textColor = AppColors.error
        errorLabel.accessibilityIdentifier = "invitation.error"
        errorLabel.isHidden = true

        allowButton.configuration?.title = "同意连接"
        allowButton.accessibilityIdentifier = "invitation.allow"
        allowButton.addAction(UIAction { [weak self] _ in self?.respond(true) }, for: .primaryActionTriggered)
        rejectButton.configuration?.title = "拒绝连接"
        rejectButton.accessibilityIdentifier = "invitation.reject"
        rejectButton.addAction(UIAction { [weak self] _ in self?.respond(false) }, for: .primaryActionTriggered)
        for button in [allowButton, rejectButton] {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }

        let stack = UIStackView(arrangedSubviews: [messageLabel, errorLabel, allowButton, rejectButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.setCustomSpacing(20, after: errorLabel)
        stack.setCustomSpacing(20, after: messageLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        scroll.addSubview(stack)
        view.addSubview(scroll)
        let guide = scroll.contentLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
        ])
        refresh()
    }

    /// The same request with newer details, for example after its legacy access changed.
    func update(peer: CloudPeer) {
        guard peer != self.peer else { return }
        self.peer = peer
        refresh()
    }

    func setBusy(_ busy: Bool) {
        self.busy = busy
        refresh()
    }

    /// Shows a failed answer in the sheet and reads it once.
    func showError(_ text: String) {
        loadViewIfNeeded()
        errorLabel.text = text
        errorLabel.isHidden = text.isEmpty
        if !text.isEmpty, viewIfLoaded?.window != nil {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }

    private func refresh() {
        guard isViewLoaded else { return }
        messageLabel.text = peer.label + " 请求与这台手机整机配对。配对后可访问该电脑共享的所有目标。"
            + (peer.hasLegacyAccess ? "拒绝会同时撤销之前的目标权限。" : "")
        allowButton.isEnabled = !busy
        rejectButton.isEnabled = !busy
        closeItem?.isEnabled = !busy
        navigationController?.isModalInPresentation = busy
    }

    private func respond(_ allow: Bool) {
        guard !busy else { return }
        onRespond(peer, allow)
    }

    private func deferAndClose() {
        guard !busy else { return }
        onDefer(peer)
        presentingViewController?.dismiss(animated: true)
    }

    override func accessibilityPerformEscape() -> Bool {
        deferAndClose()
        return true
    }

    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { !busy }

    /// Swiping the sheet away defers the request, like dismissing the Android dialog.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        onDefer(peer)
    }
}
