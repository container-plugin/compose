import Foundation

extension Normalizer {
  static func splitCommand(_ text: String) throws -> [String] {
    enum Quote { case single, double, backtick, substitution }
    var arguments: [String] = []
    var argument = ""
    var quote: Quote?
    var escaped = false
    var hasArgument = false
    guard !text.contains("\0") else { throw ComposeError("command contains NUL") }

    for scalar in text.unicodeScalars {
      if escaped {
        argument.unicodeScalars.append(scalar == "n" ? "\n" : scalar == "t" ? "\t" : scalar)
        escaped = false
        hasArgument = true
        continue
      }
      switch (quote, scalar) {
      case (.single, "'"), (.double, "\""):
        quote = nil
        hasArgument = true
        continue
      case (.backtick, "`"), (.substitution, ")"):
        quote = nil
      case (.substitution, "("), (nil, ")"):
        throw ComposeError("command has unmatched parentheses")
      case (.single, "\\"):
        break
      case (_, "\\"):
        escaped = true
        continue
      case (nil, "'"):
        quote = .single
        continue
      case (nil, "\""):
        quote = .double
        continue
      case (nil, "`"):
        quote = .backtick
      case (nil, "("):
        guard argument.hasSuffix("$") else {
          throw ComposeError("command has unmatched parentheses")
        }
        quote = .substitution
      case (nil, " "), (nil, "\t"), (nil, "\n"), (nil, "\r"):
        if hasArgument { arguments.append(argument) }
        argument = ""
        hasArgument = false
        continue
      case (nil, ";"), (nil, "&"), (nil, "|"), (nil, "<"), (nil, ">"):
        if hasArgument
          && !(scalar == ">" && argument.first?.isASCII == true && argument.first?.isNumber == true)
        {
          arguments.append(argument)
        }
        return arguments
      default:
        break
      }
      argument.unicodeScalars.append(scalar)
      hasArgument = true
    }
    guard quote == nil, !escaped else {
      throw ComposeError("command has an unclosed quote or trailing escape")
    }
    if hasArgument { arguments.append(argument) }
    return arguments
  }
}

extension Normalization {
  func command(_ value: Value) throws -> Value {
    switch value {
    case .null:
      return .null
    case .string(let text):
      do { return .array(try Normalizer.splitCommand(text).map(Value.string)) } catch let failure {
        throw error(failure.localizedDescription)
      }
    case .array:
      return try strings(value)
    default:
      throw error("must be a command string or a list of arguments")
    }
  }

  func mode(_ value: Value, prefixed: Bool = true) throws -> Int {
    let range = 0...Int(UInt32.max)
    if case .int = value { return try integer(value, range: range) }
    let text = try string(value)
    let prefixes = ["0x": 16, "0b": 2, "0o": 8]
    let radix = prefixed ? prefixes[String(text.prefix(2)).lowercased()] : nil
    let digits = radix == nil ? text[...] : text.dropFirst(2)
    guard let number = Int(digits, radix: radix ?? 8), range.contains(number) else {
      throw error("must be an octal mode that fits in 32 bits")
    }
    return number
  }

  func number(_ value: Value) throws -> Double {
    guard let text = value.string, let result = Double(text), result.isFinite else {
      throw error("must be a finite number")
    }
    return result
  }

  func bytes(_ value: Value) throws -> Int {
    let text = try scalar(value)
    if let amount = Int(text) { return amount }
    let bytePattern =
      #/(?<amount>[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?<exponent>[eE][+-]?[0-9]+)? ?(?<unit>[A-Za-z]*)/#
    guard let match = text.wholeMatch(of: bytePattern) else { throw error("must be a byte size") }
    let unit = match.output.unit.lowercased()
    let power: Int
    if unit.isEmpty || unit == "b" {
      power = 0
    } else if let suffix = unit.first, let index = "kmgtp".firstIndex(of: suffix),
      ["", "b", "ib"].contains(String(unit.dropFirst()))
    {
      power = "kmgtp".distance(from: "kmgtp".startIndex, to: index) + 1
    } else {
      throw error("has an unknown byte size unit \(unit.debugDescription)")
    }
    let decimal = String(match.output.amount) + (match.output.exponent.map(String.init) ?? "")
    guard let amount = Double(decimal),
      let bytes = Int(exactly: (amount * pow(1024, Double(power))).rounded(.towardZero)),
      power > 0 || Double(bytes) == amount
    else { throw error("must resolve to a whole byte size that fits in 64 bits") }
    return bytes
  }

  private func durationNanoseconds(_ value: Value) throws -> Int {
    let text = try string(value)
    let signed = text.hasPrefix("-") || text.hasPrefix("+")
    var rest = signed ? text.dropFirst() : text[...]
    if rest == "0" { return 0 }
    let component =
      #/(?<whole>[0-9]*)(?:\.(?<fraction>[0-9]*))?(?<unit>ns|us|\u{00b5}s|\u{03bc}s|ms|s|m|h|d|w)/#
    let second = 1_000_000_000
    let minute = 60 * second
    let hour = 60 * minute
    let units = [
      "ns": 1, "us": 1_000, "\u{00b5}s": 1_000, "\u{03bc}s": 1_000, "ms": 1_000_000,
      "s": second, "m": minute, "h": hour, "d": 24 * hour, "w": 168 * hour,
    ]
    guard !rest.isEmpty else { throw error("must be a duration") }
    var total = 0
    while !rest.isEmpty {
      guard let match = rest.prefixMatch(of: component),
        !match.output.whole.isEmpty || match.output.fraction?.isEmpty == false,
        let whole = Int(match.output.whole.isEmpty ? "0" : String(match.output.whole)),
        let unit = units[String(match.output.unit)]
      else { throw error("must be a duration such as 1m30s") }
      let (scaled, productOverflow) = whole.multipliedReportingOverflow(by: unit)
      let fractionText = match.output.fraction?.prefix(19) ?? ""
      let fractional = Double("0." + fractionText) ?? 0
      let (term, termOverflow) = scaled.addingReportingOverflow(Int(fractional * Double(unit)))
      let (sum, sumOverflow) = total.addingReportingOverflow(term)
      guard !productOverflow, !termOverflow, !sumOverflow else {
        throw error("duration exceeds the 64-bit nanosecond range")
      }
      total = sum
      rest = rest[match.range.upperBound...]
    }
    return text.hasPrefix("-") ? -total : total
  }

  func duration(_ value: Value) throws -> Value {
    let nanoseconds = try durationNanoseconds(value)
    let total = abs(nanoseconds)
    if total == 0 { return "0s" }
    let second = 1_000_000_000
    let minute = 60 * second
    let hour = 60 * minute

    func decimal(_ count: Int, unit: Int, places: Int) -> String {
      let integer = String(count / unit)
      let fractional = count % unit
      guard fractional != 0 else { return integer }
      let digits = String(fractional)
      let padded = String(repeating: "0", count: places - digits.count) + digits
      return integer + "." + String(padded.reversed().drop(while: { $0 == "0" }).reversed())
    }

    let rendering: String
    switch total {
    case ..<1_000: rendering = "\(total)ns"
    case ..<1_000_000: rendering = decimal(total, unit: 1_000, places: 3) + "\u{00b5}s"
    case ..<second: rendering = decimal(total, unit: 1_000_000, places: 6) + "ms"
    default:
      let hours = total / hour
      let minutes = total % hour / minute
      rendering =
        (hours > 0 ? "\(hours)h" : "") + (hours > 0 || minutes > 0 ? "\(minutes)m" : "")
        + decimal(total % minute, unit: second, places: 9) + "s"
    }
    return .string((nanoseconds < 0 ? "-" : "") + rendering)
  }

  func validateMemorySizes(_ service: Value) throws {
    let resources = service["deploy"]["resources"]
    for (field, value) in [
      ("mem_limit", service["mem_limit"]), ("mem_reservation", service["mem_reservation"]),
      ("shm_size", service["shm_size"]), ("build.shm_size", service["build"]["shm_size"]),
      ("deploy.resources.limits.memory", resources["limits"]["memory"]),
      ("deploy.resources.reservations.memory", resources["reservations"]["memory"]),
    ] {
      if let size = value.int, size < 0 { throw at(field).error("must not be negative") }
      if case .double(let size) = value, size < 0 { throw at(field).error("must not be negative") }
    }
  }

  private func resourceInteger(_ value: Value, key: String) throws -> Int {
    switch key {
    case "cpu_percent":
      return try integer(.double(number(value)), range: 0...100)
    case "cpu_count":
      return try integer(value, range: 0...Int.max)
    case "oom_score_adj":
      return try integer(value, range: -1000...1000)
    case "cpu_rt_period", "cpu_rt_runtime":
      if case .string(let text) = value, Int(text) == nil {
        let nanos = try durationNanoseconds(value)
        guard nanos.isMultiple(of: 1_000) else { throw error("must resolve to whole microseconds") }
        return nanos / 1_000
      }
    default: break
    }
    if case .double(let number) = value {
      return try integer(.double(number.rounded(.towardZero)))
    }
    return try integer(value)
  }

  func normalizeResources(_ fields: inout Object) throws {
    for key in ["mem_limit", "mem_reservation", "memswap_limit", "shm_size"] {
      try apply(key, &fields) {
        let n = try $0.bytes($1)
        return n == 0 ? nil : .string(String(n))
      }
    }
    for key in [
      "cpu_count", "cpu_percent", "cpu_period", "cpu_quota", "cpu_rt_period", "cpu_rt_runtime",
      "cpu_shares",
      "oom_score_adj", "pids_limit",
    ] {
      try apply(key, &fields) {
        let n = try $0.resourceInteger($1, key: key)
        return n == 0 ? nil : .int(n)
      }
    }
    try apply("cpus", &fields) { try $0.nonzeroFloat32($1) }
    try apply("stop_grace_period", &fields) { try $0.duration($1) }
    try apply("blkio_config", &fields) { try $0.blkio($1) }
    try apply("logging", &fields) { field, value in
      var config = try field.mapping(value)
      if config["driver"] == "" { config["driver"] = nil }
      try field.apply("options", &config) {
        let entries = try $0.keyValues($1)
        return entries.isEmpty ? nil : .object(entries)
      }
      return .object(config)
    }
  }

  func nonzeroFloat32(_ value: Value) throws -> Value? {
    let rounded = Float(try number(value))
    guard rounded.isFinite, let number = Double(String(rounded)) else {
      throw error("must be a finite 32-bit floating-point number")
    }
    return number == 0 ? nil : .double(number)
  }

  func blkio(_ value: Value) throws -> Value {
    var fields = try mapping(value)
    for key in [
      "weight_device", "device_read_bps", "device_write_bps", "device_read_iops",
      "device_write_iops",
    ] {
      try apply(key, &fields) {
        try $0.mapList($1) { entry, value in
          var limits = try entry.mapping(value)
          // Docker config JSON uses uppercase keys for blkio device entries.
          if let source = limits.removeValue(forKey: "path") ?? limits["Path"] {
            limits["Path"] = .string(try entry.at("path").string(source, nonempty: true))
          }
          if let weight = limits.removeValue(forKey: "weight") ?? limits["Weight"] {
            limits["Weight"] = .int(
              try entry.at("weight").integer(weight, range: 0...Int(UInt16.max)))
          }
          if let rate = limits.removeValue(forKey: "rate") ?? limits["Rate"] {
            limits["Rate"] = .string(String(try entry.at("rate").bytes(rate)))
          }
          return .object(limits)
        }
      }
    }
    try apply("weight", &fields) { .int(try $0.integer($1, range: 0...Int(UInt16.max))) }
    return .object(fields)
  }

  func healthcheck(_ value: Value) throws -> Value {
    if modelOnly { return value }
    var fields = try mapping(value)
    try apply("test", &fields) { field, value in
      if case .string = value { return ["CMD-SHELL", .string(try field.string(value))] }
      let argv = try field.strings(value)
      guard let program = argv.array.first else { return nil }
      guard ["NONE", "CMD", "CMD-SHELL"].contains(program) else {
        throw field.error("must start with NONE, CMD, or CMD-SHELL")
      }
      return argv
    }
    for key in ["interval", "timeout", "start_period", "start_interval"] {
      try apply(key, &fields) { try $0.duration($1) }
    }
    try apply("disable", &fields) { try $0.boolean($1) ? true : nil }
    try apply("retries", &fields) { .int(try $0.integer($1, range: 0...Int.max)) }
    return .object(fields)
  }
}
