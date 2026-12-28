import Foundation

/// Bounded scheduling state. The audio worker owns it under one lock; at most one drain is queued.
struct FeedbackPlaybackQueue {
    struct Token: Equatable { let generation: UInt64; let cueGeneration: UInt64 }
    enum Work: Equatable { case stopAll, stop(LocalFeedbackCue), play(LocalFeedbackCue, Token) }
    private var generation: UInt64 = 0
    private var cueGenerations: [LocalFeedbackCue: UInt64] = [:]
    private var pending = Set<LocalFeedbackCue>()
    private var stops = Set<LocalFeedbackCue>()
    private var stopAll = false
    private var inFlight: (LocalFeedbackCue, Token)?
    private(set) var scheduled = false
    var pendingCueCount: Int { pending.union(inFlight.map { [$0.0] } ?? []).count }
    var pendingStopCount: Int { stops.count + (stopAll ? 1 : 0) }

    mutating func enqueue(_ cue: LocalFeedbackCue) -> Bool {
        if let inFlight, inFlight.0 == cue, isCurrent(inFlight.1, cue: cue) { return false }
        pending.insert(cue)
        return schedule()
    }
    mutating func cancel(_ cue: LocalFeedbackCue) -> Bool {
        cueGenerations[cue, default: 0] &+= 1
        pending.remove(cue)
        if !stopAll { stops.insert(cue) }
        return schedule()
    }
    mutating func clear() -> Bool {
        generation &+= 1; pending.removeAll(); stops.removeAll(); stopAll = true
        return schedule()
    }
    mutating func next() -> Work? {
        if stopAll { stopAll = false; return .stopAll }
        if let cue = LocalFeedbackCue.allCases.first(where: stops.contains) { stops.remove(cue); return .stop(cue) }
        if let cue = LocalFeedbackCue.allCases.first(where: pending.contains) {
            pending.remove(cue)
            let token = Token(generation: generation, cueGeneration: cueGenerations[cue, default: 0])
            inFlight = (cue, token)
            return .play(cue, token)
        }
        scheduled = false
        return nil
    }
    mutating func finished(_ cue: LocalFeedbackCue, token: Token) {
        if let current = inFlight, current.0 == cue, current.1 == token { inFlight = nil }
    }
    func isCurrent(_ token: Token, cue: LocalFeedbackCue) -> Bool {
        generation == token.generation && cueGenerations[cue, default: 0] == token.cueGeneration
    }
    private mutating func schedule() -> Bool {
        guard !scheduled else { return false }
        scheduled = true
        return true
    }
}
