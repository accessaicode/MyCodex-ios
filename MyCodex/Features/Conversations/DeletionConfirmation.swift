import UIKit

extension UIViewController {
    /// Android's delete dialog for a project or session (`CodingWorkspaceListPage` /
    /// `CodingSessionListPage`): `title` ("删除工作区" or "删除会话"), "删除“名称”？", the checkbox
    /// "同时删除本地历史记录" (off each time) and 取消 / 删除. The host's `deleteLocalHistory` is the
    /// checkbox; neither choice deletes source files. 删除 is available only while `canConfirm`
    /// allows it; owners call `availabilityChanged()` on the dialog passed to `presented` when that
    /// changes, so a brief disconnect keeps the dialog open with 删除 disabled. `cancelled` runs
    /// once the dialog is gone without deleting (取消, escape, the dimmed area), so the owner can
    /// return VoiceOver to the row it was opened from; `action` runs once it is gone after 删除.
    func confirmRemoteDeletion(title: String, name: String, canConfirm: @escaping @MainActor () -> Bool = { true },
                               presented: (@MainActor (DeletionConfirmationController) -> Void)? = nil,
                               cancelled: (@MainActor () -> Void)? = nil,
                               action: @escaping @MainActor (Bool) -> Void) {
        let dialog = DeletionConfirmationController(title: title, name: name, canConfirm: canConfirm, action: action)
        dialog.cancelled = cancelled
        present(dialog, animated: true)
        if dialog.presentingViewController != nil { presented?(dialog) }
    }
}

/// A centred dialog like Android's `TitledAlertDialog`: title, question, the history switch row and
/// the 取消 / 删除 buttons. UIAlertController cannot hold a switch, so this is a small page shown
/// over the full screen. Its presentation container is modal for VoiceOver, so the page below is
/// out of reach while it is open; the escape gesture, Esc and the dimmed area cancel it.
@MainActor
final class DeletionConfirmationController: UIViewController {
    private let dialogTitle: String
    private let name: String
    private let canConfirm: @MainActor () -> Bool
    private let action: @MainActor (Bool) -> Void
    private let card = UIView()
    private let scroll = UIScrollView()
    private let titleLabel = NativeUI.label(style: .headline)
    private let messageLabel = NativeUI.label(style: .body)
    private let historyLabel = NativeUI.label("同时删除本地历史记录", style: .body)
    private let historyRow = UIStackView()
    private let buttons = UIStackView()
    private let buttonSpacer = UIView()
    let historySwitch = UISwitch()
    private(set) var cancelButton: UIButton!
    private(set) var deleteButton: UIButton!
    private var finished = false
    /// Runs after the dialog closed without deleting.
    var cancelled: (@MainActor () -> Void)?

    init(title: String, name: String, canConfirm: @escaping @MainActor () -> Bool, action: @escaping @MainActor (Bool) -> Void) {
        dialogTitle = title; self.name = name; self.canConfirm = canConfirm; self.action = action
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
        // Dark mode draws the card one level above the page, like system alerts.
        traitOverrides.userInterfaceLevel = .elevated
    }
    required init?(coder: NSCoder) { fatalError("Use init(title:name:canConfirm:action:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        view.accessibilityViewIsModal = true
        view.accessibilityIdentifier = "deletion.dialog"
        let dimmed = UITapGestureRecognizer(target: self, action: #selector(dimmedAreaTapped(_:)))
        dimmed.cancelsTouchesInView = false
        view.addGestureRecognizer(dimmed)

        titleLabel.text = dialogTitle
        titleLabel.accessibilityTraits.insert(.header)
        messageLabel.text = "删除“\(name)”？"

        // Android's checkbox row: the text toggles it too and VoiceOver reads one switch.
        historySwitch.isOn = false
        historySwitch.accessibilityLabel = "同时删除本地历史记录"
        historySwitch.accessibilityIdentifier = "deletion.history"
        historySwitch.setContentHuggingPriority(.required, for: .horizontal)
        historySwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        historyLabel.isAccessibilityElement = false
        historyLabel.isUserInteractionEnabled = true
        historyLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggleHistory)))
        historyRow.addArrangedSubview(historyLabel); historyRow.addArrangedSubview(historySwitch)
        historyRow.spacing = 12
        historyRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        cancelButton = dialogButton("取消", color: nil, identifier: "deletion.cancel") { [weak self] in self?.finish(confirmed: false) }
        deleteButton = dialogButton("删除", color: AppColors.error, identifier: "deletion.confirm") { [weak self] in self?.finish(confirmed: true) }
        // Android lists the dismiss button first, then the confirm button, at the dialog's end.
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [buttonSpacer, cancelButton!, deleteButton!] { buttons.addArrangedSubview(view) }
        buttons.spacing = 8

        let content = UIStackView(arrangedSubviews: [titleLabel, messageLabel, historyRow, buttons])
        content.axis = .vertical; content.spacing = 12
        content.setCustomSpacing(8, after: historyRow)
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 20, leading: 20, bottom: 12, trailing: 20)
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = false
        card.addSubview(scroll)
        card.backgroundColor = .systemBackground
        card.layer.cornerRadius = 20; card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let guide = view.safeAreaLayoutGuide
        let fitsContent = scroll.heightAnchor.constraint(equalTo: content.heightAnchor)
        fitsContent.priority = .defaultHigh
        let preferredWidth = card.widthAnchor.constraint(equalToConstant: 400)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 24),
            card.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: 24),
            preferredWidth,
            scroll.topAnchor.constraint(equalTo: card.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            fitsContent,
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: DeletionConfirmationController, _: UITraitCollection) in
            controller.arrange()
        }
        arrange()
        availabilityChanged()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isolateFromPageBelow()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isolateFromPageBelow()
        VoiceOverFocus.post(.screenChanged, titleLabel)
    }

    /// VoiceOver ignores only the siblings of a modal view. The page below is not a sibling of this
    /// view but of the presentation's container, so the container is marked modal as well.
    private func isolateFromPageBelow() {
        view.accessibilityViewIsModal = true
        presentationController?.containerView?.accessibilityViewIsModal = true
    }

    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(title: "取消", action: #selector(cancelFromKeyboard), input: UIKeyCommand.inputEscape)]
    }

    override func accessibilityPerformEscape() -> Bool { finish(confirmed: false); return true }

    /// The owner's availability changed (connection, another write running).
    func availabilityChanged() {
        guard isViewLoaded else { return }
        let available = canConfirm()
        deleteButton.isEnabled = available
        historySwitch.isEnabled = available
    }

    // MARK: Private

    /// Large text stacks the switch under its label and the buttons above each other, full width.
    private func arrange() {
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        historyRow.axis = large ? .vertical : .horizontal
        historyRow.alignment = large ? .leading : .center
        buttons.axis = large ? .vertical : .horizontal
        buttons.alignment = large ? .fill : .center
        // Side by side, the buttons sit at the trailing end like Android's dialog actions.
        buttonSpacer.isHidden = large
    }

    private func dialogButton(_ title: String, color: UIColor?, identifier: String, action: @escaping @MainActor () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.titleAlignment = .center
        if let color { configuration.baseForegroundColor = color }
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .body)
            return attributes
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityIdentifier = identifier
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return button
    }

    @objc private func toggleHistory() {
        guard historySwitch.isEnabled else { return }
        historySwitch.setOn(!historySwitch.isOn, animated: true)
        historySwitch.sendActions(for: .valueChanged)
    }

    @objc private func dimmedAreaTapped(_ gesture: UITapGestureRecognizer) {
        handleTap(at: gesture.location(in: view))
    }

    /// A tap at `point` (in the dialog's view): outside the card it cancels, like tapping outside
    /// Android's dialog.
    func handleTap(at point: CGPoint) {
        guard !card.frame.contains(point) else { return }
        finish(confirmed: false)
    }

    @objc private func cancelFromKeyboard() { finish(confirmed: false) }

    /// Closes the dialog; a confirmed deletion runs after it is gone, so its progress announcement
    /// is not lost in the dismissal.
    private func finish(confirmed: Bool) {
        guard !finished else { return }
        if confirmed { guard canConfirm() else { availabilityChanged(); return } }
        finished = true
        let deleteHistory = historySwitch.isOn, action = action, cancelled = cancelled
        dismiss(animated: true) { if confirmed { action(deleteHistory) } else { cancelled?() } }
    }
}
