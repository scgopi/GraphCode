// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "GraphcodePortableDomainSpike",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "GraphcodePortableDomain", targets: ["GraphcodePortableDomain"])
  ],
  dependencies: [
    .package(
      url: "https://github.com/pointfreeco/swift-identified-collections",
      exact: "1.1.1")
  ],
  targets: [
    .target(
      name: "MailroomKit",
      path: "Sources/MailroomKit"),
    .target(
      name: "GraphcodePortableDomain",
      dependencies: [
        "MailroomKit",
        .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
      ],
      path: "Sources/GraphcodePortableDomain",
      exclude: [
        "BackendCommand.swift",
        "GitLook.swift",
        "RemoteProjectLocation.swift",
        "RemoteProjectLocation+Codespace.swift",
        "SessionBriefing.swift",
      ]),
    .testTarget(
      name: "GraphcodePortableDomainTests",
      dependencies: ["GraphcodePortableDomain"]),
  ])
