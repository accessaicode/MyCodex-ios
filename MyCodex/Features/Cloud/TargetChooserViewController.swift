import UIKit

/// Target switcher sheet: paired computers and their shared targets, current computer first.
/// Mirrors Android `TargetChooser`.
@MainActor
final class TargetChooserViewController: ComputerListViewController {
    let environment: AppEnvironment
    let onManage: @MainActor () -> Void
    /// Called after the sheet is gone, so focus can return to the target title.
    var onClosed: (@MainActor () -> Void)?
    /// Called after a chosen target connected, with the target selected before.
    var onConnected: (@MainActor (BindingID?) -> Void)?
    private var peers: [CloudPeer] = []
    private var targets: [CloudTarget] = []
    private var loading = true
    private var busy = false
    private var error = ""
    private var loadTask: Task<Void, Never>?
    private var appeared = false
    private var focusRestored = false
    private var announcedText = ""

    init(environment: AppEnvironment, onManage: @escaping @MainActor () -> Void) {
        self.environment = environment
        self.onManage = onManage
        super.init()
        title = "切换目标"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit { loadTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.accessibilityIdentifier = "targets.list"
        let close = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in self?.close() })
        close.accessibilityIdentifier = "targets.close"
        navigationItem.rightBarButtonItem = close
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
        load()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        restoreFocus()
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    @objc private func environmentChanged() { render() }

    private func close() { presentingViewController?.dismiss(animated: true) }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if navigationController?.isBeingDismissed == true || isBeingDismissed { onClosed?() }
    }

    private func load() {
        loadTask?.cancel()
        loading = true
        render()
        let cloud = environment.cloud
        loadTask = Task { [weak self] in
            let result: Result<([CloudPeer], [CloudTarget]), any Error>
            do { result = .success((try await cloud.peers(), try await cloud.targets())) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let (nextPeers, nextTargets)):
                // Rows are keyed by ID; a repeated entry must not reach the list twice.
                self.peers = nextPeers.uniqued(by: \.id)
                self.targets = nextTargets.uniqued(by: \.id)
                self.error = ""
            case .failure(let error):
                self.error = CloudErrorText.describe(error)
            }
            self.loading = false
            self.render()
            self.restoreFocus()
        }
    }

    private func choose(_ target: CloudTarget) {
        guard !busy, !environment.switching else { return }
        busy = true
        error = ""
        render()
        // A target chosen further down still shows its progress; VoiceOver hears it and keeps its place.
        if !UIAccessibility.isVoiceOverRunning, tableView.numberOfSections > 0 {
            tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: true)
        }
        let previous = environment.binding?.id
        Task { [weak self] in
            guard let self else { return }
            let failure: String?
            if target.id == self.environment.binding?.hostId, self.environment.isReady { failure = nil }
            else { failure = await self.environment.connect(to: target) }
            self.busy = false
            if let failure {
                self.error = failure == self.environment.membershipNotice ? "" : failure
                self.render()
            } else {
                self.render()
                self.close()
                self.onConnected?(previous)
            }
        }
    }

    /// VoiceOver starts on the current target, once the list and the sheet are both ready.
    private func restoreFocus() {
        guard appeared, !loading, !focusRestored, let current = environment.binding?.hostId else { return }
        focusRestored = true
        guard let element = accessibilityElement(forRow: "target/" + current) else { return }
        UIAccessibility.post(notification: .layoutChanged, argument: element)
    }

    private func render() {
        guard isViewLoaded else { return }
        let switching = environment.switching
        let current = environment.binding?.hostId
        var actions: [String: @MainActor () -> Void] = [:]
        var status: [ComputerRow] = []
        if loading || busy || switching { status.append(ComputerRow(id: "progress", kind: .progress)) }
        if environment.canCancelSwitch {
            // Android Back cancels a running switch and reconnects the previous target.
            status.append(ComputerRow(id: "cancelSwitch", kind: .action, title: "取消切换",
                                      accessibilityLabel: environment.switchingTargetName.map { "取消切换到 \($0)" }))
            actions["cancelSwitch"] = { [weak self] in self?.environment.cancelSwitch() }
        }
        // Progress of the switch, such as waiting for the computer to open MyCodex.
        if switching, !environment.stateText.isEmpty { status.append(ComputerRow(id: "state", kind: .text, title: environment.stateText)) }
        let message = error.isEmpty && !busy ? environment.membershipNotice ?? "" : error
        if !message.isEmpty {
            status.append(ComputerRow(id: "error", kind: .text, title: message))
            if !busy && !loading && !error.isEmpty {
                status.append(ComputerRow(id: "reload", kind: .action, title: "重新加载"))
                actions["reload"] = { [weak self] in self?.load() }
            }
        }
        let spoken = switching ? environment.stateText : message
        if spoken != announcedText {
            announce(spoken)
            announcedText = spoken
        }
        var sections = status.isEmpty ? [] : [ComputerSection(id: "status", heading: nil, rows: status)]

        let computer = targets.first { $0.id == current }?.computerId
        var seen = Set<String>()
        let candidates = peers.filter { ($0.state == "approved" || $0.limitedAccess) && seen.insert($0.id).inserted }
        let paired = candidates.filter { $0.id == computer } + candidates.filter { $0.id != computer }
        if paired.isEmpty, !loading, error.isEmpty {
            sections.append(ComputerSection(id: "empty", heading: nil,
                                            rows: [ComputerRow(id: "empty", kind: .text, title: "还没有已配对的电脑。")]))
        }
        for peer in paired {
            let owned = targets.approved(for: peer.id)
            let name = paired.filter { $0.name == peer.name }.count > 1 ? peer.label : peer.name
            var rows: [ComputerRow] = []
            if !peer.online { rows.append(ComputerRow(id: peer.id + "/offline", kind: .hint, title: "请在这台电脑上打开 MyCodex。" + CloudError.wakeHint)) }
            if owned.isEmpty { rows.append(ComputerRow(id: peer.id + "/none", kind: .hint, title: "在电脑上编辑目标，勾选“允许远程控制”。")) }
            for target in owned.filter({ $0.id == current }) + owned.filter({ $0.id != current }) {
                let selected = target.id == current
                let id = "target/" + target.id
                rows.append(ComputerRow(id: id, kind: .choice, title: target.displayName,
                                        enabled: peer.online && !busy && !switching, selected: selected))
                actions[id] = { [weak self] in self?.choose(target) }
            }
            sections.append(ComputerSection(id: "peer/" + peer.id, heading: name + (peer.online ? "" : " · 离线"), rows: rows))
        }

        sections.append(ComputerSection(id: "manage", heading: nil, rows: [
            ComputerRow(id: "manage", kind: .choice, title: "管理电脑", subtitle: "配对与授权", enabled: !busy && !switching),
        ]))
        actions["manage"] = { [weak self] in
            guard let self, !self.busy, !self.environment.switching else { return }
            self.onManage()
        }
        render(sections, actions: actions)
    }
}
