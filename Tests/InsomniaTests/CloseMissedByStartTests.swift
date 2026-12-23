import XCTest
@testable import Insomnia

/// A lid closed during a session's start (the 5 s sleep read-back runs before
/// the lid observer starts) gets its close actions once the session is
/// active. Any other lid the session finds closed keeps the spec's rule:
/// taken as closed, with no close actions.
final class CloseMissedByStartTests: XCTestCase {
    func testALidClosedAfterTheStartWasAskedForGetsItsClose() {
        XCTAssertTrue(AppServices.closeMissedByStart(lidOpenWhenAsked: true, reading: .closed))
    }

    func testALidStillOpenNeedsNothing() {
        XCTAssertFalse(AppServices.closeMissedByStart(lidOpenWhenAsked: true, reading: .open))
    }

    func testALidAlreadyClosedWhenTheStartWasAskedForIsLeftAlone() {
        for reading: LidReading? in [.closed, .closedAtDesk, .closedDisplaysUnknown, .open, nil] {
            XCTAssertFalse(AppServices.closeMissedByStart(lidOpenWhenAsked: false, reading: reading), "\(String(describing: reading))")
        }
    }

    func testALidClosedAtADeskOrWithUnreadableDisplaysIsLeftAlone() {
        XCTAssertFalse(AppServices.closeMissedByStart(lidOpenWhenAsked: true, reading: .closedAtDesk))
        XCTAssertFalse(AppServices.closeMissedByStart(lidOpenWhenAsked: true, reading: .closedDisplaysUnknown))
    }

    /// The battery's end undid the close actions, and the charger brought
    /// the session back with the lid still closed (`WaitingSession`).
    func testASessionThatGoesOnUnderAClosedLidGetsItsClose() {
        let waited = WaitingSession(endsAt: Date(), needsPercent: nil)
        XCTAssertTrue(SessionManager.StartRequest.goOn(waited).runsMissedClose(lidOpenWhenAsked: false))
        XCTAssertFalse(SessionManager.StartRequest.asked(60).runsMissedClose(lidOpenWhenAsked: false))
        XCTAssertTrue(SessionManager.StartRequest.asked(60).runsMissedClose(lidOpenWhenAsked: true))
    }

    func testNoLidAtAllNeedsNothing() {
        XCTAssertFalse(AppServices.closeMissedByStart(lidOpenWhenAsked: true, reading: nil))
    }
}
