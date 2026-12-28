import Foundation

/// A tool-input answer being typed. Kept per request while it stays pending (Android
/// `RemoteToolInputController.savedAnswers`), in memory only.
struct ToolAnswerDraft: Equatable, Sendable {
    var option: String?
    var usingOther = false
    var text = ""
}

/// Typed tool-input answers for the current target, shared by the interaction stores of its
/// successive connections so a reconnect keeps them (Android keeps them in its controllers and
/// `retainPending` drops only requests the target no longer lists). Memory only.
@MainActor
final class ToolAnswerDrafts {
    private var values: [InteractionKey: [String: ToolAnswerDraft]] = [:]
    var isEmpty: Bool { values.isEmpty }
    func drafts(for id: InteractionKey) -> [String: ToolAnswerDraft] { values[id] ?? [:] }
    func save(_ draft: ToolAnswerDraft, question: String, for id: InteractionKey) { values[id, default: [:]][question] = draft }
    func remove(_ id: InteractionKey) { values.removeValue(forKey: id) }
    /// After an authoritative snapshot, answers stay only for requests that are still pending.
    func retain(_ pending: Set<InteractionKey>) { values = values.filter { pending.contains($0.key) } }
    func removeAll() { values.removeAll() }
}

@MainActor
final class InteractionStore {
    enum ResponseState: Equatable { case submitting, uncertain }
    static let turnEndEvents: Set<String> = ["coding.message.completed", "coding.message.failed",
                                             "office.message.completed", "office.message.failed"]
    static let recheckFailureText = "已连接，但待处理审批未能刷新，请重试连接。"
    /// Host answers after which the write may already have run, or whose durable operation ID
    /// would only be refused again (PendingRemoteWrites keeps it); a refresh must decide.
    static let uncertainResponseCodes: Set<String> = ["operation_outcome_unknown", "operation_conflict",
                                                      "operation_expired", "request_timeout"]
    private let gateway: any RemoteGateway
    let hostName: String
    private let isCurrent: @MainActor () -> Bool
    private var index = PendingInteractionIndex()
    private var observers: [UUID: @MainActor () -> Void] = [:]
    private var eventTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var startupID: UUID?
    private var snapshotGeneration: UInt64 = 0
    private var streamGeneration: UInt64 = 0
    private var responses: [InteractionKey: ResponseState] = [:]
    private var eventStateInvalidated = false
    private let answerDrafts: ToolAnswerDrafts
    private var recheckQueued = false
    /// A turn ended while requests were known: they stay hidden until a snapshot confirms them.
    private(set) var awaitingRecheck = false
    private(set) var liveOnly = false
    private(set) var loading = false
    private(set) var errorText: String?
    private(set) var statusText: String?
    private(set) var synchronizationFailure: (any Error)?
    private(set) var snapshotPayload: JSONValue?
    var requests: [PendingInteraction] { awaitingRecheck ? [] : index.values }
    var current: Bool { isCurrent() }
    var ready: Bool { current && !index.requiresSnapshot && !loading && !awaitingRecheck }
    init(gateway: any RemoteGateway, hostName: String, answerDrafts: ToolAnswerDrafts = ToolAnswerDrafts(),
         isCurrent: @escaping @MainActor () -> Bool) {
        self.gateway = gateway; self.hostName = hostName; self.answerDrafts = answerDrafts; self.isCurrent = isCurrent
    }
    deinit { eventTask?.cancel(); startupTask?.cancel() }
    func observe(_ callback: @escaping @MainActor () -> Void) -> UUID { let id = UUID(); observers[id] = callback; return id }
    func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func changed() { for callback in observers.values { callback() } }
    func request(_ id: InteractionKey) -> PendingInteraction? { index[id] }
    func answerDraft(_ id: InteractionKey) -> [String: ToolAnswerDraft] { answerDrafts.drafts(for: id) }
    func saveAnswerDraft(_ id: InteractionKey, question: String, draft: ToolAnswerDraft) {
        guard index[id] != nil else { return }
        answerDrafts.save(draft, question: question, for: id)
    }
    func responseState(_ id: InteractionKey) -> ResponseState? { responses[id] }
    func canRespond(_ id: InteractionKey) -> Bool { ready && id.kind != .unsupported && index[id] != nil && responses[id] == nil }
    func start() async {
        guard current else { invalidate(); return }
        if let startupTask { await startupTask.value; return }
        if eventTask != nil { await refresh(); return }
        let identifier = UUID()
        let startup = Task { @MainActor [weak self] in
            guard let self else { return }
            let events = await self.gateway.events()
            guard self.current, !Task.isCancelled else { return }
            self.streamGeneration &+= 1
            self.eventTask = Task { [weak self] in
                for await event in events {
                    guard let self, !Task.isCancelled, self.current else { return }
                    if Self.turnEndEvents.contains(event.eventType), !self.index.values.isEmpty { self.recheckAfterTurn() }
                    guard self.index.acceptsEvent(event) else { continue }
                    let known = Set(self.index.values.map(\.id))
                    do {
                        // A request this phone cannot read is skipped; a legacy host without
                        // snapshots then no longer has a complete live baseline.
                        if try !self.index.observe(event) { self.eventStateInvalidated = true }
                        self.pruneResponses()
                        for finished in known.subtracting(self.index.values.map(\.id)) { self.answerDrafts.remove(finished) }
                    }
                    catch { self.eventStateInvalidated = true; self.index.invalidate(); self.errorText = error.localizedDescription }
                    self.changed()
                }
                guard let self, !Task.isCancelled else { return }
                self.streamGeneration &+= 1
                self.snapshotGeneration &+= 1
                // Typed answers stay with the target for the next connection's snapshot.
                self.index = PendingInteractionIndex(); self.responses.removeAll()
                self.awaitingRecheck = false; self.recheckQueued = false
                self.eventStateInvalidated = false; self.liveOnly = false
                self.loading = false; self.snapshotPayload = nil
                self.synchronizationFailure = TransportError.disconnected
                self.statusText = "连接已变化，请刷新待处理请求。"
                self.startupTask?.cancel(); self.eventTask = nil; self.changed()
            }
            await self.refresh()
        }
        startupTask = startup; startupID = identifier
        await startup.value
        if startupID == identifier { startupTask = nil; startupID = nil }
    }
    /// Android re-reads pending requests after every finished or failed turn while any is known,
    /// because a turn can end without the matching completion event reaching this phone.
    func recheckAfterTurn() {
        awaitingRecheck = true; changed()
        if loading { recheckQueued = true; return }
        Task { [weak self] in await self?.refresh() }
    }
    func invalidate() {
        streamGeneration &+= 1; index = PendingInteractionIndex(); responses.removeAll()
        awaitingRecheck = false; recheckQueued = false
        liveOnly = false; eventStateInvalidated = false
        snapshotGeneration &+= 1; loading = false; index.invalidate(); startupTask?.cancel(); startupTask = nil; startupID = nil; eventTask?.cancel(); eventTask = nil
        statusText = "当前电脑或连接已变化，请返回列表重新打开。"; changed()
    }
    func refresh() async {
        guard !loading, current else { return }
        let rechecking = awaitingRecheck
        loading = true; errorText = nil; synchronizationFailure = nil; changed()
        snapshotGeneration &+= 1
        let generation = snapshotGeneration
        let snapshot = index.beginSnapshot()
        let uncertainAtStart = Set(responses.filter { $0.value == .uncertain }.keys)
        do {
            let event = try await gateway.request(RemoteCommand(type: "interaction.pending.list"))
            guard current, generation == snapshotGeneration else { return }
            if let code = event.errorCode { throw TransportError.remote(code) }
            guard event.eventType == "interaction.pending.list.result", let events = event.payload["events"].arrayValue else { throw TransportError.invalidResponse }
            guard events.count <= 256 else { throw InteractionError.capacity }
            // Android skips an entry it cannot read and keeps every other pending request.
            let requests = events.compactMap { raw -> PendingInteraction? in
                guard let type = raw["eventType"].stringValue, raw["payload"].objectValue != nil else { return nil }
                return try? PendingInteraction.parse(RemoteEvent(requestId: raw["requestId"].stringValue, eventType: type, payload: raw["payload"]))
            }
            var seen = Set<InteractionKey>()
            try index.apply(requests.filter { seen.insert($0.id).inserted }, snapshot: snapshot)
            // Android `retainPending`: answers typed before a reconnect stay for requests still listed.
            answerDrafts.retain(Set(index.values.map(\.id)))
            liveOnly = false; eventStateInvalidated = false
            snapshotPayload = event.payload
            // A new authoritative snapshot can resolve an ambiguous response; it never resends it.
            responses = responses.filter { index[$0.key] != nil && !($0.value == .uncertain && uncertainAtStart.contains($0.key)) }
            // A turn that ended while this snapshot was in flight still needs its own re-check.
            if !recheckQueued { awaitingRecheck = false }
            pruneResponses()
            // A list that is up to date needs no status; an empty one says so itself.
            statusText = nil
        } catch {
            guard current, generation == snapshotGeneration else { return }
            synchronizationFailure = error
            if case TransportError.remote("unsupported_command") = error,
               eventTask != nil, !eventStateInvalidated, index.establishLiveOnlyBaseline() {
                liveOnly = true; errorText = nil
                if !recheckQueued { awaitingRecheck = false }
                statusText = "旧版主机不支持恢复待处理列表。这里只显示当前连接实时收到的请求；结果不明的响应请在电脑核对。"
            } else {
                index.invalidate()
                errorText = rechecking || awaitingRecheck ? Self.recheckFailureText : error.localizedDescription
            }
        }
        guard generation == snapshotGeneration else { return }
        loading = false; changed()
        if recheckQueued, current {
            recheckQueued = false
            await refresh()
        }
    }
    func respond(_ id: InteractionKey, choice: String, expected: PendingInteraction? = nil) async { await submit(id, expected: expected) { try $0.command(choice: choice) } }
    func respond(_ id: InteractionKey, answers: [String: [String]], expected: PendingInteraction? = nil) async { await submit(id, expected: expected) { try $0.command(answers: answers) } }
    func cancel(_ id: InteractionKey, expected: PendingInteraction? = nil) async { await submit(id, expected: expected) { try $0.cancelCommand() } }
    private func submit(_ id: InteractionKey, expected: PendingInteraction?, build: (PendingInteraction) throws -> RemoteCommand) async {
        guard canRespond(id), let request = index[id], expected == nil || expected == request else { errorText = InteractionError.unavailable.localizedDescription; changed(); return }
        let command: RemoteCommand
        do { command = try build(request) }
        catch { errorText = error.localizedDescription; changed(); return }
        let cancelling = command.type == "tool.input.cancel"
        responses[id] = .submitting; errorText = nil
        statusText = cancelling ? "正在\(request.cancelLabel)。" : id.kind == .approval ? "正在提交审批。" : "正在提交。"
        changed()
        let generation = streamGeneration
        do {
            let result = try await gateway.request(command)
            guard current, generation == streamGeneration else { return }
            if let code = result.errorCode { throw TransportError.remote(code) }
            guard result.eventType == id.kind.rawValue + ".response.result", result.payload["requestId"].stringValue == id.requestID,
                  result.payload["completed"].boolValue == true else { throw TransportError.invalidResponse }
            index.complete(id); responses.removeValue(forKey: id); answerDrafts.remove(id); pruneResponses(); statusText = "主机已处理该请求。"
        } catch {
            guard current, generation == streamGeneration else { return }
            let failure = RemoteErrorText.failure(cancelling ? request.cancelLabel : "提交", error)
            let code = RemoteErrorText.code(error)
            if code == "request_not_found" {
                index.complete(id); responses.removeValue(forKey: id); answerDrafts.remove(id); pruneResponses(); statusText = "该请求已处理或已失效。"
            } else if index[id] == nil {
                responses.removeValue(forKey: id); statusText = "主机已处理该请求。"
            } else if let code, !Self.uncertainResponseCodes.contains(code) {
                // The host explicitly refused this write; the same answer can be corrected or retried.
                responses.removeValue(forKey: id); errorText = failure; statusText = nil
            } else {
                // Even cancellation or a malformed acknowledgement may occur after execution.
                responses[id] = .uncertain; errorText = failure
                statusText = "响应结果待核对。已保留输入；请刷新，不会自动重发。"
            }
        }
        changed()
    }
    private func pruneResponses() {
        responses = responses.filter { index[$0.key] != nil }
    }
}
