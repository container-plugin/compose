// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "ContainerCompose",
  platforms: [.macOS(.v15)],
  products: [.executable(name: "compose", targets: ["compose"])],
  dependencies: [
    .package(url: "https://github.com/apple/container.git", exact: "1.8.0"),
    .package(url: "https://github.com/apple/containerization.git", exact: "0.60.1"),
    .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
    .package(url: "https://github.com/apple/swift-log.git", from: "1.10.1"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
    .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.2"),
    .package(url: "https://github.com/ajevans99/swift-json-schema.git", exact: "0.16.0"),
    .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
  ],
  targets: [
    .target(name: "CommandProcess"),
    .target(
      name: "ComposeKit",
      dependencies: [
        "CommandProcess",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "ContainerAPIClient", package: "container"),
        .product(name: "ContainerPersistence", package: "container"),
        .product(name: "ContainerResource", package: "container"),
        .product(name: "ContainerRuntimeClient", package: "container"),
        .product(name: "ContainerXPC", package: "container"),
        .product(name: "ContainerizationArchive", package: "containerization"),
        .product(name: "ContainerizationEXT4", package: "containerization"),
        .product(name: "ContainerizationExtras", package: "containerization"),
        .product(name: "ContainerizationOCI", package: "containerization"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "Yams", package: "Yams"),
        .product(name: "JSONSchema", package: "swift-json-schema"),
      ],
      resources: [.copy("Resources/compose-spec.json")]
    ),
    .executableTarget(name: "compose", dependencies: ["ComposeKit"]),
    .executableTarget(
      name: "compose-compare",
      dependencies: ["CommandProcess", .product(name: "Yams", package: "Yams")],
      path: "Sources/ComposeCompare"
    ),
    .testTarget(
      name: "ComposeKitTests",
      dependencies: ["ComposeKit", "CommandProcess", .product(name: "libzstd", package: "zstd")]),
  ]
)
