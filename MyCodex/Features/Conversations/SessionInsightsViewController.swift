import UIKit

/// Android `SessionInsightsDialog`: "统计" or "目标" of one session, opened from its row. The goal
/// page sets a goal and starts it ("设置并开始"), replaces or clears it after a confirmation, and
/// after an unconfirmed result offers only "核实上次操作", which repeats the same command with
/// the same operation ID.
@MainActor
final class SessionInsightsViewController: UIViewController, UITextViewDelegate {
    private let session: Conversation
    private let goals: Bool
    /// The list's current repository, which follows reconnects of the same target.
    private let repository: @MainActor () -> SessionInsightsRepository
    var onClose: (@MainActor () -> Void)?
    var onStarted: (@MainActor () -> Void)?

    private var data: SessionInsights?
    private var busy = true
    private var unresolved: RemoteCommand?
    private var task: Task<Void, Never>?

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let statusLabel = AccountUI.statusLabel(identifier: "insights.status")
    private let linesStack = UIStackView()
    private let notes = NativeUI.label()
    private let objective = ObjectiveTextView()
    private let objectiveCaption = NativeUI.label("目标内容", style: .subheadline)
    private let budget = AccountUI.textField(identifier: "insights.budget")
    private lazy var budgetGroup = AccountUI.labelled("Token 预算（万，可选）", budget)
    private let budgetHint = NativeUI.label("留空表示不指定预算。例如 5 表示 5 万 Token，0.5 表示 5000 Token。", style: .footnote)
    private lazy var setButton = AccountUI.button("设置并开始", style: .primary, identifier: "insights.set") { [weak self] in self?.set() }
    private lazy var clearButton = AccountUI.button("清除目标", style: .destructive, identifier: "insights.clear") { [weak self] in self?.askClear() }
    private lazy var retryButton = AccountUI.button("核实上次操作", identifier: "insights.retry") { [weak self] in
        guard let command = self?.unresolved else { return }
        // The same request and operation IDs: Windows answers a repeated operation with the first
        // request's cached result, which only matches the original request ID.
        self?.execute(command)
    }
    private lazy var refreshButton = AccountUI.button("刷新", identifier: "insights.refresh") { [weak self] in self?.load() }

    init(session: Conversation, goals: Bool, repository: @escaping @MainActor () -> SessionInsightsRepository) {
        self.session = session; self.goals = goals; self.repository = repository
        super.init(nibName: nil, bundle: nil)
        title = goals ? "目标" : "统计"
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    deinit { task?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in self?.close() })
        navigationItem.leftBarButtonItem?.accessibilityIdentifier = "insights.close"
        let heading = NativeUI.label(session.title, style: .headline)
        heading.accessibilityTraits.insert(.header)
        linesStack.axis = .vertical; linesStack.spacing = 8
        notes.textColor = AppColors.mutedText
        objectiveCaption.textColor = AppColors.mutedText; objectiveCaption.isAccessibilityElement = false
        objective.font = .preferredFont(forTextStyle: .body); objective.adjustsFontForContentSizeCategory = true
        objective.isScrollEnabled = false; objective.delegate = self
        objective.layer.cornerRadius = 8; objective.layer.borderWidth = 1; objective.layer.borderColor = UIColor.separator.cgColor
        objective.backgroundColor = .secondarySystemGroupedBackground
        objective.accessibilityLabel = "目标内容"; objective.accessibilityIdentifier = "insights.objective"
        objective.heightAnchor.constraint(greaterThanOrEqualToConstant: 88).isActive = true
        // Not .decimalPad: some regions offer only "," there, and the budget needs "." (Android has no limit).
        budget.keyboardType = .numbersAndPunctuation
        budget.addAction(UIAction { [weak self] _ in
            guard let self, let text = self.budget.text, text.utf16.count > 32 else { return }
            self.budget.text = String(text.utf16.prefix(32)) ?? ""
        }, for: .editingChanged)
        budgetHint.textColor = AppColors.mutedText
        let objectiveGroup = UIStackView(arrangedSubviews: [objectiveCaption, objective]); objectiveGroup.axis = .vertical; objectiveGroup.spacing = 6
        for item in [heading, statusLabel, linesStack, notes, objectiveGroup, budgetGroup, budgetHint, setButton, clearButton, retryButton, refreshButton] {
            stack.addArrangedSubview(item)
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.objective.layer.borderColor = UIColor.separator.resolvedColor(with: self.traitCollection).cgColor
        }
        AccountUI.install(scroll, stack: stack, in: view)
        render()
        load()
    }


    /// Android caps the objective at 4000 characters while typing.
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        (textView.text as NSString).replacingCharacters(in: range, with: text).utf16.count <= 4000
    }

    private func setStatus(_ text: String) {
        statusLabel.text = text; statusLabel.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func render() {
        guard isViewLoaded else { return }
        // Android: no dismissing while a request runs.
        navigationItem.leftBarButtonItem?.isEnabled = !busy
        isModalInPresentation = busy
        let shown = data.map { goals ? SessionInsights.goalLines($0.goal) : $0.lines } ?? []
        let current = linesStack.arrangedSubviews.compactMap { ($0 as? UILabel)?.text }
        if current != shown {
            linesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for line in shown { linesStack.addArrangedSubview(NativeUI.label(line)) }
        }
        let editing = goals && data?.goalSupported == true
        var note: String?
        if goals, let data {
            if !data.goalSupported { note = "电脑当前运行时不支持目标模式。" }
            else if !data.canManageGoal { note = "会话正在执行或压缩，请停止后再修改目标。" }
        }
        notes.text = note; notes.isHidden = note == nil
        let fieldsEnabled = !busy && unresolved == nil
        let canChange = fieldsEnabled && data?.canManageGoal == true
        for view in [objective.superview, budgetGroup, budgetHint, setButton] { view?.isHidden = !editing }
        objective.isEditable = fieldsEnabled; objective.textColor = fieldsEnabled ? .label : .secondaryLabel
        budget.isEnabled = fieldsEnabled
        setButton.isEnabled = canChange
        clearButton.isHidden = !editing || data?.goal == nil
        clearButton.isEnabled = canChange
        retryButton.isHidden = unresolved == nil
        retryButton.isEnabled = !busy
        refreshButton.isEnabled = !busy
    }

    private func load() {
        busy = true; setStatus("正在读取。"); render()
        let repository = repository(), id = session.id, goals = goals
        task = Task { [weak self] in
            let result = await repository.load(session: id, goal: goals)
            guard let self, !Task.isCancelled else { return }
            self.busy = false
            if let data = result.data {
                if self.data == nil {
                    self.objective.text = data.goal?.objective ?? ""
                    self.budget.text = SessionInsights.formatBudget(data.goal?.tokenBudget)
                }
                self.data = data
                self.setStatus(self.unresolved == nil ? "已刷新。" : "已读取当前目标；请核实上次操作以确认是否已启动。")
            } else {
                self.setStatus(SessionInsightsRepository.errorText(result.error))
            }
            self.render()
        }
    }

    private func set() {
        guard let data else { return }
        let text = objective.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (6...4000).contains(text.utf16.count) else { setStatus("目标需为 6 至 4000 个字符"); return }
        let tokens: Int64?
        do { tokens = try SessionInsights.parseBudget(budget.text ?? "") } catch { setStatus(error.message); return }
        let command = repository().mutation(session: session.id, version: data.goalVersion, clear: false, objective: text, budget: tokens)
        guard data.goal != nil else { execute(command); return }
        confirm(title: "替换目标", message: "这条会话已有目标。替换后将立即开始执行新目标。", action: "替换并开始", command: command)
    }

    private func askClear() {
        guard let data else { return }
        confirm(title: "清除目标", message: "清除这条会话的目标？", action: "清除",
                command: repository().mutation(session: session.id, version: data.goalVersion, clear: true))
    }

    private func confirm(title: String, message: String, action: String, command: RemoteCommand) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .default) { [weak self] _ in self?.execute(command) })
        present(alert, animated: true)
    }

    private func execute(_ command: RemoteCommand) {
        busy = true
        setStatus(command.type.hasSuffix(".clear") ? "正在清除目标。" : "正在设置目标并开始执行。")
        render()
        // The same command keeps its operation ID, so a retry cannot start the goal twice.
        let repository = repository()
        task = Task { [weak self] in
            let result = await repository.execute(command)
            guard let self, !Task.isCancelled else { return }
            self.busy = false
            if let error = result.error {
                self.unresolved = ["request_timeout", "unavailable"].contains(error) ? command : nil
                self.setStatus(SessionInsightsRepository.errorText(error))
            } else {
                self.unresolved = nil
                self.data = result.data
                if result.started { self.render(); self.onStarted?(); return }
                if result.goalSaved { self.setStatus("目标已设置，但未确认启动。请进入会话检查执行状态。") }
                else if result.cleared { self.objective.text = ""; self.budget.text = ""; self.setStatus("目标已清除。") }
                else { self.setStatus("操作结果尚未确认，请刷新查看。") }
            }
            self.render()
        }
    }

    private func close() {
        guard !busy else { return }
        onClose?()
    }
}

/// A read-only text view is not spoken as dimmed by itself. The trait is added to the system's
/// live traits (which include the editing state), never stored over them.
private final class ObjectiveTextView: UITextView {
    override var accessibilityTraits: UIAccessibilityTraits {
        get { isEditable ? super.accessibilityTraits : super.accessibilityTraits.union(.notEnabled) }
        set { super.accessibilityTraits = newValue }
    }
}
