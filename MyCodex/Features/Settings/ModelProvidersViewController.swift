import UIKit

/// Android `ModelProvidersPage`: the providers saved in the computer's authentication center and
/// switching between them. Adding, editing and signing in stay on the computer.
@MainActor
final class ModelProvidersViewController: SettingsListController, ReconnectingPage {
    private let store: ModelProvidersStore
    private let initialContext: RemoteContext
    private var model: ModelProvidersModel
    private weak var question: UIAlertController?
    private var announced: String?
    private lazy var availability: ContextAvailability = {
        let availability = ContextAvailability(context: initialContext) { [weak self] _ in self?.repaint() }
        availability.reconnected = { [weak self] next in self?.adopt(next) }
        return availability
    }()
    /// Explicit connection check; by default the environment's current context decides.
    var isCurrent: (@MainActor () -> Bool)? { didSet { availability.isCurrent = isCurrent } }

    init(context: RemoteContext, store: ModelProvidersStore) {
        initialContext = context; self.store = store; model = store.model(for: context)
        super.init(title: "模型提供商")
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    override func viewDidLoad() {
        super.viewDidLoad()
        refreshControl = UIRefreshControl(); refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(modelChanged(_:)), name: .modelProvidersChanged, object: nil)
        refresh()
        repaint()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        availability.follow(shell?.environment)
    }

    /// The same target reconnected: read the list again through the new connection.
    private func adopt(_ next: RemoteContext) {
        model = store.model(for: next)
        // The computer may have changed meanwhile, so a question asked before that is not valid any more.
        question?.dismiss(animated: true)
        if isViewLoaded { model.refresh() }
    }
    @objc private func refresh() {
        if availability.current { model.refresh() } else { refreshControl?.endRefreshing() }
    }
    @objc private func modelChanged(_ notification: Notification) {
        guard notification.object as? ModelProvidersModel === model else { return }
        repaint()
    }

    private var busy: Bool { model.loading || model.switchingTo != nil }
    private var canSwitch: Bool {
        availability.current && !busy && model.errorCode == nil && model.snapshot?.reconnectRequired == false
    }
    private var statusText: String {
        if let target = model.switchingTo { return ModelProvidersText.switching(target) }
        if !availability.current { return "电脑尚未连接，连接后会刷新列表。" }
        if model.loading { return "正在刷新..." }
        return model.switchStatus ?? ModelProvidersText.status(model.snapshot, errorCode: model.errorCode)
    }

    private func repaint() {
        guard isViewLoaded else { return }
        if !availability.current { question?.dismiss(animated: true) }
        if !busy { refreshControl?.endRefreshing() }
        let outdated = model.errorCode != nil, status = statusText
        var sections = [Section(title: availability.context.binding.displayName, rows: [Row(id: "status", title: status)])]
        if let providers = model.snapshot?.providers, !providers.isEmpty {
            sections.append(Section(title: "", rows: providers.map { row($0, outdated: outdated) }))
        }
        sections.append(Section(title: "", rows: [Row(id: "refresh", title: "刷新", action: { [weak self] in self?.refresh() }, command: true,
                                                      enabled: !busy && availability.current)]))
        render(sections)
        guard status != announced else { return }
        // The first rendering is part of the page itself; a refresh is announced by its result.
        if announced != nil, status != "正在刷新...", viewIfLoaded?.window != nil {
            UIAccessibility.post(notification: .announcement,
                                 argument: NSAttributedString(string: status, attributes: [.accessibilitySpeechQueueAnnouncement: true]))
        }
        announced = status
    }

    private func row(_ provider: ModelProvider, outdated: Bool) -> Row {
        Row(id: "provider." + provider.id, title: provider.name, detail: ModelProvidersText.detail(provider, outdated: outdated),
            action: provider.canSwitch ? { @MainActor [weak self] () -> Void in self?.confirm(provider) } : nil, enabled: canSwitch, selected: provider.current && !outdated)
    }

    private func confirm(_ provider: ModelProvider) {
        guard canSwitch, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "切换提供商", message: "在「\(availability.context.binding.displayName)」上切换到「\(provider.name)」。" + ModelProvidersText.confirmation,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "切换", style: .default) { [weak self] _ in self?.confirmed(provider) })
        question = alert
        present(alert, animated: true)
    }

    /// The list may have been refreshed while the question was open.
    func confirmed(_ provider: ModelProvider) {
        // The status line already says that the list is outdated or the computer must reconnect.
        if !canSwitch { if !busy { model.report(nil) } }
        else if model.snapshot?.providers.contains(provider) == true { model.switchTo(provider) }
        else { model.report(ModelProvidersText.listChanged) }
        // A provider chosen further down still shows its progress; VoiceOver hears it and keeps its place.
        if !UIAccessibility.isVoiceOverRunning { tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .none, animated: true) }
    }
}
