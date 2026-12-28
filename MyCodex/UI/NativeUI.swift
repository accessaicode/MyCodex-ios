import UIKit

@MainActor
enum NativeUI {
    static func label(_ text: String = "", style: UIFont.TextStyle = .body) -> UILabel {
        let label = UILabel()
        label.text = text; label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true; label.numberOfLines = 0
        return label
    }
    static func button(_ title: String, symbol: String? = nil, action: @escaping @MainActor () -> Void) -> UIButton {
        var config = UIButton.Configuration.bordered()
        config.title = title
        if let symbol { config.image = UIImage(systemName: symbol); config.imagePadding = 8 }
        config.titleLineBreakMode = .byWordWrapping
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return button
    }
    /// The system's own section title grey falls short of 4.5:1 on the grouped background.
    static func readableSectionTitle(_ header: UIView) {
        (header as? UITableViewHeaderFooterView)?.textLabel?.textColor = AppColors.mutedText
    }
}

extension UIViewController {
    func showError(_ error: any Error) {
        showMessage(title: "操作未完成", message: error.localizedDescription)
    }
    func showMessage(title: String, message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .default))
        present(alert, animated: true)
    }
    func confirm(title: String, message: String, destructive: Bool = false, cancelled: (@MainActor () -> Void)? = nil,
                 action: @escaping @MainActor () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in cancelled?() })
        alert.addAction(UIAlertAction(title: "确认", style: destructive ? .destructive : .default) { _ in action() })
        present(alert, animated: true)
    }
    /// A one-field prompt whose `confirmTitle` button is enabled only for non-blank text while
    /// `canConfirm` allows it (Android disables "确定" for a blank title). `action` gets the trimmed text.
    func askText(title: String, initial: String = "", fieldLabel: String? = nil, confirmTitle: String = "确认",
                 canConfirm: @escaping @MainActor () -> Bool = { true },
                 presented: (@MainActor (UIAlertController) -> Void)? = nil,
                 action: @escaping @MainActor (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        let confirm = UIAlertAction(title: confirmTitle, style: .default) { [weak alert] _ in
            guard canConfirm(), let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            action(text)
        }
        let update: @MainActor (String?) -> Void = { [weak confirm] text in
            confirm?.isEnabled = canConfirm() && text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        alert.addTextField { field in
            field.text = initial; field.clearButtonMode = .whileEditing; field.autocorrectionType = .no
            field.placeholder = fieldLabel; field.accessibilityLabel = fieldLabel
            field.addAction(UIAction { [weak field] _ in update(field?.text) }, for: .editingChanged)
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(confirm)
        alert.preferredAction = confirm
        update(initial)
        present(alert, animated: true)
        if alert.presentingViewController != nil { presented?(alert) }
    }
}

/// Diffable data sources answer section titles themselves; this one names its sections by identifier.
@MainActor
final class TitledDataSource<Section: Hashable & Sendable, Item: Hashable & Sendable>: UITableViewDiffableDataSource<Section, Item> {
    var title: ((Section) -> String?)?
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sectionIdentifier(for: section).flatMap { title?($0) }
    }
}

extension UITableViewController {
    /// Shows an empty-list message below the rows. A table controller's content-unavailable view
    /// is not reachable by VoiceOver, so the message is an accessible footer instead.
    func setEmptyMessage(_ text: String?, retry: (@MainActor () -> Void)? = nil) {
        guard let text else {
            if tableView.tableFooterView?.accessibilityIdentifier == "list.empty" { tableView.tableFooterView = nil }
            return
        }
        // The same message keeps its view, so VoiceOver focus on it survives connection changes.
        if let footer = tableView.tableFooterView, footer.accessibilityIdentifier == "list.empty",
           (footer.viewWithTag(Self.emptyLabelTag) as? UILabel)?.text == text,
           (footer.viewWithTag(Self.emptyRetryTag) != nil) == (retry != nil) {
            resizeEmptyMessage()
            return
        }
        let label = NativeUI.label(text, style: .body)
        label.textColor = AppColors.mutedText
        label.textAlignment = .center
        label.accessibilityIdentifier = "list.empty.text"
        label.tag = Self.emptyLabelTag
        let footer = UIView()
        footer.accessibilityIdentifier = "list.empty"
        let stack = UIStackView(arrangedSubviews: [label])
        stack.axis = .vertical; stack.spacing = 12; stack.alignment = .center
        if let retry { let button = NativeUI.button("重试", action: retry); button.tag = Self.emptyRetryTag; stack.addArrangedSubview(button) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: footer.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: footer.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: footer.layoutMarginsGuide.trailingAnchor),
        ])
        footer.frame = CGRect(x: 0, y: 0, width: max(tableView.bounds.width, 1), height: 64)
        tableView.tableFooterView = footer
        resizeEmptyMessage()
    }

    /// Fits the empty-list footer to the current width and text size. Call from
    /// `viewDidLayoutSubviews` so rotation and Dynamic Type changes never clip it.
    func resizeEmptyMessage() {
        guard let footer = tableView.tableFooterView, footer.accessibilityIdentifier == "list.empty" else { return }
        let width = tableView.bounds.width > 0 ? tableView.bounds.width : view.bounds.width
        let size = footer.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                  withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let height = max(size.height, 64)
        guard abs(footer.frame.width - width) > 0.5 || abs(footer.frame.height - height) > 0.5 else { return }
        footer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        tableView.tableFooterView = footer
    }
    private static var emptyLabelTag: Int { 0x4D43_4531 }
    private static var emptyRetryTag: Int { 0x4D43_4532 }
}
