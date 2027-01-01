import ContainerizationOCI
import Foundation
import Network

extension Engine {
  fileprivate var outputFormat: String { operationFormat(defaultFrom: nil) }

  func operationFormat(defaultFrom key: KeyPath<DockerCLIConfig, String?>?) -> String {
    let format = options.value("format")
    if let key, (format ?? "").isEmpty {
      return DockerCLIConfig.read()?[keyPath: key] ?? "table"
    }
    return format ?? "table"
  }

  func inventoryRecords(_ services: [String], workloadsOnly: Bool = false) throws
    -> [ContainerRecord]
  {
    let selected = Set(services)
    return try cli.inventory().filter { record in
      guard let name = record.project, project.name.isEmpty || name == project.name else {
        return false
      }
      return (!workloadsOnly || record.isComposeWorkload)
        && (selected.isEmpty || record.service.map(selected.contains) == true)
    }
  }

  func listContainers() throws {
    let states = Set(options.values("status"))
    let includeStopped = operationFlag("all") || !states.isEmpty
    let requested = options.arguments
    let (observed, restarting) = try statusSnapshot(requested, includeOneOff: includeStopped)
    let quiet = operationFlag("quiet")
    let servicesOnly = operationFlag("services")
    let visible = observed.filter { container in
      guard includeStopped || container.running || restarting.contains(container.id) else {
        return false
      }
      return operationFlag("orphans", default: true) || !requested.isEmpty
        || project.files.isEmpty || project.services[container.service ?? ""] != nil
    }
    let detailed = includeStopped && (!states.isEmpty || (!quiet && !servicesOnly))
    let finished =
      detailed ? visible.filter { $0.operationFinished && !restarting.contains($0.id) } : []
    let (saved, created) = try nativeStoppedStatus(
      for: containerIndex(finished), checkCreation: true)
    func exitCode(_ container: ContainerRecord) -> Int? {
      saved[container.id].map(Int.init) ?? project.exitCode(for: container)
    }
    let containers = visible.filter { container in
      states.isEmpty
        || states.contains(
          restarting.contains(container.id)
            ? "restarting"
            : container.inventoryState(observedExitCode: exitCode(container), created: created))
    }.sorted { $0.id < $1.id }

    if quiet {
      for container in containers { print(container.id) }
    } else if servicesOnly {
      print(operationUnique(containers.compactMap(\.service)).joined(separator: "\n"))
    } else {
      let format = operationFormat(defaultFrom: \.psFormat)
      var columns = [
        ("Name", "NAME"), ("Image", "IMAGE"), ("Command", "COMMAND"),
        ("Service", "SERVICE"), ("RunningFor", "CREATED"), ("Status", "STATUS"), ("Ports", "PORTS"),
      ]
      if containers.contains(where: { !($0.labels["com.docker.compose.engine"] ?? "").isEmpty }) {
        columns.append(("Engine", "ENGINE"))
      }
      try printOperationOutput(
        containers.map { container in
          var exposedPorts: [String] = []
          if container.running {
            exposedPorts = declaredPorts(for: container)
            let image = try? imageHealthConfig(for: container)
            exposedPorts += image?["ExposedPorts"].object.keys.sorted() ?? []
          }
          return container.operationSummary(
            noTrunc: operationFlag("no-trunc"), observedExitCode: exitCode(container),
            created: created,
            health: project.health(for: container)?.state,
            restarting: restarting.contains(container.id),
            exposedPorts: exposedPorts)
        },
        columns: columns,
        format: format == "raw" ? operationRawContainerFormat : format,
        headers: [
          "ID": "CONTAINER ID", "Project": "PROJECT", "CreatedAt": "CREATED AT",
          "Names": "NAMES", "State": "STATE", "ExitCode": "EXIT CODE", "Health": "HEALTH",
          "Publishers": "PUBLISHERS", "Mounts": "MOUNTS", "LocalVolumes": "LOCAL VOLUMES",
          "Networks": "NETWORKS", "Size": "SIZE", "Labels": "LABELS", "Engine": "ENGINE",
        ],
        context: .container, labels: containers.map { ($0.id, $0.labels) })
    }
  }

  private func declaredPorts(for container: ContainerRecord) -> [String] {
    if let label = container.labels[Label.exposedPorts] {
      return label.split(separator: ",").map(String.init)
    }
    guard let service = container.service, let config = project.services[service] else { return [] }
    let ports = config["expose"].strings
    guard !ports.isEmpty,
      let resolved = try? ProjectDocuments.resolveServiceEnvironment(
        config, in: project, options: options)
    else { return [] }
    var definition = project
    definition.model["services"][service] = resolved
    guard (try? definition.serviceHash(service)) == container.configHash else { return [] }
    return ports
  }

  func listProjects() throws {
    guard options.arguments.isEmpty else {
      throw ComposeError("compose ls does not take arguments")
    }
    let filters = options.projectFilters
    if let invalid = filters.first(where: { $0.key != "name" }) {
      throw ComposeError("invalid filter '\(invalid.key)'")
    }
    let names = filters.map(\.name)
    let patterns = names.compactMap { try? NSRegularExpression(pattern: $0) }
    let containers = try cli.inventory().filter {
      $0.project != nil && $0.isComposeWorkload && (operationFlag("all") || $0.running)
    }
    let undated = operationFlag("quiet") ? [] : containers.filter(\.needsCreationCheck)
    let created = try nativeStoppedStatus(for: containerIndex(undated), checkCreation: true).created
    let groups = Dictionary(grouping: containers) { $0.project ?? "" }
    let rows = groups.keys.sorted().compactMap { name -> Value? in
      guard let records = groups[name],
        names.isEmpty || names.contains("") || names.contains(name)
          || patterns.contains(where: {
            $0.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
          })
      else { return nil }
      let counts = Dictionary(grouping: records) { $0.inventoryState(created: created) }
        .mapValues(\.count)
      let status = counts.keys.sorted().map { "\($0)(\(counts[$0, default: 0]))" }.joined(
        separator: ", ")
      let labels = records.sorted { $0.id < $1.id }.compactMap { $0.labels[Label.configFiles] }
      let files = operationUnique(labels.flatMap { $0.components(separatedBy: ",") })
      return [
        "Name": .string(name), "Status": .string(status),
        "ConfigFiles": .string(
          labels.count == records.count ? files.joined(separator: ",") : "N/A"),
      ]
    }
    if operationFlag("quiet") {
      for row in rows { print(row["Name"].string ?? "") }
    } else {
      try printOperationOutput(
        rows, columns: [("Name", "NAME"), ("Status", "STATUS"), ("ConfigFiles", "CONFIG FILES")],
        format: outputFormat, jsonArray: true)
    }
  }

  func listImages() throws {
    let containers = try inventoryRecords(options.arguments).sorted {
      $0.id < $1.id
    }
    var images: [Value] = []
    if !containers.isEmpty && !operationFlag("quiet") {
      images = try cli.json(["image", "list", "--format", "json"]).array
    }
    let rows = containers.map { container -> Value in
      let config = container.raw["configuration"]
      let reference = OperationImageReference(container.image)
      let platform = config["platform"]
      let image = images.first { image in
        if let digest = container.imageDigest {
          return image["configuration"]["descriptor"]["digest"].string == digest
        }
        return image["configuration"]["name"].string == container.image
      }
      let variant = operationImagePlatform(platform).flatMap { selected in
        image?["variants"].array.first { operationImagePlatform($0["platform"]) == selected }
      }
      var row: Value = [
        "ID": .string(
          container.imageDigest ?? image?["configuration"]["descriptor"]["digest"].string ?? ""),
        "ContainerName": .string(container.id),
        "Repository": .string(reference.repository),
        "Tag": .string(reference.tag),
        "Platform": .string(
          ["os", "architecture", "variant"].compactMap { platform[$0].string }.joined(
            separator: "/")),
        "Size": variant?["size"] ?? 0,
      ]
      if let created = variant?["config"]["created"].string {
        row["Created"] = .string(created)
      }
      return row
    }
    if operationFlag("quiet") {
      let ids = rows.compactMap { $0["ID"].string }.filter { !$0.isEmpty }
      for id in operationUnique(ids.map(operationDigestID)) { print(id) }
    } else if ["", "table", "pretty"].contains(outputFormat.lowercased()) {
      let table = rows.map { row in
        var row = row
        row["ID"] = .string(String(operationDigestID(row["ID"].string ?? "").prefix(12)))
        for key in ["Repository", "Tag"] where row[key] == "" { row[key] = "<none>" }
        row["Size"] = .string(operationByteSize(row["Size"].int ?? 0))
        row["Created"] = row["Created"].string.map { .string(operationAge($0)) } ?? "N/A"
        return row
      }
      try printOperationOutput(table, columns: operationImageColumns, format: "table")
    } else if outputFormat == "json" {
      print(try (rows.isEmpty ? Value.null : .array(rows)).json() + "\n")
    } else if ["json", "{{json.}}"].contains(outputFormat.lowercased()) {
      let images = Dictionary(
        uniqueKeysWithValues: zip(containers, rows).map { container, row in
          let platform = container.raw["configuration"]["platform"]
          let fields = ["architecture", "os", "os.version", "os.features", "variant"]
          var image = row.object
          image.removeValue(forKey: "ContainerName")
          image["Platform"] = .object(
            Dictionary(
              uniqueKeysWithValues: fields.compactMap { key in
                let value = platform[key]
                return value.isNull ? nil : (key, value)
              }))
          if image["Created"] == nil { image["Created"] = .null }
          image["LastTagTime"] = "0001-01-01T00:00:00Z"
          return (container.id, Value.object(image))
        })
      print(try Value.object(images).json(pretty: true) + "\n")
    } else {
      throw ComposeError("unsupported output format '\(outputFormat)'; use table or json")
    }
  }

  func listVolumes() throws {
    let services = options.arguments
    let used: Set<String>?
    if services.isEmpty {
      used = nil
    } else {
      let containers = try inventoryRecords(services).filter(\.running)
      used = Set(
        containers.flatMap { container in
          container.raw["configuration"]["mounts"].array.compactMap(container.volumeName(for:))
        })
    }
    let volumes = try resourceInventory("volume").filter {
      $0.labels[Label.project] == project.name && (used?.contains($0.id) ?? true)
    }.sorted { $0.id < $1.id }
    if operationFlag("quiet") {
      for volume in volumes { print(volume.id) }
    } else {
      let rows = volumes.map { volume -> Value in
        let configuration = volume.raw["configuration"]
        return [
          "Name": .string(volume.id),
          "Driver": .string(configuration["driver"].string ?? ""),
          "Labels": .string(operationLabels(volume.labels)),
          "Mountpoint": .string(configuration["source"].string ?? ""),
          "Scope": "local",
          "Links": "N/A", "Size": "N/A", "Group": "N/A", "Availability": "N/A", "Status": "N/A",
        ]
      }
      try printOperationOutput(
        rows, columns: [("Driver", "DRIVER"), ("Name", "VOLUME NAME")],
        format: outputFormat == "raw" ? "name: {{.Name}}\ndriver: {{.Driver}}\n" : outputFormat,
        headers: [
          "ID": "ID", "Scope": "SCOPE", "Mountpoint": "MOUNTPOINT", "Labels": "LABELS",
          "Links": "LINKS", "Size": "SIZE", "Group": "GROUP", "Availability": "AVAILABILITY",
          "Status": "STATUS",
        ],
        context: .volume, labels: volumes.map { ($0.id, $0.labels) })
    }
  }
}

private let operationRawContainerFormat = """
  container_id: {{.ID}}
  image: {{.Image}}
  command: {{.Command}}
  created_at: {{.CreatedAt}}
  state: {{- pad .State 1 0}}
  status: {{- pad .Status 1 0}}
  names: {{.Names}}
  labels: {{- pad .Labels 1 0}}
  ports: {{- pad .Ports 1 0}}

  """

extension ContainerRecord {
  func matchesOperationIndex(_ index: Int) -> Bool {
    index == 0 || labels[Label.number] == String(index)
  }

  var operationExitCode: Int? { raw["status"]["exitCode"].int }

  var operationFinished: Bool { ["stopped", "exited", "created", "dead"].contains(state) }

  var operationState: String {
    if paused { return "paused" }
    if state != "stopped" { return state }
    return raw["status"]["startedDate"].isNull && operationExitCode == nil ? "created" : "exited"
  }

  var needsCreationCheck: Bool {
    state == "stopped" && operationState == "created"
      && raw["configuration"]["runtimeHandler"] == "container-runtime-linux"
  }

  fileprivate func inventoryState(observedExitCode: Int? = nil, created: Set<String>) -> String {
    if state == "stopped", observedExitCode != nil { return "exited" }
    if needsCreationCheck, !created.contains(id) { return "stopped" }
    return operationState
  }

  var operationPorts: [OperationPort] {
    guard running else { return [] }
    return raw["configuration"]["publishedPorts"].array.flatMap(OperationPort.expand)
      .sorted { $0.target < $1.target }
  }

  func operationSummary(
    noTrunc: Bool, observedExitCode: Int? = nil, created: Set<String> = [], health: Health? = nil,
    restarting: Bool = false, exposedPorts: [String] = []
  ) -> Value {
    let displayState =
      restarting
      ? "restarting" : inventoryState(observedExitCode: observedExitCode, created: created)
    let code = operationExitCode ?? observedExitCode
    let configuration = raw["configuration"]
    let process = configuration["initProcess"]
    let quotedArguments = process["arguments"].strings.map { $0.contains(" ") ? "'\($0)'" : $0 }
    let arguments = (process["executable"].strings + quotedArguments)
      .joined(separator: " ")
    let command = noTrunc ? arguments : operationEllipsis(arguments, width: 20)
    let mounts = configuration["mounts"].array.compactMap { mount in
      volumeName(for: mount) ?? mount["source"].string
    }.map { noTrunc ? $0 : operationEllipsis($0, width: 15) }
    let networks = configuration["networks"].array.compactMap { $0["network"].string }
      .filter { $0 != labels[Label.modelRelay] }
    let ports = OperationPort.includingExposed(in: operationPorts, declared: exposedPorts)
    let date = configuration["creationDate"].string ?? ""
    var status: String
    switch displayState {
    case "running", "paused":
      status =
        raw["status"]["startedDate"].string.map { "Up \(operationAge($0, suffix: ""))" } ?? "Up"
      if displayState == "paused" {
        status += " (Paused)"
      } else if let health {
        status += health == .starting ? " (health: starting)" : " (\(health.rawValue))"
      }
    case "restarting": status = "Restarting"
    case "created": status = "Created"
    case "exited":
      status = code.map { "Exited (\($0))" } ?? "Exited"
    default: status = state.capitalized
    }
    return [
      "ID": .string(operationContainerID(id, noTrunc: noTrunc)), "Name": .string(id),
      "Names": .string(id),
      "Image": .string(image), "Command": .string(TemplatePrintf.quoted(command)),
      "Project": .string(project ?? ""), "Service": .string(service ?? ""),
      "CreatedAt": .string(operationCreatedAt(date)), "RunningFor": .string(operationAge(date)),
      "State": .string(displayState), "Status": .string(status),
      "Health": .string(health?.rawValue ?? ""),
      "ExitCode": code.map(Value.int)
        ?? (["exited", "stopped"].contains(displayState) ? .null : 0),
      "Publishers": .array(ports.map(\.json)),
      "Ports": .string(OperationPort.display(ports)),
      "Labels": .string(operationLabels(labels)),
      "Mounts": .string(mounts.joined(separator: ",")),
      "Networks": .string(networks.joined(separator: ",")),
      "LocalVolumes": .string(
        String(configuration["mounts"].array.compactMap(volumeName(for:)).count)),
      "Engine": .string(labels["com.docker.compose.engine"] ?? ""), "Size": "0B",
    ]
  }
}

struct OperationPort: Hashable {
  let host: String
  let published: Int
  let target: Int
  let proto: String

  var hostEndpoint: String {
    Self.endpoint(host: host, port: String(published))
  }

  var json: Value {
    [
      "URL": .string(host), "PublishedPort": .int(published), "TargetPort": .int(target),
      "Protocol": .string(proto),
    ]
  }

  private struct Group: Hashable {
    let host: String
    let proto: String

    func display(_ range: ClosedRange<Int>) -> String {
      let first = range.lowerBound
      let last = range.upperBound
      let ports = first == last ? String(first) : "\(first)-\(last)"
      let mapping =
        host.isEmpty ? ports : "\(OperationPort.endpoint(host: host, port: ports))->\(ports)"
      return "\(mapping)/\(proto)"
    }
  }

  private static func endpoint(host: String, port: String) -> String {
    let address = host.contains(":") ? "[\(host)]" : host
    return "\(address):\(port)"
  }

  static func includingExposed(in bindings: [Self], declared: [String]) -> [Self] {
    let bound = Set(bindings.map { "\($0.target)/\($0.proto)" })
    var seen = Set(bindings)
    let exposed = declared.flatMap(Self.exposed).filter {
      !bound.contains("\($0.target)/\($0.proto)") && seen.insert($0).inserted
    }
    return (bindings + exposed).sorted { $0.target < $1.target }
  }

  private static func exposed(_ declaration: String) -> [Self] {
    let parts = declaration.lowercased().split(separator: "/", omittingEmptySubsequences: false)
    let bounds = parts.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
    let proto = parts.count == 2 ? String(parts[1]) : "tcp"
    guard (1...2).contains(parts.count), ["tcp", "udp", "sctp"].contains(proto),
      (1...2).contains(bounds.count), let start = bounds.first.flatMap({ UInt16($0) }),
      let end = bounds.last.flatMap({ UInt16($0) }), start > 0, start <= end
    else { return [] }
    return (Int(start)...Int(end)).map { Self(host: "", published: 0, target: $0, proto: proto) }
  }

  static func display(_ ports: [Self]) -> String {
    let ordered = ports.map { port in
      let address = IPv4Address(port.host)?.rawValue ?? IPv6Address(port.host)?.rawValue ?? Data()
      return (port, address)
    }.sorted { lhs, rhs in
      if lhs.0.target != rhs.0.target { return lhs.0.target < rhs.0.target }
      if lhs.1.count != rhs.1.count { return lhs.1.count < rhs.1.count }
      if lhs.1 != rhs.1 { return lhs.1.lexicographicallyPrecedes(rhs.1) }
      return (lhs.0.published, lhs.0.proto) < (rhs.0.published, rhs.0.proto)
    }
    var keys: [Group] = []
    var ranges: [Group: ClosedRange<Int>] = [:]
    var groups: [String] = []
    var mappings: [String] = []
    for (port, _) in ordered {
      if port.published != 0 && port.published != port.target {
        mappings.append("\(port.hostEndpoint)->\(port.target)/\(port.proto)")
        continue
      }
      let key = Group(host: port.host, proto: port.proto)
      if let range = ranges[key] {
        if range.upperBound + 1 == port.target {
          ranges[key] = range.lowerBound...port.target
          continue
        }
        groups.append(key.display(range))
      } else {
        keys.append(key)
      }
      ranges[key] = port.target...port.target
    }
    groups += keys.compactMap { key in ranges[key].map(key.display) }
    return (groups + mappings).joined(separator: ", ")
  }

  static func expand(_ value: Value) -> [Self] {
    guard let target = value["containerPort"].int, (1...65535).contains(target),
      let published = value["hostPort"].int, (0...65535).contains(published)
    else { return [] }
    let count = value["count"].int ?? 1
    guard (1...(65536 - max(target, published))).contains(count) else { return [] }
    let host = published == 0 ? "" : value["hostAddress"].string ?? "0.0.0.0"
    let proto = value["proto"].string ?? "tcp"
    return (0..<count).map { offset in
      Self(
        host: host, published: published == 0 ? 0 : published + offset, target: target + offset,
        proto: proto)
    }
  }
}

struct OperationImageReference {
  let repository: String
  let tag: String

  init(_ reference: String) {
    let stripped: Substring
    if reference.hasPrefix("docker.io/library/") {
      stripped = reference.dropFirst("docker.io/library/".count)
    } else if reference.hasPrefix("docker.io/") {
      stripped = reference.dropFirst("docker.io/".count)
    } else {
      stripped = reference[...]
    }
    let name = stripped.prefix { $0 != "@" }
    if (try? ParsedDigest(parsing: String(stripped))) != nil {
      repository = ""
      tag = ""
    } else if let colon = name.lastIndex(of: ":"),
      name.lastIndex(of: "/").map({ $0 < colon }) ?? true
    {
      repository = String(name[..<colon])
      tag = stripped.contains("@") ? "" : String(name[name.index(after: colon)...])
    } else {
      repository = String(name)
      tag = stripped.contains("@") ? "" : "latest"
    }
  }
}

private let operationImageColumns = [
  ("ContainerName", "CONTAINER"), ("Repository", "REPOSITORY"), ("Tag", "TAG"),
  ("Platform", "PLATFORM"), ("ID", "IMAGE ID"), ("Size", "SIZE"), ("Created", "CREATED"),
]

private func operationImagePlatform(_ value: Value) -> Platform? {
  guard let os = value["os"].string, let arch = value["architecture"].string else { return nil }
  return Platform(arch: arch, os: os, variant: value["variant"].string)
}

private func operationDigestID(_ id: String) -> String {
  id.split(separator: ":", maxSplits: 1).last.map(String.init) ?? id
}

private func operationContainerID(_ id: String, noTrunc: Bool) -> String {
  let digest = operationDigestID(id)
  guard !noTrunc, digest.utf8.count == 64,
    digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
  else { return id }
  return String(digest.prefix(12))
}

private func operationUnique(_ values: [String]) -> [String] {
  var seen = Set<String>()
  return values.filter { seen.insert($0).inserted }
}

private func operationLabels(_ labels: [String: String]) -> String {
  labels.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
}

func containerDate(_ text: String) -> Date? {
  let parser = ISO8601DateFormatter()
  if let date = parser.date(from: text) { return date }
  parser.formatOptions.insert(.withFractionalSeconds)
  return parser.date(from: text)
}

private func operationCreatedAt(_ text: String) -> String {
  var timestamp = time_t(floor(containerDate(text)?.timeIntervalSince1970 ?? 0))
  var local = tm()
  guard localtime_r(&timestamp, &local) != nil else { return "" }
  var buffer = [CChar](repeating: 0, count: 96)
  let count = strftime(&buffer, buffer.count, "%Y-%m-%d %H:%M:%S %z %Z", &local)
  return String(decoding: buffer.prefix(count).map(UInt8.init(bitPattern:)), as: UTF8.self)
}

private func operationEllipsis(_ text: String, width: Int) -> String {
  let scalars = text.unicodeScalars
  var occupied = 0
  var prefixEnd = scalars.startIndex
  for index in scalars.indices {
    occupied += OutputTemplate.isWide(scalars[index]) ? 2 : 1
    if occupied > width { return String(scalars[..<prefixEnd]) + "\u{2026}" }
    if occupied < width { prefixEnd = scalars.index(after: index) }
  }
  return text
}

private func operationAge(_ text: String, suffix: String = " ago") -> String {
  guard let date = containerDate(text) else { return "" }
  let elapsed = Date().timeIntervalSince(date)
  let seconds = Int(elapsed)
  let minutes = seconds / 60
  let hours = Int(elapsed / 3600 + 0.5)
  let age: String
  switch seconds {
  case ..<1: age = "Less than a second"
  case 1: age = "1 second"
  case ..<60: age = "\(seconds) seconds"
  case ..<120: age = "About a minute"
  case ..<3600: age = "\(minutes) minutes"
  default:
    switch hours {
    case 1: age = "About an hour"
    case ..<48: age = "\(hours) hours"
    case ..<(24 * 14): age = "\(hours / 24) days"
    case ..<(24 * 60): age = "\(hours / (24 * 7)) weeks"
    case ..<(24 * 730): age = "\(hours / (24 * 30)) months"
    default: age = "\(seconds / (3600 * 24 * 365)) years"
    }
  }
  return age + suffix
}

func operationByteSize(_ size: Int) -> String {
  operationByteSize(size, binary: false)
}

private func operationByteSize(_ size: Int, binary: Bool) -> String {
  let units =
    binary ? ["B", "KiB", "MiB", "GiB", "TiB", "PiB"] : ["B", "kB", "MB", "GB", "TB", "PB"]
  let unitSize = binary ? 1024.0 : 1000.0
  var value = Double(size)
  for unit in units {
    if abs(value) < unitSize || unit == units.last {
      return String(format: binary ? "%.4g%@" : "%.3g%@", value, unit)
    }
    value /= unitSize
  }
  return ""
}

func writeOperationStats(
  _ containers: [ContainerRecord], snapshots: [Value], format: String, aggregate: Bool,
  allProjects: Bool, noTrunc: Bool, template: OutputTemplate?, write: (Data) -> Void
) throws {
  let projectView = aggregate || allProjects
  let active = Dictionary(
    snapshots.compactMap { row in row["id"].string.map { ($0, row) } },
    uniquingKeysWith: { first, _ in first })
  let groups: [[ContainerRecord]]
  if aggregate {
    let projects = Dictionary(grouping: containers) { $0.project ?? "" }
    groups = projects.keys.sorted().compactMap { projects[$0] }
  } else {
    groups = containers.map { [$0] }
  }
  let rows = groups.compactMap { group -> Value? in
    guard let record = group.first else { return nil }
    let samples = group.compactMap { active[$0.id] }
    let zeroMissing = projectView || group.allSatisfy(\.operationFinished)
    func sum(_ field: String) -> Int? {
      let values = samples.compactMap { $0[field].int }
      guard !values.isEmpty else { return zeroMissing ? 0 : nil }
      var total = 0
      for number in values {
        let next = total.addingReportingOverflow(number)
        guard !next.overflow else { return nil }
        total = next.partialValue
      }
      return total
    }
    func percentage(_ fraction: Double?) -> Value {
      fraction.map { .string(String(format: "%.2f%%", $0 * 100)) } ?? "--"
    }
    func sizes(_ first: String, _ second: String, binary: Bool = false) -> Value {
      .string(
        [first, second].map { field in
          sum(field).map { operationByteSize($0, binary: binary) } ?? "--"
        }.joined(separator: " / "))
    }
    let cpu = samples.compactMap { $0["cpuUtilization"].string.flatMap(Double.init) }
    let usage = sum("memoryUsageBytes")
    let limit = sum("memoryLimitBytes")
    var row: Value = [
      "CPUPerc": percentage(cpu.isEmpty && !zeroMissing ? nil : cpu.reduce(0, +)),
      "NetIO": samples.isEmpty && !zeroMissing ? "--" : sizes("networkRxBytes", "networkTxBytes"),
      "BlockIO": samples.isEmpty && !zeroMissing
        ? "--" : sizes("blockReadBytes", "blockWriteBytes"),
    ]
    if projectView {
      row["Project"] = .string(record.project ?? "")
      row["PIDs"] = sum("numProcesses").map(Value.int) ?? .null
    } else {
      row["ID"] = .string(operationContainerID(record.id, noTrunc: noTrunc))
      row["Container"] = .string(record.id)
      row["PIDs"] = .string(sum("numProcesses").map(String.init) ?? "--")
    }
    if aggregate {
      row["Containers"] = .int(group.count)
      row["MemUsage"] = .string(usage.map { operationByteSize($0, binary: true) } ?? "--")
    } else {
      row["Name"] = .string(record.id)
      row["MemUsage"] = sizes("memoryUsageBytes", "memoryLimitBytes", binary: true)
      if let usage, let limit, limit > 0 {
        row["MemPerc"] = percentage(Double(usage) / Double(limit))
      } else {
        row["MemPerc"] = zeroMissing ? "0.00%" : "--"
      }
    }
    return row
  }
  var columns = [
    (projectView ? "Project" : "ID", projectView ? "PROJECT" : "CONTAINER ID"),
    (aggregate ? "Containers" : "Name", aggregate ? "CONTAINERS" : "NAME"),
    ("CPUPerc", "CPU %"), ("MemUsage", aggregate ? "MEM USAGE" : "MEM USAGE / LIMIT"),
  ]
  if !aggregate { columns.append(("MemPerc", "MEM %")) }
  columns += [("NetIO", "NET I/O"), ("BlockIO", "BLOCK I/O"), ("PIDs", "PIDS")]
  if projectView && ["json", "{{json.}}"].contains(format.lowercased()) {
    for row in rows {
      let fields = try columns.map { key, _ in
        try Value.string(key).json() + ":" + row[key].json()
      }
      write(Data(("{" + fields.joined(separator: ",") + "}\n").utf8))
    }
    return
  }
  try printOperationOutput(
    rows, columns: columns, format: format, headers: ["Container": "CONTAINER"],
    context: projectView ? nil : .stats, template: template, write: write)
}

func printOperationTable(_ headers: [String], _ rows: [[String]]) {
  let lines = [headers] + rows
  var widths: [Int] = []
  for row in lines {
    for (index, cell) in row.dropLast().enumerated() {
      if index == widths.count { widths.append(0) }
      widths[index] = max(widths[index], cell.count)
    }
  }
  for row in lines {
    let cells = row.enumerated().map { index, cell in
      index < row.count - 1 && widths.indices.contains(index)
        ? cell + String(repeating: " ", count: max(4, widths[index] + 2) - cell.count)
        : cell
    }
    print(cells.joined())
  }
}

func printOperationOutput(
  _ rows: [Value], columns: [(String, String)], format: String, jsonArray: Bool = false,
  headers: [String: String] = [:], context: OutputTemplate.Context? = nil,
  template: OutputTemplate? = nil,
  labels: @autoclosure () -> [(String, [String: String])]? = nil,
  write: (Data) -> Void = FileHandle.standardOutput.write
) throws {
  let selected = context == nil ? format.lowercased() : format
  if selected == "table" || (selected == "" && context != .volume)
    || (selected == "pretty" && context == nil)
  {
    let lines =
      [columns.map(\.1)]
      + rows.map { row in
        columns.map { row[$0.0].string ?? "" }
      }
    try OutputTemplate.writeTable(
      lines.map { Data($0.joined(separator: "\t").utf8) },
      minimumWidth: context == nil ? 20 : 10, write: write)
  } else if ["json", "{{json.}}"].contains(selected) && context == nil {
    for row in selected == "json" && jsonArray ? [.array(rows)] : rows {
      write(Data((try row.json() + "\n").utf8))
    }
  } else {
    guard let context else {
      throw ComposeError("unsupported output format '\(format)'; use table or json")
    }
    try (template ?? OutputTemplate(selected == "json" ? "{{json .}}" : selected)).write(
      rows, columns: columns, headers: headers, context: context,
      labels: labels().map { Dictionary($0, uniquingKeysWith: { first, _ in first }) },
      write: write)
  }
}
