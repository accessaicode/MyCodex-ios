import Foundation
import UIKit

/// Account forms. Mirrors Android `CloudAccountPage` purposes.
enum AccountPurpose: String, Sendable {
    // Phone registration is off: accounts are created on the computer. It returns by restoring every
    // "Phone registration" comment in this file, AccountFormRules.swift and CloudModels.swift.
    // case register
    case login, reset, contacts, bindEmail, bindPhone, unbindEmail, unbindPhone
}

/// Android `CloudAccountPage`. One page per purpose: reset, contacts and contact edits are
/// pushed, and the navigation back button returns.
/// A signed-in `.login` page is "账号与安全"; every other `.login` page signs in.
@MainActor
final class CloudAccountViewController: UIViewController, UITextFieldDelegate, UIGestureRecognizerDelegate {
    private enum Mode { case form, account, contacts }

    let environment: AppEnvironment
    let purpose: AccountPurpose
    /// Runs after a contact edit or a signed-in password change succeeds. The opener returns to
    /// itself, as Android switches the purpose back.
    var onSuccess: (@MainActor () -> Void)?
    /// Keeps the opener's identifier in step, as Android shares one identifier across purposes.
    var onIdentifierChange: (@MainActor (String) -> Void)?

    private let signedIn: Bool
    private let mode: Mode
    private let initialIdentifier: String
    private var busy = false
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let spinner = AccountUI.spinner()
    private let statusLabel = AccountUI.statusLabel(identifier: "account.status")
    private var lastScrollHeight: CGFloat = 0

    // Sign-in, password and contact forms.
    private let identifierField = AccountUI.textField(identifier: "account.identifier")
    private let passwordField = AccountUI.textField(identifier: "account.password")
    private let codeField = AccountUI.textField(identifier: "account.code")
    private var codeButton: UIButton?
    private var submitButton: UIButton?
    private var linkButtons: [UIButton] = []
    private var sent: SentCode?
    private var sentLookup = 0
    private var countdown: Task<Void, Never>?

    // Signed-in account page.
    private let identifierInfo = NativeUI.label()
    private let membershipInfo = NativeUI.label()
    /// The account whose membership is shown or being read, and that read.
    private var membershipAccount: String?
    private var membershipRead: Task<Void, Never>?
    private let deviceInfo = NativeUI.label()
    private var accountButtons: [UIButton] = []

    // Contacts page.
    private var contacts: CloudAccountInfo?
    private let contactsStack = UIStackView()
    private var contactButtons: [(button: UIButton, allowed: Bool)] = []
    private var reloadButton: UIButton?

    init(environment: AppEnvironment, purpose: AccountPurpose, identifier: String = "") {
        self.environment = environment
        self.purpose = purpose
        self.initialIdentifier = identifier
        let signedIn = environment.signedIn
        self.signedIn = signedIn
        mode = purpose == .contacts ? .contacts : purpose == .login && signedIn ? .account : .form
        super.init(nibName: nil, bundle: nil)
        title = purpose.title(signedIn: signedIn)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }

    private var changingPassword: Bool { signedIn && purpose == .reset }
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        AccountUI.install(scroll, stack: stack, in: view)
        scroll.accessibilityIdentifier = "account.content"
        let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        scroll.addGestureRecognizer(tap)
        switch mode {
        case .form: buildForm()
        case .account: buildAccount()
        case .contacts: buildContacts()
        }
        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(statusLabel)
        render()
        switch mode {
        case .form: refreshSentCode()
        case .account:
            NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged),
                                                   name: .environmentChanged, object: environment)
        case .contacts: loadContacts()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard mode == .account else { return }
        updateAccountInfo()
        // Membership may have changed elsewhere (bought on another device): read it on each visit.
        refreshMembership(force: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { countdown?.cancel(); countdown = nil; membershipRead?.cancel() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Keep the field being edited visible when the keyboard shrinks the scroll view.
        let height = scroll.bounds.height
        defer { lastScrollHeight = height }
        guard height < lastScrollHeight, let field = [identifierField, passwordField, codeField].first(where: \.isFirstResponder) else { return }
        scroll.scrollRectToVisible(field.convert(field.bounds, to: scroll).insetBy(dx: 0, dy: -12), animated: false)
    }

    // MARK: Building

    private func buildForm() {
        identifierField.text = initialIdentifier
        identifierField.keyboardType = purpose.phoneContact ? .phonePad : .emailAddress
        identifierField.textContentType = !purpose.contactEdit ? .username : purpose.phoneContact ? .telephoneNumber : .emailAddress
        identifierField.clearButtonMode = .whileEditing
        identifierField.returnKeyType = .next
        identifierField.delegate = self
        identifierField.addTarget(self, action: #selector(identifierChanged), for: .editingChanged)
        stack.addArrangedSubview(AccountUI.labelled(purpose.identifierLabel, identifierField))

        passwordField.isSecureTextEntry = true
        if purpose == .login || purpose.contactEdit {
            passwordField.textContentType = .password
        } else {
            passwordField.textContentType = .newPassword
            passwordField.passwordRules = UITextInputPasswordRules(descriptor: "minlength: 8;")
        }
        passwordField.returnKeyType = purpose.sendsCode ? .next : .go
        passwordField.delegate = self
        passwordField.addTarget(self, action: #selector(formChanged), for: .editingChanged)
        stack.addArrangedSubview(AccountUI.labelled(purpose.passwordLabel, passwordField))

        if purpose.sendsCode {
            let button = AccountUI.button(AccountForm.codeButtonTitle(remaining: 0, sent: false), identifier: "account.sendCode") { [weak self] in
                self?.requestCode()
            }
            codeButton = button
            stack.addArrangedSubview(button)
            codeField.keyboardType = .numberPad
            codeField.textContentType = .oneTimeCode
            codeField.delegate = self
            codeField.addTarget(self, action: #selector(codeChanged), for: .editingChanged)
            stack.addArrangedSubview(AccountUI.labelled("六位验证码", codeField))
        }

        let submit = AccountUI.button(purpose.actionLabel(signedIn: signedIn), style: .primary, identifier: "account.submit") { [weak self] in
            self?.submitForm()
        }
        submitButton = submit
        stack.addArrangedSubview(submit)
        if purpose == .login {
            linkButtons = [
                // Phone registration:
                // AccountUI.button("注册", style: .plain, identifier: "account.register") { [weak self] in self?.open(.register) },
                AccountUI.button("找回密码", style: .plain, identifier: "account.reset") { [weak self] in self?.open(.reset) },
            ]
            linkButtons.forEach(stack.addArrangedSubview)
            let hint = NativeUI.label("还没有账号？请先在电脑上的 MyCodex 注册。")
            hint.accessibilityIdentifier = "account.registerHint"
            stack.addArrangedSubview(hint)
        }
    }

    private func buildAccount() {
        identifierInfo.accessibilityIdentifier = "account.identifierInfo"
        membershipInfo.accessibilityIdentifier = "account.membershipInfo"
        membershipInfo.isHidden = true
        deviceInfo.accessibilityIdentifier = "account.deviceInfo"
        let contacts = AccountUI.button("管理邮箱和手机号", identifier: "account.contacts") { [weak self] in self?.open(.contacts) }
        let password = AccountUI.button("修改登录密码", identifier: "account.changePassword") { [weak self] in self?.changePassword() }
        let logout = AccountUI.button("退出账号", identifier: "account.logout") { [weak self] in self?.logout() }
        let delete = AccountUI.button("注销 MyCodex 全局账号", style: .destructive, identifier: "account.delete") { [weak self] in
            self?.confirmDelete()
        }
        accountButtons = [contacts, password, logout, delete]
        [identifierInfo, membershipInfo, contacts, deviceInfo, password, logout, delete].forEach(stack.addArrangedSubview)
        updateAccountInfo()
    }

    private func buildContacts() {
        stack.addArrangedSubview(NativeUI.label("至少保留一种已验证的联系方式。"))
        contactsStack.axis = .vertical
        contactsStack.spacing = 16
        stack.addArrangedSubview(contactsStack)
        let reload = AccountUI.button("重新加载绑定信息", style: .plain, identifier: "account.reloadContacts") { [weak self] in
            self?.loadContacts()
        }
        reloadButton = reload
        stack.addArrangedSubview(reload)
    }

    private func rebuildContacts() {
        contactsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        contactButtons = []
        guard let contacts else { return }
        let email = contacts.email, phone = contacts.phone
        if AccountForm.isBlank(email) != AccountForm.isBlank(phone) {
            contactsStack.addArrangedSubview(NativeUI.label("当前仅有一种登录方式，先绑定另一种即可解绑。"))
        }
        let rows: [(label: String, address: String, bind: AccountPurpose, unbind: AccountPurpose)] = [
            ("邮箱", email, .bindEmail, .unbindEmail), ("手机号", phone, .bindPhone, .unbindPhone)]
        for row in rows {
            let linked = !row.address.isEmpty
            let next = linked ? row.unbind : row.bind
            let text = NativeUI.label(row.label + "：" + (AccountForm.isBlank(row.address) ? "未绑定" : row.address))
            text.accessibilityIdentifier = "account.contact." + (row.bind == .bindEmail ? "email" : "phone")
            let address = row.address
            let button = AccountUI.button((linked ? "解绑" : "绑定") + row.label, identifier: "account." + next.rawValue) { [weak self] in
                self?.openContact(next, address: address)
            }
            contactButtons.append((button, !linked || !phone.isEmpty && !email.isEmpty))
            let group = UIStackView(arrangedSubviews: [text, button])
            group.axis = .vertical
            group.spacing = 8
            contactsStack.addArrangedSubview(group)
        }
    }

    // MARK: State

    private func render() {
        switch mode {
        case .form:
            let identifier = identifierField.text ?? "", password = passwordField.text ?? "", code = codeField.text ?? ""
            let active = activeSent
            let remaining = active?.resendSeconds(now: Self.now) ?? 0
            identifierField.isEnabled = !busy && !changingPassword && !purpose.unbinding
            passwordField.isEnabled = !busy
            codeField.isEnabled = !busy
            if let codeButton {
                AccountUI.setTitle(AccountForm.codeButtonTitle(remaining: remaining, sent: active != nil), of: codeButton)
                codeButton.isEnabled = !busy && AccountForm.canRequestCode(purpose: purpose, identifier: identifier, remaining: remaining)
            }
            submitButton?.isEnabled = !busy && AccountForm.canSubmit(purpose: purpose, identifier: identifier, password: password,
                                                                    hasSentCode: active != nil, code: code)
            linkButtons.forEach { $0.isEnabled = !busy }
        case .account:
            accountButtons.forEach { $0.isEnabled = !busy }
        case .contacts:
            contactButtons.forEach { $0.button.isEnabled = !busy && $0.allowed }
            reloadButton?.isHidden = contacts != nil || busy
        }
    }

    /// The code sent for the identifier now in the field, while it is still valid.
    private var activeSent: SentCode? {
        guard let sent, sent.matches(identifierField.text ?? "", owner: sent.account, now: Self.now) else { return nil }
        return sent
    }

    private func refreshSentCode() {
        Task { [weak self] in await self?.loadSentCode() }
    }

    private func loadSentCode() async {
        guard purpose.sendsCode else { return }
        sentLookup &+= 1
        let lookup = sentLookup
        let code = await environment.cloud.sentCode(identifier: identifierField.text ?? "", purpose: purpose.rawValue)
        guard sentLookup == lookup else { return }
        sent = code
        countdown?.cancel()
        countdown = nil
        if let code, code.resendSeconds(now: Self.now) > 0 {
            countdown = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    self.render()
                    if code.resendSeconds(now: Self.now) == 0 { return }
                }
            }
        }
        render()
    }

    /// Android ignores Back while a request runs; a read-only load may still be left.
    private func setBusy(_ value: Bool, blocksBack: Bool = true) {
        busy = value
        navigationItem.hidesBackButton = value && blocksBack
        if value { spinner.startAnimating() } else { spinner.stopAnimating() }
        render()
    }

    /// Shows and announces the result line. After a pop it waits for the transition to finish.
    private func setStatus(_ text: String) {
        statusLabel.text = text
        statusLabel.isHidden = text.isEmpty
        guard !text.isEmpty else { return }
        let reveal = { [weak self] in
            UIAccessibility.post(notification: .announcement, argument: text)
            guard let self else { return }
            AccountUI.scroll(self.scroll, toShow: self.statusLabel)
        }
        if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in MainActor.assumeIsolated { reveal() } }
        } else {
            reveal()
        }
    }

    private func showCodeResult(_ message: String) {
        guard presentedViewController == nil, viewIfLoaded?.window != nil else { setStatus(message); return }
        let alert = UIAlertController(title: "验证码", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        present(alert, animated: true)
    }

    /// Android `submit`: one request at a time; failures become the status line, or the code dialog.
    private func submit(sendingCode: Bool = false, blocksBack: Bool = true, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        view.endEditing(true)
        setStatus("")
        setBusy(true, blocksBack: blocksBack)
        Task { [weak self] in
            do {
                try await action()
            } catch {
                if let self, let message = AccountForm.message(for: error) {
                    if sendingCode { self.showCodeResult(AccountForm.codeFailed + message) } else { self.setStatus(message) }
                }
            }
            self?.setBusy(false)
        }
    }

    // MARK: Navigation

    /// Android `changePage`: the next purpose starts with an empty password, code and status.
    private func open(_ next: AccountPurpose, identifier: String? = nil, onSuccess: (@MainActor () -> Void)? = nil) {
        guard let navigationController else { return }
        let page = CloudAccountViewController(environment: environment, purpose: next,
                                              identifier: identifier ?? (mode == .form ? identifierField.text ?? "" : ""))
        page.onSuccess = onSuccess
        if mode == .form { page.onIdentifierChange = { [weak self] text in self?.identifierField.text = text } }
        clearSecrets()
        setStatus("")
        render()
        navigationController.pushViewController(page, animated: true)
    }

    private func openContact(_ next: AccountPurpose, address: String) {
        open(next, identifier: address) { [weak self] in
            guard let self else { return }
            self.contacts = nil
            self.rebuildContacts()
            self.returnHere()
            self.loadContacts()
        }
    }

    private func returnHere() {
        guard let navigationController, navigationController.viewControllers.contains(self),
              navigationController.topViewController !== self else { return }
        navigationController.popToViewController(self, animated: true)
    }

    private func clearSecrets() {
        passwordField.text = ""
        codeField.text = ""
    }

    /// A contact edit or password change finished; the opener takes over.
    private func finish() {
        if let onSuccess { onSuccess() }
        else if changingPassword { setStatus(AccountForm.passwordUpdated) }
        else { navigationController?.popViewController(animated: true) }
    }

    // MARK: Form actions

    private func requestCode() {
        view.endEditing(true)
        let identifier = identifierField.text ?? ""
        submit(sendingCode: true) { [self] in
            try await environment.cloud.requestCode(identifier: identifier, purpose: purpose.rawValue)
            codeField.text = ""
            await loadSentCode()
            showCodeResult(AccountForm.codeSent)
        }
    }

    private func submitForm() {
        view.endEditing(true)
        let identifier = identifierField.text ?? "", password = passwordField.text ?? "", code = codeField.text ?? ""
        let challenge = activeSent?.challenge
        submit { [self] in
            if AccountForm.isBlank(identifier) || password.isEmpty {
                setStatus(AccountForm.missingInput)
                return
            }
            let cloud = environment.cloud
            if purpose.contactEdit {
                var challengeId: String?
                if purpose.binding {
                    guard let challenge else { return }
                    challengeId = challenge
                }
                try await cloud.changeContact(identifier: identifier, password: password, challengeId: challengeId, code: code)
                clearSecrets()
                finish()
                return
            }
            let id: String
            if purpose == .login {
                id = try await cloud.requestCode(identifier: identifier, purpose: purpose.rawValue)
            } else {
                guard let challenge else { return }
                id = challenge
            }
            try await cloud.login(challenge: id, code: purpose == .login ? "" : code, password: password,
                                  identifier: identifier.trimmingCharacters(in: .whitespacesAndNewlines))
            clearSecrets()
            // Signed out, the root switches to the main shell once the session is saved.
            if changingPassword { finish() }
        }
    }

    @objc private func identifierChanged() {
        // Wait for the input method to commit before treating the text as a new identifier.
        guard identifierField.markedTextRange == nil else { render(); return }
        codeField.text = ""
        onIdentifierChange?(identifierField.text ?? "")
        refreshSentCode()
        render()
    }

    @objc private func formChanged() { render() }

    @objc private func codeChanged() {
        if codeField.markedTextRange == nil {
            let text = codeField.text ?? ""
            let digits = AccountForm.filterCode(text)
            if digits != text { codeField.text = digits }
        }
        render()
    }

    @objc private func dismissKeyboard() { view.endEditing(true) }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard textField.markedTextRange == nil else { return true }
        if textField === identifierField {
            passwordField.becomeFirstResponder()
        } else if textField === passwordField {
            if purpose.sendsCode { codeField.becomeFirstResponder() }
            else if submitButton?.isEnabled == true { submitForm() }
            else { textField.resignFirstResponder() }
        }
        return false
    }

    func textFieldShouldClear(_ textField: UITextField) -> Bool {
        if textField === identifierField { Task { [weak self] in self?.identifierChanged() } }
        return true
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        AccountUI.scroll(scroll, toShow: textField)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }

    // MARK: Signed-in account

    @objc private func environmentChanged() {
        updateAccountInfo()
        refreshMembership(force: false)
    }

    private func updateAccountInfo() {
        guard mode == .account else { return }
        let identifier = environment.account?.identifier ?? ""
        identifierInfo.text = "登录账号：" + identifier
        identifierInfo.isHidden = AccountForm.isBlank(identifier)
        let device = environment.account?.deviceLabel
        deviceInfo.text = device.map { "本机设备标识：" + $0 }
        deviceInfo.isHidden = device == nil
        let summary = environment.membership?.summaryText
        let appeared = membershipInfo.isHidden && summary != nil
        membershipInfo.text = summary
        membershipInfo.isHidden = summary == nil
        if appeared, viewIfLoaded?.window != nil { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
    }

    /// Reads the membership when the page appears and when the account changes, as Android reads
    /// it once per account; the environment's other frequent changes do not ask Cloud again.
    private func refreshMembership(force: Bool) {
        guard mode == .account else { return }
        let account = environment.account?.accountId
        guard force || account != membershipAccount else { return }
        membershipAccount = account
        membershipRead?.cancel()
        guard account != nil else { return }
        membershipRead = Task { [weak self] in
            _ = try? await self?.environment.accountInfo()
        }
    }

    private func changePassword() {
        submit { [self] in
            let info = try await environment.accountInfo()
            open(.reset, identifier: AccountForm.passwordIdentifier(info)) { [weak self] in
                guard let self else { return }
                self.returnHere()
                self.setStatus(AccountForm.passwordUpdated)
            }
        }
    }

    private func logout() {
        // The root switches to the sign-in page once the session is cleared.
        submit { [self] in try await environment.logout() }
    }

    private func confirmDelete() {
        guard !busy, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "永久注销账号？", message: "设备授权、任务提醒和云保险库将被删除。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "保留账号", style: .cancel))
        alert.addAction(UIAlertAction(title: "永久注销", style: .destructive) { [weak self] _ in self?.deleteAccount() })
        present(alert, animated: true)
    }

    private func deleteAccount() {
        submit { [self] in try await environment.deleteAccount() }
    }

    // MARK: Contacts

    private func loadContacts() {
        submit(blocksBack: false) { [self] in
            contacts = try await environment.accountInfo()
            rebuildContacts()
        }
    }
}
