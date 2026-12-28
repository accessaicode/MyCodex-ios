import Foundation

/// Follows whether a page's connection context is still the environment's current one, so pages
/// keep their loaded content but disable remote actions while the target is not connected
/// (Android `canOperate`). When the same target becomes ready again after a reconnect it hands
/// the page the new context (`reconnected`), which the page adopts while keeping unsaved input;
/// such pages are `ReconnectingPage`s and stay on screen.
@MainActor
final class ContextAvailability: NSObject {
    /// The context the page works on; replaced after a reconnect to the same target.
    private(set) var context: RemoteContext
    private weak var environment: AppEnvironment?
    private let changed: @MainActor (Bool) -> Void
    private var explicitCheck: (@MainActor () -> Bool)?
    /// Called with the new connection's context after the same target reconnected (`current` is
    /// already updated), before `changed(true)`. Pages replace their repository or store here and
    /// refresh.
    var reconnected: (@MainActor (RemoteContext) -> Void)?
    /// Optional explicit check (tests, or callers that know better than the environment). It names
    /// the original connection, so it is dropped when the page adopts a new context.
    var isCurrent: (@MainActor () -> Bool)? {
        get { explicitCheck }
        set { explicitCheck = newValue; refresh() }
    }
    private(set) var current: Bool

    init(context: RemoteContext, environment: AppEnvironment? = nil, changed: @escaping @MainActor (Bool) -> Void) {
        self.context = context; self.environment = environment; self.changed = changed
        current = Self.isCurrent(context, environment: environment)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged(_:)), name: .environmentChanged, object: nil)
    }

    /// The real state of a context, also before any environment notification arrived. The shell's
    /// placeholder for a target that is not connected (`DisconnectedGateway`) is never current; a
    /// context made by the environment carries the interaction store of its connection generation,
    /// which stops being current as soon as that connection is replaced.
    static func isCurrent(_ context: RemoteContext, environment: AppEnvironment?) -> Bool {
        if let environment { return environment.isCurrent(context) }
        if context.gateway is DisconnectedGateway { return false }
        return context.interactionStore?.current ?? true
    }

    /// Pages call this when they appear, with their shell's environment, so a reconnect that
    /// happened before the first notification is adopted as well.
    func follow(_ environment: AppEnvironment?) {
        guard let environment, self.environment == nil || self.environment === environment else { return }
        self.environment = environment
        refresh()
    }

    @objc private func environmentChanged(_ notification: Notification) {
        if let environment = notification.object as? AppEnvironment {
            guard self.environment == nil || self.environment === environment else { return }
            self.environment = environment
        }
        refresh()
    }

    private func refresh() {
        if let reconnected, let environment, let next = environment.reconnectedContext(for: context) {
            context = next
            explicitCheck = nil
            current = environment.isCurrent(next)
            reconnected(next)
            changed(current)
            return
        }
        let value: Bool
        if let explicitCheck { value = explicitCheck() }
        else if let environment { value = environment.isCurrent(context) }
        else { return }
        guard value != current else { return }
        current = value
        changed(value)
    }
}
