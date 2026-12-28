import Foundation

extension CreateArguments {
  mutating func addMountFlags(imageVolumes: [String]) throws {
    var mounts = config["volumes"].array
    let overrides = oneOff ? options.values("volume") : []
    var overridden = Set<String>()
    if !overrides.isEmpty {
      let input: Value = ["volumes": .array(overrides.map(Value.string))]
      let normalized = try Normalizer.service(
        input, name: service, directory: .currentDirectory(), options: options)
      for mount in normalized["volumes"].array {
        let target = try containerMountTarget(mount["target"].string)
        overridden.insert(target)
        mounts.removeAll { (try? containerMountTarget($0["target"].string)) == target }
        mounts.append(mount)
      }
    }

    let firstMount = argv.endIndex
    var targets = Set<String>()
    for mount in mounts {
      let target = try containerMountTarget(mount["target"].string)
      try claim(target, in: &targets)
      let arguments = try mountArgument(
        mount, target: target, isOverride: overridden.contains(target))
      add(arguments.flag, arguments.value)
    }
    var bindTargets = targets
    for spec in config["tmpfs"].strings {
      let fields = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      let target = try containerMountTarget(fields.first.map(String.init))
      try claim(target, in: &targets)
      let options = try fields.dropFirst().first.map { try tmpfsOptions(String($0)) } ?? []
      volumeExports.append(
        InheritedVolume(target: target, source: .unavailable("tmpfs"), readOnly: false))
      add(
        "--tmpfs",
        ([target] + (options.isEmpty ? [] : [options.joined(separator: ",")])).joined(
          separator: ":"))
    }
    for kind in ["secrets", "configs"] {
      let files = try config[kind].array.map { try fileMount($0, kind: kind) }
      let selected = files.reversed().filter { mount in
        mount.definition["file"].isNull || bindTargets.insert(mount.target).inserted
      }
      for mount in selected.reversed() {
        let target = mount.target
        try claim(target, in: &targets)
        let file = try prepareFileMount(mount, kind: kind, target: target)
        let arguments = try bindArgument(path: file, target: target, readOnly: true)
        add(arguments.flag, arguments.value)
      }
    }
    if !config["volumes_from"].array.isEmpty {
      let start = argv.count
      try inheritVolumes(excluding: &targets)
      let fingerprint = digest(try Value.array(argv[start...].map(Value.string)).json())
      volumeInheritanceHash = fingerprint
      add("--label", "\(VolumeSource.hashLabel)=\(fingerprint)")
    }
    try prepareBindFiles(from: firstMount)
    let hostField = ["extra_hosts", "links", "external_links"].first {
      !config[$0].array.isEmpty
    }
    let hostname = config["hostname"].string ?? ""
    let customName = !hostname.isEmpty || !(config["domainname"].string ?? "").isEmpty
    let needsHosts =
      !config["networks"].object.isEmpty || hostField != nil || modelRelay != nil
      || (customName && config["network_mode"].string != "none")
    if !hostname.isEmpty, hostname != ServiceHosts.guestHostname(for: name),
      targets.insert("/etc/hostname").inserted
    {
      // The guest agent writes the original hostname before applying UTS sysctls.
      let path = try stageMount(
        Data((hostname + "\n").utf8), kind: "hostname", target: "/etc/hostname", mode: 0o444)
      let arguments = try bindArgument(path: path, target: "/etc/hostname", readOnly: true)
      add(arguments.flag, arguments.value)
    }
    for path in imageVolumes {
      let target = try containerMountTarget(path)
      if needsHosts && target == "/etc/hosts" { continue }
      guard targets.insert(target).inserted else { continue }
      let arguments = try mountArgument(["type": "volume"], target: target, isOverride: false)
      add(arguments.flag, arguments.value)
    }
    guard needsHosts else { return }
    let mounted = !targets.contains("/etc/hosts")
    if !mounted, let hostField {
      throw invalid("\(hostField) conflicts with an explicit /etc/hosts mount")
    }
    if !mounted, modelRelay != nil {
      throw invalid("a Mac model relay conflicts with an explicit /etc/hosts mount")
    }
    let settings = try ServiceHosts(
      project: project, service: service, config: config,
      useAliases: !oneOff || options.has("use-aliases"), mounted: mounted, modelRelay: modelRelay)
    hosts = settings
    files.append(try settings.file(project: project.name, id: name))
    if mounted {
      let arguments = try bindArgument(
        path: project.hostFile(name).path, target: "/etc/hosts", readOnly: true)
      add(arguments.flag, arguments.value)
    }
  }

  private mutating func prepareBindFiles(from firstMount: Int) throws {
    let directory = project.runtimeFiles(name)
    let binds = volumeExports.compactMap { mount -> (InheritedVolume, String, BindMountIdentity)? in
      guard case .bind(let path, _, _) = mount.source, let source = BindMountIdentity(path) else {
        return nil
      }
      return (mount, path, source)
    }
    let shared = Set(
      binds.compactMap { _, _, source in
        source.info.st_mode & S_IFMT == S_IFDIR ? source.path : nil
      })
    for (mount, path, source) in binds {
      let receipt = source.receipt(in: directory, target: mount.target)
      if existing != nil,
        (try? RuntimeFileSnapshot.read(path: receipt.location.path)) != receipt.contents
      {
        fileSnapshotChanged = true
      }
      guard source.info.st_mode & S_IFMT == S_IFREG,
        shared.contains(URL(fileURLWithPath: source.path).deletingLastPathComponent().path)
      else { continue }
      guard mount.readOnly else {
        throw unsupported(
          "writable file mount at '\(mount.target)' beside its mounted parent",
          detail: "use the file in the directory mount or mount the file read-only")
      }
      guard source.info.st_mode & 0o400 != 0 else {
        throw unsupported(
          "owner-unreadable file mount at '\(mount.target)' beside its mounted parent")
      }
      let mirror = BindFileMirror(source: source, directory: directory, target: mount.target)
      let direct = try bindArgument(path: path, target: mount.target, readOnly: mount.readOnly)
      guard let index = argv[firstMount...].firstIndex(of: direct.value), index > firstMount,
        argv[index - 1] == direct.flag
      else { throw invalid("cannot isolate file mount at '\(mount.target)'") }
      let isolated = try bindArgument(
        path: mirror.location.path, target: mount.target, readOnly: true)
      argv[index - 1] = isolated.flag
      argv[index] = isolated.value
      bindFileMirrors.append(mirror)
      if existing != nil,
        BindFileMirror.original(in: directory, target: mount.target, mounted: mirror.location.path)
          == nil
      {
        fileSnapshotChanged = true
      }
    }
  }

  private func bindSourceError(_ failure: InheritedVolume.BindFailure, target: String)
    -> ComposeError
  {
    invalid("volumes_from bind source at '\(target)' \(failure.rawValue)")
  }

  private mutating func inheritVolumes(excluding targets: inout Set<String>) throws {
    let explicitTargets = targets
    var available = inventory
    for spec in config["volumes_from"].strings {
      let reference = try VolumeSource(spec, service: service)
      let mounts: [InheritedVolume]
      let source = available.flatMap { reference.container($0, project: project.name) }
      if reference.kind == .service,
        volumeSources.contains(reference.name) || exportedMounts[reference.name] != nil,
        !(options.has("no-recreate") && source != nil)
      {
        guard let planned = exportedMounts[reference.name] else {
          throw invalid("volumes_from requires a planned replica of service '\(reference.name)'")
        }
        mounts = planned
      } else {
        if available == nil { available = try engine.cli.inventory() }
        guard let source = available.flatMap({ reference.container($0, project: project.name) }),
          source.id != name
        else { throw invalid("volumes_from source '\(spec)' has no matching container") }
        if reference.kind == .container, source.project == project.name,
          let service = source.service, volumeSources.contains(service)
        {
          throw invalid(
            "volumes_from source '\(spec)' is being reconciled. Reference service '\(service)' instead"
          )
        }
        mounts = try observedVolumes(from: source)
      }
      for mount in mounts where !explicitTargets.contains(mount.target) {
        guard targets.insert(mount.target).inserted else {
          throw invalid("more than one volumes_from mount targets '\(mount.target)'")
        }
        let readOnly = reference.readOnly || mount.readOnly
        switch mount.source {
        case .unavailable(let reason):
          throw unsupported("volumes_from", detail: "\(reason) at '\(mount.target)'")
        case .invalidBind(let failure):
          throw bindSourceError(failure, target: mount.target)
        case .bind(let path, let volume, let recursion):
          guard !isPrivateBind(path) else {
            throw bindSourceError(.privateRuntime, target: mount.target)
          }
          let arguments = try bindArgument(
            path: path, target: mount.target, readOnly: readOnly, recursion: recursion)
          if let volume { add("--label", "\(BindVolume.label(for: mount.target))=\(volume)") }
          add(arguments.flag, arguments.value)
        case .image(let source):
          let location = ImageMount.location(in: project.runtimeFiles(name), target: mount.target)
          let arguments = try stageImageMount(
            ImageMount(source: source, location: location), target: mount.target)
          add(arguments.flag, arguments.value)
        case .staged(let kind, let contents, let mode):
          let file = try stageMount(contents, kind: kind, target: mount.target, mode: mode)
          let arguments = try bindArgument(path: file, target: mount.target, readOnly: true)
          add(arguments.flag, arguments.value)
        case .volume(let name):
          let arguments = try namedVolume(name, target: mount.target, readOnly: readOnly)
          add(arguments.flag, arguments.value)
        }
        volumeExports.append(
          InheritedVolume(target: mount.target, source: mount.source, readOnly: readOnly))
      }
    }
  }

  private func observedVolumes(from record: ContainerRecord) throws -> [InheritedVolume] {
    let config = record.raw["configuration"]
    let privateDirectory = Project.runtimeDirectory.resolvingSymlinksInPath()
    return try config["mounts"].array.compactMap { mount in
      let target = try containerMountTarget(mount["destination"].string)
      let options = Set(mount["options"].strings)
      let source: InheritedVolume.Source
      if !mount["type"]["virtiofs"].isNull,
        let path = mount["source"].string, let owner = record.project, record.configHash != nil,
        record.service != nil, options == ["ro", "nosuid", "nodev", "noexec"],
        let snapshot = observedImageMount(project: owner, id: record.id, target: target, path: path)
      {
        source = .image(.snapshot(snapshot))
      } else if !options.isSubset(of: ["ro", "rw"]) {
        source = .unavailable("mount with Apple-only options")
      } else if let name = mount["type"]["volume"]["name"].string {
        source = .volume(name)
      } else if !mount["type"]["virtiofs"].isNull,
        let path = mount["source"].string, path.hasPrefix("/")
      {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let owner = record.project, target == "/etc/hosts" {
          let location = privateDirectory.appendingPathComponent("hosts")
            .appendingPathComponent(digest(owner)).appendingPathComponent(digest(record.id))
          if resolved == location.path { return nil }
        }
        if let owner = record.project, target == "/etc/hostname" {
          let directory = Project.runtimeFiles(project: owner, id: record.id)
          let location = stagedMountLocation(in: directory, key: digest("hostname/" + target))
          if resolved == location.resolvingSymlinksInPath().path { return nil }
        }
        let isPrivate = isPrivateBind(path)
        if !isPrivate && FileManager.default.fileExists(atPath: path) {
          let recursion =
            record.labels[BindRecursion.label(for: target)].flatMap(BindRecursion.init(rawValue:))
            ?? .enabled
          source = .bind(path, volume: record.volumeName(for: mount), recursion: recursion)
        } else if record.project == project.name, record.configHash != nil, record.service != nil,
          let original = BindFileMirror.original(
            in: project.runtimeFiles(record.id), target: target, mounted: path)
        {
          source = .bind(original.path)
        } else {
          source =
            observedStagedFile(
              record, target: target, path: path, resolved: resolved, options: options)
            ?? .invalidBind(isPrivate ? .privateRuntime : .unavailable)
        }
      } else {
        source = .unavailable("mount type")
      }
      return InheritedVolume(target: target, source: source, readOnly: options.contains("ro"))
    }
  }

  private func observedStagedFile(
    _ record: ContainerRecord, target: String, path: String, resolved: String, options: Set<String>
  ) -> InheritedVolume.Source? {
    guard record.project == project.name, record.service != nil, record.configHash != nil,
      options.contains("ro")
    else { return nil }
    let directory = project.runtimeFiles(record.id)
    let privateDirectory = Project.runtimeDirectory.resolvingSymlinksInPath()
    let expectedDirectory = privateDirectory.appendingPathComponent("files")
      .appendingPathComponent(digest(project.name)).appendingPathComponent(digest(record.id))
    for kind in ["secrets", "configs"] {
      let key = digest(kind + "/" + target)
      let legacy = expectedDirectory.appendingPathComponent(key)
      let legacyPath =
        resolved == legacy.path
        && (path == legacy.path || path == directory.appendingPathComponent(key).path)
      let isolated = stagedMountLocation(in: expectedDirectory, key: key)
      let isolatedPath =
        resolved == isolated.path
        && (path == isolated.path || path == stagedMountLocation(in: directory, key: key).path)
      guard legacyPath || isolatedPath, let file = try? RuntimeFileSnapshot.readStaged(path: path)
      else { continue }
      let snapshot = RuntimeFileSnapshot(
        file, receiptLocation: legacy.appendingPathExtension("snapshot"))
      if legacyPath || snapshot.current {
        return .staged(kind: kind, contents: file.contents, mode: file.mode)
      }
    }
    return nil
  }

  private func isPrivateBind(_ path: String) -> Bool {
    let privateDirectory = Project.runtimeDirectory
    let root = privateDirectory.resolvingSymlinksInPath().path
    let url = URL(fileURLWithPath: path)
    let resolved = url.resolvingSymlinksInPath().path
    let original = url.standardizedFileURL.path
    return resolved == "/" || resolved == root || resolved.hasPrefix(root + "/")
      || root.hasPrefix(resolved + "/") || original == privateDirectory.path
      || original.hasPrefix(privateDirectory.path + "/")
  }

  private mutating func mountArgument(_ mount: Value, target: String, isOverride: Bool) throws
    -> (
      flag: String, value: String
    )
  {
    let mountType = mount["type"].string ?? "volume"
    try checkFields(
      mount, allowing: [mountType, "type", "target", "source", "read_only", "consistency"],
      prefix: "volumes.")
    if let consistency = mount["consistency"].string, !["", "consistent"].contains(consistency),
      mountType != "bind" || !["default", "cached", "delegated"].contains(consistency)
    {
      throw unsupported("volumes.consistency", detail: consistency)
    }
    let readOnly = mount["read_only"].bool == true
    let source = mount["source"].string ?? ""
    switch mountType {
    case "bind":
      let bind = mount["bind"]
      try checkFields(
        bind, allowing: ["create_host_path", "propagation", "recursive", "selinux"],
        prefix: "volumes.bind.")
      let recursive = bind["recursive"].string ?? ""
      guard let recursion = recursive.isEmpty ? .enabled : BindRecursion(rawValue: recursive) else {
        throw unsupported("volumes.bind.recursive", detail: recursive)
      }
      if !bind["selinux"].isNull, !["z", "Z"].contains(bind["selinux"].string ?? "") {
        throw invalid("invalid volumes.bind.selinux")
      }
      if let propagation = bind["propagation"].string, !["", "rprivate"].contains(propagation) {
        throw unsupported("volumes.bind.propagation", detail: propagation)
      }
      guard !source.isEmpty else { throw invalid("bind mount at '\(target)' requires a source") }
      let path = absolutePath(source, relativeTo: project.directory)
      let fileExists = FileManager.default.fileExists(atPath: path)
      guard fileExists || bind["create_host_path"].bool == true else {
        throw invalid("bind source '\(path)' does not exist")
      }
      if !fileExists { bindDirectories.append(path) }
      volumeExports.append(
        InheritedVolume(
          target: target, source: .bind(path, recursion: recursion), readOnly: readOnly))
      return try bindArgument(path: path, target: target, readOnly: readOnly, recursion: recursion)
    case "volume":
      try checkFields(
        mount["volume"], allowing: ["nocopy", "subpath", "labels"], prefix: "volumes.volume.")
      let subpath = mount["volume"]["subpath"].string ?? ""
      let standalone = isOverride && !source.isEmpty && project.model["volumes"][source].isNull
      if !source.isEmpty,
        let binding = try standalone ? BindVolume.lookup(source) : project.bindVolume(source)
      {
        let path = try binding.mountPath(subpath: subpath)
        if !binding.readOnly, mount["volume"]["nocopy"].bool != true {
          volumeCopies.append(.init(destination: .bind(try VolumeDirectory(path)), target: target))
        }
        let readOnly = readOnly || binding.readOnly
        add("--label", "\(BindVolume.label(for: target))=\(binding.name)")
        volumeExports.append(
          InheritedVolume(
            target: target, source: .bind(path, volume: binding.name), readOnly: readOnly))
        return try bindArgument(path: path, target: target, readOnly: readOnly)
      }
      if !subpath.isEmpty {
        throw unsupported("volumes.volume.subpath", detail: "Apple disk volume")
      }
      let physicalName: String
      if standalone {
        physicalName = source
      } else if !source.isEmpty {
        guard project.model["volumes"].object[source] != nil else {
          throw invalid("references undefined volume '\(source)'. Declare it under volumes first")
        }
        physicalName = project.volumeName(source)
      } else {
        let previous = existing?.raw["configuration"]["mounts"].array.first {
          $0["destination"].string == target
        }?["type"]["volume"]["name"].string
        let anonymous = previous.flatMap { anonymousVolumes.contains($0) ? $0 : nil }
        if let anonymous, !renewAnonymous {
          physicalName = anonymous
        } else {
          if let anonymous { replacedAnonymousVolumes.insert(anonymous) }
          let volume = try AnonymousVolume(labels: mount["volume"]["labels"])
          physicalName = volume.name
          newAnonymousVolumes.append(volume)
        }
      }
      volumeExports.append(
        InheritedVolume(target: target, source: .volume(physicalName), readOnly: readOnly))
      if mount["volume"]["nocopy"].bool != true {
        volumeCopies.append(.init(destination: .disk(physicalName), target: target))
      }
      return try namedVolume(physicalName, target: target, readOnly: readOnly)
    case "image":
      try checkFields(mount["image"], allowing: ["subpath"], prefix: "volumes.image.")
      guard !source.isEmpty else { throw invalid("image mount at '\(target)' requires a source") }
      let owner = try ImageService(service, project: project)
      let image = try ImageTarget(source, platform: owner.target.platform).selected
      let location = ImageMount.location(in: project.runtimeFiles(name), target: target)
      let mount = try ImageMount(
        image: image, subpath: mount["image"]["subpath"].string ?? "", location: location)
      volumeExports.append(
        InheritedVolume(target: target, source: .image(mount.source), readOnly: true))
      return try stageImageMount(mount, target: target)
    case "tmpfs":
      guard source.isEmpty else { throw invalid("tmpfs mount at '\(target)' cannot have a source") }
      let tmpfs = mount["tmpfs"]
      try checkFields(tmpfs, allowing: ["size", "mode"], prefix: "volumes.tmpfs.")
      let size = try tmpfs["size"].isNull ? nil : bytes(tmpfs["size"], field: "tmpfs.size")
      let useMount =
        target.contains(":") && canUseMount(target)
        && (size ?? 0).isMultiple(of: 1 << 20)
      var options = [String]()
      if let size {
        options.append(useMount ? "size=\(size >> 20)M" : "size=\(size)")
      }
      if let mode = tmpfs["mode"].int {
        guard (0...0o7777).contains(mode) else { throw invalid("invalid tmpfs.mode") }
        options.append("mode=\(String(mode, radix: 8))")
      }
      if readOnly { options.append("ro") }
      volumeExports.append(
        InheritedVolume(target: target, source: .unavailable("tmpfs"), readOnly: readOnly))
      if useMount {
        let parts = ["type=tmpfs", "target=\(target)"] + options
        return ("--mount", parts.joined(separator: ","))
      }
      if target.contains(":") {
        return try nativeMount(.tmpfs, target: target, options: options)
      }
      return ("--tmpfs", options.isEmpty ? target : "\(target):\(options.joined(separator: ","))")
    default:
      throw unsupported("volumes.type", detail: mountType)
    }
  }

  private func observedImageMount(
    project owner: String, id: String, target: String, path: String
  ) -> ImageMountSnapshot? {
    let directory = Project.runtimeFiles(project: owner, id: id)
    let canonical = Project.runtimeDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("files").appendingPathComponent(digest(owner))
      .appendingPathComponent(digest(id))
    let location = ImageMount.location(in: canonical, target: target)
    guard path == location.path || path == ImageMount.location(in: directory, target: target).path
    else { return nil }
    return ImageMountSnapshot(location: location)
  }

  private mutating func stageImageMount(_ mount: ImageMount, target: String) throws -> (
    flag: String, value: String
  ) {
    imageMounts.append(mount)
    return try bindArgument(
      path: mount.location.path, target: target, readOnly: true,
      extra: ["nosuid", "nodev", "noexec"])
  }

  private mutating func bindArgument(
    path: String, target: String, readOnly: Bool, extra: [String] = [],
    recursion: BindRecursion = .enabled
  ) throws -> (flag: String, value: String) {
    guard !path.utf8.contains(0) else { throw invalid("bind source cannot contain NUL") }
    if recursion != .enabled {
      guard !readOnly else {
        throw unsupported(
          "volumes.bind.recursive", detail: "\(recursion.rawValue) on read-only mount '\(target)'")
      }
      add("--label", "\(BindRecursion.label(for: target))=\(recursion.rawValue)")
    }
    let options = (readOnly ? ["ro"] : []) + extra
    if path.contains(":") || target.contains(":") {
      var directory: ObjCBool = false
      guard extra.isEmpty, canUseMount(path), canUseMount(target),
        FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue
      else { return try nativeMount(.bind(path), target: target, options: options) }
      let flags = ["type=bind", "source=\(path)", "target=\(target)"]
      return ("--mount", (flags + (readOnly ? ["readonly"] : [])).joined(separator: ","))
    }
    let suffix = options.isEmpty ? "" : ":" + options.joined(separator: ",")
    return ("--volume", "\(path):\(target)\(suffix)")
  }

  private mutating func namedVolume(_ name: String, target: String, readOnly: Bool) throws
    -> (flag: String, value: String)
  {
    guard Project.validVolumeName(name) else {
      throw invalid("invalid Apple volume name '\(name)'")
    }
    if let previous = resources.volumes[name], previous == .writable || !readOnly {
      throw invalid("volume \(name) cannot be attached twice with write access")
    }
    resources.volumes[name] = readOnly ? .readOnly : .writable
    if !canUseMount(target) {
      if target.contains(":") {
        return try nativeMount(.volume(name), target: target, options: readOnly ? ["ro"] : [])
      }
      return ("--volume", "\(name):\(target)\(readOnly ? ":ro" : "")")
    }
    let parts = ["type=volume", "target=\(target)", "source=\(name)"]
    return ("--mount", (parts + (readOnly ? ["readonly"] : [])).joined(separator: ","))
  }

  private struct FileMount {
    let source: String
    let definition: Value
    let target: String
    let mode: String?
    let requestsOwnership: Bool
  }

  private func fileMount(_ resource: Value, kind: String) throws -> FileMount {
    try checkFields(
      resource, allowing: ["source", "target", "mode", "uid", "gid"], prefix: kind + ".")
    guard let source = resource["source"].string ?? resource.string, !source.isEmpty,
      let definition = project.model[kind].object[source]
    else { throw invalid("references undefined \(kind) source") }
    guard definition["external"].bool != true else {
      throw unsupported("\(kind).\(source)", detail: "external sources")
    }
    try checkFields(
      definition, allowing: ["external", "file", "labels", "name", "environment", "content"],
      prefix: "\(kind).\(source).")
    let ownership = ["uid", "gid"].filter { !resource[$0].isNull }
    for field in ownership {
      guard let value = resource[field].string, let id = UInt32(value) else {
        throw invalid("\(kind).\(source).\(field) must be a numeric ID")
      }
      guard id == 0 else {
        throw unsupported(
          "\(kind).\(source).\(field)", detail: "file shares cannot set guest ownership")
      }
    }
    let sources = ["file", "environment", "content"].filter { !definition[$0].isNull }
    guard sources.count == 1 else {
      throw invalid("\(kind).\(source) must have exactly one source")
    }
    let target = try containerMountTarget(
      fileMountDestination(resource, kind: kind, source: source))
    return FileMount(
      source: source, definition: definition, target: target, mode: resource["mode"].string,
      requestsOwnership: !ownership.isEmpty)
  }

  private mutating func prepareFileMount(_ mount: FileMount, kind: String, target: String) throws
    -> String
  {
    let source = mount.source
    let definition = mount.definition
    if definition["file"].isNull {
      let contents: String
      if let variable = definition["environment"].string {
        guard let value = project.resourceValue(kind, source) else {
          throw invalid("\(kind).\(source) requires environment variable \(variable)")
        }
        contents = value
      } else if kind == "configs", let value = definition["content"].string {
        contents = value
      } else {
        throw unsupported("\(kind).\(source).content")
      }
      return try stagedFile(
        Data(contents.utf8), kind: kind, target: target, source: source,
        mode: mount.mode ?? "0444", requestsOwnership: mount.requestsOwnership)
    }
    guard let file = definition["file"].string, !file.isEmpty else {
      throw invalid("\(kind).\(source) must reference a file")
    }
    let path = absolutePath(file, relativeTo: project.directory)
    let resolvedFile = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    if let mode = mount.mode {
      let contents = try RuntimeFileSnapshot.read(path: resolvedFile)
      return try stagedFile(
        contents, kind: kind, target: target, source: source, mode: mode,
        requestsOwnership: mount.requestsOwnership)
    }
    guard let bind = BindMountIdentity(resolvedFile), bind.info.st_mode & S_IFMT == S_IFREG,
      FileManager.default.isReadableFile(atPath: bind.path)
    else { throw invalid("\(kind).\(source) must be a readable regular file at '\(path)'") }
    try checkFileSharePermissions(
      bind.info.st_mode & 0o777, resource: "\(kind).\(source)",
      requestsOwnership: mount.requestsOwnership)
    volumeExports.append(
      InheritedVolume(target: target, source: .bind(path), readOnly: true))
    return path
  }

  private mutating func stagedFile(
    _ contents: Data, kind: String, target: String, source: String, mode: String,
    requestsOwnership: Bool
  ) throws -> String {
    guard let permissions = UInt16(mode, radix: 8), permissions <= 0o777 else {
      throw invalid("invalid file mode for \(kind).\(source)")
    }
    let mode = permissions & 0o555
    let resource = "\(kind).\(source)"
    guard mode & 0o400 != 0 else {
      throw unsupported(
        resource + ".mode", detail: "file shares require an owner-readable staged file")
    }
    try checkFileSharePermissions(mode, resource: resource, requestsOwnership: requestsOwnership)
    let location = try stageMount(contents, kind: kind, target: target, mode: mode)
    volumeExports.append(
      InheritedVolume(
        target: target, source: .staged(kind: kind, contents: contents, mode: mode), readOnly: true)
    )
    return location
  }

  private func checkFileSharePermissions(
    _ mode: UInt16, resource: String, requestsOwnership: Bool
  ) throws {
    guard mode & 0o044 != 0o044 else { return }
    let detail = "file shares can give other guest users access to files with restricted read modes"
    if requestsOwnership {
      throw unsupported(resource + " ownership with this mode", detail: detail)
    }
    if index == 1 {
      let message = "\(resource): Apple \(detail)"
      engine.cli.progressWarning(
        "service \(service): \(message)", resource: .service(service), text: message)
    }
  }

  private mutating func stageMount(
    _ contents: Data, kind: String, target: String, mode: UInt16
  ) throws -> String {
    let directory = project.runtimeFiles(name)
    let key = digest(kind + "/" + target)
    let location = stagedMountLocation(in: directory, key: key)
    let file = RuntimeFile(location: location, contents: contents, mode: mode)
    let receipt = directory.appendingPathComponent(key).appendingPathExtension("snapshot")
    let snapshot = RuntimeFileSnapshot(file, receiptLocation: receipt)
    if existing != nil && !snapshot.current { fileSnapshotChanged = true }
    files += [file, snapshot.receipt]
    return location.path
  }

  private func tmpfsOptions(_ specification: String) throws -> [String] {
    guard !specification.isEmpty else { return [] }
    return try specification.split(separator: ",", omittingEmptySubsequences: false).map { part in
      let fields = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      switch (fields.first, fields.count) {
      case ("size", 2):
        return "size=\(try bytes(.string(String(fields[1])), field: "tmpfs size"))"
      case ("mode", 2):
        guard let mode = UInt16(fields[1], radix: 8), mode <= 0o7777 else {
          throw invalid("invalid tmpfs mode")
        }
        return "mode=\(String(mode, radix: 8))"
      case ("uid", 2), ("gid", 2):
        guard UInt32(fields[1]) != nil else { throw invalid("invalid tmpfs ownership") }
        return String(part)
      case ("nr_blocks", 2), ("nr_inodes", 2):
        guard !fields[1].isEmpty else { throw invalid("missing value for tmpfs \(fields[0])") }
        return String(part)
      case ("ro", 1), ("rw", 1), ("dev", 1), ("nodev", 1), ("exec", 1), ("noexec", 1), ("suid", 1),
        ("nosuid", 1), ("atime", 1), ("noatime", 1), ("diratime", 1), ("nodiratime", 1),
        ("relatime", 1), ("norelatime", 1), ("strictatime", 1), ("nostrictatime", 1),
        ("sync", 1), ("async", 1), ("dirsync", 1):
        return String(part)
      default:
        throw unsupported("tmpfs option", detail: String(part))
      }
    }
  }

  private func containerMountTarget(_ raw: String?) throws -> String {
    guard let raw, raw.hasPrefix("/"), !raw.utf8.contains(0) else {
      throw invalid("mount target must be an absolute container path")
    }
    let target = cleanContainerPath(raw)
    guard target != "/" else { throw invalid("cannot mount over the container root") }
    return target
  }

  private func claim(_ target: String, in targets: inout Set<String>) throws {
    guard targets.insert(target).inserted else {
      throw invalid("more than one mount targets '\(target)'")
    }
  }

  private func canUseMount(_ path: String) -> Bool {
    !path.contains(",") && !path.contains("=")
  }

  private mutating func nativeMount(
    _ source: NativeMount.Source, target: String, options: [String]
  ) throws -> (flag: String, value: String) {
    needsAPI = true
    let mount = NativeMount(source: source, target: target, options: options)
    return ("--filesystem", try mount.argument())
  }
}

func fileMountDestination(_ resource: Value, kind: String, source: String) -> String {
  let target = resource["target"].string ?? source
  if target.hasPrefix("/") { return target }
  return (kind == "secrets" ? "/run/secrets/" : "/") + target
}

func stagedMountLocation(in directory: URL, key: String) -> URL {
  // Apple attaches a file mount's parent directory to the guest using virtiofs.
  directory.appendingPathComponent("mounts").appendingPathComponent(key)
    .appendingPathComponent("contents")
}
