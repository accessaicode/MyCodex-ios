import UIKit

/// The list and the selected command are separate navigation pages. Only the visible page polls.
@MainActor
final class ActivitiesViewController: UITableViewController, ReconnectingPage {
    private enum Action: Equatable {
        case read(String), copyCommand, copyOutput, more
    }
    private struct Row: Equatable {
        let id: String
        let title: String
        let action: Action?
    }

    private let session: String
    private let id: String?
    private let repository: @MainActor () -> ConversationRepository?
    private var list: SessionActivities?
    private var detail: CommandActivity?
    private var failure: String?
    private var source: UITableViewDiffableDataSource<Int, String>!
    private var displayed: [String: Row] = [:]
    private var request: Task<Void, Never>?
    private var visible = false
    private var reading = false
    private var loadMore = false
    /// The computer no longer knows the cursor: the next read starts at the beginning again.
    private var startsOver = false
    private var current: ConversationRepository?

    init(session: String, id: String? = nil, repository: @escaping @MainActor () -> ConversationRepository?) {
        self.session = session
        self.id = id
        self.repository = repository
        super.init(style: .insetGrouped)
        title = id == nil ? "活动列表" : "命令详情"
    }
    required init?(coder: NSCoder) { fatalError("Use init(session:id:repository:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "刷新", style: .plain, target: self, action: #selector(refresh))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        source = UITableViewDiffableDataSource<Int, String>(tableView: tableView) { [weak self] table, index, key in
            let cell = table.dequeueReusableCell(withIdentifier: "row", for: index)
            guard let row = self?.displayed[key] else { return cell }
            var content = cell.defaultContentConfiguration()
            content.text = row.title
            content.textProperties.numberOfLines = 0
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "activity." + key
            cell.accessibilityLabel = row.title
            cell.selectionStyle = row.action == nil ? .none : .default
            cell.accessibilityTraits = row.action == nil ? .staticText : .button
            if case .read? = row.action { cell.accessoryType = .disclosureIndicator }
            else { cell.accessoryType = .none }
            return cell
        }
        NotificationCenter.default.addObserver(self, selector: #selector(connectionChanged), name: .environmentChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(connectionChanged), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stop), name: UIApplication.willResignActiveNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        connectionChanged()
    }

    override func viewWillDisappear(_ animated: Bool) {
        visible = false
        stop()
        super.viewWillDisappear(animated)
    }

    @objc private func stop() {
        request?.cancel()
        request = nil
        current = nil
        reading = false
    }

    @objc private func connectionChanged() {
        // The chat rebinds its repository in another observer of the same notification.
        Task { @MainActor [weak self] in self?.followConnection() }
    }

    private func followConnection() {
        guard visible, UIApplication.shared.applicationState == .active else { return }
        let next = repository()
        guard current !== next || next == nil else { return }
        stop()
        current = next
        render()
        if next != nil { refresh() }
    }

    @objc private func refresh() {
        guard visible, !reading, let current, current === repository() else { return }
        request?.cancel()
        reading = true
        navigationItem.rightBarButtonItem?.isEnabled = false
        let previous = startsOver ? nil : detail
        let more = loadMore
        request = Task { [weak self, session, id] in
            var wait = 2
            var focus: String?
            do {
                let result = try await current.activityResponse(session: session, id: id, cursor: previous?.cursor,
                                                                statusOnly: previous?.more == true && !more)
                guard !Task.isCancelled, let self else { return }
                guard self.repository() === current else { self.connectionChanged(); return }
                if let id {
                    let detail = try CommandActivity(result["activity"], id: id, previous: previous, loadMore: more)
                    self.detail = detail
                    if more {
                        let old = previous?.readingBlocks ?? []
                        let blocks = detail.readingBlocks
                        if let index = blocks.indices.first(where: { $0 >= old.count || old[$0] != blocks[$0] }) {
                            focus = "chunk.\(index)"
                        }
                    }
                    if !detail.row.running { wait = 0 }
                } else {
                    self.list = try SessionActivities(result)
                }
                if more || self.detail?.more != true { self.loadMore = false }
                self.failure = nil
                self.startsOver = false
            } catch {
                guard !Task.isCancelled, let self else { return }
                let code = SessionInsightsRepository.code(error)
                switch code {
                case "activity_not_found": self.failure = "这条活动已不可用，请返回活动列表刷新。"
                case "activity_busy", "request_timeout": self.failure = "正在读取活动，稍后自动重试。"
                default: self.failure = SessionInsightsRepository.errorText(code)
                }
                wait = ["activity_busy", "request_timeout", "unavailable"].contains(code) ? 5 : 0
                if wait == 0 { self.loadMore = false }
                if ["invalid_response", "invalid_cursor"].contains(code) { self.startsOver = true }
            }
            guard !Task.isCancelled else { return }
            self?.reading = false
            self?.render(focus: focus)
            if !more, self?.loadMore == true, self?.failure == nil {
                self?.refresh()
                return
            }
            guard wait > 0 else { return }
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            self?.refresh()
        }
    }

    private func render(focus: String? = nil) {
        let online = current != nil
        navigationItem.rightBarButtonItem?.isEnabled = online && !reading
        var rows: [Row] = []
        func add(_ key: String, _ text: String, _ action: Action? = nil) {
            rows.append(Row(id: key, title: text, action: action))
        }
        if !online { add("status", "目标尚未连接，重新连接后自动刷新。") }
        else if let failure { add("status", failure) }
        else if list == nil && detail == nil { add("status", id == nil ? "正在读取活动…" : "正在读取命令…") }

        if let list {
            if list.historyUnavailable { add("history", "暂时无法读取历史活动。") }
            if list.limited { add("limited", "仅显示最近 40 条活动。") }
            if list.rows.isEmpty && !list.historyUnavailable { add("empty", "暂无活动") }
            for item in list.rows {
                add("item." + item.id, item.summary, online && item.command ? .read(item.id) : nil)
            }
        } else if let detail {
            add("progress", detail.row.progress)
            if !detail.directory.isEmpty { add("directory", "工作目录：" + detail.directory) }
            if !detail.command.isEmpty {
                add("command", detail.command)
                add("copyCommand", "复制命令", .copyCommand)
            }
            add("output", "执行结果")
            if detail.chunks.isEmpty {
                if detail.truncated { add("empty", "输出过长，未能显示完整的一行。") }
                else if detail.row.running { add("empty", "等待输出") }
                else { add("empty", detail.available ? "命令没有输出" : "电脑未提供这条命令的输出") }
            } else {
                let partial = detail.more || detail.row.running || detail.truncated
                add("copyOutput", partial ? "复制已加载的结果" : "复制结果", .copyOutput)
                for (index, text) in detail.readingBlocks.enumerated() { add("chunk.\(index)", text) }
                if detail.more { add("more", loadMore ? "正在加载" : "加载更多输出", online && !loadMore ? .more : nil) }
                else if detail.truncated { add("truncated", "输出过长，仅显示开头部分。") }
            }
        }
        let changed = rows.filter { displayed[$0.id] != nil && displayed[$0.id] != $0 }.map(\.id)
        let keys = rows.map(\.id)
        guard !changed.isEmpty || source.snapshot().itemIdentifiers != keys else { return }
        displayed = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(keys)
        snapshot.reconfigureItems(changed)
        source.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self, self.visible, let focus, UIAccessibility.isVoiceOverRunning,
                  let path = self.source.indexPath(for: focus) else { return }
            self.tableView.scrollToRow(at: path, at: .top, animated: false)
            self.tableView.layoutIfNeeded()
            if let cell = self.tableView.cellForRow(at: path) {
                UIAccessibility.post(notification: .layoutChanged, argument: cell)
            }
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let key = source.itemIdentifier(for: indexPath), let action = displayed[key]?.action else { return }
        switch action {
        case .read(let id):
            guard repository() != nil else { return }
            let page = ActivitiesViewController(session: session, id: id, repository: repository)
            navigationController?.pushViewController(page, animated: true)
        case .copyCommand: UIPasteboard.general.string = detail?.command
        case .copyOutput: UIPasteboard.general.string = detail?.chunks.joined()
        case .more:
            guard !loadMore, repository() != nil else { return }
            loadMore = true
            render()
            refresh()
        }
    }
}
