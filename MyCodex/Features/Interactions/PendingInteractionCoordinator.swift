import UIKit

/// Owns one event subscription and one request index for the selected connection generation.
@MainActor
final class PendingInteractionCoordinator {
    private(set) var store: InteractionStore?
    private(set) var count: Int?
    /// Typed tool-input answers for the current target. They survive reconnects to the same target
    /// and are re-applied once the new connection's snapshot lists the request again.
    let answerDrafts = ToolAnswerDrafts()
    private var draftBinding: BindingID?
    private let changed: @MainActor () -> Void
    private let announce: @MainActor (String) -> Void
    private var observer: UUID?
    private var generation: UInt64 = 0
    private var previous = Set<InteractionKey>()
    private var hasBaseline = false
    private var toAnnounce = Set<InteractionKey>()
    private var announcementTask: Task<Void, Never>?

    init(changed: @escaping @MainActor () -> Void = {},
         announce: @escaping @MainActor (String) -> Void = { UIAccessibility.post(notification: .announcement, argument: $0) }) {
        self.changed = changed; self.announce = announce
    }
    deinit { announcementTask?.cancel() }

    func activate(binding: TrustedBinding, gateway: any RemoteGateway, isCurrent: @escaping @MainActor () -> Bool) async throws -> JSONValue {
        invalidate()
        if draftBinding != binding.id { answerDrafts.removeAll(); draftBinding = binding.id }
        let stamp = generation
        let store = InteractionStore(gateway: gateway, hostName: binding.hostName, answerDrafts: answerDrafts, isCurrent: { [weak self] in
            self?.generation == stamp && isCurrent()
        })
        self.store = store
        observer = store.observe { [weak self] in self?.update() }
        await store.start()
        guard generation == stamp, store.current, !Task.isCancelled else { throw TransportError.cancelled }
        if let error = store.synchronizationFailure {
            if case TransportError.remote("unsupported_command") = error, store.liveOnly, store.ready { return .null }
            throw error
        }
        guard store.ready, let snapshot = store.snapshotPayload else { throw TransportError.invalidResponse }
        return snapshot
    }

    /// Sign-out or a revoked target: typed answers must not outlive the account's access.
    func forgetAnswerDrafts() {
        answerDrafts.removeAll(); draftBinding = nil
    }

    func invalidate() {
        generation &+= 1
        announcementTask?.cancel(); announcementTask = nil
        if let observer { store?.removeObserver(observer) }
        observer = nil; store?.invalidate(); store = nil
        count = nil
        previous.removeAll(); toAnnounce.removeAll(); hasBaseline = false
        changed()
    }

    private func update() {
        guard let store else { return }
        count = store.ready ? store.requests.count : nil
        if store.ready {
            let current = Set(store.requests.map(\.id))
            if hasBaseline { toAnnounce.formUnion(current.subtracting(previous)) }
            previous = current; hasBaseline = true
            toAnnounce.formIntersection(current)
            if !toAnnounce.isEmpty, announcementTask == nil {
                let stamp = generation
                announcementTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard let self, self.generation == stamp else { return }
                    self.announcementTask = nil
                    guard let store = self.store, store.ready else { self.toAnnounce.removeAll(); return }
                    let pending = self.toAnnounce.intersection(Set(store.requests.map(\.id)))
                    self.toAnnounce.removeAll()
                    if !pending.isEmpty { self.announce("\(store.hostName) 有 \(pending.count) 项新的待处理交互。") }
                }
            }
        }
        changed()
    }
}
