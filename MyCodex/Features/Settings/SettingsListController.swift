import UIKit

@MainActor
class SettingsListController: UITableViewController {
    struct Row {
        let id: String
        let title: String
        var detail: String = ""
        /// The current value, shown at the row's end like iOS Settings ("推理摘要 …… 跟随默认").
        /// A row has a value or a detail, not both.
        var value: String = ""
        var action: (@MainActor () -> Void)? = nil
        /// The row acts on this page ("刷新") instead of opening another: no arrow, and the title in
        /// the button colour, as in iOS Settings.
        var command = false
        /// A disabled row stays visible but cannot be chosen (Android `enabled = false`).
        var enabled: Bool = true
        /// A choice row: the system checkmark and selected trait show the choice, as in iOS Settings.
        var selected: Bool? = nil
        /// A switch row: a system switch is the control, as in iOS Settings. Tapping the row
        /// itself does nothing; VoiceOver reads the row as one switch.
        var switchOn: Bool? = nil
        /// Called with the switch's new value. The switch then shows the row's state again, so a
        /// change that is refused, or that waits for a confirmation, does not stay on screen.
        var switched: (@MainActor (Bool) -> Void)? = nil
    }
    struct Section {
        let title: String
        let rows: [Row]
        /// Explanatory text below the group (a grouped table footer).
        var footer: String = ""
    }
    private var sections: [Section] = []
    private var rows: [String: Row] = [:]
    private var source: HeaderDataSource!
    var operation: Task<Void, Never>?
    init(title: String) { super.init(style: .insetGrouped); self.title = title }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.estimatedRowHeight = 72
        tableView.rowHeight = UITableView.automaticDimension
        tableView.cellLayoutMarginsFollowReadableWidth = true
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "setting")
        tableView.register(SettingsSwitchCell.self, forCellReuseIdentifier: "switch")
        source = HeaderDataSource(tableView: tableView) { [weak self] table, path, id in
            guard let self, let row = rows[id] else { return nil }
            if row.switchOn != nil, let cell = table.dequeueReusableCell(withIdentifier: "switch", for: path) as? SettingsSwitchCell {
                cell.configure(row) { [weak self] on in self?.switchChanged(id, to: on) }
                return cell
            }
            let cell = table.dequeueReusableCell(withIdentifier: "setting", for: path)
            Self.configure(cell, row: row)
            return cell
        }
        // A diffable data source answers section titles itself, so the headers come from here.
        source.titleForSection = { [weak self] section in self?.sections[safe: section]?.title.nilIfEmpty }
        source.footerForSection = { [weak self] section in self?.sections[safe: section]?.footer.nilIfEmpty }
    }
    private static func configure(_ cell: UITableViewCell, row: Row) {
        var content = row.value.isEmpty ? cell.defaultContentConfiguration() : UIListContentConfiguration.valueCell()
        let secondary = row.value.isEmpty ? row.detail : row.value
        content.text = row.title; content.secondaryText = secondary.isEmpty ? nil : secondary
        content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
        let available = row.action != nil && row.enabled
        if row.action != nil, !row.enabled {
            content.textProperties.color = .secondaryLabel; content.secondaryTextProperties.color = .tertiaryLabel
        } else if row.command {
            content.textProperties.color = .tintColor
        }
        cell.contentConfiguration = content
        if let selected = row.selected {
            cell.accessoryType = selected ? .checkmark : .none
        } else {
            cell.accessoryType = row.action == nil || row.command ? .none : .disclosureIndicator
        }
        cell.selectionStyle = available ? .default : .none
        cell.accessibilityIdentifier = "settings." + row.id
        var traits: UIAccessibilityTraits = row.action == nil ? .staticText : .button
        if row.action != nil, !row.enabled { traits.insert(.notEnabled) }
        // The chosen row is "已选定" through the system selected trait, like a checkmark in iOS Settings.
        if row.selected == true { traits.insert(.selected) }
        cell.accessibilityTraits = traits
    }
    /// The switch moved: run the row's change, then show the row's state again. A change that
    /// asks first (an alert is up) keeps the new position until the answer; the page then calls
    /// `showSwitchState(ofRow:)` if the answer was no.
    private func switchChanged(_ id: String, to on: Bool) {
        rows[id]?.switched?(on)
        guard presentedViewController == nil else { return }
        showSwitchState(ofRow: id)
    }
    /// Puts a switch back to its row's state, for example after a confirmation was cancelled.
    func showSwitchState(ofRow id: String) {
        guard let row = rows[id], let path = source?.indexPath(for: id),
              let cell = tableView.cellForRow(at: path) as? SettingsSwitchCell else { return }
        cell.show(row)
    }
    func render(_ sections: [Section]) {
        loadViewIfNeeded()
        self.sections = sections
        rows = Dictionary(sections.flatMap(\.rows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        var seen = Set<String>()
        for (index, section) in sections.enumerated() {
            snapshot.appendSections([index])
            snapshot.appendItems(section.rows.map(\.id).filter { seen.insert($0).inserted }, toSection: index)
        }
        let prior = Set(source.snapshot().itemIdentifiers)
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(prior.contains))
        source.apply(snapshot, animatingDifferences: false)
    }
    /// The cell showing a row, for returning VoiceOver focus to it after a dialog or a page.
    func cell(forRow id: String) -> UITableViewCell? {
        guard let path = source?.indexPath(for: id) else { return nil }
        if tableView.cellForRow(at: path) == nil { tableView.scrollToRow(at: path, at: .middle, animated: false); tableView.layoutIfNeeded() }
        return tableView.cellForRow(at: path)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let id = source.itemIdentifier(for: indexPath), let row = rows[id], row.enabled else { return }
        row.action?()
    }
    /// `footer` explains the setting below its choices (the list row shows only the value).
    func choose(title: String, values: [(String, JSONValue)], current: JSONValue, appliesImmediately: Bool = false,
                footer: String = "", confirmation: ((JSONValue) -> (title: String, message: String)?)? = nil,
                onSelect: @escaping @MainActor (JSONValue) -> Void) {
        let controller = SettingsChoiceController(title: title, values: values, current: current, footer: footer,
                                                  confirmation: confirmation, selection: onSelect)
        navigationController?.pushViewController(controller, animated: true)
    }
}

/// Android `SettingsChoiceDialog`: each choice says whether it is selected; choosing returns to
/// the page. A choice that needs confirmation asks first ("启用完全访问" …).
@MainActor
private final class SettingsChoiceController: SettingsListController, ReconnectingPage {
    let values: [(String, JSONValue)]
    let current: JSONValue
    let footer: String
    let confirmation: ((JSONValue) -> (title: String, message: String)?)?
    let selection: @MainActor (JSONValue) -> Void
    init(title: String, values: [(String, JSONValue)], current: JSONValue, footer: String,
         confirmation: ((JSONValue) -> (title: String, message: String)?)?, selection: @escaping @MainActor (JSONValue) -> Void) {
        self.values = values; self.current = current; self.footer = footer; self.confirmation = confirmation; self.selection = selection
        super.init(title: title)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad()
        let rows = values.enumerated().map { index, item in
            Row(id: "choice.\(index)", title: item.0, action: { [weak self] in self?.choose(item.1) }, selected: current == item.1)
        }
        render([Section(title: "", rows: rows, footer: footer)])
    }
    private func choose(_ value: JSONValue) {
        guard let question = confirmation?(value) else {
            selection(value); navigationController?.popViewController(animated: true); return
        }
        let alert = UIAlertController(title: question.title, message: question.message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in self?.navigationController?.popViewController(animated: true) })
        alert.addAction(UIAlertAction(title: "确认", style: .default) { [weak self] _ in
            self?.selection(value); self?.navigationController?.popViewController(animated: true)
        })
        present(alert, animated: true)
    }
}

/// Display names shared with Android (`WindowsSettingsModels.kt`, `WindowsSettingsScreens.kt`,
/// `CodingModels.kt`).
enum SettingsDisplay {
    /// Android `WindowsApprovalMode.displayName` / `CodingApprovalMode.displayName`.
    static let approvalChoices: [(String, JSONValue)] = [("只读", .string("read-only")), ("自动", .string("auto")),
                                                         ("自定义", .string("custom")), ("完全访问", .string("full-access"))]
    static func value(_ value: JSONValue) -> String {
        switch value {
        case .null: "跟随默认"
        case .string(let text): text.isEmpty ? "未提供" : text
        case .int(let number): String(number)
        case .double(let number): number.isFinite ? String(number) : "无效值"
        case .bool(let value): value ? "启用" : "禁用"
        case .array(let list): list.map(Self.value).joined(separator: "、")
        case .object: "主机返回的设置"
        }
    }
    static func approval(_ value: JSONValue) -> String {
        approvalChoices.first { $0.1 == value }?.0 ?? Self.value(value)
    }
    static func approval(_ wire: String?) -> String? {
        wire.map { approval(.string($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())) }
    }
    /// Android `reasoningEffortDisplayName` (session settings and chat).
    static func reasoningEffort(_ id: String?) -> String {
        switch id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "minimal": "最小"
        case "low": "低"
        case "medium": "中"
        case "high": "高"
        case "xhigh": "超高"
        case "none": "无"
        default: id.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? "默认"
        }
    }
    /// Android `displayReasoning` on the target's default settings page.
    static func defaultReasoningEffort(_ id: String?) -> String {
        switch id {
        case "minimal": "最少"
        case "low": "低"
        case "medium": "中"
        case "high": "高"
        case "xhigh": "超高"
        case nil: "不适用"
        case let value?: value
        }
    }
    /// Android `displayOfficialReasoningSummary`.
    static func reasoningSummary(_ value: String?) -> String {
        switch value {
        case nil: "跟随默认"
        case "auto": "自动"
        case "concise": "简短"
        case "detailed": "详细"
        case "none": "无"
        case let value?: value
        }
    }
    /// Android `displayOfficialLevel` (answer detail and search context).
    static func level(_ value: String?) -> String {
        switch value {
        case nil: "跟随默认"
        case "low": "低"
        case "medium": "中"
        case "high": "高"
        case let value?: value
        }
    }
    /// Android `displayOfficialWebSearch`.
    static func webSearch(_ value: String?) -> String {
        switch value {
        case nil: "跟随默认"
        case "disabled": "禁用"
        case "cached": "缓存"
        case "indexed": "索引"
        case "live": "实时"
        case let value?: value
        }
    }
    /// Android `displayOfficialBoolean`.
    static func boolean(_ value: Bool?) -> String {
        switch value {
        case nil: "跟随默认"
        case true?: "启用"
        case false?: "禁用"
        }
    }
    /// Android `displayToolOutputLimit`.
    static func toolOutputLimit(_ value: Int64?) -> String {
        switch value {
        case nil: "跟随默认"
        case 8192?: "8K"
        case 16384?: "16K"
        case 32768?: "32K"
        case let value?: "\(value) tokens"
        }
    }
    /// Android `displayProjectDocLimit`.
    static func projectDocLimit(_ value: Int64?) -> String {
        switch value {
        case nil: "跟随默认"
        case 65536?: "64 KB"
        case 131072?: "128 KB"
        case 262144?: "256 KB"
        case let value?: "\(value) 字节"
        }
    }
    /// Android `WindowsOfficialChoices`.
    static let reasoningSummaries: [String?] = [nil, "auto", "concise", "detailed", "none"]
    static let verbosities: [String?] = [nil, "low", "medium", "high"]
    static let webSearchModes: [String?] = [nil, "disabled", "cached", "indexed", "live"]
    static let searchContextSizes: [String?] = [nil, "low", "medium", "high"]
    static let viewImageValues: [Bool?] = [nil, true, false]
    static let toolOutputLimits: [Int64?] = [nil, 8192, 16384, 32768]
    static let projectDocLimits: [Int64?] = [nil, 65536, 131072, 262144]
}


/// A settings row whose control is a system switch, as in iOS Settings: the switch is the
/// accessory, the row is not selectable, and UIKit reads the row and its switch as one element
/// ("<标题>，开关按钮，开").
@MainActor
final class SettingsSwitchCell: UITableViewCell {
    let toggle = UISwitch()
    private var changed: (@MainActor (Bool) -> Void)?
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        accessoryView = toggle
        toggle.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            changed?(toggle.isOn)
        }, for: .valueChanged)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func prepareForReuse() { super.prepareForReuse(); changed = nil }
    func configure(_ row: SettingsListController.Row, changed: @escaping @MainActor (Bool) -> Void) {
        var content = defaultContentConfiguration()
        content.text = row.title; content.secondaryText = row.detail.isEmpty ? nil : row.detail
        content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
        if !row.enabled { content.textProperties.color = .secondaryLabel; content.secondaryTextProperties.color = .tertiaryLabel }
        contentConfiguration = content
        accessibilityIdentifier = "settings." + row.id
        toggle.accessibilityIdentifier = "settings." + row.id + ".switch"
        self.changed = changed
        show(row)
    }
    /// The row's state, without calling the change handler.
    func show(_ row: SettingsListController.Row) {
        toggle.isEnabled = row.enabled
        let on = row.switchOn ?? false
        if toggle.isOn != on { toggle.setOn(on, animated: window != nil) }
    }
}

/// Diffable data sources answer section titles themselves; this one asks its owner.
@MainActor
private final class HeaderDataSource: UITableViewDiffableDataSource<Int, String> {
    var titleForSection: ((Int) -> String?)?
    var footerForSection: ((Int) -> String?)?
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        titleForSection?(section)
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        footerForSection?(section)
    }
}
