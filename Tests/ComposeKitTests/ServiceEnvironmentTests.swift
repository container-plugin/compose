import Foundation
import Testing

@testable import ComposeKit

struct ServiceEnvironmentTests {
  @Test func resolvesOrderedFilesWithInlineOverridesAndHostInterpolation() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      #"""
      HOST=file
      DUP=first
      INFILE=${DUP}
      FROM_HOST=${HOST}
      FROM_INLINE=${INLINE}
      OVERRIDE=from-file
      CLEARED=from-file
      """#, named: "first.env", in: directory
    )
    try write(
      #"""
      PREVIOUS=${DUP}
      DUP=second
      CURRENT=${DUP}
      """#, named: "second.env", in: directory
    )
    try write(#"RAW=" $HOST # literal ""#, named: "raw.env", in: directory)
    let service: Value = [
      "image": "busybox",
      "env_file": [
        "first.env",
        "second.env",
        ["path": "missing.env", "required": false],
        ["path": "raw.env", "format": "raw"],
      ],
      "environment": [
        "INLINE": "inline", "OVERRIDE": "", "CLEARED": .null, "INHERITED": .null,
        "BOOL": false, "NUMBER": 10, "DOUBLE": .double(1.0),
      ],
    ]
    let resolved = try ServiceEnvironment.resolve(
      service, directory: directory, environment: ["HOST": "host", "INHERITED": ""],
      options: Options(command: "config")
    )
    #expect(
      resolved["environment"] == [
        "HOST": "file", "DUP": "second", "INFILE": "first", "FROM_HOST": "host",
        "FROM_INLINE": "inline", "OVERRIDE": "", "CLEARED": .null, "PREVIOUS": "first",
        "CURRENT": "second", "RAW": #"" $HOST # literal ""#, "INLINE": "inline", "INHERITED": "",
        "BOOL": "false", "NUMBER": "10", "DOUBLE": "1",
      ])
    #expect(resolved.object["env_file"] == nil)
    #expect(resolved["image"] == "busybox")
  }

  @Test func readsLabelFilesInOrderAndAppliesInlineLabelsLast() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      org.example.release=file
      TRACK=stable
      org.example.unset=${HOST:-unavailable}
      """, named: "first.labels", in: directory
    )
    try write(
      """
      org.example.release=second
      org.example.track=${TRACK}
      """, named: "second.labels", in: directory
    )
    let service: Value = [
      "label_file": ["first.labels", "second.labels"],
      "labels": ["org.example.release=inline=release", "org.example.empty", "org.example.blank="],
    ]
    let resolved = try ServiceEnvironment.resolve(
      service, directory: directory, environment: ["HOST": "ignored"],
      options: Options(command: "config")
    )
    #expect(
      resolved["labels"] == [
        "TRACK": "stable", "org.example.release": "inline=release", "org.example.track": "stable",
        "org.example.unset": "unavailable", "org.example.empty": "", "org.example.blank": "",
      ])
    #expect(
      resolved["label_file"]
        == .array(
          ["first.labels", "second.labels"].map {
            .string(directory.appendingPathComponent($0).path)
          }
        ))
  }

  @Test func keepsEnvFileDeclarationsWhenSkippingEnvResolution() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service: Value = [
      "environment": ["INHERITED", "UNSET", "EMPTY=", "EXPLICIT=a=b"],
      "env_file": ["first.env", ["path": "second.env", "required": false, "format": "raw"]],
      "labels": ["org.example.label": .null],
    ]
    let normalized = try ServiceEnvironment.resolve(
      service, directory: directory, environment: ["INHERITED": "host"],
      options: Options(
        command: "config", flags: ["no-env-resolution": [], "no-path-resolution": []])
    )
    #expect(
      normalized["environment"] == [
        "INHERITED": "host", "UNSET": .null, "EMPTY": "", "EXPLICIT": "a=b",
      ])
    #expect(
      normalized["env_file"] == [
        ["path": "first.env"], ["path": "second.env", "required": false, "format": "raw"],
      ])
    #expect(normalized["labels"] == ["org.example.label": ""])
  }

  @Test func preservesUninterpolatedDataAndSkipsReadingMissingFiles() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let service: Value = [
      "environment": ["KEY=${VAR}", "VAR"],
      "env_file": "missing.env",
      "labels": ["org.example.label": false],
      "label_file": "missing.label",
    ]
    let options = Options(
      command: "config", flags: ["no-interpolate": [], "no-path-resolution": []])
    let bare = try ServiceEnvironment.resolve(
      service, directory: directory, environment: ["VAR": "host"], options: options)
    #expect(bare["environment"] == service["environment"])
    #expect(bare["labels"] == service["labels"])
    #expect(bare["env_file"] == [["path": "missing.env", "required": true]])
    #expect(bare["label_file"] == ["missing.label"])
  }

  @Test func rejectsMissingRequiredFilesAndInvalidOptionalFiles() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write("VALUE='unterminated", named: "bad.env", in: directory)
    let options = Options(command: "config")
    for service: Value in [
      ["env_file": "missing.env"],
      ["env_file": [["path": "bad.env", "required": false]]],
      ["label_file": "missing.labels"],
    ] {
      #expect(throws: ComposeError.self) {
        try ServiceEnvironment.resolve(
          service, directory: directory, environment: [:], options: options)
      }
    }
  }

  private func write(_ content: String, named name: String, in directory: URL) throws {
    try Data(content.utf8).write(to: directory.appendingPathComponent(name))
  }
}
