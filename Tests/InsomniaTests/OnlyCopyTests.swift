import XCTest
@testable import Insomnia

/// An unknown argument used to open the menu bar app: on Dec 22, 2026 an
/// `Insomnia --help` left a second copy running beside the first, and that
/// one then held the session.
final class LaunchArgumentsTests: XCTestCase {
    func testNoArgumentsOpenTheApp() {
        XCTAssertNil(LaunchArguments.refusal([]))
    }

    func testHelpPrintsTheUsageAndOpensNothing() {
        for word in ["--help", "-h", "-help", "help"] {
            XCTAssertEqual(LaunchArguments.refusal([word]), SessionCommandLine.Output(lines: [LaunchArguments.usage], status: 0), word)
        }
    }

    func testAnUnknownWordIsRefusedByName() {
        for words in [["--sessions", "status"], ["status"], ["--version"], ["-v"], ["-version"], [""], ["start", "60"]] {
            let output = LaunchArguments.refusal(words)
            XCTAssertEqual(output?.status, 64, "\(words)")
            XCTAssertEqual(output?.lines.first, "Insomnia: unknown argument \(words[0])")
            XCTAssertEqual(output?.lines.last, LaunchArguments.usage)
        }
    }

    /// What Finder, launchd, `open --args` and Xcode may hand an app.
    func testMacOSSettingsStillOpenTheApp() {
        for words in [["-AppleLanguages", "(en)"], ["-NSDocumentRevisionsDebugMode", "YES"], ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"], ["-psn_0_12345"]] {
            XCTAssertNil(LaunchArguments.refusal(words), "\(words)")
        }
    }
}

/// One menu bar app per support directory, held by a kernel lock.
final class OnlyCopyTests: XCTestCase {
    private let home = TempHome()

    override func tearDown() { home.destroy() }

    private func claim(timeout: TimeInterval = 0, wait: (TimeInterval) -> Void = { _ in }) -> OnlyCopy.Claim {
        OnlyCopy.claim(home.paths, timeout: timeout, wait: wait)
    }

    func testASecondCopyIsToldWhichOneRuns() throws {
        guard case let .only(first) = claim() else { return XCTFail("the first copy was refused") }
        defer { first.release() }
        guard case let .running(pid) = claim() else { return XCTFail("a second copy opened") }
        XCTAssertEqual(pid, getpid())
        XCTAssertEqual(OnlyCopy.runningLine(pid: 42), "Insomnia is already running (pid 42), so this copy did not open")
        XCTAssertEqual(OnlyCopy.runningLine(pid: nil), "Insomnia is already running, so this copy did not open")
    }

    /// Opened again right after a quit: the old copy is still going.
    func testACopyThatIsJustQuittingIsWaitedFor() {
        guard case let .only(old) = claim() else { return XCTFail("the first copy was refused") }
        var waits = 0
        let next = claim(timeout: 5) { _ in
            waits += 1
            if waits == 3 { old.release() }
        }
        guard case let .only(handle) = next else { return XCTFail("gave up on a copy that was quitting") }
        XCTAssertEqual(waits, 3)
        handle.release()
    }

    func testTheWaitIsBounded() {
        guard case let .only(old) = claim() else { return XCTFail("the first copy was refused") }
        defer { old.release() }
        var waited: TimeInterval = 0
        guard case .running = claim(timeout: 5, wait: { waited += $0 }) else { return XCTFail("a second copy opened") }
        XCTAssertEqual(waited, 5, accuracy: 0.2)
    }

    /// The lock goes with the process, and is no other lock of Insomnia's.
    func testTheLockIsItsOwnAndEndsWithItsHolder() throws {
        guard case let .only(first) = claim() else { return XCTFail("the first copy was refused") }
        XCTAssertNotEqual(home.paths.appLock, home.paths.recoveryLock)
        let recovery = try XCTUnwrap(RecoveryLock(url: home.paths.recoveryLock).tryAcquire())
        recovery.release()
        first.release()
        guard case let .only(second) = claim() else { return XCTFail("a lock nobody holds refused a copy") }
        second.release()
    }

    /// A folder that cannot be made is no reason not to open.
    func testALockThatCannotBeTriedIsNotARefusal() throws {
        let file = home.paths.appSupport.appendingPathComponent("a-file")
        try Data().write(to: file)
        let claim = OnlyCopy.claim(Paths(root: file.appendingPathComponent("below")), timeout: 0) { _ in }
        guard case .unknown = claim else { return XCTFail("\(claim)") }
    }
}
