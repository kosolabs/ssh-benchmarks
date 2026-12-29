// swift-tools-version: 6.1
import PackageDescription

let package = Package(
  name: "citadel-bench",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.1"),
    .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", exact: "0.3.7"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "3.15.1"),
    .package(url: "https://github.com/apple/swift-log.git", from: "1.17.0"),
  ],
  targets: [
    .executableTarget(
      name: "CitadelBench",
      dependencies: [
        .product(name: "Citadel", package: "Citadel"),
        .product(name: "NIOSSH", package: "swift-nio-ssh"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: [.swiftLanguageMode(.v5)]
    )
  ]
)
