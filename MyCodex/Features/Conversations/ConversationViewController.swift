import UIKit

@MainActor
final class ConversationViewController: UIViewController, UITextViewDelegate, ReconnectingPage {
    let state: ConversationState
    private var collection: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let composer = UITextView()
    private let composerScroll = ComposerScrollView()
    /// Between the navigation bar and the keyboard: what the messages and the composer share.
    private let available = UILayoutGuide()
    private static let composerShare: CGFloat = 0.55
    private let statusLabel = NativeUI.label(style: .footnote)
    private let offlineLabel = NativeUI.label("目标尚未连接，草稿保留在这里。", style: .footnote)
    private let placeholder = UILabel()
    private let inputRow = UIStackView()
    /// The rounded container of ＋, the input and 发送.
    private let inputPanel = UIView()
    private let stackedActions = UIStackView()
    private let inputComposerRow = UIStackView()
    private let stackedSpacer = UIView()
    private let composerBar = UIView()
    private let latestButton = UIButton(type: .system)
    private let latestRow = UIStackView()
    private var retryLatestButton: UIButton!
    private var composerStacked: Bool?
    /// Whether the list has been placed for this visit: at the latest message, or the saved
    /// reading position (Android `didInitialScroll`).
    private var didInitialScroll = false
    /// Messages arrived below a reader who is up in the history (Android `hasNewMessagesAwayFromBottom`).
    private var newMessagesAway = false
    private var renderedTail: String?
    /// The list stays on its last message — while self-sizing rows settle and streamed text grows —
    /// from landing there until the reader scrolls away.
    private var pinnedToEnd = false
    /// The end the pinned list was last placed for, and where the list was then. That can be a few
    /// points above the end, where the reader stopped, or further when VoiceOver holds it back.
    private var pinned: (end: CGFloat, offset: CGFloat)?
    /// The reader's scroll has brought the list to its end, but its bounce still goes on.
    private var glidingAtEnd = false
    /// Where a message was at the latest layout pass, to find it again after its rows change size.
    private struct ReadingPlace { let id: String; let top: CGFloat; let height: CGFloat }
    private var readingPlace: ReadingPlace?
    private var listWidth: CGFloat?
    /// The rows are getting other heights; the list is put back where it was before that.
    private var resize: (task: Task<Void, Never>, from: ReadingPlace?)?
    /// Snapshots applied but not laid out yet. Meanwhile UIKit can move a list at its end to an end
    /// in between (rows still at their estimated heights), which is not the reader leaving it.
    private var pendingSnapshots = 0
    /// This page itself is moving the list, which UIKit reports like the end of a VoiceOver scroll.
    private var positioning = false
    private let emptyLabel = NativeUI.label(style: .body)
    private var pendingButton: UIButton!
    private var sendButton: UIButton!
    private var stopButton: UIButton!
    private var plusButton: UIButton!
    private let chipsScroll = UIScrollView()
    private let chips = UIStackView()
    private var renderedChips: [DraftInputItem] = []
    private var selectedMessage: String?
    private var accessibilityMessage: String?
    /// Where VoiceOver was when the app left the foreground, and whether the end was being followed.
    private var leftByVoiceOver: (message: String, following: Bool)?
    private var renderedMessages: [String: ConversationMessage] = [:]
    private var simplifyMarkdown = true
    private var deferredMessages = false
    private var composerLimit: NSLayoutConstraint!
    private var collectionMinimum: NSLayoutConstraint!
    private var collectionCollapsed: NSLayoutConstraint!
    private var compactEditor = false
    private var composerHeight: NSLayoutConstraint!
    private var compactAnchor: (String, CGFloat)?
    private var explicitLatest = false
    private var returnFocusMessageID: String?
    private var threadOperationInProgress = false
    private var lastConnected: Bool?
    private var lastStatusAnnouncement: String?
    private var lastAnnouncedNotice: ConversationState.TurnNotice?
    var announceStatus: @MainActor (String) -> Void = { UIAccessibility.post(notification: .announcement, argument: $0) }
    var isVoiceOverRunning: @MainActor () -> Bool = { UIAccessibility.isVoiceOverRunning }
    private var storeObserver: (store: InteractionStore, id: UUID)?
    private var pendingRequest: PendingInteraction?
    private weak var insertSheet: UINavigationController?
    /// The expansion the rows were last configured with.
    private var renderedExpansion = MessageExpansion()
    /// The connection this chat works on. The shell may set it when it opens the chat; otherwise
    /// the chat takes it from the environment while it is current. After the same target
    /// reconnects the chat adopts the new context itself (`ReconnectingPage`).
    var context: RemoteContext?
    /// The environment to follow. Optional: the chat otherwise uses the one that posts
    /// `.environmentChanged`, or its shell's.
    weak var environment: AppEnvironment?
    private var suspended = false
    /// The rows got another width or text size while the page was not rendered.
    private var missedResize = false
    private var canRender: Bool { !suspended && (environment ?? shell?.environment)?.isForeground != false }
    var showSettings: (@MainActor () -> Void)?
    /// No longer used by the chat: "＋" presents the insert sheet itself (Android `CodingAttachmentSheet`).
    var showAttachments: (@MainActor () -> Void)?
    var showInteractions: (@MainActor () -> Void)?
    var forkMessage: (@MainActor (ConversationMessage) -> Void)?
    /// The pending-request index for this connection. When unset, the chat follows the
    /// environment's current store while its own context is current.
    var interactionStore: InteractionStore? { didSet { attachInteractionStore(interactionStore) } }
    /// No longer used: the in-chat "待处理" row always presents the request over the chat,
    /// like Android's dialog, and "稍后处理" returns here. Kept for source compatibility.
    var openInteraction: (@MainActor (PendingInteraction) -> Void)?
    /// Opens a session created by a fork. When set, the chat runs "从本轮分叉" and "完整分叉" itself
    /// (Android dialogs that stay open while running); otherwise `forkMessage` is used.
    var openCreatedSession: (@MainActor (Conversation) -> Void)?

    init(state: ConversationState) { self.state = state; super.init(nibName: nil, bundle: nil); title = state.conversation.title }
    required init?(coder: NSCoder) { fatalError("Use init(state:)") }
    deinit {
        let observer = storeObserver
        if let observer { Task { @MainActor in observer.store.removeObserver(observer.id) } }
    }
    private var connected: Bool { state.isCurrent() }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
        configuration.showsSeparators = false
        let list = MessageListView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
        list.didLayout = { [weak self] in self?.listWasLaidOut() }
        collection = list
        collection.keyboardDismissMode = .interactive
        collection.alwaysBounceVertical = true
        collection.delegate = self
        collection.accessibilityIdentifier = "conversation.messages"
        collection.register(MessageCell.self, forCellWithReuseIdentifier: "message")
        collection.register(PagingRowCell.self, forCellWithReuseIdentifier: "paging")
        emptyLabel.textAlignment = .center; emptyLabel.textColor = AppColors.mutedText
        collection.backgroundView = emptyLabel
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collection) { [weak self] collection, index, id in
            if id == Self.olderRow || id == Self.newerRow {
                guard let self, let cell = collection.dequeueReusableCell(withReuseIdentifier: "paging", for: index) as? PagingRowCell else { return nil }
                let older = id == Self.olderRow
                cell.configure(title: older ? "加载更早消息" : "加载更新消息", identifier: older ? "conversation.loadOlder" : "conversation.loadNewer",
                               enabled: self.connected && !self.state.loading && !self.state.sending) { [weak self] in
                    self?.loadAdjacent(older ? .older : .newer)
                }
                return cell
            }
            // A backgrounded list can still request a cell from its last applied snapshot.
            guard let cell = collection.dequeueReusableCell(withReuseIdentifier: "message", for: index) as? MessageCell else { return nil }
            // A row that is just being removed: UIKit raises an exception when it gets no cell.
            guard let self, let message = self.renderedMessages[id] else { return cell }
            cell.configure(message, simplifyMarkdown: self.simplifyMarkdown,
                           collapsible: MessagePreview.isCollapsible(message.content, role: message.role), expanded: self.state.expansion.isExpanded(id),
                           toggle: { [weak self] in self?.toggleExpansion(id) })
            let actions = self.messageAccessibilityActions(message)
            cell.accessibilityCustomActions = actions.isEmpty ? nil : actions
            return cell
        }
        composer.font = .preferredFont(forTextStyle: .body); composer.adjustsFontForContentSizeCategory = true
        // The rounded panel around the row is the visible field.
        composer.delegate = self; composer.backgroundColor = .clear
        composer.accessibilityLabel = "消息"
        composer.accessibilityIdentifier = "conversation.input"
        composer.textContainerInset = UIEdgeInsets(top: 11, left: 6, bottom: 11, right: 6)
        // Android's "输入消息" hint inside the field (the field itself is announced as 消息).
        placeholder.text = "输入消息"; placeholder.textColor = AppColors.mutedText
        placeholder.font = .preferredFont(forTextStyle: .body); placeholder.adjustsFontForContentSizeCategory = true
        placeholder.isAccessibilityElement = false; placeholder.isUserInteractionEnabled = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 11),
            placeholder.topAnchor.constraint(equalTo: composer.topAnchor, constant: 11),
        ])
        composerHeight = composer.heightAnchor.constraint(equalToConstant: 44)
        composerHeight.isActive = true
        composer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // No bar above the keyboard (Android has none): dragging the messages down dismisses it,
        // and VoiceOver offers "收起键盘" on the input.
        composer.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "收起键盘") { [weak composer] _ in
            composer?.resignFirstResponder(); return true
        }]
        // Android `CodingComposer`: a full-width stop control above the input while a task runs.
        stopButton = NativeUI.button("正在运行 · 停止") { [weak self] in
            guard let self, self.connected, self.state.generating else { return }
            Task { await self.state.stopGeneration() }
        }
        stopButton.configuration = .gray()
        stopButton.configuration?.cornerStyle = .capsule
        stopButton.configuration?.baseForegroundColor = .label
        stopButton.configuration?.image = UIImage(systemName: "stop.fill", withConfiguration: UIImage.SymbolConfiguration(hierarchicalColor: AppColors.error))
        stopButton.configuration?.imagePadding = 8
        stopButton.configuration?.titleLineBreakMode = .byWordWrapping
        stopButton.accessibilityIdentifier = "conversation.stop"
        // The one thing that waits for the reader: a strip in the accent colour.
        pendingButton = NativeUI.button("待处理", symbol: "exclamationmark.bubble.fill") { [weak self] in self?.openPendingRequest() }
        pendingButton.configuration?.baseBackgroundColor = AppColors.accentContainer
        pendingButton.configuration?.baseForegroundColor = AppColors.onAccentContainer
        pendingButton.configuration?.cornerStyle = .large
        pendingButton.configuration?.titleAlignment = .leading
        pendingButton.contentHorizontalAlignment = .leading
        pendingButton.accessibilityIdentifier = "conversation.pendingRequest"
        chips.axis = .horizontal; chips.spacing = 8; chips.translatesAutoresizingMaskIntoConstraints = false
        chipsScroll.showsHorizontalScrollIndicator = false; chipsScroll.addSubview(chips)
        NSLayoutConstraint.activate([
            chips.topAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.topAnchor), chips.bottomAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.bottomAnchor),
            chips.leadingAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.leadingAnchor), chips.trailingAnchor.constraint(equalTo: chipsScroll.contentLayoutGuide.trailingAnchor),
            chipsScroll.frameLayoutGuide.heightAnchor.constraint(equalTo: chips.heightAnchor)])
        plusButton = Self.composerIcon(.plain(), symbol: "plus") { [weak self] in self?.presentInsertSheet() }
        plusButton.accessibilityLabel = "插入插件或技能"
        plusButton.accessibilityIdentifier = "conversation.insert"
        // A filled circle at the end of the input row; VoiceOver calls it 发送.
        sendButton = Self.composerIcon(.accentFilled(), symbol: "arrow.up") { [weak self] in self?.send() }
        sendButton.accessibilityIdentifier = "conversation.send"
        for button in [plusButton!, sendButton!] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        // Android `CodingComposer`: ＋, the input and 发送 on one row at the bottom; on a narrow
        // screen or with large text the input takes the full width above ＋ … 发送.
        inputRow.spacing = 8; inputRow.alignment = .bottom
        stackedActions.spacing = 8; stackedActions.alignment = .bottom
        arrangeComposer(stacked: false)
        inputPanel.backgroundColor = .secondarySystemBackground
        inputPanel.layer.cornerRadius = 24; inputPanel.layer.cornerCurve = .continuous; inputPanel.layer.borderWidth = 1
        inputRow.translatesAutoresizingMaskIntoConstraints = false; inputPanel.addSubview(inputRow)
        NSLayoutConstraint.activate([
            inputRow.topAnchor.constraint(equalTo: inputPanel.topAnchor, constant: 2), inputRow.bottomAnchor.constraint(equalTo: inputPanel.bottomAnchor, constant: -2),
            inputRow.leadingAnchor.constraint(equalTo: inputPanel.leadingAnchor, constant: 2), inputRow.trailingAnchor.constraint(equalTo: inputPanel.trailingAnchor, constant: -2),
        ])
        updatePanelBorder()
        // A layer's colour does not follow the appearance by itself.
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (controller: ConversationViewController, _: UITraitCollection) in
            controller.updatePanelBorder()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ConversationViewController, _: UITraitCollection) in
            controller.rowsWillResize()
        }
        // Android's "↓" row: right-aligned between the messages and the input, only while needed.
        let latestSpacer = UIView(); latestSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        latestRow.addArrangedSubview(latestSpacer); latestRow.addArrangedSubview(latestButton)
        // Android "重试转到底部" when going to the latest page failed.
        retryLatestButton = NativeUI.button("重试转到底部") { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.state.retryLatest()
                self.explicitLatest = true; self.render(); self.focusLatestMessage()
            }
        }
        retryLatestButton.accessibilityIdentifier = "conversation.retryLatest"
        retryLatestButton.isHidden = true
        let bottom = UIStackView(arrangedSubviews: [latestRow, retryLatestButton, statusLabel, pendingButton, offlineLabel, stopButton, chipsScroll, inputPanel])
        bottom.axis = .vertical; bottom.spacing = 6
        let bottomScroll = composerScroll; bottomScroll.alwaysBounceVertical = false
        bottomScroll.accessibilityIdentifier = "conversation.composer"
        bottom.translatesAutoresizingMaskIntoConstraints = false; bottomScroll.addSubview(bottom)
        // The composer bar spans the width below the messages, like Android's composer surface.
        composerBar.backgroundColor = .systemBackground
        let separator = UIView(); separator.backgroundColor = .separator
        view.addLayoutGuide(available)
        // Sized to its content; it scrolls when that is more than its share of a low screen, which only
        // the input itself may exceed. Weaker than the rows' own heights, or they would be squeezed instead.
        let fitsContent = bottomScroll.heightAnchor.constraint(equalTo: bottom.heightAnchor); fitsContent.priority = .defaultHigh - 1
        let fitsInput = bottomScroll.heightAnchor.constraint(greaterThanOrEqualTo: inputPanel.heightAnchor)
        fitsInput.priority = .defaultHigh + 2
        for child in [collection!, composerBar] as [UIView] { child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child) }
        for child in [separator, bottomScroll] as [UIView] { child.translatesAutoresizingMaskIntoConstraints = false; composerBar.addSubview(child) }
        composerLimit = bottomScroll.heightAnchor.constraint(lessThanOrEqualTo: available.heightAnchor, multiplier: Self.composerShare)
        composerLimit.priority = .defaultHigh + 1
        collectionMinimum = collection.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        collectionCollapsed = collection.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            available.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), available.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            composerLimit, fitsContent, fitsInput,
            bottom.topAnchor.constraint(equalTo: bottomScroll.contentLayoutGuide.topAnchor), bottom.bottomAnchor.constraint(equalTo: bottomScroll.contentLayoutGuide.bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: bottomScroll.contentLayoutGuide.leadingAnchor), bottom.trailingAnchor.constraint(equalTo: bottomScroll.contentLayoutGuide.trailingAnchor), bottom.widthAnchor.constraint(equalTo: bottomScroll.frameLayoutGuide.widthAnchor),
            collection.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), collection.leadingAnchor.constraint(equalTo: view.leadingAnchor), collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: composerBar.topAnchor), collectionMinimum,
            composerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor), composerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor), composerBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: composerBar.leadingAnchor), separator.trailingAnchor.constraint(equalTo: composerBar.trailingAnchor),
            separator.topAnchor.constraint(equalTo: composerBar.topAnchor), separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            bottomScroll.topAnchor.constraint(equalTo: composerBar.topAnchor, constant: 8),
            bottomScroll.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor), bottomScroll.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            bottomScroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8),
        ])
        // Android's "↓" above the composer, shown while the reader is away from the end.
        latestButton.configuration = .plain()
        latestButton.addAction(UIAction { [weak self] _ in self?.goToLatest() }, for: .primaryActionTriggered)
        latestButton.accessibilityIdentifier = "conversation.latest"
        latestButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        latestButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        latestRow.isHidden = true
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: actionMenu())
        navigationItem.rightBarButtonItem?.accessibilityLabel = "会话操作"
        NotificationCenter.default.addObserver(self, selector: #selector(accessibilityFocusChanged), name: UIAccessibility.elementFocusedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(voiceOverChanged), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged(_:)), name: .environmentChanged, object: nil)
        state.onChange = { [weak self] in self?.render() }
        render()
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The stop control has its own row above the input, so a run starting or ending does not
        // rearrange the composer (which would drop the keyboard and IME text mid-typing).
        // A phone on its side has the width for one row, and no height for two.
        let stacked = view.bounds.width < 360
            || (traitCollection.preferredContentSizeCategory >= .extraExtraExtraLarge && traitCollection.verticalSizeClass != .compact)
        if composerStacked != stacked { arrangeComposer(stacked: stacked) }
        if composer.bounds.width > 0 {
            // Android: one line to start, growing to five lines, then the input scrolls. On a low
            // screen it scrolls sooner, so that ＋ and 发送 keep their room.
            let line = composer.font?.lineHeight ?? 22
            let insets = composer.textContainerInset.top + composer.textContainerInset.bottom
            let fitting = composer.sizeThatFits(CGSize(width: composer.bounds.width, height: .greatestFiniteMagnitude)).height
            let buttons = stacked ? inputRow.spacing + max(plusButton.intrinsicContentSize.height, sendButton.intrinsicContentSize.height, 44) : 0
            let room = floor(available.layoutFrame.height * Self.composerShare - buttons - 4)
            let height = min(ceil(line * 5 + insets), max(44, ceil(line + insets), min(fitting, room)))
            if abs(composerHeight.constant - height) > 1 { composerHeight.constant = height }
            composer.isScrollEnabled = fitting > height + 1
        }
        // Android never hides the message list for the keyboard (the former compact editor).
    }
    /// ＋, input and 发送 in one row, or the input above ＋ … 发送. The input itself never leaves
    /// its row (a first responder taken out of the window would resign); only the buttons move.
    private func arrangeComposer(stacked: Bool) {
        composerStacked = stacked
        if inputRow.arrangedSubviews.isEmpty {
            inputComposerRow.axis = .horizontal; inputComposerRow.spacing = 8; inputComposerRow.alignment = .bottom
            inputComposerRow.addArrangedSubview(composer)
            stackedSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            inputRow.axis = .vertical; inputRow.spacing = 8; inputRow.alignment = .fill
            inputRow.addArrangedSubview(inputComposerRow); inputRow.addArrangedSubview(stackedActions)
        }
        if stacked {
            for view in [plusButton!, stackedSpacer, sendButton!] { stackedActions.addArrangedSubview(view) }
            stackedActions.isHidden = false
        } else {
            inputComposerRow.insertArrangedSubview(plusButton, at: 0)
            inputComposerRow.addArrangedSubview(sendButton)
            stackedSpacer.removeFromSuperview()
            stackedActions.isHidden = true
        }
    }
    /// A 44-point icon button of the input row; its symbol grows with the text size.
    private static func composerIcon(_ style: UIButton.Configuration, symbol: String, action: @escaping @MainActor () -> Void) -> UIButton {
        var config = style
        config.image = UIImage(systemName: symbol); config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        let square = button.widthAnchor.constraint(equalTo: button.heightAnchor)
        square.priority = .defaultHigh
        NSLayoutConstraint.activate([square, button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
                                     button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)])
        return button
    }
    private func updatePanelBorder() { inputPanel.layer.borderColor = AppColors.outline.resolvedColor(with: traitCollection).cgColor }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if simplifyMarkdown != state.preferences.simplifyMarkdown { render() }
        // A reconnect while another page covered this one is adopted before it shows.
        if let environment = environment ?? shell?.environment { follow(environment) }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        resumeConversation()
        restoreMessageFocus()
    }
    override func viewWillDisappear(_ animated: Bool) { captureAnchor(); state.stopObserving(); super.viewWillDisappear(animated) }
    override func accessibilityPerformEscape() -> Bool {
        // Let the navigation controller handle Escape once editing has ended.
        guard composer.isFirstResponder else { return false }
        composer.resignFirstResponder()
        return true
    }
    override var keyCommands: [UIKeyCommand]? { [UIKeyCommand(title: "发送消息", action: #selector(send), input: "\r", modifierFlags: .command)] }
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        textView !== composer || !state.editorLocked
    }
    func textViewDidChange(_ textView: UITextView) {
        state.edit(text: textView.text); updateSendAvailability()
        placeholder.isHidden = !textView.text.isEmpty
        view.setNeedsLayout()
    }
    /// After an uncertain result the button stays enabled with the warning (Android
    /// `CodingComposerState`): resending the same text reuses its operation ID.
    @objc private func send() {
        guard composer.markedTextRange == nil, connected, state.draftLoaded, !state.sending, !state.stopping else { return }
        state.edit(text: composer.text)
        Task { await state.send() }
    }

    // MARK: Connection and pending requests

    @objc private func environmentChanged(_ notification: Notification) {
        if let environment = notification.object as? AppEnvironment { follow(environment) }
        render()
    }
    /// Keeps the chat on its target: remembers the current context and adopts the new one after a
    /// reconnect to the same target.
    private func follow(_ environment: AppEnvironment) {
        if self.environment == nil { self.environment = environment }
        guard environment === self.environment, environment.isForeground else { return }
        if context == nil, state.isCurrent() { context = try? environment.makeContext() }
        if let next = reconnectedContext(in: environment) { adopt(next, environment: environment) }
        // Without explicit wiring, follow the environment's store while this chat's context is current.
        if interactionStore == nil { attachInteractionStore(connected ? environment.pendingInteractions.store : nil) }
    }
    private func reconnectedContext(in environment: AppEnvironment) -> RemoteContext? {
        if let context { return environment.reconnectedContext(for: context) }
        // A chat opened without a context: the same target's new connection replaces the lost one.
        guard !state.isCurrent(), environment.isReady, environment.isForeground,
              environment.binding?.id == state.key.bindingID else { return nil }
        return try? environment.makeContext()
    }
    private func adopt(_ next: RemoteContext, environment: AppEnvironment) {
        context = next
        // Replaces the shell's check, which names the previous connection.
        state.rebind(repository: ConversationRepository(gateway: next.gateway, mode: state.mode),
                     isCurrent: { [weak environment] in environment?.isCurrent(next) == true })
        if interactionStore != nil { interactionStore = next.interactionStore }
        // Backgrounding stopped observation; a chat still on screen resumes with the new connection.
        if isOnScreen { resumeConversation() }
    }
    /// The chat is the page the user sees (top of its stack, in a window), possibly under a sheet.
    private var isOnScreen: Bool {
        viewIfLoaded?.window != nil && navigationController?.topViewController === self
    }
    private func attachInteractionStore(_ store: InteractionStore?) {
        guard storeObserver?.store !== store else { return }
        if let storeObserver { storeObserver.store.removeObserver(storeObserver.id) }
        storeObserver = store.map { store in (store, store.observe { [weak self] in self?.render() }) }
        if isViewLoaded { render() }
    }
    /// Android `requestInChat`: the first confirmed pending request that belongs to this session.
    private var requestForThisSession: PendingInteraction? {
        guard connected, let store = storeObserver?.store, store.ready else { return nil }
        return store.requests.first { $0.sessionID == state.conversation.id && $0.id.kind != .unsupported }
    }
    /// Android `showRequest`: the request opens over the chat and "稍后处理" returns to it.
    private func openPendingRequest() {
        guard let request = pendingRequest, let store = storeObserver?.store, presentedViewController == nil else { return }
        let detail = InteractionDetailViewController(request: request, store: store)
        detail.context = context
        let navigation = UINavigationController(rootViewController: detail)
        navigation.sheetPresentationController?.detents = [.large()]
        present(navigation, animated: true)
    }

    // MARK: Rendering

    private func render() {
        guard isViewLoaded, canRender else { return }
        let connected = connected
        if lastConnected != connected {
            lastConnected = connected
            if !connected, let text = offlineLabel.text { announceStatus(text) }
        }
        makeUpMissedResize()
        // Android closes the insert sheet when the connection drops.
        if !connected, let sheet = insertSheet, presentedViewController === sheet, !sheet.isBeingDismissed {
            insertSheet = nil; dismiss(animated: true)
        }
        offlineLabel.isHidden = connected
        pendingRequest = requestForThisSession
        if let request = pendingRequest {
            pendingButton.configuration?.title = "待处理"
            pendingButton.configuration?.subtitle = request.title
            pendingButton.accessibilityLabel = "待处理：" + request.title
        }
        pendingButton.isHidden = pendingRequest == nil
        let uncertain = state.submission?.status == .uncertain ? RemoteErrorText.uncertainSendText : nil
        // Android: a failed read while messages are shown, then send/stop outcomes, then status.
        let lines = [state.historyErrorText, state.errorText ?? uncertain, state.status.nilIfEmpty]
        statusLabel.textColor = (state.historyErrorText ?? state.errorText) != nil ? AppColors.error : AppColors.mutedText
        var seen = Set<String>()
        let status = lines.compactMap { $0 }.filter { seen.insert($0).inserted }.joined(separator: "\n").nilIfEmpty
        statusLabel.text = [status, state.turnNotice?.text].compactMap { $0 }.joined(separator: "\n")
        statusLabel.isHidden = statusLabel.text?.isEmpty != false
        // Polling clears and restores the same error while it reads; announce a text once until a
        // read succeeds without it, so VoiceOver is not interrupted every few seconds.
        var announcements: [String] = []
        if let status, status != lastStatusAnnouncement { announcements.append(status) }
        if status != nil || !state.loading { lastStatusAnnouncement = status }
        if let notice = state.turnNotice, notice != lastAnnouncedNotice {
            announcements.append(notice.text)
        }
        lastAnnouncedNotice = state.turnNotice
        if !announcements.isEmpty { announceStatus(announcements.joined(separator: "\n")) }
        renderChips()
        if composer.markedTextRange == nil, composer.text != state.text { composer.text = state.text }
        placeholder.isHidden = !composer.text.isEmpty
        // Android locks the input while a message is being sent; edits are refused instead of
        // making the field non-editable, which would dismiss the keyboard on every send.
        composer.isEditable = state.draftLoaded
        navigationItem.rightBarButtonItem?.menu = actionMenu()
        updateSendAvailability()
        let messages = state.displayedMessages
        // Android's list panels: loading, "消息加载失败：…", "还没有消息", "消息暂不可用".
        emptyLabel.text = !messages.isEmpty ? nil
            : state.loading ? "正在加载消息"
            : state.loadFailureText ?? (state.loaded ? "还没有消息"
            : connected ? nil : "消息暂不可用\n连接设备后可查看此会话的消息。")
        emptyLabel.textColor = state.loadFailureText != nil && !state.loading ? AppColors.error : AppColors.mutedText
        retryLatestButton.isHidden = !state.needsRetryLatest
        retryLatestButton.isEnabled = connected && !state.loading
        guard selectedMessage == nil else { deferredMessages = true; return }
        noteNewMessages(messages)
        let anchor = compactAnchor ?? visibleAnchor()
        let restoringCompactViewport = compactAnchor != nil
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>(); snapshot.appendSections([0])
        // Android: 加载更早消息 / 加载更新消息 rows at the ends of the list.
        if state.window.hasOlder, !messages.isEmpty { snapshot.appendItems([Self.olderRow]) }
        snapshot.appendItems(messages.map(\.id))
        if state.window.hasNewer, !messages.isEmpty { snapshot.appendItems([Self.newerRow]) }
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { $0 == Self.olderRow || $0 == Self.newerRow })
        let oldIDs = Set(dataSource.snapshot().itemIdentifiers)
        // Not before the saved choices are known: the reader may have folded this reply earlier.
        if state.draftLoaded { state.expansion.noteLatestReply(state.latestAssistantMessageID, reading: messagesBeingRead) }
        let old = renderedExpansion, new = state.expansion, refolded = old != new
        renderedExpansion = new
        let previousFormat = simplifyMarkdown
        simplifyMarkdown = state.preferences.simplifyMarkdown
        // Connectivity changes which message actions are offered, so visible rows are refreshed too.
        snapshot.reconfigureItems(messages.filter {
            oldIDs.contains($0.id) && (renderedMessages[$0.id] != $0 || lastRenderedConnected != connected
                || (previousFormat != simplifyMarkdown && $0.role == "assistant")
                || (refolded && old.isExpanded($0.id) != new.isExpanded($0.id)))
        }.map(\.id))
        lastRenderedConnected = connected
        renderedMessages = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        pendingSnapshots += 1
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            defer { self.pendingSnapshots -= 1 }
            guard self.canRender else { return }
            // The whole page: a list laid out before the rows below it is moved by UIKit once more.
            self.view.layoutIfNeeded()
            guard !self.compactEditor else { return }
            defer { self.compactAnchor = nil; self.updateLatestButton() }
            if !self.didInitialScroll, !messages.isEmpty {
                // Android: entering a conversation lands on the latest message, or on the saved
                // reading position — with or without VoiceOver.
                self.didInitialScroll = true; self.explicitLatest = false
                if !self.state.followsTail, let saved = self.state.readingAnchor, let index = self.dataSource.indexPath(for: saved) {
                    self.returnToReadingPlace(at: index)
                } else {
                    self.state.followsTail = true
                    self.scrollToLatest()
                }
            } else if (self.explicitLatest || (self.state.followsTail && self.focusAllowsFollowing)) && self.selectedMessage == nil, !messages.isEmpty {
                // While the reader is at the end, new messages are followed (Android `followTail`).
                self.explicitLatest = false
                self.scrollToLatest()
            } else if anchor == nil, let saved = self.state.readingAnchor, let index = self.dataSource.indexPath(for: saved) {
                self.returnToReadingPlace(at: index)
            } else if let anchor, let index = self.dataSource.indexPath(for: anchor.0) {
                // A collapsed or newly paged list may still report an estimated frame.
                // Materialize the anchor cell before restoring its viewport-relative position.
                if restoringCompactViewport || self.collection.cellForItem(at: index) == nil {
                    self.position(index, at: .top)
                    self.collection.layoutIfNeeded()
                }
                // This message or the last one may be shorter now; a scroll of the reader's own returns from
                // beyond the end by itself.
                let scrolling = self.collection.isTracking || self.collection.isDecelerating
                self.settle(on: index) { scrolling ? $0.minY - anchor.1 : min(self.listEnd, $0.maxY - 1, $0.minY - anchor.1) }
            }
        }
    }
    private var lastRenderedConnected = true
    /// Android `CodingAttachmentChip`: "插件 名称 ×", removed by activation.
    private func renderChips() {
        chipsScroll.isHidden = state.items.isEmpty
        let enabled = !state.sending && state.draftLoaded
        if renderedChips != state.items {
            renderedChips = state.items
            chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for item in state.items {
                var config = UIButton.Configuration.gray()
                // Android `CodingAttachmentChip`: "插件 <显示名>".
                config.title = item.chipTitle; config.image = UIImage(systemName: "xmark")
                config.imagePlacement = .trailing; config.imagePadding = 6; config.cornerStyle = .capsule
                config.titleLineBreakMode = .byTruncatingMiddle
                let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.removeItem(item) })
                button.accessibilityLabel = item.removeLabel
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
                button.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
                chips.addArrangedSubview(button)
            }
        }
        chips.arrangedSubviews.forEach { ($0 as? UIButton)?.isEnabled = enabled }
    }
    private func removeItem(_ item: DraftInputItem) {
        guard !state.sending, state.draftLoaded else { return }
        state.edit(text: composer.markedTextRange == nil ? composer.text : state.text,
                   items: state.items.filter { $0.path.caseInsensitiveCompare(item.path) != .orderedSame })
        render()
    }
    private func presentInsertSheet() {
        guard connected, state.draftLoaded, !state.sending, presentedViewController == nil else { return }
        let picker = AttachmentPickerViewController(repository: state.repository, sessionID: state.conversation.id, selected: state.items)
        picker.onSelection = { [weak self] items in
            guard let self else { return }
            self.state.edit(text: self.composer.markedTextRange == nil ? self.composer.text : self.state.text, items: items)
            self.render()
        }
        let navigation = UINavigationController(rootViewController: picker)
        navigation.sheetPresentationController?.detents = [.medium(), .large()]
        navigation.sheetPresentationController?.prefersGrabberVisible = true
        insertSheet = navigation
        present(navigation, animated: true)
    }

    // MARK: Menus

    // MARK: The end of the conversation

    private static let olderRow = "\u{1}older", newerRow = "\u{1}newer"
    private var lastMessageID: String? { state.displayedMessages.last?.id }
    /// VoiceOver reading an earlier message is not moved by new messages.
    private var focusAllowsFollowing: Bool { accessibilityMessage == nil || accessibilityMessage == lastMessageID }
    /// The reader sees the end of the list.
    private var isAtListEnd: Bool {
        let end = collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height
        return collection.contentOffset.y >= end - Self.endTolerance
    }
    private static let endTolerance: CGFloat = 12
    /// That is the end of the conversation too, not only of the part that is loaded.
    private var isAtConversationEnd: Bool { isAtListEnd && state.window.tailConnected && !state.window.hasNewer }
    /// Places the last message at the bottom. Self-sizing rows replace their estimated heights as
    /// they appear, so the list is laid out again and moved to the real end. Never animated: a
    /// scroll still running would end short of an end that moves, or go on after a touch stopped it.
    private func scrollToLatest() {
        guard let id = lastMessageID, let index = dataSource.indexPath(for: id) else { return }
        // The rest of a fling would carry the list away again, and its end count as leaving.
        if collection.isDecelerating { stopScrolling() }
        view.layoutIfNeeded()
        position(index, at: .bottom)
        view.layoutIfNeeded()
        let end = listEnd
        move(to: end)
        newMessagesAway = false
        pinnedToEnd = true; state.followsTail = true
        pinned = (end, end)
    }
    private func listWasLaidOut() {
        guard !collection.isHidden else { return }
        guard canRender else {
            if listWidth != nil, listWidth != collection.bounds.width { missedResize = true }
            return
        }
        makeUpMissedResize()
        if listWidth != collection.bounds.width {
            if listWidth != nil { rowsWillResize() }
            listWidth = collection.bounds.width
        }
        keepEndInView()
        noteReadingPlace()
    }
    /// What a list that changes its width or text size is put back to; nil is its end.
    private func noteReadingPlace() {
        guard !collection.isHidden, !isResizing else { return }
        glidingAtEnd = collection.isDecelerating && isAtConversationEnd
        readingPlace = pinnedToEnd && focusAllowsFollowing ? nil : placeBeingRead()
    }
    /// While pinned, the list follows its end as that moves (rows settling, streamed text, the
    /// keyboard). A list that is somewhere else than at the previous layout pass was moved away — by
    /// the reader, VoiceOver or code bringing an earlier message into view — and is no longer pinned.
    private func keepEndInView() {
        guard pinnedToEnd, selectedMessage == nil else { return }
        let end = listEnd, offset = collection.contentOffset.y
        if abs(offset - end) <= 1 {
            pinned = (end, end); newMessagesAway = false
        } else if let pinned, pendingSnapshots == 0, abs(offset - pinned.offset) > 1 {
            // Moved away (VoiceOver, code, a scroll without a drag): reading history now.
            pinnedToEnd = false
            state.followsTail = false; captureAnchor()
        } else if !focusAllowsFollowing {
            // Followed once VoiceOver leaves the earlier message, which must not leave the screen.
            pinned = (pinned?.end ?? end, offset)
        } else if pendingSnapshots > 0 || pinned.map({ abs(end - $0.end) > 1 }) != false,
                  !collection.isTracking, !collection.isDecelerating {
            newMessagesAway = false
            move(to: end)
            pinned = (end, end)
        }
    }
    /// Another text size or width gives every row another height over the next layout passes. That
    /// is not the reader moving: the end, or the message being read, is put back at once, and again
    /// when the last rows have settled.
    private func rowsWillResize() {
        guard didInitialScroll else { return }
        guard canRender else { missedResize = true; return }
        if resize == nil, glidingAtEnd, !collection.isTracking {
            // Reached before the rows changed: followed as it is once a bounce is over.
            pinnedToEnd = true; state.followsTail = true
            pinned = (listEnd, collection.contentOffset.y)
        }
        let from = resize.map(\.from) ?? readingPlace
        if let resize { resize.task.cancel() } else { pendingSnapshots += 1 }
        resize = (Task { [weak self] in
            for pause in [Duration.zero, .milliseconds(100)] {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, let self else { return }
                if self.canRender { self.putBack(from) }
            }
            guard let self else { return }
            self.endResize()
            // Not sooner: until its rows have settled, the list may seem to be at its end.
            if !self.pinnedToEnd, !self.collection.isTracking { self.readerPositionChanged() }
        }, from)
    }
    /// Back in the foreground: `readingPlace` is still the one from before.
    private func makeUpMissedResize() {
        guard missedResize else { return }
        missedResize = false
        rowsWillResize()
    }
    private func endResize() {
        guard let resize else { return }
        resize.task.cancel(); self.resize = nil
        pendingSnapshots -= 1
        if let id = accessibilityMessage, dataSource.indexPath(for: id).flatMap(collection.cellForItem) == nil {
            accessibilityMessage = nil; updateProtectedMessages()
        }
    }
    /// Its rows are recycled and come back while the list takes on another width or text size.
    private var isResizing: Bool { resize != nil || missedResize || listWidth != collection.bounds.width }
    private func putBack(_ place: ReadingPlace?) {
        guard !collection.isHidden, !collection.isTracking else { return }
        // A list that got shorter may be on its way back from beyond its end.
        stopScrolling()
        if pinnedToEnd, focusAllowsFollowing {
            scrollToLatest()
        } else if let place, let index = dataSource.indexPath(for: place.id) {
            position(index, at: .top)
            let room = collection.bounds.height - collection.adjustedContentInset.bottom
            settle(on: index) { frame in
                // Inside a message, the same share of it is above the top; a whole one stays on screen.
                let top = place.top < 0 ? place.top / place.height * frame.height : min(place.top, max(0, room - frame.height))
                return min(self.listEnd, frame.minY - top)
            }
            if pinnedToEnd {
                // VoiceOver holds the list back; the end is followed once the focus left.
                pinned = (pinned?.end ?? listEnd, collection.contentOffset.y)
            }
            updateLatestButton()
        }
    }
    /// The message VoiceOver is on, or else the first one on screen.
    private func placeBeingRead() -> ReadingPlace? {
        guard let id = accessibilityMessage ?? visibleAnchor()?.0, let index = dataSource.indexPath(for: id),
              let frame = collection.layoutAttributesForItem(at: index)?.frame, frame.height > 0 else { return nil }
        return ReadingPlace(id: id, top: frame.minY - collection.contentOffset.y, height: frame.height)
    }
    private var listEnd: CGFloat {
        max(-collection.adjustedContentInset.top, collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height)
    }
    /// Android "↓" / "↓ 有新消息": scrolls to the latest message. A loaded end is scrolled to
    /// locally (also offline); otherwise the latest page is read first, after any read in flight.
    private func goToLatest() {
        selectedMessage = nil; accessibilityMessage = nil; compactAnchor = nil
        updateProtectedMessages(); state.followsTail = true; newMessagesAway = false
        if state.window.tailConnected, !state.window.hasNewer {
            scrollToLatest()
            updateLatestButton(); focusLatestMessage()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.state.goToLatest()
            guard self.state.isCurrent() else { return }
            // An explicit navigation action also works for VoiceOver.
            self.explicitLatest = true; self.render(); self.focusLatestMessage()
        }
    }
    /// VoiceOver moves to the message the list now ends with.
    private func focusLatestMessage() {
        guard canRender, isVoiceOverRunning(), let id = lastMessageID, let index = dataSource.indexPath(for: id) else { return }
        collection.layoutIfNeeded()
        if let cell = collection.cellForItem(at: index) { UIAccessibility.post(notification: .layoutChanged, argument: cell) }
    }
    /// The reader's place decides whether new messages are followed, as Android derives
    /// `readerAtBottom` from the list; called when a user or VoiceOver scroll ends. Not while rows take
    /// on another size: the list may only seem to be at its end, and `rowsWillResize` asks afterwards.
    private func readerPositionChanged() {
        guard canRender, !collection.isHidden, resize == nil else { return }
        let atEnd = isAtConversationEnd
        state.followsTail = atEnd; pinnedToEnd = atEnd
        if atEnd { pinned = (listEnd, collection.contentOffset.y) }
        if atEnd { newMessagesAway = false } else { captureAnchor() }
        updateLatestButton()
    }
    private func updateLatestButton() {
        let away = !isAtListEnd || state.window.hasNewer
        let show = !collection.isHidden && !state.displayedMessages.isEmpty && (away || newMessagesAway)
        latestButton.configuration?.title = newMessagesAway ? "↓ 有新消息" : "↓"
        latestButton.accessibilityLabel = newMessagesAway ? "有新消息，转到底部" : "转到底部"
        if latestRow.isHidden == show { latestRow.isHidden = !show }
    }
    /// A new end of the conversation while the reader is up in the history is pointed out and
    /// announced instead of scrolled to (Android `hasNewMessagesAwayFromBottom`).
    private func noteNewMessages(_ messages: [ConversationMessage]) {
        // Only the host's end counts; the user's own just-sent row is not "new".
        let tail = state.window.tailConnected ? messages.last(where: { !$0.isLocal })?.id : nil
        defer { if tail != nil { renderedTail = tail } }
        guard didInitialScroll, !(state.followsTail && focusAllowsFollowing), let tail, let previous = renderedTail, tail != previous, !newMessagesAway,
              // A rewritten history (the old end is gone) is not new messages.
              messages.contains(where: { $0.id == previous }) else { return }
        newMessagesAway = true
        UIAccessibility.post(notification: .announcement, argument: "有新消息")
    }
    /// Android: after 加载更早消息 / 加载更新消息 focus goes to the message at the old boundary.
    private func loadAdjacent(_ direction: MessageWindow.Direction) {
        guard connected, !state.loading else { return }
        let messages = state.displayedMessages
        let boundary = direction == .older ? messages.first?.id : messages.last(where: { !$0.isLocal })?.id
        if direction == .older { captureAnchor() }
        Task { [weak self] in
            guard let self else { return }
            await self.state.refresh(direction: direction)
            guard let boundary, self.dataSource.indexPath(for: boundary) != nil else { return }
            self.returnFocus(to: boundary)
        }
    }
    /// Android chat top-bar menu "会话操作".
    private func actionMenu() -> UIMenu {
        let connected = connected
        let busy = threadOperationInProgress || state.settingsOperationInProgress
        func enabled(_ value: Bool) -> UIMenuElement.Attributes { value ? [] : .disabled }
        var children: [UIMenuElement] = [
            UIAction(title: "活动列表", attributes: enabled(connected)) { [weak self] _ in
                guard let self, self.connected else { return }
                let page = ActivitiesViewController(session: self.state.conversation.id) { [state = self.state] in
                    state.isCurrent() ? state.repository : nil
                }
                self.navigationController?.pushViewController(page, animated: true)
            },
            UIAction(title: "模型与权限", attributes: enabled(connected)) { [weak self] _ in self?.showSettings?() },
            UIAction(title: "恢复默认", attributes: enabled(connected && !busy)) { [weak self] _ in self?.resetDefaults() },
            UIAction(title: state.planModeEnabled.map { $0 ? "关闭计划模式" : "开启计划模式" } ?? "计划模式",
                     attributes: enabled(connected && !busy && state.planModeEnabled != nil)) { [weak self] _ in
                guard let self else { return }; Task { _ = await self.state.togglePlanMode() }
            },
            UIAction(title: "复制已加载的消息") { [weak self] _ in
                guard let self else { return }; UIPasteboard.general.string = self.state.loadedMessagesText
            }
        ]
        if state.mode == .coding {
            if openCreatedSession != nil {
                children.append(UIAction(title: "完整分叉", attributes: enabled(connected && !busy)) { [weak self] _ in self?.presentFork(message: nil) })
            }
            children.append(UIAction(title: "压缩上下文", attributes: enabled(connected && !busy)) { [weak self] _ in self?.confirmCompact() })
        }
        return UIMenu(title: "会话操作", children: children)
    }
    private func resetDefaults() {
        Task { [weak self] in
            guard let self, let failure = await self.state.resetSessionDefaults() else { return }
            self.showOperationFailure(failure)
        }
    }
    private func confirmCompact() {
        let alert = UIAlertController(title: "压缩上下文", message: "将请求 Windows 端压缩当前会话上下文。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "压缩", style: .default) { [weak self] _ in self?.runCompact() })
        present(alert, animated: true)
    }
    private func runCompact() {
        guard connected, !threadOperationInProgress else { return }
        threadOperationInProgress = true; render()
        Task { [weak self] in
            guard let self else { return }
            defer { self.threadOperationInProgress = false; self.render() }
            do { _ = try await self.state.repository.sessionOperation(action: "compact", session: self.state.conversation.id) }
            catch { self.showOperationFailure(RemoteErrorText.threadOperation("压缩上下文", error)) }
        }
    }
    private func showOperationFailure(_ text: String) {
        let alert = UIAlertController(title: "操作失败", message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        if presentedViewController == nil { present(alert, animated: true) }
    }
    /// "从本轮分叉" for a message, "完整分叉" for nil.
    private func presentFork(message: ConversationMessage?) {
        guard connected, !threadOperationInProgress, !state.settingsOperationInProgress else { return }
        guard let openCreatedSession else { if let message { forkMessage?(message) }; return }
        let sheet = ForkSessionViewController(state: state, message: message) { [weak self] created in
            self?.dismiss(animated: true) { openCreatedSession(created) }
        }
        sheet.onCancel = { [weak self] in
            self?.dismiss(animated: true) { if let message { self?.returnFocus(to: message.id) } }
        }
        let navigation = UINavigationController(rootViewController: sheet)
        navigation.sheetPresentationController?.detents = [.medium(), .large()]
        present(navigation, animated: true)
    }
    private func updateSendAvailability() {
        let connected = connected
        sendButton.isEnabled = connected && state.draftLoaded && !state.sending && !state.stopping
            && (!composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.items.isEmpty)
        sendButton.configuration?.showsActivityIndicator = state.sending
        sendButton.accessibilityLabel = state.sending ? "发送中" : "发送"
        plusButton.isEnabled = connected && state.draftLoaded && !state.sending
        stopButton.isHidden = !(state.generating || state.stopping)
        stopButton.configuration?.title = state.stopping ? "停止中" : "正在运行 · 停止"
        stopButton.isEnabled = connected && state.generating && !state.sending && !state.stopping
    }

    // MARK: Reading position and focus

    private func visibleAnchor() -> (String, CGFloat)? {
        guard let index = collection.indexPathsForVisibleItems.sorted().first(where: { path in
                  dataSource.itemIdentifier(for: path).map { $0 != Self.olderRow && $0 != Self.newerRow } == true }),
              let id = dataSource.itemIdentifier(for: index), let attributes = collection.layoutAttributesForItem(at: index) else { return nil }
        return (id, attributes.frame.minY - collection.contentOffset.y)
    }
    private func captureAnchor() {
        guard !compactEditor, let anchor = visibleAnchor() else { return }
        state.readingAnchor = anchor.0; state.readingOffset = anchor.1
    }
    /// The messages on screen, or the one the reader is about to be returned to.
    private var messagesBeingRead: Set<String> {
        Set(collection.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) } + [state.readingAnchor].compactMap { $0 })
    }
    /// Brings a message that is not laid out yet into the list. UIKit remembers an item the list is
    /// already at, and takes the next animated scroll (VoiceOver, the status bar) back to it.
    private func position(_ index: IndexPath, at place: UICollectionView.ScrollPosition) {
        guard collection.cellForItem(at: index) == nil else { return }
        positioning = true
        collection.scrollToItem(at: index, at: place, animated: false)
        positioning = false
    }
    private func stopScrolling() { place(at: collection.contentOffset.y) }
    /// Also stops a scroll of UIKit's own, such as its return from beyond the end of a list that got
    /// shorter, which would take the list elsewhere later. The reader's own scroll goes on.
    private func move(to y: CGFloat) {
        guard !collection.isTracking, !collection.isDecelerating else { collection.contentOffset.y = y; return }
        place(at: y)
    }
    private func place(at y: CGFloat) {
        positioning = true
        collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: y), animated: false)
        positioning = false
    }
    /// Scrolls to where `offset` puts the message with this frame. Rows near it reach their real
    /// heights only once they are laid out, which moves the message and the end again, so this goes on
    /// until it stays: twice as a rule, more often when every row has another height.
    private func settle(on index: IndexPath, offset: (CGRect) -> CGFloat) {
        for _ in 0..<10 {
            view.layoutIfNeeded()
            guard let frame = collection.layoutAttributesForItem(at: index)?.frame else { return }
            let wanted = max(-collection.adjustedContentInset.top, offset(frame))
            guard abs(collection.contentOffset.y - wanted) > 0.5 else { return }
            // Unlike `move`, this lets a scroll of the reader's own go on during a refresh.
            collection.contentOffset.y = wanted
        }
    }
    /// Puts the saved message back where the reader left it, or at the top if that is not known.
    private func returnToReadingPlace(at index: IndexPath) {
        pinnedToEnd = false
        position(index, at: .top)
        let place = state.readingOffset ?? collection.adjustedContentInset.top
        // A message that is shorter now (text size, an edit) is shown at its end.
        settle(on: index) { min(self.listEnd, $0.maxY - 1, $0.minY - place) }
        readerPositionChanged()
    }
    private func updateProtectedMessages() { state.protectedMessageIDs = Set([selectedMessage, accessibilityMessage].compactMap { $0 }) }
    @objc private func backgrounded() {
        suspended = true
        // Leaving the foreground always disconnects; the return is not another lost connection.
        if lastConnected != nil { lastConnected = false }
        leftByVoiceOver = accessibilityMessage.map { ($0, pinnedToEnd) }
        // A new reply may have arrived while VoiceOver kept an earlier message in view.
        if !focusAllowsFollowing, !isAtConversationEnd {
            pinnedToEnd = false; state.followsTail = false
        }
        captureAnchor()
        if resize != nil { missedResize = true }
        endResize()
        accessibilityMessage = nil; updateProtectedMessages()
        state.stopObserving()
    }
    /// The local draft and saved messages come back at once; the subscription waits for the target.
    @objc private func foregrounded() {
        suspended = false
        // VoiceOver is still there until it reports another element, which it may do late or not at all.
        if isVoiceOverRunning(), let left = leftByVoiceOver {
            accessibilityMessage = left.message; updateProtectedMessages()
            if left.following { pinnedToEnd = true; state.followsTail = true }
        }
        leftByVoiceOver = nil
        // Rows that already have their new size need no layout by themselves.
        if missedResize { collection.setNeedsLayout() }
        if isOnScreen { resumeConversation() }
    }
    private func resumeConversation() {
        Task {
            guard !suspended else { return }
            await state.start()
        }
    }
    @objc private func accessibilityFocusChanged(_ notification: Notification) {
        guard canRender else { return }
        var element = notification.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? UIView
        var found: String?
        while let view = element {
            if let cell = view as? MessageCell, let index = collection?.indexPath(for: cell) { found = dataSource.itemIdentifier(for: index); break }
            element = view.superview
        }
        let old = accessibilityMessage; accessibilityMessage = found; updateProtectedMessages()
        noteReadingPlace()
        if old != nil && found == nil { refreshAfterFocusChange() }
    }
    /// VoiceOver that was turned off no longer holds the list at a message.
    @objc private func voiceOverChanged() {
        guard canRender, !isVoiceOverRunning(), accessibilityMessage != nil else { return }
        accessibilityMessage = nil; updateProtectedMessages()
        refreshAfterFocusChange()
    }
    private func refreshAfterFocusChange() {
        Task { [weak self] in
            guard let self, self.canRender, self.viewIfLoaded?.window != nil else { return }
            await self.state.refresh()
        }
    }
    /// Android returns accessibility focus to the originating message after its menu, the fork
    /// dialog or the full message page closes.
    private func returnFocus(to id: String) {
        guard canRender, let index = dataSource.indexPath(for: id) else { return }
        if collection.cellForItem(at: index) == nil {
            collection.scrollToItem(at: index, at: .centeredVertically, animated: false); collection.layoutIfNeeded()
        }
        guard let cell = collection.cellForItem(at: index) else { return }
        UIAccessibility.post(notification: .layoutChanged, argument: cell)
    }
    private func restoreMessageFocus() {
        guard let id = returnFocusMessageID else { return }
        returnFocusMessageID = nil
        returnFocus(to: id)
    }

    // MARK: Messages

    /// Android: the host's full text needs a connection. A message too large for the list is
    /// read on the full message page too, which works offline for text this device has.
    private func readTitle(_ message: ConversationMessage) -> String? {
        if message.hasHostFullContent { return "查看完整消息" }
        if !message.truncated, MessagePreview.text(message.content) != message.content { return "查看完整消息" }
        return nil
    }
    /// Android `CodingMessageActionRow`: a long message shows its first lines until expanded in place.
    private func toggleExpansion(_ id: String, fromButton: Bool = false) {
        guard canRender, let index = dataSource.indexPath(for: id) else { return }
        state.expansion.toggle(id, reading: messagesBeingRead)
        // Android keeps the message's top in place: expanding the last reply shows its start.
        let top = collection.layoutAttributesForItem(at: index).map { $0.frame.minY - collection.contentOffset.y }
        if top != nil { pinnedToEnd = false; state.followsTail = false }
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems([id])
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self, self.canRender else { return }
            if let top, let index = self.dataSource.indexPath(for: id) {
                self.collection.layoutIfNeeded()
                if let frame = self.collection.layoutAttributesForItem(at: index)?.frame {
                    let end = self.listEnd
                    self.collection.contentOffset.y = min(end, max(-self.collection.adjustedContentInset.top, frame.minY - top))
                }
                self.readerPositionChanged()
            }
            // Android keeps focus where it was: on the 展开全文/收起 control when that was used.
            if fromButton, let path = self.dataSource.indexPath(for: id),
               let cell = self.collection.cellForItem(at: path) as? MessageCell {
                UIAccessibility.post(notification: .layoutChanged, argument: cell.expansionControl)
            } else { self.returnFocus(to: id) }
        }
    }
    private func canRead(_ message: ConversationMessage) -> Bool { !message.hasHostFullContent || connected }
    private func canFork(_ message: ConversationMessage) -> Bool {
        state.mode == .coding && message.canFork && connected && !threadOperationInProgress
    }
    /// Android `copyText`: a truncated message is marked so a paste never passes for the whole.
    private func copy(_ message: ConversationMessage) {
        UIPasteboard.general.string = message.truncated ? message.content + "\n" + MessagePreview.truncatedCopyNotice : message.content
    }
    private func messageAccessibilityActions(_ message: ConversationMessage) -> [UIAccessibilityCustomAction] {
        var actions: [UIAccessibilityCustomAction] = []
        if MessagePreview.isCollapsible(message.content, role: message.role) {
            let id = message.id
            actions.append(UIAccessibilityCustomAction(name: MessagePreview.expansionTitle(expanded: state.expansion.isExpanded(id))) { [weak self] _ in
                self?.toggleExpansion(id); return true
            })
        }
        if message.canCopy {
            actions.append(UIAccessibilityCustomAction(name: "复制") { [weak self] _ in self?.copy(message); return true })
        }
        if let title = readTitle(message), canRead(message) {
            actions.append(UIAccessibilityCustomAction(name: title) { [weak self] _ in self?.read(message); return true })
        }
        if canFork(message) {
            actions.append(UIAccessibilityCustomAction(name: "从本轮分叉") { [weak self] _ in self?.presentFork(message: message); return true })
        }
        return actions
    }
    private func read(_ message: ConversationMessage) {
        guard canRead(message) else { return }
        // Android keeps the reader at this message instead of jumping to the latest on return.
        state.followsTail = false; pinnedToEnd = false; state.readingAnchor = message.id
        returnFocusMessageID = message.id
        let reader = MessageContentReader(repository: state.repository, session: state.conversation.id, message: message)
        let controller = MessageReaderViewController(reader: reader, title: "完整消息", requiresConnection: message.truncated,
                                                     isCurrent: { [state] in state.isCurrent() })
        // The page keeps reading after a reconnect through the chat's current connection.
        controller.currentRepository = { [state] in state.repository }
        // Android: when the message changed on the computer, the conversation is read again
        // around it and the page restarts with the new version.
        var current = message
        controller.contentChanged = { [weak self, weak controller] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.followsTail = false; self.state.readingAnchor = current.id
                // A read already running would make this refresh return at once.
                for _ in 0..<50 where self.state.loading { try? await Task.sleep(for: .milliseconds(100)) }
                await self.state.refresh()
                guard let controller else { return }
                // Android restarts only for a new version of the same message; anything else is
                // reported instead of reading the old version again.
                guard let updated = self.state.displayedMessages.first(where: { $0.id == current.id }), updated.version != current.version else {
                    controller.contentChangeUnresolved(); return
                }
                current = updated
                controller.restart(reader: MessageContentReader(repository: self.state.repository, session: self.state.conversation.id, message: updated),
                                   requiresConnection: updated.truncated)
            }
        }
        navigationController?.pushViewController(controller, animated: true)
    }
}

extension ConversationViewController: UICollectionViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // UITextViewDelegate also inherits scroll callbacks. Scrolling the composer
        // must not change the message list's reading position or tail-following mode.
        guard scrollView === collection else { return }
        endResize()
        state.followsTail = false; pinnedToEnd = false; captureAnchor()
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === collection else { return }
        glidingAtEnd = false
        readerPositionChanged()
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === collection, !decelerate else { return }
        readerPositionChanged()
    }
    /// VoiceOver's three-finger scroll ends here, and so does UIKit's own move into a list that got shorter.
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard scrollView === collection, !positioning else { return }
        readerPositionChanged()
    }
    /// The status bar was tapped: the next read of the history is around the message shown now.
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard scrollView === collection else { return }
        readerPositionChanged()
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collection, isViewLoaded, canRender else { return }
        updateLatestButton()
    }
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? MessageCell else { return }
        if selectedMessage == cell.messageID { selectedMessage = nil }
        if accessibilityMessage == cell.messageID, !isResizing { accessibilityMessage = nil }
        cell.clearSelection(); updateProtectedMessages()
    }
    /// Android: tapping a long message expands or collapses it in place.
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let message = state.displayedMessages.first(where: { $0.id == id }),
              MessagePreview.isCollapsible(message.content, role: message.role) else { return }
        toggleExpansion(id)
    }
    /// Android "消息操作" dialog.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath), let message = state.displayedMessages.first(where: { $0.id == id }) else { return nil }
        var actions: [UIAction] = []
        if let title = readTitle(message) {
            actions.append(UIAction(title: title, attributes: canRead(message) ? [] : .disabled) { [weak self] _ in self?.read(message) })
        }
        if message.canCopy { actions.append(UIAction(title: "复制") { [weak self] _ in self?.copy(message) }) }
        if state.mode == .coding, message.canFork {
            actions.append(UIAction(title: "从本轮分叉", attributes: canFork(message) ? [] : .disabled) { [weak self] _ in self?.presentFork(message: message) })
        }
        guard !actions.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { _ in
            UIMenu(title: "消息操作", children: actions)
        }
    }
    func collectionView(_ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        guard let id = configuration.identifier as? String else { return }
        let restore = { [weak self] in
            // Opening the full message or a fork dialog moves focus deliberately.
            guard let self, self.presentedViewController == nil, self.navigationController?.topViewController === self else { return }
            self.returnFocus(to: id)
        }
        if let animator { animator.addCompletion(restore) } else { restore() }
    }
}

/// Android "从本轮分叉" / "完整分叉" dialog: stays open while running, shows errors inline,
/// closes on success and ignores repeated submissions.
@MainActor
private final class ForkSessionViewController: UIViewController, UITextFieldDelegate {
    private let state: ConversationState
    private let message: ConversationMessage?
    private let completed: @MainActor (Conversation) -> Void
    var onCancel: (@MainActor () -> Void)?
    private let field = UITextField()
    private let errorLabel = NativeUI.label(style: .footnote)
    private var createItem: UIBarButtonItem!
    private var cancelItem: UIBarButtonItem!
    private var running = false
    init(state: ConversationState, message: ConversationMessage?, completed: @escaping @MainActor (Conversation) -> Void) {
        self.state = state; self.message = message; self.completed = completed
        super.init(nibName: nil, bundle: nil); title = message == nil ? "完整分叉" : "从本轮分叉"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        let summary: String
        if let message {
            summary = message.trimTurnsAfterTurn <= 0 ? "将保留到第 \(message.turnIndex) 轮。"
                : "将保留到第 \(message.turnIndex) 轮，后续 \(message.trimTurnsAfterTurn) 轮不会进入分叉。"
        } else { summary = "将从当前完整会话历史创建分叉。" }
        let summaryLabel = NativeUI.label(summary)
        let caption = NativeUI.label("标题", style: .headline)
        field.text = state.conversation.title + " 分叉"; field.borderStyle = .roundedRect; field.clearButtonMode = .whileEditing
        field.font = .preferredFont(forTextStyle: .body); field.adjustsFontForContentSizeCategory = true
        field.accessibilityLabel = "标题"; field.autocorrectionType = .no; field.delegate = self; field.returnKeyType = .done
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        field.addAction(UIAction { [weak self] _ in self?.updateActions() }, for: .editingChanged)
        errorLabel.textColor = AppColors.error; errorLabel.isHidden = true
        let stack = UIStackView(arrangedSubviews: [summaryLabel, caption, field, errorLabel]); stack.axis = .vertical; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false; scroll.keyboardDismissMode = .interactive
        view.addSubview(scroll); scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20), stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20)])
        cancelItem = UIBarButtonItem(title: "取消", primaryAction: UIAction { [weak self] _ in
            guard let self, !self.running else { return }; self.onCancel?()
        })
        createItem = UIBarButtonItem(title: "创建", primaryAction: UIAction { [weak self] _ in self?.create() })
        createItem.style = .done
        navigationItem.leftBarButtonItem = cancelItem; navigationItem.rightBarButtonItem = createItem
        NotificationCenter.default.addObserver(self, selector: #selector(connectionChanged), name: .environmentChanged, object: nil)
        updateActions()
    }
    @objc private func connectionChanged() { updateActions() }
    private var submittedTitle: String { field.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    private func updateActions() {
        createItem.isEnabled = state.isCurrent() && !running && !submittedTitle.isEmpty && field.markedTextRange == nil
        cancelItem.isEnabled = !running
        field.isEnabled = !running
        isModalInPresentation = running; navigationController?.isModalInPresentation = running
    }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool { create(); return false }
    private func create() {
        guard state.isCurrent(), !running, field.markedTextRange == nil, !submittedTitle.isEmpty else { return }
        var extra: [String: JSONValue] = ["mode": .string(message == nil ? "full" : "fromTurn"), "title": .string(submittedTitle),
                                          "switchToCreatedSession": .bool(true)]
        if let message {
            guard let turn = message.turnID else { return }
            extra["turnId"] = .string(turn)
        }
        running = true; errorLabel.isHidden = true; updateActions()
        let operation = message == nil ? "完整分叉" : "分叉"
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.state.repository.sessionOperation(action: "fork", session: self.state.conversation.id, extra: extra)
                let created = try Conversation(result["createdSession"])
                self.running = false; self.updateActions()
                guard self.state.isCurrent() else { return }
                if result["switchToCreatedSession"].boolValue == true { self.completed(created) } else { self.onCancel?() }
            } catch {
                self.running = false
                self.errorLabel.text = RemoteErrorText.threadOperation(operation, error); self.errorLabel.isHidden = false
                self.updateActions()
                UIAccessibility.post(notification: .announcement, argument: self.errorLabel.text)
            }
        }
    }
}

@MainActor
/// Android `CodingMessageActionRow`: one compact row per message — role name, body and a small
/// footer ("仅显示开头", "展开全文"/"收起"). Tapping a long message expands or
/// collapses it; a long press opens "消息操作". VoiceOver reads the whole message as one element
/// ("codex：…") with the message actions as custom actions. The user's messages sit on the accent
/// container, replies are plain body text, and tool and system rows are smaller and muted.
private final class MessageCell: UICollectionViewListCell {
    private(set) var messageID: String?
    private let author = UILabel()
    private let body = UILabel()
    private let footer = UILabel()
    /// The element VoiceOver returns to after expanding or collapsing.
    var expansionControl: UIView { self }
    private let bubble = UIView()
    /// The text styles' own sizes, but not their fonts: with `preferredFont` a label spends
    /// milliseconds on every wrapped paragraph, a second on a long reply each time it changes.
    private static var conversationFont: UIFont { UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17)) }
    private static var outputFont: UIFont { UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15)) }
    private var leading: NSLayoutConstraint!
    private var toggle: (@MainActor () -> Void)?
    private var collapsible = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundConfiguration = .clear()
        author.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold))
        footer.font = .preferredFont(forTextStyle: .footnote)
        for label in [author, body, footer] { label.adjustsFontForContentSizeCategory = true; label.numberOfLines = 0 }
        bubble.layer.cornerRadius = 12; bubble.layer.cornerCurve = .continuous; bubble.translatesAutoresizingMaskIntoConstraints = false
        let stack = UIStackView(arrangedSubviews: [author, body, footer]); stack.axis = .vertical; stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bubble); bubble.addSubview(stack)
        // Android indents the user's own messages and keeps assistant replies full width.
        leading = bubble.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor)
        NSLayoutConstraint.activate([leading, bubble.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            bubble.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4), bubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 8), stack.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -8)])
        isAccessibilityElement = true
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    func configure(_ message: ConversationMessage, simplifyMarkdown: Bool, collapsible: Bool, expanded: Bool, toggle: @escaping @MainActor () -> Void) {
        self.toggle = toggle; self.messageID = message.id; self.collapsible = collapsible
        author.text = message.author
        let collapsed = collapsible && !expanded
        body.numberOfLines = collapsed ? MessagePreview.collapseRule(role: message.role).lines : 0
        body.lineBreakMode = collapsed ? .byTruncatingTail : .byWordWrapping
        let original = MessagePreview.text(message.content)
        let readable = ReadableMarkdown.display(original, assistant: message.role == "assistant", enabled: simplifyMarkdown)
        body.text = readable
        // Also when this phone shows only the first 8 KB of a long message (read it in full from 消息操作).
        let partial = message.truncated || original.utf8.count < message.content.utf8.count
        let notes = [partial ? MessagePreview.truncatedNotice : nil,
                     collapsible ? MessagePreview.expansionTitle(expanded: expanded) : nil].compactMap { $0 }
        footer.text = notes.joined(separator: "，")
        footer.isHidden = notes.isEmpty
        let user = message.role == "user"
        leading.constant = user ? 28 : 0
        body.font = MessagePreview.isConversation(message.role) ? Self.conversationFont : Self.outputFont
        switch message.role {
        case "user":
            bubble.backgroundColor = AppColors.accentContainer
            body.textColor = AppColors.onAccentContainer; author.textColor = AppColors.onAccentContainer
        case "assistant":
            bubble.backgroundColor = .clear
            body.textColor = .label; author.textColor = AppColors.mutedText
        default:
            bubble.backgroundColor = .secondarySystemBackground
            body.textColor = AppColors.mutedText; author.textColor = AppColors.mutedText
        }
        // The footer names what a tap does, so it takes the button colour.
        footer.textColor = collapsible ? AppColors.accent : body.textColor
        // Android `accessibilityText`: "<角色>：<正文>", marked when only the beginning is listed.
        accessibilityLabel = message.author + "：" + readable
            + (partial ? "。" + MessagePreview.truncatedNotice : "")
        accessibilityHint = collapsible ? MessagePreview.expansionTitle(expanded: expanded) : nil
        accessibilityTraits = collapsible ? .button : .staticText
    }
    /// VoiceOver activation expands or collapses a long message, as a tap does.
    override func accessibilityActivate() -> Bool {
        guard collapsible, let toggle else { return false }
        toggle(); return true
    }
    func clearSelection() {}
    override func prepareForReuse() { toggle = nil; messageID = nil; super.prepareForReuse() }
}

/// Android's 加载更早消息 / 加载更新消息 rows at the ends of the message list.
@MainActor
private final class PagingRowCell: UICollectionViewCell {
    private let button = UIButton(configuration: .plain())
    private var action: (@MainActor () -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        button.configuration?.titleLineBreakMode = .byWordWrapping
        button.addAction(UIAction { [weak self] _ in self?.action?() }, for: .primaryActionTriggered)
        button.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            button.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.layoutMarginsGuide.leadingAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func configure(title: String, identifier: String, enabled: Bool, action: @escaping @MainActor () -> Void) {
        button.configuration?.title = title
        button.accessibilityIdentifier = identifier
        button.isEnabled = enabled
        self.action = action
    }
}

/// The input below the rows that belong to it (待处理, 停止, chips). Where they do not all fit it
/// shows its end, the input with ＋ and 发送, until the reader scrolls it.
private final class ComposerScrollView: UIScrollView {
    private var laidOut = CGSize.zero
    override func layoutSubviews() {
        super.layoutSubviews()
        let heights = CGSize(width: contentSize.height, height: bounds.height)
        guard heights != laidOut else { return }
        laidOut = heights
        contentOffset.y = max(0, contentSize.height - bounds.height)
    }
}

/// The message list reports each layout pass, so a list following the end stays on it.
private final class MessageListView: UICollectionView {
    var didLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        didLayout?()
    }
}
