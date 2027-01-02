import Foundation

struct CommandSpec: Sendable {
  let name: String
  let summary: String
  let usage: String
  let options: [Flag]
  let aliases: [String]
  let hidden: Bool

  struct Flag: Sendable {
    let key: String
    let short: String?
    let argument: String?

    init(_ definition: Substring) {
      let parts = definition.split(separator: "=", maxSplits: 1)
      let names = parts[0].split(separator: "|", maxSplits: 1)
      key = String(names[0])
      short = names.count > 1 ? String(names[1]) : nil
      argument = parts.count > 1 ? String(parts[1]) : nil
    }

    func help() -> String {
      let prefix = short.map { "-\($0), " } ?? "    "
      return prefix + "--" + key + (argument.map { " <\($0)>" } ?? "")
    }
  }

  init(
    _ name: String, _ summary: String, _ usage: String, _ flags: String = "",
    aliases: [String] = [], hidden: Bool = false
  ) {
    self.name = name
    self.summary = summary
    self.aliases = aliases
    self.hidden = hidden
    let path = name.isEmpty ? "container compose" : "container compose \(name)"
    self.usage = usage.components(separatedBy: "\n").map {
      $0.isEmpty ? path : path + " " + $0
    }.joined(separator: "\n\t")
    options = flags.split(whereSeparator: \.isWhitespace).map(Flag.init)
  }

  static let global = CommandSpec(
    "", "Define and run multi-container applications with Apple container",
    "[OPTIONS] COMMAND",
    "file|f=path project-name|p=name project-directory=path env-file=path profile=name all-resources compatibility parallel=count dry-run ansi=mode progress=mode insecure-registry=host help|h version|v"
  )

  var acceptedOptions: [Flag] {
    let persistent = Self.global.options.filter { ["dry-run", "help"].contains($0.key) }
    let hidden =
      switch name {
      case "": "workdir=path no-ansi verbose"
      case "build": "parallel compress force-rm no-rm progress=mode"
      case "pull": "parallel no-parallel"
      case "push": "ignore-push-failures"
      case "rm": "all|a"
      case "run", "exec": "tty|t"
      default: ""
      }
    return options + (name.isEmpty ? [] : persistent) + hidden.split(separator: " ").map(Flag.init)
  }

  private var visibleOptions: [Flag] {
    let visible = options.filter { option in
      !["help", "version"].contains(option.key) && !(name == "exec" && option.key == "interactive")
    }
    return name.isEmpty ? visible : visible + Self.global.options.filter { $0.key == "dry-run" }
  }

  static let commands: [CommandSpec] = [
    .init("alpha", "Experimental commands", "[OPTIONS] COMMAND", hidden: true),
    .init(
      "attach", "Follow new output from one running replica", "[OPTIONS] SERVICE",
      "detach-keys=keys index=number no-stdin sig-proxy"),
    .init("bridge", "Convert a Compose project to another model", "[OPTIONS] COMMAND"),
    .init(
      "build", "Build service images", "[OPTIONS] [SERVICE...]",
      "build-arg=key=value builder=name no-cache pull push quiet|q with-dependencies memory|m=bytes ssh=agent print check provenance=mode sbom=mode"
    ),
    .init(
      "commit", "Create an image from a service container", "[OPTIONS] SERVICE [REPOSITORY[:TAG]]",
      "index=number author|a=name message|m=text change|c=instruction pause|p"),
    .init(
      "config", "Resolve, validate and render the Compose project", "[OPTIONS] [SERVICE...]",
      """
      format=yaml|json output|o=path quiet|q services profiles images networks volumes models
      environment variables hash=service no-interpolate no-normalize no-path-resolution
      no-env-resolution no-consistency resolve-image-digests lock-image-digests
      """),
    .init(
      "cp", "Copy between a service container and the host. Use - for a tar stream.",
      "[OPTIONS] SERVICE:SRC_PATH DEST_PATH|-\n[OPTIONS] SRC_PATH|- SERVICE:DEST_PATH",
      "all archive|a follow-link|L index=number"),
    .init(
      "create", "Create or reconcile service containers", "[OPTIONS] [SERVICE...]",
      "build no-build no-recreate force-recreate pull=policy quiet-pull scale=service=n remove-orphans yes|y"
    ),
    .init(
      "down", "Remove project containers and networks", "[OPTIONS] [SERVICES]",
      "remove-orphans rmi=all|local timeout|t=seconds volumes|v"),
    .init(
      "events", "Watch for changes to project containers", "[OPTIONS] [SERVICE...]",
      "json since=time until=time"),
    .init(
      "exec", "Run a command in a running service", "[OPTIONS] SERVICE COMMAND [ARGS...]",
      "detach|d env|e=key=value index=number no-tty|T user|u=user workdir|w=dir interactive|i privileged"
    ),
    .init(
      "export", "Export a service filesystem", "[OPTIONS] SERVICE", "index=number output|o=file"),
    .init(
      "images", "List images used by project containers", "[OPTIONS] [SERVICE...]",
      "format=table|json quiet|q"),
    .init(
      "kill", "Send a signal to running containers", "[OPTIONS] [SERVICE...]",
      "signal|s=signal remove-orphans"),
    .init(
      "logs", "Show service logs", "[OPTIONS] [SERVICE...]",
      "follow|f index=number no-color no-log-prefix tail|n=lines since=time until=time timestamps|t"
    ),
    .init(
      "ls", "List Compose projects", "[OPTIONS]", "all|a format=table|json filter=key=value quiet|q"
    ),
    .init("pause", "Suspend processes in running service containers", "[SERVICE...]"),
    .init(
      "port", "Show the host endpoint for a container port", "[OPTIONS] SERVICE [PRIVATE_PORT]",
      "index=number protocol=protocol"),
    .init(
      "ps", "List project containers", "[OPTIONS] [SERVICE...]",
      "all|a format=table|json|template quiet|q services status=state filter=key=value no-trunc orphans"
    ),
    .init(
      "publish", "Publish a Compose project as an OCI artifact", "[OPTIONS] REPOSITORY[:TAG]",
      "resolve-image-digests oci-version=version oci-plugin=path oci-token-origin=url with-env yes|y app insecure-registry"
    ),
    .init(
      "pull", "Pull service images", "[OPTIONS] [SERVICE...]",
      "ignore-buildable ignore-pull-failures include-deps policy=policy quiet|q"),
    .init(
      "push", "Push service images", "[OPTIONS] [SERVICE...]", "ignore-missing include-deps quiet|q"
    ),
    .init(
      "restart", "Restart service containers", "[OPTIONS] [SERVICE...]", "no-deps timeout|t=seconds"
    ),
    .init(
      "rm", "Remove stopped service containers", "[OPTIONS] [SERVICE...]",
      "force|f stop|s volumes|v"),
    .init(
      "run", "Run a one-off command in a new container", "[OPTIONS] SERVICE [COMMAND] [ARGS...]",
      """
      build cap-add=cap cap-drop=cap detach|d entrypoint=command env|e=key=value env-from-file=path
      interactive|i label|l=key=value name=name no-deps no-recreate no-tty|T publish|p=port
      pull=policy quiet|q quiet-build quiet-pull remove-orphans rm service-ports|P use-aliases
      user|u=user volume|v=mount workdir|w=dir
      """),
    .init("scale", "Change the number of service replicas", "[SERVICE=REPLICAS...]", "no-deps"),
    .init(
      "start", "Start existing service containers", "[SERVICE...]", "wait wait-timeout=seconds"),
    .init(
      "stats", "Show live service resource usage", "[OPTIONS] [SERVICE]",
      "no-stream format=table|json|template all|a aggregate all-projects no-trunc"),
    .init("stop", "Stop running service containers", "[OPTIONS] [SERVICE...]", "timeout|t=seconds"),
    .init("top", "Show running processes in service containers", "[SERVICES...]"),
    .init("unpause", "Resume paused service containers", "[SERVICE...]"),
    .init(
      "up", "Create and start services", "[OPTIONS] [SERVICE...]",
      """
      detach|d build no-build no-deps no-start no-recreate force-recreate always-recreate-deps
      pull=policy quiet-build quiet-pull scale=service=n remove-orphans wait wait-timeout=seconds
      timeout|t=seconds abort-on-container-exit abort-on-container-failure exit-code-from=service
      attach=service no-attach=service attach-dependencies no-color no-log-prefix watch|w yes|y renew-anon-volumes|V menu timestamps
      """),
    .init("version", "Show the Compose plugin version", "[OPTIONS]", "short format|f=pretty|json"),
    .init(
      "volumes", "List project volumes", "[OPTIONS] [SERVICE...]",
      "format=table|json|template quiet|q"),
    .init(
      "wait", "Wait for service containers to stop", "SERVICE [SERVICE...] [OPTIONS]",
      "down-project"),
    .init(
      "watch", "Rebuild or refresh services when files change", "[SERVICE...]", "no-up quiet prune"),
  ]

  private static let subcommands: [String: [CommandSpec]] = [
    "alpha": [
      .init(
        "alpha generate", "EXPERIMENTAL - Generate a Compose file from existing containers",
        "[OPTIONS] [CONTAINERS...]", "format=yaml|json name=name project-dir=path"),
      .init(
        "alpha viz", "EXPERIMENTAL - Generate a Graphviz graph from your Compose file",
        "[OPTIONS]", "image indentation-size=count networks ports spaces"),
    ],
    "bridge": [
      .init(
        "bridge convert", "Run transformation images on a Compose project", "",
        "output|o=directory templates=directory transformation|t=image yes|y"),
      .init("bridge transformations", "Manage transformation images", "[OPTIONS] COMMAND"),
    ],
    "bridge transformations": [
      .init(
        "bridge transformations create", "Copy templates from a transformation image",
        "[OPTION] PATH",
        "from|f=image"),
      .init(
        "bridge transformations list", "List local transformation images", "",
        "format=table|json quiet|q", aliases: ["bridge transformations ls"]),
    ],
  ]

  var children: [CommandSpec] {
    name.isEmpty ? Self.commands : Self.subcommands[name] ?? []
  }

  static func named(_ name: String) -> CommandSpec? {
    let name = name == "convert" ? "config" : name
    let parent = name.split(separator: " ").dropLast().joined(separator: " ")
    let candidates = parent.isEmpty ? commands : subcommands[parent] ?? []
    return candidates.first { $0.name == name || $0.aliases.contains(name) }
  }

  static func help(_ name: String) throws -> String {
    let spec: CommandSpec
    if name.isEmpty {
      spec = global
    } else if let command = named(name) {
      spec = command
    } else {
      throw ComposeError("unknown command '\(name)'", code: 2)
    }
    var lines = ["Usage:  \(spec.usage)", "", spec.summary]
    if !spec.aliases.isEmpty {
      let names = ([spec.name] + spec.aliases).map { "container compose " + $0 }
      lines += ["", "Aliases:", "  " + names.joined(separator: ", ")]
    }
    if spec.name == "alpha" || spec.name.hasPrefix("alpha ") {
      lines += ["", "EXPERIMENTAL", "  container compose \(spec.name) is an experimental feature."]
    }
    lines += ["", "Options:"] + spec.optionHelp(spec.visibleOptions)
    let children = spec.children.filter { !$0.hidden }
    if !children.isEmpty {
      lines += ["", "Commands:"]
      for command in children {
        let label = String(command.name.split(separator: " ").last ?? "")
        lines.append(
          "  " + label.padding(toLength: name.isEmpty ? 13 : 18, withPad: " ", startingAt: 0)
            + command.summary)
      }
      let commandPath = ["container compose", name].filter { !$0.isEmpty }.joined(separator: " ")
      lines += ["", "Run '\(commandPath) COMMAND --help' for more information on a command."]
    }
    return lines.joined(separator: "\n")
  }
}

extension Options {
  static func parse(_ arguments: [String]) throws -> Options {
    var result = Options(command: "")
    try result.parseArguments(arguments)
    if !result.has("help") {
      try result.validateArgumentCount()
      try result.validateCommandOptions()
    }
    return result
  }

  mutating func parseArguments(_ arguments: [String]) throws {
    var result = self
    defer { self = result }
    var cursor = arguments[...]
    var positional = false
    var spec: CommandSpec?
    var unknownSubcommand: String?
    var versionShortcutFormat: String?
    var flags = CommandSpec.global.acceptedOptions
    func select(_ command: CommandSpec, versionShortcut: Bool = false) {
      spec = command
      result.command = command.name
      flags = command.acceptedOptions
      if versionShortcut, let versionShortcutFormat {
        result.flags["format"] = [versionShortcutFormat]
      }
    }

    func option(matching matches: (CommandSpec.Flag) -> Bool) -> CommandSpec.Flag? {
      if let flag = flags.first(where: matches) { return flag }
      if spec == nil, result.has("version"), let version = CommandSpec.named("version"),
        let flag = version.options.first(where: matches)
      {
        select(version, versionShortcut: true)
        return flag
      }
      return nil
    }

    func record(_ flag: CommandSpec.Flag, attached: String? = nil, shorthand: Bool = false) throws {
      let key: String
      switch flag.key {
      case "no-tty": key = "no-TTY"
      case "parallel" where flag.argument == nil: key = "legacy-parallel"
      case "workdir" where result.command.isEmpty: key = "legacy-workdir"
      case "insecure-registry" where flag.argument == nil: key = "insecure-publish"
      default: key = flag.key
      }
      if flag.argument != nil {
        guard let value = attached ?? cursor.popFirst() else {
          throw ComposeError("flag needs an argument: --\(flag.key)")
        }
        if key == "filter", result.command == "ls" {
          if let filter = try ProjectFilter(value) { result.projectFilters.append(filter) }
        } else if ["parallel", "timeout", "wait-timeout", "index", "indentation-size"].contains(key)
        {
          guard let number = parseFlagInteger(value) else {
            throw ComposeError("invalid --\(key) value")
          }
          if key == "parallel" { result.parallelLimit = number }
          result.flags[key] = [String(key == "index" ? max(0, number) : number)]
        } else {
          result.flags[key, default: []].append(value)
          if shorthand, key == "file", result.has("version") {
            versionShortcutFormat = value
          }
          if key == "progress" && result.command == "build" {
            result.flags["legacy-build-progress"] = []
          }
        }
      } else {
        let enabled = attached.map(parseComposeBoolean) ?? true
        guard let enabled else {
          throw ComposeError("expected a boolean for --\(flag.key)")
        }
        if key == "tty" && result.command == "exec" { return }
        if enabled {
          result.flags["\(key)=false"] = nil
          result.flags[key] = ["true"]
        } else {
          result.flags[key] = nil
          result.flags["\(key)=false"] = ["true"]
        }
      }
    }

    while let item = cursor.popFirst() {
      if !positional && item == "--" {
        positional = true
        continue
      }
      if !positional && item.hasPrefix("--") {
        let fields = item.dropFirst(2).split(
          separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if let name = fields.first, name.isEmpty || name.hasPrefix("-") {
          let spelling = name.isEmpty ? "--=" : "--\(name)"
          throw ComposeError("bad flag syntax: \(spelling)")
        }
        let key =
          switch (result.command, fields.first) {
          case ("run", "labels"): "label"
          case ("run", "volumes"): "volume"
          case ("run", "no-TTY"), ("exec", "no-TTY"): "no-tty"
          case ("up", "y"), ("create", "y"), ("publish", "y"): "yes"
          case ("down", "volume"): "volumes"
          default: fields.first.map(String.init) ?? ""
          }
        guard let flag = option(matching: { $0.key == key }) else {
          throw ComposeError("unknown flag: --\(key)")
        }
        try record(flag, attached: fields.count == 2 ? String(fields[1]) : nil)
        if key == "yes", fields.first == "y" {
          result.flags["legacy-yes"] = []
        } else if key == "volumes", fields.first == "volume" {
          result.flags["legacy-volumes"] = []
        }
        continue
      }
      if !positional && item.hasPrefix("-") && item.count > 1 {
        var group = item.dropFirst()
        while let letter = group.popFirst() {
          guard let flag = option(matching: { $0.short == String(letter) }) else {
            throw ComposeError("unknown shorthand flag: '\(letter)'")
          }
          let hasValueSeparator = group.first == "=" && group.count > 1
          if hasValueSeparator || (flag.argument != nil && !group.isEmpty) {
            try record(
              flag, attached: String(hasValueSeparator ? group.dropFirst() : group), shorthand: true
            )
            break
          }
          try record(flag, shorthand: true)
        }
        continue
      }
      if spec == nil || spec?.children.isEmpty == false {
        if unknownSubcommand != nil { continue }
        let requested = spec.map { $0.name + " " + item } ?? item
        guard !positional, let command = CommandSpec.named(requested) else {
          if (spec != nil && !positional) || result.command == "alpha" {
            unknownSubcommand = requested
            continue
          }
          if result.has("help") { break }
          result.showUsage = true
          throw ComposeError(
            "unknown container command: \(String(reflecting: "compose " + requested))")
        }
        select(command)
      } else {
        result.arguments.append(item)
        if result.command == "run" || result.command == "exec" {
          result.arguments.append(contentsOf: cursor)
          break
        }
      }
    }
    if let unknownSubcommand, result.command != "alpha", !result.has("help") {
      result.showUsage = true
      throw ComposeError(
        "unknown container command: \(String(reflecting: "compose " + unknownSubcommand))")
    }
    if spec == nil, result.has("version"), !result.has("help"),
      let version = CommandSpec.named("version")
    {
      select(version, versionShortcut: true)
    } else if spec?.children.isEmpty == false {
      result.flags["help"] = ["true"]
    }
  }

  func validateArgumentCount() throws {
    let expected: ClosedRange<Int>
    switch command {
    case "version", "ls", "bridge convert", "bridge transformations list": expected = 0...0
    case "publish", "bridge transformations create": expected = 1...1
    case "stats": expected = 0...1
    case "port", "commit": expected = 1...2
    case "cp": expected = 2...2
    case "attach", "export", "run", "wait", "scale": expected = 1...Int.max
    case "exec": expected = 2...Int.max
    default: return
    }
    guard !expected.contains(arguments.count) else { return }
    let count = arguments.count
    let path = "container compose " + command
    if expected.upperBound == 0 {
      throw ComposeError(
        "unknown command \(String(reflecting: arguments[0])) for \(String(reflecting: path))")
    }
    if command == "wait" || expected.lowerBound == expected.upperBound {
      let minimum = expected.lowerBound
      let required = command == "wait" ? "at least \(minimum)" : String(minimum)
      let noun = minimum == 1 ? "argument" : "arguments"
      let usage = CommandSpec.named(command)?.usage ?? path
      throw ComposeError(
        "'\(path)' requires \(required) \(noun)\n\nUsage:  \(usage)"
          + "\n\nRun '\(path) --help' for more information")
    }
    if expected.upperBound == Int.max {
      throw ComposeError("requires at least \(expected.lowerBound) arg(s), only received \(count)")
    }
    if expected.lowerBound == 0 {
      throw ComposeError("accepts at most \(expected.upperBound) arg(s), received \(count)")
    }
    throw ComposeError(
      "accepts between \(expected.lowerBound) and \(expected.upperBound) arg(s), received \(count)")
  }

  mutating func validateCommandOptions() throws {
    let abortOnExit = has("abort-on-container-exit")
    let abortOnFailure = has("abort-on-container-failure")
    if command == "up" {
      if (seconds("wait-timeout") ?? 0) < 0 {
        throw ComposeError("--wait-timeout must be a non-negative integer")
      }
      if abortOnExit && abortOnFailure {
        throw ComposeError(
          "--abort-on-container-failure cannot be combined with --abort-on-container-exit")
      }
    }
    if ["up", "create"].contains(command), has("build") && has("no-build") {
      throw ComposeError("--build and --no-build are incompatible")
    }
    switch command {
    case "alpha viz":
      if let size = seconds("indentation-size"), size < 0 {
        throw ComposeError("invalid indentation size: \(size)")
      }
    case "up":
      if value("exit-code-from") == "" { flags["exit-code-from"] = nil }
      if has("detach") || has("wait"),
        abortOnExit || abortOnFailure || has("exit-code-from") || has("attach")
          || has("attach-dependencies") || has("watch")
      {
        let mode = has("wait") ? "wait" : "detach"
        throw ComposeError(
          "--\(mode) cannot be combined with --abort-on-container-exit, --abort-on-container-failure, --attach, --attach-dependencies or --watch"
        )
      }
      if has("no-recreate") && has("renew-anon-volumes") {
        throw ComposeError("--no-recreate and --renew-anon-volumes are incompatible")
      }
      fallthrough
    case "create":
      if has("no-recreate"),
        let flag = ["force-recreate", "always-recreate-deps"].first(where: has)
      {
        throw ComposeError("--\(flag) and --no-recreate are incompatible")
      }
      if has("no-build") && has("watch") {
        throw ComposeError("--no-build and --watch are incompatible")
      }
      if has("attach") && has("attach-dependencies") {
        throw ComposeError("cannot combine --attach and --attach-dependencies")
      }
      if let pull = value("pull") {
        _ = try ImagePolicy.lifecycleOverride(pull)
      }
    case "cp":
      if arguments[0].isEmpty { throw ComposeError("source can not be empty") }
      if arguments[1].isEmpty { throw ComposeError("destination can not be empty") }
    case "scale":
      scaleReplicas = try parseScaleOverrides(arguments)
    case "port":
      if arguments.count == 2 {
        let port = arguments[1]
        guard !port.isEmpty, port.utf8.allSatisfy({ (48...57).contains($0) }),
          UInt16(port) != nil
        else { throw ComposeError("invalid private port") }
      }
    case "down":
      if value("rmi") == "" { flags["rmi"] = nil }
      if let mode = value("rmi"), !["local", "all"].contains(mode) {
        throw ComposeError("down --rmi expects local or all")
      }
    case "pull":
      if value("policy") == "" { flags["policy"] = nil }
    case "push":
      if specified("ignore-push-failures") && specified("ignore-missing") {
        throw ComposeError("--ignore-push-failures and --ignore-missing cannot be combined")
      }
    case "run":
      if has("service-ports") && has("publish") {
        throw ComposeError("--service-ports and --publish are incompatible")
      }
      if specified("tty") && specified("no-TTY") {
        throw ComposeError("--tty and --no-tty can't be used together")
      }
      for label in values("label") {
        guard let separator = label.firstIndex(of: "=") else {
          throw ComposeError("label must be set as KEY=VALUE")
        }
        runLabels[String(label[..<separator])] = String(label[label.index(after: separator)...])
      }
    case "logs":
      if let raw = value("index"), raw != "0", arguments.count != 1 {
        throw ComposeError("--index requires one service to be selected")
      }
    case "ps":
      guard let filter = value("filter"), !filter.isEmpty else { return }
      let fields = filter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard fields.count == 2 else {
        throw ComposeError("arguments to --filter should be in form KEY=VAL")
      }
      guard fields[0] == "status" else {
        throw ComposeError(
          fields[0] == "source" ? "not implemented" : "unknown filter \(fields[0])")
      }
      flags["status", default: []].append(String(fields[1]))
    default: break
    }
  }
}

private func parseFlagInteger(_ value: String) -> Int? {
  var digits = value[...]
  let sign = digits.first == "-" ? "-" : ""
  if digits.first == "+" || digits.first == "-" { digits.removeFirst() }
  let radix: Int
  if let base = ["0b": 2, "0o": 8, "0x": 16][digits.prefix(2).lowercased()] {
    radix = base
    digits.removeFirst(2)
    if digits.first == "_" { digits.removeFirst() }
  } else {
    radix = digits.count > 1 && digits.first == "0" ? 8 : 10
  }
  guard let first = digits.first, first != "_", first != "-", first != "+",
    digits.last != "_", !digits.contains("__")
  else { return nil }
  return Int(sign + digits.filter { $0 != "_" }, radix: radix)
}
