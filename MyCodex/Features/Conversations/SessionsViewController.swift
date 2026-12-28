import UIKit

/// Android `CodingSessionListPage`: top-level sessions under date headings, with a title search and
/// "会话操作" (统计, 目标, 重命名, 子代理, 归档, 删除).
/// While the target is not connected the last list stays visible and every write is unavailable.
/// After the same target reconnects the list follows the new connection (`ReconnectingPage`).
@MainActor
final class SessionsViewController: UITableViewController, ReconnectingPage {
    /// The project whose sessions this page lists (its name is the page header in coding mode).
    let workspace: Workspace
    private let mode: RemoteMode
    private var repository: ConversationRepository
    /// The connection the list currently works on; it changes when the same target reconnects.
    var context: RemoteContext { availability.context }
    private let drafts: DraftStore
    private var sessions: [Conversation] = []
    private var source: TitledDataSource<SessionDateGroup, String>!
    private var loading = false
    private var loadToken: UInt64 = 0
    private var reloadQueued = false
    private var loaded = false
    private var writing = false
    private var statusText: String?
    /// Where VoiceOver goes once the reloaded list is shown (Android `interruptedFocusTarget`): a
    /// created, renamed or failed session's row, or the row next to a removed one.
    private enum PendingFocus {
        case session(String)
        case afterRemoving(String, oldIDs: [String])
    }
    private var pendingFocus: PendingFocus?
    /// Filters the loaded sessions by title on this phone; hidden while there is nothing to search.
    private let searchField = SessionSearchField()
    /// Sessions with a request waiting for an answer, marked "待处理" in their rows.
    private var pendingSessions = Set<String>()
    private var pendingObserver: (store: InteractionStore, id: UUID)?
    private let statusLabel = NativeUI.label(style: .body)
    private let initialContext: RemoteContext
    private lazy var availability: ContextAvailability = {
        let availability = ContextAvailability(context: initialContext) { [weak self] _ in self?.connectionChanged() }
        availability.reconnected = { [weak self] next in self?.adopt(next) }
        return availability
    }()
    var returnedToSessions: (@MainActor () -> Void)?
    var openConversation: (@MainActor (Conversation) -> Void)?
    /// Explicit connection check; by default the environment's current context decides.
    var isCurrent: (@MainActor () -> Bool)? { didSet { availability.isCurrent = isCurrent } }
    init(workspace: Workspace, mode: RemoteMode, repository: ConversationRepository, context: RemoteContext, drafts: DraftStore) {
        self.workspace = workspace; self.mode = mode; self.repository = repository; self.initialContext = context
        self.drafts = drafts
        super.init(style: .insetGrouped); title = workspace.name
    }
    required init?(coder: NSCoder) { fatalError("Use designated initializer") }
    deinit {
        let observer = pendingObserver
        if let observer { Task { @MainActor in observer.store.removeObserver(observer.id) } }
    }
    private var connected: Bool { availability.current }
    private var canWrite: Bool { connected && !writing }
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "session")
        source = TitledDataSource(tableView: tableView) { [weak self] table, index, id in
            let cell = table.dequeueReusableCell(withIdentifier: "session", for: index)
            guard let self, let session = self.sessions.first(where: { $0.id == id }) else { return cell }
            self.configure(cell, session: session)
            return cell
        }
        source.title = { $0.title }
        // Android: new sessions are created from the top bar.
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "新建会话", primaryAction: UIAction { [weak self] _ in
            guard let self, self.canWrite else { return }
            self.askSavedTitle("新建会话", initial: self.defaultSessionTitle, key: self.titleKey(), drafts: self.drafts,
                               canConfirm: { [weak self] in self?.canWrite == true },
                               presented: { [weak self] in self?.own($0) }) { [weak self] title in self?.create(title) }
        })
        refreshControl = UIRefreshControl(); refreshControl?.addTarget(self, action: #selector(reload), for: .valueChanged)
        statusLabel.textAlignment = .natural
        configureSearch()
        tableView.tableHeaderView = header()
        // The marker's own font in a row's attributed text is made for the current text size.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: SessionsViewController, _: UITraitCollection) in
            controller.applySnapshot()
        }
        followPendingRequests()
        updateControls()
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        resizeEmptyMessage()
        guard let header = tableView.tableHeaderView else { return }
        let size = header.systemLayoutSizeFitting(CGSize(width: tableView.bounds.width, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        if abs(header.frame.height - size.height) > 0.5 { header.frame.size.height = size.height; tableView.tableHeaderView = header }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        availability.follow(shell?.environment)
        returnedToSessions?()
        // Android keeps the last list while disconnected instead of reloading into an error.
        if connected { reload() }
    }
    /// The same target reconnected: keep the list and reload it through the new connection.
    private func adopt(_ next: RemoteContext) {
        repository = ConversationRepository(gateway: next.gateway, mode: mode)
        loadToken &+= 1; loading = false; reloadQueued = false
        refreshControl?.endRefreshing()
        if isViewLoaded { followPendingRequests(); reload() }
    }

    // MARK: Layout

    /// Android shows the workspace panel only in coding mode, followed by loading and status text
    /// and the search field.
    private func header() -> UIView {
        var views: [UIView] = []
        if mode == .coding {
            let title = NativeUI.label(workspace.name, style: .headline)
            title.accessibilityTraits.insert(.header)
            views += [title, NativeUI.label("项目中的会话", style: .subheadline)]
        }
        views += [statusLabel, searchField]
        let stack = UIStackView(arrangedSubviews: views); stack.axis = .vertical; stack.spacing = 6
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        return stack
    }
    private func configureSearch() {
        searchField.font = .preferredFont(forTextStyle: .body); searchField.adjustsFontForContentSizeCategory = true
        searchField.backgroundColor = .secondarySystemGroupedBackground
        searchField.attributedPlaceholder = NSAttributedString(string: "搜索会话", attributes: [.foregroundColor: AppColors.mutedText])
        searchField.accessibilityLabel = "搜索会话"; searchField.accessibilityIdentifier = "sessions.search"
        searchField.autocorrectionType = .no; searchField.autocapitalizationType = .none; searchField.returnKeyType = .search
        searchField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        searchField.addAction(UIAction { [weak self] _ in self?.searchChanged() }, for: .editingChanged)
        // Text still being composed stays in the field, so it counts from here on.
        searchField.addAction(UIAction { [weak self] _ in self?.searchField.unmarkText(); self?.searchChanged() }, for: .editingDidEnd)
        // Handling the event is what makes the return key put the keyboard away.
        searchField.addAction(UIAction { _ in }, for: .editingDidEndOnExit)
        tableView.keyboardDismissMode = .onDrag
    }
    /// What the list is filtered by: the field without text an input method is still composing.
    private var query = ""
    private func clearSearch() { searchField.text = nil; query = "" }
    private func searchChanged() {
        let text = searchField.text ?? ""
        guard searchField.markedTextRange == nil, text != query else { return }
        query = text
        let hadMatches = !shownIDs.isEmpty
        applySnapshot(); updateControls()
        if hadMatches, shownIDs.isEmpty { UIAccessibility.post(notification: .announcement, argument: Self.noMatches) }
    }
    private static let noMatches = "没有匹配的会话"
    /// The rows on the page, top to bottom: the date groups reorder the host's list and a search shortens it.
    private var shownIDs: [String] { source.snapshot().itemIdentifiers }

    /// The connection's pending requests decide which rows say "待处理".
    private func followPendingRequests() {
        let store = context.interactionStore
        if pendingObserver?.store !== store {
            if let pendingObserver { pendingObserver.store.removeObserver(pendingObserver.id) }
            pendingObserver = store.map { store in (store, store.observe { [weak self] in self?.updatePendingSessions() }) }
        }
        updatePendingSessions()
    }
    private func updatePendingSessions() {
        var sessions = pendingSessions
        if connected, let store = pendingObserver?.store, store.current {
            if store.ready { sessions = Set(store.requests.filter { $0.id.kind != .unsupported }.compactMap(\.sessionID)) }
            // While the list is merely read again the last marks stay; after a failure they are unknown.
            else if store.errorText != nil { sessions = [] }
        } else { sessions = [] }
        guard sessions != pendingSessions else { return }
        pendingSessions = sessions
        applySnapshot()
    }
    /// Android `CodingSessionRow`: the title and its metadata only, after "待处理" when a request waits
    /// for an answer. "会话操作" come from a long press and the same VoiceOver actions, both withdrawn
    /// while writes are unavailable.
    private func configure(_ cell: UITableViewCell, session: Conversation) {
        var content = cell.defaultContentConfiguration(); content.text = session.title; content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0; content.secondaryTextProperties.color = AppColors.mutedText
        let metadata = session.metadata()
        if pendingSessions.contains(session.id) {
            let font = content.secondaryTextProperties.font, bold = font.fontDescriptor.withSymbolicTraits(.traitBold)
            let detail = NSMutableAttributedString(string: "待处理", attributes: [.font: bold.map { UIFont(descriptor: $0, size: 0) } ?? font,
                                                                               .foregroundColor: AppColors.accent])
            if !metadata.isEmpty {
                detail.append(NSAttributedString(string: "，" + metadata, attributes: [.font: font, .foregroundColor: AppColors.mutedText]))
            }
            content.secondaryAttributedText = detail
        } else {
            content.secondaryText = metadata.nilIfEmpty
        }
        cell.contentConfiguration = content; cell.accessoryType = .disclosureIndicator; cell.accessoryView = nil
        cell.accessibilityCustomActions = canWrite ? actions(session).map { action in
            UIAccessibilityCustomAction(name: action.title) { _ in action.run(); return true }
        } : nil
    }
    private func setStatus(_ text: String?) {
        statusText = text
        updateControls()
        if let text { UIAccessibility.post(notification: .announcement, argument: text) }
    }
    private func updateControls() {
        // Show the offline hint until the project list loads. The office tab already shows it.
        let offline = mode == .coding && !connected && !loaded ? WorkRootHint.offline : nil
        statusLabel.text = loading && sessions.isEmpty ? "正在加载会话。" : statusText ?? offline
        statusLabel.isHidden = statusLabel.text == nil
        statusLabel.textColor = statusText != nil && !writing ? AppColors.error : AppColors.mutedText
        navigationItem.rightBarButtonItem?.isEnabled = canWrite
        if sessions.isEmpty { clearSearch(); searchField.resignFirstResponder() }
        searchField.isHidden = sessions.isEmpty
        let matching = sessions.contains { SessionListSections.matches($0, query: query) }
        setEmptyMessage(!sessions.isEmpty ? (matching ? nil : Self.noMatches)
            : loaded && statusText == nil ? "还没有会话。可从右上角新建会话。" : nil)
        view.setNeedsLayout()
    }
    private func applySnapshot() {
        var snapshot = NSDiffableDataSourceSnapshot<SessionDateGroup, String>()
        for section in SessionListSections.make(sessions, query: query) {
            snapshot.appendSections([section.group]); snapshot.appendItems(section.sessions.map(\.id))
        }
        let existing = Set(shownIDs)
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { existing.contains($0) })
        source.apply(snapshot, animatingDifferences: false, completion: nil)
    }
    private func connectionChanged() {
        updatePendingSessions()
        updateControls(); applySnapshot()
        // Android keeps an open dialog with its field and disables confirming while offline, so
        // a brief reconnect does not discard a typed title. Only this page's own dialogs change;
        // `presentedViewController` can also be another page's alert shown by an ancestor.
        if let alert = ownedDialog as? UIAlertController { updateConfirmation(alert) }
        (ownedDialog as? DeletionConfirmationController)?.availabilityChanged()
        ((ownedDialog as? UINavigationController)?.viewControllers.first as? SubAgentsViewController)?.availabilityChanged()
    }
    /// An alert's confirming actions need the connection and, for a title prompt, a non-blank title
    /// (Android disables "确定" for a blank one).
    private func updateConfirmation(_ alert: UIAlertController) {
        let hasTitle = alert.textFields?.first.map { !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
        for action in alert.actions where action.style != .cancel { action.isEnabled = connected && hasTitle }
    }

    /// The dialog or sheet this list presented itself (rename, new session, deletions, sub-agents).
    /// Only these follow the connection; another page's alert shown by an ancestor is never touched.
    private weak var ownedDialog: UIViewController?
    private func own(_ dialog: UIViewController) {
        ownedDialog = dialog
        if let alert = dialog as? UIAlertController, !connected { updateConfirmation(alert) }
    }

    // MARK: Loading and writes

    @objc private func reload() {
        guard connected else { refreshControl?.endRefreshing(); return }
        guard !loading else { reloadQueued = true; return }
        loading = true; reloadQueued = false; updateControls()
        loadToken &+= 1
        let token = loadToken, repository = repository
        Task { [weak self] in
            guard let self else { return }
            var shown = false
            do {
                let values = try await repository.conversations(workspace: self.workspace.id)
                guard token == self.loadToken else { return }
                var seen = Set<String>(); self.sessions = values.filter { seen.insert($0.id).inserted }
                self.loaded = true
                if !self.writing, self.statusText?.hasPrefix("会话加载失败") == true { self.statusText = nil }
                self.applySnapshot()
                shown = true
            } catch {
                guard token == self.loadToken else { return }
                if self.connected { self.setStatus(RemoteErrorText.load("会话", error)) }
            }
            self.loading = false; self.refreshControl?.endRefreshing(); self.updateControls()
            // After the empty-list message is in place, which an emptied list focuses. A queued
            // reload (requested by a write during this one) shows the list the focus belongs to.
            if shown, !self.reloadQueued { self.restorePendingFocus() }
            if self.reloadQueued { self.reload() }
        }
    }
    /// Android `defaultCodingSessionTitle`: the workspace name, else its id, else "新会话".
    private var defaultSessionTitle: String {
        workspace.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? workspace.id.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "新会话"
    }
    /// Android `createCodingSession`: progress stays on the list, which then reloads and focuses
    /// the new session instead of opening it.
    private func create(_ title: DraftTitle) {
        guard canWrite else { return }
        writing = true; statusText = "正在新建会话。"; updateControls(); applySnapshot()
        UIAccessibility.post(notification: .announcement, argument: statusText)
        let repository = repository
        Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await repository.create(workspace: self.workspace.id, title: title.text)
                await self.clearTitle(self.titleKey(), matching: title)
                self.writing = false; self.statusText = nil
                self.clearSearch()   // The new session is shown whatever was searched for.
                self.pendingFocus = .session(created.id)
            } catch {
                self.writing = false
                self.setStatus(RemoteErrorText.failure("新建会话", error))
            }
            self.updateControls(); self.applySnapshot()
            self.reload()
        }
    }
    private func restorePendingFocus() {
        guard let request = pendingFocus else { return }
        pendingFocus = nil
        switch request {
        case .session(let id): focus(session: id)
        case .afterRemoving(let id, let oldIDs):
            focus(session: WorkspaceFocus.adjacent(oldIDs: oldIDs, sourceID: id, newIDs: shownIDs))
        }
    }
    /// Moves VoiceOver to a session's row; with no rows left, to the empty-list message (Android
    /// focuses the "新建会话" hint). A session the search hides hands over to the search field; one
    /// that is gone from a non-empty list moves nothing.
    private func focus(session id: String?) {
        guard viewIfLoaded?.window != nil else { return }
        if let id, let index = source.indexPath(for: id) {
            tableView.scrollToRow(at: index, at: .middle, animated: false)
            tableView.layoutIfNeeded()
            if let cell = tableView.cellForRow(at: index) { VoiceOverFocus.move(to: cell) }
        } else if shownIDs.isEmpty, let footer = tableView.tableFooterView {
            let empty = sequence(first: [footer]) { views in
                let next = views.flatMap(\.subviews); return next.isEmpty ? nil : next
            }.joined().first { $0.accessibilityIdentifier == "list.empty.text" }
            if let empty { VoiceOverFocus.move(to: empty) }
        } else if let id, sessions.contains(where: { $0.id == id }) {
            tableView.scrollRectToVisible(searchField.convert(searchField.bounds, to: tableView), animated: false)
            VoiceOverFocus.move(to: searchField)
        }
    }
    override func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        NativeUI.readableSectionTitle(view)
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard !writing, let id = source.itemIdentifier(for: indexPath), let session = sessions.first(where: { $0.id == id }) else { return }
        openConversation?(session)
    }
    /// Android `runSessionOperation` / `runSessionRename`: progress and failures stay on the page.
    /// Afterwards VoiceOver moves to `focus` (default: the session's row) once the list reloaded,
    /// or after an archive or delete to the neighbouring row; a failure returns it to `focus`.
    private func operation(_ action: String, session: Conversation, extra: [String: JSONValue] = [:], progress: String, failure: String,
                           focus: String? = nil) {
        guard canWrite else { return }
        writing = true; statusText = progress; updateControls(); applySnapshot()
        UIAccessibility.post(notification: .announcement, argument: progress)
        let repository = repository, oldIDs = shownIDs, row = focus ?? session.id
        let removes = focus == nil && ["archive", "delete"].contains(action)
        Task { [weak self] in
            guard let self else { return }
            var failed = false
            do {
                _ = try await repository.sessionOperation(action: action, session: session.id, extra: extra)
                self.writing = false; self.statusText = nil
                self.pendingFocus = removes ? .afterRemoving(row, oldIDs: oldIDs) : .session(row)
                self.reload()
            } catch {
                self.writing = false; failed = true
                self.setStatus(failure + RemoteErrorText.text(for: error))
            }
            self.updateControls(); self.applySnapshot()
            if failed { self.focus(session: row) }
        }
    }
    /// One "会话操作" entry, shared by the long-press menu and the VoiceOver actions.
    private struct SessionAction {
        let title: String
        let destructive: Bool
        let run: @MainActor () -> Void
    }
    /// Android "会话操作": 统计, 目标, 重命名, 子代理 (coding sessions with sub-agents), 归档, 删除.
    /// 统计 and 目标 are left out once the host's capabilities say it cannot answer them.
    private func actions(_ session: Conversation) -> [SessionAction] {
        var actions: [SessionAction] = []
        if hostSupports("conversation.statistics.v1") {
            actions.append(SessionAction(title: "统计", destructive: false) { [weak self] in self?.showInsights(session, goals: false) })
        }
        if hostSupports("conversation.goals.v1") {
            actions.append(SessionAction(title: "目标", destructive: false) { [weak self] in self?.showInsights(session, goals: true) })
        }
        actions.append(SessionAction(title: "重命名", destructive: false) { [weak self] in self?.rename(session) })
        if mode == .coding, session.subAgentCount > 0 {
            actions.append(SessionAction(title: "子代理", destructive: false) { [weak self] in self?.showSubAgents(session) })
        }
        actions.append(SessionAction(title: "归档", destructive: false) { [weak self] in
            self?.operation("archive", session: session, progress: "正在归档会话“\(session.title)”。", failure: "会话归档失败：")
        })
        actions.append(SessionAction(title: "删除", destructive: true) { [weak self] in self?.confirmDeletion(session) })
        return actions
    }
    private func menu(_ session: Conversation) -> UIMenu {
        UIMenu(title: "会话操作", children: actions(session).map { action in
            UIAction(title: action.title, attributes: action.destructive ? .destructive : []) { _ in action.run() }
        })
    }
    /// Android "删除会话": "删除“标题”？" with "同时删除本地历史记录" off by default.
    private func confirmDeletion(_ session: Conversation) {
        guard canWrite else { return }
        // Cancelling returns VoiceOver to the row; a deletion moves it to the neighbouring row.
        confirmRemoteDeletion(title: "删除会话", name: session.title, canConfirm: { [weak self] in self?.canWrite == true },
                              presented: { [weak self] in self?.own($0) },
                              cancelled: { [weak self] in self?.focus(session: session.id) }) { [weak self] deleteHistory in
            self?.operation("delete", session: session, extra: ["deleteLocalHistory": .bool(deleteHistory)],
                            progress: "正在删除会话“\(session.title)”。", failure: "会话删除失败：")
        }
    }
    private func rename(_ session: Conversation) {
        guard canWrite else { return }
        askText(title: "编辑标题", initial: session.title, fieldLabel: "标题", confirmTitle: "确定",
                canConfirm: { [weak self] in self?.canWrite == true },
                presented: { [weak self] in self?.own($0) }) { [weak self] title in
            guard title != session.title.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            self?.operation("rename", session: session, extra: ["title": .string(title)],
                            progress: "正在重命名会话“\(session.title)”。", failure: "会话重命名失败：")
        }
    }
    private func titleKey(source: String? = nil) -> DraftKey {
        .title(bindingID: context.binding.id, mode: mode.rawValue, workspaceId: workspace.id, sourceSessionId: source)
    }
    private func clearTitle(_ key: DraftKey, matching submitted: DraftTitle) async {
        do { try await drafts.clearTitle(key, matching: submitted) }
        catch { showMessage(title: "操作已完成，但名称草稿未清理", message: error.localizedDescription) }
    }

    /// The connected host's `host.capabilities.get` answer; a host that does not know that
    /// command (`.null`) supports neither. Without an environment (unit tests) it is unknown,
    /// and the entry stays: an older host then answers `unsupported_command`.
    private func hostSupports(_ capability: String) -> Bool {
        let environment = shell?.environment
        return Self.hostSupports(capability, capabilities: environment?.capabilities ?? .null, known: environment?.isReady == true)
    }
    static func hostSupports(_ capability: String, capabilities: JSONValue, known: Bool) -> Bool {
        guard known else { return true }
        return capabilities["capabilities"].arrayValue?.contains(.string(capability)) == true
    }

    // MARK: Statistics and goal (Android `SessionInsightsDialog`)

    private func showInsights(_ session: Conversation, goals: Bool) {
        guard canWrite else { return }
        let mode = mode, fallback = context.gateway
        let page = SessionInsightsViewController(session: session, goals: goals) { [weak self] in
            SessionInsightsRepository(gateway: self?.context.gateway ?? fallback, mode: mode)
        }
        page.onClose = { [weak self] in self?.insightsSession = nil; self?.dismiss(animated: true) { self?.focus(session: session.id) } }
        page.onStarted = { [weak self] in self?.insightsSession = nil; self?.dismiss(animated: true) { self?.openConversation?(session) } }
        let navigation = UINavigationController(rootViewController: page)
        navigation.presentationController?.delegate = self
        present(navigation, animated: true)
        if navigation.presentingViewController != nil { ownedDialog = navigation; insightsSession = session.id }
    }
    private var insightsSession: String?

    // MARK: Sub-agents (Android "子代理" dialog)

    private func showSubAgents(_ session: Conversation) {
        guard canWrite else { return }
        let list = SubAgentsViewController(session: session, connected: { [weak self] in self?.canWrite == true })
        list.onOpen = { [weak self] child in self?.dismiss(animated: true) { self?.openConversation?(child) } }
        list.onDelete = { [weak self] child in self?.dismiss(animated: true) { self?.confirmSubAgentDeletion(child, of: session) } }
        list.onDeleteAll = { [weak self] in self?.dismiss(animated: true) { self?.confirmDeleteAll(session) } }
        let navigation = UINavigationController(rootViewController: list)
        navigation.sheetPresentationController?.detents = [.medium(), .large()]
        present(navigation, animated: true)
        if navigation.presentingViewController != nil { ownedDialog = navigation }
    }
    private func confirmSubAgentDeletion(_ child: Conversation, of parent: Conversation) {
        let alert = UIAlertController(title: "删除子代理", message: "删除“\(child.title)”？", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            self?.operation("delete", session: child, extra: ["deleteLocalHistory": .bool(false)],
                            progress: "正在删除子代理“\(child.title)”。", failure: "子代理删除失败：", focus: parent.id)
        })
        present(alert, animated: true)
        if alert.presentingViewController != nil { own(alert) }
    }
    private func confirmDeleteAll(_ session: Conversation) {
        let count = session.subAgents.count
        guard count > 0 else { setStatus("没有可删除的子代理。"); return }
        let alert = UIAlertController(title: "全部删除子代理", message: "删除“\(session.title)”的 \(count) 个子代理？", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "全部删除", style: .destructive) { [weak self] _ in self?.deleteSubAgents(session) })
        present(alert, animated: true)
        if alert.presentingViewController != nil { own(alert) }
    }
    private func deleteSubAgents(_ session: Conversation) {
        guard canWrite else { return }
        writing = true; statusText = "正在删除 \(session.subAgents.count) 个子代理。"; updateControls(); applySnapshot()
        let repository = repository
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await repository.deleteSubAgents(of: session)
                self.writing = false
                // Each removal is reported individually; uncertain ones are never retried automatically.
                self.statusText = result.failures.first.map { "已删除 \(result.removed.count) 个子代理，失败：\($0.reason)" }
            } catch {
                self.writing = false
                self.statusText = "子代理删除失败：" + RemoteErrorText.text(for: error)
            }
            if let text = self.statusText { UIAccessibility.post(notification: .announcement, argument: text) }
            // Android returns VoiceOver to the parent session afterwards.
            self.pendingFocus = .session(session.id)
            self.updateControls(); self.applySnapshot(); self.reload()
        }
    }
    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard canWrite, let id = source.itemIdentifier(for: indexPath), let session = sessions.first(where: { $0.id == id }) else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in self?.menu(session) }
    }
}

extension SessionsViewController: UIAdaptivePresentationControllerDelegate {
    /// A statistics or goal sheet swiped away returns VoiceOver to its row, like "关闭".
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard let id = insightsSession else { return }
        insightsSession = nil
        focus(session: id)
    }
}

/// The title search above the sessions. On its own (outside a search bar) the system field has a
/// clear button of only 20 points and is announced as an ordinary text field.
@MainActor
private final class SessionSearchField: UISearchTextField {
    override func clearButtonRect(forBounds bounds: CGRect) -> CGRect {
        CGRect(x: bounds.maxX - 44, y: bounds.midY - 22, width: 44, height: 44)
    }
    override var accessibilityTraits: UIAccessibilityTraits {
        get { super.accessibilityTraits.union(.searchField) }
        set { super.accessibilityTraits = newValue }
    }
}

/// Android "子代理" dialog: open a sub-agent, delete one ("子代理操作") or delete all.
@MainActor
private final class SubAgentsViewController: UITableViewController {
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); resizeEmptyMessage() }
    private let session: Conversation
    private let connected: @MainActor () -> Bool
    var onOpen: (@MainActor (Conversation) -> Void)?
    var onDelete: (@MainActor (Conversation) -> Void)?
    var onDeleteAll: (@MainActor () -> Void)?
    init(session: Conversation, connected: @escaping @MainActor () -> Bool) {
        self.session = session; self.connected = connected
        super.init(style: .insetGrouped); title = "子代理"
    }
    required init?(coder: NSCoder) { fatalError("Use designated initializer") }
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "subagent")
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        if !session.subAgents.isEmpty {
            let all = UIBarButtonItem(title: "全部删除", primaryAction: UIAction { [weak self] _ in self?.onDeleteAll?() })
            all.tintColor = AppColors.error; all.isEnabled = connected()
            navigationItem.rightBarButtonItem = all
        } else {
            setEmptyMessage("子代理列表未返回。")
        }
    }
    /// The connection changed while the sheet stays open: refresh what can be deleted.
    func availabilityChanged() {
        navigationItem.rightBarButtonItem?.isEnabled = connected()
        // Only the actions change; reconfiguring keeps VoiceOver focus on its row.
        if let rows = tableView.indexPathsForVisibleRows { tableView.reconfigureRows(at: rows) }
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { session.subAgents.count }
    override func tableView(_ tableView: UITableView, cellForRowAt index: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "subagent", for: index)
        let child = session.subAgents[index.row]
        var content = cell.defaultContentConfiguration(); content.text = child.subAgentDisplayText; content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content; cell.accessoryType = .disclosureIndicator
        cell.accessibilityCustomActions = connected() ? [UIAccessibilityCustomAction(name: "删除") { [weak self] _ in self?.onDelete?(child); return true }] : nil
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt index: IndexPath) {
        tableView.deselectRow(at: index, animated: true)
        onOpen?(session.subAgents[index.row])
    }
    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt index: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard connected() else { return nil }
        let child = session.subAgents[index.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(title: "子代理操作", children: [UIAction(title: "删除", attributes: .destructive) { _ in
                guard self?.connected() == true else { return }
                self?.onDelete?(child)
            }])
        }
    }
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt index: IndexPath) -> UISwipeActionsConfiguration? {
        guard connected() else { return nil }
        let child = session.subAgents[index.row]
        return UISwipeActionsConfiguration(actions: [UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, done in
            guard self?.connected() == true else { done(false); return }
            self?.onDelete?(child); done(true)
        }])
    }
}
