import UIKit

extension UIViewController {
    /// Android's "新建会话" dialog: a "标题" field prefilled with `initial` (a title kept from an
    /// interrupted dialog wins), "确定" only for a non-blank title while `canConfirm` allows it, and
    /// "取消" discarding the title.
    func askSavedTitle(_ title: String, initial: String = "", key: DraftKey, drafts: DraftStore,
                       canConfirm: @escaping @MainActor () -> Bool = { true },
                       presented: (@MainActor (UIAlertController) -> Void)? = nil,
                       action: @escaping @MainActor (DraftTitle) -> Void) {
        Task { [weak self] in
            do {
                let saved = try await SavedTitlePrompt.load(key: key, drafts: drafts)
                guard let self, self.viewIfLoaded?.window != nil, self.presentedViewController == nil, self.isTopPage else { return }
                let prompt = SavedTitlePrompt(owner: self, key: key, drafts: drafts, canConfirm: canConfirm, action: action)
                let alert = prompt.alert(title: title, initial: saved.isEmpty ? initial : saved)
                self.present(alert, animated: true)
                if alert.presentingViewController != nil { presented?(alert) }
            } catch { self?.showError(error) }
        }
    }

    /// This page, or the page embedding it, is the top of its navigation stack.
    fileprivate var isTopPage: Bool {
        guard let navigation = navigationController else { return true }
        var page: UIViewController = self
        while let parent = page.parent, parent !== navigation { page = parent }
        return navigation.topViewController === page
    }
}

@MainActor
private final class SavedTitlePrompt {
    private struct WriteKey: Hashable { let store: ObjectIdentifier; let draft: DraftKey }
    private struct Write { let id: UUID; let task: Task<DraftTitle, Error> }
    private static var pending: [WriteKey: Write] = [:]
    private weak var owner: UIViewController?
    private weak var presented: UIAlertController?
    private weak var confirmAction: UIAlertAction?
    private let key: DraftKey
    private let drafts: DraftStore
    private let canConfirm: @MainActor () -> Bool
    private let action: @MainActor (DraftTitle) -> Void
    private var save: Task<DraftTitle, Error>?
    init(owner: UIViewController, key: DraftKey, drafts: DraftStore, canConfirm: @escaping @MainActor () -> Bool,
         action: @escaping @MainActor (DraftTitle) -> Void) {
        self.owner = owner; self.key = key; self.drafts = drafts; self.canConfirm = canConfirm; self.action = action
    }
    static func load(key: DraftKey, drafts: DraftStore) async throws -> String {
        let scope = WriteKey(store: ObjectIdentifier(drafts), draft: key)
        // A just-dismissed prompt can still have queued edits behind an earlier disk write.
        // Reopening the same key must wait for the latest one, not read between them.
        if let write = pending[scope] { _ = try await write.task.value }
        return try await drafts.loadTitle(key)
    }
    func alert(title: String, initial: String) -> UIAlertController {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        presented = alert
        alert.addTextField { field in
            field.text = initial; field.clearButtonMode = .whileEditing; field.autocorrectionType = .no
            field.placeholder = "标题"; field.accessibilityLabel = "标题"
            field.addAction(UIAction { [self, weak field] _ in
                persist(field?.text ?? ""); updateConfirm(field?.text)
            }, for: .editingChanged)
        }
        // Android clears the title when the dialog is cancelled.
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [self] _ in
            persist("")
            Task {
                do { _ = try await save?.value }
                catch { owner?.showMessage(title: "名称未保存", message: error.localizedDescription) }
            }
        })
        let confirm = UIAlertAction(title: "确定", style: .default) { [self, weak alert] _ in
            guard canConfirm(), let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            persist(text)
            Task {
                do { if let submitted = try await save?.value { action(submitted) } }
                catch { owner?.showMessage(title: "名称未保存，操作尚未提交", message: error.localizedDescription) }
            }
        }
        alert.addAction(confirm)
        alert.preferredAction = confirm
        confirmAction = confirm
        updateConfirm(initial)
        return alert
    }
    private func updateConfirm(_ text: String?) {
        confirmAction?.isEnabled = canConfirm() && text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }
    private func persist(_ text: String) {
        let drafts = drafts, key = key
        let scope = WriteKey(store: ObjectIdentifier(drafts), draft: key), id = UUID()
        let previous = Self.pending[scope]?.task
        let task = Task { [weak self] in
            _ = try? await previous?.value
            defer { if Self.pending[scope]?.id == id { Self.pending.removeValue(forKey: scope) } }
            do {
                let saved = try await drafts.saveTitle(text, key: key)
                self?.presented?.message = nil
                return saved
            }
            catch { self?.presented?.message = "名称未保存：" + error.localizedDescription; throw error }
        }
        save = task; Self.pending[scope] = Write(id: id, task: task)
    }
}
