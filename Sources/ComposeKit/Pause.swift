import Foundation

extension ContainerRecord {
  fileprivate var pauseFile: URL? {
    guard running, let project, let startIdentity else { return nil }
    return Project.runtimeFiles(project: project, id: id).appendingPathComponent(
      "paused-\(startIdentity)")
  }

  var paused: Bool {
    guard let pauseFile else { return false }
    return FileManager.default.fileExists(atPath: pauseFile.path)
  }
}

extension Engine {
  func changePause(_ records: [ContainerRecord], pause: Bool) throws {
    let selected = records.filter { $0.paused != pause }
    if cli.dryRun {
      for item in selected {
        cli.report(pause ? .pause : .unpause, .container(item.id)) {
          if !cli.progressMode.replacesNativeOutput {
            warn("[dry-run] \(pause ? "pause" : "unpause") \(item.id)")
          }
        }
      }
      return
    }
    if !pause {
      for item in selected { try resume(item) }
      return
    }
    for item in selected { try controlWorkers(item, mode: "check") }
    var attempted: [ContainerRecord] = []
    do {
      for item in selected {
        try cli.report(.pause, .container(item.id)) {
          try confirmStart(item)
          guard let marker = item.pauseFile else {
            throw ComposeError("cannot identify container start for \(item.id)")
          }
          try RuntimeFile(location: marker, contents: Data(), mode: 0o600).install()
          attempted.append(item)
          try sendPauseSignal("STOP", to: item)
          try controlWorkers(item, mode: "freeze")
          project.recordEvent("pause", for: item)
        }
      }
    } catch {
      for item in attempted.reversed() {
        do { try resume(item) } catch {
          warn("could not resume \(item.id). Retry unpause after checking the guest")
        }
      }
      throw error
    }
  }

  func resume(_ item: ContainerRecord) throws {
    try cli.report(.unpause, .container(item.id)) {
      if cli.dryRun {
        if !cli.progressMode.replacesNativeOutput { warn("[dry-run] unpause \(item.id)") }
        return
      }
      try controlWorkers(item, mode: "thaw")
      try confirmStart(item)
      try sendPauseSignal("CONT", to: item)
      if let marker = item.pauseFile { try FileManager.default.removeItem(at: marker) }
      project.recordEvent("unpause", for: item)
    }
  }

  private func sendPauseSignal(_ signal: String, to item: ContainerRecord) throws {
    let arguments = ["kill", "--signal", signal, "--", item.id]
    if options.command == "commit" {
      _ = try cli.capture(arguments)
    } else {
      try cli.runProgressCommand(arguments)
    }
  }

  private func confirmStart(_ item: ContainerRecord) throws {
    guard let instance = item.startIdentity, let current = try currentContainer(item),
      current.running, current.startIdentity == instance
    else { throw ComposeError("container \(item.id) changed before \(options.command)") }
  }

  private func controlWorkers(_ item: ContainerRecord, mode: String) throws {
    try confirmStart(item)
    let args = [
      "exec", "--user", "0", "--workdir", "/", item.id, "/bin/sh", "-ec",
      Self.freezer, "compose-pause", mode,
    ]
    do {
      _ = try cli.capture(args, discardOutput: true)
    } catch {
      throw ComposeError(
        "cannot \(mode) workers in \(item.id). Pause requires /bin/sh, mkdir, rmdir and a writable, flat cgroup v2 hierarchy"
      )
    }
  }

  // Apple starts new exec processes in PID 1's cgroup. Freezing that group would
  // also freeze the command needed to unpause the service.
  private static let freezer = #"""
    cd /sys/fs/cgroup
    group=container-compose.pause
    case "$1" in
      check)
        command -v mkdir >/dev/null
        command -v rmdir >/dev/null
        test -w cgroup.freeze && test -w cgroup.procs || exit 1
        for child in */; do
          if [ -d "$child" ]; then exit 1; fi
        done
        ;;
      freeze)
        mkdir "$group"
        echo 1 >"$group/cgroup.freeze"
        pass=0
        while [ "$pass" -lt 20 ]; do
          moved=0
          while read -r pid; do
            case "$pid" in 1|"$$") continue ;; esac
            echo "$pid" >"$group/cgroup.procs" || test ! -d "/proc/$pid"
            moved=1
          done <cgroup.procs
          if [ "$moved" = 0 ]; then
            while read -r key value; do
              if [ "$key" = frozen ] && [ "$value" = 1 ]; then exit 0; fi
            done <"$group/cgroup.events"
          fi
          pass=$((pass + 1))
        done
        exit 1
        ;;
      thaw)
        if [ -d "$group" ]; then
          while read -r pid; do
            echo "$pid" >cgroup.procs || test ! -d "/proc/$pid"
          done <"$group/cgroup.procs"
          rmdir "$group"
        fi
        ;;
    esac
    """#
}
