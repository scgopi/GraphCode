// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "handover-crash",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(name: "graphcode", path: "../../..")
  ],
  targets: [
    .executableTarget(
      name: "handover-crash",
      dependencies: [.product(name: "GraphcodeKit", package: "graphcode")])
  ])
