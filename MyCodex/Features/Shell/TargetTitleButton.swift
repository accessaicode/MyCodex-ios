import UIKit

/// Navigation title for work pages: the page title above the current target and a menu arrow.
/// Activating it opens the target switcher. Mirrors Android `MyCodexTopBar` with `onTarget`: on
/// pages below a tab root the title is the page heading, and a dynamic title may take two lines.
@MainActor
final class TargetTitleButton: UIButton {
    private let environment: AppEnvironment
    private let announcesTitle: Bool
    private var titleObservation: NSKeyValueObservation?
    private let pageLabel = UILabel()
    private let targetLabel = UILabel()
    private let stack = UIStackView()
    var pageTitle: String { didSet { if pageTitle != oldValue { refresh() } } }

    private static let maximumWidth: CGFloat = 260
    private static let insets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4)
    /// Bar text stops growing at the largest standard size, like system bars; beyond it a long
    /// press shows the large content viewer.
    private static let largestCategory = UIContentSizeCategory.extraExtraExtraLarge

    init(environment: AppEnvironment, pageTitle: String, announcesTitle: Bool) {
        self.environment = environment
        self.pageTitle = pageTitle
        self.announcesTitle = announcesTitle
        super.init(frame: .zero)
        pageLabel.numberOfLines = 2
        pageLabel.lineBreakMode = .byTruncatingTail
        pageLabel.textAlignment = .center
        pageLabel.textColor = .label
        targetLabel.numberOfLines = 1
        targetLabel.lineBreakMode = .byTruncatingMiddle
        targetLabel.textAlignment = .center
        // In a short bar the title gives up its second line before the target line is cut.
        targetLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        pageLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(pageLabel)
        stack.addArrangedSubview(targetLabel)
        addSubview(stack)
        let insets = Self.insets
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: insets.top),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -insets.bottom),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
        ])
        isPointerInteractionEnabled = true
        accessibilityIdentifier = "shell.target"
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (button: TargetTitleButton, _: UITraitCollection) in
            button.refresh()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .environmentChanged, object: environment)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    /// Keeps the page title in step with the page, for example after a conversation is renamed.
    func follow(_ controller: UIViewController) {
        titleObservation = controller.observe(\.title, options: [.new]) { [weak self] page, _ in
            MainActor.assumeIsolated {
                guard let self, let title = page.title, !title.isEmpty else { return }
                self.pageTitle = title
            }
        }
    }

    override var isHighlighted: Bool {
        didSet { stack.alpha = isHighlighted ? 0.5 : 1 }
    }

    override var intrinsicContentSize: CGSize {
        let insets = Self.insets
        let width = Self.maximumWidth - insets.leading - insets.trailing
        let fitting = CGSize(width: width, height: .greatestFiniteMagnitude)
        let title = pageLabel.sizeThatFits(fitting), target = targetLabel.sizeThatFits(fitting)
        let contentWidth = min(max(title.width, target.width), width).rounded(.up)
        let contentHeight = (min(title.height, ceil(pageLabel.font.lineHeight * 2)) + target.height).rounded(.up)
        return CGSize(width: contentWidth + insets.leading + insets.trailing, height: max(contentHeight + insets.top + insets.bottom, 44))
    }

    /// `name` followed by the symbol that says it opens a list. Only as an explicit template does
    /// the symbol take the text's colour; otherwise it is drawn black.
    private static func withMenuArrow(_ name: String, font: UIFont) -> NSAttributedString {
        let arrow = NSTextAttachment()
        arrow.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))?.withRenderingMode(.alwaysTemplate)
        let text = NSMutableAttributedString(string: name + " ")
        text.append(NSAttributedString(attachment: arrow))
        text.addAttributes([.font: font, .foregroundColor: UIColor.tintColor], range: NSRange(location: 0, length: text.length))
        return text
    }

    /// Like Android's top bar (`currentDevice`), the title keeps the committed target until a
    /// switch completes; a cancelled or failed switch never showed the other target here.
    var targetName: String? { environment.committedBinding?.displayName }

    @objc func refresh() {
        let category = min(traitCollection.preferredContentSizeCategory, Self.largestCategory)
        let traits = UITraitCollection(preferredContentSizeCategory: category == .unspecified ? .large : category)
        pageLabel.font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traits)
        targetLabel.font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        pageLabel.text = pageTitle
        let target = targetName
        let name = target ?? "选择目标"
        targetLabel.attributedText = Self.withMenuArrow(name, font: targetLabel.font)
        targetLabel.accessibilityLabel = name
        largeContentTitle = pageTitle + "\n" + name
        // What the title shows is the label; what it does is the hint, which VoiceOver reads after
        // a pause and which users can turn off.
        if let target {
            accessibilityLabel = announcesTitle ? "\(pageTitle)，\(target)" : "目标：\(target)"
            accessibilityHint = "切换目标"
        } else {
            accessibilityLabel = "选择目标"
            accessibilityHint = nil
        }
        // Android marks the title a heading on pages below a tab root once a target exists.
        accessibilityTraits = announcesTitle && target != nil ? [.button, .header] : .button
        // Back on Android cancels a running switch; here the title offers the same action.
        accessibilityCustomActions = environment.canCancelSwitch ? [
            UIAccessibilityCustomAction(name: "取消切换") { [weak self] _ in
                self?.environment.cancelSwitch()
                return true
            },
        ] : nil
        invalidateIntrinsicContentSize()
    }
}
