import UIKit

// MARK: - Target (Windows) settings draft

enum HostSettingsSection: String, CaseIterable, Sendable { case defaults, customApproval, official }

/// Android `WindowsSettingsDraft`: one draft shared by the target settings pages. Each page saves
/// only its own section. Unknown host values (a newer approval mode, an unlisted limit) are kept
/// as they are.
struct HostSettingsDraft: Equatable, Sendable {
    struct Defaults: Equatable, Sendable { var modelId: String; var reasoningEffort: String?; var approvalMode: String }
    struct CustomApproval: Equatable, Sendable { var enabledPermissions: [String]; var commandPrefixes: [String] }
    struct Official: Equatable, Sendable {
        var modelReasoningSummary: String?
        var modelVerbosity: String?
        var serviceTier: String?
        var webSearchMode: String?
        var webSearchContextSize: String?
        var viewImageToolEnabled: Bool?
        var toolOutputTokenLimit: Int64?
        var projectDocMaxBytes: Int64?
        /// Android "快速模式": `serviceTier == "priority"`.
        var fastMode: Bool { serviceTier == "priority" }
    }
    var defaults: Defaults
    var customApproval: CustomApproval
    var official: Official?

    init(_ snapshot: HostSettingsSnapshot) {
        let raw = snapshot.raw
        defaults = Defaults(modelId: raw["defaults"]["modelId"].stringValue ?? "", reasoningEffort: raw["defaults"]["reasoningEffort"].stringValue,
                            approvalMode: raw["defaults"]["approvalMode"].stringValue ?? "")
        customApproval = CustomApproval(enabledPermissions: (raw["customApproval"]["enabledPermissions"].arrayValue ?? []).compactMap(\.stringValue),
                                        commandPrefixes: Self.normalizedPrefixes((raw["customApproval"]["commandPrefixes"].arrayValue ?? []).compactMap(\.stringValue)))
        let official = raw["official"]
        self.official = official.objectValue == nil ? nil : Official(
            modelReasoningSummary: official["modelReasoningSummary"].stringValue, modelVerbosity: official["modelVerbosity"].stringValue,
            serviceTier: official["serviceTier"].stringValue, webSearchMode: official["webSearchMode"].stringValue,
            webSearchContextSize: official["webSearchContextSize"].stringValue, viewImageToolEnabled: official["viewImageToolEnabled"].boolValue,
            toolOutputTokenLimit: official["toolOutputTokenLimit"].intValue, projectDocMaxBytes: official["projectDocMaxBytes"].intValue)
    }

    /// Android `normalizeWindowsCommandPrefixes`: trimmed, non-empty, first occurrence kept.
    static func normalizedPrefixes(_ prefixes: [String]) -> [String] {
        var seen = Set<String>()
        return prefixes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Android `selectModel`: the effort is kept when the model offers it, else the model default,
    /// else its first effort.
    mutating func selectModel(_ id: String, models: [ModelChoice]) {
        guard let model = models.first(where: { $0.id == id }) else { return }
        let effort = defaults.reasoningEffort.flatMap { model.efforts.contains($0) ? $0 : nil }
            ?? model.defaultEffort.flatMap { model.efforts.contains($0) ? $0 : nil } ?? model.efforts.first
        defaults.modelId = model.id; defaults.reasoningEffort = effort
    }
    mutating func selectReasoningEffort(_ effort: String?, models: [ModelChoice]) {
        guard let model = models.first(where: { $0.id == defaults.modelId }), effort.map(model.efforts.contains) ?? true else { return }
        defaults.reasoningEffort = effort
    }
    mutating func setPermission(_ id: String, enabled: Bool, available: [String]) {
        guard available.contains(id) else { return }
        var values = customApproval.enabledPermissions.filter { $0 != id }
        if enabled { values = customApproval.enabledPermissions.contains(id) ? customApproval.enabledPermissions : values + [id] }
        customApproval.enabledPermissions = values
    }
    mutating func addPrefix(_ prefix: String) {
        customApproval.commandPrefixes = Self.normalizedPrefixes(customApproval.commandPrefixes + [prefix])
    }
    mutating func replacePrefix(at index: Int, with prefix: String) {
        guard customApproval.commandPrefixes.indices.contains(index) else { return }
        var values = customApproval.commandPrefixes; values[index] = prefix
        customApproval.commandPrefixes = Self.normalizedPrefixes(values)
    }
    mutating func deletePrefix(at index: Int) {
        guard customApproval.commandPrefixes.indices.contains(index) else { return }
        customApproval.commandPrefixes.remove(at: index)
    }

    /// The fields of `section` that differ from the target, ready for
    /// `SettingsRepository.saveHost`; nil when the section is unchanged (Android `defaultsUpdate`,
    /// `customApprovalUpdate`, `officialUpdate`).
    func changes(_ section: HostSettingsSection, from snapshot: HostSettingsSnapshot) -> [String: JSONValue]? {
        let original = HostSettingsDraft(snapshot)
        var edits: [String: JSONValue] = [:]
        func string(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        func number(_ value: Int64?) -> JSONValue { value.map(JSONValue.int) ?? .null }
        switch section {
        case .defaults:
            if defaults.modelId != original.defaults.modelId { edits["modelId"] = .string(defaults.modelId) }
            if defaults.reasoningEffort != original.defaults.reasoningEffort { edits["reasoningEffort"] = string(defaults.reasoningEffort) }
            if defaults.approvalMode != original.defaults.approvalMode { edits["approvalMode"] = .string(defaults.approvalMode) }
        case .customApproval:
            if customApproval.enabledPermissions != original.customApproval.enabledPermissions {
                edits["enabledPermissions"] = .array(customApproval.enabledPermissions.map(JSONValue.string))
            }
            if customApproval.commandPrefixes != original.customApproval.commandPrefixes {
                edits["commandPrefixes"] = .array(customApproval.commandPrefixes.map(JSONValue.string))
            }
        case .official:
            guard let official, let before = original.official else { return nil }
            if official.modelReasoningSummary != before.modelReasoningSummary { edits["modelReasoningSummary"] = string(official.modelReasoningSummary) }
            if official.modelVerbosity != before.modelVerbosity { edits["modelVerbosity"] = string(official.modelVerbosity) }
            if official.serviceTier != before.serviceTier { edits["serviceTier"] = string(official.serviceTier) }
            if official.webSearchMode != before.webSearchMode { edits["webSearchMode"] = string(official.webSearchMode) }
            if official.webSearchContextSize != before.webSearchContextSize { edits["webSearchContextSize"] = string(official.webSearchContextSize) }
            if official.viewImageToolEnabled != before.viewImageToolEnabled { edits["viewImageToolEnabled"] = official.viewImageToolEnabled.map(JSONValue.bool) ?? .null }
            if official.toolOutputTokenLimit != before.toolOutputTokenLimit { edits["toolOutputTokenLimit"] = number(official.toolOutputTokenLimit) }
            if official.projectDocMaxBytes != before.projectDocMaxBytes { edits["projectDocMaxBytes"] = number(official.projectDocMaxBytes) }
        }
        return edits.isEmpty ? nil : edits
    }

    /// After the target was read again: sections without edits follow the target, edited ones keep
    /// the user's values.
    func rebased(from old: HostSettingsSnapshot, onto new: HostSettingsSnapshot) -> HostSettingsDraft {
        let before = HostSettingsDraft(old)
        var next = HostSettingsDraft(new)
        if defaults != before.defaults { next.defaults = defaults }
        if customApproval != before.customApproval { next.customApproval = customApproval }
        if official != before.official, next.official != nil { next.official = official }
        return next
    }

    /// After `section` was saved it shows what the target now has.
    mutating func reset(_ section: HostSettingsSection, to snapshot: HostSettingsSnapshot) {
        let saved = HostSettingsDraft(snapshot)
        switch section {
        case .defaults: defaults = saved.defaults
        case .customApproval: customApproval = saved.customApproval
        case .official: official = saved.official
        }
    }
}

// MARK: - Target settings state (Android `WindowsSettingsController`)

/// Loads, edits and saves the target's settings for the root page and its three sub-pages. Follows
/// the target across reconnects, keeping the draft.
@MainActor
final class HostSettingsModel {
    private(set) var availability: ContextAvailability!
    private(set) var repository: SettingsRepository
    private(set) var snapshot: HostSettingsSnapshot?
    private(set) var draft: HostSettingsDraft?
    private(set) var loading = false
    private(set) var saving = false
    private(set) var errorText: String?
    private var token: UInt64 = 0
    private var operation: Task<Void, Never>?
    private var automaticLoadAttempted = false
    private var observers: [UUID: @MainActor () -> Void] = [:]
    var connected: Bool { availability.current }
    var context: RemoteContext { availability.context }

    init(context: RemoteContext) {
        repository = SettingsRepository(gateway: context.gateway)
        availability = ContextAvailability(context: context) { [weak self] connected in self?.connectionChanged(connected) }
        availability.reconnected = { [weak self] next in self?.adopt(next) }
    }
    deinit { operation?.cancel() }

    func observe(_ callback: @escaping @MainActor () -> Void) -> UUID { let id = UUID(); observers[id] = callback; return id }
    func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func changed() { for callback in observers.values { callback() } }

    private func connectionChanged(_ connected: Bool) {
        if connected { loadIfNeeded() }
        changed()
    }
    /// The same target reconnected: read it again through the new connection. The draft is kept;
    /// a save that was running is decided by this read.
    private func adopt(_ next: RemoteContext) {
        repository = SettingsRepository(gateway: next.gateway)
        token &+= 1; operation?.cancel()
        loading = false; saving = false
        load()
    }
    /// Android `loadIfNeeded`: read once when the target can be used.
    func loadIfNeeded() {
        guard connected, !automaticLoadAttempted, snapshot == nil else { return }
        automaticLoadAttempted = true
        load()
    }
    func load() {
        guard connected, !loading, !saving else { return }
        token &+= 1
        let token = token, repository = repository
        loading = true; errorText = nil; changed()
        operation = Task { [weak self] in
            do {
                let result = try await repository.loadHost()
                guard let self, self.token == token else { return }
                if let old = self.snapshot, let draft = self.draft { self.draft = draft.rebased(from: old, onto: result) }
                else { self.draft = HostSettingsDraft(result) }
                self.snapshot = result
            } catch {
                guard let self, self.token == token else { return }
                self.errorText = "加载失败：" + RemoteErrorText.text(for: error)
            }
            self?.loading = false; self?.changed()
        }
    }
    /// Android `updateDraft`: not while loading or saving.
    func edit(_ transform: (inout HostSettingsDraft, HostSettingsSnapshot) -> Void) {
        guard !loading, !saving, let snapshot, var draft else {
            // A choice made while the settings reload or save is not applied; say so.
            if loading || saving { UIAccessibility.post(notification: .announcement, argument: "设置正在刷新或保存，请稍后再修改。") }
            return
        }
        transform(&draft, snapshot)
        self.draft = draft; errorText = nil
        changed()
    }
    func changes(_ section: HostSettingsSection) -> [String: JSONValue]? {
        guard let snapshot, let draft else { return nil }
        return draft.changes(section, from: snapshot)
    }
    /// Android shows the toolbar "保存" only for a changed section (`MyCodexApp` top bar). Unlike
    /// Android it stays, disabled, while the settings load or save, so VoiceOver focus on it is
    /// not lost when it is chosen.
    func showsSave(_ section: HostSettingsSection) -> Bool { changes(section) != nil }
    /// The shown "保存" works only while the target is connected and nothing is loading or saving
    /// (Android `enabled = canOperate`).
    func canSave(_ section: HostSettingsSection) -> Bool { connected && !loading && !saving && showsSave(section) }
    /// Android `discardDraft`: leaving a page without saving drops that page's unsaved edits, so
    /// they neither come back on the next visit nor get saved later by surprise. The other pages'
    /// edits stay. A save in progress is left alone; its result replaces the section anyway.
    func discardDraft(_ section: HostSettingsSection) {
        guard !saving, let snapshot, var draft else { return }
        let before = draft
        draft.reset(section, to: snapshot)
        guard draft != before else { return }
        self.draft = draft; errorText = nil
        changed()
    }
    func save(_ section: HostSettingsSection, saved: @escaping @MainActor () -> Void) {
        guard canSave(section), let edits = changes(section) else { return }
        token &+= 1
        let token = token, repository = repository
        saving = true; errorText = nil; changed()
        operation = Task { [weak self] in
            do {
                let result = try await repository.saveHost(changes: [section.rawValue: edits])
                guard let self, self.token == token else { return }
                if let old = self.snapshot, var draft = self.draft {
                    draft = draft.rebased(from: old, onto: result); draft.reset(section, to: result); self.draft = draft
                } else { self.draft = HostSettingsDraft(result) }
                self.snapshot = result; self.saving = false; self.changed()
                saved()
            } catch {
                guard let self, self.token == token else { return }
                self.saving = false
                self.errorText = "保存失败：" + RemoteErrorText.text(for: error)
                self.changed()
                UIAccessibility.post(notification: .announcement, argument: self.errorText)
            }
        }
    }
}

// MARK: - Shared page behaviour

/// A page of the target or session settings. It stays open across reconnects to the same target
/// (`ReconnectingPage`); the toolbar "保存" works only for a changed draft on a connected target.
@MainActor
class RemoteSettingsViewController: SettingsListController, ReconnectingPage {
    let saveButton = UIBarButtonItem(title: "保存", style: .done, target: nil, action: nil)
    override init(title: String) { super.init(title: title) }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad()
        saveButton.target = self; saveButton.action = #selector(saveTapped)
    }
    @objc func saveTapped() {}
    /// Android `TitledAlertDialog` with a single field, used for command prefixes.
    func askLine(title: String, label: String, initial: String, action: @escaping @MainActor (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        let confirm = UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
            guard let text = alert?.textFields?.first?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            action(text)
        }
        alert.addTextField { [weak confirm] field in
            field.text = initial; field.placeholder = label; field.accessibilityLabel = label
            field.autocapitalizationType = .none; field.autocorrectionType = .no; field.clearButtonMode = .whileEditing
            field.addAction(UIAction { [weak field] _ in
                confirm?.isEnabled = field?.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }, for: .editingChanged)
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(confirm)
        confirm.isEnabled = !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        present(alert, animated: true)
    }
}


// MARK: - Root page (Android `WindowsSettingsRootPage`)

/// "当前目标设置": the target summary under the heading "当前设备" and the three settings pages. The
/// shell opens it with `init(context:)`. Android puts the target name in the title
/// (`windowTitle("当前目标设置", …)`); iOS names it in the page instead, because a long name in the
/// navigation bar is cut off at large text sizes, while a row wraps.
@MainActor
final class HostSettingsViewController: RemoteSettingsViewController {
    let model: HostSettingsModel
    private var observer: UUID?
    private var focusRow: String?
    init(context: RemoteContext) {
        model = HostSettingsModel(context: context)
        super.init(title: "当前目标设置")
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit {
        if let observer { let model = model; Task { @MainActor in model.removeObserver(observer) } }
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        observer = model.observe { [weak self] in self?.repaint() }
        refreshControl = UIRefreshControl()
        refreshControl?.addAction(UIAction { [weak self] _ in self?.model.load(); self?.repaint() }, for: .valueChanged)
        model.loadIfNeeded()
        repaint()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.availability.follow(shell?.environment)
        model.loadIfNeeded()
        repaint()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Android returns focus to the row of the page that was just saved.
        if let row = focusRow { focusRow = nil; if let cell = cell(forRow: row) { UIAccessibility.post(notification: .layoutChanged, argument: cell) } }
    }
    func returnFocus(to row: String) { focusRow = row }
    private func repaint() {
        if !model.loading { refreshControl?.endRefreshing() }
        // The target's name is always the first row; its runtime follows once the settings load.
        var detail = ""
        if let scope = model.snapshot?.raw["scope"] {
            let runtime = scope["runtimeDisplayName"].stringValue ?? "主机环境"
            let source = scope["runtimeSource"].nonBlankString.map { "（\($0)）" } ?? ""
            detail = [runtime + source, scope["authenticationDisplayName"].nonBlankString].compactMap { $0 }.joined(separator: "\n")
        }
        var rows = [Row(id: "runtime", title: model.context.binding.displayName, detail: detail)]
        if !model.connected { rows.append(Row(id: "offline", title: "目标尚未连接", detail: "连接后可保存当前设备设置。")) }
        if model.loading { rows.append(Row(id: "loading", title: "正在加载当前设备设置。")) }
        if let error = model.errorText {
            rows.append(Row(id: "error", title: error))
            rows.append(Row(id: "reload", title: "重新加载", action: { [weak self] in self?.model.load() }, command: true, enabled: !model.loading && model.connected))
        }
        var sections = [Section(title: "当前设备", rows: rows)]
        if let raw = model.snapshot?.raw {
            let enabled = !model.loading && !model.saving
            let defaults = raw["defaults"], custom = raw["customApproval"]
            let official = raw["official"].objectValue != nil
            sections.append(Section(title: "", rows: [
                Row(id: "defaults", title: "默认模型与权限",
                    value: "\(defaults["modelId"].stringValue ?? "")，\(SettingsDisplay.approval(defaults["approvalMode"]))",
                    action: { [weak self] in self?.open(.defaults) }, enabled: enabled),
                Row(id: "customApproval", title: "自定义权限",
                    value: "\(custom["enabledPermissions"].arrayValue?.count ?? 0) 类权限，\(custom["commandPrefixes"].arrayValue?.count ?? 0) 条命令前缀",
                    action: { [weak self] in self?.open(.customApproval) }, enabled: enabled),
                Row(id: "official", title: "Codex 高级设置",
                    detail: official ? "" : "此电脑版本暂不支持远程高级设置，请更新电脑端。",
                    action: { [weak self] in self?.open(.official) }, enabled: enabled && official)]))
        }
        render(sections)
    }
    private func open(_ section: HostSettingsSection) {
        let page: HostSettingsSectionViewController
        switch section {
        case .defaults: page = HostDefaultsSettingsViewController(model: model)
        case .customApproval: page = HostCustomApprovalSettingsViewController(model: model)
        case .official: page = HostOfficialSettingsViewController(model: model)
        }
        page.saved = { [weak self] in self?.returnFocus(to: section.rawValue) }
        navigationController?.pushViewController(page, animated: true)
    }
}

/// One of the three target settings pages, sharing the root page's draft.
@MainActor
class HostSettingsSectionViewController: RemoteSettingsViewController {
    let model: HostSettingsModel
    let section: HostSettingsSection
    var saved: (@MainActor () -> Void)?
    private var observer: UUID?
    /// "保存" was chosen: when the save is done and "保存" goes away, VoiceOver moves to the page.
    private var focusAfterSave = false
    init(model: HostSettingsModel, section: HostSettingsSection, title: String) {
        self.model = model; self.section = section
        super.init(title: title)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit {
        if let observer { let model = model; Task { @MainActor in model.removeObserver(observer) } }
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        observer = model.observe { [weak self] in self?.repaint() }
        repaint()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.availability.follow(shell?.environment)
        repaint()
    }
    /// Android `DiscardDraftOnLeave`: going back drops this page's unsaved edits. A choice list
    /// pushed on top of the page is not leaving it.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent { model.discardDraft(section) }
    }
    /// Also when the page is taken off the stack without being shown last, for example by going
    /// back two pages at once from a choice list.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { model.discardDraft(section) }
    }
    override func saveTapped() {
        guard model.canSave(section) else { return }
        focusAfterSave = true
        model.save(section) { [weak self] in
            // Android returns to "当前目标设置" after a successful save.
            guard let self else { return }
            self.saved?()
            if let navigation = self.navigationController, navigation.viewControllers.contains(self),
               let index = navigation.viewControllers.firstIndex(of: self), index > 0 {
                navigation.popToViewController(navigation.viewControllers[index - 1], animated: true)
            }
        }
    }
    var editable: Bool { !model.loading && !model.saving }
    /// Android `SettingsPage`: progress and errors above the page's rows.
    func statusRows() -> [Row] {
        var rows: [Row] = []
        if !model.connected { rows.append(Row(id: "offline", title: "目标尚未连接", detail: "连接后可保存当前设备设置。")) }
        if model.loading || model.saving { rows.append(Row(id: "progress", title: model.saving ? "正在保存当前设备设置。" : "正在加载当前设备设置。")) }
        if let error = model.errorText { rows.append(Row(id: "error", title: error)) }
        return rows
    }
    func repaint() {
        // Android shows "保存" only when this page has something to save. While it saves it stays,
        // disabled; a failed save keeps it (the model announces the error).
        let shows = model.showsSave(section)
        let removed = !shows && navigationItem.rightBarButtonItem === saveButton
        if (navigationItem.rightBarButtonItem === saveButton) != shows { navigationItem.rightBarButtonItem = shows ? saveButton : nil }
        saveButton.isEnabled = model.canSave(section)
        // The target's name opens the page (the root page's "当前设备"), above progress and errors.
        let target = Row(id: "target", title: model.context.binding.displayName)
        var sections = [Section(title: "当前设备", rows: [target] + statusRows())]
        if let snapshot = model.snapshot, let draft = model.draft { sections += content(snapshot: snapshot, draft: draft) }
        render(sections)
        guard !model.saving else { return }
        // After a successful save "保存" is gone; VoiceOver moves to the page's first row instead
        // of being left on nothing (the page then returns to "当前目标设置").
        if focusAfterSave, removed, let first = sections.first?.rows.first, let cell = cell(forRow: first.id) {
            UIAccessibility.post(notification: .layoutChanged, argument: cell)
        }
        focusAfterSave = false
    }
    func content(snapshot: HostSettingsSnapshot, draft: HostSettingsDraft) -> [Section] { [] }
    func edit(_ transform: (inout HostSettingsDraft, HostSettingsSnapshot) -> Void) { model.edit(transform) }
}

/// Android `WindowsDefaultsSettingsPage`.
@MainActor
final class HostDefaultsSettingsViewController: HostSettingsSectionViewController {
    init(model: HostSettingsModel) { super.init(model: model, section: .defaults, title: "默认模型与权限") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func content(snapshot: HostSettingsSnapshot, draft: HostSettingsDraft) -> [Section] {
        let models = snapshot.models
        let model = models.first { $0.id == draft.defaults.modelId }
        return [Section(title: "默认模型与权限", rows: [
            Row(id: "model", title: "默认模型", value: model?.name ?? draft.defaults.modelId,
                action: { [weak self] in self?.chooseModel(models, current: draft.defaults.modelId) }, enabled: editable),
            Row(id: "reasoning", title: "推理强度", value: SettingsDisplay.defaultReasoningEffort(draft.defaults.reasoningEffort),
                action: { [weak self] in self?.chooseEffort(model, current: draft.defaults.reasoningEffort, models: models) },
                enabled: editable && model?.efforts.isEmpty == false),
            Row(id: "approval", title: "默认权限", value: SettingsDisplay.approval(.string(draft.defaults.approvalMode)),
                action: { [weak self] in self?.chooseApproval(current: draft.defaults.approvalMode) }, enabled: editable)])]
    }
    private func chooseModel(_ models: [ModelChoice], current: String) {
        choose(title: "选择默认模型", values: models.map { ($0.name, .string($0.id)) }, current: .string(current)) { [weak self] value in
            guard let id = value.stringValue else { return }
            self?.edit { draft, _ in draft.selectModel(id, models: models) }
        }
    }
    private func chooseEffort(_ model: ModelChoice?, current: String?, models: [ModelChoice]) {
        guard let model else { return }
        choose(title: "选择推理强度", values: model.efforts.map { (SettingsDisplay.defaultReasoningEffort($0), .string($0)) },
               current: current.map(JSONValue.string) ?? .null) { [weak self] value in
            self?.edit { draft, _ in draft.selectReasoningEffort(value.stringValue, models: models) }
        }
    }
    /// "完全访问" needs confirmation first (Android "启用完全访问").
    private func chooseApproval(current: String) {
        choose(title: "选择默认权限", values: SettingsDisplay.approvalChoices, current: .string(current),
               confirmation: { $0 == .string("full-access") ? ("启用完全访问", "完全访问允许 Codex 不经逐项确认执行操作。是否继续？") : nil }) { [weak self] value in
            guard let mode = value.stringValue else { return }
            self?.edit { draft, _ in draft.defaults.approvalMode = mode }
        }
    }
}

/// Android `WindowsCustomApprovalSettingsPage`.
@MainActor
final class HostCustomApprovalSettingsViewController: HostSettingsSectionViewController {
    init(model: HostSettingsModel) { super.init(model: model, section: .customApproval, title: "自定义权限") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func content(snapshot: HostSettingsSnapshot, draft: HostSettingsDraft) -> [Section] {
        let available = (snapshot.raw["customApproval"]["availablePermissions"].arrayValue ?? []).compactMap { option -> (String, String)? in
            guard let id = option["id"].stringValue else { return nil }
            return (id, option["displayName"].nonBlankString ?? id)
        }
        let ids = available.map(\.0)
        let permissions = available.enumerated().map { index, permission in
            return Row(id: "permission.\(index)", title: permission.1, enabled: editable,
                       switchOn: draft.customApproval.enabledPermissions.contains(permission.0), switched: { [weak self] on in
                self?.edit { draft, _ in draft.setPermission(permission.0, enabled: on, available: ids) }
            })
        }
        var prefixes = [Row(id: "prefix.add", title: "添加命令前缀", detail: "只匹配明确配置的命令开头",
                            action: { [weak self] in self?.editPrefix(at: nil, value: "") }, enabled: editable)]
        for (index, prefix) in draft.customApproval.commandPrefixes.enumerated() {
            prefixes.append(Row(id: "prefix.edit.\(index)", title: prefix,
                                action: { [weak self] in self?.editPrefix(at: index, value: prefix) }, enabled: editable))
            prefixes.append(Row(id: "prefix.delete.\(index)", title: "删除 " + prefix,
                                action: { [weak self] in self?.deletePrefix(at: index, value: prefix) }, enabled: editable))
        }
        return [Section(title: "权限类别", rows: permissions), Section(title: "命令前缀", rows: prefixes)]
    }
    private func editPrefix(at index: Int?, value: String) {
        askLine(title: value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "添加命令前缀" : "编辑命令前缀",
                label: "命令前缀", initial: value) { [weak self] text in
            self?.edit { draft, _ in
                if let index {
                    // A reload may have moved the list; edit only the prefix the user chose.
                    guard draft.customApproval.commandPrefixes[safe: index] == value else { return }
                    draft.replacePrefix(at: index, with: text)
                } else { draft.addPrefix(text) }
            }
        }
    }
    private func deletePrefix(at index: Int, value: String) {
        confirm(title: "删除命令前缀", message: "确定删除“\(value)”吗？") { [weak self] in
            self?.edit { draft, _ in
                guard draft.customApproval.commandPrefixes[safe: index] == value else { return }
                draft.deletePrefix(at: index)
            }
        }
    }
}

/// Android `WindowsOfficialSettingsPage`.
@MainActor
final class HostOfficialSettingsViewController: HostSettingsSectionViewController {
    init(model: HostSettingsModel) { super.init(model: model, section: .official, title: "Codex 高级设置") }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func content(snapshot: HostSettingsSnapshot, draft: HostSettingsDraft) -> [Section] {
        guard let official = draft.official else { return [] }
        return [
            Section(title: "输出与搜索", rows: [
                row("reasoning_summary", "推理摘要", SettingsDisplay.reasoningSummary(official.modelReasoningSummary)) { [weak self] in
                    self?.pick("推理摘要", footer: "控制支持模型是否返回推理摘要。", SettingsDisplay.reasoningSummaries, official.modelReasoningSummary, SettingsDisplay.reasoningSummary) { $0.modelReasoningSummary = $1 }
                },
                row("verbosity", "回答详细程度", SettingsDisplay.level(official.modelVerbosity)) { [weak self] in
                    self?.pick("回答详细程度", footer: "控制回答的详细程度；更高可能使用更多输出额度。", SettingsDisplay.verbosities, official.modelVerbosity, SettingsDisplay.level) { $0.modelVerbosity = $1 }
                },
                Row(id: "service_tier", title: "快速模式", detail: "启用后响应更快，但可能消耗双倍额度；关闭时跟随默认。",
                    enabled: editable, switchOn: official.fastMode, switched: { [weak self] on in self?.toggleFastMode(on) }),
                row("web_search", "网页搜索", SettingsDisplay.webSearch(official.webSearchMode)) { [weak self] in
                    self?.pick("网页搜索", footer: "控制 Codex 使用缓存、索引或实时网页搜索。", SettingsDisplay.webSearchModes, official.webSearchMode, SettingsDisplay.webSearch) { $0.webSearchMode = $1 }
                },
                row("search_context", "搜索上下文", SettingsDisplay.level(official.webSearchContextSize)) { [weak self] in
                    self?.pick("搜索上下文", footer: "更高可提高搜索召回，但会占用更多上下文。", SettingsDisplay.searchContextSizes, official.webSearchContextSize, SettingsDisplay.level) { $0.webSearchContextSize = $1 }
                },
                row("view_image", "查看图片", SettingsDisplay.boolean(official.viewImageToolEnabled)) { [weak self] in
                    self?.pick("查看图片", footer: "控制本地图片查看工具；跟随默认会保留 Codex 内置行为。", SettingsDisplay.viewImageValues, official.viewImageToolEnabled, SettingsDisplay.boolean) { $0.viewImageToolEnabled = $1 }
                }]),
            Section(title: "工具与限制", rows: [
                row("tool_output", "工具输出限制", SettingsDisplay.toolOutputLimit(official.toolOutputTokenLimit)) { [weak self] in
                    self?.pick("工具输出限制", footer: "限制保留在上下文中的工具输出；过低可能截断日志或差异。", SettingsDisplay.toolOutputLimits, official.toolOutputTokenLimit, SettingsDisplay.toolOutputLimit) { $0.toolOutputTokenLimit = $1 }
                },
                row("project_docs", "项目文档限制", SettingsDisplay.projectDocLimit(official.projectDocMaxBytes)) { [weak self] in
                    self?.pick("项目文档限制", footer: "限制加载的项目说明；过低可能遗漏重要指令。", SettingsDisplay.projectDocLimits, official.projectDocMaxBytes, SettingsDisplay.projectDocLimit) { $0.projectDocMaxBytes = $1 }
                }])]
    }
    /// "名称 …… 值"; the setting's explanation is on its choice page.
    private func row(_ id: String, _ title: String, _ value: String, action: @escaping @MainActor () -> Void) -> Row {
        Row(id: "official." + id, title: title, value: value, action: action, enabled: editable)
    }
    /// Android `OptionalStringDialog` / `LongChoiceDialog`: the values in Android's order with
    /// their display names, "跟随默认" first.
    private func pick<Value: Equatable>(_ title: String, footer: String, _ values: [Value?], _ current: Value?, _ display: (Value?) -> String,
                                        apply: @escaping @MainActor (inout HostSettingsDraft.Official, Value?) -> Void) {
        let choices = values.enumerated().map { index, value in (display(value), JSONValue.int(Int64(index))) }
        let selected = values.firstIndex { $0 == current }.map { JSONValue.int(Int64($0)) } ?? .null
        choose(title: title, values: choices, current: selected, footer: footer) { [weak self] picked in
            guard let index = picked.intValue.map(Int.init), values.indices.contains(index) else { return }
            let value = values[index]
            self?.edit { draft, _ in
                guard var official = draft.official else { return }
                apply(&official, value); draft.official = official
            }
        }
    }
    /// Android `FastModeSwitchRow`: turning it on asks first ("启用快速模式"); "取消" turns the
    /// switch back off.
    private func toggleFastMode(_ on: Bool) {
        guard on else { edit { draft, _ in draft.official?.serviceTier = nil }; return }
        confirm(title: "启用快速模式", message: "快速模式可能消耗双倍额度。是否启用？",
                cancelled: { [weak self] in self?.showSwitchState(ofRow: "service_tier") }) { [weak self] in
            self?.edit { draft, _ in draft.official?.serviceTier = "priority" }
            // A change refused while the settings reload or save leaves the switch off.
            self?.showSwitchState(ofRow: "service_tier")
        }
    }
}

// MARK: - Session settings (Android `CodingSessionSettingsPage`)

/// The current session's state: what the host has and what is chosen on this page.
struct SessionSettingsSelection: Equatable, Sendable {
    var modelId: String?
    var reasoningEffort: String?
    var approvalMode: String?
    init(modelId: String?, reasoningEffort: String?, approvalMode: String?) {
        self.modelId = modelId; self.reasoningEffort = reasoningEffort; self.approvalMode = approvalMode
    }
    init(_ snapshot: SessionSettingsSnapshot) {
        modelId = snapshot.raw["modelId"].nonBlankString
        reasoningEffort = snapshot.raw["reasoningEffort"].nonBlankString
        approvalMode = snapshot.raw["approvalMode"].nonBlankString
    }
    /// Following the default model also follows its reasoning effort (Android clears both).
    mutating func followDefaultModel() { modelId = nil; reasoningEffort = nil }
    /// Android: the effort is kept when the model offers it, else the model default, else its first.
    mutating func select(_ model: ModelChoice) {
        modelId = model.id
        reasoningEffort = reasoningEffort.flatMap { model.efforts.contains($0) ? $0 : nil }
            ?? model.defaultEffort.flatMap { model.efforts.contains($0) ? $0 : nil } ?? model.efforts.first
    }
    /// Android sends all three model fields, `null` meaning "跟随默认".
    var changes: [String: JSONValue] {
        ["modelId": modelId.map(JSONValue.string) ?? .null, "reasoningEffort": reasoningEffort.map(JSONValue.string) ?? .null,
         "approvalMode": approvalMode.map(JSONValue.string) ?? .null]
    }
}

/// "模型与权限 · <会话标题>": model, reasoning effort and permission for this session only. Saving
/// returns to the chat.
@MainActor
final class SessionSettingsViewController: RemoteSettingsViewController {
    private let mode: RemoteMode
    private let sessionID: String
    private let sessionTitle: String?
    private var repository: SettingsRepository
    private let initialContext: RemoteContext
    private lazy var availability: ContextAvailability = {
        let availability = ContextAvailability(context: initialContext) { [weak self] connected in
            guard let self else { return }
            // Android loads once when the target can be used and keeps a loaded page.
            if connected, self.snapshot == nil { self.reload() } else { self.repaint() }
        }
        availability.reconnected = { [weak self] next in self?.adopt(next) }
        return availability
    }()
    private var snapshot: SessionSettingsSnapshot?
    private var selection: SessionSettingsSelection?
    private var loading = false
    private var saving = false
    private var loadError: String?
    private var statusText: String?
    private var token: UInt64 = 0
    /// Explicit connection check; by default the environment's current context decides.
    var isCurrent: (@MainActor () -> Bool)? { didSet { availability.isCurrent = isCurrent } }
    private var connected: Bool { availability.current }

    /// Android "模型与权限 · <会话标题>"; iOS shows the session title in the page's first row, so a
    /// long title is not cut off in the navigation bar.
    init(context: RemoteContext, mode: RemoteMode, sessionID: String, sessionTitle: String? = nil) {
        self.mode = mode; self.sessionID = sessionID; self.sessionTitle = sessionTitle
        initialContext = context; repository = SettingsRepository(gateway: context.gateway)
        super.init(title: "模型与权限")
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = saveButton
        refreshControl = UIRefreshControl()
        refreshControl?.addAction(UIAction { [weak self] _ in self?.reload() }, for: .valueChanged)
        if connected { reload() } else { repaint() }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        availability.follow(shell?.environment)
    }
    private var dirty: Bool {
        guard let snapshot, let selection else { return false }
        return selection != SessionSettingsSelection(snapshot)
    }
    /// The same target reconnected: read the session again, keeping a changed choice.
    private func adopt(_ next: RemoteContext) {
        repository = SettingsRepository(gateway: next.gateway)
        token &+= 1; loading = false; saving = false
        reload()
    }
    private func reload() {
        guard !loading, !saving, connected else { refreshControl?.endRefreshing(); repaint(); return }
        token &+= 1
        let token = token, repository = repository, mode = mode, sessionID = sessionID
        loading = true; loadError = nil; repaint()
        operation = Task { [weak self] in
            do {
                let result = try await repository.loadSession(mode: mode, sessionID: sessionID)
                guard let self, self.token == token else { return }
                if let old = self.snapshot, let selection = self.selection, selection != SessionSettingsSelection(old) {
                    self.selection = selection
                } else { self.selection = SessionSettingsSelection(result) }
                self.snapshot = result
            } catch {
                guard let self, self.token == token else { return }
                self.loadError = "会话设置加载失败：" + RemoteErrorText.text(for: error)
            }
            self?.loading = false; self?.refreshControl?.endRefreshing(); self?.repaint()
        }
    }
    override func saveTapped() {
        guard connected, dirty, !loading, !saving, let selection else { return }
        token &+= 1
        let token = token, repository = repository, mode = mode, sessionID = sessionID
        saving = true; statusText = nil; repaint()
        operation = Task { [weak self] in
            do {
                let result = try await repository.saveSession(mode: mode, sessionID: sessionID, changes: selection.changes)
                guard let self, self.token == token else { return }
                self.snapshot = result; self.selection = SessionSettingsSelection(result); self.saving = false; self.repaint()
                // Android returns to the chat after saving.
                if self.navigationController?.topViewController === self { self.navigationController?.popViewController(animated: true) }
            } catch {
                guard let self, self.token == token else { return }
                self.saving = false
                self.statusText = "会话设置保存失败：" + RemoteErrorText.text(for: error)
                self.repaint()
                UIAccessibility.post(notification: .announcement, argument: self.statusText)
            }
        }
    }
    private func choose(_ change: (inout SessionSettingsSelection) -> Void) {
        guard !saving, var selection else { return }
        change(&selection)
        self.selection = selection
        repaint()
    }
    private func repaint() {
        saveButton.isEnabled = dirty && connected && !loading && !saving
        var top = [Row(id: "scope", title: sessionTitle?.nilIfEmpty ?? "当前会话", detail: "仅对当前会话生效")]
        if !connected { top.append(Row(id: "offline", title: "目标尚未连接", detail: "连接后可保存会话设置。")) }
        else if loading { top.append(Row(id: "loading", title: "正在加载会话设置。")) }
        else if let loadError { top.append(Row(id: "error", title: loadError)) }
        else if let statusText { top.append(Row(id: "status", title: statusText)) }
        else if snapshot == nil { top.append(Row(id: "empty", title: "会话设置尚未返回。")) }
        var sections = [Section(title: "", rows: top)]
        guard let snapshot, let selection else { render(sections); return }
        let raw = snapshot.raw, enabled = !saving
        var models = [Row(id: "model.default", title: "跟随默认", value: raw["defaultModelId"].nonBlankString ?? "未返回",
                          action: { [weak self] in self?.choose { $0.followDefaultModel() } }, enabled: enabled, selected: selection.modelId == nil)]
        for (index, model) in snapshot.models.enumerated() {
            models.append(Row(id: "model.\(index)", title: model.name, action: { [weak self] in self?.choose { $0.select(model) } },
                              enabled: enabled, selected: selection.modelId == model.id))
        }
        sections.append(Section(title: "模型", rows: models))
        let selectedModel = snapshot.models.first { $0.id == selection.modelId }
        var efforts: [Row]
        if selection.modelId == nil {
            // A model that follows the default also follows its reasoning effort.
            efforts = [Row(id: "effort.default", title: "跟随默认", value: SettingsDisplay.reasoningEffort(raw["defaultReasoningEffort"].nonBlankString),
                           action: { [weak self] in self?.choose { $0.reasoningEffort = nil } }, enabled: enabled, selected: true)]
        } else if let selectedModel, !selectedModel.efforts.isEmpty {
            efforts = [Row(id: "effort.model", title: "跟随模型默认", value: SettingsDisplay.reasoningEffort(selectedModel.defaultEffort),
                           action: { [weak self] in self?.choose { $0.reasoningEffort = nil } }, enabled: enabled, selected: selection.reasoningEffort == nil)]
            for (index, effort) in selectedModel.efforts.enumerated() {
                efforts.append(Row(id: "effort.\(index)", title: SettingsDisplay.reasoningEffort(effort),
                                   action: { [weak self] in self?.choose { $0.reasoningEffort = effort } }, enabled: enabled,
                                   selected: selection.reasoningEffort == effort))
            }
        } else {
            efforts = [Row(id: "effort.unsupported", title: "推理强度", detail: "当前模型不支持单独设置推理强度。")]
        }
        sections.append(Section(title: "推理强度", rows: efforts))
        var approvals = [Row(id: "approval.default", title: "跟随默认",
                             value: SettingsDisplay.approval(raw["defaultApprovalMode"].nonBlankString) ?? "未返回",
                             action: { [weak self] in self?.choose { $0.approvalMode = nil } }, enabled: enabled, selected: selection.approvalMode == nil)]
        for (title, value) in SettingsDisplay.approvalChoices {
            guard let wire = value.stringValue else { continue }
            approvals.append(Row(id: "approval." + wire, title: title, action: { [weak self] in self?.choose { $0.approvalMode = wire } },
                                 enabled: enabled, selected: selection.approvalMode == wire))
        }
        sections.append(Section(title: "权限", rows: approvals))
        render(sections)
    }
}
