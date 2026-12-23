import Darwin
import Foundation

/// The words after the program's name that no command-line mode took.
///
/// Anything unknown used to open the menu bar app. A `--help` typed in a
/// terminal then left a second copy running beside the first, with an icon
/// and a session of its own over the same files.
enum LaunchArguments {
    static let usage = """
    usage: Insomnia --session start <seconds> | extend <seconds> | end | status
    Without arguments the menu bar app opens.
    """

    /// What to print instead of opening the app, or nil to open it.
    /// macOS and Xcode pass settings of their own, a word with one dash and
    /// its value (`-AppleLanguages (en)`, `-NSQuitAlwaysKeepsWindows NO`), or
    /// `-psn_0_123`, and the app opens with those.
    static func refusal(_ arguments: [String]) -> SessionCommandLine.Output? {
        guard let first = arguments.first else { return nil }
        if ["--help", "-help", "-h", "help"].contains(first) {
            return SessionCommandLine.Output(lines: [usage], status: 0)
        }
        let isSetting = first.hasPrefix("-") && !first.hasPrefix("--") && arguments.count > 1
        if isSetting || first.hasPrefix("-psn_") { return nil }
        return SessionCommandLine.Output(lines: ["Insomnia: unknown argument \(first)", usage], status: SessionCommandLine.usageStatus)
    }
}

/// One menu bar app per support directory. Two would share one session.json
/// and one journal, each with its own idea of whether a session runs.
///
/// A lock the kernel frees when the process ends, on a file of its own that
/// is never unlinked (`Paths.appLock`). The recovery lock is not it: that one
/// is held for a transaction at a time.
enum OnlyCopy {
    enum Claim {
        /// This is the only copy, for as long as the handle lives.
        case only(RecoveryLockHandle)
        /// Another copy runs; its pid if the file names it.
        case running(pid: Int32?)
        /// The lock could not be tried. The app opens as it always did.
        case unknown(String)
    }

    /// Waits up to `timeout` for a copy that is just quitting, as when the
    /// app is opened again right after a quit.
    static func claim(_ paths: Paths, timeout: TimeInterval = 5, wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Claim {
        do {
            _ = try OwnerOnly.createDirectory(paths.appSupport)
            let lock = RecoveryLock(url: paths.appLock)
            var waited: TimeInterval = 0
            while true {
                if let handle = try lock.tryAcquire() {
                    // Only read to name the running copy.
                    try? Data("\(getpid())\n".utf8).write(to: paths.appLock, options: [])
                    return .only(handle)
                }
                guard waited < timeout else { break }
                wait(0.1)
                waited += 0.1
            }
            let text = (try? String(contentsOf: paths.appLock, encoding: .utf8)) ?? ""
            return .running(pid: Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    static func runningLine(pid: Int32?) -> String {
        "Insomnia is already running\(pid.map { " (pid \($0))" } ?? ""), so this copy did not open"
    }
}
