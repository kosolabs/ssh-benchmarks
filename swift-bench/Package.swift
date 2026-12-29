// swift-tools-version: 6.1
import PackageDescription

let package = Package(
  name: "swift-bench",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(path: "../../swift-libssh")
  ],
  targets: [
    .executableTarget(
      name: "LibSSHBench",
      dependencies: [.product(name: "SwiftLibSSH", package: "swift-libssh")]
    )
  ]
)
