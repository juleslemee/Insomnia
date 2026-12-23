import Foundation

/// The level below which the battery ends a session, followed through that
/// session's readings (spec section 6).
///
/// Settings' end floor ends a session whose battery runs down to it. A
/// battery already below it when it began to drain never ran down to it:
/// the person started the session there, or pulled the charger there, and
/// wants the Mac awake now. Ended at once, with a closed lid then put to
/// sleep, the Mac locked itself moments after it was asked to stay awake.
/// Such a session runs down to `lowest` instead, until the battery is back
/// at Settings' floor.
///
/// On the charger no level ends a session, unless the battery drains there:
/// a small charger gives less than a busy Mac uses, and a Mac whose sleep is
/// held off cannot save itself when the battery is empty. `lowest` applies
/// then too; asleep, the Mac charges on that same charger.
struct EndFloor: Equatable, Sendable {
    /// The session ends as the battery reads 3%: a few minutes of work, and
    /// well before the Mac loses power.
    static let lowest = 4

    enum Level: Equatable, Sendable {
        /// No level ends the session: on the charger, or with the floor off.
        case off
        /// Settings' end floor.
        case settings(Int)
        /// The battery was already below Settings' floor when it began to
        /// drain.
        case lowStart(Int)
        /// On a charger that gives less than the Mac uses.
        case weakCharger(Int)

        /// The session ends below this level; 0 never ends it.
        var endsBelow: Int {
            switch self {
            case .off: 0
            case let .settings(floor), let .lowStart(floor), let .weakCharger(floor): floor
            }
        }
    }

    private struct Reading: Equatable {
        let percent: Int
        let isCharging: Bool
    }

    private var last: Reading?
    private var lowStart = false
    private var drainsOnCharger = false

    /// The level for a reading, `settings` being Settings' end floor. Every
    /// reading of the session goes through here, in order, the first one as
    /// the session starts. A level that cannot be read changes nothing.
    mutating func read(percent: Int?, isCharging: Bool, settings: Int) -> Level {
        let lowered = min(settings, Self.lowest)
        if let percent {
            if percent >= settings {
                lowStart = false
            } else if isCharging || last == nil {
                lowStart = true
            }
            if !isCharging {
                drainsOnCharger = false
            } else if let last, last.isCharging, percent != last.percent {
                drainsOnCharger = percent < last.percent
            }
            last = Reading(percent: percent, isCharging: isCharging)
        }
        guard settings > 0 else { return .off }
        if isCharging { return drainsOnCharger ? .weakCharger(lowered) : .off }
        return lowStart ? .lowStart(lowered) : .settings(settings)
    }
}

/// Spec section 6 decision table (plus the section 4 lid row), as a pure
/// function plus a small driver.
enum FloorRules {
    /// Why Low Power Mode is being switched on. The strongest cause is
    /// named when several hold: thermal, then battery, then lid.
    enum LowPowerCause: Equatable, Sendable {
        case battery
        case thermal
        case lid
    }

    enum Action: Equatable, Sendable {
        case enableLowPower(LowPowerCause)
        case disableLowPower
        case endSession(EndReason)
    }

    /// Ordered actions for the current inputs. `hot` says the thermal state
    /// read serious or critical earlier in the session and has not read
    /// nominal since (`FloorRuleDriver` keeps it).
    ///
    /// - battery below `endsBelow` (`EndFloor`): end session. 0 never
    ///   matches, so 0 turns the battery end off; Config keeps a non-zero
    ///   `endFloor` below `lowPowerFloor`.
    /// - thermal `critical` (if `thermalRules`): end session
    /// - battery present but unreadable on two consecutive reads while not
    ///   charging, with an end floor set: end session. The floor cannot be
    ///   applied to a level nobody can read, and the Mac is on a battery
    ///   that may be about to die. A desktop has no battery and no floor.
    /// - battery below `lowPowerFloor` while not charging, thermal
    ///   `serious`, or still `hot` at `fair` (if `thermalRules`, the latter
    ///   only with `thermalHoldUntilNominal`), or lid
    ///   closed (if `lowPowerOnLidClose`, charging or not): Low Power Mode on
    /// - none of the above while we set Low Power Mode: Low Power Mode off
    ///   ("charger connected", "thermal back to nominal", "lid opened")
    static func evaluate(
        battery: BatteryStatus,
        endsBelow: Int,
        isCharging: Bool,
        thermal: ProcessInfo.ThermalState,
        hot: Bool,
        lidClosed: Bool,
        lowPowerSetByUs: Bool,
        config: Config
    ) -> [Action] {
        let onBattery = !isCharging
        let percent = battery.percent
        if let p = percent, p < endsBelow {
            return [.endSession(.batteryFloor)]
        }
        if config.thermalRules, thermal == .critical {
            return [.endSession(.thermalCritical)]
        }
        if case let .unreadable(misses) = battery, onBattery, misses >= 2, config.endFloor > 0 {
            return [.endSession(.batteryUnreadable)]
        }
        let cause = lowPowerCause(percent: percent, isCharging: isCharging, thermal: thermal, hot: hot, lidClosed: lidClosed, config: config)
        if let cause, !lowPowerSetByUs { return [.enableLowPower(cause)] }
        if cause == nil, lowPowerSetByUs { return [.disableLowPower] }
        return []
    }

    /// The strongest cause that wants Low Power Mode right now (thermal,
    /// then battery, then lid), or nil when none holds. Independent of
    /// whether the mode is already on, so the driver can track which cause
    /// is keeping it on as the inputs change.
    ///
    /// The thermal cause holds at serious, and at fair while the Mac is
    /// still `hot` (with `thermalHoldUntilNominal`, on by default): switching
    /// the mode off at the first step down brings back the load that made
    /// it serious, and the mode goes on and off as the Mac heats up and
    /// cools down again. With the hold off it ends at fair, as before.
    static func lowPowerCause(
        percent: Int?,
        isCharging: Bool,
        thermal: ProcessInfo.ThermalState,
        hot: Bool,
        lidClosed: Bool,
        config: Config
    ) -> LowPowerCause? {
        if config.thermalRules, thermal == .serious || (config.thermalHoldUntilNominal && hot && thermal == .fair) { return .thermal }
        if let p = percent, !isCharging, p < config.lowPowerFloor { return .battery }
        if lidClosed, config.lowPowerOnLidClose { return .lid }
        return nil
    }
}

/// Applies `FloorRules` through the session manager (journal first) and
/// posts the spec section 9 notifications. A lid-caused change is logged
/// but not announced: the user just closed or opened the lid.
///
/// Announce rule for switching the mode off: the disable is announced iff
/// the cause that last held while Insomnia had the mode on was battery or
/// thermal, and silent iff it was the lid. The cause is refreshed on every
/// run while the mode is ours, so a takeover (lid-caused mode kept on by
/// the battery floor, or the reverse) changes which one the disable is
/// attributed to.
@MainActor
struct FloorRuleDriver {
    weak var manager: SessionManager?
    let notifier: any Notifying
    /// The cause that most recently held while Insomnia had the mode on,
    /// so the matching disable knows whether it is announced. Not
    /// journaled: after a relaunch the disable is announced as before.
    private let lastCause = LastCause()
    /// Whether the runs of this session have read serious or critical with
    /// no nominal since (`FloorRules.evaluate`'s `hot`). Not journaled:
    /// after a relaunch a Mac at fair counts as cooled down.
    private let heatLog = HeatLog()
    /// The level the battery ends this session below, reading by reading.
    /// Not journaled: after a relaunch the first reading counts as the
    /// session's start, so a battery already low runs down to
    /// `EndFloor.lowest`.
    private let endFloor = EndFloorLog()

    @MainActor
    private final class LastCause {
        var value: FloorRules.LowPowerCause?
    }

    @MainActor
    private final class EndFloorLog {
        var value = EndFloor()
        /// The low-battery notice this session has posted, so each reason
        /// is told once until the battery is back at Settings' floor.
        var told: EndFloor.Level?
    }

    @MainActor
    private final class HeatLog {
        var hot = false

        /// Records the state a run reads and returns whether the Mac
        /// counts as hot for that run.
        func read(_ thermal: ProcessInfo.ThermalState) -> Bool {
            switch thermal {
            case .serious, .critical: hot = true
            case .nominal: hot = false
            default: break
            }
            return hot
        }
    }

    init(manager: SessionManager, notifier: any Notifying) {
        self.manager = manager
        self.notifier = notifier
    }

    func run(battery: BatteryStatus, isCharging: Bool, thermal: ProcessInfo.ThermalState, lidClosed: Bool) async {
        guard let manager, manager.isActive, !Task.isCancelled else { return }
        let config = manager.config
        let percent = battery.percent
        let hot = heatLog.read(thermal)
        let level = endFloor.value.read(percent: percent, isCharging: isCharging, settings: config.endFloor)
        manager.noteEndFloor(level, percent: percent)
        let actions = FloorRules.evaluate(
            battery: battery,
            endsBelow: level.endsBelow,
            isCharging: isCharging,
            thermal: thermal,
            hot: hot,
            lidClosed: lidClosed,
            lowPowerSetByUs: manager.state.lowPowerSetByUs,
            config: config
        )
        // Track the effective cause while the mode is ours, not only at the
        // enable: another cause may have taken over since.
        if manager.state.lowPowerSetByUs,
           let cause = FloorRules.lowPowerCause(percent: percent, isCharging: isCharging, thermal: thermal, hot: hot, lidClosed: lidClosed, config: config) {
            lastCause.value = cause
        }
        tellLowBattery(level, percent: percent, ends: actions.contains(.endSession(.batteryFloor)), config: config)
        for action in actions {
            guard manager.isActive, !Task.isCancelled else { return }
            switch action {
            case let .enableLowPower(cause):
                guard await manager.setLowPower(true) else { continue }
                lastCause.value = cause
                guard manager.isActive, !Task.isCancelled else { return }
                switch cause {
                case .thermal:
                    let until = config.thermalHoldUntilNominal ? "stays on until it is back to nominal" : "is on until it cools down"
                    notifier.post(title: "Low Power Mode on", body: "Thermal state is \(PowerMonitor.name(thermal)). Low Power Mode \(until).")
                case .battery:
                    notifier.post(title: "Low Power Mode on", body: "Battery at \(percent ?? 0)%, below the \(config.lowPowerFloor)% floor.")
                case .lid:
                    Log.info("low power mode on (lid closed)")
                }
            case .disableLowPower:
                if await manager.setLowPower(false) {
                    let cause = lastCause.value
                    lastCause.value = nil
                    guard manager.isActive, !Task.isCancelled else { return }
                    switch cause {
                    case .lid:
                        Log.info("low power mode off (lid opened)")
                    case .thermal:
                        notifier.post(title: "Low Power Mode off", body: config.thermalRules ? "Thermal state is back to \(PowerMonitor.name(thermal))." : "Thermal rules are off.")
                    case .battery, nil:
                        notifier.post(title: "Low Power Mode off", body: isCharging ? "Charger connected." : "Back above the floor.")
                    }
                }
            case let .endSession(reason):
                await manager.end(reason: reason)
                guard manager.isActive, !Task.isCancelled else { return }
            }
        }
    }

    /// Says once that a session runs below Settings' end floor, and what
    /// ends it now. Nothing to say when this reading ends it: the end has
    /// its own notification.
    private func tellLowBattery(_ level: EndFloor.Level, percent: Int?, ends: Bool, config: Config) {
        guard let percent, percent < config.endFloor else {
            if percent != nil { endFloor.told = nil }
            return
        }
        guard !ends, endFloor.told != level,
              let body = BatteryWords.running(level, percent: percent, settings: config.endFloor) else { return }
        endFloor.told = level
        notifier.post(title: BatteryWords.lowTitle, body: body)
    }
}
