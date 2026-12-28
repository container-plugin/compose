import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct CopyTests {
  @Test func transfersBinaryArchivesThroughTheSelectedReplicas() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    for guest in ["first", "second", "oneoff"] {
      try fixture.addGuest(guest, index: guest == "second" ? 2 : 1, oneOff: guest == "oneoff")
    }
    let directory = "/input space;$(exit 123)"
    let member = "-blob.bin"
    for guest in ["first", "second", "oneoff"] {
      try fixture.makeDirectory("guests/\(guest)\(directory)")
    }
    let payload = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
    try payload.write(to: fixture.path(member))
    let archive = try fixture.tar(["-cf", "-", "--", member])
    try #require(archive.status == 0, Comment(rawValue: archive.error))

    let imported = try fixture.compose(["-", "app:\(directory)"], input: archive.output)
    try #require(imported.status == 0, Comment(rawValue: imported.error))
    #expect(imported.output.isEmpty)
    for guest in ["first", "second"] {
      #expect(
        try Data(contentsOf: fixture.path("guests/\(guest)\(directory)/\(member)")) == payload)
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.path("guests/oneoff\(directory)/\(member)").path))
    #expect(try fixture.spoolContents().isEmpty)

    let all = try fixture.compose(["-a", "--all", "-", "app:\(directory)"], input: archive.output)
    try #require(all.status == 0, Comment(rawValue: all.error))
    #expect(try Data(contentsOf: fixture.path("guests/oneoff\(directory)/\(member)")) == payload)
    let source = "app:\(directory)/\(member)"
    let first = try fixture.compose([source, "-"])
    let second = try fixture.compose(["--archive", "--index", "2", source, "-"])
    try #require(
      first.status == 0 && second.status == 0, Comment(rawValue: first.error + second.error))
    #expect(first.output == second.output)
    let extracted = try fixture.tar(["-xOf", "-", "--", member], input: second.output)
    #expect(extracted.status == 0 && extracted.output == payload)

    let distinct = Data([0, 255, 17])
    try distinct.write(to: fixture.path("guests/second\(directory)/\(member)"))
    let selected = try fixture.compose(["--index", "2", source, "-"])
    let selectedFile = try fixture.tar(["-xOf", "-", "--", member], input: selected.output)
    #expect(selected.status == 0 && selectedFile.status == 0 && selectedFile.output == distinct)
    for guest in ["first", "second", "oneoff"] {
      #expect(try fixture.guestScratchContents(guest).isEmpty)
    }
  }

  @Test func copyUploadsOnlyToOwnedWorkloads() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2)
    try fixture.addGuest("oneoff", index: 2, oneOff: true)
    try fixture.addGuest(
      "hook",
      labels: [
        Label.project: "copy-test", Label.service: "app", Label.hash: "fixture",
        Label.number: "2", Label.oneOff: "True", "com.docker.compose.hook": "pre_start",
      ])
    try fixture.addGuest(
      "label-only", labels: [Label.project: "copy-test", Label.service: "app"])

    for (file, flags, targets) in [
      ("default", [], ["first", "second"]),
      ("all", ["--all"], ["first", "second", "oneoff"]),
      ("indexed", ["--all", "--index=2"], ["second"]),
    ] {
      let payload = Data(file.utf8)
      try payload.write(to: fixture.path(file))
      let result = try fixture.compose(flags + [file, "app:/"])
      try #require(result.status == 0, Comment(rawValue: result.error))
      for guest in ["first", "second", "oneoff", "hook", "label-only"] {
        let destination = fixture.path("guests/\(guest)/\(file)")
        if targets.contains(guest) {
          #expect(try Data(contentsOf: destination) == payload)
        } else {
          #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
      }
    }
  }

  @Test func dryRunLeavesInputAndGuestDirectoriesUntouched() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2)
    let pending = Pipe()
    defer { try? pending.fileHandleForWriting.close() }
    let imported = try fixture.compose(
      ["-", "app:/missing"], source: pending.fileHandleForReading, dryRun: true)
    #expect(imported.status == 0 && imported.output.isEmpty)
    #expect(imported.error.contains("[dry-run]"))
    let exported = try fixture.compose(["app:/missing", "-"], dryRun: true)
    #expect(exported.status == 0 && exported.output.isEmpty)
    #expect(exported.error.contains("[dry-run]"))
    try fixture.addGuest("second", index: 2, state: "stopped")
    let stopped = try fixture.compose(["-", "app:/"], source: pending.fileHandleForReading)
    #expect(stopped.status != 0 && stopped.error.contains("running container"))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func reportsInvalidStreamsAndFailedExtraction() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2)
    for operands in [["-", "-"], ["-", "./local"], ["app:/source", "app:/target"]] {
      let result = try fixture.compose(operands)
      #expect(result.status != 0 && result.output.isEmpty)
    }
    let ownership = try fixture.compose(["-a", "app:/source", "./local"])
    #expect(ownership.status != 0 && ownership.error.contains("first:/source"))
    let missing = try fixture.compose(["-", "app:/missing"], input: Data("invalid tar".utf8))
    #expect(missing.status != 0 && missing.error.contains("first:/missing"))
    #expect(try fixture.spoolContents().isEmpty)
    try fixture.makeDirectory("guests/second/target")
    let malformed = try fixture.compose(
      ["--index", "2", "-", "app:/target"], input: Data("invalid tar".utf8))
    #expect(malformed.status != 0 && malformed.error.contains("second:/target"))
    #expect(try fixture.guestScratchContents("first").isEmpty)
    #expect(try fixture.guestScratchContents("second").isEmpty)
  }

  @Test func uploadsWithoutGuestTemporaryDirectory() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest")
    try FileManager.default.removeItem(at: fixture.path("guests/guest/tmp"))
    try fixture.makeDirectory("guests/guest/mounted")
    let payload = Data([0, 255, 17])
    try payload.write(to: fixture.path("payload"))

    let file = try fixture.compose(["payload", "app:/mounted/"])
    try #require(file.status == 0, Comment(rawValue: file.error))
    #expect(try Data(contentsOf: fixture.path("guests/guest/mounted/payload")) == payload)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.path("guests/guest").path)
        == ["mounted"])
  }

  @Test func streamsToWritableDirectoryWhenGuestRootCannotStage() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest")
    try fixture.makeDirectory("guests/guest/mounted")
    try Data().write(to: fixture.path("records/guest.no-stage"))
    let payload = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
    try payload.write(to: fixture.path("payload"))
    let archive = try fixture.tar(["-cf", "-", "payload"])
    try #require(archive.status == 0, Comment(rawValue: archive.error))

    let imported = try fixture.compose(["-", "app:/mounted"], input: archive.output)
    try #require(imported.status == 0, Comment(rawValue: imported.error))
    #expect(try Data(contentsOf: fixture.path("guests/guest/mounted/payload")) == payload)
    let malformed = try fixture.compose(["-", "app:/mounted"], input: Data("invalid tar".utf8))
    #expect(malformed.status != 0 && malformed.error.contains("guest:/mounted"))
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.path("guests/guest/mounted").path)
        == ["payload"])
    #expect(try fixture.guestScratchContents("guest").isEmpty)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func refusesIndirectGuestDirectoriesBeforeWritingToAnyReplica() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2)
    try fixture.makeDirectory("guests/first/mounted")
    try fixture.makeDirectory("guests/second/target/nested")
    try fixture.link("guests/second/mounted", to: "target")
    try fixture.makeDirectory("guests/first/mounted/nested")
    try Data([0, 255, 17]).write(to: fixture.path("payload"))

    let pending = Pipe()
    defer { try? pending.fileHandleForWriting.close() }
    for args in [["payload"], ["-"]] {
      let refused = try fixture.compose(
        args + ["app:/mounted/nested/"], source: pending.fileHandleForReading)
      #expect(
        refused.status != 0
          && refused.error.contains("second:/mounted/nested/")
          && refused.error.contains("symbolic link"))
    }
    for directory in ["first/mounted/nested", "second/target/nested"] {
      #expect(
        try FileManager.default.contentsOfDirectory(
          atPath: fixture.path("guests/\(directory)").path
        )
        .isEmpty)
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func archivesPathsAcrossReplicasAndRenamesFilesAndDirectories() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2)
    try fixture.makeDirectory("bundle")
    try fixture.makeDirectory("guests/first/existing")
    let member = "conf'[$];\n"
    let bytes = Data([0, 255, 0, 10])
    try bytes.write(to: fixture.path("bundle/" + member))
    try fixture.link("bundle/link", to: member)
    try FileManager.default.linkItem(
      at: fixture.path("bundle/" + member), to: fixture.path("bundle/hard"))

    let upload = try fixture.compose(["-a", "bundle", "app:/existing"])
    try #require(upload.status == 0, Comment(rawValue: upload.error))
    for (guest, location) in [("first", "existing/bundle"), ("second", "existing")] {
      let target = "guests/\(guest)/\(location)"
      #expect(try Data(contentsOf: fixture.path(target + "/" + member)) == bytes)
      #expect(
        try FileManager.default.destinationOfSymbolicLink(
          atPath: fixture.path(target + "/link").path) == member)
      #expect(try fixture.metadata(target + "/" + member)[.ownerAccountID] as? UInt32 == getuid())
      #expect(
        try fixture.metadata(target + "/" + member)[.groupOwnerAccountID] as? UInt32 == getgid())
    }

    let repeated = try fixture.compose(["-a", "--index", "1", "bundle", "app:/existing"])
    try #require(repeated.status == 0, Comment(rawValue: repeated.error))

    let download = try fixture.compose(["-a", "--index", "2", "app:/existing", "renamed[$]"])
    try #require(download.status == 0, Comment(rawValue: download.error))
    #expect(try Data(contentsOf: fixture.path("renamed[$]/" + member)) == bytes)
    #expect(
      try fixture.metadata("renamed[$]/" + member)[.systemFileNumber] as? NSNumber
        == fixture.metadata("renamed[$]/hard")[.systemFileNumber] as? NSNumber)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: fixture.path("renamed[$]/link").path) == member)

    try Data().write(to: fixture.path("guests/first/existing/file"))
    let replace = try fixture.compose([
      "-a", "--index", "1", "bundle/" + member, "app:/existing/file",
    ])
    try #require(replace.status == 0, Comment(rawValue: replace.error))
    #expect(try Data(contentsOf: fixture.path("guests/first/existing/file")) == bytes)
    try Data().write(to: fixture.path("file"))
    let localFile = try fixture.compose(["-a", "app:/existing/file", "file"])
    try #require(localFile.status == 0, Comment(rawValue: localFile.error))
    #expect(try Data(contentsOf: fixture.path("file")) == bytes)
    for arguments in [
      ["-a", "bundle", "app:/existing/file"], ["-a", "app:/existing/bundle", "file"],
      ["-a", "file", "app:/missing/"], ["-a", "app:/existing/file", "missing/"],
    ] {
      let invalid = try fixture.compose(arguments)
      #expect(invalid.status != 0)
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func followsTopLevelDirectoryLinksWithoutFollowingNestedLinks() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.makeDirectory("real")
    let bytes = Data([0, 255, 0, 10])
    try bytes.write(to: fixture.path("real/target"))
    try fixture.link("real/dangling", to: "absent")
    try fixture.link("alias", to: "real")
    let upload = try fixture.compose(["-aL", "alias", "app:/"])
    try #require(upload.status == 0, Comment(rawValue: upload.error))
    #expect(try Data(contentsOf: fixture.path("guests/first/alias/target")) == bytes)
    try fixture.link("guests/first/guest-link", to: "alias")
    let download = try fixture.compose(["-L", "app:/guest-link", "download"])
    try #require(download.status == 0, Comment(rawValue: download.error))
    #expect(try Data(contentsOf: fixture.path("download/target")) == bytes)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: fixture.path("download/dangling").path) == "absent")

    let preserved = try fixture.compose(["app:/guest-link", "preserved"])
    try #require(preserved.status == 0, Comment(rawValue: preserved.error))
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: fixture.path("preserved").path)
        == "alias")
    let preserveUpload = try fixture.compose(["alias", "app:/untouched-link"])
    try #require(preserveUpload.status == 0, Comment(rawValue: preserveUpload.error))
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: fixture.path("guests/first/untouched-link").path) == "real")

    let contents = try fixture.compose(["-a", "real/.", "app:/contents"])
    try #require(contents.status == 0, Comment(rawValue: contents.error))
    #expect(try Data(contentsOf: fixture.path("guests/first/contents/target")) == bytes)
  }

  @Test func rejectsUnsafeArchivesAndSymbolicLinkDestinations() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    let original = Data("original".utf8)
    try original.write(to: fixture.path("untouched"))
    try original.write(to: fixture.path("guests/first/untouched"))
    let bytes = Data("replacement".utf8)
    try bytes.write(to: fixture.path("payload"))
    try bytes.write(to: fixture.path("guests/first/payload"))
    try fixture.link("link", to: "untouched")
    try fixture.link("guests/first/link", to: "untouched")

    let download = try fixture.compose(["app:/payload", "link"])
    #expect(download.status != 0 && download.error.contains("symbolic link"))
    let upload = try fixture.compose(["payload", "app:/link"])
    #expect(upload.status != 0 && upload.error.contains("symbolic link"))
    #expect(try Data(contentsOf: fixture.path("untouched")) == original)
    #expect(try Data(contentsOf: fixture.path("guests/first/untouched")) == original)

    try fixture.makeDirectory("outside")
    try fixture.makeDirectory("guests/first/source/nested")
    try fixture.makeDirectory("downloads/source")
    try original.write(to: fixture.path("outside/payload"))
    try bytes.write(to: fixture.path("guests/first/source/nested/payload"))
    try fixture.link("downloads/source/nested", to: "../../outside")
    _ = try fixture.compose(["-a", "app:/source", "downloads"])
    #expect(try Data(contentsOf: fixture.path("outside/payload")) == original)

    for unsafe in ["../untouched", "/untouched"] {
      let archive = try fixture.tar(["-cPf", "-", "-s", "|^payload$|\(unsafe)|", "payload"])
      try #require(archive.status == 0, Comment(rawValue: archive.error))
      try archive.output.write(to: fixture.path("guest-archive"))
      let failure = try fixture.compose(["-a", "app:/payload", "untouched"])
      #expect(failure.status != 0 && failure.error.contains("unsafe copy archive path"))
      #expect(try Data(contentsOf: fixture.path("untouched")) == original)
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func downloadsStoppedReplicasFromTheirRootFilesystem() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("running")
    try fixture.addGuest("stopped", index: 2, state: "stopped")
    try fixture.makeDirectory("guests/stopped/data/subdir")
    let bytes = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
    try bytes.write(to: fixture.path("guests/stopped/underlying"))
    try FileManager.default.linkItem(
      at: fixture.path("guests/stopped/underlying"), to: fixture.path("guests/stopped/data/blob"))
    try FileManager.default.linkItem(
      at: fixture.path("guests/stopped/underlying"),
      to: fixture.path("guests/stopped/data/subdir/second"))
    try fixture.link("guests/stopped/data/keep", to: "blob")
    try fixture.link("guests/stopped/alias", to: "/data")
    try fixture.link("guests/stopped/cycle", to: "cycle")
    try fixture.exportGuest("stopped")
    let running = Data("running replica".utf8)
    try running.write(to: fixture.path("guests/running/revision"))
    try running.write(to: fixture.path("local"))
    let selected = try fixture.compose(["--index", "1", "local", "app:/uploaded"])
    try #require(selected.status == 0, Comment(rawValue: selected.error))
    #expect(try Data(contentsOf: fixture.path("guests/running/uploaded")) == running)
    let preferred = try fixture.compose(["app:/revision", "preferred"])
    try #require(preferred.status == 0, Comment(rawValue: preferred.error))
    #expect(try Data(contentsOf: fixture.path("preferred")) == running)

    let copy = try fixture.compose(["--index", "2", "--follow-link", "app:/alias", "renamed"])
    try #require(copy.status == 0, Comment(rawValue: copy.error))
    #expect(try Data(contentsOf: fixture.path("renamed/blob")) == bytes)
    #expect(
      try fixture.metadata("renamed/blob")[.systemFileNumber] as? NSNumber
        == fixture.metadata("renamed/subdir/second")[.systemFileNumber] as? NSNumber)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: fixture.path("renamed/keep").path)
        == "blob")

    let link = try fixture.compose(["--index", "2", "app:/alias", "link"])
    try #require(link.status == 0, Comment(rawValue: link.error))
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: fixture.path("link").path)
        == "/data")

    let stream = try fixture.compose(["--index", "2", "app:/alias/subdir/../blob", "-"])
    try #require(stream.status == 0, Comment(rawValue: stream.error))
    let extracted = try fixture.tar(["-xOf", "-", "--", "blob"], input: stream.output)
    #expect(extracted.status == 0 && extracted.output == bytes)
    let cycle = try fixture.compose(["--index", "2", "-L", "app:/cycle", "-"])
    #expect(cycle.status != 0 && cycle.output.isEmpty && cycle.error.contains("symbolic link"))
    let missing = try fixture.compose(["--index", "2", "app:/missing", "-"])
    #expect(
      missing.status != 0 && missing.output.isEmpty && missing.error.contains("does not exist"))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test(arguments: ["sh", "tar"])
  func downloadsRunningRootFilesystemWithoutGuestTools(_ missingTool: String) throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest", mounts: ["/mnt"])
    try fixture.makeDirectory("guests/guest/tree")
    try fixture.makeDirectory("guests/guest/mnt")
    try Data().write(to: fixture.path("records/guest.no-" + missingTool))
    let bytes = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
    let payload = fixture.path("guests/guest/tree/payload")
    try bytes.write(to: payload)
    try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: payload.path)
    try FileManager.default.linkItem(at: payload, to: fixture.path("guests/guest/tree/hard"))
    try fixture.link("guests/guest/tree/dangling", to: "absent")
    try fixture.link("guests/guest/alias", to: "/tree")
    try bytes.write(to: fixture.path("guests/guest/mnt/backing-file"))
    try fixture.exportGuest("guest")

    let preserved = try fixture.compose(["app:/alias", "alias"])
    try #require(preserved.status == 0, Comment(rawValue: preserved.error))
    #expect(preserved.output.isEmpty && preserved.error.isEmpty)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: fixture.path("alias").path)
        == "/tree")

    let followed = try fixture.compose(["-aL", "app:/alias", "renamed"])
    try #require(followed.status == 0, Comment(rawValue: followed.error))
    #expect(try Data(contentsOf: fixture.path("renamed/payload")) == bytes)
    let metadata = try fixture.metadata("renamed/payload")
    #expect(metadata[.posixPermissions] as? Int == 0o751)
    #expect(metadata[.ownerAccountID] as? UInt32 == getuid())
    #expect(metadata[.groupOwnerAccountID] as? UInt32 == getgid())
    let hardLink = try fixture.metadata("renamed/hard")
    #expect(metadata[.systemFileNumber] as? NSNumber == hardLink[.systemFileNumber] as? NSNumber)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: fixture.path("renamed/dangling").path)
        == "absent")

    let stream = try fixture.compose(["app:/tree/payload", "-"])
    try #require(stream.status == 0, Comment(rawValue: stream.error))
    let extracted = try fixture.tar(["-xOf", "-", "payload"], input: stream.output)
    #expect(extracted.status == 0 && extracted.output == bytes)
    let mounted = try fixture.compose(["app:/mnt/backing-file", "renamed/payload"])
    #expect(mounted.status != 0 && mounted.error.contains("Apple export omits mounted path /mnt"))
    #expect(try Data(contentsOf: fixture.path("renamed/payload")) == bytes)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test(arguments: ["sh", "tar"])
  func downloadsMountedEntriesWithBusyBox(_ missingTool: String) throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest", mounts: ["/mnt"])
    try fixture.addBusyBox("guest")
    try Data().write(to: fixture.path("records/guest.no-" + missingTool))
    let member = "-bytes '[$];$(exit 99)\n"
    let bytes = Data([0, 255, 17])
    try fixture.makeDirectory("guests/guest/mnt/tree")
    try bytes.write(to: fixture.path("guests/guest/mnt/tree/" + member))
    try fixture.link("guests/guest/mnt/link", to: "tree/" + member)
    try fixture.link("guests/guest/mnt/directory-link", to: "tree")

    let preserved = try fixture.compose(["app:/mnt/link", "preserved"])
    try #require(preserved.status == 0, Comment(rawValue: preserved.error))
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: fixture.path("preserved").path)
        == "tree/" + member)

    for _ in 0..<2 {
      let followed = try fixture.compose(["-L", "app:/mnt/link", "-"])
      try #require(followed.status == 0, Comment(rawValue: followed.error))
      let extracted = try fixture.tar(["-xOf", "-", "--", "link"], input: followed.output)
      #expect(extracted.status == 0 && extracted.output == bytes)
      #expect(try fixture.spoolContents().isEmpty)
    }

    let directory = try fixture.compose(["app:/mnt/directory-link/", "download"])
    try #require(directory.status == 0, Comment(rawValue: directory.error))
    #expect(try Data(contentsOf: fixture.path("download/" + member)) == bytes)
    let literal = try fixture.compose(["app:/mnt/tree/" + member, "literal"])
    try #require(literal.status == 0, Comment(rawValue: literal.error))
    #expect(try Data(contentsOf: fixture.path("literal")) == bytes)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test(arguments: [false, true])
  func preservesGuestArchiveErrorsWhenToolsAreAvailable(_ busyBox: Bool) throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest")
    if busyBox {
      try fixture.addBusyBox("guest")
      try Data().write(to: fixture.path("records/guest.no-sh"))
    }
    let bytes = Data("stale export".utf8)
    try bytes.write(to: fixture.path("guests/guest/missing"))
    try fixture.exportGuest("guest")
    try FileManager.default.removeItem(at: fixture.path("guests/guest/missing"))
    let download = try fixture.compose(["app:/missing", "download"])
    #expect(download.status != 0 && download.error.contains("could not archive guest:/missing"))
    #expect(!FileManager.default.fileExists(atPath: fixture.path("download").path))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func copiesNamesWithColonsInExplicitLocalAndGuestPaths() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest")
    let bytes = Data("contents".utf8)
    try bytes.write(to: fixture.path("host:source"))
    let upload = try fixture.compose(["./host:source", "app:/guest:target"])
    try #require(upload.status == 0, Comment(rawValue: upload.error))
    #expect(try Data(contentsOf: fixture.path("guests/guest/guest:target")) == bytes)

    let downloaded = fixture.path("host:target")
    let download = try fixture.compose(["app:/guest:target", downloaded.path])
    try #require(download.status == 0, Comment(rawValue: download.error))
    #expect(try Data(contentsOf: downloaded) == bytes)
  }

  @Test(arguments: ["sh", "tar"])
  func uploadsPlainFilesToGuestsWithoutArchiveTools(_ missingTool: String) throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest", mounts: ["/mounted"])
    try fixture.makeDirectory("guests/guest/target")
    try Data().write(to: fixture.path("records/guest.no-" + missingTool))
    let bytes = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
    try bytes.write(to: fixture.path("upload"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644], ofItemAtPath: fixture.path("upload").path)
    try fixture.link("local-link", to: "upload")
    try fixture.exportGuest("guest")

    let uploaded = try fixture.compose(["upload", "app:/target/"])
    try #require(uploaded.status == 0, Comment(rawValue: uploaded.error))
    #expect(uploaded.output.isEmpty)
    #expect(try Data(contentsOf: fixture.path("guests/guest/target/upload")) == bytes)
    let followed = try fixture.compose(["-L", "local-link", "app:/renamed"])
    try #require(followed.status == 0, Comment(rawValue: followed.error))
    #expect(try Data(contentsOf: fixture.path("guests/guest/renamed")) == bytes)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func checksMinimalUploadTargetsBeforeChangingAnyReplica() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2, mounts: ["/mounted"])
    try Data().write(to: fixture.path("records/second.no-sh"))
    let bytes = Data("keep".utf8)
    try bytes.write(to: fixture.path("guests/second/keep"))
    try fixture.makeDirectory("guests/second/target")
    try fixture.link("guests/second/alias", to: "target")
    try fixture.link("guests/second/target/payload", to: "../keep")
    try fixture.exportGuest("second")
    try Data("new".utf8).write(to: fixture.path("payload"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644], ofItemAtPath: fixture.path("payload").path)
    try fixture.link("source-link", to: "payload")

    for path in [
      "/alias/new", "/target", "/target/payload", "/missing/file", "/mounted/file",
      "/proc/self", "/keep",
    ] {
      let result = try fixture.compose(["payload", "app:" + path])
      #expect(
        result.status != 0 && result.error.contains("second"), "path \(path): \(result.error)")
    }
    for args in [["-a", "payload"], ["source-link"]] {
      let unsupported = try fixture.compose(args + ["app:/new"])
      #expect(unsupported.status != 0 && unsupported.error.contains("second"))
    }
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o777], ofItemAtPath: fixture.path("payload").path)
    let masked = try fixture.compose(["payload", "app:/new"])
    #expect(masked.status != 0 && masked.error.contains("second") && masked.error.contains("umask"))
    #expect(try Data(contentsOf: fixture.path("guests/second/keep")) == bytes)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.path("guests/first").path) == [
        "tmp"
      ])
    #expect(!FileManager.default.fileExists(atPath: fixture.path("guests/second/new").path))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test(arguments: ["sh", "tar"])
  func failsUploadBeforeStagingWhenAReplicaLacksGuestTools(_ missingTool: String) throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try fixture.addGuest("second", index: 2)
    try Data().write(to: fixture.path("records/second.no-" + missingTool))
    let bytes = Data("payload".utf8)
    try bytes.write(to: fixture.path("payload"))
    let upload = try fixture.compose(["payload", "app:/payload"])
    #expect(
      upload.status != 0
        && upload.error.contains("copying into second requires guest " + missingTool))
    for guest in ["first", "second"] {
      #expect(!FileManager.default.fileExists(atPath: fixture.path("guests/\(guest)/payload").path))
      #expect(try fixture.guestScratchContents(guest).isEmpty)
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func createsRegularFilesInVerifiedStoppedBinds() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host/target")
    try fixture.addStoppedBind("first", source: "host")
    try fixture.addStoppedBind("second", index: 2, source: "host")
    let bytes = Data([0, 255, 10, 123])
    try bytes.write(to: fixture.path("payload"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o751], ofItemAtPath: fixture.path("payload").path)
    try fixture.link("copy-link", to: "payload")

    let renamed = try fixture.compose(["--index", "2", "payload", "app:/bind/renamed"])
    try #require(renamed.status == 0, Comment(rawValue: renamed.error))
    #expect(try Data(contentsOf: fixture.path("host/renamed")) == bytes)
    #expect(try fixture.metadata("host/renamed")[.posixPermissions] as? NSNumber == 0o751)
    #expect(
      try fixture.metadata("host/renamed")[.ownerAccountID] as? NSNumber
        == NSNumber(value: geteuid()))

    let shared = try fixture.compose(["-L", "copy-link", "app:/bind/target/"])
    try #require(shared.status == 0, Comment(rawValue: shared.error))
    #expect(try Data(contentsOf: fixture.path("host/target/copy-link")) == bytes)
    #expect(try fixture.spoolContents().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.path("guests/second/bind").path))
  }

  @Test func createsDirectoryTreesAndTarMembersInVerifiedStoppedBinds() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host/target")
    try fixture.makeDirectory("host/contents")
    try fixture.makeDirectory("bundle/nested")
    try fixture.addStoppedBind("first", source: "host")
    try fixture.addStoppedBind("second", index: 2, source: "host")
    let bytes = Data([0, 255, 10, 123])
    try bytes.write(to: fixture.path("bundle/nested/file"))
    try bytes.write(to: fixture.path("bundle/second"))
    try fixture.link("bundle/link", to: "nested/file")
    try FileManager.default.linkItem(
      at: fixture.path("bundle/nested/file"), to: fixture.path("bundle/nested/hard"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o751], ofItemAtPath: fixture.path("bundle/nested/file").path)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o511], ofItemAtPath: fixture.path("bundle/nested").path)
    defer {
      for directory in ["bundle/nested", "host/renamed/nested", "host/target/bundle/nested"] {
        try? FileManager.default.setAttributes(
          [.posixPermissions: 0o700], ofItemAtPath: fixture.path(directory).path)
      }
    }

    let directory = try fixture.compose(["bundle", "app:/bind/renamed/"])
    try #require(directory.status == 0, Comment(rawValue: directory.error))
    let archive = try fixture.tar(["-cf", "-", "--", "bundle"])
    try #require(archive.status == 0, Comment(rawValue: archive.error))
    let uploaded = try fixture.compose(["-", "app:/bind/target/"], input: archive.output)
    try #require(uploaded.status == 0, Comment(rawValue: uploaded.error))
    for copy in ["host/renamed", "host/target/bundle"] {
      #expect(try Data(contentsOf: fixture.path("\(copy)/nested/file")) == bytes)
      let file = try fixture.metadata("\(copy)/nested/file")
      let hard = try fixture.metadata("\(copy)/nested/hard")
      #expect(file[.systemFileNumber] as? NSNumber == hard[.systemFileNumber] as? NSNumber)
      #expect(file[.posixPermissions] as? NSNumber == 0o751)
      #expect(
        try fixture.metadata("\(copy)/nested")[.posixPermissions] as? NSNumber == 0o511)
      #expect(
        try FileManager.default.destinationOfSymbolicLink(atPath: fixture.path("\(copy)/link").path)
          == "nested/file")
    }

    let targetMode = try fixture.metadata("host/contents")[.posixPermissions] as? NSNumber
    let rooted = try fixture.tar(["-cf", "-", "-C", "bundle/nested", "."])
    try #require(rooted.status == 0, Comment(rawValue: rooted.error))
    let unpacked = try fixture.compose(["-", "app:/bind/contents"], input: rooted.output)
    try #require(unpacked.status == 0, Comment(rawValue: unpacked.error))
    #expect(try Data(contentsOf: fixture.path("host/contents/file")) == bytes)
    #expect(try fixture.metadata("host/contents")[.posixPermissions] as? NSNumber == targetMode)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func preservesGuestRootOwnershipOnStoppedBindUploads() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host")
    try fixture.makeDirectory("tree")
    try fixture.addStoppedBind("guest", source: "host")
    let bytes = Data("bind payload".utf8)
    try bytes.write(to: fixture.path("tree/file"))
    try fixture.link("tree/link", to: "file")
    let archive = try fixture.tar([
      "--uid", "0", "--gid", "0", "--numeric-owner", "-cf", "-", "tree",
    ])
    try #require(archive.status == 0, Comment(rawValue: archive.error))
    let uploaded = try fixture.compose(["--archive", "-", "app:/bind"], input: archive.output)
    try #require(uploaded.status == 0, Comment(rawValue: uploaded.error))
    #expect(try Data(contentsOf: fixture.path("host/tree/link")) == bytes)
    #expect(
      try fixture.metadata("host/tree/file")[.ownerAccountID] as? NSNumber
        == NSNumber(value: geteuid()))
    let downloaded = try fixture.compose(["-a", "app:/bind/tree", "-"])
    try #require(downloaded.status == 0, Comment(rawValue: downloaded.error))
    let listing = try fixture.tar(["--numeric-owner", "-tvf", "-"], input: downloaded.output)
    try #require(listing.status == 0, Comment(rawValue: listing.error))
    let members = String(decoding: listing.output, as: UTF8.self).split(separator: "\n")
    #expect(members.count == 3)
    for member in members {
      #expect(member.split(separator: " ").dropFirst(2).prefix(2).elementsEqual(["0", "0"]))
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func refusesNonRootBindArchiveOwnershipBeforeInstallingAnyMember() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host")
    try fixture.makeDirectory("tree")
    try fixture.addStoppedBind("guest", source: "host")
    try Data("first".utf8).write(to: fixture.path("first"))
    for (uid, gid) in [("0", "456"), ("123", "0")] {
      let initial = try fixture.tar([
        "--uid", "0", "--gid", "0", "--numeric-owner", "-cf", "copy.tar", "first",
      ])
      try #require(initial.status == 0, Comment(rawValue: initial.error))
      let append = try fixture.tar([
        "--uid", uid, "--gid", gid, "--numeric-owner", "-rf", "copy.tar", "tree",
      ])
      try #require(append.status == 0, Comment(rawValue: append.error))
      let archive = try Data(contentsOf: fixture.path("copy.tar"))
      let denied = try fixture.compose(["-a", "-", "app:/bind"], input: archive)
      #expect(denied.status != 0 && denied.error.contains("0:0"))
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: fixture.path("host").path).isEmpty)
      #expect(try fixture.spoolContents().isEmpty)
    }
  }

  @Test func createsStoppedBindTreeWithTheDestinationGroup() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    let host = URL(fileURLWithPath: "/private/tmp")
      .appendingPathComponent("compose-bind-test-" + UUID().uuidString)
    try #require(mkdir(host.path, 0o700) == 0)
    defer { try? FileManager.default.removeItem(at: host) }
    try fixture.addStoppedBind("guest", source: host.path)
    try fixture.makeDirectory("tree/nested")
    let bytes = Data("bind payload".utf8)
    try bytes.write(to: fixture.path("tree/nested/payload"))
    try fixture.link("tree/link", to: "nested/payload")

    let uploaded = try fixture.compose(["tree", "app:/bind/new"])
    try #require(uploaded.status == 0, Comment(rawValue: uploaded.error))
    let payload = host.appendingPathComponent("new/nested/payload")
    #expect(try Data(contentsOf: payload) == bytes)
    var parent = stat()
    try #require(lstat(host.path, &parent) == 0)
    for path in ["new", "new/nested", "new/nested/payload", "new/link"] {
      var member = stat()
      try #require(lstat(host.appendingPathComponent(path).path, &member) == 0)
      #expect(member.st_gid == parent.st_gid)
      #expect(member.st_uid == geteuid())
    }
  }

  @Test func createsImplicitAndLateDirectoryMembersInStoppedBinds() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    for directory in ["host/implicit", "host/late", "source/branch"] {
      try fixture.makeDirectory(directory)
    }
    try fixture.addStoppedBind("guest", source: "host")
    let bytes = Data("nested payload".utf8)
    try bytes.write(to: fixture.path("source/branch/payload"))
    let date = Date(timeIntervalSince1970: 1_100_000_000)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o711, .modificationDate: date],
      ofItemAtPath: fixture.path("source/branch").path)

    let implicit = try fixture.tar(["-cf", "-", "-C", "source", "branch/payload"])
    try #require(implicit.status == 0, Comment(rawValue: implicit.error))
    let uploaded = try fixture.compose(["-", "app:/bind/implicit"], input: implicit.output)
    try #require(uploaded.status == 0, Comment(rawValue: uploaded.error))
    #expect(try Data(contentsOf: fixture.path("host/implicit/branch/payload")) == bytes)
    #expect(
      try fixture.metadata("host/implicit/branch")[.posixPermissions] as? NSNumber == 0o755)

    let late = try fixture.tar([
      "--no-recursion", "-cf", "-", "-C", "source", "branch/payload", "branch",
    ])
    try #require(late.status == 0, Comment(rawValue: late.error))
    let explicit = try fixture.compose(["-", "app:/bind/late"], input: late.output)
    try #require(explicit.status == 0, Comment(rawValue: explicit.error))
    #expect(try Data(contentsOf: fixture.path("host/late/branch/payload")) == bytes)
    let directory = try fixture.metadata("host/late/branch")
    #expect(directory[.posixPermissions] as? NSNumber == 0o711)
    #expect(directory[.modificationDate] as? Date == date)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func refusesInferredDirectoryCollisionsBeforeChangingStoppedBinds() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("source/branch")
    try fixture.makeDirectory("host/existing/branch")
    try fixture.addStoppedBind("guest", source: "host")
    let bytes = Data("nested payload".utf8)
    try bytes.write(to: fixture.path("source/branch/payload"))
    try bytes.write(to: fixture.path("source/fresh"))
    try bytes.write(to: fixture.path("host/existing/branch/keep"))
    let before = try fixture.metadata("host/existing/branch")
    let implicit = try fixture.tar(["-cf", "-", "-C", "source", "fresh", "branch/payload"])
    try #require(implicit.status == 0, Comment(rawValue: implicit.error))
    let collision = try fixture.compose(["-", "app:/bind/existing"], input: implicit.output)
    #expect(
      collision.status != 0
        && collision.error.contains(
          "refusing to overwrite an existing bind entry at /bind/existing/branch")
    )

    #expect(try Data(contentsOf: fixture.path("host/existing/branch/keep")) == bytes)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.path("host/existing/branch").path)
        == ["keep"])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.path("host/existing").path)
        == ["branch"])
    let after = try fixture.metadata("host/existing/branch")
    for key in [
      FileAttributeKey.systemFileNumber, .ownerAccountID, .groupOwnerAccountID,
      .posixPermissions, .modificationDate,
    ] {
      #expect((before[key] as? NSObject) == (after[key] as? NSObject))
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func rejectsUnsafeTarMembersBeforeChangingStoppedBinds() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host/dest")
    try fixture.makeDirectory("outside")
    try fixture.makeDirectory("tree")
    try fixture.addStoppedBind("first", source: "host")
    try fixture.addStoppedBind("second", index: 2, source: "outside")
    let old = Data("old".utf8)
    try old.write(to: fixture.path("outside/sentinel"))
    try fixture.link("host/dest/sentinel", to: "../../outside/sentinel")
    let new = Data("new".utf8)
    try new.write(to: fixture.path("fresh"))
    try new.write(to: fixture.path("sentinel"))
    try fixture.link("tree/escape", to: "../sentinel")

    let conflict = try fixture.tar(["-cf", "-", "--", "fresh", "sentinel"])
    try #require(conflict.status == 0, Comment(rawValue: conflict.error))
    let colliding = try fixture.compose(
      ["--index", "1", "-", "app:/bind/dest"], input: conflict.output)
    #expect(colliding.status != 0 && colliding.error.contains("refusing to overwrite"))
    let both = try fixture.compose(["-", "app:/bind"], input: conflict.output)
    #expect(both.status != 0 && both.error.contains("refusing to overwrite"))
    let escaping = try fixture.compose(["tree", "app:/bind/escape"])
    #expect(escaping.status != 0 && escaping.error.contains("symbolic link could leave"))
    let malformed = try fixture.compose(
      ["--index", "1", "-", "app:/bind/dest"], input: Data(conflict.output.prefix(128)))
    #expect(malformed.status != 0)

    for unsafe in ["../fresh", "/fresh"] {
      let traversal = try fixture.tar([
        "-cPf", "-", "-s", "|^sentinel$|\(unsafe)|", "fresh", "sentinel",
      ])
      try #require(traversal.status == 0, Comment(rawValue: traversal.error))
      let denied = try fixture.compose(
        ["--index", "1", "-", "app:/bind/dest"], input: traversal.output)
      #expect(denied.status != 0 && denied.error.contains("unsafe copy archive path"))
    }
    #expect(try Data(contentsOf: fixture.path("outside/sentinel")) == old)
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: fixture.path("host/dest/sentinel").path) == "../../outside/sentinel")
    for name in ["host/fresh", "host/sentinel", "host/dest/fresh", "host/escape", "outside/fresh"] {
      #expect(!FileManager.default.fileExists(atPath: fixture.path(name).path))
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func refusesUnsafeStoppedBindUploadsBeforeCopyingToAnyReplica() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host/dir")
    try fixture.makeDirectory("readonly")
    try fixture.makeDirectory("outside")
    try fixture.link("host/alias", to: "../outside")
    let original = Data("original".utf8)
    try original.write(to: fixture.path("host/dir/keep"))
    try FileManager.default.linkItem(
      at: fixture.path("host/dir/keep"), to: fixture.path("outside/keep"))
    let payload = Data("new".utf8)
    try payload.write(to: fixture.path("payload"))
    try fixture.link("source-link", to: "payload")
    try fixture.addStoppedBind("first", source: "host")
    try fixture.addStoppedBind("second", index: 2, source: "readonly", options: ["ro"])

    for args in [
      ["payload", "app:/bind/dir/new"],
      ["--index", "1", "payload", "app:/bind/../outside/new"],
      ["--index", "1", "payload", "app:/bind/alias/new"],
      ["--index", "1", "payload", "app:/bind/alias"],
      ["--index", "1", "payload", "app:/bind/dir/keep"],
      ["--index", "1", "payload", "app:/bind/missing/"],
      ["--index", "1", "payload", "app:/tmp/payload"],
      ["--index", "1", "host/dir", "app:/bind"],
      ["--index", "1", "-", "app:/bind/alias"],
    ] {
      let denied = try fixture.compose(args, input: payload)
      #expect(
        denied.status != 0 && denied.error.contains("requires a running container"),
        "\(args): \(denied.error)")
    }
    let sourceLink = try fixture.compose(["--index", "1", "source-link", "app:/bind"])
    #expect(sourceLink.status != 0 && sourceLink.error.contains("symbolic link could leave"))
    #expect(try Data(contentsOf: fixture.path("host/dir/keep")) == original)
    #expect(try Data(contentsOf: fixture.path("outside/keep")) == original)
    #expect(!FileManager.default.fileExists(atPath: fixture.path("host/dir/new").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.path("outside/new").path))
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: fixture.path("readonly").path).isEmpty)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func refusesStoppedBindWithoutCurrentReplicaAndMountProofs() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host")
    try fixture.makeDirectory("child")
    try Data("new".utf8).write(to: fixture.path("payload"))
    let args = ["payload", "app:/bind/new"]

    try fixture.addStoppedBind("guest", source: "host", receipt: false)
    let unverified = try fixture.compose(args)
    #expect(unverified.status != 0 && unverified.error.contains("bind source is unverified"))

    let child: Value = [
      "destination": "/bind/child", "source": .string(fixture.path("child").path),
      "type": ["virtiofs": [:]], "options": [],
    ]
    try fixture.addStoppedBind("guest", source: "host", extraMounts: [child])
    let overlapping = try fixture.compose(args)
    #expect(overlapping.status != 0 && overlapping.error.contains("overlaps"))

    try fixture.addStoppedBind("guest", source: "host")
    try Data("running".utf8).write(to: fixture.path("state-during-export"))
    let started = try fixture.compose(args)
    #expect(started.status != 0 && started.error.contains("changed during copy"))
    try FileManager.default.removeItem(at: fixture.path("state-during-export"))

    try fixture.addStoppedBind("guest", source: "host")
    try FileManager.default.moveItem(at: fixture.path("host"), to: fixture.path("original"))
    try fixture.makeDirectory("host")
    let replaced = try fixture.compose(args)
    #expect(replaced.status != 0 && replaced.error.contains("bind source is unverified"))
    for folder in ["host", "child", "original"] {
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: fixture.path(folder).path).isEmpty)
    }
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func rejectsInvalidOfflineDisksBeforeReadingInputOrWritingToOtherReplicas() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host")
    try fixture.addGuest("first")
    try fixture.makeDirectory("guests/first/data")
    try Data("payload".utf8).write(to: fixture.path("sample"))
    let pending = Pipe()
    defer { try? pending.fileHandleForWriting.close() }
    let disk: Value = [
      "destination": "/data", "source": .string(fixture.path("volumes/disk/volume.img").path),
      "type": ["volume": ["name": "disk", "format": "ext4"]], "options": [],
    ]
    var readOnly = disk
    readOnly["options"] = ["ro"]
    var redirected = disk
    redirected["source"] = .string(fixture.path("host/other.img").path)
    var invalidName = disk
    invalidName["type"]["volume"]["name"] = "../other"
    for (mount, reason) in [
      (readOnly, "writable mount"), (redirected, "native volume path is unverified"),
      (invalidName, "native volume information is invalid"),
    ] {
      try fixture.addStoppedBind("second", index: 2, source: "host", extraMounts: [mount])
      let result = try fixture.compose(["sample", "app:/data"])
      #expect(result.status == 1 && result.error.contains(reason), Comment(rawValue: result.error))
      let stream = try fixture.compose(["-", "app:/data"], source: pending.fileHandleForReading)
      #expect(stream.status == 1 && stream.error.contains(reason), Comment(rawValue: stream.error))
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.path("guests/first/data/sample").path))
    #expect(try fixture.guestScratchContents("first").isEmpty)
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func rejectsMountedContentsAndExportFailuresFromStoppedContainers() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("stopped", state: "stopped", mounts: ["/tree/volume", "/mount-alias"])
    try fixture.makeDirectory("guests/stopped/tree/volume")
    try fixture.makeDirectory("guests/stopped/backing")
    try fixture.link("guests/stopped/to-volume", to: "tree/volume")
    try fixture.link("guests/stopped/mount-alias", to: "/backing")
    let hidden = Data("stale backing data".utf8)
    try hidden.write(to: fixture.path("guests/stopped/tree/volume/content"))
    try hidden.write(to: fixture.path("guests/stopped/backing/content"))
    try fixture.exportGuest("stopped")

    let original = Data("host file".utf8)
    try original.write(to: fixture.path("untouched"))
    for path in [
      "/tree/volume/content", "/tree", "/to-volume/content", "/backing/content", "/proc/self", "/",
    ] {
      let denied = try fixture.compose(["app:" + path, "untouched"])
      #expect(denied.status != 0 && denied.error.contains("Apple export omits mounted path"))
      #expect(try Data(contentsOf: fixture.path("untouched")) == original)
    }
    let dryRun = try fixture.compose(["app:/nonexistent", "-"], dryRun: true)
    #expect(
      dryRun.status == 0 && dryRun.output.isEmpty && dryRun.error.contains("container export"))
    try FileManager.default.removeItem(at: fixture.path("export-stopped.tar"))
    let unavailable = try fixture.compose(["app:/missing", "-"])
    #expect(unavailable.status != 0 && unavailable.output.isEmpty)
    #expect(unavailable.error.contains("could not export stopped container stopped"))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test(arguments: ["stopped", "running"])
  func downloadDiscardsAnExportAfterTheContainerChangesState(_ state: String) throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("guest", state: state)
    try Data().write(to: fixture.path("records/guest.no-sh"))
    try Data("old snapshot".utf8).write(to: fixture.path("guests/guest/payload"))
    try fixture.exportGuest("guest")
    let next = state == "stopped" ? "running" : "stopped"
    try Data(next.utf8).write(to: fixture.path("state-during-export"))
    let result = try fixture.compose(["app:/payload", "-"])
    #expect(
      result.status != 0 && result.output.isEmpty && result.error.contains("changed during copy"))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func stoppedCopyRefusesUnverifiedBindsAndOverlappingMasks() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.makeDirectory("host")
    try Data("never copy this".utf8).write(to: fixture.path("host/data"))
    try fixture.makeDirectory("guests/guest/bind")
    try fixture.link("guests/guest/alias", to: "/bind")
    try fixture.exportGuest("guest")
    let mount: Value = [
      "destination": "/bind", "source": .string(fixture.path("host").path),
      "type": ["virtiofs": [:]], "options": ["ro"],
    ]
    let configuration: Value = [
      "creationDate": "2026-12-26T00:00:00Z", "mounts": [mount],
      "labels": [
        Label.project: "copy-test", Label.service: "app", Label.hash: "fixture",
      ],
    ]
    func updateRecord(_ configuration: Value) throws {
      let record: Value = [
        "id": "guest", "status": ["state": "stopped"], "configuration": configuration,
      ]
      try JSONEncoder().encode(record).write(to: fixture.path("records/guest.json"))
    }
    try updateRecord(configuration)
    let unverified = try fixture.compose(["app:/alias/data", "-"])
    #expect(unverified.status != 0 && unverified.output.isEmpty)
    #expect(unverified.error.contains("bind source is unverified or has changed"))

    var masked = configuration
    masked["maskedPaths"] = ["/alias/data"]
    try updateRecord(masked)
    let overlap = try fixture.compose(["app:/bind", "-"])
    #expect(overlap.status != 0 && overlap.output.isEmpty)
    #expect(overlap.error.contains("another mount or mask overlaps it"))
    #expect(try fixture.spoolContents().isEmpty)
  }

  @Test func reportsWhenHostCannotPreserveNumericOwnership() throws {
    guard geteuid() != 0 else { return }
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    try Data("foreign ownership".utf8).write(to: fixture.path("payload"))
    let archive = try fixture.tar(["-cf", "-", "--uid", "123456", "--gid", "123456", "payload"])
    try #require(archive.status == 0, Comment(rawValue: archive.error))
    try archive.output.write(to: fixture.path("guest-archive"))
    let result = try fixture.compose(["-a", "app:/payload", "target"])
    #expect(result.status != 0 && result.error.contains("could not extract tar archive"))
    let ordinary = try fixture.compose(["-L", "app:/payload", "without-ownership"])
    try #require(ordinary.status == 0, Comment(rawValue: ordinary.error))
    #expect(try fixture.metadata("without-ownership")[.ownerAccountID] as? UInt32 == getuid())
  }

  @Test func followsRequestedSourceLinksAndKeepsTheirNames() throws {
    let fixture = try CopyFixture()
    defer { fixture.remove() }
    try fixture.addGuest("first")
    let bytes = Data([0, 255, 0, 10])
    try bytes.write(to: fixture.path("host-target"))
    try fixture.link("host-link", to: "host-target")
    let uploaded = try fixture.compose(["-L", "host-link", "app:/"])
    try #require(uploaded.status == 0, Comment(rawValue: uploaded.error))
    #expect(try Data(contentsOf: fixture.path("guests/first/host-link")) == bytes)

    try fixture.link("guests/first/guest-link", to: "host-link")
    try fixture.makeDirectory("downloads")
    let downloaded = try fixture.compose(["--follow-link", "app:/guest-link", "downloads"])
    try #require(downloaded.status == 0, Comment(rawValue: downloaded.error))
    #expect(try Data(contentsOf: fixture.path("downloads/guest-link")) == bytes)
    let link = try fixture.compose(["app:/guest-link", "-"])
    let listing = try fixture.tar(["-tvf", "-"], input: link.output)
    #expect(link.status == 0 && listing.status == 0)
    #expect(String(decoding: listing.output, as: UTF8.self).contains("guest-link -> host-link"))
    let followed = try fixture.compose(["-L", "app:/guest-link", "-"])
    let extracted = try fixture.tar(["-xOf", "-", "--", "guest-link"], input: followed.output)
    #expect(followed.status == 0 && extracted.status == 0 && extracted.output == bytes)
  }
}

private struct CopyFixture {
  private let directory: URL
  private let executable: URL

  struct Result {
    let status: Int32
    let output: Data
    let error: String
  }

  init() throws {
    executable = try composeExecutable()
    let temporary = FileManager.default.temporaryDirectory.path
    let canonical = try #require(realpath(temporary, nil))
    defer { free(canonical) }
    directory = URL(fileURLWithPath: String(cString: canonical))
      .appendingPathComponent(UUID().uuidString)
    for folder in ["records", "guests", "spool"] { try makeDirectory(folder) }
    try Data(Self.stub.utf8).write(to: path("container"))
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: path("container").path)
  }

  func path(_ relative: String) -> URL { directory.appendingPathComponent(relative) }

  func metadata(_ relative: String) throws -> [FileAttributeKey: Any] {
    try FileManager.default.attributesOfItem(atPath: path(relative).path)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func makeDirectory(_ relative: String) throws {
    try FileManager.default.createDirectory(at: path(relative), withIntermediateDirectories: true)
  }

  func link(_ relative: String, to target: String) throws {
    try FileManager.default.createSymbolicLink(
      atPath: path(relative).path, withDestinationPath: target)
  }

  func spoolContents() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: path("spool").path)
  }

  func guestScratchContents(_ id: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: path("guests/\(id)/tmp").path)
  }

  func addGuest(
    _ id: String, index: Int = 1, oneOff: Bool = false, state: String = "running",
    mounts: [String] = [], labels: [String: String]? = nil
  ) throws {
    try makeDirectory("guests/\(id)/tmp")
    let labels =
      labels ?? [
        Label.project: "copy-test", Label.service: "app", Label.hash: "fixture",
        Label.number: String(index), Label.oneOff: oneOff ? "True" : "False",
      ]
    let record: Value = [
      "id": .string(id), "status": ["state": .string(state)],
      "configuration": [
        "mounts": .array(mounts.map { ["destination": .string($0)] }),
        "labels": .object(labels.mapValues(Value.string)),
      ],
    ]
    try JSONEncoder().encode(record).write(to: path("records/\(id).json"))
  }

  func addStoppedBind(
    _ id: String, index: Int = 1, source: String, options: [String] = [],
    extraMounts: [Value] = [], receipt: Bool = true
  ) throws {
    try addGuest(id, index: index, state: "stopped")
    let location = source.hasPrefix("/") ? URL(fileURLWithPath: source) : path(source)
    let target = "/bind"
    let mount: Value = [
      "destination": .string(target), "source": .string(location.path),
      "type": ["virtiofs": [:]], "options": .array(options.map(Value.string)),
    ]
    let file = path("records/\(id).json")
    var record = try JSONDecoder().decode(Value.self, from: Data(contentsOf: file))
    record["configuration"]["creationDate"] = "2026-12-26T00:00:00Z"
    record["configuration"]["mounts"] = .array([mount] + extraMounts)
    try JSONEncoder().encode(record).write(to: file)
    if receipt {
      let runtime = path("Library/Application Support/container-compose/files")
        .appendingPathComponent(digest("copy-test")).appendingPathComponent(digest(id))
      let identity = try #require(BindMountIdentity(location.path))
      try identity.receipt(in: runtime, target: target).install()
    }
    try exportGuest(id)
  }

  func addBusyBox(_ id: String) throws {
    let file = path("records/\(id).json")
    var record = try JSONDecoder().decode(Value.self, from: Data(contentsOf: file))
    record["configuration"]["initProcess"] = ["executable": "/tools/busybox"]
    try JSONEncoder().encode(record).write(to: file)
    try makeDirectory("guests/\(id)/tools")
    let executable = path("guests/\(id)/tools/busybox")
    try Data(Self.busybox.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
  }

  func exportGuest(_ id: String) throws {
    let result = try tar([
      "-cf", "export-\(id).tar", "--no-mac-metadata", "-C", "guests/\(id)", ".",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
  }

  func compose(
    _ arguments: [String], input: Data? = nil, source: FileHandle? = nil, dryRun: Bool = false
  ) throws -> Result {
    try run(
      executable, ["-p", "copy-test"] + (dryRun ? ["--dry-run"] : []) + ["cp"] + arguments,
      input: input, source: source)
  }

  func tar(_ arguments: [String], input: Data? = nil) throws -> Result {
    try run(URL(fileURLWithPath: "/usr/bin/tar"), arguments, input: input)
  }

  private func run(
    _ program: URL, _ arguments: [String], input: Data?, source: FileHandle? = nil
  ) throws -> Result {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    child.arguments = ["-e", "alarm 10; exec @ARGV", program.path] + arguments
    child.currentDirectoryURL = directory
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path, "TMPDIR": path("spool").path,
      "PATH": "\(directory.path):/usr/bin:/bin:/usr/sbin", "COPYFILE_DISABLE": "1",
    ]
    let inputFile = path("stdin")
    if let input { try input.write(to: inputFile) }
    let inputHandle = try input.map { _ in try FileHandle(forReadingFrom: inputFile) }
    defer { try? inputHandle?.close() }
    child.standardInput = source ?? inputHandle ?? FileHandle.nullDevice
    let output = Pipe()
    child.standardOutput = output
    let diagnostic = path("stderr")
    try Data().write(to: diagnostic)
    let error = try FileHandle(forWritingTo: diagnostic)
    defer { try? error.close() }
    child.standardError = error
    try child.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return Result(
      status: child.terminationStatus, output: data,
      error: try String(contentsOf: diagnostic, encoding: .utf8))
  }

  private static let busybox = #"""
    #!/bin/sh
    applet=$1
    shift
    case "$applet" in
      --list) printf '%s\n' sh tar readlink ;;
      tar|readlink) exec "/usr/bin/$applet" "$@" ;;
      *) exit 64 ;;
    esac
    """#

  private static let stub = #"""
    #!/bin/sh
    set -eu
    case "$1" in
      system)
        [ "$2" = status ]
        printf '{"paths":{"appRoot":"%s"}}\n' "$(pwd -P)"
        ;;
      list)
        printf '['
        comma=
        for file in records/*.json; do
          [ -f "$file" ] || continue
          printf '%s' "$comma"
          cat "$file"
          comma=,
        done
        printf ']\n'
        ;;
      exec)
        shift
        if [ "$1" = --interactive ]; then shift; fi
        if [ "$1" = --user ]; then shift 2; fi
        guest=$1
        shift
        root="$(pwd -P)/guests/$guest"
        busybox=
        case "$1" in
          mkdir) exec mkdir "$2" "$3" "$4" "$root$5" ;;
          rm) exec rm "$2" "$3" "$root$4" ;;
          /tools/busybox|/bin/busybox|/usr/bin/busybox|/busybox)
            busybox="$root$1"
            if [ "$2" != sh ]; then shift; exec "$busybox" "$@"; fi
            shift
            ;;
        esac
        if [ "$1" = sh ]; then
          if [ -z "$busybox" ] && [ -f "records/$guest.no-sh" ]; then
            printf '%s\n' 'Error: failed to find target executable sh' >&2
            exit 1
          fi
          script=$3
          mode=$4
          shift 4
          if [ "$mode" = compose-cp-stage ]; then
            if [ -f "records/$guest.no-stage" ]; then exit 0; fi
            name=$1
            shift
            if [ "$#" -gt 0 ]; then
              case "$1" in /tmp) set -- "$root/tmp" "$root/" ;; /) set -- "$root/" ;; esac
            fi
            parent=$(/bin/sh -c "$script" compose-cp-stage "$name" "$@")
            if [ -n "$parent" ]; then printf '%s' "${parent#"$root"}"; fi
            exit
          fi
          folder="$root$1"
          shift
          case "$#" in
            5) set -- "$1" "${2:+$root$2}" "$3" "$4" "$5" ;;
            3) if [ "$1" != tar ] && [ -f guest-archive ]; then exec cat guest-archive; fi ;;
          esac
          if [ -f "records/$guest.no-tar" ]; then export PATH="$root/no-tools"; fi
          exec /bin/sh -c "$script" "${busybox:-compose-cp}" "$folder" "$@"
        fi
        mode=$2
        stream=$3
        case "$stream" in /*) stream="$root$stream" ;; esac
        folder=$5
        shift 5
        exec /usr/bin/tar "$mode" "$stream" -C "$root$folder" "$@"
        ;;
      export)
        [ "$2" = --output ] && [ "$4" = -- ]
        if [ -f state-during-export ]; then
            next=$(cat state-during-export)
            sed "s/\"state\":\"[^\"]*\"/\"state\":\"$next\"/" "records/$5.json" > next-state
            mv next-state "records/$5.json"
        fi
        exec /bin/cp "export-$5.tar" "$3"
        ;;
      cp)
        source=$2
        target=$3
        case "$source" in *:*) source="guests/${source%%:*}${source#*:}" ;; esac
        case "$target" in *:*) target="guests/${target%%:*}${target#*:}" ;; esac
        exec /bin/cp -RH -- "$source" "$target"
        ;;
      *) exit 64 ;;
    esac
    """#
}
