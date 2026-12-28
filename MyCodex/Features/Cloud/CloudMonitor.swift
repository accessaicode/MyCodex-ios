import UIKit

/// Foreground polling for computer invitations and for a current target whose access ended.
/// Mirrors the Android `MyCodexApp` loop: every four seconds while signed in, in the foreground
/// and while the shell is on screen.
@MainActor
final class CloudMonitor: NSObject {
    private weak var shell: MainTabBarController?
    private let environment: AppEnvironment
    private var loop: Task<Void, Never>?
    private var membershipRead: Task<Void, Never>?
    private var nextMembershipRead: ContinuousClock.Instant = .now
    private var membershipLoaded = false
    /// Invitations the user closed without answering; kept only while they are still pending.
    private var dismissed: [String] = []
    /// The invitation that should be on screen.
    private var invitation: CloudPeer?
    private var invitationError: (request: String, text: String, membership: Bool)?
    private var accepting: String?
    private weak var sheet: ComputerInvitationViewController?
    /// An access-ended notice waiting until nothing else is presented.
    private var accessNotice: String?

    init(shell: MainTabBarController, environment: AppEnvironment) {
        self.shell = shell
        self.environment = environment
        super.init()
    }
    deinit { loop?.cancel(); membershipRead?.cancel() }

    func start() {
        NotificationCenter.default.removeObserver(self, name: .environmentChanged, object: environment)
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
        update()
    }

    func stop() {
        loop?.cancel()
        loop = nil
        membershipRead?.cancel()
        membershipRead = nil
        nextMembershipRead = .now
        membershipLoaded = false
    }

    @objc private func environmentChanged() { update() }

    private var shouldRun: Bool {
        environment.signedIn && environment.isForeground && shell?.viewIfLoaded?.window != nil
    }

    /// Starts the loop when it may run and stops it when the app leaves the foreground or signs out.
    private func update() {
        if !environment.signedIn { closeInvitation(); invitationError = nil; accessNotice = nil }
        if let error = invitationError, error.membership, error.text != environment.membershipNotice {
            invitationError = environment.membershipNotice.map { (error.request, $0, true) }
            if sheet?.peer.request == error.request { sheet?.showError(environment.membershipNotice ?? "") }
        }
        if !shouldRun { stop(); return }
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                guard self != nil else { return }
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    // MARK: Polling

    private func tick() async {
        guard shouldRun, let shell else { return }
        // Keep invitation and revocation checks independent of a slow account request.
        if membershipRead == nil, !membershipLoaded || environment.membershipNotice != nil, .now >= nextMembershipRead {
            nextMembershipRead = .now + .seconds(30)
            membershipRead = Task { [weak self, environment] in
                let info = try? await environment.accountInfo()
                guard !Task.isCancelled else { return }
                self?.membershipLoaded = info != nil
                self?.membershipRead = nil
            }
        }
        let inDirectory = showsComputers(shell)
        if inDirectory { directoryShown() }
        presentPending()
        let current = environment.binding
        // My Computers shows invitations itself; with no target there is nothing else to check.
        if inDirectory && current == nil { return }
        let selection = environment.selectionRevision
        let cloud = environment.cloud
        do {
            let peers = try await cloud.peers()
            guard !Task.isCancelled, shouldRun else { return }
            let review = peers.reviewInvitations(dismissed: dismissed, currentRequest: invitation?.request)
            dismissed = review.dismissed
            if !inDirectory { show(review.active) }

            guard let current, current.tenantId == environment.account?.accountId else { return }
            let targets = try await cloud.targets()
            guard !targets.contains(where: { $0.id == current.hostId && $0.approved }) else { return }
            let computer = await cloud.computerFor(account: current.tenantId, target: current.hostId)
            // Act only if the selection is still the one checked and nothing replaced it meanwhile.
            guard !Task.isCancelled, shouldRun, !environment.switching,
                  environment.binding?.id == current.id, environment.selectionRevision == selection else { return }
            let reason: String
            if computer == nil { reason = "当前目标已停止共享或电脑配对已解除。" }
            else if peers.contains(where: { $0.id == computer && ($0.state == "approved" || $0.limitedAccess) }) {
                reason = "电脑已停止共享当前目标。"
            } else { reason = "这部手机与电脑的配对已解除。" }
            await environment.endTargetAccess(message: reason)
            accessNotice = reason
            shell.open(.computers)
            presentPending()
        } catch {
            // Keep the last invitation until the directory refreshes.
        }
    }

    /// My Computers lists invitations itself. Android drops the dialog's invitation whenever the
    /// screen changes, so one found before is not shown again after leaving the page; the next
    /// poll finds it if it is still pending.
    func directoryShown() {
        guard sheet == nil, accepting == nil else { return }
        invitation = nil
    }

    private func showsComputers(_ shell: MainTabBarController) -> Bool {
        shell.currentNavigation?.topViewController is MyComputersViewController
    }

    /// Nothing is presented over the shell, so a new sheet or alert would not cover other work.
    private func canPresent(_ shell: MainTabBarController) -> Bool {
        shell.viewIfLoaded?.window != nil && shell.presentedViewController == nil
            && shell.view.window?.rootViewController?.presentedViewController == nil
    }

    // MARK: Invitation

    /// Android `invitation = review.active`.
    private func show(_ active: CloudPeer?) {
        if let sheet, sheet.peer.request != active?.request {
            // No longer pending, unless this phone is answering it right now.
            guard accepting != sheet.peer.request else { return }
            sheet.presentingViewController?.dismiss(animated: true)
            self.sheet = nil
        }
        invitation = active
        if let active, let sheet { sheet.update(peer: active) }
        presentPending()
    }

    private func presentPending() {
        guard let shell, shouldRun, canPresent(shell) else { return }
        if let notice = accessNotice {
            accessNotice = nil
            let alert = UIAlertController(title: "目标访问已结束", message: notice + " 请在我的电脑中选择可用目标。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "查看电脑", style: .default))
            shell.present(alert, animated: true)
            return
        }
        guard let peer = invitation, sheet == nil, !showsComputers(shell) else { return }
        let (navigation, controller) = ComputerInvitationViewController.sheet(peer: peer, onRespond: { [weak self] peer, allow in
            self?.respond(peer, allow: allow)
        }, onDefer: { [weak self] peer in
            self?.deferInvitation(peer)
        })
        sheet = controller
        shell.present(navigation, animated: true)
        if let error = invitationError, error.request == peer.request { controller.showError(error.text) }
    }

    /// Signing out ends the invitation without answering or deferring it.
    private func closeInvitation() {
        invitation = nil
        accepting = nil
        guard let sheet else { return }
        self.sheet = nil
        sheet.presentingViewController?.dismiss(animated: false)
    }

    private func deferInvitation(_ peer: CloudPeer) {
        if !dismissed.contains(peer.request) { dismissed.append(peer.request) }
        if accepting == peer.request { accepting = nil }
        if invitation?.request == peer.request { invitation = nil }
        if sheet?.peer.request == peer.request { sheet = nil }
    }

    private func respond(_ peer: CloudPeer, allow: Bool) {
        guard accepting == nil else { return }
        let owner = environment.accountRevision
        accepting = peer.request
        sheet?.setBusy(true)
        // Android only opens My Computers if the user is still where the answer was given.
        let originTab = shell?.selectedIndex
        let originPage = shell?.currentNavigation?.topViewController.map(ObjectIdentifier.init)
        let cloud = environment.cloud
        Task { [weak self] in
            do {
                try await cloud.pair(peer, action: allow ? "accept" : "revoke")
                guard let self, self.environment.accountRevision == owner else { return }
                let stillAnswering = self.accepting == peer.request && !self.dismissed.contains(peer.request)
                if self.accepting == peer.request { self.accepting = nil }
                if self.invitation?.request == peer.request { self.invitation = nil }
                self.invitationError = nil
                let answered = self.sheet.flatMap { $0.peer.request == peer.request ? $0 : nil }
                if answered != nil { self.sheet = nil }
                let openComputers: @MainActor () -> Void = { [weak self] in
                    guard let self, allow, stillAnswering, self.environment.signedIn, let shell = self.shell,
                          shell.selectedIndex == originTab,
                          shell.currentNavigation?.topViewController.map(ObjectIdentifier.init) == originPage else { return }
                    shell.open(.computers, initialComputer: peer.id)
                }
                if let presenter = answered?.presentingViewController {
                    presenter.dismiss(animated: true) { openComputers() }
                } else {
                    openComputers()
                }
            } catch {
                guard let self, self.accepting == peer.request,
                      self.environment.accountRevision == owner else { return }
                self.accepting = nil
                let notice = self.environment.membershipFailure(error)
                let text = notice ?? CloudErrorText.describe(error, network: "操作失败，请检查网络后重试。")
                self.invitationError = (peer.request, text, notice != nil)
                if let sheet = self.sheet, sheet.peer.request == peer.request {
                    sheet.setBusy(false)
                    sheet.showError(text)
                }
            }
        }
    }
}
