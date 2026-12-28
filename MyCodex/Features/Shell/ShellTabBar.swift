import UIKit

/// A tab's navigation. Like Android, which shows its bottom navigation only on the main screen,
/// every page above a tab's root hides the bottom tabs; `onStackChange` tells the shell whenever
/// the stack changes, including at the start and end of an interactive swipe back.
final class ShellNavigationController: UINavigationController {
    var onStackChange: ((ShellNavigationController, Bool) -> Void)?
    /// Before iOS 26 the system tab bar stays and hides itself for pushed pages; from iOS 26 the
    /// shell draws its own tabs and the system bar stays hidden.
    var hidesSystemTabBarOnPush = true

    /// Whether the tab's root page is on top, i.e. the bottom tabs belong on screen.
    var showsRoot: Bool { viewControllers.count <= 1 }

    /// The bottom inset the tab's root page keeps above the drawn tabs. It is applied once the
    /// root's view exists, so setting it never loads a tab's page before the tab is first shown.
    var rootBottomInset: CGFloat = 0 { didSet { applyRootInset() } }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyRootInset()
    }

    private func applyRootInset() {
        guard let root = viewControllers.first, root.isViewLoaded, root.additionalSafeAreaInsets.bottom != rootBottomInset else { return }
        root.additionalSafeAreaInsets.bottom = rootBottomInset
    }

    override func pushViewController(_ viewController: UIViewController, animated: Bool) {
        if hidesSystemTabBarOnPush, !viewControllers.isEmpty { viewController.hidesBottomBarWhenPushed = true }
        super.pushViewController(viewController, animated: animated)
        stackChanged(animated)
    }

    override func setViewControllers(_ viewControllers: [UIViewController], animated: Bool) {
        if hidesSystemTabBarOnPush { for controller in viewControllers.dropFirst() { controller.hidesBottomBarWhenPushed = true } }
        super.setViewControllers(viewControllers, animated: animated)
        stackChanged(animated)
    }

    override func popViewController(animated: Bool) -> UIViewController? {
        defer { stackChanged(animated) }
        return super.popViewController(animated: animated)
    }

    override func popToViewController(_ viewController: UIViewController, animated: Bool) -> [UIViewController]? {
        defer { stackChanged(animated) }
        return super.popToViewController(viewController, animated: animated)
    }

    override func popToRootViewController(animated: Bool) -> [UIViewController]? {
        defer { stackChanged(animated) }
        return super.popToRootViewController(animated: animated)
    }

    /// Reports the new stack now, again if an interactive swipe back is cancelled, and once the
    /// transition has finished — then once more on the next turn of the run loop, after UIKit has
    /// put back the page of a cancelled swipe — so the tabs always end up matching the page on screen.
    private func stackChanged(_ animated: Bool) {
        onStackChange?(self, animated)
        guard let coordinator = transitionCoordinator else { return }
        coordinator.notifyWhenInteractionChanges { [weak self] context in
            guard let self, context.isCancelled else { return }
            self.onStackChange?(self, true)
        }
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.onStackChange?(self, false)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onStackChange?(self, false)
            }
        }
    }
}

/// The bottom tabs from iOS 26 on. The system tab bar there floats as a capsule that only spans
/// its items: with three tabs it leaves empty space at both ends, and VoiceOver can land on that
/// space. Android's bottom navigation spans the width with equal items, so the shell draws the
/// same: a full-width bar whose container carries the tab bar trait, so VoiceOver announces each
/// item as a tab with its position (“编程，已选定，标签，1/3”). As on Android, the selected tab
/// is shown by an indicator behind its symbol, a filled symbol and a heavier title, not by
/// colour alone.
@MainActor
final class ShellTabBar: UIView {
    struct Item {
        let title: String
        let systemImage: String
        let selectedSystemImage: String
        let identifier: String
    }

    /// The bar's least height above the bottom safe area, as the system tab bar; larger text
    /// makes it taller.
    static let contentHeight: CGFloat = 49

    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex = 0
    private let items: [ShellTabItem]

    init(items: [Item]) {
        self.items = items.map(ShellTabItem.init)
        super.init(frame: .zero)
        backgroundColor = .clear
        let background = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        let separator = UIView()
        separator.backgroundColor = .separator
        let stack = UIStackView(arrangedSubviews: self.items)
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        for view in [background, separator, stack] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // At its least height unless larger text needs more.
        let compact = stack.heightAnchor.constraint(equalToConstant: Self.contentHeight)
        compact.priority = .fittingSizeLevel
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor), background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor), background.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor), separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor), separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            stack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.contentHeight),
            compact,
            stack.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
        ])
        for (index, item) in self.items.enumerated() {
            item.addAction(UIAction { [weak self] _ in self?.onSelect?(index) }, for: .touchUpInside)
        }
        addInteraction(UILargeContentViewerInteraction())
        // The container is not an element itself; its trait makes VoiceOver treat the tab
        // elements inside it as tabs with their positions. (Listing them in
        // `accessibilityElements` instead breaks hit testing of the tabs.)
        isAccessibilityElement = false
        accessibilityTraits = .tabBar
        accessibilityLabel = "标签页栏"
        shouldGroupAccessibilityChildren = true
        select(0)
    }
    required init?(coder: NSCoder) { fatalError("Use init(items:)") }

    func select(_ index: Int) {
        selectedIndex = index
        for (position, item) in items.enumerated() { item.isSelected = position == index }
    }

    /// Whether VoiceOver's focus is on one of the tabs.
    var hasVoiceOverFocus: Bool {
        guard let focused = UIAccessibility.focusedElement(using: .notificationVoiceOver) as? UIView else { return false }
        return items.contains { $0.element === focused }
    }
}

/// One tab: its symbol (on an indicator when selected) over its title, both following Dynamic
/// Type. The title is the tab's accessibility element (a button, selected when current) and spans
/// the whole tab, so VoiceOver focus, activation and accessibility audits all refer to the tab
/// itself. With very large text a long press also shows the tab in the large content viewer.
@MainActor
private final class ShellTabItem: UIControl {
    private let item: ShellTabBar.Item
    private let indicator = PillView()
    private let icon = UIImageView()
    private let title = ShellTabTitle()
    /// The tab's accessibility element: its title, standing for the whole tab.
    var element: UIView { title }

    init(_ item: ShellTabBar.Item) {
        self.item = item
        super.init(frame: .zero)
        icon.contentMode = .scaleAspectFit
        icon.adjustsImageSizeForAccessibilityContentSizeCategory = true
        icon.setContentHuggingPriority(.required, for: .vertical)
        icon.setContentCompressionResistancePriority(.required, for: .vertical)
        // Android's selected-tab pill behind the symbol.
        indicator.isUserInteractionEnabled = false
        let symbol = UIView()
        symbol.isUserInteractionEnabled = false
        for view in [indicator, icon] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            symbol.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: symbol.centerXAnchor), icon.centerYAnchor.constraint(equalTo: symbol.centerYAnchor),
            indicator.leadingAnchor.constraint(equalTo: symbol.leadingAnchor), indicator.trailingAnchor.constraint(equalTo: symbol.trailingAnchor),
            indicator.topAnchor.constraint(equalTo: symbol.topAnchor), indicator.bottomAnchor.constraint(equalTo: symbol.bottomAnchor),
            symbol.widthAnchor.constraint(equalTo: icon.widthAnchor, constant: 24),
            symbol.heightAnchor.constraint(equalTo: icon.heightAnchor, constant: 6),
        ])
        title.text = item.title
        title.adjustsFontForContentSizeCategory = true
        title.textAlignment = .center
        title.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [symbol, title])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 1
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -1),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
        ])
        isAccessibilityElement = false
        title.tab = self
        title.isAccessibilityElement = true
        title.accessibilityLabel = item.title
        title.accessibilityIdentifier = item.identifier
        showsLargeContentViewer = true
        largeContentTitle = item.title
        scalesLargeContentImage = true
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError("Use init(_:)") }

    override var isSelected: Bool { didSet { updateAppearance() } }
    override var isHighlighted: Bool { didSet { alpha = isHighlighted ? 0.5 : 1 } }

    /// Touching anywhere in the tab finds its title element, which stands for the whole tab.
    /// (The drawn tabs are used from iOS 26, so the iOS 18 API is always present.)
    @available(iOS 18.0, *)
    override func accessibilityHitTest(_ point: CGPoint, event: UIEvent?) -> Any? {
        bounds.contains(point) ? title : nil
    }

    /// The indicator behind the selected symbol (Android's `primaryContainer` pill).
    /// Stronger when the user asks for increased contrast.
    private static let indicatorColor = UIColor { traits in
        let strong = traits.accessibilityContrast == .high
        let alpha = traits.userInterfaceStyle == .dark ? (strong ? 0.42 : 0.24) : (strong ? 0.30 : 0.14)
        return AppColors.accent.resolvedColor(with: traits).withAlphaComponent(alpha)
    }

    private func updateAppearance() {
        let color: UIColor = isSelected ? AppColors.accent : AppColors.mutedText
        let image = UIImage(systemName: isSelected ? item.selectedSystemImage : item.systemImage,
                            withConfiguration: UIImage.SymbolConfiguration(textStyle: .title3))
        icon.image = image
        icon.tintColor = color
        indicator.backgroundColor = isSelected ? Self.indicatorColor : .clear
        title.textColor = color
        title.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 10, weight: isSelected ? .semibold : .medium))
        title.accessibilityTraits = isSelected ? [.button, .selected] : .button
        largeContentImage = image
    }
}

/// A capsule: rounds itself to its own height whenever it is laid out.
private final class PillView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        layer.cornerCurve = .continuous
    }
}

/// A tab's title acting as the whole tab for assistive technologies.
@MainActor
private final class ShellTabTitle: UILabel {
    weak var tab: UIControl?

    override var accessibilityFrame: CGRect {
        get { tab.map { UIAccessibility.convertToScreenCoordinates($0.bounds, in: $0) } ?? super.accessibilityFrame }
        set { super.accessibilityFrame = newValue }
    }

    override func accessibilityActivate() -> Bool {
        guard let tab else { return false }
        tab.sendActions(for: .touchUpInside)
        return true
    }
}
