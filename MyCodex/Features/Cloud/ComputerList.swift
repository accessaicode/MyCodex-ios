import UIKit

/// One row of the computer pages. Display fields only; the row's action is kept separately so
/// a poll that returns the same directory leaves the cell (and VoiceOver focus) untouched.
struct ComputerRow: Equatable {
    enum Kind: Equatable {
        /// Plain text, or secondary text for hints.
        case text, hint
        /// Indeterminate progress. Status text next to it carries the meaning for VoiceOver.
        case progress
        /// A tinted action, a destructive action, or a list choice with an optional detail line.
        case action, destructive, choice
    }

    let id: String
    var kind: Kind
    var title: String = ""
    var subtitle: String?
    var accessibilityLabel: String?
    var enabled = true
    /// The chosen item of a choice list: the system checkmark and "已选定" trait, as in iOS Settings.
    var selected = false

    var isButton: Bool { kind == .action || kind == .destructive || kind == .choice }
}

struct ComputerSection: Equatable {
    let id: String
    var heading: String?
    var rows: [ComputerRow]

    /// Diffable lists need every section and row ID once. Cloud may repeat an entry, so later
    /// repeats are dropped instead of crashing the list.
    static func unique(_ sections: [ComputerSection]) -> [ComputerSection] {
        var sectionIDs = Set<String>(), rowIDs = Set<String>()
        return sections.compactMap { section in
            guard sectionIDs.insert(section.id).inserted else { return nil }
            var copy = section
            copy.rows = section.rows.filter { rowIDs.insert($0.id).inserted }
            return copy
        }
    }
}

extension Array {
    /// The first element for each key, in order.
    func uniqued<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { seen.insert(key($0)).inserted }
    }
}

/// Inset grouped list shared by My Computers and the target switcher. `render` applies only
/// structural changes and reconfigures rows whose text or state changed, so four-second polling
/// does not reload cells or move VoiceOver focus.
@MainActor
class ComputerListViewController: UITableViewController {
    private var sections: [ComputerSection] = []
    private var rows: [String: ComputerRow] = [:]
    private var actions: [String: @MainActor () -> Void] = [:]
    private var source: UITableViewDiffableDataSource<String, String>!

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        tableView.sectionHeaderHeight = UITableView.automaticDimension
        tableView.estimatedSectionHeaderHeight = 36
        tableView.cellLayoutMarginsFollowReadableWidth = true
        tableView.allowsSelection = false
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "computer.text")
        tableView.register(ComputerButtonCell.self, forCellReuseIdentifier: ComputerButtonCell.reuse)
        tableView.register(ComputerProgressCell.self, forCellReuseIdentifier: ComputerProgressCell.reuse)
        tableView.register(ComputerHeaderView.self, forHeaderFooterViewReuseIdentifier: ComputerHeaderView.reuse)
        source = UITableViewDiffableDataSource(tableView: tableView) { [weak self] table, path, id in
            guard let self, let row = self.rows[id] else { return UITableViewCell() }
            return self.cell(for: row, in: table, at: path)
        }
    }

    private func cell(for row: ComputerRow, in table: UITableView, at path: IndexPath) -> UITableViewCell {
        switch row.kind {
        case .progress:
            let cell = table.dequeueReusableCell(withIdentifier: ComputerProgressCell.reuse, for: path) as! ComputerProgressCell
            cell.start()
            return cell
        case .text, .hint:
            let cell = table.dequeueReusableCell(withIdentifier: "computer.text", for: path)
            var content = cell.defaultContentConfiguration()
            content.text = row.title
            content.textProperties.numberOfLines = 0
            content.textProperties.color = row.kind == .hint ? AppColors.mutedText : .label
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            cell.accessibilityIdentifier = "computers." + row.id
            return cell
        case .action, .destructive, .choice:
            let cell = table.dequeueReusableCell(withIdentifier: ComputerButtonCell.reuse, for: path) as! ComputerButtonCell
            cell.configure(row)
            let id = row.id
            cell.onTap = { [weak self] in self?.actions[id]?() }
            return cell
        }
    }

    /// Shows `next`, touching only rows and headings that changed.
    func render(_ proposed: [ComputerSection], actions: [String: @MainActor () -> Void]) {
        loadViewIfNeeded()
        let next = ComputerSection.unique(proposed)
        self.actions = actions
        let previousRows = rows
        let previousHeadings = Dictionary(sections.map { ($0.id, $0.heading ?? "") }, uniquingKeysWith: { first, _ in first })
        sections = next
        rows = Dictionary(next.flatMap(\.rows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var snapshot = NSDiffableDataSourceSnapshot<String, String>()
        for section in next {
            snapshot.appendSections([section.id])
            snapshot.appendItems(section.rows.map(\.id), toSection: section.id)
        }
        let current = source.snapshot()
        let structural = current.sectionIdentifiers != snapshot.sectionIdentifiers
            || snapshot.sectionIdentifiers.contains { current.itemIdentifiers(inSection: $0) != snapshot.itemIdentifiers(inSection: $0) }
        let changed = snapshot.itemIdentifiers.filter { id in
            guard let old = previousRows[id] else { return false }
            return old != rows[id] && current.indexOfItem(id) != nil
        }
        if structural || !changed.isEmpty {
            snapshot.reconfigureItems(changed)
            source.apply(snapshot, animatingDifferences: false)
        }

        var headingsChanged = false
        for (index, section) in next.enumerated() {
            guard let old = previousHeadings[section.id], old != (section.heading ?? "") else { continue }
            if let header = tableView.headerView(forSection: index) as? ComputerHeaderView {
                header.configure(section.heading ?? "")
                headingsChanged = true
            }
        }
        if headingsChanged { UIView.performWithoutAnimation { tableView.performBatchUpdates(nil) } }
    }

    /// The VoiceOver element of a visible row, after scrolling it into view.
    func accessibilityElement(forRow id: String) -> Any? {
        guard let path = source.indexPath(for: id) else { return nil }
        tableView.scrollToRow(at: path, at: .none, animated: false)
        tableView.layoutIfNeeded()
        guard let cell = tableView.cellForRow(at: path) else { return nil }
        return (cell as? ComputerButtonCell)?.button ?? cell
    }

    func scrollToSection(_ id: String) {
        guard let index = source.snapshot().indexOfSection(id),
              tableView.numberOfRows(inSection: index) > 0 else { return }
        tableView.scrollToRow(at: IndexPath(row: 0, section: index), at: .top, animated: true)
    }

    /// Reads `text` once without interrupting speech already in progress.
    func announce(_ text: String) {
        guard !text.isEmpty, viewIfLoaded?.window != nil else { return }
        UIAccessibility.post(notification: .announcement,
                             argument: NSAttributedString(string: text, attributes: [.accessibilitySpeechQueueAnnouncement: true]))
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let heading = sections[safe: section]?.heading else { return nil }
        let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: ComputerHeaderView.reuse) as? ComputerHeaderView
        header?.configure(heading)
        return header
    }
}

/// A row whose only content is a real button, so VoiceOver, Full Keyboard Access and the
/// disabled state all come from `UIButton`.
@MainActor
final class ComputerButtonCell: UITableViewCell {
    static let reuse = "computer.button"
    let button = UIButton(configuration: .plain())
    var onTap: (@MainActor () -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        button.translatesAutoresizingMaskIntoConstraints = false
        button.contentHorizontalAlignment = .leading
        contentView.addSubview(button)
        let bottom = button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        bottom.priority = .init(999)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            button.topAnchor.constraint(equalTo: contentView.topAnchor),
            bottom,
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        button.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .primaryActionTriggered)
        isAccessibilityElement = false
        accessibilityElements = [button]
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onTap = nil
    }

    func configure(_ row: ComputerRow) {
        var config = UIButton.Configuration.plain()
        config.title = row.title
        config.subtitle = row.subtitle
        config.titleAlignment = .leading
        config.titleLineBreakMode = .byWordWrapping
        config.subtitleLineBreakMode = .byWordWrapping
        config.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 0, bottom: 11, trailing: 0)
        config.titlePadding = 2
        let title: UIColor, detail: UIColor
        switch row.kind {
        case .destructive: title = row.enabled ? AppColors.error : .secondaryLabel; detail = .secondaryLabel
        case .choice: title = row.enabled ? .label : .secondaryLabel; detail = row.enabled ? .secondaryLabel : .tertiaryLabel
        default: title = row.enabled ? .tintColor : .secondaryLabel; detail = .secondaryLabel
        }
        config.baseForegroundColor = title
        config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.foregroundColor = detail
            return outgoing
        }
        button.configuration = config
        button.isEnabled = row.enabled
        button.accessibilityLabel = row.accessibilityLabel
        // The button is the cell's only accessibility element, so it carries the selected state.
        var traits: UIAccessibilityTraits = .button
        if !row.enabled { traits.insert(.notEnabled) }
        if row.selected { traits.insert(.selected) }
        button.accessibilityTraits = traits
        accessoryType = row.selected ? .checkmark : .none
        button.accessibilityIdentifier = "computers." + row.id
    }
}

@MainActor
final class ComputerProgressCell: UITableViewCell {
    static let reuse = "computer.progress"
    private let indicator = UIActivityIndicatorView(style: .medium)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        indicator.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(indicator)
        let height = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        height.priority = .init(999)
        NSLayoutConstraint.activate([
            indicator.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            indicator.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            height,
        ])
        // The status text beside the indicator states what is in progress.
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    func start() { indicator.startAnimating() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { indicator.startAnimating() }
    }
}

/// A computer name heading. Grouped headers keep the original case of the id suffix.
@MainActor
final class ComputerHeaderView: UITableViewHeaderFooterView {
    static let reuse = "computer.header"

    func configure(_ text: String) {
        var content = UIListContentConfiguration.groupedHeader()
        content.text = text
        content.textProperties.transform = .none
        content.textProperties.font = .preferredFont(forTextStyle: .headline)
        content.textProperties.color = .label
        content.textProperties.numberOfLines = 0
        contentConfiguration = content
        isAccessibilityElement = true
        accessibilityLabel = text
        accessibilityTraits = .header
    }
}
