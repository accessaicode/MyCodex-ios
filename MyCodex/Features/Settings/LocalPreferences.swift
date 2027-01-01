import UIKit
import AVFAudio

enum LocalFeedbackCue: String, CaseIterable, Sendable {
    case turnCompleted, subAgentCompleted, approvalRequested, messageSent
    var title: String {
        switch self {
        // The group heading is "音效提示", so the names do not repeat "播放音效".
        case .turnCompleted: "对话结束"
        case .subAgentCompleted: "子代理结束"
        case .approvalRequested: "收到审批或提问"
        case .messageSent: "消息发送成功"
        }
    }
    var resourceName: String {
        switch self {
        case .turnCompleted: "end_of_session"
        case .subAgentCompleted: "subagent_completed"
        case .approvalRequested: "approval"
        case .messageSent: "msg_sent"
        }
    }
}

struct LocalFeedbackEventPolicy {
    private var seen = Set<String>()
    private var order: [String] = []
    mutating func cue(for event: RemoteEvent) -> LocalFeedbackCue? {
        let cue: LocalFeedbackCue
        switch event.eventType {
        case "approval.requested", "tool.input.requested": cue = .approvalRequested
        case "coding.message.completed", "office.message.completed":
            cue = event.payload["isSubAgent"].boolValue == true ? .subAgentCompleted : .turnCompleted
        default: return nil
        }
        let identity = [event.payload["requestId"].stringValue, event.payload["turnId"].stringValue,
                        event.operationId, event.requestId].compactMap { $0 }.first { !$0.isEmpty }
        var keys: [String] = []
        if let identity {
            guard identity.utf8.count <= 1024 else { return nil }
            keys.append(event.eventType + ":" + identity)
        }
        // A completion is also keyed by its turn, which is what a history re-read can name.
        if cue != .approvalRequested, let turn = event.payload["turnId"].stringValue, !turn.isEmpty, turn.utf8.count <= 1024,
           !keys.contains(event.eventType + ":" + turn) {
            keys.append(event.eventType + ":" + turn)
        }
        guard keys.allSatisfy({ !seen.contains($0) }) else { return nil }
        keys.forEach { remember($0) }
        return cue
    }
    /// Records a completion already found by re-reading history, so the matching live event does
    /// not play it again. Returns false when the live event for that turn has already played.
    mutating func markPlayed(eventType: String, turnID: String) -> Bool {
        guard turnID.utf8.count <= 1024 else { return true }
        let key = eventType + ":" + turnID
        guard !seen.contains(key) else { return false }
        remember(key)
        return true
    }
    private mutating func remember(_ key: String) {
        guard seen.insert(key).inserted else { return }
        order.append(key)
        if order.count > 128 { seen.remove(order.removeFirst()) }
    }
    mutating func clear() { seen.removeAll(); order.removeAll() }
}

@MainActor
final class LocalPreferences {
    private let defaults: UserDefaults
    private let playSound: (@MainActor (LocalFeedbackCue) -> Void)?
    private let playHaptic: @MainActor () -> Void
    private var feedback = LocalFeedbackEventPolicy()
    private let audio = BundledFeedbackPlayer()
    init(defaults: UserDefaults = .standard,
         playSound: (@MainActor (LocalFeedbackCue) -> Void)? = nil,
         playHaptic: @escaping @MainActor () -> Void = { UINotificationFeedbackGenerator().notificationOccurred(.success) }) {
        self.defaults = defaults; self.playSound = playSound; self.playHaptic = playHaptic
    }
    var appearance: String {
        get { defaults.string(forKey: "appearance") ?? "system" }
        set { defaults.set(newValue, forKey: "appearance") }
    }
    var simplifyMarkdown: Bool {
        get { defaults.object(forKey: "simplifyMarkdown") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "simplifyMarkdown") }
    }
    var completionSound: Bool {
        get { soundEnabled(.turnCompleted) }
        set { setSound(.turnCompleted, enabled: newValue) }
    }
    func soundEnabled(_ cue: LocalFeedbackCue) -> Bool {
        if let value = defaults.object(forKey: "sound." + cue.rawValue) as? Bool { return value }
        if cue == .turnCompleted, let legacy = defaults.object(forKey: "completionSound") as? Bool { return legacy }
        return true
    }
    func setSound(_ cue: LocalFeedbackCue, enabled: Bool) {
        defaults.set(enabled, forKey: "sound." + cue.rawValue)
        if !enabled { audio.cancel(cue) }
    }
    func apply(to window: UIWindow) {
        window.overrideUserInterfaceStyle = appearance == "dark" ? .dark : appearance == "light" ? .light : .unspecified
    }
    func notifyTaskCompleted() {
        notify(.turnCompleted)
    }
    /// Plays a cue's sound when it is enabled. Sounds only: like Android, only a task this phone
    /// follows vibrates (`notifyTrackedTask`).
    func notify(_ cue: LocalFeedbackCue) {
        guard soundEnabled(cue) else { return }
        if let playSound { playSound(cue) } else { audio.play(cue) }
    }
    /// Live events play their sounds (Android `NotificationSoundCoordinator`).
    func observe(_ event: RemoteEvent) {
        if let cue = feedback.cue(for: event) { notify(cue) }
    }
    /// Feedback for a tracked task (Android `RemoteTaskForegroundService` vibrates 250 ms for a
    /// completion or a new answer; there is no setting for it). A completion found only by
    /// re-reading history also plays its sound, unless the live `message.completed` already did.
    func notifyTrackedTask(_ feedback: RemoteTaskTracker.Feedback) {
        playHaptic()
        guard case .completed(let mode, let turnID) = feedback else { return }
        if let turnID, !turnID.isEmpty,
           !self.feedback.markPlayed(eventType: mode.command("message.completed"), turnID: turnID) { return }
        notify(.turnCompleted)
    }
    func clearFeedbackHistory() { feedback.clear(); audio.clearPending() }
}

/// AVAudioPlayer may activate an audio session synchronously. All file/player work stays on
/// one queue; only cancellation tokens are touched by callers, under the lock.
private final class BundledFeedbackPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mycodex.mobile.feedback-audio", qos: .utility)
    private let lock = NSLock()
    private var players: [LocalFeedbackCue: AVAudioPlayer] = [:]
    private var requests = FeedbackPlaybackQueue()
    private var sessionConfigured = false
    func play(_ cue: LocalFeedbackCue) {
        if lock.withLock({ requests.enqueue(cue) }) { scheduleDrain() }
    }
    func clearPending() {
        if lock.withLock({ requests.clear() }) { scheduleDrain() }
    }
    func cancel(_ cue: LocalFeedbackCue) {
        if lock.withLock({ requests.cancel(cue) }) { scheduleDrain() }
    }
    private func scheduleDrain() { queue.async { [self] in drain() } }
    private func drain() {
        while let work = lock.withLock({ requests.next() }) {
            switch work {
            case .stopAll: players.values.forEach { $0.stop() }
            case .stop(let cue): players[cue]?.stop()
            case .play(let cue, let token):
                playLoaded(cue, token: token)
                lock.withLock { requests.finished(cue, token: token) }
            }
        }
    }
    private func playLoaded(_ cue: LocalFeedbackCue, token: FeedbackPlaybackQueue.Token) {
        guard isCurrent(token, cue: cue) else { return }
        if !sessionConfigured {
            do {
                // Optional foreground cues respect Silent/lock and mix with the user's music.
                try AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default)
                sessionConfigured = true
            } catch { return }
        }
        if players[cue] == nil {
            guard let url = Bundle.main.url(forResource: cue.resourceName, withExtension: "wav") ?? Bundle.main.url(forResource: cue.resourceName, withExtension: "wav", subdirectory: "Resources"),
                  let data = try? Data(contentsOf: url), data.count <= 262_144,
                  isCurrent(token, cue: cue), let player = try? AVAudioPlayer(data: data), player.duration <= 2 else { return }
            player.prepareToPlay(); players[cue] = player
        }
        guard isCurrent(token, cue: cue), let player = players[cue] else { return }
        player.currentTime = 0; player.play()
    }
    private func isCurrent(_ token: FeedbackPlaybackQueue.Token, cue: LocalFeedbackCue) -> Bool {
        lock.withLock { requests.isCurrent(token, cue: cue) }
    }
}
