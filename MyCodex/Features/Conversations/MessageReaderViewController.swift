import UIKit

/// Android `CodingCompleteMessagePage` ("完整消息"): the message as plain text, each part read added
/// after the ones before it, a status line, "加载下一部分" and "保存完整消息". It reads the first part
/// automatically and, for host previews, works only while the target is connected.
///
/// Long text is shown in reading pages of at most 8 KiB with one row of 上一页/下一页, shown only when
/// there is more than one page. The text can be selected and copied; the
/// selection menu and VoiceOver also offer 复制本页 and, once the whole message is loaded, 复制全文.
@MainActor
final class MessageReaderViewController: UIViewController, UITextViewDelegate, UIDocumentPickerDelegate, ReconnectingPage {
    private enum Load: Equatable {
        /// The part after the loaded ones; `show` opens its first page.
        case next(show: Bool)
        /// The part before the loaded ones, dropped earlier to stay within the reading budget.
        case previous
    }
    private var reader: MessageContentReader
    private let isCurrent: @MainActor () -> Bool
    /// The chat's current connection. After a reconnect to the same target the next part is read
    /// through it, so the page stays open (`ReconnectingPage`).
    var currentRepository: (@MainActor () -> ConversationRepository)?
    /// Android `onContentChanged`: the host says the message changed after it was listed. The owner
    /// refreshes the conversation and hands the new version to `restart(reader:requiresConnection:)`.
    /// Without it the page asks to reload instead of promising the latest content.
    var contentChanged: (@MainActor () -> Void)?
    private var requiresConnection: Bool
    private var pages = MessageReaderPages()
    /// Maximum text kept for reading. Tests use a smaller limit.
    var textBudget: Int {
        get { pages.budget }
        set { pages.budget = newValue }
    }
    private var loading = false
    private var saving = false
    private var statusText: String?
    private var offlineAnnounced = false
    private var wasConnected = false
    private var task: Task<Void, Never>?
    private var running: Load?
    /// A part whose reading was cancelled by leaving the page (tab switch, interrupted swipe back);
    /// it is read again on return.
    private var resumed: Load?
    private var exportDirectory: URL?
    private let textView = UITextView()
    private let status = NativeUI.label(style: .footnote)
    private let pagingRow = UIStackView()
    private var previousButton: UIButton!
    private var nextButton: UIButton!
    private var loadButton: UIButton!
    private var saveButton: UIButton!

    init(reader: MessageContentReader, title: String = "完整消息", requiresConnection: Bool = true,
         isCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.reader = reader; self.isCurrent = isCurrent; self.requiresConnection = requiresConnection
        super.init(nibName: nil, bundle: nil); self.title = title
    }
    required init?(coder: NSCoder) { fatalError("Use init(reader:title:)") }
    deinit { if let exportDirectory { try? FileManager.default.removeItem(at: exportDirectory) } }
    private var connected: Bool { !requiresConnection || isCurrent() }
    private var bodyFont: UIFont { .preferredFont(forTextStyle: .body, compatibleWith: traitCollection) }

    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .systemBackground
        textView.isEditable = false; textView.isSelectable = true
        textView.font = bodyFont; textView.adjustsFontForContentSizeCategory = true
        textView.accessibilityIdentifier = "message.fullContent"; textView.delegate = self
        textView.setContentHuggingPriority(.defaultLow - 1, for: .vertical)
        textView.setContentCompressionResistancePriority(.defaultLow - 1, for: .vertical)
        previousButton = NativeUI.button("上一页") { [weak self] in self?.showPreviousPage() }
        nextButton = NativeUI.button("下一页") { [weak self] in self?.showNextPage() }
        previousButton.accessibilityIdentifier = "message.previousPage"; nextButton.accessibilityIdentifier = "message.nextPage"
        pagingRow.addArrangedSubview(previousButton); pagingRow.addArrangedSubview(nextButton)
        pagingRow.distribution = .fillEqually; pagingRow.spacing = 8
        loadButton = NativeUI.button("重新加载正文") { [weak self] in self?.loadMore() }
        loadButton.accessibilityIdentifier = "message.loadNext"
        saveButton = NativeUI.button("保存完整消息") { [weak self] in self?.saveFullMessage() }
        saveButton.accessibilityIdentifier = "message.save"
        status.accessibilityTraits.insert(.updatesFrequently); status.accessibilityIdentifier = "message.status"
        status.textColor = AppColors.mutedText
        // Android order: the text, the connection and status lines, then the two actions.
        let stack = UIStackView(arrangedSubviews: [textView, pagingRow, status, loadButton, saveButton])
        stack.axis = .vertical; stack.spacing = 8; stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor)])
        updateRowAxis()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self], target: self, action: #selector(fontChanged))
        NotificationCenter.default.addObserver(self, selector: #selector(connectionChanged), name: .environmentChanged, object: nil)
        wasConnected = connected
        if connected { load(.next(show: true)) } else { updateStatus() }
    }
    /// Android reads the first part once the target can be used again; later parts stay on demand.
    @objc private func connectionChanged() {
        let now = connected
        defer { wasConnected = now }
        if now, !wasConnected, pages.isEmpty, task == nil { load(.next(show: true)) } else { updateStatus() }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard task == nil, let load = resumed, connected else { return }
        resumed = nil
        self.load(load)
    }
    override func viewWillDisappear(_ animated: Bool) {
        if task != nil {
            task?.cancel(); task = nil
            resumed = running; running = nil; loading = false
        }
        if isViewLoaded { updateStatus() }
        super.viewWillDisappear(animated)
    }

    /// Starts reading a newer version of the message from its first part (Android restarts when
    /// the message's content version changes).
    /// The conversation could not produce a newer version of the changed message.
    func contentChangeUnresolved() {
        setStatus("加载失败：" + RemoteErrorText.text("message_content_changed"))
    }

    func restart(reader: MessageContentReader, requiresConnection: Bool) {
        task?.cancel(); task = nil; running = nil; resumed = nil; loading = false
        self.reader = reader; self.requiresConnection = requiresConnection
        pages.reset(); statusText = nil
        guard isViewLoaded else { return }
        render()
        if connected { load(.next(show: true)) }
    }

    // MARK: Reading

    private func showPreviousPage() {
        guard !loading else { return }
        if pages.turn(by: -1) { render() } else if pages.previousPart != nil { load(.previous) }
    }
    private func showNextPage() {
        guard !loading else { return }
        if pages.turn(by: 1) { render() } else if !pages.isEmpty, !pages.complete { load(.next(show: true)) }
    }
    /// Android "加载下一部分" adds the next part below the text; the page being read stays.
    /// Before anything was read it is "重新加载正文".
    private func loadMore() { load(.next(show: pages.isEmpty)) }

    private func load(_ request: Load) {
        guard !loading else { return }
        guard connected else { updateStatus(); return }
        let index: Int
        switch request {
        case .next:
            guard let next = pages.nextPart else { return }
            index = next
        case .previous:
            guard let previous = pages.previousPart else { return }
            index = previous
        }
        loading = true; running = request; resumed = nil; updateStatus()
        let reader = reader, repository = currentRepository?()
        task = Task { [weak self] in
            let result: Result<MessageContentReader.Page, any Error>
            do {
                if let repository { await reader.use(repository) }
                result = .success(try await reader.load(index: index))
            } catch { result = .failure(error) }
            guard !Task.isCancelled, let self else { return }
            self.finish(request, result)
        }
    }
    private func finish(_ request: Load, _ result: Result<MessageContentReader.Page, any Error>) {
        loading = false; task = nil; running = nil
        switch result {
        case .success(let page):
            let shown = pages.location
            switch request {
            case .next(let show): pages.append(page, show: show)
            case .previous: pages.prepend(page)
            }
            // Android clears the status once a part was read.
            statusText = nil
            if pages.location != shown { render() } else { updateStatus() }
        case .failure(let error):
            // The text read so far stays; the same button reads the part again.
            if RemoteErrorText.code(error) == "message_content_changed", let contentChanged {
                setStatus("消息内容已更新，正在获取最新内容。")
                contentChanged()
            } else {
                setStatus("加载失败：" + RemoteErrorText.text(for: error))
            }
        }
    }

    // MARK: Showing

    @objc private func fontChanged() {
        updateRowAxis()
        render(resetPosition: false)
    }
    /// At accessibility text sizes the two page buttons are stacked so their titles stay whole.
    private func updateRowAxis() {
        pagingRow.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
    }
    /// Shows the current reading page from its top, or, for a text size change, keeps the
    /// selection and the line at the top of the view.
    private func render(resetPosition: Bool = true) {
        let source = String(pages.page)
        if resetPosition {
            textView.text = source; textView.font = bodyFont
            textView.layoutIfNeeded()
            textView.setContentOffset(.zero, animated: false)
        } else {
            let selection = textView.selectedRange
            let oldOffset = textView.contentOffset
            let anchor = textView.closestPosition(to: CGPoint(x: textView.textContainerInset.left + 8, y: oldOffset.y + textView.textContainerInset.top))
            let anchorOffset = anchor.map { textView.offset(from: textView.beginningOfDocument, to: $0) }
            let anchorDelta = anchor.map { textView.caretRect(for: $0).minY - oldOffset.y } ?? 0
            if textView.text != source { textView.text = source }
            textView.font = bodyFont
            textView.layoutIfNeeded()
            textView.selectedRange = selection
            let y = anchorOffset.flatMap { textView.position(from: textView.beginningOfDocument, offset: $0) }
                .map { textView.caretRect(for: $0).minY - anchorDelta } ?? oldOffset.y
            let maximum = max(0, textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom)
            textView.setContentOffset(CGPoint(x: oldOffset.x, y: min(max(0, y), maximum)), animated: false)
        }
        updateStatus()
    }
    /// Android: "目标尚未连接" while the target is not connected, then the status; "加载下一部分"
    /// only while more of the message can be read.
    private func updateStatus() {
        guard isViewLoaded else { return }
        let lines = [connected ? nil : "目标尚未连接", statusText].compactMap { $0 }
        status.text = lines.joined(separator: "\n"); status.isHidden = lines.isEmpty
        let hideLoad = pages.complete
        if hideLoad, !loadButton.isHidden, loadButton.accessibilityElementIsFocused() {
            UIAccessibility.post(notification: .layoutChanged, argument: textView)
        }
        loadButton.isHidden = hideLoad
        loadButton.configuration?.title = loading ? "正在加载" : pages.isEmpty ? "重新加载正文" : "加载下一部分"
        loadButton.isEnabled = connected && !loading
        saveButton.configuration?.title = saving ? "正在保存" : "保存完整消息"
        saveButton.isEnabled = connected && !loading && !saving
        pagingRow.isHidden = pages.pageCount < 2 && pages.previousPart == nil
        // Pages already read stay readable offline; parts not loaded need the connection.
        previousButton.isEnabled = !loading && (pages.position > 0 || (pages.previousPart != nil && connected))
        nextButton.isEnabled = !loading && (pages.position + 1 < pages.pageCount || (!pages.isEmpty && !pages.complete && connected))
        let position = "阅读页 \(pages.position + 1)/\(max(1, pages.pageCount))"
        previousButton.accessibilityValue = position; nextButton.accessibilityValue = position
        textView.accessibilityCustomActions = copyScopes.map { scope in
            UIAccessibilityCustomAction(name: scope.title) { [weak self] _ in self?.copy(scope) ?? false }
        }
        if !connected, !offlineAnnounced { offlineAnnounced = true; UIAccessibility.post(notification: .announcement, argument: "目标尚未连接") }
        if connected { offlineAnnounced = false }
    }
    private func setStatus(_ text: String?) {
        statusText = text
        updateStatus()
        if let text { UIAccessibility.post(notification: .announcement, argument: text) }
    }
    private enum CopyScope {
        case page, whole
        var title: String { self == .whole ? "复制全文" : "复制本页" }
    }
    /// Besides a selection, the reading page can be copied, and the whole message once all of it
    /// is loaded within the reading budget. Copying is always an explicit choice named for what it
    /// copies.
    private var copyScopes: [CopyScope] {
        guard !pages.isEmpty else { return [] }
        var scopes: [CopyScope] = []
        if pages.wholeMessageLoaded { scopes.append(.whole) }
        if pages.pageCount > 1 || !pages.wholeMessageLoaded { scopes.append(.page) }
        return scopes
    }
    private func copy(_ scope: CopyScope) -> Bool {
        guard let text = scope == .whole ? pages.wholeText : pages.isEmpty ? nil : String(pages.page) else { return false }
        UIPasteboard.general.string = text
        return true
    }
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        let copies = copyScopes.map { scope in UIAction(title: scope.title) { [weak self] _ in _ = self?.copy(scope) } }
        return UIMenu(children: suggestedActions + [UIMenu(options: .displayInline, children: copies)])
    }

    // MARK: Saving

    /// Android "保存完整消息": every part is streamed to a protected file, then the user chooses
    /// where to keep it.
    private func saveFullMessage() {
        guard connected, !saving, !loading else { return }
        saving = true
        setStatus("正在保存完整消息…")
        let reader = reader, repository = currentRepository?()
        Task { [weak self] in
            if let repository { await reader.use(repository) }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
            let url = directory.appendingPathComponent("MyCodex-message.txt")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await reader.export(to: url)
                guard let self else { try? FileManager.default.removeItem(at: directory); return }
                if let old = self.exportDirectory { try? FileManager.default.removeItem(at: old) }
                self.exportDirectory = directory
                let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
                picker.delegate = self
                self.present(picker, animated: true)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                guard let self else { return }
                self.saving = false
                self.setStatus("保存失败：" + Self.saveErrorText(error))
            }
        }
    }
    /// Android `saveErrorText`: host and connection failures as everywhere, a local write failure
    /// as "写入文件时出错，请换个位置重试。".
    nonisolated static func saveErrorText(_ error: any Error) -> String {
        error is TransportError ? RemoteErrorText.text(for: error) : "写入文件时出错，请换个位置重试。"
    }
    private func finishExport(saved: Bool) {
        saving = false
        if let exportDirectory { try? FileManager.default.removeItem(at: exportDirectory); self.exportDirectory = nil }
        if saved { setStatus("已保存完整消息。") } else { statusText = nil; updateStatus() }
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finishExport(saved: true) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finishExport(saved: false) }

    /// Splits text into reading pages of at most 8 KiB of UTF-8, at character boundaries.
    nonisolated static func readingRanges(_ text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [text.startIndex..<text.endIndex] }
        let limit = 8 * 1024
        var result: [Range<String.Index>] = []
        var pageStart = text.startIndex, characterStart = text.startIndex, pageBytes = 0
        while characterStart < text.endIndex {
            let characterEnd = text.index(after: characterStart)
            let size = text[characterStart..<characterEnd].utf8.count
            if size > limit {
                if pageStart < characterStart { result.append(pageStart..<characterStart) }
                // A malicious combining sequence can itself exceed the page limit. Only that
                // exceptional grapheme is split at Unicode scalar boundaries, without data loss.
                var start = characterStart
                while start < characterEnd {
                    var end = text.utf8.index(start, offsetBy: limit, limitedBy: characterEnd) ?? characterEnd
                    while end < characterEnd, text.utf8[end] & 0xC0 == 0x80 { text.utf8.formIndex(before: &end) }
                    result.append(start..<end); start = end
                }
                pageStart = characterEnd; pageBytes = 0
            } else {
                if pageBytes + size > limit { result.append(pageStart..<characterStart); pageStart = characterStart; pageBytes = 0 }
                pageBytes += size
            }
            characterStart = characterEnd
        }
        if pageStart < text.endIndex { result.append(pageStart..<text.endIndex) }
        return result
    }
}

/// The text of the full-message page (Android `chunks`): consecutive parts of the message, each
/// added after the ones before it, read in pages of at most 8 KiB. The parts stay within the
/// 2 MiB reading budget. Reading on drops the earliest parts, and going
/// back reads them again and drops the last ones.
struct MessageReaderPages {
    struct Part {
        let index: Int
        let text: String
        let complete: Bool
        let pages: [Range<String.Index>]
        init(_ page: MessageContentReader.Page) {
            index = page.index; text = page.text; complete = page.complete
            pages = MessageReaderViewController.readingRanges(page.text)
        }
    }
    /// A reading page: the part's number in the message and the page within it.
    struct Location: Equatable { let part: Int; let page: Int }
    static let defaultBudget = 2 * 1_024 * 1_024
    var budget = defaultBudget
    private(set) var parts: [Part] = []
    /// The page shown, counted over the loaded parts.
    private(set) var position = 0

    var isEmpty: Bool { parts.isEmpty }
    var pageCount: Int { parts.reduce(0) { $0 + $1.pages.count } }
    /// The message's last part is loaded.
    var complete: Bool { parts.last?.complete == true }
    /// The part to read after the loaded ones, nil once the end is loaded.
    var nextPart: Int? { complete ? nil : (parts.last?.index ?? -1) + 1 }
    /// The part before the loaded ones, dropped earlier to stay within the budget.
    var previousPart: Int? { parts.first.flatMap { $0.index > 0 ? $0.index - 1 : nil } }
    /// All of the message is loaded, so it can be copied whole.
    var wholeMessageLoaded: Bool { parts.first?.index == 0 && complete }
    var wholeText: String? { wholeMessageLoaded ? parts.map(\.text).joined() : nil }
    var location: Location? {
        var remaining = position
        for part in parts {
            if remaining < part.pages.count { return Location(part: part.index, page: remaining) }
            remaining -= part.pages.count
        }
        return nil
    }
    /// The text of the page shown.
    var page: Substring {
        var remaining = position
        for part in parts {
            if remaining < part.pages.count { return part.text[part.pages[remaining]] }
            remaining -= part.pages.count
        }
        return ""
    }

    mutating func reset() { parts = []; position = 0 }
    /// Moves by whole pages within the loaded text; false when there is no such page.
    mutating func turn(by delta: Int) -> Bool {
        let target = position + delta
        guard (0..<pageCount).contains(target) else { return false }
        position = target
        return true
    }
    /// Adds the part after the loaded ones. `show` opens its first page; otherwise the page being
    /// read stays, unless the budget drops its part.
    mutating func append(_ page: MessageContentReader.Page, show: Bool) {
        let part = Part(page)
        guard let last = parts.last, page.index == last.index + 1 else { parts = [part]; position = 0; return }
        var target = show ? Location(part: part.index, page: 0) : location ?? Location(part: part.index, page: 0)
        parts.append(part)
        while parts.count > 1, bytes > budget {
            let dropped = parts.removeFirst()
            if dropped.index == target.part { target = Location(part: part.index, page: 0) }
        }
        position = offset(of: target)
    }
    /// Adds the part before the loaded ones and opens its last page.
    mutating func prepend(_ page: MessageContentReader.Page) {
        let part = Part(page)
        guard let first = parts.first, page.index == first.index - 1 else { parts = [part]; position = part.pages.count - 1; return }
        parts.insert(part, at: 0)
        while parts.count > 1, bytes > budget { parts.removeLast() }
        position = part.pages.count - 1
    }
    private var bytes: Int { parts.reduce(0) { $0 + $1.text.utf8.count } }
    private func offset(of location: Location) -> Int {
        var offset = 0
        for part in parts {
            if part.index == location.part { return offset + min(location.page, part.pages.count - 1) }
            offset += part.pages.count
        }
        return 0
    }
}
