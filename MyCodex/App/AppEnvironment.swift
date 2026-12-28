import Foundation
import UIKit

protocol ClientConnection: RemoteGateway {
    func connect(binding: TrustedBinding, identity: DeviceIdentity) async throws
    func disconnect() async
    func states() async -> AsyncStream<ConnectionState>
}

extension ConnectionSession: ClientConnection {}

struct RemoteContext: Sendable {
    let binding: TrustedBinding
    let gateway: any RemoteGateway
    let generation: UInt64
    let interactionStore: InteractionStore?
    init(binding: TrustedBinding, gateway: any RemoteGateway, generation: UInt64, interactionStore: InteractionStore? = nil) {
        self.binding = binding; self.gateway = gateway; self.generation = generation; self.interactionStore = interactionStore
    }
}

extension Notification.Name {
    static let environmentChanged = Notification.Name("MyCodex.environmentChanged")
    /// A task reminder arrived while the app is open.
    static let noticeArrived = Notification.Name("MyCodex.noticeArrived")
}

/// A page that follows its target across reconnects: when the same target becomes ready again it
/// adopts the new connection's context itself (`AppEnvironment.reconnectedContext(for:)`), keeps
/// its unsaved input and refreshes. The shell keeps such pages on screen instead of rebuilding
/// the navigation stack, like Android pages that recompose against the current connection.
@MainActor
protocol ReconnectingPage: AnyObject {}

/// Owns the Cloud account state and the single target connection. Mirrors Android's
/// `CloudDirectory` session observation plus `DeviceSelectionCoordinator`: a new target is
/// committed only after a secure connection reads its workspaces, otherwise the previous
/// target is reconnected.
@MainActor
final class AppEnvironment {
    let cloud: CloudClient
    let registry: DeviceRegistry
    let identity: DeviceIdentity
    let drafts: DraftStore
    let navigation: NavigationSelectionStore
    let preferences: LocalPreferences
    let diagnostics: Diagnostics
    let recents: RecentSessionStore
    let pendingWrites: PendingRemoteWrites
    /// Follows running tasks in the foreground and re-checks them on every new connection.
    let taskTracker: RemoteTaskTracker
    lazy var pendingInteractions = PendingInteractionCoordinator(changed: { [weak self] in self?.publish() })
    private let makeConnection: @Sendable () -> any ClientConnection
    private let sleep: @Sendable (Duration) async throws -> Void
    private let jitter: @Sendable () -> Double
    private var connection: (any ClientConnection)?
    private var connectionTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var accountTask: Task<Void, Never>?
    private var selectionMutation: Task<DeviceRegistrySnapshot, any Error>?
    private var explicitDisconnect = false
    private var retryCount = 0
    private var verifyingStamp: UInt64?
    /// Set before the first suspension so two quick choices cannot both start a switch.
    private var selecting = false
    /// The user opened the app or came back to it: the saved target may be woken once it is read.
    private var opened = true
    /// A reminder tapped in the background is about to bring the app back.
    private var reminded = false
    /// The wait before a switch is tried once more; ends at once when the switch is cancelled.
    private var retryPause: Task<Void, any Error>?
    /// Targets whose computer last said that it offers its model providers; kept while it reconnects.
    private var providerTargets: Set<BindingID> = []
    var offersModelProviders: Bool { committedBinding.map { providerTargets.contains($0.id) } ?? false }
    /// The target that was current when the running switch started (Android `original`).
    private var switchOrigin: TrustedBinding?
    /// The verified switch is being saved; from here it can no longer be cancelled.
    private var committingStamp: UInt64?
    /// The running switch can still be cancelled (it is not being saved yet).
    var canCancelSwitch: Bool { switching && committingStamp == nil }
    /// The target the app has committed to: during a switch, the previous one.
    var committedBinding: TrustedBinding? { switching ? switchOrigin : binding }
    /// A connection failure reported while a switch was still being committed.
    private var deferredFailure: (stamp: UInt64, error: any Error)?
    /// The attempt whose secure channel is up; a later failure is about the target's workspaces.
    private var secureStamp: UInt64?
    private(set) var account: CloudIdentity? {
        didSet {
            guard oldValue?.accountId != account?.accountId || oldValue?.deviceId != account?.deviceId else { return }
            accountRevision &+= 1
            membership = nil
            membershipNotice = nil
            waitingForMembership = false
        }
    }
    private(set) var accountRevision: UInt64 = 0
    private var membershipRevision: UInt64 = 0
    private var appliedMembershipRevision: UInt64 = 0
    private var lastDenial: UInt64 = 0
    private(set) var membership: CloudMembership?
    private(set) var membershipNotice: String?
    private var waitingForMembership = false
    /// The Keychain could not be read (for example before first unlock). Targets and drafts stay.
    private(set) var accountUnavailable = false
    private(set) var accountLoaded = false
    /// The saved targets for the current account have been read (or failed to read).
    private(set) var targetsLoaded = false
    private(set) var bindings: [TrustedBinding] = []
    private(set) var binding: TrustedBinding? {
        didSet { if binding?.id != oldValue?.id { selectionRevision &+= 1 } }
    }
    /// Changes only when the selected target changes, unlike `generation`, which also changes on
    /// every reconnect. Mirrors Android's selection generation.
    private(set) var selectionRevision: UInt64 = 0
    private(set) var generation: UInt64 = 0
    private(set) var isReady = false
    private(set) var isForeground = true
    private(set) var switching = false
    private(set) var switchingTargetName: String?
    private(set) var stateText = "正在读取账号"
    private(set) var capabilities: JSONValue = .null
    private(set) var pendingSnapshot: JSONValue = .null

    var signedIn: Bool { account != nil }

    init(cloud: CloudClient? = nil, registry: DeviceRegistry = DeviceRegistry(), identity: DeviceIdentity = DeviceIdentity(),
         drafts: DraftStore = DraftStore(), navigation: NavigationSelectionStore = NavigationSelectionStore(),
         preferences: LocalPreferences = LocalPreferences(), diagnostics: Diagnostics = .shared,
         recents: RecentSessionStore = RecentSessionStore(), pendingWrites: PendingRemoteWrites = PendingRemoteWrites(),
         makeConnection: (@Sendable () -> any ClientConnection)? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.8...1.2) }) {
        let configuration = (try? CloudConfiguration.bundled())
            ?? (try! CloudConfiguration(origin: "https://api.mycodex.zdyi.net", environment: "production"))
        let name = UIDevice.current.name
        let cloud = cloud ?? CloudClient(configuration: configuration, identity: identity, deviceName: { name })
        self.cloud = cloud
        self.registry = registry
        self.identity = identity
        self.drafts = drafts
        self.navigation = navigation
        self.preferences = preferences
        self.taskTracker = RemoteTaskTracker(preferences: preferences)
        self.diagnostics = diagnostics
        self.recents = recents
        self.pendingWrites = pendingWrites
        self.makeConnection = makeConnection ?? { ConnectionSession(ticket: { try await cloud.ticket(for: $0) }) }
        self.sleep = sleep
        self.jitter = jitter
        cloud.wake.observe { [weak self] host, waiting in Task { @MainActor in self?.wakeChanged(host, waiting: waiting) } }
    }

    // MARK: Opening MyCodex on the computer

    static let wakingText = "正在打开电脑上的 MyCodex，通常十几秒，刚在电脑上退出时会久一些…"

    private func wakeChanged(_ host: String, waiting: Bool) {
        guard let binding, binding.hostId == host, !isReady, waiting || stateText == Self.wakingText else { return }
        stateText = waiting ? Self.wakingText : switching ? "正在连接 \(binding.displayName)…" : connectingText(host)
        publish()
    }

    private func connectingText(_ host: String) -> String { cloud.wake.allows(host) ? "正在请求电脑打开目标" : "正在连接" }

    /// Opening a reminder, not the app itself, brought the user here.
    func withdrawWake() {
        opened = false
        reminded = !isForeground
        // A target the user is just switching to keeps its own permission.
        if !switching { cloud.wake.withdraw() }
    }

    // MARK: Account

    func start() async {
        let stamp = invalidate()
        observeAccount()
        let identity: CloudIdentity?
        do {
            identity = try await cloud.currentIdentity()
        } catch {
            guard generation == stamp else { return }
            account = nil
            accountUnavailable = true
            accountLoaded = true
            stateText = "暂时无法读取本机登录信息。"
            publish()
            return
        }
        // A sign-out or account change that ran meanwhile owns the state.
        guard generation == stamp else { return }
        account = identity
        accountUnavailable = false
        accountLoaded = true
        await loadTargets(stamp: stamp)
    }

    /// The user gave up on an unreadable record and signs in again.
    func discardUnreadableAccount() async {
        try? await cloud.discardUnreadableSession()
        accountUnavailable = false
        account = nil
        publish()
    }

    func logout() async throws {
        try await cloud.logout()
        await accountDidChange(nil)
    }

    func deleteAccount() async throws {
        try await cloud.deleteAccount()
        await accountDidChange(nil)
    }

    private func observeAccount() {
        guard accountTask == nil else { return }
        let sessions = cloud.sessions
        accountTask = Task { [weak self] in
            let changes = await sessions.changes()
            for await identity in changes {
                await self?.accountDidChange(identity)
            }
        }
    }

    /// Sign-in, sign-out, account switching and a session rejected by Cloud all land here.
    func accountDidChange(_ identity: CloudIdentity?) async {
        accountUnavailable = false
        accountLoaded = true
        let changed = identity?.accountId != account?.accountId || identity?.deviceId != account?.deviceId
        account = identity
        guard changed else { publish(); return }
        // invalidate() notifies the new shell, which must wait for this account's own targets.
        targetsLoaded = false
        switching = false; switchingTargetName = nil
        binding = nil
        bindings = []
        explicitDisconnect = false
        retryCount = 0
        stateText = identity == nil ? "请登录 MyCodex 账号" : "请选择目标"
        let stamp = invalidate()
        taskTracker.clear()
        pendingInteractions.forgetAnswerDrafts()
        publish()
        await loadTargets(stamp: stamp)
    }

    private func loadTargets(stamp: UInt64) async {
        let previous = selectionMutation
        let account = account
        let mutation = Task { @MainActor [weak self] in
            _ = try? await previous?.value
            guard let self, self.generation == stamp else { throw TransportError.cancelled }
            // Bindings from Cloud v1 builds can no longer connect. Remove their local files once.
            let legacy = (try? await self.registry.legacyBindingIDs()) ?? []
            for id in legacy {
                try? await self.drafts.removeAll(bindingID: id)
                try? await self.navigation.removeAll(bindingID: id)
            }
            if !legacy.isEmpty { try? await self.registry.removeLegacy() }
            let state = try await self.registry.retain(account: account?.accountId, device: account?.deviceId)
            for binding in state.bindings {
                await self.drafts.activateVerifiedBinding(binding.id)
                await self.navigation.activateVerifiedBinding(binding.id)
            }
            return state
        }
        selectionMutation = mutation
        do {
            let state = try await mutation.value
            guard generation == stamp else { return }
            bindings = state.bindings
            binding = account == nil ? nil : state.selectedBinding
            targetsLoaded = true
            stateText = account == nil ? "请登录 MyCodex 账号" : binding == nil ? "请选择目标" : "准备连接"
            if opened, let binding { cloud.wake.allow(binding.hostId) }
            opened = false
            publish()
            connectSelected()
        } catch {
            guard generation == stamp else { return }
            targetsLoaded = true
            stateText = Self.message(for: error)
            publish()
        }
    }

    func accountInfo() async throws -> CloudAccountInfo {
        let owner = accountRevision
        membershipRevision &+= 1
        let revision = membershipRevision
        let info = try await cloud.accountInfo()
        try Task.checkCancellation()
        guard owner == accountRevision, account != nil else { throw CancellationError() }
        // A later cancelled or failed read must not discard a successful foreground refresh.
        guard revision > appliedMembershipRevision else { return info }
        // A newer refusal wins over an old active response, but an inactive one can explain why.
        if revision <= lastDenial, info.membership?.active != false || info.membership?.enforcementEnabled != true { return info }
        appliedMembershipRevision = revision
        let previous = membership
        membership = info.membership
        let oldNotice = membershipNotice
        if let membership {
            membershipNotice = membership.enforcementEnabled && !membership.active ? membership.restrictionText : nil
        }
        if let notice = membershipNotice, waitingForMembership {
            stateText = notice
        } else if oldNotice != nil, membershipNotice == nil, waitingForMembership {
            waitingForMembership = false
            retryCount = 0
            connectSelected()
        }
        if previous != membership || oldNotice != membershipNotice { publish() }
        return info
    }

    /// Only Cloud's explicit membership denial pauses automatic connections.
    func membershipFailure(_ error: any Error) -> String? {
        let cloudError: CloudError
        if let error = error as? CloudError { cloudError = error }
        else if case TransportError.cloud(let status, let code) = error { cloudError = CloudError(status: status, code: code) }
        else { return nil }
        guard cloudError.code == "membership_required", account != nil else { return nil }
        lastDenial = membershipRevision
        let text = membership?.restrictionText ?? cloudError.userMessage
        if membershipNotice != text { membershipNotice = text; publish() }
        return text
    }

    // MARK: Target selection

    /// Pins and connects a Cloud target. Returns a message when the target could not be used.
    func connect(to target: CloudTarget) async -> String? {
        guard !switching, !selecting else { return "正在切换目标，请稍候。" }
        if binding?.hostId == target.id, isReady { rememberConnected(); return nil }
        selecting = true
        let owner = accountRevision
        let selected: TrustedBinding
        do {
            guard let pinned = try await cloud.select(target) else { selecting = false; return "当前目标已停止共享。" }
            selected = pinned
        } catch {
            selecting = false
            guard owner == accountRevision else { return "账号已更换。" }
            return membershipFailure(error) ?? Self.message(for: error)
        }
        return await switchTo(selected, reserved: true)
    }

    /// Connects a pinned target, then commits it. On failure the previous target reconnects.
    func switchTo(_ target: TrustedBinding, reserved: Bool = false) async -> String? {
        guard !switching, reserved || !selecting else { return "正在切换目标，请稍候。" }
        selecting = true
        defer { selecting = false }
        guard await cloud.owns(target) else { return "当前目标不属于已登录的账号。" }
        // The app was left before the switch began: nothing may be opened from the background.
        guard isForeground else { return "已取消切换。" }
        let original = binding
        switchOrigin = original
        switching = true
        switchingTargetName = target.displayName
        // Before the first notification, so no page shows or speaks the previous target's state for this one.
        stateText = "正在连接 \(target.displayName)…"
        let stamp = invalidate()
        cloud.wake.allow(target.hostId)
        verifyingStamp = stamp
        binding = target
        explicitDisconnect = false
        retryCount = 0
        publish()
        defer {
            if verifyingStamp == stamp { verifyingStamp = nil }
            publish()
        }
        var committing = false, saved = false
        do {
            do { try await establish(target, stamp: stamp, verify: true) }
            catch let error as TransportError where error.mayHaveMetClosedTarget && generation == stamp && cloud.wake.allows(target.hostId) {
                // Cloud reports a target as ready for up to nine seconds after it closed. Past that, asking again wakes it.
                stateTask?.cancel(); stateTask = nil
                let failed = connection
                connection = nil
                await failed?.disconnect()
                try check(stamp)
                let pause = Task { [sleep] in try await sleep(.seconds(2)) }
                retryPause = pause
                try await pause.value
                try check(stamp)
                deferredFailure = nil
                try await establish(target, stamp: stamp, verify: true)
            }
            try check(stamp)
            committingStamp = stamp
            committing = true
            publish()   // The switch can no longer be cancelled; controls hide their cancel action.
            defer { if committingStamp == stamp { committingStamp = nil } }
            try await registry.saveVerified(target)
            saved = true
            await drafts.activateVerifiedBinding(target.id)
            await navigation.activateVerifiedBinding(target.id)
            // The choice is saved; a failed re-read must not roll memory back from storage.
            let snapshot = try? await registry.snapshot()
            try check(stamp)
            if let snapshot { bindings = snapshot.bindings }
            else if let index = bindings.firstIndex(where: { $0.id == target.id }) { bindings[index] = target }
            else { bindings.append(target) }
            binding = target
            switching = false; switchingTargetName = nil
            rememberConnected()
            verifyingStamp = nil
            trackReconnected()
            if let failure = deferredFailure, failure.stamp == stamp {
                deferredFailure = nil
                handleFailure(failure.error, stamp: stamp)
            }
            return nil
        } catch {
            guard generation == stamp else {
                // A newer selection, sign-out or backgrounding already owns the connection.
                if verifyingStamp == stamp { switching = false; switchingTargetName = nil }
                if saved, account?.accountId == target.tenantId, account?.deviceId == target.deviceId, binding?.id == target.id {
                    // The choice was saved before backgrounding and nothing replaced it since: it is
                    // the target now, and the next foreground connects it.
                    rememberConnected()
                    let generationAfterSave = generation
                    if let snapshot = try? await registry.snapshot(), generation == generationAfterSave,
                       binding?.id == target.id { bindings = snapshot.bindings }
                    publish()
                    return nil
                }
                // Saving failed after backgrounding: memory follows the unchanged saved choice.
                if committing, !saved, binding?.id == target.id { binding = switchOrigin }
                return "已取消切换。"
            }
            let reason: String
            if let cloudError = error as? CloudError { reason = cloudError.userMessage }
            else if case TransportError.cloud(let status, let code) = error { reason = CloudError(status: status, code: code).userMessage }
            else if error is PersistenceError { reason = "无法保存目标选择，请检查手机存储空间后重试。" }
            else if secureStamp == stamp { reason = "无法读取目标的工作区，请在电脑上确认该目标能正常打开。" }
            else { reason = "请检查电脑是否在线、目标是否可用，以及手机的网络连接。如果电脑上的 MyCodex 已关闭，可重新选择目标来打开它。" }
            _ = invalidate()
            verifyingStamp = nil
            switching = false; switchingTargetName = nil
            binding = original
            let failure = "无法连接 \(target.displayName)。\(reason)"
            deferredFailure = nil
            if let notice = membershipFailure(error) {
                waitingForMembership = original != nil
                stateText = original == nil ? "请选择目标" : notice
                publish()
                return notice
            }
            if let original, original.id == target.id {
                stateText = failure + "当前目标「\(original.displayName)」未连接。"
                publish()
                connectSelected(keepingText: true)
            } else if let original {
                stateText = failure + "正在恢复 \(original.displayName) 的连接…"
                publish()
                connectSelected(keepingText: true)
            } else {
                stateText = failure + "当前尚未选择目标。"
                publish()
            }
            return failure
        }
    }

    /// Back during a switch cancels it and reconnects the previous target (Android
    /// `cancelDeviceSelection`). Nothing was committed, so the saved selection is unchanged.
    func cancelSwitch() {
        // Once the verified target is being saved, cancelling would leave memory and storage apart.
        guard switching, committingStamp == nil else { return }
        let original = switchOrigin
        _ = invalidate()
        cloud.wake.withdraw()
        verifyingStamp = nil
        deferredFailure = nil
        switching = false; switchingTargetName = nil
        binding = original
        if let original {
            stateText = "已取消切换。正在恢复 \(original.displayName) 的连接…"
            publish()
            connectSelected(keepingText: true)
        } else {
            stateText = "已取消切换。当前尚未选择目标。"
            publish()
        }
    }

    /// The current target stopped being shared or the pairing was revoked.
    func endTargetAccess(message: String) async {
        let stamp = invalidate()
        taskTracker.clear()
        pendingInteractions.forgetAnswerDrafts()
        binding = nil
        stateText = message
        publish()
        do {
            try await registry.select(nil)
            let snapshot = try await registry.snapshot()
            if generation == stamp { bindings = snapshot.bindings }
        } catch { }
        publish()
    }

    private func rememberConnected() {
        guard let binding else { return }
        let cloud = cloud
        Task { await cloud.rememberConnected(account: binding.tenantId, target: binding.hostId) }
    }

    func makeContext() throws -> RemoteContext {
        // A target being verified is not current for pages until the switch commits (Android
        // `isCurrent` requires `!switching`).
        guard isReady, !switching, let binding, let connection else { throw TransportError.disconnected }
        return RemoteContext(binding: binding,
            gateway: ScopedGateway(environment: self, underlying: connection, generation: generation, binding: binding, writes: pendingWrites),
            generation: generation, interactionStore: pendingInteractions.store)
    }

    /// The current connection's context when `context` belongs to the same target and that target
    /// is ready again after a reconnect; otherwise nil.
    func reconnectedContext(for context: RemoteContext) -> RemoteContext? {
        guard isReady, isForeground, binding?.id == context.binding.id, generation != context.generation else { return nil }
        return try? makeContext()
    }

    func isCurrent(_ context: RemoteContext) -> Bool {
        isReady && !switching && isForeground && generation == context.generation && binding?.id == context.binding.id
    }

    func retry() {
        guard !switching else { return }
        explicitDisconnect = false
        retryCount = 0
        let stamp = invalidate()
        // A locked launch may have failed before the account or any target was loaded.
        Task { [weak self] in
            guard let self, self.generation == stamp, self.isForeground else { return }
            if !self.accountLoaded || self.accountUnavailable { await self.start() }
            else { await self.loadTargets(stamp: stamp) }
        }
    }

    func disconnect() {
        explicitDisconnect = true
        _ = invalidate()
        stateText = "已断开"
        publish()
    }

    func enterBackground() {
        isForeground = false
        // An unverified switch ends with the previous target, as if it had been cancelled. One
        // already being saved keeps its target, which the saved selection now names.
        if switching, committingStamp == nil { binding = switchOrigin }
        switching = false; switchingTargetName = nil
        _ = invalidate()
        opened = false
        cloud.wake.withdraw()
        stateText = binding == nil ? "请选择目标" : "后台已断开，电脑上的任务继续执行"
        publish()
    }

    func enterForeground() {
        guard !isForeground else { return }
        isForeground = true
        opened = !reminded
        reminded = false
        retryCount = 0
        let stamp = generation
        Task { [weak self] in
            guard let self, self.generation == stamp, self.isForeground else { return }
            await self.start()
        }
    }

    @discardableResult
    private func invalidate() -> UInt64 {
        generation &+= 1
        waitingForMembership = false
        isReady = false
        capabilities = .null
        pendingSnapshot = .null
        pendingInteractions.invalidate()
        connectionTask?.cancel(); connectionTask = nil
        retryPause?.cancel(); retryPause = nil
        stateTask?.cancel(); stateTask = nil
        feedbackTask?.cancel(); feedbackTask = nil
        preferences.clearFeedbackHistory()
        taskTracker.disconnected()
        let previous = connection
        connection = nil
        publish()
        if let previous { Task { await previous.disconnect() } }
        return generation
    }

    private func connectSelected(keepingText: Bool = false) {
        guard isForeground, !explicitDisconnect, !switching, connectionTask == nil, account != nil, let binding else {
            if account != nil, binding == nil, !keepingText { stateText = "请选择目标"; publish() }
            return
        }
        if let membershipNotice {
            waitingForMembership = true
            stateText = membershipNotice
            publish()
            return
        }
        let stamp = generation
        if !keepingText { stateText = "正在连接" }
        publish()
        connectionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.establish(binding, stamp: stamp, verify: false)
                self.connectionTask = nil
            } catch {
                guard self.generation == stamp, !Task.isCancelled else { return }
                self.connectionTask = nil
                self.handleFailure(error, stamp: stamp)
            }
        }
    }

    /// Opens the secure connection, recovers host state and marks the target ready.
    private func establish(_ selected: TrustedBinding, stamp: UInt64, verify: Bool) async throws {
        // A reconnect re-reads the target first: re-approval raises its binding version, which the
        // handshake must carry (ios-integration step 3). A switch has just read it.
        let binding = verify ? selected : try await refreshed(selected, stamp: stamp)
        // A newer connection may have started meanwhile and must not be replaced by this one.
        try check(stamp)
        let active = makeConnection()
        connection = active
        stateTask = Task { [weak self] in
            let states = await active.states()
            for await state in states {
                guard let self, self.generation == stamp, !Task.isCancelled else { return }
                switch state {
                case .authenticating:
                    if !self.switching { self.stateText = self.connectingText(selected.hostId) }
                case .handshaking: if !self.switching { self.stateText = "正在建立安全连接" }
                case .ready: if !self.switching { self.stateText = self.isReady ? "已连接" : "正在恢复目标状态" }
                case .failed(let error):
                    // Failure during snapshot recovery must invalidate its pending readiness. While a
                    // switch is verified or committed, the switch decides; a late failure is kept.
                    if self.verifyingStamp == stamp { self.deferredFailure = (stamp, error) }
                    else { self.handleFailure(error, stamp: stamp) }
                case .disconnected:
                    if self.isReady {
                        if self.verifyingStamp == stamp { self.deferredFailure = (stamp, TransportError.disconnected) }
                        else { self.handleFailure(TransportError.disconnected, stamp: stamp) }
                    }
                }
                self.publish()
            }
        }
        try await active.connect(binding: binding, identity: identity)
        try check(stamp)
        cloud.wake.connected(binding.hostId)
        secureStamp = stamp
        if verify {
            stateText = "已建立安全连接，正在读取 \(binding.displayName) 的工作区…"
            publish()
            let workspaces = try await active.request(RemoteCommand(type: "coding.workspaces.list"))
            try check(stamp)
            if let code = workspaces.errorCode { throw TransportError.remote(code) }
        }
        let feedbackEvents = await active.events()
        try check(stamp)
        feedbackTask = Task { @MainActor [weak self] in
            for await event in feedbackEvents {
                guard let self, self.generation == stamp, self.isForeground, !Task.isCancelled else { return }
                guard self.isReady else { continue }
                self.preferences.observe(event)
            }
        }
        if !switching { stateText = "正在恢复目标状态" }
        publish()
        let capabilities = try await recoveryRequest("host.capabilities.get", connection: active)
        try check(stamp)
        // Approval, plan and tool-input answers are protected writes: they must carry durable
        // operation IDs, so the interaction store talks through the scoped gateway too.
        let interactionGateway = ScopedGateway(environment: self, underlying: active, generation: stamp, binding: binding,
                                               writes: pendingWrites, requireReady: false)
        let pending = try await pendingInteractions.activate(binding: binding, gateway: interactionGateway, isCurrent: { [weak self] in
            guard let self else { return false }
            return self.generation == stamp && self.isForeground && self.binding?.id == binding.id
        })
        try check(stamp)
        self.capabilities = capabilities
        if capabilities["capabilities"].arrayValue?.contains(.string(ModelProvidersRepository.capability)) == true { providerTargets.insert(binding.id) }
        else { providerTargets.remove(binding.id) }
        pendingSnapshot = pending
        isReady = true
        membershipNotice = nil
        retryCount = 0
        stateText = "已连接"
        publish()
        // A switch hands its connection to pages and the tracker only after it is committed.
        if !switching { trackReconnected() }
    }

    /// Tasks that finished while the app was away or disconnected are found by re-reading them.
    private func trackReconnected() {
        guard let context = try? makeContext() else { return }
        taskTracker.reconnected(binding: context.binding.id, gateway: context.gateway,
                                isCurrent: { [weak self] in self?.isCurrent(context) == true })
    }

    /// The target's current binding from Cloud. Only a definite answer changes anything: a newer
    /// binding version is pinned and saved, changed keys are refused. An unreachable Cloud, or a
    /// target no longer listed, leaves the saved binding (the access monitor reports ended access).
    private func refreshed(_ binding: TrustedBinding, stamp: UInt64) async throws -> TrustedBinding {
        guard let targets = try? await cloud.targets(),
              let target = targets.first(where: { $0.id == binding.hostId && $0.approved }) else { return binding }
        try check(stamp)
        guard target.signingKey == SecureProtocol.encode(binding.hostSigningPublicKey),
              target.agreementKey == SecureProtocol.encode(binding.hostAgreementPublicKey) else {
            throw CloudError(status: 409, code: "target_key_changed")
        }
        guard target.bindingVersion != binding.bindingVersion,
              let fresh = try? await cloud.select(target), fresh.id == binding.id else { return binding }
        try check(stamp)
        try? await registry.saveVerified(fresh)
        if self.binding?.id == fresh.id { self.binding = fresh }
        if let index = bindings.firstIndex(where: { $0.id == fresh.id }) { bindings[index] = fresh }
        return fresh
    }

    private func recoveryRequest(_ type: String, connection: any ClientConnection) async throws -> JSONValue {
        do {
            let response = try await connection.request(RemoteCommand(type: type))
            if let code = response.errorCode { throw TransportError.remote(code) }
            let expected = type == "host.capabilities.get" ? "host.capabilities.result" : "interaction.pending.list.result"
            guard response.eventType == expected else { throw TransportError.invalidResponse }
            if type == "host.capabilities.get" {
                guard let values = response.payload["capabilities"].arrayValue,
                      values.allSatisfy({ $0.stringValue != nil }) else { throw TransportError.invalidResponse }
            } else {
                guard response.payload["events"].arrayValue != nil else { throw TransportError.invalidResponse }
            }
            return response.payload
        }
        catch TransportError.remote("unsupported_command") { return .null }
    }

    private func handleFailure(_ error: any Error, stamp: UInt64) {
        guard generation == stamp, verifyingStamp != stamp else { return }
        _ = invalidate()
        let nextStamp = generation
        if let notice = membershipFailure(error) {
            waitingForMembership = binding != nil
            stateText = notice
            publish()
            return
        }
        stateText = Self.message(for: error)
        guard isForeground, !explicitDisconnect, account != nil, binding != nil, Self.shouldRetry(error) else { publish(); return }
        let seconds = min(30.0, pow(2.0, Double(min(retryCount, 5)))) * min(1.2, max(0.8, jitter()))
        retryCount += 1
        stateText += " 正在等待重连。"
        publish()
        connectionTask = Task { [weak self, sleep] in
            do { try await sleep(.milliseconds(Int64(seconds * 1000))) } catch { return }
            guard let self, self.generation == nextStamp, self.isForeground, !Task.isCancelled else { return }
            self.connectionTask = nil
            self.connectSelected(keepingText: true)
        }
    }

    private func check(_ stamp: UInt64) throws {
        guard generation == stamp, isForeground, !Task.isCancelled else { throw TransportError.cancelled }
    }

    fileprivate func checkScope(_ stamp: UInt64, bindingID: BindingID, requireReady: Bool = true) throws {
        guard generation == stamp, binding?.id == bindingID, isReady || !requireReady, isForeground else { throw TransportError.disconnected }
    }

    private func publish() { NotificationCenter.default.post(name: .environmentChanged, object: self) }

    private static func shouldRetry(_ error: any Error) -> Bool {
        if let error = error as? CloudError { return error.isTransient }
        guard let error = error as? TransportError else { return false }
        switch error {
        case .network, .timeout, .disconnected, .queueFull: return true
        case .closed(let code): return code == 4004 || code == 1001 || code == 1006
        case .cloud(let status, let code): return CloudError(status: status, code: code).isTransient
        default: return false
        }
    }

    static func message(for error: any Error) -> String {
        if let error = error as? CloudError { return error.userMessage }
        if let error = error as? TransportError { return error.errorDescription ?? "连接失败，请重试。" }
        if let error = error as? PersistenceError {
            switch error {
            case .temporarilyUnavailable, .keyOperationFailed: return "设备数据暂时无法访问，请解锁后重试。"
            case .missingIdentity, .corruptRecord: return "本机数据无法恢复，已保留原记录。"
            case .unsupportedSchema: return "本机数据来自更新版本，请升级应用后重试。"
            case .recordTooLarge: return "内容超过本机保存上限，请缩短内容或减少引用。"
            case .submissionInProgress: return "已有提交尚待确认，请先核对目标状态。"
            default: return "本机数据未能安全保存，请重试。"
            }
        }
        if error is CancellationError { return "操作已取消。" }
        return "操作未完成，请核对当前状态后重试。"
    }
}

@MainActor
private final class ScopedGateway: RemoteGateway {
    private weak var environment: AppEnvironment?
    private let underlying: any RemoteGateway
    private let generation: UInt64
    private let binding: TrustedBinding
    private let writes: PendingRemoteWrites
    /// The interaction snapshot is read while the connection recovers, before it is marked ready.
    private let requireReady: Bool

    init(environment: AppEnvironment, underlying: any RemoteGateway, generation: UInt64, binding: TrustedBinding,
         writes: PendingRemoteWrites, requireReady: Bool = true) {
        self.environment = environment; self.underlying = underlying
        self.generation = generation; self.binding = binding; self.writes = writes; self.requireReady = requireReady
    }

    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        guard let environment else { throw TransportError.disconnected }
        try environment.checkScope(generation, bindingID: binding.id, requireReady: requireReady)
        // A retried protected write keeps its durable operation ID across reconnects and restarts.
        let pending = command.operationID == nil ? try await writes.prepare(binding: binding.id, command: command) : nil
        let outgoing = pending.map { RemoteCommand(type: command.type, payload: command.payload, requestID: command.requestID,
                                                   operationID: $0.operation, timeout: command.timeout) } ?? command
        // An unanswered write keeps its ID, so retrying the same action stays idempotent. An answer
        // retires it only when it names this operation and is not an uncertain outcome.
        guard let pending else {
            let response = try await underlying.request(outgoing)
            try environment.checkScope(generation, bindingID: binding.id, requireReady: requireReady)
            return response
        }
        let response = try await underlying.exchange(outgoing)
        await writes.acknowledge(pending, response: response)
        if let code = response.errorCode { throw TransportError.remote(code) }
        try environment.checkScope(generation, bindingID: binding.id, requireReady: requireReady)
        return response
    }

    func events() async -> AsyncStream<RemoteEvent> {
        guard let environment, (try? environment.checkScope(generation, bindingID: binding.id, requireReady: requireReady)) != nil else {
            return AsyncStream { $0.finish() }
        }
        let source = await underlying.events()
        let generation = generation, bindingID = binding.id, requireReady = requireReady
        return AsyncStream(bufferingPolicy: .bufferingOldest(64)) { continuation in
            let task = Task { @MainActor [weak environment] in
                for await event in source {
                    guard let environment, (try? environment.checkScope(generation, bindingID: bindingID, requireReady: requireReady)) != nil,
                          !Task.isCancelled else { break }
                    if case .dropped = continuation.yield(event) {
                        environment.retry()
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
