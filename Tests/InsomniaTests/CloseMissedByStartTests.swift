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

    func testNoLidAtAllNeedsNothing() {
        XCTAssertFalse(AppServices.closeMissedByStart(lidOpenWhenAsked: true, reading: nil))
    }
}
