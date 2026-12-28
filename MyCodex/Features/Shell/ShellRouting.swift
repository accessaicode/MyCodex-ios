import UIKit

/// Where the user is in the shell: the selected tab and the page on top of it.
struct ShellLocation: Equatable {
    let tab: Int
    let top: ObjectIdentifier?
}

/// A location plus the selected target. Work started from a route is abandoned when the route
/// changed meanwhile (Android `from != navigation.workspaceSnapshot()`).
struct ShellRoute: Equatable {
    let location: ShellLocation
    let selection: UInt64
}

@MainActor
enum ShellPages {
    /// Pages that hold no connection of their own.
    static func isTargetIndependent(_ page: UIViewController) -> Bool {
        page is InboxViewController || page is MyComputersViewController
    }

    /// The pages above a tab root survive a reconnect of the same target: each one adopts the new
    /// connection itself or holds no connection.
    static func followReconnect(_ pages: some Sequence<UIViewController>) -> Bool {
        pages.allSatisfy { $0 is ReconnectingPage || isTargetIndependent($0) }
    }

    /// The first page above the root that was opened for another target than `current`. It and
    /// everything pushed on top of it belong to that target.
    static func firstPageOfOtherTarget(in stack: [UIViewController], current: BindingID?,
                                       target: (UIViewController) -> BindingID?) -> Int? {
        stack.indices.dropFirst().first { index in target(stack[index]).map { $0 != current } ?? false }
    }
}

/// Android `describeCloudError`. Android's network failures are not `CloudError`s; on iOS they are
/// `CloudError.network`, so they are recognised first and keep the page's own network text.
enum CloudErrorText {
    static let network = "无法访问云服务，请检查网络并重试。"

    static func describe(_ error: any Error, network: String = CloudErrorText.network) -> String {
        if let cloud = error as? CloudError, !cloud.isNetwork { return cloud.userMessage }
        return network
    }
}

/// The work tab (编程 or 办公) last used with each target, so choosing the target again returns
/// there (Android `lastWorkRoute` in the target's saved workspace). Keys hold only the binding's
/// storage hash.
struct WorkTabMemory {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ binding: BindingID) -> String { "mycodex.shell.lastWorkTab/" + binding.storageKey }

    func tab(for binding: BindingID) -> Int? {
        switch defaults.string(forKey: key(binding)) {
        case RemoteMode.coding.rawValue: 0
        case RemoteMode.office.rawValue: 1
        default: nil
        }
    }

    func remember(_ tab: Int, for binding: BindingID) {
        guard tab == 0 || tab == 1 else { return }
        let value = tab == 0 ? RemoteMode.coding.rawValue : RemoteMode.office.rawValue
        guard defaults.string(forKey: key(binding)) != value else { return }
        defaults.set(value, forKey: key(binding))
    }
}

/// Stands in for a target that is not connected. Every request fails as disconnected.
struct DisconnectedGateway: RemoteGateway {
    func request(_ command: RemoteCommand) async throws -> RemoteEvent { throw TransportError.disconnected }
    func events() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}

extension AppEnvironment {
    /// Returns once no target switch is running (Android `state.first { !it.switching }`).
    func switchSettled() async {
        guard switching else { return }
        final class Token: @unchecked Sendable { var observer: (any NSObjectProtocol)? }
        let token = Token()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            token.observer = NotificationCenter.default.addObserver(forName: .environmentChanged, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard self?.switching != true, let observer = token.observer else { return }
                    token.observer = nil
                    NotificationCenter.default.removeObserver(observer)
                    continuation.resume()
                }
            }
            // The switch may have ended between the check above and registering the observer.
            if !switching, let observer = token.observer {
                token.observer = nil
                NotificationCenter.default.removeObserver(observer)
                continuation.resume()
            }
        }
    }
}

/// The target a page was opened for, kept beside the page without retaining it.
final class BindingBox {
    let id: BindingID
    init(_ id: BindingID) { self.id = id }
}
