import ComposeKit
import Darwin
import Foundation

// A plugin can inherit ignored or blocked signals across the launcher's exec.
var interrupts = sigset_t()
sigemptyset(&interrupts)
for number in [SIGINT, SIGTERM] {
  signal(number, SIG_DFL)
  sigaddset(&interrupts, number)
}
sigprocmask(SIG_UNBLOCK, &interrupts, nil)

exit(await Compose.run(Array(CommandLine.arguments.dropFirst())))
