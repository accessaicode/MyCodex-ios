import Foundation

/// Whether connecting to a target may open MyCodex on its computer. The app allows it for a
/// minute, until a connection succeeds, and only for something the user did: opening the app or
/// choosing a target. A later retry must not reopen what the user has just closed at the
/// computer, and restoring the previous target must not open that one. Mirrors Android
/// `CloudDirectory.allowWake`.
final class WakePermission: @unchecked Sendable {
    struct Permit: Equatable, Sendable {
        let host: String
        fileprivate let until: TimeInterval
        fileprivate let id = UUID()
    }
    static let duration: TimeInterval = 60
    private let lock = NSLock()
    private let uptime: @Sendable () -> TimeInterval
    private var permit: Permit?
    private var waiting: Permit?
    private var observer: (@Sendable (_ host: String, _ waiting: Bool) -> Void)?

    init(uptime: @escaping @Sendable () -> TimeInterval) { self.uptime = uptime }

    func allow(_ host: String) { lock.withLock { permit = Permit(host: host, until: uptime() + Self.duration) } }
    func withdraw() { lock.withLock { permit = nil } }
    /// A secure connection exists. Cloud can report a target as ready for some seconds after it
    /// closed, so that is no proof.
    func connected(_ host: String) { lock.withLock { if permit?.host == host { permit = nil } } }

    func current(for host: String) -> Permit? {
        lock.withLock { permit.flatMap { $0.host == host && uptime() < $0.until ? $0 : nil } }
    }
    func allows(_ host: String) -> Bool { current(for: host) != nil }
    /// A newer permit belongs to a newer connection, also when that is for the same target.
    func isCurrent(_ permit: Permit) -> Bool { current(for: permit.host) == permit }
    /// The minute passed; a withdrawn or replaced permit ended for another reason.
    func hasExpired(_ permit: Permit) -> Bool { lock.withLock { self.permit == permit && uptime() >= permit.until } }

    /// Told when a connection starts and stops waiting for the computer to open the target.
    func observe(_ observer: @escaping @Sendable (_ host: String, _ waiting: Bool) -> Void) { lock.withLock { self.observer = observer } }
    func report(_ permit: Permit, waiting: Bool) {
        let notify = lock.withLock { () -> (@Sendable (String, Bool) -> Void)? in
            // An abandoned connection may still end its wait while a newer one shows its own.
            guard waiting ? self.waiting != permit : self.waiting == permit else { return nil }
            self.waiting = waiting ? permit : nil
            return observer
        }
        notify?(permit.host, waiting)
    }
}
