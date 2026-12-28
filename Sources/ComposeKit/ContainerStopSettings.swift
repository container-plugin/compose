struct ContainerStopSettings {
  let seconds: Int
  let signal: String?

  init(_ config: Value) throws {
    let raw = config["stop_grace_period"]
    let text = raw.string ?? ""
    let negative = text.hasPrefix("-")
    let magnitude = negative ? .string(String(text.dropFirst())) : raw
    let duration = try durationSeconds(magnitude, fallback: 10).rounded(.towardZero)
    guard let wholeSeconds = Int(exactly: duration) else {
      throw ComposeError("invalid stop_grace_period '\(text)'")
    }
    seconds = negative ? -wholeSeconds : wholeSeconds
    signal = try config["stop_signal"].string.map(lifecycleSignal)
  }

  init(_ record: ContainerRecord, fallback: Value) throws {
    guard let stored = record.labels[Label.stopTimeout] else {
      self = try ContainerStopSettings(fallback)
      return
    }
    guard let seconds = Int(stored) else {
      throw ComposeError("container \(record.id) has an invalid stop timeout label")
    }
    self.seconds = seconds
    signal = try record.labels[Label.stopSignal].map(lifecycleSignal)
  }

  func arguments(for id: String, timeout: Int32) -> [String] {
    var arguments = ["stop", "--time", String(timeout)]
    if let signal { arguments += ["--signal", signal] }
    return arguments + ["--", id]
  }
}

func lifecycleSignal(_ value: String) throws -> String {
  let normalized = value.uppercased()
  let name = normalized.hasPrefix("SIG") ? String(normalized.dropFirst(3)) : normalized
  if let number = Int32(name), (1...31).contains(number) || (34...64).contains(number) {
    return String(number)
  }
  if linuxSignals.contains(name) { return normalized }
  if let match = name.wholeMatch(of: #/(?<direction>RTMIN\+|RTMAX-)(?<offset>[0-9]+)/#),
    let offset = Int32(match.output.offset), (1...30).contains(offset)
  {
    return String(match.output.direction == "RTMIN+" ? 34 + offset : 64 - offset)
  }
  throw ComposeError("invalid signal: \(value)")
}

private let linuxSignals: Set<String> = [
  "ABRT", "ALRM", "BUS", "CHLD", "CLD", "CONT", "FPE", "HUP", "ILL", "INT", "IO", "IOT",
  "KILL", "PIPE", "POLL", "PROF", "PWR", "QUIT", "RTMAX", "RTMIN", "SEGV", "STKFLT", "STOP",
  "SYS", "TERM", "TRAP", "TSTP", "TTIN", "TTOU", "URG", "USR1", "USR2", "VTALRM", "WINCH",
  "XCPU", "XFSZ",
]
