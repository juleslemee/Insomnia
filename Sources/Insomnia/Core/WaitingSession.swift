import Foundation
import IOKit.pwr_mgt

/// A session the battery ended before its time, kept so that it goes on by
/// itself once the Mac has power again, until the end it had (spec section
/// 6). In memory only: a quit drops it, and so does the end of the process.
struct WaitingSession: Equatable, Sendable {
    let endsAt: Date
    /// The level the battery has to be back at. nil: being on the charger is
    /// enough. Set for a session that ran its battery down on the charger,
    /// which would only do so again.
    let needsPercent: Int?

    func canGoOn(battery: BatteryStatus, isCharging: Bool) -> Bool {
        guard isCharging else { return false }
        guard let needsPercent else { return true }
        return battery.percent.map { $0 >= needsPercent } ?? false
    }
}

/// Why and when the last session ended, for the menu.
struct EndedSession: Equatable, Sendable {
    let reason: EndReason
    let at: Date
    /// The level in force when the battery ended it.
    let level: EndFloor.Level?
}

/// The power source, followed while a session waits for it.
@MainActor
protocol PowerWatching: AnyObject {
    var battery: BatteryStatus { get }
    /// On the charger.
    var isCharging: Bool { get }
    var onChange: (() -> Void)? { get set }
    func start()
    func stop()
}

extension PowerMonitor: PowerWatching {}

/// A Mac whose power never changes. The default for every wiring that does
/// not pass the real one.
@MainActor
final class NoopPowerWatcher: PowerWatching {
    let battery: BatteryStatus = .none
    let isCharging = false
    var onChange: (() -> Void)?
    func start() {}
    func stop() {}
}

/// Keeps a Mac that woke for its charger awake while the session goes on.
///
/// Plugged in with the lid closed, macOS wakes for a few seconds, screen
/// off, and goes back to sleep. A start needs those seconds and a few more
/// (the recovery agent, pmset and its read-back).
protocol WakeHolding: Sendable {
    /// Holds the Mac awake for at most `seconds`; the returned call lets go.
    func hold(seconds: TimeInterval) -> @Sendable () -> Void
}

/// A `PreventSystemSleep` assertion, the one `caffeinate -s` holds: macOS
/// honors it on the charger, in such a wake too. It times out by itself, so
/// a start that hangs does not keep the Mac up.
struct IOPMWakeHold: WakeHolding {
    static let assertionName = "Insomnia: the session the battery ended goes on"

    func hold(seconds: TimeInterval) -> @Sendable () -> Void {
        var id: IOPMAssertionID = 0
        let properties: [String: Any] = [
            kIOPMAssertionTypeKey: kIOPMAssertionTypePreventSystemSleep,
            kIOPMAssertionLevelKey: IOPMAssertionLevel(kIOPMAssertionLevelOn),
            kIOPMAssertionNameKey: Self.assertionName,
            kIOPMAssertionTimeoutKey: IOPMDisplayAssertions.seconds(seconds),
            kIOPMAssertionTimeoutActionKey: kIOPMAssertionTimeoutActionRelease,
        ]
        let status = IOPMAssertionCreateWithProperties(properties as CFDictionary, &id)
        guard status == kIOReturnSuccess else {
            Log.error("wake hold: IOPMAssertionCreateWithProperties(PreventSystemSleep) returned \(status); the Mac may sleep before the session goes on, and goes on at its next wake")
            return {}
        }
        let held = id
        return { IOPMAssertionRelease(held) }
    }
}

/// Holds nothing. The default for every wiring that does not pass the real
/// one.
struct NoopWakeHold: WakeHolding {
    func hold(seconds: TimeInterval) -> @Sendable () -> Void { {} }
}

/// What Insomnia says about a low battery and about a session that ended by
/// itself. Pure, so the words can be tested.
enum BatteryWords {
    static let lowTitle = "Battery is low"
    static let goesOnTitle = "Session goes on"

    /// A session that runs below Settings' end floor, or nil when nothing
    /// about it is unusual.
    static func running(_ level: EndFloor.Level, percent: Int, settings: Int) -> String? {
        guard percent < settings else { return nil }
        switch level {
        case .off, .settings:
            return nil
        case let .lowStart(floor):
            return "Battery at \(percent)%: the session ends at \(floor - 1)% unless you plug in the charger."
        case let .weakCharger(floor):
            return "Battery at \(percent)% and falling on this charger: the session ends at \(floor - 1)%."
        }
    }

    /// Why the battery ended a session.
    static func fell(_ level: EndFloor.Level?, settings: Int) -> String {
        switch level {
        case let .lowStart(floor): "Battery fell below \(floor)%."
        case let .weakCharger(floor): "Battery fell below \(floor)%, the charger could not keep up."
        case .off, .settings, nil: "Battery fell below \(settings)%."
        }
    }

    /// What a waiting session waits for, `it` being what the sentence calls
    /// it: "The session goes on until 1:00 AM once you plug in the charger."
    static func goesOn(_ waiting: WaitingSession, it: String = "The session", now: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String {
        let end = SessionMath.formatEndTime(waiting.endsAt, now: now, calendar: calendar, locale: locale)
        let when = waiting.needsPercent.map { "once the battery is back at \($0)%" } ?? "once you plug in the charger"
        return "\(it) goes on until \(end) \(when)."
    }

    /// The menu's line on why the last session ended, or nil when there is
    /// nothing to tell: none has ended, the person ended it, or the menu's
    /// error line says why.
    static func ended(_ end: EndedSession?, settings: Int, now: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String? {
        guard let end else { return nil }
        let why: String
        switch end.reason {
        case .timer: why = "its time was up."
        case .thermalCritical: why = "the Mac got too hot."
        case .batteryUnreadable: why = "the battery could not be read."
        case .batteryFloor: why = "b" + fell(end.level, settings: settings).dropFirst()
        case .user, .quit, .backstop, .recoveryUnavailable, .startFailed: return nil
        }
        return "Session ended at \(SessionMath.formatPastTime(end.at, now: now, calendar: calendar, locale: locale)): \(why)"
    }
}
