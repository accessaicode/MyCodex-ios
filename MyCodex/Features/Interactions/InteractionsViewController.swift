import UIKit

/// The pending requests of the current target. After the same target reconnects the list follows
/// the new connection's store instead of going stale (`ReconnectingPage`).
@MainActor
final class InteractionsViewController: UITableViewController, ReconnectingPage {
    private var context: RemoteContext
    private var active: Bool
    private lazy var store = makeStore(for: context)
    private lazy var availability: ContextAvailability = {
        let availability = ContextAvailability(context: context) { [weak self] connected in self?.connectionChanged(connected) }
        availability.reconnected = { [weak self] next in self?.adopt(next) }
        return availability
    }()
    private var observerID: UUID?
    private var source: InteractionListDataSource!
    private var task: Task<Void, Never>?
    private let status = UILabel()
    private var focusRequestID: String?
    /// Recent conversations, to name a request's conversation; the shell's when not set.
    var recents: RecentSessionStore?
    init(context: RemoteContext) {
        self.context = context; active = ContextAvailability.isCurrent(context, environment: nil)
        super.init(style: .insetGrouped)
    }
    /// Opens the detail of `focusRequestID` once the pending list confirms it (in-chat row, reminders).
    convenience init(context: RemoteContext, focusRequestID: String?) {
        self.init(context: context); self.focusRequestID = focusRequestID
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        let task = task, observerID = observerID, shared = context.interactionStore
        task?.cancel()
        if let observerID, let shared { Task { @MainActor in shared.removeObserver(observerID) } }
        NotificationCenter.default.removeObserver(self)
    }
    private func makeStore(for context: RemoteContext) -> InteractionStore {
        context.interactionStore ?? InteractionStore(gateway: context.gateway, hostName: context.binding.hostName, isCurrent: { [weak self] in self?.active == true })
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "待处理交互"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "刷新", style: .plain, target: self, action: #selector(refresh))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Interaction")
        source = InteractionListDataSource(tableView: tableView) { [weak self] table, path, id in
            guard let request = self?.store.request(id) else { return nil }
            let cell = table.dequeueReusableCell(withIdentifier: "Interaction", for: path)
            var content = cell.defaultContentConfiguration()
            content.text = request.title; content.secondaryText = self?.rowDetail(request)
            content.textProperties.numberOfLines = 0; content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content; cell.accessoryType = .disclosureIndicator
            cell.accessibilityIdentifier = "interaction-row-" + request.id.requestID
            return cell
        }
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 88
        status.numberOfLines = 0; status.font = .preferredFont(forTextStyle: .body); status.adjustsFontForContentSizeCategory = true
        status.textAlignment = .center
        refreshControl = UIRefreshControl(); refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        observerID = store.observe { [weak self] in self?.render() }
        active = availability.current
        refresh()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        availability.follow(shell?.environment)
        // A conversation opened meanwhile may now name a request's conversation.
        if let source {
            var snapshot = source.snapshot()
            snapshot.reconfigureItems(snapshot.itemIdentifiers)
            source.apply(snapshot, animatingDifferences: false)
        }
    }
    /// Android's pending reminder rows show the title and the target; the conversation's title is
    /// added when known (never its ID).
    private func rowDetail(_ request: PendingInteraction) -> String? {
        let binding = context.binding
        let title = (recents ?? shell?.environment.recents)?.sessionTitle(account: binding.id.tenantId, target: binding.hostId,
                                                                          session: request.sessionID)
        return PendingRequestRow.detail(targetName: binding.displayName, sessionTitle: title)
    }
    private func connectionChanged(_ connected: Bool) {
        guard !connected else { return }
        active = false; task?.cancel(); task = nil
        if context.interactionStore == nil { store.invalidate() }
        render()
    }
    /// The same target reconnected: show the new connection's pending requests.
    private func adopt(_ next: RemoteContext) {
        let previous = context.interactionStore == nil ? store : nil
        if let observerID { store.removeObserver(observerID) }
        context = next
        store = makeStore(for: next)
        previous?.invalidate()
        observerID = store.observe { [weak self] in self?.render() }
        active = true; task?.cancel(); task = nil
        render()
        refresh()
    }
    @objc private func refresh() {
        guard task == nil, active else { refreshControl?.endRefreshing(); return }
        task = Task { [weak self] in
            guard let self else { return }
            await self.store.start()
            self.task = nil; self.refreshControl?.endRefreshing()
        }
    }
    private func render() {
        let rows = active ? store.requests : []
        source.footer = active ? store.errorText ?? store.statusText : nil
        var snapshot = NSDiffableDataSourceSnapshot<Int, InteractionKey>()
        snapshot.appendSections([0]); snapshot.appendItems(rows.map(\.id))
        let existing = Set(source.snapshot().itemIdentifiers)
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(existing.contains))
        source.apply(snapshot, animatingDifferences: !UIAccessibility.isReduceMotionEnabled)
        navigationItem.rightBarButtonItem?.isEnabled = active && !store.loading
        let text = !active ? "连接电脑后核对待处理交互。"
            : store.errorText ?? (store.loading || store.awaitingRecheck ? "正在读取待处理请求…" : store.statusText ?? "当前没有待处理请求。")
        if rows.isEmpty { status.text = text; tableView.backgroundView = status }
        else { tableView.backgroundView = nil }
        if !store.loading { refreshControl?.endRefreshing() }
        if let focusRequestID, store.ready, navigationController?.topViewController === self,
           let request = rows.first(where: { $0.id.requestID == focusRequestID }) {
            self.focusRequestID = nil
            navigationController?.pushViewController(detail(request), animated: false)
        }
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard active, let id = source.itemIdentifier(for: indexPath), let request = store.request(id) else { return }
        navigationController?.pushViewController(detail(request), animated: true)
    }
    private func detail(_ request: PendingInteraction) -> InteractionDetailViewController {
        let detail = InteractionDetailViewController(request: request, store: store)
        detail.context = context
        return detail
    }

}

/// One request. Shown over the chat (Android's dialog) or from the list; after the same target
/// reconnects it follows the new connection's store and keeps the typed answers.
@MainActor
final class InteractionDetailViewController: UIViewController, ReconnectingPage {
    private let original: PendingInteraction
    private var store: InteractionStore
    /// The connection the request was read from. Lets the page follow a reconnect to the same target.
    var context: RemoteContext?
    private let stack = UIStackView()
    private let status = UILabel()
    private let actions = UIStackView()
    private var responseButtons: [UIButton] = []
    private var questionViews: [ToolQuestionView] = []
    private var observerID: UUID?
    private var task: Task<Void, Never>?
    private var completionAnnounced = false
    private var updateAnnounced = false
    /// Laid out as the dialog over the chat (see `opensOverChat`); decided when the view loads.
    private var overChat = false
    /// "核对状态" on the page pushed from the pending list; the dialog over the chat has none.
    private var refreshButton: UIButton?
    private var details: InteractionDetailsTextView?
    init(request: PendingInteraction, store: InteractionStore) { original = request; self.store = store; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        let task = task, observerID = observerID, store = store
        task?.cancel()
        if let observerID { Task { @MainActor in store.removeObserver(observerID) } }
    }
    /// Presented over the chat rather than pushed on the list.
    private var presentedOverChat: Bool { navigationController?.viewControllers.first === self && presentingViewController != nil }
    /// Laid out as Android's dialog over the chat: the root of its own navigation (the chat wraps
    /// it before presenting), without "核对状态". It still names the target (see `viewDidLoad`).
    private var opensOverChat: Bool { navigationController.map { $0.viewControllers.first === self } ?? false }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = original.title; view.backgroundColor = .systemBackground
        overChat = opensOverChat
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false; scroll.keyboardDismissMode = .interactive
        scroll.accessibilityIdentifier = "interaction.content"
        stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll); scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20), stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)])
        // Unlike Android's dialog, the page always names the computer: over the chat the sheet hides
        // the chat, and an approval must say where its command would run.
        let target = context?.binding.displayName ?? store.hostName
        if !target.isEmpty {
            let label = UILabel(); label.text = "目标：" + target; label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: .subheadline); label.adjustsFontForContentSizeCategory = true
            label.textColor = AppColors.mutedText; label.accessibilityIdentifier = "interaction-target"
            stack.addArrangedSubview(label); stack.setCustomSpacing(8, after: label)
        }
        // Android: a question dialog shows its header unless it only repeats the title; plans and
        // questions show no summary, approvals show it when it adds to the question.
        let question = original.question.trimmingCharacters(in: .whitespacesAndNewlines)
        if original.id.kind != .tool || question != original.title.trimmingCharacters(in: .whitespacesAndNewlines) {
            addText(original.question, style: .body)
        }
        if let summary = original.distinctSummary { addSelectableText(summary) }
        if let details = original.details, !details.isEmpty {
            // Android `RemoteRequestDetails`; a plan's text follows the question directly.
            addReadableDetails(details, heading: original.id.kind == .plan ? nil : "详细信息", monospaced: original.id.kind != .plan)
        }
        if original.id.kind == .tool {
            let drafts = store.answerDraft(original.id)
            for question in original.questions {
                let field = ToolQuestionView(question: question, draft: drafts[question.id] ?? ToolAnswerDraft())
                field.changed = { [weak self] draft in
                    guard let self else { return }; self.store.saveAnswerDraft(self.original.id, question: question.id, draft: draft)
                }
                questionViews.append(field); stack.addArrangedSubview(field)
            }
        }
        // Android puts these notes above the status, inside the dialog text.
        if original.id.kind == .unsupported {
            addText("此主机交互暂不支持，请在电脑端处理。不会自动选择或提交答案。", style: .body)
        } else if original.id.kind != .tool, original.choices.isEmpty {
            addText("电脑没有提供可在手机上选择的操作。请在电脑上处理，或更新 Windows 版 MyCodex 后重新打开。", style: .body)
        }
        status.numberOfLines = 0; status.font = .preferredFont(forTextStyle: .body); status.adjustsFontForContentSizeCategory = true
        status.accessibilityIdentifier = "interaction-status"; stack.addArrangedSubview(status)
        if !overChat {
            let refresh = NativeUI.button("核对状态") { [weak self] in self?.refresh() }
            refreshButton = refresh; stack.addArrangedSubview(refresh)
        }
        actions.axis = .vertical; actions.spacing = 12; stack.addArrangedSubview(actions)
        // Android dialogs: confirming choices first (a wrapped dialog button row puts them on top),
        // then "稍后处理" and the declining choice.
        if original.id.kind == .tool {
            addAction("确定", identifier: "interaction-submit", style: .primary) { [weak self] in self?.submitAnswers() }
            addLater()
            addAction(original.cancelLabel, identifier: "interaction-cancel", style: .declining) { [weak self] in self?.cancelRequest() }
        } else if original.id.kind == .unsupported {
            addLater()
        } else {
            let dismissive: Set<String> = ["decline", "continue"]
            for choice in original.choices where !dismissive.contains(choice.id) { addChoice(choice) }
            addLater()
            for choice in original.choices where dismissive.contains(choice.id) { addChoice(choice) }
        }
        observerID = store.observe { [weak self] in self?.render() }
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged(_:)), name: .environmentChanged, object: nil)
        render()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let environment = shell?.environment { follow(environment) }
    }
    @objc private func environmentChanged(_ notification: Notification) {
        if let environment = notification.object as? AppEnvironment { follow(environment) }
    }
    private func follow(_ environment: AppEnvironment) {
        guard let context, let next = environment.reconnectedContext(for: context), let nextStore = next.interactionStore else { return }
        self.context = next
        if let observerID { store.removeObserver(observerID) }
        store = nextStore
        observerID = store.observe { [weak self] in self?.render() }
        task?.cancel(); task = nil
        render()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent, let observerID { store.removeObserver(observerID); self.observerID = nil }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Long details keep the answer buttons within reach: beyond most of a screen they scroll inside.
        details?.maximumHeight = max(200, (view.safeAreaLayoutGuide.layoutFrame.height * 0.6).rounded())
    }
    private func addText(_ text: String, style: UIFont.TextStyle) {
        let label = UILabel(); label.text = text; label.numberOfLines = 0; label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true; stack.addArrangedSubview(label)
    }
    /// Text that can be selected and copied, sized to its content (Android `SelectionContainer`).
    private func addSelectableText(_ text: String) {
        let view = UITextView(); view.text = text; view.isEditable = false; view.isSelectable = true; view.isScrollEnabled = false
        view.font = .preferredFont(forTextStyle: .body); view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear; view.textContainerInset = .zero; view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        stack.addArrangedSubview(view)
    }
    /// Android `RemoteRequestDetails`: a heading, then the full text in a box sized to it. Commands
    /// and technical details use a fixed-width font; a plan is prose.
    private func addReadableDetails(_ text: String, heading: String?, monospaced: Bool) {
        if let heading {
            let label = UILabel(); label.text = heading; label.numberOfLines = 0
            label.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
            label.adjustsFontForContentSizeCategory = true; label.accessibilityTraits = .header
            stack.addArrangedSubview(label); stack.setCustomSpacing(4, after: label)
        }
        let details = InteractionDetailsTextView(monospaced: monospaced); details.text = text
        details.accessibilityIdentifier = "interaction-details"
        stack.addArrangedSubview(details)
        self.details = details
    }
    private func addChoice(_ choice: InteractionChoice) {
        let style: ActionStyle = switch choice.id {
        case "allow_once", "execute": .primary
        case "decline": .declining
        default: .secondary
        }
        let button = addAction(choice.label, identifier: "interaction-choice-" + choice.id, style: style) { [weak self] in self?.submitChoice(choice.id) }
        button.tag = choice.enabled ? 1 : 0
    }
    /// Android "稍后处理": leaves the request pending and returns to where it was opened from.
    private func addLater() {
        let button = addAction("稍后处理", identifier: "interaction-later", style: .quiet) { [weak self] in self?.later() }
        responseButtons.removeAll { $0 === button }
    }
    private func later() {
        guard let navigation = navigationController else { dismiss(animated: true); return }
        if navigation.viewControllers.first === self { navigation.dismiss(animated: true) }
        else { navigation.popViewController(animated: true) }
    }
    /// How much an answer stands out: allowing once (or executing, submitting) is the page's main
    /// action, the wider permission is secondary, and putting it aside is the quietest.
    private enum ActionStyle { case primary, secondary, declining, quiet }
    @discardableResult private func addAction(_ title: String, identifier: String, style: ActionStyle, action: @escaping @MainActor () -> Void) -> UIButton {
        var config: UIButton.Configuration = switch style {
        case .primary: .accentFilled()
        case .secondary: .tinted()
        case .declining, .quiet: .plain()
        }
        if style == .declining {
            // Outlined: on a pale red fill the text falls below 4.5:1 in dark appearance.
            config.baseForegroundColor = AppColors.error
            config.background.strokeColor = AppColors.error; config.background.strokeWidth = 1
        }
        config.title = title; config.cornerStyle = .large
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
        config.titleLineBreakMode = .byWordWrapping
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.accessibilityIdentifier = identifier; button.tag = 1
        actions.addArrangedSubview(button); responseButtons.append(button); return button
    }
    private func render() {
        let pending = store.request(original.id)
        let enabled = store.canRespond(original.id) && pending == original
        for button in responseButtons { button.isEnabled = enabled && button.tag == 1 }
        // Refreshing a snapshot must not cancel marked text or discard a partially typed answer.
        let canEdit = store.current && pending == original && store.responseState(original.id) != .submitting
        for question in questionViews { question.setEnabled(canEdit) }
        refreshButton?.isEnabled = store.current && !store.loading
        if !store.current { status.text = "目标尚未连接。恢复连接后可继续处理这项请求。" }
        else if store.awaitingRecheck { status.text = store.errorText ?? "正在核对待处理交互…" }
        else if pending == nil {
            // Android closes the dialog over the chat once the request is no longer pending.
            if presentedOverChat, store.ready, !isBeingDismissed {
                UIAccessibility.post(notification: .announcement, argument: store.statusText ?? "该请求已处理或已失效。")
                dismiss(animated: true); return
            }
            status.text = overChat ? "该请求已处理或已失效。" : "该请求已处理或已失效。可以返回待处理列表。"
            if !completionAnnounced { completionAnnounced = true; UIAccessibility.post(notification: .announcement, argument: status.text) }
        } else if pending != original {
            // Android ignores a repeated request, so its dialog never changes under the user. Here the
            // answers stay disabled (they would apply to text not yet seen) until the page is reopened:
            // over the chat from the chat's request row, otherwise from the list.
            status.text = overChat ? "主机已更新该请求。请选择“稍后处理”，再从会话重新打开。" : "主机已更新该请求。请返回列表重新打开详情。"
            if !updateAnnounced { updateAnnounced = true; UIAccessibility.post(notification: .announcement, argument: status.text) }
        }
        else if store.responseState(original.id) == .submitting { status.text = "正在提交，请稍候。" }
        else { status.text = [store.statusText, store.errorText].compactMap { $0 }.joined(separator: "\n") }
        status.isHidden = status.text?.isEmpty != false
    }
    @objc private func refresh() { run { [store] in await store.start() } }
    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        task = Task { [weak self] in await action(); self?.task = nil }
    }
    private func submitChoice(_ id: String) { run { [store, original] in await store.respond(original.id, choice: id, expected: original) } }
    private func submitAnswers() {
        guard questionViews.allSatisfy({ !$0.hasMarkedText }) else {
            status.text = "请先确认正在输入的文字。"; status.isHidden = false; return
        }
        var answers: [String: [String]] = [:]
        for field in questionViews { answers[field.question.id] = field.answer.map { [$0] } ?? [] }
        run { [store, original] in await store.respond(original.id, answers: answers, expected: original) }
    }
    /// Android cancels (or, for a question asked inside a reply, ignores) directly.
    private func cancelRequest() {
        guard store.canRespond(original.id) else { return }
        run { [weak self] in guard let self else { return }; await self.store.cancel(self.original.id, expected: self.original) }
    }
}

/// Selectable request details that grow with their text up to `maximumHeight` and then scroll
/// inside, so a long plan or command does not push the answers out of reach.
@MainActor
private final class InteractionDetailsTextView: UITextView {
    /// Above this length the text is certainly taller than the limit; it is not measured in full.
    private static let measuredLength = 20_000
    var maximumHeight: CGFloat = 320 { didSet { if maximumHeight != oldValue { invalidateIntrinsicContentSize() } } }
    private var measured: CGSize = .zero

    init(monospaced: Bool) {
        super.init(frame: .zero, textContainer: nil)
        isEditable = false; isSelectable = true; dataDetectorTypes = []
        font = monospaced ? UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular))
            : .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        backgroundColor = .secondarySystemBackground; layer.cornerRadius = 8
        textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var text: String! { didSet { invalidateIntrinsicContentSize() } }

    override var intrinsicContentSize: CGSize {
        guard bounds.width > 0 else { return CGSize(width: UIView.noIntrinsicMetric, height: 44) }
        let height = (text?.utf16.count ?? 0) > Self.measuredLength ? maximumHeight
            : min(sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height, maximumHeight)
        return CGSize(width: UIView.noIntrinsicMetric, height: max(44, height.rounded(.up)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A new width or text size (Dynamic Type) changes the height the text needs; scrolling
        // inside does not, so it never measures the text again.
        let current = CGSize(width: bounds.width, height: font?.pointSize ?? 0)
        if current != measured { measured = current; invalidateIntrinsicContentSize() }
    }
}

@MainActor
private final class ToolQuestionView: UIStackView {
    let question: ToolInputQuestion
    var changed: (@MainActor (ToolAnswerDraft) -> Void)?
    private var selected: String?
    private var usingOther = false
    private var choices: [(ToolInputOption?, UIButton)] = []
    private let freeText = UITextView()
    private let secretText = UITextField()
    private var input: UIView { question.secret ? secretText : freeText }
    var hasMarkedText: Bool { question.secret ? secretText.markedTextRange != nil : freeText.markedTextRange != nil }
    var answer: String? {
        if question.options.isEmpty || usingOther { return question.secret ? secretText.text : freeText.text }
        return selected
    }
    init(question: ToolInputQuestion, draft: ToolAnswerDraft = ToolAnswerDraft()) {
        self.question = question; super.init(frame: .zero)
        axis = .vertical; spacing = 10
        if let header = question.header { label(header, style: .headline) }
        label(question.question, style: .body)
        if let detail = question.detail { label(detail, style: .subheadline) }
        for option in question.options { optionButton(option) }
        if !question.options.isEmpty && question.allowsOther { optionButton(nil) }
        freeText.font = .preferredFont(forTextStyle: .body); freeText.adjustsFontForContentSizeCategory = true
        freeText.backgroundColor = .secondarySystemBackground; freeText.layer.cornerRadius = 8
        freeText.heightAnchor.constraint(equalToConstant: 128).isActive = true
        secretText.font = .preferredFont(forTextStyle: .body); secretText.adjustsFontForContentSizeCategory = true
        secretText.isSecureTextEntry = true; secretText.borderStyle = .roundedRect; secretText.autocorrectionType = .no
        secretText.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        input.accessibilityLabel = question.question; input.accessibilityIdentifier = "interaction-answer-" + question.id
        addArrangedSubview(input); input.isHidden = !question.options.isEmpty
        // Restore what was typed before the request was put aside ("稍后处理").
        freeText.text = draft.text; secretText.text = draft.text
        freeText.delegate = self
        secretText.addAction(UIAction { [weak self] _ in self?.report() }, for: .editingChanged)
        if draft.usingOther, question.allowsOther, !question.options.isEmpty { choose(nil) }
        else if let option = draft.option, question.options.contains(where: { $0.value == option }) { choose(question.options.first { $0.value == option }) }
    }
    fileprivate var draft: ToolAnswerDraft {
        ToolAnswerDraft(option: usingOther ? nil : selected, usingOther: usingOther,
                        text: (question.secret ? secretText.text : freeText.text) ?? "")
    }
    private func report() { changed?(draft) }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func label(_ text: String, style: UIFont.TextStyle) {
        let label = UILabel(); label.text = text; label.numberOfLines = 0; label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true; addArrangedSubview(label)
    }
    private func optionButton(_ option: ToolInputOption?) {
        var config = UIButton.Configuration.plain(); config.title = option?.label ?? "其他"; config.subtitle = option?.detail
        config.image = UIImage(systemName: "circle"); config.imagePadding = 12; config.titleAlignment = .leading
        config.titleLineBreakMode = .byWordWrapping; config.subtitleLineBreakMode = .byWordWrapping
        let button = UIButton(configuration: config); button.contentHorizontalAlignment = .leading
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.addAction(UIAction { [weak self] _ in self?.choose(option); self?.report() }, for: .touchUpInside)
        choices.append((option, button)); addArrangedSubview(button)
    }
    private func choose(_ option: ToolInputOption?) {
        selected = option?.value; usingOther = option == nil
        input.isHidden = option != nil
        for (choice, view) in choices {
            let chosen = choice == nil ? usingOther : !usingOther && choice?.value == selected
            view.configuration?.image = UIImage(systemName: chosen ? "checkmark.circle.fill" : "circle")
            view.accessibilityTraits = chosen ? [.button, .selected] : [.button]
        }
    }
    func setEnabled(_ enabled: Bool) {
        choices.forEach { $0.1.isEnabled = enabled }; freeText.isEditable = enabled; secretText.isEnabled = enabled
    }
}

@MainActor
private final class InteractionListDataSource: UITableViewDiffableDataSource<Int, InteractionKey> {
    var footer: String?
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { footer }
}

extension ToolQuestionView: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) { report() }
}
