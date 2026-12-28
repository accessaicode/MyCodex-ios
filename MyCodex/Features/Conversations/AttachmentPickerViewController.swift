import UIKit

/// Android `CodingAttachmentSheet`: "插入插件或技能" with two choices, each opening a searchable
/// catalog. Choosing an item inserts it into the draft and closes the sheet.
@MainActor
final class AttachmentPickerViewController: UITableViewController {
    enum Kind: CaseIterable {
        case plugin, skill
        var title: String { self == .plugin ? "插件" : "技能" }
        var command: String { self == .plugin ? "attachments.plugins.list" : "attachments.skills.list" }
        var resultKey: String { self == .plugin ? "plugins" : "skills" }
        var wireType: String { self == .plugin ? "mention" : "skill" }
        /// Android asks the host to rescan skills only; the plugin list has no reload flag.
        func payload(sessionID: String) -> [String: JSONValue] {
            self == .skill ? ["sessionId": .string(sessionID), "forceReload": .bool(true)] : ["sessionId": .string(sessionID)]
        }
        init(type: String) { self = type == "skill" ? .skill : .plugin }
    }
    private let repository: ConversationRepository
    private let sessionID: String
    private var selected: [DraftInputItem]
    var onSelection: (@MainActor ([DraftInputItem]) -> Void)?
    init(repository: ConversationRepository, sessionID: String, selected: [DraftInputItem]) {
        self.repository = repository; self.sessionID = sessionID; self.selected = selected
        super.init(style: .insetGrouped); title = "插入插件或技能"
    }
    required init?(coder: NSCoder) { fatalError("Use designated initializer") }
    override func viewDidLoad() {
        super.viewDidLoad(); tableView.register(UITableViewCell.self, forCellReuseIdentifier: "action")
        if navigationController?.viewControllers.first === self {
            navigationItem.rightBarButtonItem = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in self?.close() })
        }
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { Kind.allCases.count }
    override func tableView(_ tableView: UITableView, cellForRowAt index: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "action", for: index)
        var content = cell.defaultContentConfiguration()
        content.text = "插入" + Kind.allCases[index.row].title
        content.textProperties.font = .preferredFont(forTextStyle: .headline); content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content; cell.accessoryType = .disclosureIndicator
        cell.accessibilityTraits = .button
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt index: IndexPath) {
        tableView.deselectRow(at: index, animated: true)
        let kind = Kind.allCases[index.row]
        let catalog = AttachmentCatalogViewController(kind: kind, repository: repository, sessionID: sessionID, inserted: selected)
        catalog.onInsert = { [weak self] item in self?.insert(item) }
        navigationController?.pushViewController(catalog, animated: true)
    }
    private func insert(_ item: DraftInputItem) {
        if !selected.contains(where: { $0.path.caseInsensitiveCompare(item.path) == .orderedSame }), selected.count < 64 {
            selected.append(item)
            onSelection?(selected)
        }
        close()
    }
    private func close() {
        guard let navigation = navigationController else { return }
        if navigation.viewControllers.first === self {
            navigation.dismiss(animated: true)
        } else if let index = navigation.viewControllers.firstIndex(of: self), index > 0 {
            navigation.popToViewController(navigation.viewControllers[index - 1], animated: true)
        }
    }
}

/// One catalog page ("插件" or "技能") with search, loading, error and empty states.
@MainActor
final class AttachmentCatalogViewController: UITableViewController, UISearchResultsUpdating {
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); resizeEmptyMessage() }
    struct Item: Equatable {
        let kind: AttachmentPickerViewController.Kind
        let type: String
        let name: String?
        let displayName: String
        let path: String
        let enabled: Bool
        let sourceText: String?
        let summary: String?
        init?(_ value: JSONValue, kind fallback: AttachmentPickerViewController.Kind) {
            guard let path = value["path"].nonBlankString else { return nil }
            kind = ["plugin": .plugin, "skill": .skill][value["kind"].stringValue?.lowercased() ?? ""] ?? fallback
            type = value["type"].nonBlankString ?? fallback.wireType
            name = value["name"].nonBlankString
            displayName = value["displayName"].nonBlankString ?? name ?? path
            self.path = path
            enabled = value["enabled"].boolValue ?? false
            sourceText = value["sourceText"].nonBlankString ?? value["scope"].nonBlankString
            summary = value["summary"].nonBlankString
        }
        /// Android `CodingAttachmentPickerRow`: "已启用，<来源>". Every item not inserted yet
        /// can be inserted; the host decides what it can use.
        func detail(inserted: Bool) -> String {
            let state = inserted ? "已插入" : enabled ? "已启用" : "未启用"
            // The page already says whether it lists plugins or skills.
            return ([state] + [sourceText].compactMap { $0 }).joined(separator: "，")
        }
    }
    private let kind: AttachmentPickerViewController.Kind
    private let repository: ConversationRepository
    private let sessionID: String
    private let inserted: [DraftInputItem]
    private var items: [Item] = []
    private var query = ""
    private var loading = false
    private var errorText: String?
    private var loadTask: Task<Void, Never>?
    var onInsert: (@MainActor (DraftInputItem) -> Void)?
    init(kind: AttachmentPickerViewController.Kind, repository: ConversationRepository, sessionID: String, inserted: [DraftInputItem]) {
        self.kind = kind; self.repository = repository; self.sessionID = sessionID; self.inserted = inserted
        super.init(style: .insetGrouped); title = kind.title
    }
    required init?(coder: NSCoder) { fatalError("Use designated initializer") }
    deinit { loadTask?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "item")
        // Android offers "关闭" on every page of the sheet; the back button returns to the choices.
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in
            self?.navigationController?.dismiss(animated: true)
        })
        let search = UISearchController(searchResultsController: nil)
        search.obscuresBackgroundDuringPresentation = false; search.searchResultsUpdater = self
        search.searchBar.placeholder = "搜索"; search.searchBar.accessibilityLabel = "搜索"
        navigationItem.searchController = search; navigationItem.hidesSearchBarWhenScrolling = false
        load()
    }
    func updateSearchResults(for searchController: UISearchController) {
        // Do not filter while the Chinese IME is still composing.
        guard searchController.searchBar.searchTextField.markedTextRange == nil else { return }
        query = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        render()
    }
    private func load() {
        guard !loading else { return }
        loading = true; errorText = nil; render()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await repository.call(kind.command, payload: kind.payload(sessionID: sessionID),
                                                       expecting: kind.command + ".result")
                guard let values = result[kind.resultKey].arrayValue else { throw TransportError.invalidResponse }
                var seen = Set<String>()
                items = values.compactMap { Item($0, kind: kind) }.filter { seen.insert($0.path.lowercased()).inserted }
            } catch {
                items = []
                errorText = RemoteErrorText.load(kind.title + "列表", error)
            }
            loading = false; render()
            UIAccessibility.post(notification: .announcement, argument: errorText ?? (items.isEmpty ? emptyText : nil))
        }
    }
    private var emptyText: String { "没有可插入的" + kind.title }
    private var filtered: [Item] {
        guard !query.isEmpty else { return items }
        return items.filter { $0.displayName.localizedCaseInsensitiveContains(query) || $0.name?.localizedCaseInsensitiveContains(query) == true }
    }
    private func isInserted(_ item: Item) -> Bool { inserted.contains { $0.path.caseInsensitiveCompare(item.path) == .orderedSame } }
    private func render() {
        let message: String? = loading ? "正在加载" + kind.title : errorText ?? (items.isEmpty ? emptyText : filtered.isEmpty ? "没有匹配结果" : nil)
        setEmptyMessage(message, retry: errorText == nil ? nil : { [weak self] in self?.load() })
        tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { loading || errorText != nil ? 0 : filtered.count }
    override func tableView(_ tableView: UITableView, cellForRowAt index: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "item", for: index)
        guard filtered.indices.contains(index.row) else { return cell }
        let item = filtered[index.row], done = isInserted(item)
        var content = cell.defaultContentConfiguration()
        content.text = item.displayName
        content.secondaryText = ([item.detail(inserted: done)] + [item.summary].compactMap { $0 }).joined(separator: "\n")
        content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        let available = !done
        cell.accessoryType = done ? .checkmark : .none
        cell.selectionStyle = available ? .default : .none
        cell.accessibilityTraits = available ? .button : .notEnabled
        cell.accessibilityHint = available ? "插入" + item.kind.title : nil
        return cell
    }
    override func tableView(_ tableView: UITableView, willSelectRowAt index: IndexPath) -> IndexPath? {
        guard filtered.indices.contains(index.row), !isInserted(filtered[index.row]) else { return nil }
        return index
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt index: IndexPath) {
        guard filtered.indices.contains(index.row) else { return }
        let item = filtered[index.row]
        guard ["mention", "skill"].contains(item.type) else { return }
        onInsert?(DraftInputItem(type: item.type, name: item.name, displayName: item.displayName, path: item.path))
    }
}
