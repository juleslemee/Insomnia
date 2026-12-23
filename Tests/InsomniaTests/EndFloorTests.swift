import XCTest
@testable import Insomnia

/// The level below which the battery ends a session, reading by reading
/// (spec section 6). On Dec 22, 2026 a session started at 7%, below the 10%
/// floor, ended in the second it started, 13 s before the charger was in; the
/// closed lid then put the Mac to sleep and locked it.
final class EndFloorTests: XCTestCase {
    private func levels(_ readings: [(percent: Int?, charging: Bool)], settings: Int = 10) -> [EndFloor.Level] {
        var floor = EndFloor()
        return readings.map { floor.read(percent: $0.percent, isCharging: $0.charging, settings: settings) }
    }

    func testABatteryThatRunsDownKeepsTheFloorInSettings() {
        XCTAssertEqual(levels([(12, false), (10, false), (9, false), (3, false)]), Array(repeating: .settings(10), count: 4))
    }

    func testABatteryBelowTheFloorAtTheStartRunsDownToTheLowest() {
        XCTAssertEqual(levels([(7, false), (6, false), (3, false)]), Array(repeating: .lowStart(4), count: 3))
        XCTAssertEqual(EndFloor.Level.lowStart(4).endsBelow, 4)
    }

    /// Charged from 5% to 8% and unplugged: below the floor, and the battery
    /// never ran down to it.
    func testAChargerPulledBelowTheFloorRunsDownToTheLowest() {
        XCTAssertEqual(levels([(5, true), (8, true), (8, false), (7, false)]), [.off, .off, .lowStart(4), .lowStart(4)])
    }

    func testBackAtTheFloorTheOneInSettingsCounts() {
        XCTAssertEqual(levels([(7, false), (8, true), (10, true), (10, false), (9, false)]),
                       [.lowStart(4), .off, .off, .settings(10), .settings(10)])
    }

    /// 35 W under a load that takes more: the battery drains on the charger.
    func testAChargerThatCannotKeepUpEndsAtTheLowest() {
        XCTAssertEqual(levels([(12, true), (11, true), (11, true), (4, true), (3, true)]),
                       [.off, .weakCharger(4), .weakCharger(4), .weakCharger(4), .weakCharger(4)])
        XCTAssertEqual(levels([(12, true), (11, true), (12, true)]).last, .off, "the battery fills again")
    }

    /// The drop was the battery's own, before the charger was in.
    func testADropAcrossThePluggingInIsNotTheCharger() {
        XCTAssertEqual(levels([(9, false), (8, true), (8, true)]), [.lowStart(4), .off, .off])
    }

    func testNeverStaysNever() {
        XCTAssertEqual(levels([(7, false), (2, false), (2, true), (1, true)], settings: 0), Array(repeating: .off, count: 4))
        XCTAssertEqual(EndFloor.Level.off.endsBelow, 0)
    }

    func testAFloorBelowTheLowestIsNotRaised() {
        XCTAssertEqual(levels([(2, false)], settings: 3), [.lowStart(3)])
    }

    /// One reading that cannot be read is no start, no charger and no drain.
    func testAnUnreadableLevelChangesNothing() {
        XCTAssertEqual(levels([(nil, false), (7, false), (nil, false), (6, false)]), [.settings(10), .lowStart(4), .lowStart(4), .lowStart(4)])
        XCTAssertEqual(levels([(12, false), (nil, false), (9, false)]).last, .settings(10))
    }
}

/// The same through the session's own rules.
@MainActor
final class LowStartTests: XCTestCase {
    var h: Harness!

    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.home.destroy() }

    private func run(_ driver: FloorRuleDriver, _ percent: Int, charging: Bool = false) async {
        await driver.run(battery: .percent(percent), isCharging: charging, thermal: .nominal, lidClosed: false)
    }

    func testASessionStartedBelowTheFloorStaysOnUntilThreePercent() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let driver = FloorRuleDriver(manager: m, notifier: h.notifier)

        for percent in [7, 6, 5, 4] {
            await run(driver, percent)
            XCTAssertTrue(m.isActive, "ended at \(percent)%")
        }
        XCTAssertEqual(m.lowBatteryLine, "Battery at 4%: the session ends at 3% unless you plug in the charger.")
        let told = h.notifier.posts.filter { $0.title == BatteryWords.lowTitle }
        XCTAssertEqual(told.map(\.body), ["Battery at 7%: the session ends at 3% unless you plug in the charger."], "told once")

        await run(driver, 3)
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(m.lowBatteryLine)
        let body = try XCTUnwrap(h.notifier.posts.last?.body)
        XCTAssertTrue(body.hasPrefix("Battery fell below 4%. Sleep is back to normal."), body)
    }

    func testPluggedInNothingIsSaidAndNothingEnds() async {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let driver = FloorRuleDriver(manager: m, notifier: h.notifier)
        await run(driver, 2, charging: true)
        await run(driver, 3, charging: true)
        XCTAssertTrue(m.isActive)
        XCTAssertNil(m.lowBatteryLine)
        XCTAssertFalse(h.notifier.posts.contains { $0.title == BatteryWords.lowTitle })
    }

    /// A Mac kept awake on a charger that gives less than it uses would run
    /// its battery empty and lose power.
    func testASessionEndsBeforeAWeakChargerLetsTheBatteryRunEmpty() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let driver = FloorRuleDriver(manager: m, notifier: h.notifier)
        await run(driver, 10, charging: true)
        await run(driver, 9, charging: true)
        XCTAssertEqual(m.lowBatteryLine, "Battery at 9% and falling on this charger: the session ends at 3%.")
        XCTAssertEqual(h.notifier.posts.last?.title, BatteryWords.lowTitle)
        await run(driver, 4, charging: true)
        XCTAssertTrue(m.isActive)
        await run(driver, 3, charging: true)
        XCTAssertFalse(m.isActive)
        XCTAssertTrue(try XCTUnwrap(h.notifier.posts.last?.body).hasPrefix("Battery fell below 4%, the charger could not keep up."))
        XCTAssertEqual(m.waitingForPower?.needsPercent, 10)
    }
}
