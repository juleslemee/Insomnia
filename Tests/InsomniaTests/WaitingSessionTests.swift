import XCTest
@testable import Insomnia

/// A session the battery ended goes on by itself, until the end it had, once
/// the charger is in (spec section 6). On Dec 22, 2026 the battery ended a
/// session set until 1 AM at 7:18 AM, and nothing brought it back when the
/// charger came at 9:36.
@MainActor
final class WaitingSessionTests: XCTestCase {
    var h: Harness!

    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.home.destroy() }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), what)
    }

    /// Long enough for a start that must not happen to have happened.
    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// An hour's session the battery ended after 10 minutes.
    private func endedByTheBattery(_ reason: EndReason = .batteryFloor) async -> (SessionManager, endsAt: Date) {
        let m = h.makeManager()
        h.power.change(50, charging: false)
        await m.start(duration: 3600)
        let endsAt = m.session!.endsAt
        h.clock.advance(600)
        h.power.change(9, charging: false)
        await m.end(reason: reason)
        XCTAssertFalse(m.isActive)
        return (m, endsAt)
    }

    func testTheChargerBringsTheSessionBackUntilTheEndItHad() async throws {
        let (m, endsAt) = await endedByTheBattery()
        XCTAssertEqual(m.waitingForPower, WaitingSession(endsAt: endsAt, needsPercent: nil))
        XCTAssertTrue(h.power.running)
        XCTAssertEqual(h.guardFake.calls.last, "disablesleep 0")
        let body = try XCTUnwrap(h.notifier.posts.last?.body)
        XCTAssertTrue(body.contains("The session goes on until"), body)
        XCTAssertTrue(body.hasSuffix("once you plug in the charger."), body)

        h.power.change(8, charging: false)
        await settle()
        XCTAssertFalse(m.isActive, "went on without power")

        h.power.change(8, charging: true)
        await waitUntil("the session did not go on") { m.isActive }
        XCTAssertEqual(m.session?.endsAt, endsAt)
        XCTAssertEqual(try h.store.loadSession()?.endsAt, endsAt)
        XCTAssertEqual(h.guardFake.calls.last, "disablesleep 1")
        XCTAssertNil(m.waitingForPower)
        XCTAssertFalse(h.power.running, "the session has its own monitor")
        await waitUntil("not told") { h.notifier.posts.last?.title == BatteryWords.goesOnTitle }
        XCTAssertEqual(h.wakeHold.taken, 1)
        await waitUntil("the Mac is held awake after the start") { h.wakeHold.held == 0 }
    }

    /// 9:36 AM that day: the charger came while the end was still at work.
    func testAChargerPluggedInDuringTheEndCounts() async {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let endsAt = m.session?.endsAt
        h.power.change(9, charging: true)
        await m.end(reason: .batteryFloor)
        await waitUntil("the session did not go on") { m.isActive }
        XCTAssertEqual(m.session?.endsAt, endsAt)
    }

    func testABatteryThatCouldNotBeReadWaitsTheSameWay() async {
        let (m, _) = await endedByTheBattery(.batteryUnreadable)
        h.power.change(60, charging: true)
        await waitUntil("the session did not go on") { m.isActive }
    }

    func testOtherEndsDoNotWait() async {
        for reason in [EndReason.timer, .user, .thermalCritical, .quit] {
            let (m, _) = await endedByTheBattery(reason)
            XCTAssertNil(m.waitingForPower, "\(reason)")
            XCTAssertFalse(h.power.running, "\(reason)")
            h.power.change(60, charging: true)
            await settle()
            XCTAssertFalse(m.isActive, "\(reason)")
        }
    }

    func testNothingGoesOnPastItsEnd() async {
        let (m, endsAt) = await endedByTheBattery()
        h.clock.advance(endsAt.timeIntervalSince(h.clock.now) + 1)
        XCTAssertNil(m.waitingForPower)
        XCTAssertEqual(m.endedLines.count, 1, "still says it goes on")
        h.power.change(60, charging: true)
        await settle()
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.power.running)
    }

    func testTheLastMinuteIsNotWorthIt() async {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.clock.advance(3600 - 5)
        await m.end(reason: .batteryFloor)
        XCTAssertNil(m.waitingForPower)
        XCTAssertFalse(h.power.running)
    }

    func testThePersonsOwnEndOrStartOrNoStopsTheWait() async {
        let acts: [(String, (SessionManager) async -> Void)] = [
            ("end", { _ = await $0.end(reason: .user) }),
            ("--session end", { _ = await $0.run(.end) }),
            ("stop waiting", { $0.stopWaitingForPower() }),
        ]
        for (name, act) in acts {
            let (m, _) = await endedByTheBattery()
            await act(m)
            XCTAssertNil(m.waitingForPower, name)
            XCTAssertFalse(h.power.running, name)
            h.power.change(60, charging: true)
            await settle()
            XCTAssertFalse(m.isActive, name)
        }

        let (m, _) = await endedByTheBattery()
        await m.start(duration: 120)
        let endsAt = m.session?.endsAt
        XCTAssertNil(m.waitingForPower)
        h.power.change(60, charging: true)
        await settle()
        XCTAssertEqual(m.session?.endsAt, endsAt, "the older session took over a new one")
    }

    /// The person starts one of their own as the charger brings the old one
    /// back: theirs counts, whichever gets there first.
    func testAStartAskedForAsTheSessionGoesOnKeepsItsLength() async {
        let (m, _) = await endedByTheBattery()
        h.power.change(9, charging: true)
        let started = await m.tryStart(duration: 7200)
        XCTAssertTrue(started)
        await settle()
        XCTAssertEqual(m.session?.endsAt, h.clock.now.addingTimeInterval(7200))
    }

    /// The same with the session's own start already at work: the one asked
    /// for comes second and moves the end.
    func testAStartAskedForWhileTheSessionIsGoingOnMovesItsEnd() async throws {
        let (m, endsAt) = await endedByTheBattery()
        let gate = AsyncGate()
        h.guardFake.sleepGate = gate
        h.power.change(9, charging: true)
        await gate.waitUntilStarted()
        let asked = Task { await m.tryStart(duration: 7200) }
        await settle()
        await gate.open()
        let started = await asked.value
        XCTAssertTrue(started)
        XCTAssertNotEqual(m.session?.endsAt, endsAt)
        XCTAssertEqual(m.session?.endsAt, h.clock.now.addingTimeInterval(7200))
        XCTAssertEqual(try h.store.loadSession()?.endsAt, m.session?.endsAt)
    }

    func testAnEndAskedForAsTheSessionGoesOnWins() async {
        let (m, _) = await endedByTheBattery()
        h.power.change(9, charging: true)
        await m.end(reason: .user)
        await settle()
        XCTAssertFalse(m.isActive)
        XCTAssertNil(m.waitingForPower)
        XCTAssertEqual(h.guardFake.sleepDisabled, false)
    }

    /// Below the floor in Settings a weak charger would drain it again.
    func testABatteryDrainedOnTheChargerWaitsUntilItIsBackAtTheFloor() async {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let driver = FloorRuleDriver(manager: m, notifier: h.notifier)
        for percent in [5, 4, 3] {
            h.power.change(percent, charging: true)
            await driver.run(battery: .percent(percent), isCharging: true, thermal: .nominal, lidClosed: false)
        }
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(m.endedLines.last?.hasSuffix("once the battery is back at 10%.") ?? false, "\(m.endedLines)")
        h.power.change(9, charging: true)
        await settle()
        XCTAssertFalse(m.isActive)
        h.power.change(10, charging: true)
        await waitUntil("the session did not go on") { m.isActive }
    }

    func testAStartThatFailsIsTriedAgainAndGivenUpAfterThree() async {
        let (m, _) = await endedByTheBattery()
        h.backstop.failArm = true
        for percent in [10, 11] {
            h.power.change(percent, charging: true)
            await waitUntil("no try at \(percent)%") { h.wakeHold.taken == percent - 9 && h.wakeHold.held == 0 }
            XCTAssertNotNil(m.waitingForPower)
        }
        h.power.change(12, charging: true)
        await waitUntil("still waiting") { m.waitingForPower == nil }
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.power.running)
        XCTAssertEqual(h.guardFake.sleepDisabled, false)
    }

    /// The end put the closed Mac to sleep; the session's return takes that
    /// request back if it still waits.
    func testTheSleepOwedForAClosedLidIsDropped() async {
        let m = h.makeManager(confirmDelay: 30)
        await m.start(duration: 3600)
        h.clamshell.closed = true
        await m.end(reason: .batteryFloor)
        XCTAssertEqual(h.lidSleep.requests, [], "asked before the display check's confirmation")
        XCTAssertTrue(h.lidWatcher.running)
        h.power.change(9, charging: true)
        await waitUntil("the session did not go on") { m.isActive }
        XCTAssertFalse(h.lidWatcher.running, "the Mac would still be put to sleep")
    }

    /// The menu says why the session ended and what it waits for, with a way
    /// to call that off, and says nothing once one runs.
    func testTheMenuSaysWhyAndOffersToStopWaiting() async throws {
        let (m, _) = await endedByTheBattery()
        let items = StatusItemController.menuItems(manager: m, status: PlaceholderStatus())
        XCTAssertTrue(items[0].title.hasSuffix("battery fell below 10%."), items[0].title)
        XCTAssertTrue(items[0].title.hasPrefix("Session ended at "), items[0].title)
        XCTAssertTrue(items[1].title.hasPrefix("It goes on until "), items[1].title)
        XCTAssertEqual(items[2], StatusMenu.Item(title: "Stop waiting for power", kind: .stopWaitingForPower))
        let rows = StatusMenu.rows(StatusItemController.statusItems(manager: m, status: PlaceholderStatus()))
        XCTAssertEqual(rows[1].actions.map(\.kind), [.stopWaitingForPower])

        m.stopWaitingForPower()
        let after = StatusItemController.menuItems(manager: m, status: PlaceholderStatus())
        XCTAssertFalse(after.contains { $0.kind == .stopWaitingForPower })
        XCTAssertEqual(m.endedLines.count, 1)

        await m.start(duration: 60)
        XCTAssertEqual(m.endedLines, [])
        await m.end(reason: .user)
        XCTAssertEqual(m.endedLines, [], "the person knows")
    }

    // MARK: Words

    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let us = Locale(identifier: "en_US")

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    /// Narrow no-break spaces before AM and PM, as macOS writes them.
    private func plain(_ s: String?) -> String? {
        s?.replacingOccurrences(of: "\u{202F}", with: " ")
    }

    func testTheLinesReadAsSentences() {
        let end = EndedSession(reason: .batteryFloor, at: date("2026-12-22T12:18:00Z"), level: .settings(10))
        let now = date("2026-12-22T15:20:00Z")
        XCTAssertEqual(plain(BatteryWords.ended(end, settings: 10, now: now, calendar: utc, locale: us)),
                       "Session ended at 12:18 PM: battery fell below 10%.")
        let waiting = WaitingSession(endsAt: date("2026-12-22T18:00:00Z"), needsPercent: nil)
        XCTAssertEqual(plain(BatteryWords.goesOn(waiting, it: "It", now: now, calendar: utc, locale: us)),
                       "It goes on until 6:00 PM once you plug in the charger.")
        XCTAssertEqual(plain(BatteryWords.goesOn(WaitingSession(endsAt: waiting.endsAt, needsPercent: 10), now: now, calendar: utc, locale: us)),
                       "The session goes on until 6:00 PM once the battery is back at 10%.")

        let later = date("2026-12-24T15:20:00Z")
        XCTAssertEqual(plain(BatteryWords.ended(EndedSession(reason: .timer, at: end.at, level: nil), settings: 10, now: later, calendar: utc, locale: us)),
                       "Session ended at Tue 12:18 PM: its time was up.")
        XCTAssertEqual(plain(BatteryWords.ended(EndedSession(reason: .thermalCritical, at: end.at, level: nil), settings: 10, now: now, calendar: utc, locale: us)),
                       "Session ended at 12:18 PM: the Mac got too hot.")
        for reason in [EndReason.user, .quit, .startFailed, .recoveryUnavailable, .backstop] {
            XCTAssertNil(BatteryWords.ended(EndedSession(reason: reason, at: end.at, level: nil), settings: 10, now: now, calendar: utc, locale: us), "\(reason)")
        }
        XCTAssertNil(BatteryWords.ended(nil, settings: 10, now: now, calendar: utc, locale: us))
    }

    func testTheEyeSaysItToo() {
        XCTAssertEqual(StatusRootView.eyeHelp(compact: false, ended: []), "Insomnia")
        XCTAssertEqual(StatusRootView.eyeHelp(compact: true, ended: ["Session ended at 7:18 AM: battery fell below 10%."]),
                       "Open Insomnia. Session ended at 7:18 AM: battery fell below 10%.")
        XCTAssertEqual(MinimalStatusIcon.idleStatus(ended: []), "Inactive")
        XCTAssertEqual(MinimalStatusIcon.idleStatus(ended: ["A.", "B."]), "A. B")
    }
}
