import Testing

struct AlphaVizCLITests {
  @Test
  func keepsExperimentalCommandsOutOfPublicHelp() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let publicHelp = try fixture.succeed(["--help"])
    #expect(!publicHelp.contains("alpha"))
    let arguments = ["-f", "nonexistent.yaml", "alpha"]
    let alpha = try fixture.succeed(arguments)
    #expect(alpha.contains("Experimental commands"))
    #expect(alpha.contains("generate"))
    #expect(alpha.contains("viz"))
    #expect(try fixture.succeed(arguments + ["unknown"]) == alpha)

    let viz = try fixture.succeed(arguments + ["viz", "--help"])
    #expect(viz.contains("container compose alpha viz [OPTIONS]"))
    #expect(viz.contains("experimental feature"))
    for option in ["dry-run", "image", "indentation-size", "networks", "ports", "spaces"] {
      #expect(viz.contains("--" + option))
    }
    let generate = try fixture.succeed(arguments + ["generate", "--help"])
    for option in ["dry-run", "format", "name", "project-dir"] {
      #expect(generate.contains("--" + option))
    }
  }

  @Test
  func rendersNodesAndDependencyEdgesWithoutAnEngine() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try writeGraphFixture(fixture)
    let result = try fixture.invoke(
      ["alpha", "viz"], environment: ["DOCKER_HOST": "unix:///absent"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error == "viz command is EXPERIMENTAL\n")
    let expected = """
      digraph "graph-demo" {
      \tlayout=dot;
      \t"cache" [style="filled" label=<<font point-size="15">cache</font>>];
      \t"db" [style="filled" label=<<font point-size="15">db</font>>];
      \t"link" [style="filled" label=<<font point-size="15">link</font>>];
      \t"namespace" [style="filled" label=<<font point-size="15">namespace</font>>];
      \t"web" [style="filled" label=<<font point-size="15">web</font>>];

      \t"link" -> "cache";
      \t"link" -> "db";
      \t"namespace" -> "cache";
      \t"web" -> "cache";
      \t"web" -> "db";
      \t"web" -> "";
      }
      """ + "\n\n"
    #expect(result.output == expected)
  }

  @Test
  func includesRequestedLabelsAndUsesTheResolvedProject() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try writeGraphFixture(fixture)
    let arguments = [
      "--profile=debug", "--compatibility", "-p", "other", "alpha", "viz", "--image",
      "--networks", "--ports", "--spaces", "--indentation-size=0x3", "ignored",
      "--dry-run", "--", "--ignored",
    ]
    let result = try fixture.invoke(arguments)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.hasPrefix("digraph \"other\" {\n   layout=dot;\n"))
    #expect(result.output.contains("\n   \"web\" -> \"debug\";\n"))
    #expect(result.output.contains("\n   \"debug\" [style=\"filled\""))
    #expect(result.output.contains("<b>Image:</b><br/>other_web</font>"))
    #expect(result.output.contains("<b>Image:</b><br/>redis:7</font>"))
    #expect(result.output.contains("<b>Networks:</b><br/>shared<br/>alpha<br/>beta</font>"))
    #expect(result.output.contains("<b>Networks:</b><br/>default</font>"))
    #expect(
      result.output.contains(
        "<b>Ports:</b><br/>127.0.0.1:8080:80 (tcp, ingress)"
          + "<br/>::1:4040:40 (udp, ingress)<br/>:91 (tcp, ingress)"
          + "<br/>9092-9094:92 (tcp, ingress)<br/>:93 (UDP, ingress)</font>"))
    #expect(!result.output.contains("actual-network-name"))
    #expect(!result.output.contains("<br/>:94 ("))
    #expect(!result.output.contains("<br/>:95 ("))
  }

  @Test
  func rendersModelPortValuesAndSupportsZeroIndentation() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: port-shapes
      services:
        web:
          image: alpine
          ports:
            - {target: 0, mode: '', protocol: '', published: ''}
            - {target: 2, published: 'foo'}
          expose: [8080]
      """)
    let result = try fixture.invoke([
      "alpha", "viz", "--indentation-size=-1", "--indentation-size", "0", "--image=false",
      "--ports",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.hasPrefix("digraph \"port-shapes\" {\nlayout=dot;\n\"web\""))
    #expect(result.output.contains("<b>Ports:</b><br/>:0 (, )<br/>foo:2 (tcp, ingress)</font>"))
    #expect(!result.output.contains("8080"))
    #expect(!result.output.contains("<b>Image:"))
  }

  @Test
  func rendersAnEmptyGraphWhenAllServicesAreDisabled() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml", "name: disabled\nservices: {debug: {image: alpine, profiles: [debug]}}")
    let output = try fixture.succeed(["alpha", "viz"])
    #expect(output == "digraph \"disabled\" {\n\tlayout=dot;\n\n}\n\n")
  }

  @Test(arguments: [
    (["alpha", "viz", "--indentation-size=-1"], "invalid indentation size: -1"),
    (["alpha", "viz", "--indentation-size=no"], "invalid --indentation-size value"),
    (["alpha", "viz", "--indentation-size"], "flag needs an argument: --indentation-size"),
    (["alpha", "viz", "--format=json"], "unknown flag: --format"),
    (["alpha", "viz", "-f", "compose.yaml"], "unknown shorthand flag: 'f'"),
    (["alpha", "--file", "compose.yaml", "viz"], "unknown flag: --file"),
  ])
  func rejectsInvalidArgumentsBeforeLoadingAProject(arguments: [String], error: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["-f", "absent.yaml"] + arguments)
    #expect(result.status == 1)
    #expect(result.output.isEmpty)
    #expect(result.error == error + "\n")
  }

  @Test
  func reportsProjectLoadFailureAfterTheExperimentalNotice() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml", "services: {app: {image: alpine, depends_on: [nonexistent]}}")
    let result = try fixture.invoke(["alpha", "viz"])
    #expect(result.status == 1)
    #expect(result.output.isEmpty)
    #expect(result.error.hasPrefix("viz command is EXPERIMENTAL\n"))
    #expect(result.error.contains("nonexistent"))
  }

  private func writeGraphFixture(_ fixture: EnvironmentControlsFixture) throws {
    try fixture.write(
      "container",
      """
      #!/bin/sh
      printf 'the graph unexpectedly called container\\n' >&2
      exit 88
      """)
    try fixture.write(
      "compose.yaml",
      """
      name: graph-demo
      services:
        web:
          build: .
          depends_on:
            cache: {condition: service_started}
            db: {condition: service_started}
            debug: {condition: service_started, required: false}
          networks:
            shared: {priority: 9}
            beta: {priority: 2}
            alpha: {priority: 2}
          ports:
            - "127.0.0.1:8080:80"
            - "[::1]:4040:40/udp"
            - "91"
            - {target: 92, published: '9092-9094'}
            - {target: 93, protocol: UDP}
          expose: ["94", "95/udp"]
        cache:
          image: redis:7
        db:
          image: postgres:17
          network_mode: none
        link:
          image: busybox
          links: [db]
          volumes_from: [cache]
        namespace:
          image: busybox
          network_mode: service:cache
          ipc: service:cache
        debug:
          image: alpine
          profiles: [debug]
      networks:
        alpha:
        beta:
        shared:
          name: actual-network-name
      """)
  }
}
