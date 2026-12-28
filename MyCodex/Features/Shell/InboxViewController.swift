import UIKit

/// Task reminders: the current connection's pending requests plus Cloud notices for every
/// target, newest first, with paging. Mirrors Android `InboxPage`.
@MainActor
final class InboxViewController: UITableViewController {
    let environment: AppEnvironment

    private enum Section: Hashable { case pending, completed, others, status }
    private enum Row: Hashable {
        case pending(String), pendingEmpty, notice(String), loading, error, reload, older
    }
    private struct PendingItem: Equatable { let id: String; let requestID: String; let sessionID: String?; let title: String }

    private var source: InboxDataSource!
    private var owner: String?
    private var notices: [CloudNotice] = []
    private var targets: [CloudTarget] = []
    private var cursor: Int64 = 0
    private var errorText: String?
    private var loading = false
    private var loadTask: Task<Void, Never>?
    /// The list was to be read again while a read was under way, which may have missed the newest reminder.
    private var readAgain = false
    private var pending: [PendingItem] = []
    /// What the pending section says while it is empty (Android `inboxPendingEmptyText`).
    private var pendingEmptyText = ""

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init(style: .insetGrouped)
        title = "任务提醒"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit { loadTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.cellLayoutMarginsFollowReadableWidth = true
        source = InboxDataSource(tableView: tableView) { [weak self] table, path, row in
            let cell = table.dequeueReusableCell(withIdentifier: "row", for: path)
            self?.configure(cell, row: row)
            return cell
        }
        refreshControl = UIRefreshControl(); refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
        // Android reads the list again on return to the app and for a new reminder.
        for name in [UIApplication.willEnterForegroundNotification, .noticeArrived] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        owner = environment.account?.accountId
        pending = currentPending()
        pendingEmptyText = currentPendingEmptyText()
        render()
        load(before: 0)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Recent titles may have changed while a reminder's conversation was open.
        if source != nil { render(reconfigure: true) }
    }

    @objc private func environmentChanged() {
        let account = environment.account?.accountId
        if account != owner {
            loadTask?.cancel(); loadTask = nil
            owner = account; notices = []; targets = []; cursor = 0; errorText = nil; loading = false; readAgain = false
            pending = currentPending()
            pendingEmptyText = currentPendingEmptyText()
            render()
            load(before: 0)
            return
        }
        // The empty text also follows the connection: choosing, connecting and confirming the
        // target each change it although the (empty) list stays the same.
        let current = currentPending(), emptyText = currentPendingEmptyText()
        guard current != pending || emptyText != pendingEmptyText else { return }
        pending = current
        pendingEmptyText = emptyText
        render(reconfigure: true)
    }

    /// Android passes the current device, `canOperate` and `pendingConfirmed`: during a switch the
    /// committed target is still the current one and is not operable.
    private func currentPendingEmptyText() -> String {
        Self.emptyPendingText(hasTarget: environment.committedBinding != nil,
                              connected: environment.isReady && !environment.switching,
                              confirmed: environment.pendingInteractions.count != nil)
    }

    /// Android `inboxPendingEmptyText`: never claims "no pending requests" before the current
    /// target has been checked.
    static func emptyPendingText(hasTarget: Bool, connected: Bool, confirmed: Bool) -> String {
        if !hasTarget { return "尚未选择目标，没有可显示的待处理请求。" }
        if !connected { return "目标未连接，暂时无法确认待处理请求。" }
        if !confirmed { return "尚未确认当前目标的待处理请求。" }
        return "当前连接暂无待处理请求"
    }

    private func currentPending() -> [PendingItem] {
        guard environment.isReady, !environment.switching, environment.pendingInteractions.count != nil,
              let store = environment.pendingInteractions.store, store.ready else { return [] }
        var seen = Set<String>()
        return store.requests.map {
            PendingItem(id: "\($0.id.kind.rawValue)/\($0.id.namespace)/\($0.id.requestID)", requestID: $0.id.requestID,
                        sessionID: $0.sessionID, title: $0.title)
        }
            .filter { seen.insert($0.id).inserted }
    }

    @objc private func refresh() { load(before: 0) }

    private func load(before: Int64) {
        guard !loading, let owner else {
            if loading, before == 0 { readAgain = true }
            refreshControl?.endRefreshing()
            return
        }
        loading = true
        render()
        let cloud = environment.cloud
        loadTask = Task { [weak self] in
            var announcement: String?
            do {
                let targets = try await cloud.targets()
                let page = try await cloud.notices(before: before)
                guard let self, !Task.isCancelled, self.owner == owner else { return }
                self.targets = targets
                self.add(page, before: before)
                self.errorText = nil
            } catch {
                // A cancelled load was replaced (account change); its successor owns the state.
                guard let self, !Task.isCancelled, self.owner == owner else { return }
                if !(error is CancellationError) {
                    let message = CloudErrorText.describe(error)
                    self.errorText = message
                    announcement = message
                }
            }
            guard let self, !Task.isCancelled, self.owner == owner else { return }
            self.loading = false
            self.loadTask = nil
            self.refreshControl?.endRefreshing()
            self.render(reconfigure: true)
            if self.readAgain { self.readAgain = false; self.refresh() }
            else if let announcement, self.viewIfLoaded?.window != nil { UIAccessibility.post(notification: .announcement, argument: announcement) }
        }
    }

    /// The newest page goes on top of the older ones already read while the two still meet, so a
    /// refresh the reader did not ask for never takes away what is being read. Cloud leaves out a
    /// target that is no longer shared, so its older reminders go as well.
    private func add(_ page: (notices: [CloudNotice], nextBefore: Int64), before: Int64) {
        let shared = Set(targets.filter(\.approved).map(\.id))
        let older = notices.filter { shared.contains($0.targetId) }
        let known = Set(older.map(\.historyKey))
        let meets = before == 0 && page.nextBefore > 0 && page.notices.contains { known.contains($0.historyKey) }
        var seen = Set<String>()
        let all = before > 0 ? notices + page.notices : meets ? page.notices + older : page.notices
        notices = all.filter { seen.insert($0.historyKey).inserted }
        if !meets { cursor = page.nextBefore }
    }

    // MARK: Rendering

    private var completed: [CloudNotice] { notices.filter { $0.kind == "completed" } }
    private var others: [CloudNotice] { notices.filter { $0.kind != "completed" } }

    private func render(reconfigure: Bool = false) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        snapshot.appendSections([.pending])
        snapshot.appendItems(pending.isEmpty ? [.pendingEmpty] : pending.map { .pending($0.id) }, toSection: .pending)
        if !completed.isEmpty {
            snapshot.appendSections([.completed]); snapshot.appendItems(completed.map { .notice($0.historyKey) }, toSection: .completed)
        }
        if !others.isEmpty {
            snapshot.appendSections([.others]); snapshot.appendItems(others.map { .notice($0.historyKey) }, toSection: .others)
        }
        var status: [Row] = []
        if loading { status.append(.loading) }
        if errorText != nil { status += [.error, .reload] }
        if cursor > 0 { status.append(.older) }
        snapshot.appendSections([.status]); snapshot.appendItems(status, toSection: .status)
        let existing = Set(source.snapshot().itemIdentifiers)
        let retained = snapshot.itemIdentifiers.filter(existing.contains)
        if reconfigure { snapshot.reconfigureItems(retained) }
        else { snapshot.reconfigureItems(retained.filter { [.reload, .older, .error].contains($0) }) }
        source.headers = Dictionary(uniqueKeysWithValues: snapshot.sectionIdentifiers.map { ($0, Self.header($0)) })
        source.apply(snapshot, animatingDifferences: false)
    }

    private static func header(_ section: Section) -> String? {
        switch section {
        case .pending: "待处理"
        case .completed: "已完成"
        case .others: "其他目标与历史提醒"
        case .status: nil
        }
    }

    private func configure(_ cell: UITableViewCell, row: Row) {
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        var enabled = true, actionable = true
        cell.accessoryView = nil
        switch row {
        case .pending(let id):
            let item = pending.first { $0.id == id }
            content.text = item?.title ?? ""
            // Android shows the target; a known conversation title tells the generic titles apart.
            let title = environment.recents.sessionTitle(account: environment.account?.accountId, target: environment.binding?.hostId,
                                                         session: item?.sessionID)
            content.secondaryText = PendingRequestRow.detail(targetName: environment.binding?.displayName, sessionTitle: title)
            cell.accessibilityIdentifier = "inbox.pending"
        case .pendingEmpty:
            content.text = pendingEmptyText
            actionable = false
            cell.accessibilityIdentifier = "inbox.pendingEmpty"
        case .notice(let key):
            guard let notice = notices.first(where: { $0.historyKey == key }) else { break }
            let presentation = describe(notice)
            content.text = presentation.title
            content.secondaryText = presentation.detail
            enabled = presentation.enabled
            cell.accessibilityIdentifier = "inbox.notice." + notice.eventId
        case .loading:
            let indicator = UIActivityIndicatorView(style: .medium)
            indicator.startAnimating()
            cell.accessoryView = indicator
            content.text = nil
            actionable = false
            cell.accessibilityIdentifier = "inbox.loading"
        case .error:
            content.text = errorText
            content.textProperties.color = AppColors.error
            actionable = false
            cell.accessibilityIdentifier = "inbox.error"
        case .reload:
            content.text = "重新加载"
            content.textProperties.color = .tintColor
            enabled = !loading
            cell.accessibilityIdentifier = "inbox.reload"
        case .older:
            content.text = "更早的提醒"
            content.textProperties.color = .tintColor
            enabled = !loading
            cell.accessibilityIdentifier = "inbox.older"
        }
        if actionable && !enabled {
            content.textProperties.color = .secondaryLabel
            content.secondaryTextProperties.color = .tertiaryLabel
        }
        cell.contentConfiguration = content
        let navigates: Bool
        if case .notice = row { navigates = true } else if case .pending = row { navigates = true } else { navigates = false }
        cell.accessoryType = actionable && enabled && navigates ? .disclosureIndicator : .none
        cell.selectionStyle = actionable && enabled ? .default : .none
        // The loading row exposes the system progress indicator itself to VoiceOver.
        cell.isAccessibilityElement = row != .loading
        cell.accessibilityTraits = !actionable ? .staticText : enabled ? .button : [.button, .notEnabled]
    }

    private func describe(_ notice: CloudNotice) -> (title: String, detail: String, enabled: Bool) {
        let target = targets.first { $0.id == notice.targetId }
        let recent = environment.account.map { environment.recents.list(account: $0.accountId) } ?? []
        let session = recent.first { $0.target == notice.targetId && $0.session == notice.sessionId && $0.mode == notice.mode }
        let event = notice.kind == "approval" ? "历史审批提醒" : "任务已完成"
        let location = target.map { "\($0.computer) · \($0.displayName)" } ?? session?.targetName ?? "目标已停止共享"
        let time = notice.occurredAt.flatMap(Self.time)
        let detail = [session == nil ? nil : event, location, time].compactMap { $0 }.joined(separator: " · ")
        return (session?.title ?? event, detail, target?.approved == true)
    }

    private static func time(_ value: String) -> String? {
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = precise.date(from: value) ?? ISO8601DateFormatter().date(from: value) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: Actions

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        guard let row = source.itemIdentifier(for: indexPath) else { return false }
        switch row {
        case .pending: return true
        case .notice(let key): return notices.first { $0.historyKey == key }.map { describe($0).enabled } ?? false
        case .reload, .older: return !loading
        default: return false
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = source.itemIdentifier(for: indexPath) else { return }
        switch row {
        case .pending(let id):
            // Android opens the chosen request itself.
            guard let item = pending.first(where: { $0.id == id }) else { return }
            do {
                let context = try environment.makeContext()
                let page = InteractionsViewController(context: context, focusRequestID: item.requestID)
                shell?.bind(page, to: context.binding.id)
                navigationController?.pushViewController(page, animated: true)
            } catch { shell?.showWorkError(environment.stateText) }
        case .notice(let key):
            guard let notice = notices.first(where: { $0.historyKey == key }), describe(notice).enabled else { return }
            shell?.openNotice(notice)
        case .reload:
            refresh()
        case .older:
            load(before: cursor)
        default:
            break
        }
    }

    private final class InboxDataSource: UITableViewDiffableDataSource<Section, Row> {
        var headers: [Section: String?] = [:]
        override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
            sectionIdentifier(for: section).flatMap { headers[$0] ?? nil }
        }
    }
}
