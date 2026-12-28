import Foundation

struct CommitChanges {
  private var settings: Object
  private let originalHealthcheck: Object
  private var command: [String]?
  private var entrypoint: [String]?

  init(_ settings: Object) {
    self.settings = settings
    originalHealthcheck = settings["Healthcheck"]?.object ?? [:]
  }

  mutating func applying(_ instructions: [String]) throws -> Object {
    for instruction in instructions { try apply(instruction) }
    if let entrypoint, !entrypoint.isEmpty {
      settings["Entrypoint"] = .array(entrypoint.map(Value.string))
      settings["Cmd"] = nil
    }
    if let command, !command.isEmpty || entrypoint?.isEmpty != true {
      settings["Cmd"] = command.isEmpty ? nil : .array(command.map(Value.string))
    }
    return settings
  }

  private mutating func apply(_ line: String) throws {
    let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
    guard fields.count == 2, !line.contains(where: \.isNewline), !line.contains("\0") else {
      throw ComposeError("--change expects a single Dockerfile instruction with a value")
    }
    let key = fields[0].uppercased()
    let value = fields[1].trimmingCharacters(in: .whitespaces)
    let invalid = ComposeError("invalid --change \(key) instruction")
    guard !value.isEmpty else { throw invalid }
    let environment = (settings["Env"]?.strings ?? []).reduce(into: [String: String]()) {
      env, item in
      if let equal = item.firstIndex(of: "=") {
        env[String(item[..<equal])] = String(item[item.index(after: equal)...])
      }
    }
    var words = CommitWords(value, environment: environment, invalid: invalid)

    switch key {
    case "CMD", "ENTRYPOINT":
      let shell = settings["Shell"]?.strings ?? []
      let arguments =
        try Self.jsonList(value, invalid: invalid) ?? (shell.isEmpty ? ["/bin/sh", "-c"] : shell)
        + [value]
      if key == "CMD" {
        command = arguments
      } else {
        entrypoint = arguments
      }
    case "ENV", "LABEL":
      guard let first = try words.next(), !first.isEmpty else { throw invalid }
      let assignments: [(String, String)]
      if first.contains("=") {
        assignments = try ([first] + words.words()).map { word in
          guard let separator = word.firstIndex(of: "="), separator != word.startIndex else {
            throw invalid
          }
          return (String(word[..<separator]), String(word[word.index(after: separator)...]))
        }
      } else {
        guard value.contains(where: \.isWhitespace) else { throw invalid }
        assignments = [(first, try words.remainder())]
      }
      if key == "LABEL" {
        for (name, text) in assignments { settings["Labels", default: [:]][name] = .string(text) }
      } else {
        var env = settings["Env"]?.strings ?? []
        for (name, text) in assignments {
          let entry = name + "=" + text
          if let index = env.firstIndex(where: { $0.hasPrefix(name + "=") }) {
            env[index] = entry
          } else {
            env.append(entry)
          }
        }
        settings["Env"] = .array(env.map(Value.string))
      }
    case "USER": settings["User"] = .string(try words.remainder())
    case "STOPSIGNAL":
      let signal = try words.remainder()
      guard (Int(signal) ?? 0) > 0 || (try? lifecycleSignal(signal)) != nil else { throw invalid }
      settings["StopSignal"] = .string(signal)
    case "WORKDIR":
      let path = try words.remainder()
      let previous = settings["WorkingDir"]?.string ?? "/"
      let absolute = path.hasPrefix("/") ? path : previous + "/" + path
      settings["WorkingDir"] = .string(cleanContainerPath(absolute))
    case "EXPOSE":
      let ports = try words.words().flatMap { $0.split(whereSeparator: \.isWhitespace) }
      guard !ports.isEmpty else { throw invalid }
      var exposed = settings["ExposedPorts"]?.object ?? [:]
      for port in ports {
        let pair = port.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(pair.count) else { throw invalid }
        let proto = pair.count == 2 ? pair[1].lowercased() : "tcp"
        guard ["tcp", "udp", "sctp"].contains(proto),
          let range = containerPortRange(String(pair[0]), minimum: 0)
        else { throw invalid }
        for number in range { exposed["\(number)/\(proto)"] = [:] }
      }
      settings["ExposedPorts"] = .object(exposed)
    case "VOLUME":
      let paths: [String]
      if let items = try Self.jsonList(value, invalid: invalid) {
        paths = try items.map { item in
          var path = CommitWords(item, environment: environment, invalid: invalid)
          return try path.remainder()
        }
      } else {
        paths = try words.words()
      }
      guard !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty }) else { throw invalid }
      for path in paths { settings["Volumes", default: [:]][path] = [:] }
    case "ONBUILD":
      let trigger = value.prefix { !$0.isWhitespace }.uppercased()
      guard !["ONBUILD", "FROM", "MAINTAINER"].contains(trigger) else { throw invalid }
      let triggers = settings["OnBuild"]?.array ?? []
      settings["OnBuild"] = .array(triggers + [.string(value)])
    case "HEALTHCHECK":
      let check = try Self.healthCheck(value, invalid: invalid)
      settings["Healthcheck"] = .object(originalHealthcheck.merging(check.object) { _, new in new })
    default: throw ComposeError("unsupported --change instruction \(key)")
    }
  }

  private static func jsonList(_ text: String, invalid: ComposeError) throws -> [String]? {
    guard text.hasPrefix("[") else { return nil }
    guard let items = try? JSONDecoder().decode([String].self, from: Data(text.utf8)),
      items.allSatisfy({ !$0.contains("\0") })
    else { throw invalid }
    return items
  }

  private static func healthCheck(_ value: String, invalid: ComposeError) throws -> Value {
    var remaining = value[...]
    var check: Object = [:]
    var seen = Set<String>()
    let durations = [
      "--interval": "Interval", "--timeout": "Timeout",
      "--start-period": "StartPeriod", "--start-interval": "StartInterval",
    ]
    while remaining.hasPrefix("--") {
      let flag = remaining.prefix { !$0.isWhitespace }
      remaining = remaining[flag.endIndex...].drop(while: \.isWhitespace)
      let pair = flag.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let name = String(pair[0])
      guard pair.count == 2, seen.insert(name).inserted else { throw invalid }
      if name == "--retries" {
        guard let count = Int(pair[1]), count >= 0 else { throw invalid }
        if count > 0 { check["Retries"] = .int(count) }
      } else {
        guard let field = durations[name], let nanos = GoDuration.nanoseconds(String(pair[1])),
          nanos == 0 || nanos >= 1_000_000
        else { throw invalid }
        if nanos > 0 { check[field] = .int(Int(nanos)) }
      }
    }
    if remaining.uppercased() == "NONE" { return ["Test": ["NONE"]] }
    let fields = remaining.split(maxSplits: 1, whereSeparator: \.isWhitespace)
    guard fields.count == 2, fields[0].uppercased() == "CMD" else { throw invalid }
    let command = String(fields[1])
    if let args = try jsonList(command, invalid: invalid) {
      guard !args.isEmpty else { throw invalid }
      check["Test"] = .array(["CMD"] + args.map(Value.string))
    } else {
      check["Test"] = ["CMD-SHELL", .string(command)]
    }
    return .object(check)
  }
}
