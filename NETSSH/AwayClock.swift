import Foundation

/// How long the user has been away from the app on a Mac, and whether a lock is due. Only the rules, so they can be tested.
struct AwayClock {
    typealias Instant = ContinuousClock.Instant
    /// Each has its own end: another user may wake the screen while this one is still away.
    enum Reason: Hashable { case otherApp, sleep, screenOff, otherUser }

    private(set) var reasons: Set<Reason> = []
    private(set) var leftAt: Instant?
    /// Questions for Touch ID or the password that are open. They come from another app, so NET SSH isn't in front then.
    private var questions = 0
    /// Set when a question closed while the app wasn't in front.
    private var answered: (ok: Bool, at: Instant)?
    /// The app comes back to the front a moment after a question closes. Within this time it isn't "away".
    static let settling = Duration.seconds(10)
    /// A question that stays open longer than this with another app in front was left alone.
    static let longestQuestion = Duration.seconds(60)

    /// The app is in front and everything about the last time away is settled.
    var isBack: Bool { reasons.isEmpty && questions == 0 }

    mutating func leave(_ r: Reason, now: Instant) {
        reasons.insert(r)
        if leftAt == nil { leftAt = now; answered = nil }
    }
    mutating func comeBack(_ r: Reason) { reasons.remove(r) }
    mutating func questionOpens() { questions += 1 }
    mutating func questionClosed(ok: Bool, now: Instant) {
        questions = max(0, questions - 1)
        guard leftAt != nil, questions == 0 else { return }
        // The owner was here a moment ago, so the time starts again.
        // That also ends sleep and the like, in case macOS never said so: the app would lock again and again.
        if ok { leftAt = now; reasons.formIntersection([.otherApp]) }
        answered = (ok, now)
    }
    /// Call after a check when `isBack`.
    mutating func settle() { leftAt = nil; answered = nil }

    /// true when the user really is somewhere else: not while a question is open, or just after it.
    func isAway(now: Instant) -> Bool {
        guard let leftAt, !reasons.isEmpty else { return false }
        if !reasons.isDisjoint(with: [.sleep, .screenOff, .otherUser]) { return true }
        if questions > 0 { return now >= leftAt + Self.longestQuestion }
        if let answered { return now >= answered.at + Self.settling }
        return true
    }

    /// true when a lock with this time is due. 0 locks as soon as the user leaves.
    func isDue(after grace: Duration, now: Instant) -> Bool {
        guard let leftAt else { return false }
        let gone = leftAt.duration(to: now)
        if isAway(now: now) { return gone >= grace }
        guard isBack else { return false }   // a question is open or was just answered
        guard let answered else { return gone >= grace }
        // Back from a question. After an unlock nothing is asked again. A cancelled one must not hide a long time away.
        if answered.ok { return now > answered.at + Self.settling && gone >= grace }
        return gone >= max(grace, .seconds(60))
    }

    /// When to look again while the user is away.
    func nextCheck(graces: [Duration], now: Instant) -> Instant? {
        guard let leftAt, !reasons.isEmpty else { return nil }
        var times = graces.map { leftAt + $0 }
        if questions > 0 { times.append(leftAt + Self.longestQuestion) }
        if let answered { times.append(answered.at + Self.settling) }
        return times.filter { $0 > now }.min()
    }
}
