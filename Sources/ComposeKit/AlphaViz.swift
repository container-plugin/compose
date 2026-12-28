struct AlphaViz {
  let project: Project
  let options: Options
  let indentation: String

  static func run(_ options: Options) async throws {
    warn("viz command is EXPERIMENTAL")
    let project = try await ProjectLoader(options: options).load()
    let indentation = String(
      repeating: options.has("spaces") ? " " : "\t",
      count: options.seconds("indentation-size") ?? 1)
    print(AlphaViz(project: project, options: options, indentation: indentation).render())
  }

  private func render() -> String {
    let services = project.services
    let names = services.keys.sorted()
    var lines = [#"digraph "\#(project.name)" {"#, indentation + "layout=dot;"]
    var edges: [String] = []
    for name in names {
      guard let service = services[name] else { continue }
      lines.append(node(name, service: service))
      for dependency in service["depends_on"].object.keys.sorted() {
        let target = services[dependency] == nil ? "" : dependency
        edges.append(indentation + #""\#(name)" -> "\#(target)";"#)
      }
    }
    lines += [""] + edges + ["}", ""]
    return lines.joined(separator: "\n")
  }

  private func node(_ name: String, service: Value) -> String {
    var label = #"<font point-size="15">\#(name)</font>"#
    if options.has("networks"), !service["networks"].object.isEmpty {
      let networks = service["networks"].object
      let names = networks.keys.sorted { first, second in
        let firstPriority = networks[first]?["priority"].int ?? 0
        let secondPriority = networks[second]?["priority"].int ?? 0
        return firstPriority == secondPriority ? first < second : firstPriority > secondPriority
      }
      label += section("Networks", entries: names)
    }
    if options.has("ports"), !service["ports"].array.isEmpty {
      let ports = service["ports"].array.map { port in
        let host = port["host_ip"].string.map { $0.isEmpty ? "" : $0 + ":" } ?? ""
        let published = port["published"].string ?? ""
        let target = port["target"].int ?? 0
        let transport = port["protocol"].string ?? ""
        let mode = port["mode"].string ?? ""
        return "\(host)\(published):\(target) (\(transport), \(mode))"
      }
      label += section("Ports", entries: ports)
    }
    if options.has("image") {
      label += section("Image", entries: [project.imageName(name, config: service)])
    }
    return indentation + #""\#(name)" [style="filled" label=<\#(label)>];"#
  }

  private func section(_ title: String, entries: [String]) -> String {
    let body = entries.joined(separator: "<br/>")
    return #"<font point-size="10"><br/><br/><b>\#(title):</b><br/>\#(body)</font>"#
  }
}
