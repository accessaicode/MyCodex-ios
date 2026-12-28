import UIKit

enum WorkMenuChoice: Equatable { case page(WorkPage), recent(RecentSession) }

/// Work navigation: reminders, computers, the current target's pages and up to three recent
/// conversations. Mirrors Android `WorkDrawer`.
@MainActor
final class WorkMenuViewController: UITableViewController {
    let environment: AppEnvironment
    let onChoice: @MainActor (WorkMenuChoice) -> Void

    private struct Item: Equatable {
        let id: String
        let title: String
        let detail: String
        let enabled: Bool
        let choice: WorkMenuChoice
    }
    private struct Group: Equatable {
        let title: String?
        let items: [Item]
    }
    private var groups: [Group] = []
    private var chosen = false
    private var focusedFirstRow = false

    init(environment: AppEnvironment, onChoice: @escaping @MainActor (WorkMenuChoice) -> Void) {
        self.environment = environment; self.onChoice = onChoice
        super.init(style: .insetGrouped)
        title = "工作导航"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "item")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        tableView.cellLayoutMarginsFollowReadableWidth = true
        let close = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        close.accessibilityIdentifier = "workMenu.close"
        navigationItem.rightBarButtonItem = close
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: .environmentChanged, object: environment)
        groups = makeGroups()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !focusedFirstRow else { return }
        focusedFirstRow = true
        tableView.layoutIfNeeded()
        UIAccessibility.post(notification: .screenChanged, argument: tableView.cellForRow(at: IndexPath(row: 0, section: 0)))
    }

    @objc private func update() {
        let next = makeGroups()
        guard next != groups else { return }
        let structureChanged = next.map(\.items.count) != groups.map(\.items.count)
        groups = next
        if structureChanged { tableView.reloadData(); return }
        for path in tableView.indexPathsForVisibleRows ?? [] {
            if let cell = tableView.cellForRow(at: path) { configure(cell, with: groups[path.section].items[path.row]) }
        }
    }

    private func makeGroups() -> [Group] {
        let hasTarget = environment.committedBinding != nil
        var pending = ""
        // A target still being verified is not current; its requests show once it is committed.
        if environment.isReady, !environment.switching, let count = environment.pendingInteractions.count, count > 0 { pending = "\(count) 项待处理" }
        var items = [
            Item(id: "inbox", title: "任务提醒", detail: pending, enabled: true, choice: .page(.inbox)),
            Item(id: "computers", title: "我的电脑", detail: "", enabled: true, choice: .page(.computers)),
            Item(id: "targetSettings", title: "当前目标设置", detail: "", enabled: hasTarget, choice: .page(.targetSettings)),
            Item(id: "usage", title: "模型账号与用量", detail: "", enabled: hasTarget, choice: .page(.usage)),
        ]
        // Offered only by computers that say they support it.
        if environment.offersModelProviders {
            items.append(Item(id: "providers", title: "模型提供商", detail: "", enabled: true, choice: .page(.providers)))
        }
        var result = [Group(title: nil, items: items)]
        let recent = environment.account.map { environment.recents.list(account: $0.accountId) } ?? []
        if !recent.isEmpty {
            let current = environment.committedBinding?.hostId
            result.append(Group(title: "最近会话", items: recent.prefix(3).enumerated().map { index, row in
                Item(id: "recent.\(index)", title: row.title, detail: row.target == current ? "" : row.targetName,
                     enabled: true, choice: .recent(row))
            }))
        }
        return result
    }

    override func numberOfSections(in tableView: UITableView) -> Int { groups.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { groups[section].items.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { groups[section].title }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "item", for: indexPath)
        configure(cell, with: groups[indexPath.section].items[indexPath.row])
        return cell
    }

    private func configure(_ cell: UITableViewCell, with item: Item) {
        var content = cell.defaultContentConfiguration()
        content.text = item.title
        content.secondaryText = item.detail.isEmpty ? nil : item.detail
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if !item.enabled {
            content.textProperties.color = .secondaryLabel
            content.secondaryTextProperties.color = .tertiaryLabel
        }
        cell.contentConfiguration = content
        cell.accessoryType = item.enabled ? .disclosureIndicator : .none
        cell.selectionStyle = item.enabled ? .default : .none
        cell.accessibilityTraits = item.enabled ? .button : [.button, .notEnabled]
        cell.accessibilityIdentifier = "workMenu." + item.id
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        groups[indexPath.section].items[indexPath.row].enabled
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = groups[indexPath.section].items[indexPath.row]
        guard item.enabled, !chosen else { return }
        chosen = true
        onChoice(item.choice)
    }
}
