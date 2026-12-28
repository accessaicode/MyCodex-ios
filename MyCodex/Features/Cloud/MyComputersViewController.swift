import UIKit

/// My Computers: paired computers, their shared targets, invitations and revocation.
/// Mirrors Android `CloudDirectoryPage`.
@MainActor
final class MyComputersViewController: ComputerListViewController {
    let environment: AppEnvironment
    private var peers: [CloudPeer] = []
    private var targets: [CloudTarget] = []
    private var lastTargets: [String: String] = [:]
    private var loaded = false
    /// The computer whose targets are listed.
    private var selected: String?
    /// After this phone invites or accepts, the computer whose preferred target opens once it is approved and online.
    private var awaiting: String?
    private var status = ""
    private var refreshError = ""
    private var progress = ""
    private var busy = false
    /// Bumped by every user action; a refresh started before it is discarded.
    private var revision: UInt64 = 0
    private var visible = false
    private var poll: Task<Void, Never>?
    private var announcedMessage: String?
    private var announcedRefreshError: String?
    /// The pairing state the open revoke confirmation was shown for (Android `removal`).
    private var removal: PendingRemoval?
    private weak var removalAlert: UIAlertController?
    /// How often the list is read while the page is shown (Android: every four seconds).
    var pollInterval: Duration = .seconds(4)

    init(environment: AppEnvironment, initialComputer: String?) {
        self.environment = environment
        selected = initialComputer.flatMap { $0.isEmpty ? nil : $0 }
        awaiting = selected
        super.init()
        title = "我的电脑"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit { poll?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.accessibilityIdentifier = "computers.list"
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
        render()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !visible, let notice = environment.membershipNotice, announcedMessage == notice { announce(notice) }
        visible = true
        updatePolling()
        // This page lists invitations itself; one found on another page is stale here.
        shell?.monitor?.directoryShown()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        visible = false
        updatePolling()
        // Android Back from My Computers also cancels a running switch.
        if isMovingFromParent, environment.canCancelSwitch { environment.cancelSwitch() }
    }

    /// Shows a computer the user just accepted or invited elsewhere and opens it once it is ready.
    func focus(computer: String) {
        guard !computer.isEmpty else { return }
        selected = computer
        awaiting = computer
        render()
        scrollToSection(computer)
        checkAwaiting()
    }

    @objc private func environmentChanged() {
        updatePolling()
        render()
        checkAwaiting()
    }

    private var enabled: Bool { !busy && !environment.switching }

    // MARK: Polling

    private func updatePolling() {
        let active = visible && environment.signedIn && environment.isForeground
        if active, poll == nil {
            poll = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.pollOnce()
                    guard let interval = self?.pollInterval else { return }
                    try? await Task.sleep(for: interval)
                }
            }
        } else if !active, let task = poll {
            task.cancel()
            poll = nil
        }
    }

    private func pollOnce() async {
        guard !busy, !environment.switching else { return }
        let started = revision
        do { try await refresh() }
        catch {
            guard !Task.isCancelled, !(error is CancellationError), started == revision else { return }
            refreshError = CloudErrorText.describe(error, network: "无法刷新电脑列表，请检查网络。")
            render()
        }
    }

    private func refresh() async throws {
        let started = revision
        let cloud = environment.cloud
        let nextPeers = try await cloud.peers()
        let nextTargets = try await cloud.targets()
        var last: [String: String] = [:]
        for peer in nextPeers { last[peer.id] = await cloud.lastTarget(computer: peer.id) }
        try Task.checkCancellation()
        guard started == revision else { return }
        // Rows are keyed by ID; a repeated entry must not reach the list twice.
        peers = nextPeers.uniqued(by: \.id)
        targets = nextTargets.uniqued(by: \.id)
        lastTargets = last
        loaded = true
        refreshError = ""
        checkRemoval()
        render()
        checkAwaiting()
    }

    // MARK: Actions

    private func submit(progress: String = "", _ action: @escaping @MainActor () async throws -> Void) {
        guard enabled else { return }
        busy = true
        self.progress = progress
        let owner = environment.accountRevision
        revision &+= 1
        status = ""
        render()
        Task { [weak self] in
            do { try await action() }
            catch is CancellationError { }
            catch {
                if let self, self.environment.accountRevision == owner, self.environment.membershipFailure(error) == nil {
                    self.status = CloudErrorText.describe(error, network: "无法访问 MyCodex 云服务，请检查网络后重试。")
                }
            }
            guard let self else { return }
            self.busy = false
            self.progress = ""
            self.render()
            self.checkAwaiting()
        }
    }

    private func open(_ target: CloudTarget) async throws {
        awaiting = nil
        selected = target.computerId
        progress = "正在核对 \(target.label) 的访问权限…"
        render()
        // Android: a target that can no longer be selected is an authorization failure.
        guard target.approved else { throw CloudError(status: 403, code: "forbidden") }
        let previous = environment.binding?.id
        let host = navigationController
        let failure = await environment.connect(to: target)
        status = failure == environment.membershipNotice ? "" : failure ?? ""
        // The connected target becomes this computer's last-used target.
        lastTargets[target.computerId] = await environment.cloud.lastTarget(computer: target.computerId)
        // Like Android `selectDevice`, a connected target leaves My Computers for its work.
        if failure == nil { (shell ?? host?.shell)?.landAfterSelection(previous: previous, leaving: self, in: host) }
    }

    /// Android `LaunchedEffect(awaiting, peers, targets, enabled)`.
    private func checkAwaiting() {
        guard enabled, let computer = awaiting,
              peers.contains(where: { $0.id == computer && $0.state == "approved" }) else { return }
        awaiting = nil
        selected = computer
        let target = targets.approved(for: computer).preferred(lastTarget: lastTargets[computer])
        if let target, peers.contains(where: { $0.id == computer && $0.online }) {
            submit { [weak self] in try await self?.open(target) }
        } else {
            render()
        }
    }

    private func openComputer(_ peer: CloudPeer, owned: [CloudTarget]) {
        submit { [weak self] in
            guard let self else { return }
            self.selected = peer.id
            self.awaiting = nil
            let preferred = owned.preferred(lastTarget: await self.environment.cloud.lastTarget(computer: peer.id))
            if !peer.online { self.status = "电脑已离线，请在 \(peer.label) 上打开 MyCodex。" + CloudError.wakeHint }
            else if let preferred { try await self.open(preferred) }
        }
    }

    private func pair(_ peer: CloudPeer, accepting: Bool) {
        submit(progress: accepting ? "正在接受配对邀请…" : "正在请求配对…") { [weak self] in
            guard let self else { return }
            self.selected = peer.id
            self.awaiting = nil
            let owner = self.environment.accountRevision
            try await self.environment.cloud.pair(peer, action: accepting ? "accept" : "invite")
            guard owner == self.environment.accountRevision else { return }
            self.awaiting = peer.id
            try await self.refresh()
        }
    }

    private func confirmRevoke(_ peer: CloudPeer) {
        guard enabled, presentedViewController == nil else { return }
        let pending = PendingRemoval(peer)
        let message = peer.limitedAccess ? "这台手机将失去 \(peer.label) 先前授权的所有目标。"
            : peer.state == "approved" ? "这台手机将失去 \(peer.label) 的所有目标。"
            : "确认处理与 \(peer.label) 的连接邀请？"
        let alert = UIAlertController(title: "\(peer.revokeAction)？", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "返回", style: .cancel) { [weak self] _ in self?.removal = nil })
        alert.addAction(UIAlertAction(title: peer.revokeAction, style: .destructive) { [weak self] _ in
            self?.removal = nil
            self?.revoke(pending)
        })
        removal = pending
        removalAlert = alert
        present(alert, animated: true)
    }

    /// Android `LaunchedEffect(removal, peers)`: a poll showing that the computer accepted,
    /// re-invited or removed the pairing closes the confirmation, which was about the old state.
    private func checkRemoval() {
        guard let pending = removal, peers.currentRemoval(pending) == nil else { return }
        removal = nil
        status = pending.changedText
        if let alert = removalAlert, presentedViewController === alert, !alert.isBeingDismissed { dismiss(animated: true) }
        removalAlert = nil
    }

    /// The server revokes whatever state carries the request ID, so the list is read again first
    /// and only the state the confirmation showed is revoked (Android's confirm button).
    func revoke(_ pending: PendingRemoval) {
        submit { [weak self] in
            guard let self else { return }
            self.awaiting = nil
            let latest = try await self.environment.cloud.peers()
            if let current = latest.currentRemoval(pending) {
                try await self.environment.cloud.pair(current, action: "revoke")
            } else {
                self.peers = latest.uniqued(by: \.id)
                self.status = pending.changedText
            }
            try await self.refresh()
        }
    }

    // MARK: Rendering

    private func render() {
        guard isViewLoaded else { return }
        var actions: [String: @MainActor () -> Void] = [:]
        var sections = [ComputerSection(id: "status", heading: nil, rows: statusRows())]
        actions["cancelSwitch"] = { [weak self] in self?.environment.cancelSwitch() }
        let enabled = self.enabled
        var seen = Set<String>()
        for peer in peers where seen.insert(peer.id).inserted {
            let owned = targets.approved(for: peer.id)
            let id = peer.id
            var rows: [ComputerRow] = []
            if peer.state == "revoked" { rows.append(ComputerRow(id: id + "/revoked", kind: .text, title: "已解除配对。")) }
            if peer.limitedAccess {
                rows.append(ComputerRow(id: id + "/limited", kind: .text, title: "这台手机可以使用以前单独授权的目标。整机配对需要双方同意。"))
            }
            if peer.state == "incoming" {
                rows.append(ComputerRow(id: id + "/incoming", kind: .text, title: "同意后，这台手机可访问该电脑共享的所有目标。"))
            }
            if peer.state == "approved" || !owned.isEmpty {
                let action = peer.state == "approved" ? "打开电脑" : "打开已授权目标"
                // The section heading names the computer, so its buttons do not repeat it.
                rows.append(ComputerRow(id: id + "/open", kind: .action, title: action, enabled: enabled))
                actions[id + "/open"] = { [weak self] in self?.openComputer(peer, owned: owned) }
                if owned.count > 1 {
                    rows.append(ComputerRow(id: id + "/switch", kind: .action, title: "切换目标", enabled: enabled))
                    actions[id + "/switch"] = { [weak self] in
                        guard let self, self.enabled else { return }
                        self.awaiting = nil
                        self.selected = peer.id
                        self.render()
                    }
                }
                if peer.id == selected {
                    if owned.isEmpty {
                        rows.append(ComputerRow(id: id + "/none", kind: .hint, title: "电脑暂未共享目标。请在电脑上编辑目标，勾选“允许远程控制”。"))
                    }
                    let last = lastTargets[peer.id]
                    let ordered = owned.filter { $0.id == last } + owned.filter { $0.id != last }
                    for target in ordered {
                        let rowID = id + "/target/" + target.id
                        let title = target.displayName + (target.id == last && owned.count > 1 ? "（上次使用）" : "")
                        rows.append(ComputerRow(id: rowID, kind: .choice, title: title, enabled: enabled && peer.online))
                        actions[rowID] = { [weak self] in self?.submit { [weak self] in try await self?.open(target) } }
                    }
                }
            }
            switch peer.state {
            case "approved": break
            case "outgoing":
                rows.append(ComputerRow(id: id + "/outgoing", kind: .text, title: "已请求整机配对，等待电脑确认。"))
            default:
                let accepting = peer.state == "incoming"
                let action = accepting ? "接受整机配对邀请" : peer.state == "revoked" ? "重新请求配对" : "请求整机配对"
                rows.append(ComputerRow(id: id + "/pair", kind: .action, title: action, enabled: enabled))
                actions[id + "/pair"] = { [weak self] in self?.pair(peer, accepting: accepting) }
            }
            if peer.canRevoke {
                rows.append(ComputerRow(id: id + "/revoke", kind: .destructive, title: peer.revokeAction, enabled: enabled))
                actions[id + "/revoke"] = { [weak self] in self?.confirmRevoke(peer) }
            }
            sections.append(ComputerSection(id: id, heading: peer.label + (peer.online ? " · 在线" : " · 离线"), rows: rows))
        }
        if peers.isEmpty {
            if loaded {
                sections.append(ComputerSection(id: "empty", heading: nil,
                                                rows: [ComputerRow(id: "empty", kind: .text, title: "请在电脑上打开 MyCodex，并登录同一账号。")]))
            } else if refreshError.isEmpty {
                // Android: until the first list arrives the page says it is reading it.
                sections.append(ComputerSection(id: "empty", heading: nil, rows: [
                    ComputerRow(id: "loadingProgress", kind: .progress),
                    ComputerRow(id: "loading", kind: .text, title: "正在读取电脑列表…"),
                ]))
            }
        }
        render(sections, actions: actions)
    }

    private func statusRows() -> [ComputerRow] {
        let switching = environment.switching
        let binding = environment.binding
        let name = targets.first { $0.id == binding?.hostId }?.label ?? binding?.displayName
        let current = name.map { "当前目标：\($0)" + (switching ? "" : environment.isReady ? "，已连接。" : "，未连接。") }
            ?? "当前尚未选择目标。"
        var rows = [ComputerRow(id: "current", kind: .text, title: current)]
        if switching || !progress.isEmpty { rows.append(ComputerRow(id: "progress", kind: .progress)) }
        if environment.canCancelSwitch {
            // Android Back cancels a running switch and reconnects the previous target.
            rows.append(ComputerRow(id: "cancelSwitch", kind: .action, title: "取消切换",
                                    accessibilityLabel: environment.switchingTargetName.map { "取消切换到 \($0)" }))
        }
        let message = switching ? environment.stateText : !progress.isEmpty ? progress : !status.isEmpty ? status : passiveState
        if !message.isEmpty { rows.append(ComputerRow(id: "message", kind: .text, title: message)) }
        let showsRefreshError = !refreshError.isEmpty && !switching && progress.isEmpty
        if showsRefreshError { rows.append(ComputerRow(id: "refreshError", kind: .text, title: refreshError)) }

        // Live region: read changed status once; the first rendering is part of the page itself.
        if visible, announcedMessage != nil, message != announcedMessage { announce(message) }
        announcedMessage = message
        let visibleError = showsRefreshError ? refreshError : ""
        if announcedRefreshError != nil, visibleError != announcedRefreshError { announce(visibleError) }
        announcedRefreshError = visibleError
        return rows
    }

    /// Connection state when nothing else is reported. The current-target line already says
    /// "已连接" or that no target is selected, so those states add no second line.
    private var passiveState: String {
        if let notice = environment.membershipNotice { return notice }
        if environment.isReady { return "" }
        let text = environment.stateText
        return environment.binding == nil && text == "请选择目标" ? "" : text
    }
}

/// The pairing state a revoke confirmation was opened for (Android `PendingRemoval`).
struct PendingRemoval: Equatable {
    let id: String
    let request: String
    let state: String
    let label: String

    init(_ peer: CloudPeer) { id = peer.id; request = peer.request; state = peer.state; label = peer.label }

    var changedText: String { "\(label) 的配对状态已变化，请确认后重新操作。" }
}

extension Array where Element == CloudPeer {
    /// The peer the confirmation still applies to, or nil after the computer accepted, re-invited
    /// or removed it (Android `currentRemoval`).
    func currentRemoval(_ pending: PendingRemoval) -> CloudPeer? {
        first { $0.id == pending.id && $0.request == pending.request && $0.state == pending.state && $0.canRevoke }
    }
}
