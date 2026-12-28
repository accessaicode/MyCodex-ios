import UIKit

/// Root of the 编程 and 办公 tabs. Coding lists the target's projects, starting with “继续上次会话”;
/// office resolves the target's single office workspace and shows its sessions directly. While the
/// target is disconnected the last list stays visible under "目标尚未连接。", its rows still open
/// (pages follow the target once it is connected again) and write actions are withdrawn. Mirrors
/// Android `MainTabContent`, `CodingWorkspaceListPage` and `OfficeSessionRootPage`.
@MainActor
final class WorkspacesViewController: UIViewController, UITableViewDelegate {
    private let environment: AppEnvironment
    private let mode: RemoteMode
    let tableView = UITableView(frame: .zero, style: .insetGrouped)
    var refreshControl: UIRefreshControl? {
        get { tableView.refreshControl }
        set { tableView.refreshControl = newValue }
    }
    private let hintLabel = NativeUI.label()
    /// A failure or status of the account or target that the hint does not say itself.
    private let hintDetailLabel = NativeUI.label(style: .subheadline)
    private let hintContainer = UIView()
    private let contentView = UIView()
    private var context: RemoteContext?
    private var repository: ConversationRepository?
    private var workspaces: [Workspace] = []
    private var continueEntry: RecentSession?
    private var listStatus: (text: String, loading: Bool, failure: Bool)?
    private var source: TitledDataSource<Int, String>!
    private var loadTask: Task<Void, Never>?
    private var openTask: Task<Void, Never>?
    private var selectedWorkspace: Workspace?
    private var selectedConversation: Conversation?
    private var loadedGeneration: UInt64?
    private var restoredGeneration: UInt64?
    private var navigationRevision: UInt64 = 0
    private var navigationMutation: Task<Void, Never>?
    private var actionsAvailable = false
    private var shownHint: [String] = []
    private var renderedExtras: [String: String] = [:]
    /// Office: the embedded session list of the resolved office workspace.
    private var officeSessions: (controller: SessionsViewController, workspace: Workspace, generation: UInt64)?
    /// The workspace each chat page belongs to, so a visible chat persists its own location.
    private let chatWorkspaces = NSMapTable<UIViewController, WorkspaceBox>.weakToStrongObjects()
    /// The page on top when restoration started. A restore that finds another page on top
    /// leaves the user where they went instead of rebuilding the tab under them.
    private var restoreAnchor: ObjectIdentifier?
    /// Only the shell (landing after a choice, a reminder return) may let a restore replace a page
    /// that holds no target, such as 任务提醒 or 我的电脑 opened while the target was connecting.
    private var anchorReplacesIndependentPage = false
    /// A workspace archive or delete in progress, or its failure (Android `operationStatusText`).
    private var operation: (workspace: String, text: String, running: Bool)?
    /// The delete dialog this list presented, which follows the connection while it is open.
    private weak var deletionDialog: DeletionConfirmationController?
    /// Office: Android always shows the top bar's "新建会话"; until the office workspace's session
    /// list is shown it stays disabled.
    private lazy var unavailableOfficeCreate: UIBarButtonItem = {
        let item = UIBarButtonItem(title: "新建会话", style: .plain, target: nil, action: nil)
        item.isEnabled = false
        return item
    }()

    /// This tab's pages and selection, kept while a reminder's conversation replaces them.
    struct WorkRoute {
        let stack: [UIViewController]
        let workspace: Workspace?
        let conversation: Conversation?
        let binding: BindingID?
        let generation: UInt64
    }

    private static let continueID = "\u{0}continue"
    private static let statusID = "\u{0}status"
    private enum ListSection: Int { case resume, status, workspaces }

    init(environment: AppEnvironment, mode: RemoteMode) {
        self.environment = environment; self.mode = mode
        super.init(nibName: nil, bundle: nil); title = mode.title
    }
    required init?(coder: NSCoder) { fatalError("Use init(environment:mode:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationController?.delegate = self
        layout()
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.cellLayoutMarginsFollowReadableWidth = true
        for kind in ["workspace", "continue"] { tableView.register(UITableViewCell.self, forCellReuseIdentifier: kind) }
        source = TitledDataSource(tableView: tableView) { [weak self] table, index, id in
            let cell = table.dequeueReusableCell(withIdentifier: id == Self.continueID ? "continue" : "workspace", for: index)
            self?.configure(cell, id: id)
            return cell
        }
        source.title = { $0 == ListSection.workspaces.rawValue ? "项目" : nil }
        refreshControl = UIRefreshControl(); refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        if mode == .office { navigationItem.rightBarButtonItem = unavailableOfficeCreate }
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
        environmentChanged()
    }

    /// Android `MainTabContent`: the hint sits at the top, left-aligned, above the list; a failure
    /// detail, when there is one, follows it.
    private func layout() {
        hintLabel.textAlignment = .natural
        hintLabel.accessibilityIdentifier = "workspaces.hint"
        hintDetailLabel.textAlignment = .natural
        hintDetailLabel.textColor = AppColors.mutedText
        hintDetailLabel.accessibilityIdentifier = "workspaces.hintDetail"
        hintDetailLabel.isHidden = true
        let hintStack = UIStackView(arrangedSubviews: [hintLabel, hintDetailLabel])
        hintStack.axis = .vertical; hintStack.spacing = 4
        hintStack.translatesAutoresizingMaskIntoConstraints = false
        hintContainer.addSubview(hintStack)
        hintContainer.isHidden = true
        tableView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tableView)
        let stack = UIStackView(arrangedSubviews: [hintContainer, contentView])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let margins = hintContainer.layoutMarginsGuide
        hintContainer.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hintStack.topAnchor.constraint(equalTo: margins.topAnchor),
            hintStack.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            hintStack.leadingAnchor.constraint(equalTo: hintContainer.readableContentGuide.leadingAnchor),
            hintStack.trailingAnchor.constraint(equalTo: hintContainer.readableContentGuide.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: contentView.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let selected = tableView.indexPathForSelectedRow { tableView.deselectRow(at: selected, animated: animated) }
        refreshContinue()
        render()
        if mode == .office { navigationItem.rightBarButtonItem = officeSessions?.controller.navigationItem.rightBarButtonItem ?? unavailableOfficeCreate }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Also offline: pages opened offline record their place, so returning here must clear it.
        guard navigationController?.topViewController === self, let binding = self.context?.binding.id,
              let context = pageContext(binding)?.context else { return }
        if mode == .coding, selectedWorkspace != nil {
            selectedWorkspace = nil; selectedConversation = nil
            persistSelection(context: context, workspace: nil, session: nil)
        } else if mode == .office, selectedConversation != nil {
            selectedConversation = nil
            persistSelection(context: context, workspace: selectedWorkspace?.id, session: nil)
        }
    }

    @objc private func refresh() {
        // A disconnected target keeps its last list; reconnecting reloads it.
        guard environment.isReady else { refreshControl?.endRefreshing(); return }
        reload()
    }

    @objc private func environmentChanged() {
        // A target being verified is not committed: keep the current pages and list until the
        // switch succeeds (then they are replaced) or is cancelled (then they stay).
        if environment.switching { updateStatus(); render(); return }
        if let context, context.binding.id != environment.binding?.id {
            clearTarget()
        }
        refreshContinue()
        updateStatus()
        if environment.isReady, loadedGeneration != environment.generation { reload() }
        render()
    }

    /// Another target (or none) is current: forget this target's pages and list.
    private func clearTarget() {
        loadTask?.cancel(); loadTask = nil
        openTask?.cancel(); openTask = nil
        selectedWorkspace = nil; selectedConversation = nil
        workspaces = []; listStatus = nil; context = nil; repository = nil; loadedGeneration = nil; restoredGeneration = nil
        operation = nil
        navigationRevision &+= 1
        removeOfficeSessions()
        guard let navigation = navigationController else { return }
        // Pages that hold no target connection (reminders, computers) stay open; pages opened
        // from them for the old target (a reminder's pending requests) close.
        let stack: [UIViewController] = [self] + navigation.viewControllers.dropFirst().filter(ShellPages.isTargetIndependent)
        if stack.count != navigation.viewControllers.count || !zip(stack, navigation.viewControllers).allSatisfy({ $0.0 === $0.1 }) {
            let shell = shell, before = shell?.location
            navigation.setViewControllers(stack, animated: false)
            if let shell, let before { shell.closedPages(from: before) }
        }
    }

    // MARK: Status and list

    private func updateStatus() {
        let state = (hasTarget: environment.binding != nil, ready: environment.isReady,
                     switching: environment.switching, stateText: environment.stateText)
        setHint(WorkRootHint.text(hasTarget: state.hasTarget, ready: state.ready, switching: state.switching, stateText: state.stateText),
                detail: WorkRootHint.detail(hasTarget: state.hasTarget, ready: state.ready, switching: state.switching, stateText: state.stateText))
        let available = mode == .coding && environment.isReady
        if available != actionsAvailable {
            actionsAvailable = available
            reconfigureWorkspaces()
        }
        deletionDialog?.availabilityChanged()
    }

    /// Shows the hint and its detail; a change is read once while this root is on screen
    /// (Android's polite live region).
    private func setHint(_ text: String?, detail: String?) {
        hintLabel.text = text; hintLabel.isHidden = text == nil
        hintDetailLabel.text = detail; hintDetailLabel.isHidden = detail == nil
        hintContainer.isHidden = text == nil && detail == nil
        let shown = [text, detail].compactMap { $0 }
        defer { shownHint = shown }
        guard !shown.isEmpty, shown != shownHint, viewIfLoaded?.window != nil, navigationController?.topViewController === self,
              presentedViewController == nil, view.window?.rootViewController?.presentedViewController == nil else { return }
        UIAccessibility.post(notification: .announcement, argument: shown.joined(separator: "\n"))
    }

    private func refreshContinue() {
        guard mode == .coding, let account = environment.account?.accountId, let target = environment.binding?.hostId else {
            continueEntry = nil; return
        }
        continueEntry = environment.recents.lastForTarget(account: account, target: target, mode: RemoteMode.coding.rawValue)
    }

    /// The status row: loading and load failures first, then a workspace operation, then an
    /// empty list (Android `CodingWorkspaceListPage` panel order). An office tab that never
    /// loaded its workspace says so (Android `OfficeSessionRootPage`).
    private var displayStatus: (text: String, loading: Bool, failure: Bool)? {
        if let listStatus, listStatus.loading || listStatus.failure { return listStatus }
        if let operation { return (operation.text, operation.running, !operation.running) }
        if mode == .office, listStatus == nil, officeSessions == nil { return ("办公会话暂不可用。", false, false) }
        return listStatus
    }

    private var operationRunning: Bool { operation?.running == true }

    /// Applies the list. Workspace rows are reconfigured only when asked, so connection updates
    /// do not rebuild row menus while they are open.
    private func render(reconfigureWorkspaces: Bool = false) {
        guard let source else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        let listStatus = displayStatus
        if environment.binding != nil {
            if continueEntry != nil {
                snapshot.appendSections([ListSection.resume.rawValue]); snapshot.appendItems([Self.continueID])
            }
            if listStatus != nil {
                snapshot.appendSections([ListSection.status.rawValue]); snapshot.appendItems([Self.statusID])
            }
            if mode == .coding, !workspaces.isEmpty {
                snapshot.appendSections([ListSection.workspaces.rawValue]); snapshot.appendItems(workspaces.map(\.id))
            }
        }
        let existing = Set(source.snapshot().itemIdentifiers)
        var extras: [String: String] = [:]
        if let continueEntry { extras[Self.continueID] = continueEntry.title }
        if let listStatus { extras[Self.statusID] = "\(listStatus.text)|\(listStatus.loading)|\(listStatus.failure)" }
        var changed = extras.filter { existing.contains($0.key) && renderedExtras[$0.key] != $0.value }.map(\.key)
        renderedExtras = extras
        if reconfigureWorkspaces { changed += snapshot.itemIdentifiers.filter { existing.contains($0) && extras[$0] == nil } }
        snapshot.reconfigureItems(changed)
        source.apply(snapshot, animatingDifferences: false, completion: nil)
    }

    private func reconfigureWorkspaces() {
        guard let source else { return }
        var snapshot = source.snapshot()
        let ids = snapshot.itemIdentifiers.filter { $0 != Self.continueID && $0 != Self.statusID }
        guard !ids.isEmpty else { return }
        snapshot.reconfigureItems(ids)
        source.apply(snapshot, animatingDifferences: false, completion: nil)
    }

    private func configure(_ cell: UITableViewCell, id: String) {
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
        cell.accessoryView = nil; cell.accessibilityCustomActions = nil
        cell.accessoryType = .disclosureIndicator; cell.selectionStyle = .default
        cell.accessibilityTraits = .button
        switch id {
        case Self.continueID:
            // A tinted card, set apart from the project list. It has its own reuse identifier.
            content.text = "继续上次会话"; content.secondaryText = continueEntry?.title
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.textProperties.color = AppColors.onAccentContainer; content.secondaryTextProperties.color = AppColors.onAccentContainer
            content.image = UIImage(systemName: "clock.arrow.circlepath"); content.imageProperties.tintColor = AppColors.accent
            cell.configurationUpdateHandler = { cell, state in
                var background = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
                background.backgroundColor = AppColors.accentContainer
                if state.isHighlighted || state.isSelected {
                    background.backgroundColorTransformer = UIConfigurationColorTransformer { $0.withAlphaComponent(0.6) }
                }
                cell.backgroundConfiguration = background
            }
            cell.accessibilityIdentifier = "workspaces.continue"
        case Self.statusID:
            let listStatus = displayStatus
            content.text = listStatus?.text
            content.textProperties.color = listStatus?.failure == true ? AppColors.error : AppColors.mutedText
            if listStatus?.loading == true {
                let indicator = UIActivityIndicatorView(style: .medium); indicator.startAnimating(); cell.accessoryView = indicator
            }
            cell.accessoryType = .none; cell.selectionStyle = .none; cell.accessibilityTraits = .staticText
            cell.accessibilityIdentifier = "workspaces.status"
        default:
            // Android `CodingWorkspaceRow`: name and path only; "工作区操作" come from a long press
            // and the same VoiceOver actions.
            guard let item = workspaces.first(where: { $0.id == id }) else { break }
            content.text = item.name; content.secondaryText = item.path.isEmpty ? "路径未返回" : item.path
            content.secondaryTextProperties.numberOfLines = 2
            cell.accessibilityIdentifier = "workspace." + item.id
            if operationRunning {
                // Rows wait while a workspace is archived or deleted (Android `enabled = !operationInProgress`).
                content.textProperties.color = .secondaryLabel
                cell.accessoryType = .none; cell.selectionStyle = .none
                cell.accessibilityTraits = [.button, .notEnabled]
            } else if let rowContext = actionContext {
                cell.accessibilityCustomActions = ["archive", "delete"].map { action in
                    UIAccessibilityCustomAction(name: action == "archive" ? "归档" : "删除") { [weak self] _ in
                        self?.manage(item, action: action, context: rowContext); return true
                    }
                }
            }
        }
        cell.contentConfiguration = content
    }

    /// Workspace archive and delete exist only for coding, only while the target is connected and
    /// not while another operation runs.
    private var actionContext: RemoteContext? {
        guard mode == .coding, !operationRunning, let context, environment.isCurrent(context) else { return nil }
        return context
    }

    private var loadingText: String { mode == .coding ? "正在加载项目。" : "正在加载办公会话。" }

    /// Loads the target's list; `loaded` runs with the rows once they are shown.
    private func reload(loaded: (@MainActor ([Workspace]) -> Void)? = nil) {
        guard let context = try? environment.makeContext() else { refreshControl?.endRefreshing(); return }
        loadTask?.cancel(); loadedGeneration = context.generation
        let restoreRevision = navigationRevision
        anchorRestore(explicit: false)
        self.context = context
        let repository = ConversationRepository(gateway: context.gateway, mode: mode); self.repository = repository
        actionsAvailable = mode == .coding
        // A failed operation's text stays until the list is loaded again.
        if operation?.running == false { operation = nil }
        if workspaces.isEmpty, officeSessions == nil { listStatus = (loadingText, true, false) }
        reconfigureWorkspaces()
        render()
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.refreshControl?.endRefreshing() }
            do {
                var seen = Set<String>()
                let rows = try await repository.workspaces().filter { seen.insert($0.id).inserted }
                guard !Task.isCancelled, self.environment.generation == context.generation else { return }
                self.workspaces = rows
                if self.mode == .office {
                    if rows.count == 1 {
                        self.listStatus = nil
                        self.installOfficeSessions(rows[0], repository: repository, context: context)
                    } else {
                        self.removeOfficeSessions()
                        self.listStatus = (rows.isEmpty ? "Windows 端未返回办公工作区。" : "Windows 端返回了多个办公工作区，请升级 Windows 版。", false, !rows.isEmpty)
                    }
                } else {
                    self.listStatus = rows.isEmpty ? ("尚未从 Windows 端返回项目。", false, false) : nil
                }
                self.render(reconfigureWorkspaces: true)
                loaded?(rows)
                if self.restoredGeneration != context.generation {
                    // The same target reconnected: pages that adopt the new connection themselves
                    // stay, and only this list reloads (Android pages recompose in place).
                    // An explicit rebase covers only the restore it was made for, whichever branch runs.
                    defer { self.anchorReplacesIndependentPage = false }
                    if self.restoredGeneration != nil, await self.keepsPagesAcrossReconnect(context: context) {
                        guard self.canRestore(context, revision: restoreRevision) else { return }
                        self.restoredGeneration = context.generation
                    } else {
                        try await self.restoreSelection(rows: rows, repository: repository, context: context, revision: restoreRevision)
                    }
                }
            } catch {
                guard !Task.isCancelled, self.environment.generation == context.generation else { return }
                if self.workspaces.isEmpty, self.officeSessions == nil {
                    let label = self.mode == .coding ? "项目加载失败：" : "办公工作区加载失败："
                    self.listStatus = (label + Self.detail(error), false, true)
                    self.render()
                    UIAccessibility.post(notification: .announcement, argument: self.listStatus?.text)
                } else { self.showError(error) }
            }
        }
    }

    private static func detail(_ error: any Error) -> String { RemoteErrorText.text(for: error) }

    // MARK: Selection

    func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        NativeUI.readableSectionTitle(view)
    }

    func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        guard let id = source.itemIdentifier(for: indexPath), id != Self.statusID else { return false }
        return id == Self.continueID || !operationRunning
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let id = source.itemIdentifier(for: indexPath) else { return }
        if id == Self.continueID {
            guard let entry = continueEntry else { return }
            if let shell { shell.openRecent(entry) } else { openConversation(entry) }
            return
        }
        guard !operationRunning, let workspace = workspaces.first(where: { $0.id == id }) else { return }
        // Android keeps the rows enabled offline: the project's sessions open and load once the
        // target is connected again. Only a target switch in progress holds them.
        guard let binding = context?.binding.id, let page = pageContext(binding) else {
            UIAccessibility.post(notification: .announcement, argument: hintLabel.text ?? WorkRootHint.offline)
            return
        }
        selectedWorkspace = workspace
        selectedConversation = nil
        persistSelection(context: page.context, workspace: workspace.id, session: nil)
        navigationController?.pushViewController(sessionController(workspace, repository: page.repository, context: page.context), animated: true)
    }

    /// Opens a recent or reminded conversation on the connected target, finding its workspace
    /// when the entry has none, then rebuilds this tab's pages down to that chat. `completion`
    /// tells whether the chat was shown.
    func openConversation(_ entry: RecentSession, completion: (@MainActor (Bool) -> Void)? = nil) {
        loadViewIfNeeded()
        guard entry.mode == mode.rawValue else { completion?(false); return }
        guard let context = try? environment.makeContext(), context.binding.hostId == entry.target else {
            shell?.showWorkError(environment.binding == nil ? "请在“我的电脑”中选择电脑和执行目标。" : environment.stateText)
            completion?(false)
            return
        }
        // Fences restoration and older opens; a newer tap by the user fences this one in turn.
        navigationRevision &+= 1
        let revision = navigationRevision
        openTask?.cancel()
        let repository = self.context?.generation == context.generation ? self.repository ?? ConversationRepository(gateway: context.gateway, mode: mode)
            : ConversationRepository(gateway: context.gateway, mode: mode)
        openTask = Task { [weak self] in
            guard let self else { completion?(false); return }
            do {
                var rows = try await repository.workspaces()
                guard self.canRestore(context, revision: revision) else { completion?(false); return }
                if let preferred = entry.workspace, let index = rows.firstIndex(where: { $0.id == preferred }) {
                    rows.insert(rows.remove(at: index), at: 0)
                }
                var found: (Workspace, Conversation)?
                for workspace in rows {
                    let sessions = try await repository.conversations(workspace: workspace.id)
                    guard self.canRestore(context, revision: revision) else { completion?(false); return }
                    let available = sessions.flatMap { self.mode == .coding ? [$0] + $0.subAgents : [$0] }
                    if let session = available.first(where: { $0.id == entry.session }) { found = (workspace, session); break }
                }
                guard let (workspace, session) = found else {
                    self.restoredGeneration = context.generation
                    self.shell?.showWorkError("这个会话已不在目标上。")
                    completion?(false)
                    return
                }
                if self.context?.generation != context.generation { self.context = context; self.repository = repository }
                self.persistSelection(context: context, workspace: workspace.id, session: session.id)
                self.showWork(workspace, session: session, repository: repository, context: context)
                completion?(true)
            } catch {
                guard !Task.isCancelled, self.canRestore(context, revision: revision) else { completion?(false); return }
                self.shell?.showWorkError(AppEnvironment.message(for: error))
                completion?(false)
            }
        }
    }

    // MARK: Pages

    /// The same target's current connection, for pages that outlive a reconnect: a page created
    /// for an older connection opens its next pages on the current one.
    private func live(_ binding: BindingID) -> (context: RemoteContext, repository: ConversationRepository)? {
        guard let context, let repository, context.binding.id == binding, environment.isCurrent(context) else { return nil }
        return (context, repository)
    }

    /// The connection pages of `binding` open on: the current one, else, while that target is the
    /// selected one but not connected, an offline placeholder like the shell's target pages. Pages
    /// on the placeholder show their offline state and adopt the target's next connection
    /// themselves (`ReconnectingPage`); the chat keeps its draft (Android opens rows offline).
    /// Nil while a target switch is in progress or another target is selected.
    private func pageContext(_ binding: BindingID) -> (context: RemoteContext, repository: ConversationRepository)? {
        if let live = live(binding) { return live }
        guard !environment.switching, let selected = environment.binding, selected.id == binding else { return nil }
        let placeholder = RemoteContext(binding: selected, gateway: DisconnectedGateway(), generation: environment.generation &- 1)
        return (placeholder, ConversationRepository(gateway: placeholder.gateway, mode: mode))
    }

    private func sessionController(_ workspace: Workspace, repository: ConversationRepository, context: RemoteContext) -> SessionsViewController {
        let controller = SessionsViewController(workspace: workspace, mode: mode, repository: repository, context: context, drafts: environment.drafts)
        let embedded = mode == .office
        let binding = context.binding.id
        controller.returnedToSessions = { [weak self, weak controller] in
            guard let self, let controller, self.isVisibleList(controller, embedded: embedded),
                  self.selectedConversation != nil, let page = self.pageContext(binding) else { return }
            self.selectedConversation = nil
            self.persistSelection(context: page.context, workspace: workspace.id, session: nil)
        }
        // Offline the chat opens with its draft and "目标尚未连接，草稿保留在这里。" (Android).
        controller.openConversation = { [weak self, weak controller] session in
            guard let self, let controller, let page = self.pageContext(binding),
                  self.isVisibleList(controller, embedded: embedded) else { return }
            self.selectedWorkspace = workspace
            self.selectedConversation = session
            self.persistSelection(context: page.context, workspace: workspace.id, session: session.id)
            self.navigationController?.pushViewController(self.chat(session, workspace: workspace, repository: page.repository, context: page.context), animated: true)
        }
        if !embedded {
            // The project's name is the page's header; a title with it would be cut off at large text sizes.
            controller.title = "会话"
            shell?.installWorkChrome(on: controller, root: false, workPage: true)
        }
        return controller
    }

    private func isVisibleList(_ controller: SessionsViewController, embedded: Bool) -> Bool {
        embedded ? officeSessions?.controller === controller && navigationController?.topViewController === self
            : controller.navigationController?.topViewController === controller
    }

    private func chat(_ session: Conversation, workspace: Workspace, repository: ConversationRepository, context: RemoteContext) -> ConversationViewController {
        let state = ConversationState(repository: repository, conversation: session, mode: mode, binding: context.binding.id, drafts: environment.drafts, preferences: environment.preferences,
            isCurrent: { [weak environment] in environment?.generation == context.generation && environment?.isReady == true })
        let controller = ConversationViewController(state: state)
        controller.context = context
        controller.environment = environment
        chatWorkspaces.setObject(WorkspaceBox(workspace), forKey: controller)
        controller.title = session.title.isEmpty ? (mode == .coding ? "聊天" : "办公") : session.title
        shell?.installWorkChrome(on: controller, root: false, workPage: true)
        state.taskTracker = environment.taskTracker
        controller.interactionStore = context.interactionStore
        // Pages opened from the chat use the target's current connection when it reconnected.
        let binding = context.binding.id
        controller.showSettings = { [weak self, weak controller, mode] in
            let current = self?.live(binding)?.context ?? context
            controller?.navigationController?.pushViewController(SessionSettingsViewController(context: current, mode: mode, sessionID: session.id,
                                                                                                sessionTitle: session.title), animated: true)
        }
        controller.showInteractions = { [weak self, weak controller] in
            let current = self?.live(binding)?.context ?? context
            controller?.navigationController?.pushViewController(InteractionsViewController(context: current), animated: true)
        }
        // The chat runs the fork itself (Android keeps the dialog open while it runs); on success
        // the created session replaces the source chat, so Back returns to the session list
        // (Android `openCreatedCodingSession`).
        controller.openCreatedSession = { [weak controller, weak self] fork in
            guard let controller, let self, let live = self.live(binding), let navigation = controller.navigationController,
                  navigation.topViewController === controller else { return }
            let forkWorkspace = self.workspaces.first { $0.id == fork.workspaceID } ?? workspace
            self.selectedWorkspace = forkWorkspace
            self.selectedConversation = fork
            self.persistSelection(context: live.context, workspace: forkWorkspace.id, session: fork.id)
            var stack = Array(navigation.viewControllers.dropLast())
            // A fork in another project returns to that project's sessions.
            if self.mode == .coding, forkWorkspace.id != workspace.id, let index = stack.lastIndex(where: { $0 is SessionsViewController }) {
                stack[index] = self.sessionController(forkWorkspace, repository: live.repository, context: live.context)
            }
            stack.append(self.chat(fork, workspace: forkWorkspace, repository: live.repository, context: live.context))
            navigation.setViewControllers(stack, animated: true)
        }
        return controller
    }

    /// Shows the workspace (and conversation) as this tab's pages. Restoration and opening a
    /// recent conversation share this path.
    private func showWork(_ workspace: Workspace, session: Conversation?, repository: ConversationRepository, context: RemoteContext) {
        selectedWorkspace = workspace; selectedConversation = session; restoredGeneration = context.generation
        var stack: [UIViewController] = [self]
        if mode == .office { installOfficeSessions(workspace, repository: repository, context: context) }
        else { stack.append(sessionController(workspace, repository: repository, context: context)) }
        if let session { stack.append(chat(session, workspace: workspace, repository: repository, context: context)) }
        navigationController?.setViewControllers(stack, animated: false)
    }

    // MARK: Office

    private func installOfficeSessions(_ workspace: Workspace, repository: ConversationRepository, context: RemoteContext) {
        if let current = officeSessions, current.workspace.id == workspace.id {
            if current.generation == context.generation { return }
            // The same target reconnected and the embedded list adopts the new connection itself.
            if (current.controller as UIViewController) is ReconnectingPage {
                officeSessions = (current.controller, workspace, context.generation)
                return
            }
        }
        removeOfficeSessions()
        selectedWorkspace = workspace
        let controller = sessionController(workspace, repository: repository, context: context)
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            controller.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
        controller.didMove(toParent: self)
        tableView.isHidden = true; tableView.scrollsToTop = false
        officeSessions = (controller, workspace, context.generation)
        // The session list's “新建会话” action belongs in the tab's top bar, as on Android.
        navigationItem.rightBarButtonItem = controller.navigationItem.rightBarButtonItem ?? unavailableOfficeCreate
    }

    private func removeOfficeSessions() {
        guard let current = officeSessions else { return }
        officeSessions = nil
        current.controller.willMove(toParent: nil)
        current.controller.view.removeFromSuperview()
        current.controller.removeFromParent()
        tableView.isHidden = false; tableView.scrollsToTop = true
        navigationItem.rightBarButtonItem = mode == .office ? unavailableOfficeCreate : nil
    }

    // MARK: Workspace operations

    /// Android `runWorkspaceOperation`: progress and failures stay in the list's status row, the
    /// rows wait meanwhile, and VoiceOver moves to the neighbouring workspace afterwards.
    private func manage(_ workspace: Workspace, action: String, context: RemoteContext) {
        guard environment.isCurrent(context), !operationRunning else { return }
        let archive = action == "archive"
        let perform: @MainActor (Bool) -> Void = { [weak self] deleteLocalHistory in
            guard let self, self.environment.isCurrent(context), !self.operationRunning else { return }
            let oldIDs = self.workspaces.map(\.id)
            let repository = ConversationRepository(gateway: context.gateway, mode: self.mode)
            self.setOperation((workspace.id, archive ? "正在归档工作区“\(workspace.name)”。" : "正在删除工作区“\(workspace.name)”。", true))
            Task { [weak self] in
                do {
                    guard let self else { return }
                    try await self.forgetBeforeRemoval(workspace.id, context: context)
                    _ = try await repository.workspaceOperation(action: action, workspace: workspace.id, deleteLocalHistory: deleteLocalHistory)
                    guard self.environment.isCurrent(context), self.operation?.workspace == workspace.id else {
                        // The answer arrived but the connection changed meanwhile: the rows must not
                        // stay disabled; the next load shows the host's result.
                        if self.operation?.workspace == workspace.id {
                            self.setOperation(nil)
                            // The reconnect's own load may predate the host applying it.
                            if self.environment.isReady { self.reload() }
                        }
                        return
                    }
                    if self.selectedWorkspace?.id == workspace.id { self.selectedWorkspace = nil; self.selectedConversation = nil }
                    self.setOperation(nil)
                    self.reload { [weak self] rows in
                        self?.focusWorkspace(WorkspaceFocus.adjacent(oldIDs: oldIDs, sourceID: workspace.id, newIDs: rows.map(\.id)))
                    }
                } catch {
                    // A newer target or a reload already replaced this operation's row.
                    guard let self, self.operation?.workspace == workspace.id, self.context?.binding.id == context.binding.id else { return }
                    let label = archive ? "工作区归档失败：" : "工作区删除失败："
                    self.setOperation((workspace.id, label + Self.detail(error), false))
                    self.focusWorkspace(workspace.id)
                }
            }
        }
        if action == "delete" {
            // Android "删除工作区": "删除“名称”？" with "同时删除本地历史记录" off by default.
            // Cancelling returns VoiceOver to the row; a deletion moves it to the neighbouring row.
            confirmRemoteDeletion(title: "删除工作区", name: workspace.name,
                                  canConfirm: { [weak self] in self.map { $0.environment.isCurrent(context) && !$0.operationRunning } ?? false },
                                  presented: { [weak self] in self?.deletionDialog = $0 },
                                  cancelled: { [weak self] in self?.focusWorkspace(workspace.id) }, action: perform)
        } else { perform(false) }
    }

    private func setOperation(_ value: (workspace: String, text: String, running: Bool)?) {
        operation = value
        render(reconfigureWorkspaces: true)
        if let text = value?.text, viewIfLoaded?.window != nil { UIAccessibility.post(notification: .announcement, argument: text) }
    }

    /// Moves VoiceOver to a workspace row, or to the list's status when the row is gone.
    private func focusWorkspace(_ id: String?) {
        guard viewIfLoaded?.window != nil, navigationController?.topViewController === self else { return }
        let target = id.flatMap { source.indexPath(for: $0) } ?? source.indexPath(for: Self.statusID)
        guard let path = target else { return }
        tableView.scrollToRow(at: path, at: .none, animated: false)
        tableView.layoutIfNeeded()
        VoiceOverFocus.move(to: tableView.cellForRow(at: path))
    }

    private func workspaceMenu(_ workspace: Workspace, context: RemoteContext) -> UIMenu {
        UIMenu(title: "工作区操作", children: ["archive", "delete"].map { action in
            UIAction(title: action == "archive" ? "归档" : "删除", attributes: action == "delete" ? .destructive : []) { [weak self] _ in
                self?.manage(workspace, action: action, context: context)
            }
        })
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = source.itemIdentifier(for: indexPath), let workspace = workspaces.first(where: { $0.id == id }),
              let context = actionContext else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in self?.workspaceMenu(workspace, context: context) }
    }

    // MARK: Navigation persistence

    private func persistSelection(context: RemoteContext, workspace: String?, session: String?) {
        navigationRevision &+= 1
        restoredGeneration = context.generation
        let previous = navigationMutation, navigation = environment.navigation, mode = mode
        navigationMutation = Task { [weak self] in
            await previous?.value
            do { try await navigation.select(binding: context.binding.id, mode: mode, workspaceID: workspace, sessionID: session) }
            catch {
                guard let self, self.environment.isCurrent(context) else { return }
                (self.navigationController?.topViewController ?? self).showMessage(title: "导航位置未保存", message: AppEnvironment.message(for: error))
            }
        }
    }

    private func forgetBeforeRemoval(_ workspace: String, context: RemoteContext) async throws {
        guard environment.isCurrent(context) else { throw TransportError.disconnected }
        navigationRevision &+= 1
        restoredGeneration = context.generation
        let previous = navigationMutation, navigation = environment.navigation, mode = mode
        let removal = Task {
            await previous?.value
            try await navigation.forgetWorkspace(workspace, binding: context.binding.id, mode: mode)
        }
        navigationMutation = Task { _ = try? await removal.value }
        try await removal.value
    }

    private func restoreSelection(rows: [Workspace], repository: ConversationRepository,
                                  context: RemoteContext, revision: UInt64) async throws {
        await navigationMutation?.value
        guard canRestore(context, revision: revision) else { return }
        let saved = try await environment.navigation.load(binding: context.binding.id, mode: mode)
        guard canRestore(context, revision: revision) else { return }
        guard let workspaceID = saved.workspaceID else { restoredGeneration = context.generation; return }
        guard let workspace = rows.first(where: { $0.id == workspaceID }) else {
            _ = try await environment.navigation.prune(binding: context.binding.id, mode: mode, expected: saved, workspaceID: nil, sessionID: nil)
            guard canRestore(context, revision: revision) else { return }
            selectedWorkspace = mode == .office ? officeSessions?.workspace : nil
            selectedConversation = nil; restoredGeneration = context.generation
            if mayRebuildStack { navigationController?.popToRootViewController(animated: false) }
            return
        }
        var restoredSession: Conversation?
        if let sessionID = saved.sessionID {
            let sessions = try await repository.conversations(workspace: workspace.id)
            guard canRestore(context, revision: revision) else { return }
            let available = sessions.flatMap { mode == .coding ? [$0] + $0.subAgents : [$0] }
            restoredSession = available.first { $0.id == sessionID }
            if restoredSession == nil {
                let pruned = try await environment.navigation.prune(binding: context.binding.id, mode: mode,
                    expected: saved, workspaceID: workspace.id, sessionID: nil)
                guard pruned, canRestore(context, revision: revision) else { return }
            }
        }
        // A new selection or removal can happen during either host lookup or local I/O.
        guard canRestore(context, revision: revision) else { return }
        let current = try await environment.navigation.load(binding: context.binding.id, mode: mode)
        guard canRestore(context, revision: revision), current.workspaceID == workspace.id,
              current.sessionID == restoredSession?.id else { return }
        // The office root already lists the workspace's sessions; only a saved chat needs a page.
        if mode == .office, restoredSession == nil { restoredGeneration = context.generation; return }
        // The user opened another page while the location was looked up, or is on a page of
        // their own such as the target's settings: leave them there.
        guard mayRebuildStack else { restoredGeneration = context.generation; return }
        showWork(workspace, session: restoredSession, repository: repository, context: context)
    }

    private func canRestore(_ context: RemoteContext, revision: UInt64) -> Bool {
        !Task.isCancelled && environment.isCurrent(context) && navigationRevision == revision
    }

    /// Restoration may replace the tab's pages: the page on top is the one restoration started
    /// under, and it is this list, a page of the saved location or a page without a connection.
    private var mayRebuildStack: Bool {
        guard let top = navigationController?.topViewController, ObjectIdentifier(top) == restoreAnchor else { return false }
        return top === self || top is SessionsViewController || top is ConversationViewController
            || anchorReplacesIndependentPage && ShellPages.isTargetIndependent(top)
    }

    /// The shell moved this tab itself (closing My Computers, reopening reminders): a pending
    /// restore applies to the page now on top.
    func rebaseRestore() { anchorRestore(explicit: true) }

    private func anchorRestore(explicit: Bool) {
        let top = navigationController?.topViewController.map(ObjectIdentifier.init)
        // A reload keeps an explicit rebase made for the same page.
        if !explicit, top == restoreAnchor, anchorReplacesIndependentPage { return }
        restoreAnchor = top
        anchorReplacesIndependentPage = explicit
    }

    /// A reconnect of the same target keeps the pages when each adopts the new connection itself
    /// and together they still show the saved location.
    private func keepsPagesAcrossReconnect(context: RemoteContext) async -> Bool {
        guard ShellPages.followReconnect(navigationController?.viewControllers.dropFirst() ?? []) else { return false }
        await navigationMutation?.value
        guard let saved = try? await environment.navigation.load(binding: context.binding.id, mode: mode),
              let pages = navigationController?.viewControllers.dropFirst(), ShellPages.followReconnect(pages) else { return false }
        let chat = pages.last { $0 is ConversationViewController } as? ConversationViewController
        guard chat?.state.conversation.id == saved.sessionID else { return false }
        if let chat, let workspace = chatWorkspaces.object(forKey: chat)?.workspace, workspace.id != saved.workspaceID { return false }
        if mode == .coding {
            let listsSessions = pages.contains { $0 is SessionsViewController }
            return (saved.workspaceID != nil) == listsSessions && (saved.workspaceID == nil || saved.workspaceID == selectedWorkspace?.id)
        }
        return saved.workspaceID == nil || saved.workspaceID == selectedWorkspace?.id
    }

    // MARK: Reminder visits

    /// This tab as it is now, so a reminder visit can be undone.
    func captureRoute() -> WorkRoute {
        WorkRoute(stack: navigationController?.viewControllers ?? [self], workspace: selectedWorkspace,
                  conversation: selectedConversation, binding: environment.binding?.id, generation: environment.generation)
    }

    /// Puts back a route captured before a reminder visit on the same target (or with none).
    /// Pages of an older connection come back only when they adopt the new one themselves;
    /// otherwise the tab is rebuilt from the saved location, which the shell restored first.
    func restoreRoute(_ route: WorkRoute) {
        guard let navigation = navigationController, route.stack.first === self else { return }
        let pages = route.stack.dropFirst()
        // Fences restores and opens still running for the reminder.
        navigationRevision &+= 1
        openTask?.cancel(); openTask = nil
        defer { rebaseRestore() }
        guard let binding = route.binding else {
            selectedWorkspace = nil; selectedConversation = nil
            navigation.setViewControllers([self] + pages.filter(ShellPages.isTargetIndependent), animated: false)
            return
        }
        guard environment.binding?.id == binding else { return }
        if route.generation == environment.generation || ShellPages.followReconnect(pages) {
            selectedWorkspace = route.workspace; selectedConversation = route.conversation
            if let context, environment.isCurrent(context) { restoredGeneration = context.generation }
            navigation.setViewControllers(route.stack, animated: false)
        } else {
            restoredGeneration = nil
            navigation.setViewControllers([self] + pages.filter(ShellPages.isTargetIndependent), animated: false)
            if environment.isReady { reload() }
        }
    }

    /// The saved location of this tab for `binding`, after this tab's queued writes.
    func savedSelection(binding: BindingID) async -> NavigationSelection? {
        await navigationMutation?.value
        return try? await environment.navigation.load(binding: binding, mode: mode)
    }

    /// Writes back a saved location a reminder visit replaced, after this tab's queued writes.
    func restoreSavedSelection(_ selection: NavigationSelection, binding: BindingID) {
        let previous = navigationMutation, navigation = environment.navigation, mode = mode
        navigationMutation = Task {
            await previous?.value
            _ = try? await navigation.select(binding: binding, mode: mode, workspaceID: selection.workspaceID, sessionID: selection.sessionID)
        }
    }

    // MARK: Recents

    private func recordRecent(_ conversation: Conversation, workspace: Workspace?, context: RemoteContext) {
        guard let account = environment.account?.accountId else { return }
        let entry = RecentSession(target: context.binding.hostId, targetName: context.binding.displayName, mode: mode.rawValue,
                                  workspace: workspace?.id ?? conversation.workspaceID.nilIfEmpty, workspaceName: workspace?.name,
                                  session: conversation.id, title: conversation.title.isEmpty ? "会话" : conversation.title)
        // A conversation opened from a reminder does not replace the target's “继续上次会话”.
        environment.recents.record(entry, account: account, rememberForTarget: shell?.isShowingNotice != true)
        refreshContinue()
    }
}

extension WorkspacesViewController: UINavigationControllerDelegate {
    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        defer { shell?.workNavigationDidShow(navigationController) }
        guard let chat = viewController as? ConversationViewController, let context,
              environment.isCurrent(context), chat.state.isCurrent(), chat.state.mode == mode,
              chat.state.key.bindingID == context.binding.id else { return }
        let workspace = chatWorkspaces.object(forKey: chat)?.workspace ?? selectedWorkspace
        recordRecent(chat.state.conversation, workspace: workspace, context: context)
        guard selectedConversation?.id != chat.state.conversation.id || selectedWorkspace?.id != workspace?.id else { return }
        // A chat can lie under another one (a reminder's conversation, a pushed page). Returning
        // to it must persist the visible conversation, not the last one opened.
        selectedWorkspace = workspace
        selectedConversation = chat.state.conversation
        persistSelection(context: context, workspace: workspace?.id ?? chat.state.conversation.workspaceID, session: chat.state.conversation.id)
    }
}

private final class WorkspaceBox {
    let workspace: Workspace
    init(_ workspace: Workspace) { self.workspace = workspace }
}

/// The line at the top of the 编程 and 办公 roots (Android `MainTabContent`): the target
/// selection's own status (a switch in progress, its failure or its cancellation) first, else
/// "目标尚未连接。" while the selected target is not connected, or the start hint without a target.
/// Ordinary connection progress ("正在建立安全连接", "后台已断开…") is not shown here.
enum WorkRootHint {
    static let start = "点顶部的「选择目标」开始使用。"
    static let offline = "目标尚未连接。"

    static func text(hasTarget: Bool, ready: Bool, switching: Bool, stateText: String) -> String? {
        if !stateText.isEmpty, switching || isSelectionNotice(stateText) { return stateText }
        guard hasTarget else { return start }
        return ready ? nil : offline
    }

    /// The line under the hint: a failure or status the hint does not say itself, such as an
    /// unreadable login, a failed read of the saved targets, ended access or a connection error
    /// waiting to retry. Idle and connection-progress texts stay out.
    static func detail(hasTarget: Bool, ready: Bool, switching: Bool, stateText: String) -> String? {
        let text = stateText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !routine.contains(text),
              text != Self.text(hasTarget: hasTarget, ready: ready, switching: switching, stateText: stateText) else { return nil }
        return text
    }

    /// `AppEnvironment.stateText` values that only describe the normal course of signing in and
    /// connecting.
    private static let routine: Set<String> = [
        "正在读取账号", "请登录 MyCodex 账号", "请选择目标", "准备连接", "正在连接", "正在请求电脑打开目标",
        "正在建立安全连接", "正在恢复目标状态", "已连接", "已断开", "后台已断开，电脑上的任务继续执行",
    ]

    /// `AppEnvironment.switchTo` failures and `cancelSwitch`, which Android keeps in
    /// `DeviceSelectionState.statusText`.
    private static func isSelectionNotice(_ text: String) -> Bool {
        text.hasPrefix("无法连接 ") || text.hasPrefix("已取消切换。")
    }
}

/// Moves VoiceOver focus. Tests replace `post` to see which element a page focuses.
@MainActor
enum VoiceOverFocus {
    static var post: @MainActor (UIAccessibility.Notification, Any?) -> Void = { UIAccessibility.post(notification: $0, argument: $1) }
    /// Focuses `element` after a structural change of the page (`layoutChanged`).
    static func move(to element: Any?) { post(.layoutChanged, element) }
}

enum WorkspaceFocus {
    /// The row VoiceOver moves to after `sourceID` was removed: the next surviving row, else the
    /// previous one, else the row now at its place (Android `adjacentItemId`). Used for projects
    /// and sessions alike.
    static func adjacent(oldIDs: [String], sourceID: String, newIDs: [String]) -> String? {
        guard !newIDs.isEmpty else { return nil }
        guard let index = oldIDs.firstIndex(of: sourceID) else { return newIDs.first }
        let remaining = Set(newIDs)
        if let next = oldIDs[(index + 1)...].first(where: remaining.contains) { return next }
        if let previous = oldIDs[..<index].reversed().first(where: remaining.contains) { return previous }
        return newIDs[min(index, newIDs.count - 1)]
    }
}
