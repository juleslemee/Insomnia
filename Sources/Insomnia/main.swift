import Foundation

// Entry point. One-shot command-line modes are answered here, before AppKit
// or SwiftUI start: the recovery agent's backstop mode execs the verified
// script (see BackstopCommand), backstop.sh borrows the app's kernel-level
// identity check (see ResumeFrozenCommand), which ends itself when its
// lifetime is up, and scripts drive the running app's session (see
// SessionCommandLine). Any other word is refused with the usage
// (LaunchArguments); none at all starts the menu bar app.
if let status = BackstopCommand.run(Array(CommandLine.arguments.dropFirst())) {
    exit(status)
}

if let output = ResumeFrozenCommand.run(Array(CommandLine.arguments.dropFirst()), endAfter: ResumeFrozenCommand.endProcess) {
    for line in output.lines { print(line) }
    exit(output.status)
}
if let output = SessionCommandLine.run(Array(CommandLine.arguments.dropFirst())) {
    for line in output.lines { print(line) }
    exit(output.status)
}
if let output = LaunchArguments.refusal(Array(CommandLine.arguments.dropFirst())) {
    for line in output.lines { fputs("\(line)\n", output.status == 0 ? stdout : stderr) }
    exit(output.status)
}

// The menu bar app, one copy at a time. The claim is held until the process
// ends (`OnlyCopy`).
let onlyCopy = OnlyCopy.claim(.fromEnvironment())
switch onlyCopy {
case .only:
    break
case let .running(pid):
    let line = OnlyCopy.runningLine(pid: pid)
    Log.info(line)
    fputs("\(line)\n", stderr)
    exit(1)
case let .unknown(reason):
    Log.error("could not check for another running copy: \(reason)")
}
InsomniaApp.main()
