import UIKit

/// Pages reached from the work navigation menu. Mirrors Android `WorkDrawer`.
enum WorkPage: Equatable {
    case inbox, computers, targetSettings, usage, providers
}

/// The signed-in shell: 编程 / 办公 / 我的 tabs, the work navigation button on each tab root,
/// and the target switcher in the title of work pages. Mirrors Android `MyCodexApp` routing.
@MainActor
final class MainTabBarController: UITabBarController, UITabBarControllerDelegate {
    let environment: AppEnvironment
    private(set) var monitor: CloudMonitor?
    private let workTabs: WorkTabMemory
    private let modelProviders = ModelProvidersStore()
    private var closedPages: (from: ShellLocation, to: ShellLocation)?
    private var checkedInitialTarget = false
    private var noticeReturn: NoticeReturn?
    private var openingNotice = false
    private var returningFromNotice = false
    /// The target each target page was opened for; pages of another target close after a switch.
    private let pageTargets = NSMapTable<UIViewController, BindingBox>.weakToStrongObjects()
    private var handledSelection: UInt64 = 0
    /// The full-width bottom tabs that replace the floating system tab bar from iOS 26 on.
    private var customTabs: ShellTabBar?
    /// The drawn tabs' height above the bottom safe area, which root pages keep clear.
    private var tabsInset = ShellTabBar.contentHeight

    /// Where the user was before opening a task reminder. Back from the reminder's conversation
    /// returns there, reconnecting the original target when needed (Android `noticeOrigin`).
    private struct NoticeReturn {
        let account: String
        let originTarget: String?
        let originTab: Int
        /// The work tabs' pages and selections when the first reminder was opened.
        let routes: [Int: WorkspacesViewController.WorkRoute]
        /// Saved locations replaced by reminder visits, written back when the visit ends so a
        /// later connection does not reopen the reminder's conversation.
        var replacedSelections: [ReplacedSelection] = []
        var noticeTarget = ""
        var mode = ""
        var session = ""
        var shown = false
        /// Pages on the reminder's tab when last seen; fewer pages means the user went back.
        var depth = 0
        var visit = UUID()
    }

    private struct ReplacedSelection {
        let binding: BindingID
        let mode: RemoteMode
        let selection: NavigationSelection
    }

    init(environment: AppEnvironment, workTabs: WorkTabMemory = WorkTabMemory()) {
        self.environment = environment
        self.workTabs = workTabs
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("Use init(environment:)") }

    var codingRoot: WorkspacesViewController? { root(at: 0) as? WorkspacesViewController }
    var officeRoot: WorkspacesViewController? { root(at: 1) as? WorkspacesViewController }

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        handledSelection = environment.selectionRevision
        let coding = WorkspacesViewController(environment: environment, mode: .coding)
        let office = WorkspacesViewController(environment: environment, mode: .office)
        let profile = MySettingsViewController(environment: environment)
        let items: [(UIViewController, String, String)] = [(coding, "编程", "terminal"), (office, "办公", "doc.text"), (profile, "我的", "person.crop.circle")]
        let identifiers = ["tab.coding", "tab.office", "tab.profile"]
        var drawsTabs = false
        if #available(iOS 26, *) { drawsTabs = true }
        viewControllers = items.enumerated().map { index, item in
            let navigation = ShellNavigationController(rootViewController: item.0)
            navigation.hidesSystemTabBarOnPush = !drawsTabs
            navigation.onStackChange = { [weak self] _, animated in self?.updateTabs(animated: animated) }
            navigation.tabBarItem = UITabBarItem(title: item.1, image: UIImage(systemName: item.2), tag: index)
            navigation.tabBarItem.accessibilityIdentifier = identifiers[index]
            installWorkChrome(on: item.0, root: true, workPage: index < 2)
            return navigation
        }
        if drawsTabs {
            installTabs(items.enumerated().map {
                ShellTabBar.Item(title: $0.element.1, systemImage: $0.element.2, selectedSystemImage: $0.element.2 + ".fill",
                                 identifier: identifiers[$0.offset])
            })
        }
        monitor = CloudMonitor(shell: self, environment: environment)
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        monitor?.start()
        checkInitialTarget()
    }

    @objc private func environmentChanged() {
        checkInitialTarget()
        closePagesOfOtherTargets()
    }

    /// A first launch, or a launch whose last target is gone, starts in My Computers. Waits until
    /// the saved targets have been read so a slow Keychain read does not look like "no target".
    private func checkInitialTarget() {
        guard !checkedInitialTarget, environment.targetsLoaded, viewIfLoaded?.window != nil else { return }
        checkedInitialTarget = true
        if environment.binding == nil { open(.computers) }
        onSettled?()
    }

    /// The shell is on screen with its targets read and its launch landing done. A reminder tapped
    /// while the app was starting opens only then, so the landing does not replace it.
    var isSettled: Bool { checkedInitialTarget }
    var onSettled: (() -> Void)?

    private func root(at index: Int) -> UIViewController? {
        navigation(at: index)?.viewControllers.first
    }

    private func navigation(at index: Int) -> UINavigationController? {
        viewControllers?[safe: index] as? UINavigationController
    }

    private func workspaces(for mode: String) -> WorkspacesViewController? {
        mode == RemoteMode.office.rawValue ? officeRoot : codingRoot
    }

    var currentNavigation: UINavigationController? { selectedViewController as? UINavigationController }

    var location: ShellLocation {
        ShellLocation(tab: selectedIndex, top: currentNavigation?.topViewController.map(ObjectIdentifier.init))
    }

    var route: ShellRoute { ShellRoute(location: location, selection: environment.selectionRevision) }

    /// Root pages get the work navigation button; work pages get the target switcher title.
    func installWorkChrome(on controller: UIViewController, root: Bool, workPage: Bool) {
        if root {
            let menu = UIBarButtonItem(image: UIImage(systemName: "line.3.horizontal"), primaryAction: UIAction { [weak self] _ in self?.openWorkMenu() })
            menu.accessibilityLabel = "打开工作导航"
            menu.accessibilityIdentifier = "shell.menu"
            controller.navigationItem.leftBarButtonItem = menu
        }
        if workPage {
            let button = TargetTitleButton(environment: environment, pageTitle: controller.title ?? "", announcesTitle: !root)
            button.addAction(UIAction { [weak self] _ in self?.showTargetChooser() }, for: .primaryActionTriggered)
            button.follow(controller)
            controller.navigationItem.titleView = button
        }
    }

    // MARK: Tabs

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        rememberWorkTab()
    }

    override var selectedIndex: Int { didSet { updateTabs(animated: false) } }
    override var selectedViewController: UIViewController? { didSet { updateTabs(animated: false) } }

    /// From iOS 26 the system tab bar floats as a capsule spanning only its items; the shell hides
    /// it and draws full-width tabs like Android's bottom navigation (see `ShellTabBar`).
    private func installTabs(_ items: [ShellTabBar.Item]) {
        let tabs = ShellTabBar(items: items)
        tabs.onSelect = { [weak self] index in self?.selectTab(index) }
        tabs.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        customTabs = tabs
        updateTabs(animated: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let tabs = customTabs else { return }
        // Size-class changes (iPad) must not bring the system bar back or cover the drawn tabs.
        if #available(iOS 18, *), !isTabBarHidden { isTabBarHidden = true }
        if view.subviews.last !== tabs { view.bringSubviewToFront(tabs) }
        // Larger text makes the drawn tabs taller; root pages keep their content above them.
        let inset = max(ShellTabBar.contentHeight, tabs.frame.height - view.safeAreaInsets.bottom)
        guard abs(inset - tabsInset) > 0.5 else { return }
        tabsInset = inset
        updateTabs(animated: false)
    }

    /// A tap on the drawn tabs selects like the system tab bar, including the delegate callback.
    private func selectTab(_ index: Int) {
        guard let controller = viewControllers?[safe: index] else { return }
        // Tapping the current tab again scrolls its page to the top, as the system tab bar does
        // (which also reports the tap to the delegate).
        if index == selectedIndex, let root = navigation(at: index)?.viewControllers.first {
            scrollToTop(root.view)
            delegate?.tabBarController?(self, didSelect: controller)
            return
        }
        selectedIndex = index
        delegate?.tabBarController?(self, didSelect: controller)
    }

    private func scrollToTop(_ view: UIView) {
        var queue = [view]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let scroll = next as? UIScrollView, !scroll.isHidden, scroll.scrollsToTop {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: true)
                return
            }
            queue.append(contentsOf: next.subviews)
        }
    }

    /// The bottom tabs show only while the selected tab's root page is on top, as Android shows
    /// its bottom navigation only on the main screen. Root pages keep their content above the
    /// drawn tabs through their bottom safe area.
    private func updateTabs(animated: Bool) {
        guard let tabs = customTabs else { return }
        if #available(iOS 18, *), !isTabBarHidden { isTabBarHidden = true }
        tabs.select(selectedIndex)
        // Only the tab roots keep their content above the tabs; pushed pages never get the inset,
        // so a page being popped does not move when the tabs come back.
        for navigation in viewControllers?.compactMap({ $0 as? ShellNavigationController }) ?? [] {
            navigation.rootBottomInset = tabsInset
        }
        let visible = (currentNavigation as? ShellNavigationController)?.showsRoot ?? true
        // The tabs can disappear without the user pushing a page (a restored conversation opens
        // on the tab just selected): VoiceOver must not stay on a tab that is gone.
        let losesFocus = !visible && !tabs.isHidden && tabs.hasVoiceOverFocus
        tabs.accessibilityElementsHidden = !visible
        tabs.isUserInteractionEnabled = visible
        if visible { tabs.isHidden = false }
        let apply = { tabs.alpha = visible ? 1 : 0 }
        if animated, let coordinator = currentNavigation?.transitionCoordinator {
            // The navigation reports again without animation when the transition ends.
            coordinator.animate(alongsideTransition: { _ in apply() })
        } else {
            apply()
            tabs.isHidden = !visible
        }
        if losesFocus { UIAccessibility.post(notification: .screenChanged, argument: nil) }
    }

    private func rememberWorkTab() {
        guard selectedIndex < 2, !environment.switching, let binding = environment.binding else { return }
        workTabs.remember(selectedIndex, for: binding.id)
    }

    // MARK: Pages of the selected target

    /// Records that `page` shows `binding`, so it closes once another target is selected.
    func bind(_ page: UIViewController, to binding: BindingID) {
        pageTargets.setObject(BindingBox(binding), forKey: page)
    }

    /// Whether the user is still where they were at `start`. Closing the previous target's pages
    /// after a switch moves the tab, not the user.
    private func remains(at start: ShellLocation) -> Bool {
        location == start || closedPages.map { $0.from == start && $0.to == location } ?? false
    }
    /// The app itself closed pages of the previous target; the tab was at `before`.
    func closedPages(from before: ShellLocation) {
        guard location != before else { return }
        closedPages = (closedPages?.to == before ? closedPages?.from ?? before : before, location)
    }

    /// After a switch commits (or ends access), pages opened for another target close on every
    /// tab, including 我的. Pages of the same target stay; they follow its reconnects themselves.
    private func closePagesOfOtherTargets() {
        guard !environment.switching, environment.selectionRevision != handledSelection else { return }
        handledSelection = environment.selectionRevision
        let current = environment.binding?.id
        for navigation in viewControllers?.compactMap({ $0 as? UINavigationController }) ?? [] {
            let stack = navigation.viewControllers
            guard let index = ShellPages.firstPageOfOtherTarget(in: stack, current: current,
                                                               target: { [pageTargets] in pageTargets.object(forKey: $0)?.id }) else { continue }
            let visible = navigation === currentNavigation, before = location
            navigation.setViewControllers(Array(stack.prefix(index)), animated: false)
            closedPages(from: before)
            if visible { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        }
    }

    // MARK: Menus and sheets

    func openWorkMenu() {
        guard presentedViewController == nil else { return }
        let menu = WorkMenuViewController(environment: environment) { [weak self] choice in
            self?.dismiss(animated: true) {
                switch choice {
                case .page(let page): self?.open(page)
                case .recent(let entry): self?.openRecent(entry)
                }
            }
        }
        let navigation = UINavigationController(rootViewController: menu)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = [.large()]
        present(navigation, animated: true)
    }

    func showTargetChooser() {
        guard presentedViewController == nil else { return }
        var managing = false
        let chooser = TargetChooserViewController(environment: environment, onManage: { [weak self] in
            managing = true
            self?.dismiss(animated: true) { self?.open(.computers) }
        })
        // Like Android's restoreTargetFocus, VoiceOver returns to the title that opened the sheet.
        chooser.onClosed = { [weak self] in
            guard !managing, let title = self?.currentNavigation?.topViewController?.navigationItem.titleView else { return }
            UIAccessibility.post(notification: .layoutChanged, argument: title)
        }
        chooser.onConnected = { [weak self] previous in self?.landAfterSelection(previous: previous) }
        let navigation = UINavigationController(rootViewController: chooser)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = [.medium(), .large()]
        navigation.sheetPresentationController?.prefersGrabberVisible = true
        present(navigation, animated: true)
    }

    /// Pushes a work page on the current tab, replacing a page of the same kind already on top.
    func open(_ page: WorkPage, initialComputer: String? = nil) {
        guard let navigation = currentNavigation else { return }
        let controller: UIViewController
        switch page {
        case .computers:
            if let existing = navigation.viewControllers.last as? MyComputersViewController {
                if let initialComputer { existing.focus(computer: initialComputer) }
                return
            }
            controller = MyComputersViewController(environment: environment, initialComputer: initialComputer)
        case .inbox:
            if navigation.viewControllers.last is InboxViewController { return }
            controller = InboxViewController(environment: environment)
        case .targetSettings:
            guard let context = targetPageContext() else { return }
            controller = HostSettingsViewController(context: context)
            bind(controller, to: context.binding.id)
        case .usage:
            guard let context = targetPageContext() else { return }
            controller = AccountViewController(context: context)
            bind(controller, to: context.binding.id)
        case .providers:
            guard let context = targetPageContext() else { return }
            controller = ModelProvidersViewController(context: context, store: modelProviders)
            bind(controller, to: context.binding.id)
        }
        navigation.pushViewController(controller, animated: true)
    }

    /// Android enables 当前目标设置 and 模型账号与用量 whenever a target is selected, connected or
    /// not. While it is not connected the pages get a placeholder context from an older
    /// generation: it is never current, so they show the disconnected state, and once the same
    /// target is ready `AppEnvironment.reconnectedContext(for:)` hands them its connection
    /// (`ReconnectingPage`).
    /// The committed target's live context, or an offline placeholder that the page replaces with
    /// the live one when the target is ready (`ContextAvailability` reads the real state).
    private func targetPageContext() -> RemoteContext? {
        if let context = try? environment.makeContext() { return context }
        guard let binding = environment.committedBinding else {
            showWorkError("请在“我的电脑”中选择电脑和执行目标。")
            return nil
        }
        return RemoteContext(binding: binding, gateway: DisconnectedGateway(), generation: environment.generation &- 1)
    }

    // MARK: Choosing a target

    /// After a target was chosen, lands like Android `selectDevice`: My Computers closes, the
    /// target's last work tab opens and, for a target without a saved location, its most recent
    /// conversation. Choosing the current target again in the switcher changes nothing.
    /// - Parameters:
    ///   - page: My Computers, when the target was chosen there.
    ///   - host: the navigation My Computers was on when the target was chosen.
    func landAfterSelection(previous: BindingID?, leaving page: UIViewController? = nil, in host: UINavigationController? = nil) {
        // A choice saved while the app was in the background does not land; returning to the
        // foreground reconnects the saved target behind the page the user is on.
        guard let binding = environment.binding, !environment.switching, environment.isForeground,
              let account = environment.account?.accountId else { return }
        let changed = previous != binding.id
        guard changed || page != nil else { return }
        var stayOnTab = false
        if let page {
            if let navigation = page.navigationController, navigation.viewControllers.first !== page {
                navigation.setViewControllers(navigation.viewControllers.filter { $0 !== page }, animated: false)
            }
            // The user left for another tab meanwhile: My Computers closed there and they stay.
            // (A restore may already have replaced the page; the tab still tells where they are.)
            guard let host, host === currentNavigation else { return }
            // The same target from a work tab: back to the page My Computers was opened from.
            stayOnTab = !changed && selectedIndex < 2
        }
        let remembered = workTabs.tab(for: binding.id)
        if !stayOnTab { selectedIndex = remembered ?? 0 }
        rememberWorkTab()
        codingRoot?.rebaseRestore()
        officeRoot?.rebaseRestore()
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        guard changed, remembered == nil else { return }
        let landed = location
        Task { [weak self] in
            guard let self, await !self.hasSavedLocation(binding.id) else { return }
            // The fallback conversation needs the connection; the tab landing above did not.
            guard self.environment.binding?.id == binding.id, self.environment.account?.accountId == account,
                  self.environment.isReady, self.location == landed,
                  let fallback = self.environment.recents.lastForTarget(account: account, target: binding.hostId, mode: nil) else { return }
            self.openConversation(fallback)
        }
    }

    /// The target has been used on this phone before (Android: its saved workspace has a
    /// navigation record). An unreadable record counts as saved, so nothing replaces it.
    private func hasSavedLocation(_ binding: BindingID) async -> Bool {
        for mode in RemoteMode.allCases {
            guard let saved = try? await environment.navigation.load(binding: binding, mode: mode) else { return true }
            if saved.revision > 0 { return true }
        }
        return false
    }

    // MARK: Recent conversations

    /// Opens a recent conversation, switching to its target first when needed.
    func openRecent(_ entry: RecentSession) {
        noticeReturn = nil
        let account = environment.account?.accountId
        let from = route
        Task { [weak self] in
            guard let self else { return }
            if entry.target != self.environment.binding?.hostId || !self.environment.isReady {
                do {
                    let target = try await self.environment.cloud.targets().first(where: { $0.id == entry.target && $0.approved })
                    guard self.environment.account?.accountId == account, self.route == from else { return }
                    guard let target else { self.showWorkError("这个会话的目标已停止共享。"); return }
                    if let failure = await self.environment.connect(to: target) { self.showWorkError(failure); return }
                    // Saved while the app was in the background: the conversation is not opened.
                    guard self.environment.isForeground else { return }
                    // The user went elsewhere while the target connected: do not pull them back.
                    guard self.remains(at: from.location) else { return }
                } catch is CancellationError { return }
                catch { self.showWorkError(CloudErrorText.describe(error)); return }
            }
            guard self.environment.account?.accountId == account else { return }
            self.openConversation(entry)
        }
    }

    /// Selects the conversation's tab and opens it from that tab's root.
    func openConversation(_ entry: RecentSession, completion: (@MainActor (Bool) -> Void)? = nil) {
        let index = entry.mode == RemoteMode.office.rawValue ? 1 : 0
        selectedIndex = index
        rememberWorkTab()
        guard let workspaces = root(at: index) as? WorkspacesViewController else { completion?(false); return }
        workspaces.openConversation(entry, completion: completion)
    }

    // MARK: Task reminders

    /// Opens a task reminder: checks the grant, connects its target and opens the conversation.
    func openNotice(_ notice: CloudNotice) {
        guard !openingNotice, !returningFromNotice, let account = environment.account?.accountId else { return }
        openingNotice = true
        let tapped = location
        Task { [weak self] in
            guard let self else { return }
            defer { self.openingNotice = false }
            // A switch may be unwinding: wait for it instead of failing (Android `state.first`).
            await self.environment.switchSettled()
            guard self.environment.account?.accountId == account, self.remains(at: tapped) else { return }
            let origin = self.noticeReturn ?? self.makeNoticeOrigin(account: account)
            let from = self.route
            do {
                let target = try await self.environment.cloud.targets().first(where: { $0.id == notice.targetId && $0.approved })
                guard self.environment.account?.accountId == account, self.route == from else { return }
                guard let target else { self.showWorkError("提醒对应的目标已停止共享。"); return }
                if target.id != self.environment.binding?.hostId || !self.environment.isReady,
                   let failure = await self.environment.connect(to: target) { self.showWorkError(failure); return }
                guard self.environment.isForeground else { return }
                guard self.environment.account?.accountId == account, self.remains(at: from.location),
                      let binding = self.environment.binding, binding.hostId == target.id else { return }
                var visit = origin
                let mode = RemoteMode(rawValue: notice.mode) ?? .coding
                if !visit.replacedSelections.contains(where: { $0.binding == binding.id && $0.mode == mode }),
                   let workspaces = self.workspaces(for: notice.mode),
                   let saved = await workspaces.savedSelection(binding: binding.id) {
                    visit.replacedSelections.append(ReplacedSelection(binding: binding.id, mode: mode, selection: saved))
                }
                guard self.environment.account?.accountId == account, self.remains(at: from.location),
                      self.environment.binding?.id == binding.id else { return }
                visit.noticeTarget = target.id; visit.mode = notice.mode; visit.session = notice.sessionId
                visit.shown = false; visit.depth = 0; visit.visit = UUID()
                let earlier = self.noticeReturn
                self.noticeReturn = visit
                let token = visit.visit
                let recents = self.environment.recents
                let known = recents.lastForTarget(account: account, target: target.id, mode: notice.mode)
                    .flatMap { $0.session == notice.sessionId ? $0 : nil }
                    ?? recents.list(account: account).first { $0.target == target.id && $0.mode == notice.mode && $0.session == notice.sessionId }
                let entry = known ?? RecentSession(target: target.id, targetName: target.label, mode: notice.mode, workspace: nil,
                                                   workspaceName: nil, session: notice.sessionId, title: notice.label)
                self.openConversation(entry) { [weak self] opened in
                    // The reminder's conversation could not be shown: this visit never started, so
                    // an earlier reminder's way back (if any) stays.
                    guard !opened, self?.noticeReturn?.visit == token else { return }
                    self?.noticeReturn = earlier
                }
            } catch is CancellationError {
            } catch { self.showWorkError(CloudErrorText.describe(error)) }
        }
    }

    private func makeNoticeOrigin(account: String) -> NoticeReturn {
        var routes: [Int: WorkspacesViewController.WorkRoute] = [:]
        if let coding = codingRoot { routes[0] = coding.captureRoute() }
        if let office = officeRoot { routes[1] = office.captureRoute() }
        return NoticeReturn(account: account, originTarget: environment.committedBinding?.hostId, originTab: selectedIndex, routes: routes)
    }

    /// The reminder's conversation is the page on screen (its push needs no banner).
    func isShowingConversation(_ notice: CloudNotice) -> Bool {
        guard environment.binding?.hostId == notice.targetId,
              let chat = currentNavigation?.topViewController as? ConversationViewController else { return false }
        return chat.state.conversation.id == notice.sessionId && chat.state.mode.rawValue == notice.mode
    }

    /// While a reminder's conversation is open, visiting it does not replace the target's
    /// “继续上次会话” entry.
    var isShowingNotice: Bool { noticeReturn != nil }

    /// Called by the work tabs after each navigation. Going back from the reminder's conversation
    /// returns to where the reminder was opened from; after a failed return, going back again
    /// retries it.
    func workNavigationDidShow(_ navigation: UINavigationController) {
        guard !openingNotice, !returningFromNotice, var pending = noticeReturn else { return }
        guard navigation === self.navigation(at: pending.mode == RemoteMode.office.rawValue ? 1 : 0) else { return }
        guard environment.account?.accountId == pending.account, environment.binding?.hostId == pending.noticeTarget else {
            noticeReturn = nil   // The user chose another target; the reminder visit is over.
            return
        }
        let depth = navigation.viewControllers.count
        let wentBack = depth < pending.depth
        pending.depth = depth
        let showsNotice = navigation.viewControllers.contains { controller in
            guard let chat = controller as? ConversationViewController else { return false }
            return chat.state.conversation.id == pending.session && chat.state.mode.rawValue == pending.mode
        }
        if showsNotice { pending.shown = true }
        noticeReturn = pending
        guard !showsNotice, pending.shown, wentBack else { return }
        returnFromNotice(pending)
    }

    private func returnFromNotice(_ pending: NoticeReturn) {
        guard environment.account?.accountId == pending.account else { noticeReturn = nil; return }
        returningFromNotice = true
        let from = route
        Task { [weak self] in
            guard let self else { return }
            defer { self.returningFromNotice = false }
            guard let originTarget = pending.originTarget else {
                // The reminder was opened without a target: return to having none, as Android does.
                await self.environment.endTargetAccess(message: "请选择目标")
                self.finishReturn(pending, restoringPages: true)
                return
            }
            if originTarget == self.environment.binding?.hostId {
                self.finishReturn(pending, restoringPages: true)
                return
            }
            do {
                let target = try await self.environment.cloud.targets().first(where: { $0.id == originTarget && $0.approved })
                guard self.environment.account?.accountId == pending.account else { self.noticeReturn = nil; return }
                // The user went elsewhere meanwhile; the return stays pending for a later Back.
                guard self.route == from else { return }
                guard let target else { self.failReturn(pending, message: "原目标已停止共享。"); return }
                if let failure = await self.environment.connect(to: target) { self.failReturn(pending, message: failure); return }
                // The user may have moved to another tab while the target connected.
                guard self.selectedIndex == from.location.tab else {
                    // The saved locations the visit replaced still come back.
                    self.noticeReturn = nil
                    for replaced in pending.replacedSelections {
                        let workspaces = replaced.mode == .office ? self.officeRoot : self.codingRoot
                        workspaces?.restoreSavedSelection(replaced.selection, binding: replaced.binding)
                    }
                    return
                }
                // The original target's saved location rebuilds its work pages on reconnect.
                self.finishReturn(pending, restoringPages: false)
            } catch is CancellationError {
            } catch { self.failReturn(pending, message: CloudErrorText.describe(error)) }
        }
    }

    /// The return succeeded: the reminder visit ends and the original route comes back.
    private func finishReturn(_ pending: NoticeReturn, restoringPages: Bool) {
        if noticeReturn?.visit == pending.visit { noticeReturn = nil }
        for replaced in pending.replacedSelections {
            let workspaces = replaced.mode == .office ? officeRoot : codingRoot
            workspaces?.restoreSavedSelection(replaced.selection, binding: replaced.binding)
        }
        selectedIndex = pending.originTab
        let noticeTab = pending.mode == RemoteMode.office.rawValue ? 1 : 0
        if let route = pending.routes[noticeTab], let workspaces = root(at: noticeTab) as? WorkspacesViewController {
            if restoringPages {
                workspaces.restoreRoute(route)
            } else if let inbox = route.stack.last as? InboxViewController, let navigation = navigation(at: noticeTab),
                      !navigation.viewControllers.contains(inbox) {
                // A reminder list the user came from holds no connection and reopens on top.
                navigation.pushViewController(inbox, animated: false)
                workspaces.rebaseRestore()
            }
        }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    /// Android keeps `noticeOrigin` after a failed return and offers to stay on the reminder's
    /// target instead.
    private func failReturn(_ pending: NoticeReturn, message: String) {
        showWorkError(message, stay: { [weak self] in
            guard let self, self.noticeReturn?.visit == pending.visit else { return }
            self.noticeReturn = nil
            self.currentNavigation?.popToRootViewController(animated: true)
        })
    }

    // MARK: Errors

    /// Android's "操作未完成" dialog; `stay` adds its "留在当前目标" choice.
    func showWorkError(_ message: String, stay: (@MainActor () -> Void)? = nil) {
        let host = topPresented
        let alert = UIAlertController(title: "操作未完成", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        if let stay {
            alert.addAction(UIAlertAction(title: "留在当前目标", style: .default) { _ in stay() })
        }
        host.present(alert, animated: true)
    }

    var topPresented: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

extension UIViewController {
    /// The signed-in shell hosting this page, if any.
    var shell: MainTabBarController? {
        var current: UIViewController? = self
        while let controller = current {
            if let shell = controller as? MainTabBarController { return shell }
            current = controller.parent ?? controller.presentingViewController
        }
        return nil
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
