import Foundation

/// Follows accepted turns until they finish. Mirrors Android `relay/RemoteTaskTracker.kt` and the
/// tracking rules of `RemoteTaskForegroundService.kt`, limited to the foreground connection on iOS:
///
/// - A task is tracked per (mode, session) from an accepted send, or whenever an open chat sees
///   the host generating. The baseline is the latest assistant message known at that moment.
/// - A snapshot that is still idle while the accepted turn waits in the host queue is ignored
///   (`awaitingStart`); such tasks are re-read every few seconds until they start or answer, at
///   most `maximumIdleChecks` times per connection (about three minutes). Live events and the
///   next connection still follow a task that stopped being polled.
/// - `message.completed` finishes the task, `message.failed` and a successful user stop remove
///   it silently, `session.updated` re-reads it.
/// - Every new connection re-reads every tracked session with `messages.list`, so a turn that
///   finished while the app was disconnected or in the background is still reported.
///
/// Event-driven completion sounds are already played by `LocalPreferences.observe(_:)`. The tracker
/// adds the vibration for its tasks' completions and new answers (Android vibrates only from the
/// foreground service), and the sound for completions found by re-reading history.
@MainActor
final class RemoteTaskTracker {
    enum Action: Equatable, Sendable { case ignore, refresh, newMessage, completed, stop }
    enum Feedback: Equatable, Sendable {
        case newMessage
        /// A completion found by re-reading history. `turnID` lets the live `message.completed`
        /// cue for the same turn be suppressed later.
        case completed(mode: RemoteMode, turnID: String?)
        /// A tracked task's `message.completed` arrived live; its sound plays from the event.
        case completedLive
    }
    struct Key: Hashable, Sendable {
        let mode: RemoteMode
        let session: String
    }
    struct Entry: Equatable, Sendable {
        let id = UUID()
        var latestAssistant: String?
        let position: HistoryPosition?
        let queued: Bool
        var receivedAssistant = false
        var observedRunning = false
        /// History re-reads on this connection that still found the task waiting to start.
        var idleChecks = 0
        /// The previous idle history can still be visible while the accepted turn is queued.
        var awaitingStart: Bool { !observedRunning && !receivedAssistant }
    }

    private struct Connection {
        let binding: BindingID
        let gateway: any RemoteGateway
        let isCurrent: @MainActor () -> Bool
        let epoch: UInt64
    }

    private(set) var entries: [Key: Entry] = [:]
    private var recentEnds: [(Key, String)] = []
    private(set) var binding: BindingID?
    private(set) var pending = Set<Key>()
    private var connection: Connection?
    private var repositories: [RemoteMode: ConversationRepository] = [:]
    private var epoch: UInt64 = 0
    private var eventTask: Task<Void, Never>?
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var wakeRequested = false
    private let interval: Duration
    /// A task that never starts is not polled forever: 36 re-reads at 5 s is about three minutes.
    let maximumIdleChecks: Int
    private let feedback: @MainActor (Feedback) -> Void

    init(interval: Duration = .seconds(5), maximumIdleChecks: Int = 36, feedback: @escaping @MainActor (Feedback) -> Void) {
        self.interval = interval; self.maximumIdleChecks = maximumIdleChecks; self.feedback = feedback
    }
    convenience init(preferences: LocalPreferences) {
        self.init { [weak preferences] in preferences?.notifyTrackedTask($0) }
    }
    deinit { eventTask?.cancel(); loop?.cancel(); sleeper?.cancel() }

    var hasTasks: Bool { !entries.isEmpty }
    func isTracking(mode: RemoteMode, session: String) -> Bool { entries[Key(mode: mode, session: session)] != nil }

    // MARK: Chat side

    func knownEnds(binding: BindingID, mode: RemoteMode, session: String) -> [String] {
        guard self.binding == binding else { return [] }
        let key = Key(mode: mode, session: session)
        return recentEnds.compactMap { $0.0 == key ? $0.1 : nil }
    }

    /// Starts following a session. Only a new send replacing an idle task changes its baseline.
    func track(binding: BindingID, mode: RemoteMode, session: String, latestAssistant: String?,
               position: HistoryPosition? = nil, queued: Bool = false, replacingIdle: Bool = false, knownEnds: [String] = []) {
        adopt(binding)
        let key = Key(mode: mode, session: session)
        // The chat can confirm the previous turn before our independent history request returns.
        for turn in knownEnds { _ = recordEnd(key, turn: turn) }
        guard replacingIdle || entries[key] == nil else { return }
        entries[key] = Entry(latestAssistant: latestAssistant, position: position, queued: queued)
        pending.insert(key)
        wake()
    }

    /// The chat saw the task go idle; the tracker re-reads the history and owns the final decision.
    func refresh(binding: BindingID, mode: RemoteMode, session: String) {
        let key = Key(mode: mode, session: session)
        guard self.binding == binding, entries[key] != nil else { return }
        entries[key]?.idleChecks = 0
        pending.insert(key)
        wake()
    }

    /// A successful user stop removes the task without completion feedback.
    func untrack(binding: BindingID, mode: RemoteMode, session: String) {
        guard self.binding == binding else { return }
        let key = Key(mode: mode, session: session)
        entries.removeValue(forKey: key); pending.remove(key)
    }

    // MARK: Connection

    /// Call after every connection becomes ready. Switching to another target forgets old tasks;
    /// the same target re-reads every tracked session.
    func reconnected(binding: BindingID, gateway: any RemoteGateway, isCurrent: @escaping @MainActor () -> Bool) {
        disconnected()
        adopt(binding)
        let connection = Connection(binding: binding, gateway: gateway, isCurrent: isCurrent, epoch: epoch)
        self.connection = connection
        let stamp = epoch
        eventTask = Task { [weak self] in
            let events = await gateway.events()
            for await event in events {
                guard let self, !Task.isCancelled, self.epoch == stamp, isCurrent() else { return }
                if self.observe(event) == .completed { self.feedback(.completedLive) }
            }
        }
        for key in entries.keys { entries[key]?.idleChecks = 0 }
        pending = Set(entries.keys)
        wake()
    }

    /// The connection is gone. Tasks are kept for the next connection to the same target.
    func disconnected() {
        epoch &+= 1
        connection = nil
        repositories.removeAll()
        eventTask?.cancel(); eventTask = nil
        loop?.cancel(); loop = nil
        sleeper?.cancel(); sleeper = nil
        wakeRequested = false
    }

    /// Sign-out, account switch or revoked target access.
    func clear() {
        disconnected()
        entries.removeAll(); pending.removeAll(); recentEnds.removeAll(); binding = nil
    }

    // MARK: State machine (Android `RemoteTaskTracker.handle` / `handleSnapshot`)

    @discardableResult
    func observe(_ event: RemoteEvent) -> Action {
        guard binding != nil, let session = event.payload["sessionId"].nonBlankString,
              let mode = RemoteMode.allCases.first(where: { event.eventType.hasPrefix($0.rawValue + ".") })
        else { return .ignore }
        let key = Key(mode: mode, session: session)
        let action: Action
        switch event.eventType {
        case key.mode.command("session.updated"): action = .refresh
        case key.mode.command("message.completed"): action = .completed
        case key.mode.command("message.failed"): action = .stop
        default: return .ignore
        }
        // Failure may arrive before the send receipt creates an entry.
        if action != .refresh, let turn = event.payload["turnId"].nonBlankString, !recordEnd(key, turn: turn) { return .ignore }
        guard entries[key] != nil else { return .ignore }
        if action == .refresh { entries[key]?.idleChecks = 0; pending.insert(key); wake() }
        else { entries.removeValue(forKey: key); pending.remove(key) }
        return action
    }

    // A terminal event can be replayed after another task in this session has started.
    private func recordEnd(_ key: Key, turn: String) -> Bool {
        guard !recentEnds.contains(where: { $0.0 == key && $0.1 == turn }) else { return false }
        recentEnds.append((key, turn))
        if recentEnds.count > 32 { recentEnds.removeFirst() }
        return true
    }

    @discardableResult
    func handleSnapshot(mode: RemoteMode, session: String, latestAssistant: String?, generating: Bool?) -> Action {
        let key = Key(mode: mode, session: session)
        guard var entry = entries[key] else { return .ignore }
        let newAssistant = latestAssistant != nil && latestAssistant != entry.latestAssistant
        if newAssistant { entry.latestAssistant = latestAssistant; entry.receivedAssistant = true }
        if generating == true { entry.observedRunning = true }
        if generating == false && !entry.awaitingStart {
            entries.removeValue(forKey: key); pending.remove(key)
            return entry.receivedAssistant ? .completed : .stop
        }
        entries[key] = entry
        return newAssistant ? .newMessage : .ignore
    }

    // MARK: History re-checks

    private func adopt(_ binding: BindingID) {
        guard self.binding != binding else { return }
        entries.removeAll(); pending.removeAll(); recentEnds.removeAll(); self.binding = binding
    }

    private func wake() {
        guard let connection, connection.binding == binding else { return }
        if loop == nil {
            let stamp = connection.epoch
            loop = Task { [weak self] in await self?.run(stamp) }
        } else {
            wakeRequested = true
            sleeper?.cancel()
        }
    }

    private func run(_ stamp: UInt64) async {
        defer { if epoch == stamp { loop = nil; sleeper = nil } }
        while !Task.isCancelled, epoch == stamp, let connection, connection.isCurrent(), !pending.isEmpty {
            wakeRequested = false
            for key in pending.sorted(by: { ($0.mode.rawValue, $0.session) < ($1.mode.rawValue, $1.session) }) {
                guard pending.remove(key) != nil else { continue }
                let finished = await check(key, connection: connection)
                guard !Task.isCancelled, epoch == stamp else { return }
                if !finished { pending.insert(key) }
            }
            guard !pending.isEmpty else { return }
            if wakeRequested { continue }
            let interval = interval
            let sleeper = Task { _ = try? await Task.sleep(for: interval) }
            self.sleeper = sleeper
            await sleeper.value
            self.sleeper = nil
        }
    }

    /// Returns false while the task should be re-read again later.
    private func check(_ key: Key, connection: Connection) async -> Bool {
        // A live event can end this task and a new send can reuse the key during the read.
        guard let id = entries[key]?.id else { return true }
        let repository = repositories[key.mode] ?? ConversationRepository(gateway: connection.gateway, mode: key.mode)
        repositories[key.mode] = repository
        let page: MessagePage
        do { page = try await repository.page(session: key.session) }
        catch {
            guard epoch == connection.epoch, connection.isCurrent(), entries[key]?.id == id else { return true }
            // Android retries every failed read; only a session the host no longer has is dropped.
            if RemoteErrorText.code(error) == "session_not_found" { entries.removeValue(forKey: key); return true }
            // Failed reads count towards the same bound, so an unreadable task is not polled forever.
            entries[key]?.idleChecks += 1
            return (entries[key]?.idleChecks ?? 0) >= maximumIdleChecks
        }
        guard epoch == connection.epoch, connection.isCurrent(), let entry = entries[key], entry.id == id else { return true }
        // A partial answer followed by a failure must not trigger completion feedback.
        if page.tailConnected, page.generating == false, let end = page.terminalNotice {
            if entry.awaitingStart, recentEnds.contains(where: { $0.0 == key && $0.1 == end.turnID }) {
                entries[key]?.idleChecks += 1
                return (entries[key]?.idleChecks ?? 0) >= maximumIdleChecks
            }
            let partial = page.latestAssistantMessageID != entry.latestAssistant && end.turnID != nil &&
                page.messages.contains { $0.id == page.latestAssistantMessageID && $0.turnID == end.turnID }
            if partial || !entry.awaitingStart || page.hasNewTerminalNotice(after: entry.position, queued: entry.queued) {
                if let turn = end.turnID { _ = recordEnd(key, turn: turn) }
                untrack(binding: connection.binding, mode: key.mode, session: key.session)
                return true
            }
        }
        // The chat may have started the next send before it saw this task's final answer.
        let turnID = page.messages.last { $0.id == page.latestAssistantMessageID }?.turnID
        let replay = recentEnds.contains { $0.0 == key && $0.1 == turnID }
        switch handleSnapshot(mode: key.mode, session: key.session,
                              latestAssistant: replay ? nil : page.latestAssistantMessageID, generating: page.generating) {
        case .completed:
            if let turnID { _ = recordEnd(key, turn: turnID) }
            feedback(.completed(mode: key.mode, turnID: turnID))
        case .newMessage: feedback(.newMessage)
        case .ignore, .refresh, .stop: break
        }
        guard entries[key]?.awaitingStart == true else { return true }
        entries[key]?.idleChecks += 1
        return (entries[key]?.idleChecks ?? 0) >= maximumIdleChecks
    }
}
