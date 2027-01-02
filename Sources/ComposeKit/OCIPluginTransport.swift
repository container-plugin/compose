import Darwin
import Foundation

struct OCIPluginTransport {
  struct TagRejected: LocalizedError {
    let status: Int
    var errorDescription: String? {
      "OCI plugin registry rejected manifest tag with HTTP \(status)"
    }
  }

  private struct Version: Decodable {
    let name: String
    let packageVersion: String
    let contractVersion: Int
  }

  private struct Capabilities: Decodable {
    let contractVersion: Int
    let capabilities: [String]
  }

  private struct Result: Decodable {
    let contractVersion: Int
    let digest: String
  }

  private struct Failure: Decodable {
    let contractVersion: Int
    let code: String
    let httpStatus: Int?
  }

  private let executable: URL
  private let origin: String
  private let repository: String
  private let options: [String]
  private let authorization: Data?

  init(
    path: String, origin: String, repository: String, tokenOrigin: String?,
    caFile: String?, authorization: String?, check: () throws -> Void = {}
  ) throws {
    guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
      throw ComposeError("OCI plugin requires an absolute executable path")
    }
    guard let components = URLComponents(string: origin),
      let host = components.host, !host.isEmpty,
      components.scheme == "https" || (components.scheme == "http" && authorization == nil),
      components.user == nil, components.password == nil, components.path.isEmpty,
      components.query == nil, components.fragment == nil
    else { throw ComposeError("invalid OCI plugin registry origin") }
    if components.scheme == "http" {
      guard ["127.0.0.1", "::1", "[::1]"].contains(host), tokenOrigin == nil, caFile == nil else {
        throw ComposeError("OCI plugin HTTP publication requires anonymous numeric loopback")
      }
    }
    executable = URL(fileURLWithPath: path)
    self.origin = origin
    self.repository = repository
    var options = ["--json", "--no-http-auth"]
    if let tokenOrigin {
      guard let token = URLComponents(string: tokenOrigin), token.scheme == "https",
        token.host?.isEmpty == false, token.user == nil, token.password == nil,
        token.path.isEmpty, token.query == nil, token.fragment == nil
      else { throw ComposeError("invalid OCI plugin token origin") }
      options += ["--token-origin", tokenOrigin]
    }
    if let caFile {
      let file = URL(fileURLWithPath: caFile)
      guard FileManager.default.isReadableFile(atPath: file.path) else {
        throw ComposeError("OCI plugin CA file is unreadable")
      }
      options += ["--ca-file", file.path]
    }
    if let authorization {
      guard authorization.hasPrefix("Basic ") else {
        throw ComposeError("OCI plugin requires Basic authorization")
      }
      self.authorization = try JSONEncoder().encode([
        "origin": origin, "authorization": authorization,
      ])
      options.append("--authorization-stdin")
    } else {
      self.authorization = nil
    }
    self.options = options
    let result = try execute(["--version"], input: nil, timeout: 5, check: check)
    guard result.status == 0, result.diagnostics.isEmpty,
      let version = try? JSONDecoder().decode(Version.self, from: result.output),
      version.name == "oci", version.contractVersion == 2, !version.packageVersion.isEmpty
    else { throw ComposeError("OCI plugin does not support contract version 2") }
    let discovery = try execute(["--capabilities"], input: nil, timeout: 5, check: check)
    guard discovery.status == 0, discovery.diagnostics.isEmpty,
      let capabilities = try? JSONDecoder().decode(Capabilities.self, from: discovery.output),
      capabilities.contractVersion == 2, capabilities.capabilities.contains("artifact-publish-v1")
    else { throw ComposeError("OCI plugin does not support artifact publication") }
  }

  func push(
    _ bytes: Data, digest: String, size: Int64, mediaType: String?, tag: String? = nil,
    check: () throws -> Void = {}
  ) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "compose-oci-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("content")
    guard
      FileManager.default.createFile(
        atPath: file.path, contents: bytes, attributes: [.posixPermissions: 0o600])
    else { throw ComposeError("could not stage OCI content") }
    let arguments: [String]
    if let mediaType {
      arguments =
        options + ["push-manifest", origin, repository, mediaType, file.path]
        + (tag.map { [$0] } ?? [])
    } else {
      arguments =
        options + [
          "--expected-digest", digest, "--expected-size", String(size),
          "push-blob", origin, repository, file.path,
        ]
    }
    let result = try execute(arguments, input: authorization, check: check)
    if result.status == 0, result.diagnostics.isEmpty,
      let success = try? JSONDecoder().decode(Result.self, from: result.output),
      success.contractVersion == 2, success.digest == digest
    {
      return
    }
    if tag != nil, result.status == 1, result.output.isEmpty,
      let failure = try? JSONDecoder().decode(Failure.self, from: result.diagnostics),
      failure.contractVersion == 2, failure.code == "tagRejected",
      let status = failure.httpStatus, (400..<500).contains(status),
      ![401, 403, 407].contains(status)
    {
      throw TagRejected(status: status)
    }
    throw ComposeError("OCI plugin publication failed")
  }

  private func execute(
    _ arguments: [String], input: Data?, timeout: Double? = nil, check: () throws -> Void
  ) throws -> SupervisedCommand {
    let child = Process()
    child.executableURL = executable
    child.arguments = arguments
    child.environment = ["PATH": "/usr/bin:/bin"]
    let pipe = input.map { _ in Pipe() }
    let writer = pipe?.fileHandleForWriting
    let reader = pipe?.fileHandleForReading
    let inputGroup = DispatchGroup()
    defer {
      try? reader?.close()
      inputGroup.wait()
      try? writer?.close()
    }
    if let input, let writer {
      guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
        throw ComposeError("cannot configure OCI plugin input")
      }
      inputGroup.enter()
      DispatchQueue.global().async {
        defer {
          try? writer.close()
          inputGroup.leave()
        }
        try? writer.write(contentsOf: input)
      }
    }
    var output = Data()
    var diagnostics = Data()
    func append(_ bytes: Data, to target: inout Data) throws {
      guard bytes.count <= 4096 - target.count else {
        throw ComposeError("OCI plugin response exceeds the contract size limit")
      }
      target.append(bytes)
    }
    let result = try SupervisedCommand.capture(
      child, timeout: timeout, input: reader,
      receive: { bytes, _ in try append(bytes, to: &output) },
      receiveErrors: { bytes, _ in try append(bytes, to: &diagnostics) },
      check: {
        try Task.checkCancellation()
        try check()
      })
    guard let result else { throw ComposeError("OCI plugin version check timed out") }
    return SupervisedCommand(status: result.status, output: output, diagnostics: diagnostics)
  }
}
