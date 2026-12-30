import XCTest
@testable import NET_SSH

/// When the locks start on a Mac.
final class AwayClockTests: XCTestCase {
    private let t0 = ContinuousClock.now
    private func t(_ s: Double) -> ContinuousClock.Instant { t0 + .seconds(s) }
    private let now = Duration.zero, minute = Duration.seconds(60)

    func testAnotherApp() {
        var c = AwayClock()
        XCTAssertFalse(c.isDue(after: now, now: t(0)))
        c.leave(.otherApp, now: t(0))
        XCTAssertTrue(c.isDue(after: now, now: t(0)), "Immediately locks while the other app is in front")
        XCTAssertFalse(c.isDue(after: minute, now: t(59))); XCTAssertTrue(c.isDue(after: minute, now: t(60)))
        XCTAssertEqual(c.nextCheck(graces: [now, minute], now: t(1)), t(60))
        c.comeBack(.otherApp); XCTAssertTrue(c.isBack)
        XCTAssertFalse(c.isDue(after: minute, now: t(30))); XCTAssertTrue(c.isDue(after: minute, now: t(61)))
        c.settle(); XCTAssertFalse(c.isDue(after: now, now: t(62)))
    }

    /// The time runs from the first reason to the end of the last one.
    func testSleepWhileAwayAndAnotherUser() {
        var c = AwayClock()
        c.leave(.otherApp, now: t(0)); c.leave(.sleep, now: t(50)); c.leave(.otherUser, now: t(51)); c.leave(.screenOff, now: t(52))
        c.comeBack(.sleep); c.comeBack(.screenOff); c.comeBack(.otherApp)
        XCTAssertFalse(c.isBack, "Another user is still there"); XCTAssertTrue(c.isDue(after: minute, now: t(60)))
        c.comeBack(.otherUser); XCTAssertTrue(c.isBack); XCTAssertTrue(c.isDue(after: minute, now: t(3600)))
    }

    func testUnlockDoesntAskAgain() {
        for back in [0.1, 5, 9.9] {   // however long macOS takes to bring the app back
            var c = AwayClock()
            c.questionOpens(); c.leave(.otherApp, now: t(0)); XCTAssertFalse(c.isDue(after: now, now: t(40)), "The question is open")
            c.questionClosed(ok: true, now: t(50)); XCTAssertFalse(c.isDue(after: now, now: t(50 + back)))
            c.comeBack(.otherApp); XCTAssertFalse(c.isDue(after: now, now: t(50 + back)))
        }
        var early = AwayClock()   // back before the answer arrives
        early.questionOpens(); early.leave(.otherApp, now: t(0)); early.comeBack(.otherApp); XCTAssertFalse(early.isBack)
        early.questionClosed(ok: true, now: t(5)); XCTAssertTrue(early.isBack); XCTAssertFalse(early.isDue(after: now, now: t(5)))
    }

    func testUnlockAndThenGoneAnyway() {
        var c = AwayClock()
        c.questionOpens(); c.leave(.otherApp, now: t(0)); c.questionClosed(ok: true, now: t(5))
        XCTAssertEqual(c.nextCheck(graces: [now, minute], now: t(5)), t(15))
        XCTAssertTrue(c.isDue(after: now, now: t(15))); XCTAssertFalse(c.isDue(after: minute, now: t(64))); XCTAssertTrue(c.isDue(after: minute, now: t(65)))
        c.comeBack(.otherApp); XCTAssertTrue(c.isDue(after: minute, now: t(3600)))
    }

    /// Cancel must not ask again at once, but an hour in another app with the question open counts.
    func testCancelledQuestion() {
        var c = AwayClock()
        c.questionOpens(); c.leave(.otherApp, now: t(0)); c.questionClosed(ok: false, now: t(4)); c.comeBack(.otherApp)
        XCTAssertFalse(c.isDue(after: now, now: t(5)))
        var long = AwayClock()
        long.questionOpens(); long.leave(.otherApp, now: t(0)); long.comeBack(.otherApp); XCTAssertFalse(long.isDue(after: minute, now: t(3600)))
        long.questionClosed(ok: false, now: t(3601)); XCTAssertTrue(long.isBack); XCTAssertTrue(long.isDue(after: minute, now: t(3601)))
    }

    func testQuestionLeftOpen() {
        var c = AwayClock()
        c.questionOpens(); c.leave(.otherApp, now: t(0))
        XCTAssertEqual(c.nextCheck(graces: [now], now: t(0)), t(60)); XCTAssertFalse(c.isDue(after: now, now: t(59))); XCTAssertTrue(c.isDue(after: now, now: t(60)))
    }

    /// macOS never said that the screen is on again. After an unlock the app stays open.
    func testMissedWake() {
        var c = AwayClock()
        c.leave(.screenOff, now: t(0)); XCTAssertTrue(c.isDue(after: now, now: t(0)))
        c.questionOpens(); c.questionClosed(ok: true, now: t(20)); XCTAssertTrue(c.isBack); XCTAssertFalse(c.isDue(after: now, now: t(20)))
        c.settle(); XCTAssertFalse(c.isDue(after: now, now: t(40)))
    }

    func testSleepWithAnOpenQuestion() {
        var c = AwayClock()
        c.questionOpens(); c.leave(.otherApp, now: t(0)); c.leave(.sleep, now: t(1))
        XCTAssertTrue(c.isDue(after: now, now: t(1)))
    }
}
