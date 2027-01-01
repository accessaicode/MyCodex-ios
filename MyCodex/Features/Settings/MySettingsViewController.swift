import UIKit
import UserNotifications

/// The profile tab: MyCodex account, local settings and about. Mirrors Android `MainTabContent`
/// for the profile destination; target pages moved to the work navigation menu.
@MainActor
final class MySettingsViewController: SettingsListController {
    private let environment: AppEnvironment
    init(environment: AppEnvironment) { self.environment = environment; super.init(title: "我的") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .environmentChanged, object: environment)
        changed()
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); changed() }
    @objc private func changed() {
        render([Section(title: "", rows: [
            Row(id: "cloudAccount", title: "MyCodex 账号", detail: maskIdentifier(environment.account?.identifier), action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(CloudAccountViewController(environment: environment, purpose: .login), animated: true)
            }),
            Row(id: "local", title: "设置", action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(LocalSettingsViewController(preferences: environment.preferences), animated: true)
            }),
            // The version is shown once, as the heading of 关于与帮助.
            Row(id: "about", title: "关于与帮助", action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(AboutViewController(diagnostics: environment.diagnostics), animated: true)
            }),
        ])])
    }
}

private enum AppVersion {
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0" }
}

/// Where this install's updates come from. TestFlight installs carry a sandbox receipt; there is
/// no App Store product ID yet, so other installs are pointed to the App Store in words only.
enum UpdateChannel: Equatable {
    case testFlight, appStore
    static func detect(receiptURL: URL? = Bundle.main.appStoreReceiptURL) -> Self {
        receiptURL?.lastPathComponent == "sandboxReceipt" ? .testFlight : .appStore
    }
}

/// Theme, system notifications and foreground sound cues, as Android `LocalSettingsPage`.
@MainActor
private final class LocalSettingsViewController: SettingsListController {
    private let preferences: LocalPreferences
    private var notificationStatus: UNAuthorizationStatus?
    init(preferences: LocalPreferences) { self.preferences = preferences; super.init(title: "设置") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad(); repaint()
        // The permission can change in Settings while the app is in the background.
        NotificationCenter.default.addObserver(self, selector: #selector(readNotificationStatus),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); readNotificationStatus() }
    @objc private func readNotificationStatus() {
        Task { [weak self] in
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard let self, status != self.notificationStatus else { return }
            self.notificationStatus = status; self.repaint()
        }
    }
    /// Android "系统通知 · 已允许/未允许": asks the first time, then opens this app's notification
    /// settings. The row is a button, so it shows only the state.
    private var notificationDetail: String {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral: "已允许"
        case .denied: "未允许"
        case .notDetermined: "尚未开启"
        default: "正在读取"
        }
    }
    private func manageNotifications() {
        guard notificationStatus != .notDetermined else {
            Task { [weak self] in
                await PushNotifications.shared.activate()
                self?.readNotificationStatus()
            }
            return
        }
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    }
    private func repaint() {
        let themes = [("system", "跟随系统"), ("light", "浅色"), ("dark", "深色")]
        let current = themes.contains { $0.0 == preferences.appearance } ? preferences.appearance : "system"
        render([
            Section(title: "主题", rows: themes.map { value, title in
                Row(id: "theme." + value, title: title, action: { [weak self] in self?.selectTheme(value) }, selected: value == current)
            }),
            Section(title: "消息", rows: [
                Row(id: "messages.simplifyMarkdown", title: "简化 Markdown 格式", switchOn: preferences.simplifyMarkdown, switched: { [weak self] on in
                    self?.preferences.simplifyMarkdown = on
                    self?.repaint()
                })
            ], footer: "简化助手回复的显示和朗读，复制时保留原文。"),
            Section(title: "通知", rows: [
                Row(id: "notifications.system", title: "系统通知", detail: notificationDetail, action: { [weak self] in
                    self?.manageNotifications()
                }),
            ], footer: "任务完成或需要审批时提醒你，点按打开对应会话。锁屏是否显示内容，由系统的“显示预览”决定。"),
            Section(title: "音效提示", rows: LocalFeedbackCue.allCases.map { cue in
                Row(id: "sound." + cue.rawValue, title: cue.title, switchOn: preferences.soundEnabled(cue), switched: { [weak self] on in
                    guard let self else { return }
                    preferences.setSound(cue, enabled: on); repaint()
                })
            }, footer: "离开应用后，任务仍由电脑继续执行；返回时同步结果。"),
        ])
    }
    private func selectTheme(_ value: String) {
        guard value != preferences.appearance else { return }
        preferences.appearance = value
        for window in view.window?.windowScene?.windows ?? [] { preferences.apply(to: window) }
        repaint()
    }
}

/// Version, update check and diagnostics sharing. Mirrors Android `AboutPage`; iOS adds one row,
/// 隐私与许可, for the privacy and licence material an App Store build must carry.
@MainActor
private final class AboutViewController: SettingsListController {
    private let diagnostics: Diagnostics
    private var diagnosticsStatus: String?
    private var updateCheck: Task<Void, Never>?
    init(diagnostics: Diagnostics) { self.diagnostics = diagnostics; super.init(title: "关于与帮助") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() { super.viewDidLoad(); repaint() }
    private func repaint() {
        render([
            Section(title: "MyCodex " + AppVersion.current, rows: [
                // The heading names the installed version; the row never reports a result (Android).
                Row(id: "update", title: "检查更新", action: { [weak self] in
                    self?.checkForUpdates()
                }),
                Row(id: "diagnostics", title: "分享诊断日志", detail: diagnosticsStatus ?? "",
                    action: { [weak self] in self?.shareDiagnostics() }),
                Row(id: "privacyLicenses", title: "隐私与许可", action: { [weak self] in
                    self?.navigationController?.pushViewController(PrivacyLicensesViewController(), animated: true)
                }),
            ]),
        ])
    }
    /// iOS builds are updated by TestFlight or the App Store, not by the app itself. A TestFlight
    /// install opens TestFlight (or its web page when the app is missing); any other install is
    /// told to update in the App Store.
    private func checkForUpdates() {
        guard UpdateChannel.detect() == .testFlight else {
            guard presentedViewController == nil else { return }
            let alert = UIAlertController(title: "检查更新", message: "请在 App Store 中更新 MyCodex。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
            return
        }
        guard updateCheck == nil else { return }
        updateCheck = Task { [weak self] in
            var opened = false
            for link in ["itms-beta://", "https://testflight.apple.com/"] {
                guard let url = URL(string: link) else { continue }
                if await UIApplication.shared.open(url) { opened = true; break }
            }
            guard let self else { return }
            self.updateCheck = nil
            guard !opened, self.presentedViewController == nil, self.view.window != nil else { return }
            let alert = UIAlertController(title: "无法打开 TestFlight", message: "请在 TestFlight 或 App Store 中更新 MyCodex。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            self.present(alert, animated: true)
        }
    }
    private func setStatus(_ text: String) {
        diagnosticsStatus = text
        repaint()
        UIAccessibility.post(notification: .announcement, argument: text)
    }
    private func shareDiagnostics() {
        guard operation == nil else { return }
        setStatus("正在整理诊断日志…")
        let diagnostics = diagnostics
        operation = Task { [weak self] in
            let exported: URL
            do { exported = try await diagnostics.export() }
            catch {
                guard let self, !Task.isCancelled else { return }
                self.operation = nil
                self.setStatus("无法分享诊断日志，请稍后重试。")
                return
            }
            guard let self, !Task.isCancelled, self.presentedViewController == nil, self.view.window != nil else {
                await diagnostics.removeExport(exported)
                guard let self else { return }
                self.operation = nil
                if !Task.isCancelled { self.setStatus("无法分享诊断日志，请稍后重试。") }
                return
            }
            self.operation = nil
            let share = UIActivityViewController(activityItems: [exported], applicationActivities: nil)
            let anchor = self.cellRect(id: "diagnostics")
            share.popoverPresentationController?.sourceView = anchor.view
            share.popoverPresentationController?.sourceRect = anchor.rect
            share.completionWithItemsHandler = { _, _, _, _ in Task { await diagnostics.removeExport(exported) } }
            self.present(share, animated: true)
            self.setStatus("已打开系统分享，请选择 QQ、微信或其他应用发送日志。")
        }
    }
    private func cellRect(id: String) -> (view: UIView, rect: CGRect) {
        for cell in tableView.visibleCells where cell.accessibilityIdentifier == "settings." + id { return (cell, cell.bounds) }
        return (view, CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1))
    }
}

/// 隐私与许可: where this phone keeps data, the permissions it asks for, the bundled privacy notice
/// and third-party licences, and the frameworks and protocols it uses.
@MainActor
private final class PrivacyLicensesViewController: SettingsListController {
    init() { super.init(title: "隐私与许可") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad()
        render([
            Section(title: "", rows: [
                Row(id: "privacy", title: "本机数据", detail: "账号会话、设备身份与目标公钥存放在本机 Keychain；草稿和阅读位置使用受保护文件。会话历史和模型账号结果只保留于内存。Codex 执行、远程文件和模型账号凭据由电脑端管理。"),
                Row(id: "permissions", title: "系统权限", detail: "只申请通知权限，用于电脑上的任务完成或需要审批时提醒你；不申请本地网络与相机权限。手机通过 MyCodex 云服务中转，与电脑建立加密连接。"),
                Row(id: "privacyNotice", title: "隐私说明", detail: "阅读与复制完整说明", action: { [weak self] in
                    self?.navigationController?.pushViewController(BundledNoticeViewController(kind: .privacy), animated: true)
                }),
                Row(id: "thirdParty", title: "第三方许可", detail: "阅读与复制完整许可", action: { [weak self] in
                    self?.navigationController?.pushViewController(BundledNoticeViewController(kind: .thirdParty), animated: true)
                }),
                Row(id: "libraries", title: "框架与协议", detail: "使用 Apple UIKit、Foundation、CryptoKit、Security 与 AVFAudio 系统框架。协议兼容 MyCodex secure-remote-v2 / Cloud v2。应用无第三方运行时依赖；四种提示音沿用 Android 项目的 MIT 许可资源。"),
            ]),
        ])
    }
}

@MainActor
private final class BundledNoticeViewController: UIViewController {
    enum Kind: Sendable {
        case privacy, thirdParty
        var resource: String { self == .privacy ? "PrivacyNotice" : "ThirdPartyNotices" }
        var title: String { self == .privacy ? "隐私说明" : "第三方许可" }
    }
    private let kind: Kind
    private var task: Task<Void, Never>?
    private let text = UITextView()
    private var content: String?
    init(kind: Kind) { self.kind = kind; super.init(nibName: nil, bundle: nil); title = kind.title }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit { task?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        text.isEditable = false; text.isSelectable = true; text.dataDetectorTypes = []
        text.font = .preferredFont(forTextStyle: .body); text.adjustsFontForContentSizeCategory = true
        text.accessibilityIdentifier = "notice.content"; text.text = "正在读取…"
        let copy = NativeUI.button("复制完整说明") { [weak self] in
            guard let content = self?.content else { return }; UIPasteboard.general.string = content
        }
        copy.isEnabled = false; copy.accessibilityIdentifier = "notice.copy"
        let stack = UIStackView(arrangedSubviews: [text, copy]); stack.axis = .vertical; stack.spacing = 8; stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor), stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor)])
        let kind = kind
        task = Task { [weak self] in
            do {
                let content = try await Task.detached(priority: .utility) {
                    guard let url = Bundle.main.url(forResource: kind.resource, withExtension: "txt") ?? Bundle.main.url(forResource: kind.resource, withExtension: "txt", subdirectory: "Resources") else { throw NoticeError.unavailable }
                    let data = try Data(contentsOf: url)
                    guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8) else { throw NoticeError.unavailable }
                    return text
                }.value
                guard !Task.isCancelled, let self else { return }
                self.content = content; self.text.text = content; copy.isEnabled = true
            } catch {
                guard !Task.isCancelled else { return }; self?.text.text = "暂时无法读取说明，请返回后重试。"
            }
        }
    }
    private enum NoticeError: Error { case unavailable }
}
