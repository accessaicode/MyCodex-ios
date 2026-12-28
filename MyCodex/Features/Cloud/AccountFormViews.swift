import UIKit

/// Building blocks shared by the account pages: a scrolling column that stays above the
/// keyboard, buttons that wrap at the largest text sizes and labelled text fields.
@MainActor
enum AccountUI {
    enum ButtonStyle { case primary, secondary, plain, destructive }

    static func button(_ title: String, style: ButtonStyle = .secondary, identifier: String,
                       action: @escaping @MainActor () -> Void) -> UIButton {
        var config: UIButton.Configuration
        switch style {
        case .primary: config = .accentFilled()
        case .secondary: config = .bordered()
        case .plain: config = .plain()
        case .destructive: config = .bordered(); config.baseForegroundColor = AppColors.error
        }
        config.title = title
        config.titleLineBreakMode = .byWordWrapping
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.accessibilityIdentifier = identifier
        return button
    }

    /// Changes a button title without a cross-fade, so a ticking countdown does not flicker.
    static func setTitle(_ title: String, of button: UIButton) {
        guard button.configuration?.title != title else { return }
        UIView.performWithoutAnimation {
            button.configuration?.title = title
            button.layoutIfNeeded()
        }
    }

    static func textField(identifier: String) -> UITextField {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.smartInsertDeleteType = .no
        field.accessibilityIdentifier = identifier
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return field
    }

    /// A visible caption above the field. VoiceOver reads the caption as the field's label once.
    static func labelled(_ caption: String, _ field: UITextField) -> UIStackView {
        let label = NativeUI.label(caption, style: .subheadline)
        label.textColor = AppColors.mutedText
        label.isAccessibilityElement = false
        field.accessibilityLabel = caption
        let group = UIStackView(arrangedSubviews: [label, field])
        group.axis = .vertical
        group.spacing = 6
        return group
    }

    static func spinner() -> UIActivityIndicatorView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.hidesWhenStopped = true
        return spinner
    }

    static func statusLabel(identifier: String) -> UILabel {
        let label = NativeUI.label()
        label.accessibilityTraits = .staticText
        label.accessibilityIdentifier = identifier
        label.isHidden = true
        return label
    }

    /// Installs `scroll` with `stack` as its readable-width column, ending at the keyboard.
    static func install(_ scroll: UIScrollView, stack: UIStackView, in view: UIView) {
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.alwaysBounceVertical = true
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
        ])
    }

    static func scroll(_ scroll: UIScrollView, toShow view: UIView) {
        guard view.window != nil, !view.isHidden else { return }
        scroll.layoutIfNeeded()
        scroll.scrollRectToVisible(view.convert(view.bounds, to: scroll).insetBy(dx: 0, dy: -12),
                                   animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
