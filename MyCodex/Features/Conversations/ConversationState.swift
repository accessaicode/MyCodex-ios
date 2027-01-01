import CryptoKit
import Foundation

@MainActor
final class ConversationState {
    /// Replaced by `rebind(repository:isCurrent:)` when the same target reconnects.
    private(set) var repository: ConversationRepository
    let conversation: Conversation
    let mode: RemoteMode
    let key: DraftKey
    let drafts: DraftStore
    let preferences: LocalPreferences
    private(set) var isCurrent: @MainActor () -> Bool
    var onChange: (@MainActor () -> Void)?
    /// Optional background follower for accepted turns (Android `RemoteTaskForegroundService`).
    var taskTracker: RemoteTaskTracker?
    private(set) var window = MessageWindow()
    private(set) var text = ""
    private(set) var items: [DraftInputItem] = []
    private(set) var submission: DraftSubmission?
    private(set) var loading = false {
        didSet {
            guard !loading, !loadWaiters.isEmpty else { return }
            let waiters = loadWaiters; loadWaiters = []
            waiters.forEach { $0.resume() }
        }
    }
    private(set) var loaded = false
    private(set) var sending = false
    private(set) var stopping = false
    private(set) var generating = false
    /// An accepted turn that the host has not reported as running or answered yet.
    private(set) var awaitingStart = false
    /// Android `composerStatusText`: "消息已排队" and other send/stop outcomes.
    private(set) var status = ""
    /// Visible until the corresponding system message arrives, also when the turn has no saved history.
    struct TurnNotice: Equatable {
        let id: String?
        let turnID: String?
        let kind: String
        let text: String

        /// The history shows this notice, or what came after it: a retry is over once nothing runs, and a
        /// notice without a kind once another turn runs (Android `coveredBy`).
        func isOver(running: Bool?, messages: [ConversationMessage]) -> Bool {
            if kind == "retrying", running == false { return true }
            if kind == "legacy", running == true, let turnID,
               let latest = messages.last(where: { $0.turnID != nil })?.turnID, latest != turnID { return true }
            return messages.contains(where: covered)
        }
        func covered(by message: ConversationMessage) -> Bool {
            message.id == id || (kind == "retrying" && turnID != nil && message.turnID == turnID && message.endsTurn)
        }
    }
    private(set) var turnNotice: TurnNotice?
    /// Send, stop and draft failures (Android `composerStatusText`). History reads report through
    /// `historyErrorText` and `loadFailureText` instead.
    private(set) var errorText: String?
    /// Android `needsRetryLatest`: going to the latest page failed; "重试转到底部" offers it again.
    private(set) var needsRetryLatest = false
    /// Session plan mode as last read from the host; nil until known (menu item disabled).
    private(set) var planModeEnabled: Bool?
    private(set) var settingsOperationInProgress = false
    /// The saved draft has been read. The composer stays read-only until then, so typing cannot
    /// replace a draft that has not been shown yet.
    private(set) var draftLoaded = false
    var readingAnchor: String? { didSet { readingOffset = nil } }
    /// Where the anchor message was on the page; set after the anchor it belongs to.
    var readingOffset: Double?
    /// Which long messages show their full text (Android `展开全文` / `收起`).
    var expansion = MessageExpansion()
    /// Messages VoiceOver focus or an open menu sits on. Reads still run while they are set; a
    /// newly read page only may not remove them from the window.
    var protectedMessageIDs = Set<String>() {
        didSet {
            // A read kept the window for a protected message: read again once that changes.
            guard deferredForProtection, protectedMessageIDs != oldValue else { return }
            deferredForProtection = false
            scheduleRefresh()
        }
    }
    var followsTail = true
    private var editorRevision: UInt64 = 0
    private var loadGeneration: UInt64 = 0
    private var saveTask: Task<Void, Error>?
    private var eventTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var started = false
    private var draftLoad: Task<Void, Never>?
    private var observationGeneration: UInt64 = 0
    private var refreshQueued = false
    private var startBaseline: String?
    private var startPosition: HistoryPosition?
    private var queuedStart = false
    /// How many turns still have to end before the host takes up the last message it queued.
    private var queuedSends = 0
    /// The last history request before the host confirmed a turn it had already started. A later
    /// read that is idle means that turn is over, also when it left nothing in the history.
    private var startedAfterRequest: UInt64?
    private var trackingRequested = false
    /// Turn-end events seen for this session; a send compares it across its awaits.
    private var turnEnds: UInt64 = 0
    private var endedTurns: [String] = []
    private let refreshDelay: Duration
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    /// The last failed history read; cleared by the next successful one.
    private var readFailure: (subject: String, reason: String)?
    private var deferredForProtection = false
    /// Messages sent from this phone that the host history does not list yet (Android
    /// `pendingUserMessages`), in sending order.
    private var pendingMessages: [PendingUserMessage] = []
    /// Host messages that already confirmed a local message, so they cannot confirm another one.
    private var claimedMessageIDs = Set<String>()
    /// Sends the history listed while their request was still waiting for the host's answer.
    private var confirmedOperations = Set<String>()
    private var fallbackTasks: [String: Task<Void, Never>] = [:]
    /// Counts history reads, so an accepted send can wait for a page requested after acceptance.
    private var historyRequests: UInt64 = 0
    /// Counts conversation events; an end of the conversation learned before the latest event may
    /// be out of date.
    private var conversationEvents: UInt64 = 0
    private var knownTail: HistoryPosition?
    private var knownTailEvents: UInt64 = 0
    /// Android `AttachmentSettleFallbackMillis` and `QuickTailMillis`.
    nonisolated static let attachmentSettleFallback: TimeInterval = 300
    nonisolated static let quickTail: Duration = .seconds(4)

    init(repository: ConversationRepository, conversation: Conversation, mode: RemoteMode,
         binding: BindingID, drafts: DraftStore, preferences: LocalPreferences = LocalPreferences(),
         refreshDelay: Duration = .seconds(2), isCurrent: @escaping @MainActor () -> Bool) {
        self.repository = repository; self.conversation = conversation; self.mode = mode
        self.key = DraftKey(bindingID: binding, mode: mode.rawValue, sessionId: conversation.id)
        self.drafts = drafts; self.preferences = preferences; self.isCurrent = isCurrent
        self.refreshDelay = refreshDelay
    }
    var latestAssistantMessageID: String? { window.latestAssistantMessageID }
    /// What the message list shows: the loaded host messages, followed by this phone's messages
    /// the host has not listed yet while the loaded window reaches the end (Android
    /// `appendPendingUserMessages`).
    var displayedMessages: [ConversationMessage] {
        let messages = window.messages
        guard !pendingMessages.isEmpty else { return messages }
        let reachesTail = window.tailConnected, empty = window.pages.isEmpty
        var known = Set(messages.map(\.id))
        let local = pendingMessages.filter { reachesTail || (empty && !$0.restored) }.map(\.message)
        return messages + local.filter { known.insert($0.id).inserted }
    }
    /// Android `historyErrorText`: why the last history read failed while messages are shown,
    /// e.g. "加载更早消息失败：<原因>".
    var historyErrorText: String? {
        guard let readFailure, !displayedMessages.isEmpty else { return nil }
        return readFailure.subject + "失败：" + readFailure.reason
    }
    /// Android's message-list error panel: why no messages could be loaded.
    var loadFailureText: String? {
        guard let readFailure, displayedMessages.isEmpty else { return nil }
        return "消息加载失败：" + readFailure.reason
    }
    /// Android `editorEnabled = !sending`: the input, ＋ and chips are locked while sending.
    var editorLocked: Bool { sending }
    func start() async {
        guard !started else { return }
        started = true
        observationGeneration &+= 1
        let observation = observationGeneration
        // The local draft does not need the target; only the subscription and history do.
        await loadDraft()
        guard started, observation == observationGeneration else { return }
        await connect(observation)
    }
    /// Reads the saved draft once per chat. A later appearance keeps the text in memory, which may
    /// be newer than the file while its write is still queued.
    private func loadDraft() async {
        if let draftLoad { await draftLoad.value; return }
        let load = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let saved = try await self.drafts.load(self.key)
                // Text edited in this chat (only possible programmatically before the read) wins.
                if self.editorRevision == 0 { self.text = saved.text; self.items = saved.inputItems }
                if !self.sending { self.submission = saved.submission; self.restoreUncertainSend() }
                self.readingAnchor = saved.readingAnchor; self.readingOffset = saved.readingOffset
                if let expansion = saved.messageExpansion { self.expansion.restore(expansion) }
                self.followsTail = self.readingAnchor == nil
                self.draftLoaded = true
            } catch {
                // Stay read-only and try again on the next appearance instead of overwriting the file.
                self.errorText = error.localizedDescription
                self.draftLoad = nil
            }
            self.onChange?()
        }
        draftLoad = load
        await load.value
    }
    /// Subscribes, then reads the history. A chat shown while its target is not connected keeps
    /// its draft and waits for `rebind`.
    private func connect(_ observation: UInt64) async {
        guard isCurrent() else { onChange?(); return }
        // Events may have been missed while not observing (Android `reload`).
        conversationEvents &+= 1
        // Subscribe before reading the snapshot so a mutation during that read is not lost.
        let stream = await repository.gateway.events()
        guard started, observation == observationGeneration, isCurrent() else { return }
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled, self.started,
                      self.observationGeneration == observation, self.isCurrent() else { return }
                self.observe(event)
            }
        }
        onChange?()
        await refresh()
        // Android re-reads plan mode whenever the chat becomes active (it may change in settings).
        await loadPlanMode()
    }
    /// The same target reconnected: follow the new connection while keeping the draft, the loaded
    /// messages and the reading position (`ReconnectingPage`).
    func rebind(repository: ConversationRepository, isCurrent: @escaping @MainActor () -> Bool) {
        self.repository = repository; self.isCurrent = isCurrent
        observationGeneration &+= 1
        eventTask?.cancel(); eventTask = nil; refreshTask?.cancel(); refreshTask = nil
        loadGeneration &+= 1; loading = false; refreshQueued = false
        onChange?()
        guard started else { return }
        let observation = observationGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.loadDraft()
            guard self.started, observation == self.observationGeneration else { return }
            await self.connect(observation)
        }
    }
    private func observe(_ event: RemoteEvent) {
        let target = event.payload["sessionId"].stringValue
        guard target == conversation.id || target == nil else { return }
        if target == conversation.id, event.eventType == mode.command("session.history.changed") {
            // A rewritten history has no comparable end: neither local messages nor send positions carry over.
            pendingMessages.removeAll(); claimedMessageIDs.removeAll(); confirmedOperations.removeAll()
            fallbackTasks.values.forEach { $0.cancel() }; fallbackTasks.removeAll()
            turnNotice = nil
            clearQueuedSends()
            endedTurns.removeAll()
            knownTail = nil; conversationEvents &+= 1
            onChange?()
        }
        let finished = [mode.command("message.completed"), mode.command("message.failed")].contains(event.eventType)
        if target == conversation.id, finished || event.eventType == mode.command("session.updated") {
            let id = event.payload["noticeId"].nonBlankString
            let turnID = event.payload["turnId"].nonBlankString
            // A delayed terminal event already in history cannot finish a newer turn.
            if let id, window.messages.contains(where: { $0.id == id }) { return }
            if let turnID, endedTurns.contains(turnID) {
                // Let a more specific reason replace the generic error for this same turn.
                if let id, id == turnNotice?.id, turnNotice?.kind == "failed",
                   let kind = event.payload["noticeKind"].nonBlankString, let text = RemoteErrorText.turnText(kind) {
                    turnNotice = TurnNotice(id: id, turnID: turnID, kind: kind, text: text)
                    onChange?()
                }
                scheduleRefresh()
                return
            }
            if finished, let turnID { recordEnd(turnID) }
            conversationEvents &+= 1
            if event.eventType == mode.command("message.completed") || event.payload["turnStarted"].boolValue == true {
                turnNotice = nil
            } else if let kind = event.payload["noticeKind"].nonBlankString, let text = RemoteErrorText.turnText(kind) {
                let notice = TurnNotice(id: id, turnID: turnID, kind: kind, text: text)
                if !window.messages.contains(where: notice.covered),
                   id == nil || id != turnNotice?.id || kind != "failed" {
                    turnNotice = notice
                }
            } else if finished && !stopping && turnNotice == nil {
                // Old hosts use this same event for a failure and a user interruption.
                turnNotice = TurnNotice(id: nil, turnID: turnID, kind: "legacy", text: "本轮已停止或失败，请在电脑端查看详情。")
            } else if !finished, let turnID, let shown = turnNotice, let old = shown.turnID,
                      (shown.kind == "legacy" && old != turnID) || (shown.kind == "retrying" && old == turnID) {
                // Another turn is running (old hosts send no `turnStarted`), or the retry got through.
                turnNotice = nil
            }
            if !finished { onChange?() }
        }
        // Android `isCurrentGenerationFinishedEvent`: hosts without a `generating` flag still end here.
        if target == conversation.id, finished {
            // Failures can be reported more than once for one turn, so turns are counted by their ID.
            let turn = event.payload["turnId"].nonBlankString ?? event.payload["messageId"].nonBlankString
            for index in pendingMessages.indices where pendingMessages[index].outcome != .uncertain {
                if let turn { pendingMessages[index].finishedTurnKeys.insert(turn) } else { pendingMessages[index].anonymousFinishedTurns += 1 }
            }
            generating = false; awaitingStart = false; turnEnds &+= 1
            if queuedSends > 1 { queuedSends -= 1 } else { clearQueuedSends() }
            updateTracking()
            onChange?()
        }
        scheduleRefresh()
    }
    private func clearQueuedSends() {
        // The queue is the only thing `status` reports.
        queuedSends = 0; status = ""
    }
    private func recordEnd(_ turnID: String) {
        guard !endedTurns.contains(turnID) else { return }
        endedTurns.append(turnID)
        if endedTurns.count > 16 { endedTurns.removeFirst() }
    }
    func stopObserving() {
        started = false; observationGeneration &+= 1; eventTask?.cancel(); refreshTask?.cancel()
        eventTask = nil; refreshTask = nil; loadGeneration &+= 1; loading = false
        refreshQueued = false
        fallbackTasks.values.forEach { $0.cancel() }; fallbackTasks.removeAll()
        // An unread draft keeps its saved reading position.
        guard draftLoaded else { return }
        let anchor = followsTail ? nil : hostReadingAnchor, offset = readingOffset, expansion = expansion
        let previous = saveTask
        let drafts = drafts, key = key
        saveTask = Task {
            // A draft write failure must still block sending. A failed reading position must not.
            try await previous?.value
            do { try await drafts.saveReadingAnchor(key, messageId: anchor, offset: offset, expansion: expansion) }
            catch { await Diagnostics.shared.record(stage: .storage, outcome: .failed, code: .storage) }
        }
    }
    func edit(text: String, items: [DraftInputItem]? = nil) {
        self.text = text
        if let items { self.items = items }
        editorRevision &+= 1
        forgetAbandonedUncertainSends()
        let revision = editorRevision, snapshotText = self.text, snapshotItems = self.items
        let previous = saveTask, drafts = drafts, key = key
        saveTask = Task { [weak self] in
            // A failed earlier write must not prevent a later explicit edit from retrying.
            _ = try? await previous?.value
            do {
                _ = try await drafts.edit(key, text: snapshotText, inputItems: snapshotItems)
                if let self, self.editorRevision == revision { self.errorText = nil }
            } catch {
                if let self { self.errorText = "草稿未保存：" + error.localizedDescription; self.onChange?() }
                throw error
            }
        }
    }
    /// Reads the history: `.replace` reloads around the reader (the latest page while following
    /// the end), `.older` and `.newer` load the next page (Android "加载更早消息"/"加载更新消息").
    func refresh(direction: MessageWindow.Direction = .replace) async {
        await load(direction == .older ? .older : direction == .newer ? .newer : .refresh)
    }
    /// Android `goToLatest`: loads the latest page and follows the end again. A request while
    /// another read runs waits for it instead of being dropped.
    func goToLatest() async {
        followsTail = true
        await waitForIdle()
        await load(.latest)
    }
    /// Android `retryGoToLatest` ("重试转到底部").
    func retryLatest() async {
        guard needsRetryLatest else { return }
        await goToLatest()
    }
    private func waitForIdle() async {
        while loading { await withCheckedContinuation { loadWaiters.append($0) } }
    }
    private enum Load {
        case refresh, older, newer, latest
        var direction: MessageWindow.Direction { self == .older ? .older : self == .newer ? .newer : .replace }
        /// Android `PageDirection.failureSubject()`.
        var failureSubject: String {
            switch self {
            case .refresh: "消息刷新"
            case .older: "加载更早消息"
            case .newer: "加载更新消息"
            case .latest: "转到底部"
            }
        }
    }
    /// A reading position on a local message cannot be found by the host.
    private var hostReadingAnchor: String? {
        readingAnchor.flatMap { $0.hasPrefix(ConversationMessage.localIDPrefix) ? nil : $0 }
    }
    private func load(_ kind: Load) async {
        guard !loading, isCurrent() else { return }
        // The previous error stays until this read finishes, so 2-second polling does not make
        // the status flip (and be re-announced) while reads keep failing.
        loading = true; onChange?()
        loadGeneration &+= 1
        let generation = loadGeneration
        let direction = kind.direction
        var reloadLatest = false
        var confirmed: [PendingUserMessage] = []
        do {
            let anchor = kind == .refresh && !followsTail ? hostReadingAnchor : nil
            var events = conversationEvents
            historyRequests &+= 1
            var request = historyRequests
            var page = try await repository.page(session: conversation.id,
                before: direction == .older ? window.older : nil,
                after: direction == .newer ? window.newer : nil,
                anchor: anchor)
            // Android: a reading anchor the host no longer knows falls back to the latest page.
            let missingAnchor = anchor != nil && !page.anchorFound
            if missingAnchor {
                guard generation == loadGeneration, isCurrent() else { abandonLoad(generation); return }
                events = conversationEvents; historyRequests &+= 1; request = historyRequests
                page = try await repository.page(session: conversation.id)
            }
            guard generation == loadGeneration, isCurrent() else { abandonLoad(generation); return }
            if missingAnchor, readingAnchor == anchor { readingAnchor = nil }
            // An older page says nothing about the end of the conversation.
            let reachesTail = direction != .older && page.tailConnected
            if reachesTail { noteTail(page, events: events) }
            if direction == .replace, window.wouldDrop(protectedMessageIDs, replacingWith: page) {
                // VoiceOver focus (or an open menu) is on a message this page does not list. Keep
                // it, update what is shown, and rebuild the window once the focus moves.
                window.update(from: page)
                deferredForProtection = true
            } else {
                try window.merge(page, direction: direction, protecting: protectedMessageIDs)
                if reachesTail { confirmed = reconcilePendingMessages(page, request: request) }
            }
            loaded = true
            readFailure = nil
            if kind != .refresh { needsRetryLatest = false }
            var running: Bool?
            if events == conversationEvents {
                applyGenerating(page, request: request)
                // The idle history of the turn before says nothing about one that still has to start.
                if reachesTail, !awaitingStart { running = page.generating }
            }
            // Nothing runs, so nothing waits: the events that said so were missed or are still on their way.
            if running == false { clearQueuedSends() }
            if let notice = turnNotice, notice.isOver(running: running, messages: window.messages) { turnNotice = nil }
        } catch {
            guard generation == loadGeneration, isCurrent() else { abandonLoad(generation); return }
            if direction != .replace, let code = RemoteErrorText.code(error), ["history_changed", "invalid_cursor"].contains(code) {
                // Android reloads around the reading position instead of asking the user to.
                reloadLatest = true
            } else {
                readFailure = (kind.failureSubject, RemoteErrorText.reason(error))
            }
            if kind != .refresh { needsRetryLatest = kind == .latest }
        }
        guard generation == loadGeneration else { return }
        loading = false; onChange?()
        if !confirmed.isEmpty { await settleConfirmedSends(confirmed) }
        if reloadLatest { await refresh(); return }
        if generating || refreshQueued { scheduleRefresh() }
    }
    /// A read whose connection is no longer current ends without a result, so a later read (or a
    /// send waiting for this one) is not blocked by it.
    private func abandonLoad(_ generation: UInt64) {
        guard generation == loadGeneration else { return }
        loading = false; onChange?()
    }
    /// An accepted turn stays "running" until the host starts it or answers (Android tracker
    /// `awaitingStart`); a queued turn may still return the previous idle history.
    private func applyGenerating(_ page: MessagePage, request: UInt64) {
        let end = page.terminalNotice
        let turnID = end == nil ? page.messages.last { $0.id == page.latestAssistantMessageID }?.turnID : end?.turnID
        if awaitingStart {
            let answered = page.latestAssistantMessageID != nil && page.latestAssistantMessageID != startBaseline
            let replayedEnd = turnID.map { endedTurns.contains($0) } ?? false
            let over = page.generating == false && startedAfterRequest.map { request > $0 } == true
            if page.generating == true || over || (!replayedEnd && (answered || page.hasNewTerminalNotice(after: startPosition, queued: queuedStart))) {
                awaitingStart = false
            }
        }
        if !awaitingStart { generating = page.generating ?? generating }
        if page.generating == false { stopping = false }
        // The post-acceptance refresh must still recognise an answer seen before its receipt.
        if !sending, !awaitingStart, page.tailConnected, page.generating == false, let turnID {
            recordEnd(turnID)
        }
        updateTracking()
    }

    private func updateTracking() {
        if generating {
            if !trackingRequested { trackTask() }
        } else if trackingRequested {
            // The tracker re-reads the history and owns the terminal decision.
            taskTracker?.refresh(binding: key.bindingID, mode: mode, session: conversation.id)
            trackingRequested = false
        }
    }
    private func trackTask(position: HistoryPosition? = nil, queued: Bool = false, replacingIdle: Bool = false) {
        taskTracker?.track(binding: key.bindingID, mode: mode, session: conversation.id, latestAssistant: latestAssistantMessageID,
                           position: position, queued: queued, replacingIdle: replacingIdle, knownEnds: endedTurns)
        trackingRequested = true
    }
    func send() async {
        guard !sending, !stopping, isCurrent() else { return }
        turnNotice = nil
        sending = true; errorText = nil; status = ""; onChange?()
        // A send before the chat appeared reads the saved draft (and its submission) first.
        if !draftLoaded {
            await loadDraft()
            guard draftLoaded else { sending = false; onChange?(); return }
        }
        var active: DraftSubmission?
        do {
            try await saveTask?.value
            guard isCurrent() else { throw TransportError.disconnected }
            let submittedRevision = editorRevision
            let previous = submission
            var submitted = try await drafts.beginSubmission(key)
            active = submitted; submission = submitted
            // Android shows the message at the end of the list at once.
            let retried = showPendingMessage(for: submitted)
            onChange?()
            // Only messages after the current end of the conversation can confirm a new message,
            // so learn that end first. A repeated send keeps what its first attempt knew.
            if !retried, submitted.position == nil, previous?.operationId != submitted.operationId {
                if !tailIsCurrent { await learnTailQuickly() }
                if tailIsCurrent, let position = knownTail {
                    setPendingPosition(position, operation: submitted.operationId)
                    submitted.position = position
                    active = submitted; submission = submitted
                    // Best effort: without it a later visit cannot recognise an uncertain send.
                    _ = try? await drafts.recordSubmissionPosition(key, requestId: submitted.requestId, position: position)
                }
            }
            // Snapshot the tracker's prior completions before dispatch. An end during send can belong to this request.
            guard isCurrent() else { throw TransportError.disconnected }
            for turn in taskTracker?.knownEnds(binding: key.bindingID, mode: mode, session: conversation.id) ?? [] {
                recordEnd(turn)
            }
            let baseline = latestAssistantMessageID
            let endsBeforeSend = turnEnds, queuedBefore = queuedSends
            let receipt = try await repository.send(session: conversation.id, text: submitted.text, items: submitted.inputItems,
                                                    requestID: submitted.requestId, operationID: submitted.operationId)
            // The host accepted the message. Local bookkeeping below can no longer make it uncertain.
            active = nil
            await accepted(submitted, receipt: receipt, submittedRevision: submittedRevision,
                           baseline: baseline, endsBeforeSend: endsBeforeSend, queuedBefore: queuedBefore)
        } catch {
            if let active {
                let code = RemoteErrorText.code(error)
                let uncertain = code == nil || RemoteErrorText.uncertainSendCodes.contains(code ?? "")
                // The history already listed this message while the request waited, so it landed.
                let listed = uncertain && confirmedOperations.remove(active.operationId) != nil
                let landed = listed ? await confirmLanded(requestID: active.requestId) : false
                if !landed {
                    do { submission = try await drafts.resolveSubmission(key, requestId: active.requestId, outcome: uncertain ? .uncertain : .rejected).submission }
                    catch { submission = active; submission?.status = .uncertain }
                    if submission?.status == .uncertain {
                        updatePending(active.operationId) { $0.outcome = .uncertain }
                        errorText = RemoteErrorText.uncertainSendText
                    } else {
                        // Android removes the local message of a refused send.
                        removePending(active.operationId)
                        errorText = RemoteErrorText.failure("发送", error)
                    }
                }
            } else {
                errorText = error.localizedDescription
            }
        }
        sending = false; onChange?()
        if started && isCurrent() {
            // Android goes to the latest page after a send; a read already running is waited for.
            await waitForIdle()
            if started { await refresh() }
        }
    }
    /// Android `onAccepted`: start following the task, clear what was sent and play the cue. A
    /// failure to record this on the phone is reported, but the send stays accepted.
    private func accepted(_ submitted: DraftSubmission, receipt: ConversationRepository.SendReceipt, submittedRevision: UInt64,
                          baseline: String?, endsBeforeSend: UInt64, queuedBefore: Int) async {
        confirmedOperations.remove(submitted.operationId)
        let acceptedAfterRequest = historyRequests
        updatePending(submitted.operationId) { pending in
            pending.outcome = .accepted
            pending.acceptedAfterRequest = historyRequests
            pending.acceptedAt = Date()
            pending.queued = receipt.dispatchMode == "queue"
        }
        if let pending = pendingMessages.first(where: { $0.operationID == submitted.operationId }), pending.text.isEmpty {
            scheduleAttachmentFallback(submitted.operationId)
        }
        _ = try? await saveTask?.value
        let revision = editorRevision
        do {
            let saved = try await drafts.resolveSubmission(key, requestId: submitted.requestId, outcome: .accepted)
            submission = saved.submission
            if revision == editorRevision { text = saved.text; items = saved.inputItems }
        } catch {
            var done = submitted; done.status = .accepted; done.text = ""; done.inputItems = []
            submission = done
            // Android `clearAccepted`: only what was sent is cleared, never newer input.
            if editorRevision == submittedRevision, text.trimmingCharacters(in: .whitespacesAndNewlines) == submitted.text,
               items == submitted.inputItems { text = ""; items = [] }
            errorText = "草稿未保存：" + error.localizedDescription
            // Record the acceptance with the next draft write; a resend of the same text would also
            // reuse the operation ID, so the host would not run it twice.
            let previous = saveTask, drafts = drafts, key = key, requestID = submitted.requestId
            saveTask = Task {
                _ = try? await previous?.value
                _ = try? await drafts.resolveSubmission(key, requestId: requestID, outcome: .accepted)
            }
        }
        guard isCurrent() else { return }
        preferences.notify(.messageSent)
        if receipt.dispatchMode == "queue" { queuedSends = max(0, queuedBefore + 1 - Int(turnEnds &- endsBeforeSend)) }
        status = receipt.dispatchMode == "queue" && queuedSends > 0 ? "消息已排队" : ""
        // Android sets generating immediately and starts following the task. A turn-end event
        // that already arrived during the awaits above must not be overwritten.
        followsTail = true; readingAnchor = nil
        if turnEnds == endsBeforeSend {
            let wasIdle = !generating
            generating = true; awaitingStart = true; startBaseline = baseline
            startPosition = submitted.position
            queuedStart = receipt.dispatchMode == "queue"
            startedAfterRequest = ["start", "steer"].contains(receipt.dispatchMode) ? acceptedAfterRequest : nil
            trackTask(position: startPosition, queued: queuedStart, replacingIdle: wasIdle && !queuedStart)
        }
    }
    func stopGeneration() async {
        // The stop control is only offered while generating; the state does not second-guess it.
        guard isCurrent(), !stopping, !sending else { return }
        stopping = true; errorText = nil; status = ""; onChange?()
        defer { stopping = false; onChange?() }
        do {
            _ = try await repository.stop(session: conversation.id)
            // A successful user stop ends tracking silently (Android `updateTracking(stopped = true)`).
            trackingRequested = false
            taskTracker?.untrack(binding: key.bindingID, mode: mode, session: conversation.id)
            generating = false; awaitingStart = false; stopping = false
            if started { await refresh() }
        }
        catch { errorText = RemoteErrorText.failure("停止", error); onChange?() }
    }

    // MARK: Session menu (Android chat top-bar menu)

    /// Android `copyAllMessagesText`: only what this device shows, a truncated message marked
    /// as only its beginning (`copyText`).
    var loadedMessagesText: String {
        displayedMessages.map { message in
            message.author + ": " + (message.truncated ? message.content + "\n" + MessagePreview.truncatedCopyNotice : message.content)
        }.joined(separator: "\n\n")
    }
    private var settings: SettingsRepository { SettingsRepository(gateway: repository.gateway) }
    func loadPlanMode() async {
        guard isCurrent() else { return }
        do {
            let snapshot = try await settings.loadSession(mode: mode, sessionID: conversation.id)
            guard isCurrent() else { return }
            planModeEnabled = snapshot.raw["isPlanModeEnabled"].boolValue
            onChange?()
        } catch { }
    }
    /// Returns an error text for the "操作失败" dialog; nil on success or when not attempted.
    func togglePlanMode() async -> String? {
        guard isCurrent(), let current = planModeEnabled, !settingsOperationInProgress else { return nil }
        settingsOperationInProgress = true; onChange?()
        defer { settingsOperationInProgress = false; onChange?() }
        do {
            let result = try await settings.saveSession(mode: mode, sessionID: conversation.id, changes: ["isPlanModeEnabled": .bool(!current)])
            planModeEnabled = result.raw["isPlanModeEnabled"].boolValue ?? !current
            return nil
        } catch { return nil } // Android leaves the switch unchanged without a dialog.
    }
    /// Android "恢复默认": model, reasoning effort and permission follow the target defaults again.
    func resetSessionDefaults() async -> String? {
        guard isCurrent(), !settingsOperationInProgress else { return nil }
        settingsOperationInProgress = true; onChange?()
        defer { settingsOperationInProgress = false; onChange?() }
        do {
            _ = try await settings.saveSession(mode: mode, sessionID: conversation.id,
                changes: ["modelId": .null, "reasoningEffort": .null, "approvalMode": .null])
            return nil
        } catch { return RemoteErrorText.threadOperation("恢复默认", error) }
    }

    // MARK: Messages sent from this phone (Android `CodingConversationController`)

    /// Adds the local message of `submitted`, or reuses the one of its earlier attempt (the same
    /// operation after an uncertain result). Returns whether it was such a repeat.
    private func showPendingMessage(for submitted: DraftSubmission) -> Bool {
        if let index = pendingMessages.firstIndex(where: { $0.operationID == submitted.operationId }) {
            pendingMessages[index].outcome = .inFlight
            pendingMessages[index].requestID = submitted.requestId
            pendingMessages[index].restored = false
            return true
        }
        let shown = Set(window.messages.map(\.id))
        guard var pending = PendingUserMessage(text: submitted.text, items: submitted.inputItems, operationID: submitted.operationId,
                                               requestID: submitted.requestId, shownMessageIDs: shown) else { return false }
        pending.position = submitted.position
        pendingMessages.append(pending)
        return false
    }
    /// Android `restoreUncertainSend`: a send the draft still remembers as uncertain from an
    /// earlier visit is shown again, so the history can confirm it. A draft edited since then
    /// gave it up (Android drops the submission on any edit).
    private func restoreUncertainSend() {
        guard let saved = submission, saved.status == .uncertain,
              !pendingMessages.contains(where: { $0.operationID == saved.operationId }),
              text.trimmingCharacters(in: .whitespacesAndNewlines) == saved.text.trimmingCharacters(in: .whitespacesAndNewlines),
              items == saved.inputItems,
              var pending = PendingUserMessage(text: saved.text.trimmingCharacters(in: .whitespacesAndNewlines), items: saved.inputItems,
                                               operationID: saved.operationId, requestID: saved.requestId, shownMessageIDs: []) else { return }
        pending.outcome = .uncertain
        pending.position = saved.position
        pending.restored = true
        pendingMessages.append(pending)
    }
    /// Android `forgetUncertainSendsExcept`: editing the draft away from an uncertain send gives
    /// that send up; its local message disappears and can no longer take a host message.
    private func forgetAbandonedUncertainSends() {
        let current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let abandoned = Set(pendingMessages.filter { $0.outcome == .uncertain && ($0.text != current || $0.items != items) }.map(\.operationID))
        guard !abandoned.isEmpty else { return }
        pendingMessages.removeAll { abandoned.contains($0.operationID) }
        if !pendingMessages.contains(where: { $0.outcome == .uncertain }), errorText == RemoteErrorText.uncertainSendText { errorText = nil }
        onChange?()
    }
    private func updatePending(_ operation: String, _ change: (inout PendingUserMessage) -> Void) {
        guard let index = pendingMessages.firstIndex(where: { $0.operationID == operation }) else { return }
        change(&pendingMessages[index])
    }
    private func setPendingPosition(_ position: HistoryPosition, operation: String) {
        updatePending(operation) { if $0.position == nil { $0.position = position } }
    }
    private func removePending(_ operation: String) {
        pendingMessages.removeAll { $0.operationID == operation }
        confirmedOperations.remove(operation)
        fallbackTasks.removeValue(forKey: operation)?.cancel()
        if pendingMessages.isEmpty { claimedMessageIDs.removeAll() }
    }
    private var tailIsCurrent: Bool { knownTail != nil && knownTailEvents == conversationEvents }
    /// Where a page that reaches the end of the conversation says it ends.
    private func noteTail(_ page: MessagePage, events: UInt64) {
        knownTail = HistoryPosition(afterMessageId: page.messages.last?.id)
        knownTailEvents = events
    }
    /// Android `learnTailQuickly`: asks the host where the conversation ends without changing the
    /// shown messages. A send waits at most `quickTail` for it; without an answer the message
    /// simply has no known position.
    private func learnTailQuickly() async {
        let events = conversationEvents
        let repository = repository, session = conversation.id, limit = Self.quickTail
        let race = FirstAnswer<MessagePage?>()
        var timer: Task<Void, Never>?
        let page = await withCheckedContinuation { (continuation: CheckedContinuation<MessagePage?, Never>) in
            race.continuation = continuation
            Task { @MainActor in race.finish(try? await repository.page(session: session)) }
            timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                race.finish(nil)
            }
        }
        timer?.cancel()
        guard let page, page.tailConnected else { return }
        noteTail(page, events: events)
    }
    /// Android `scheduleAttachmentFallback`: an accepted message without text settles at the
    /// latest after `attachmentSettleFallback`, so the end is read again then.
    private func scheduleAttachmentFallback(_ operation: String) {
        fallbackTasks[operation]?.cancel()
        let delay = Duration.seconds(Self.attachmentSettleFallback)
        fallbackTasks[operation] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.fallbackTasks[operation] = nil
            guard self.pendingMessages.contains(where: { $0.operationID == operation }) else { return }
            self.updatePending(operation) { $0.fallbackElapsed = true }
            self.scheduleRefresh()
        }
    }
    /// Android `reconcilePendingUserMessages`: removes the local messages that `page` (which
    /// reaches the end of the conversation) now lists and returns them. Only user messages after
    /// the position a message was sent at can be that message.
    private func reconcilePendingMessages(_ page: MessagePage, request: UInt64) -> [PendingUserMessage] {
        guard !pendingMessages.isEmpty else { return [] }
        let now = Date()
        var confirmed: [PendingUserMessage] = []
        // Sends known to have landed (or still waiting) claim host messages before uncertain ones may.
        let ordered = pendingMessages.enumerated()
            .sorted { ($0.element.outcome.rawValue, $0.offset) < ($1.element.outcome.rawValue, $1.offset) }
            .map(\.element)
        for pending in ordered {
            let (positioned, candidates) = pending.candidates(in: page.messages)
            let available = candidates.filter { !claimedMessageIDs.contains($0.id) }
            // After its position the first match is the closest to the send; without one the newest is the likeliest.
            let match = positioned ? available.first(where: pending.isShown(as:)) : available.last(where: pending.isShown(as:))
            guard match != nil || pending.settlesWithoutText(available, request: request, now: now) else { continue }
            if let match { claimedMessageIDs.insert(match.id) }
            pendingMessages.removeAll { $0.operationID == pending.operationID }
            fallbackTasks.removeValue(forKey: pending.operationID)?.cancel()
            if pending.outcome == .inFlight { confirmedOperations.insert(pending.operationID) }
            confirmed.append(pending)
        }
        if pendingMessages.isEmpty { claimedMessageIDs.removeAll() }
        return confirmed
    }
    /// Android `settleConfirmedSends`: ends the "result unknown" state of sends the history now
    /// lists and clears what was sent from the draft.
    private func settleConfirmedSends(_ confirmed: [PendingUserMessage]) async {
        let uncertain = confirmed.filter { $0.outcome == .uncertain }
        guard !uncertain.isEmpty else { return }
        for pending in uncertain { await confirmLanded(requestID: pending.requestID) }
        onChange?()
    }
    /// Android `confirmSubmission`: a send whose result was uncertain landed; it ends like an
    /// accepted one, clearing only what was sent.
    @discardableResult
    private func confirmLanded(requestID: String) async -> Bool {
        _ = try? await saveTask?.value
        let revision = editorRevision
        guard let saved = try? await drafts.resolveSubmission(key, requestId: requestID, outcome: .accepted) else { return false }
        submission = saved.submission
        if revision == editorRevision { text = saved.text; items = saved.inputItems }
        // The warning stays while another send is still unconfirmed.
        if !pendingMessages.contains(where: { $0.outcome == .uncertain }), errorText == RemoteErrorText.uncertainSendText { errorText = nil }
        return true
    }

    private func scheduleRefresh() {
        guard started else { return }
        refreshQueued = true
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let delay = self?.refreshDelay else { return }
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            // A slow snapshot may still be in flight when the coalescing timer fires.
            // Keep the invalidation until that snapshot finishes instead of dropping it.
            guard !self.loading else { return }
            self.refreshQueued = false
            await self.refresh()
        }
    }
}

extension ConversationMessage {
    /// Android `LocalUserMessageIdPrefix`: rows for messages the host has not listed yet.
    static let localIDPrefix = "local-user-"
    /// A message sent from this phone that the host history does not list yet. It has no host
    /// actions (no fork, no full content) and is replaced once the host lists it.
    var isLocal: Bool { id.hasPrefix(Self.localIDPrefix) }
}

/// Android `PendingUserMessage`: a message sent from this phone that the host history does not
/// list yet.
private struct PendingUserMessage {
    /// Also the order in which they may claim host messages.
    enum Outcome: Int { case accepted, inFlight, uncertain }
    let message: ConversationMessage
    /// The trimmed text that was sent.
    let text: String
    let items: [DraftInputItem]
    let operationID: String
    var requestID: String
    /// Host messages on screen when it was sent; a fallback for accepted sends without a position.
    let shownMessageIDs: Set<String>
    var outcome = Outcome.inFlight
    var position: HistoryPosition?
    /// The last history read started before the host accepted this send.
    var acceptedAfterRequest = UInt64.max
    var acceptedAt = Date.distantFuture
    var queued = false
    /// Turns that finished since it was sent, by turn ID; reports without an ID count one each.
    var finishedTurnKeys = Set<String>()
    var anonymousFinishedTurns = 0
    var fallbackElapsed = false
    /// Restored from the draft; shown once a loaded window reaches the end.
    var restored = false
    var finishedTurns: Int { finishedTurnKeys.count + anonymousFinishedTurns }

    init?(text: String, items: [DraftInputItem], operationID: String, requestID: String, shownMessageIDs: Set<String>) {
        // Android shows the attachment names for a message without text.
        let content = text.isEmpty ? items.map { item in
            item.name.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? item.path
        }.joined(separator: "、") : text
        guard let message = try? ConversationMessage(.object(["id": .string(ConversationMessage.localIDPrefix + operationID),
                                                              "role": .string("user"), "content": .string(content)])) else { return nil }
        self.message = message; self.text = text; self.items = items
        self.operationID = operationID; self.requestID = requestID; self.shownMessageIDs = shownMessageIDs
    }

    /// Android `isShownAs`: whether the host lists this message as `remote`.
    func isShown(as remote: ConversationMessage) -> Bool {
        let remoteText = remote.content.replacingOccurrences(of: "\r\n", with: "\n")
        if text.isEmpty {
            // Windows lists attached files as "Attached 1 file: <name>"; skills add nothing to match.
            let mentions = items.filter { $0.type != "skill" }
            return !mentions.isEmpty && mentions.count == items.count && mentions.allSatisfy { item in
                [item.name, item.displayName].compactMap { $0 }.contains {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && remoteText.contains($0)
                }
            }
        }
        if remote.truncated, remote.version == "c1." + Self.contentHash(text) { return true }
        let localText = text.replacingOccurrences(of: "\r\n", with: "\n")
        // Windows lists attached files after the typed text ("text\nAttached 1 file: …").
        return (!remote.truncated && remoteText == localText) || (!items.isEmpty && remoteText.hasPrefix(localText + "\n"))
    }
    /// User messages of `messages` that can be this message, and whether they come from its
    /// position (those after it) rather than the fallback for an accepted send without one.
    func candidates(in messages: [ConversationMessage]) -> (positioned: Bool, [ConversationMessage]) {
        let users = messages.enumerated().filter { $0.element.role == "user" && !$0.element.isLocal }
        if let position {
            guard let after = position.afterMessageId else { return (true, users.map(\.element)) }
            if let index = messages.firstIndex(where: { $0.id == after }) {
                return (true, users.filter { $0.offset > index }.map(\.element))
            }
        }
        // Without a usable position only an accepted send, which certainly landed, may match
        // messages it did not see when it was sent; an uncertain one could take an earlier
        // identical message for itself.
        guard outcome == .accepted else { return (false, []) }
        return (false, users.map(\.element).filter { !shownMessageIDs.contains($0.id) })
    }
    /// Android `settlesWithoutText`: an accepted message the host may list with other text or not
    /// at all (skills add no text) settles by a new user message after its position, by the end of
    /// its turn (the second when it was queued) or after the fallback time, each seen on a page
    /// requested after acceptance.
    func settlesWithoutText(_ candidates: [ConversationMessage], request: UInt64, now: Date) -> Bool {
        guard text.isEmpty, outcome == .accepted, request > acceptedAfterRequest else { return false }
        return !candidates.isEmpty || finishedTurns >= (queued ? 2 : 1) || fallbackElapsed
            || now.timeIntervalSince(acceptedAt) >= ConversationState.attachmentSettleFallback
    }
    /// The host's content version of a message whose listed content is truncated:
    /// "c1." + base64url(SHA-256(text)) without padding.
    static func contentHash(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Resumes a continuation with whichever answer arrives first.
@MainActor
private final class FirstAnswer<Value: Sendable> {
    var continuation: CheckedContinuation<Value, Never>?
    func finish(_ value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
