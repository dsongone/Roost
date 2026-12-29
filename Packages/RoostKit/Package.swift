// swift-tools-version: 6.2
import PackageDescription

let core: [SwiftSetting] = [
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
  .enableUpcomingFeature("InferIsolatedConformances"),
  .strictMemorySafety(),
  .treatAllWarnings(as: .error),
]

let package = Package(
  name: "RoostKit",
  platforms: [.iOS(.v26), .macOS(.v26)],
  products: [
    .library(
      name: "RoostKit",
      targets: [
        "RoostComposition", "RoostUI", "RoostApplication", "RoostIdentity", "RoostLinks",
        "RoostContracts", "RoostDiagnostics", "RoostCredentials", "RoostDomain",
        "RoostPersistence", "RoostPlatform", "RoostLive", "RoostAppleBridges", "RoostNetworking",
        "RoostText", "RoostProtocol", "RoostMedia", "RoostShare",
      ]),
    // The share extension links only this, so it carries no account, credential or database code.
    .library(name: "RoostShare", targets: ["RoostShare"]),
    // The Safari action extension links only this Foundation-only URL grammar target.
    .library(name: "RoostLinks", targets: ["RoostLinks"]),
  ],
  dependencies: [
    .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")
  ],
  targets: [
    .target(name: "RoostIdentity", swiftSettings: core),
    .target(name: "RoostLinks", dependencies: [], swiftSettings: core),
    .target(name: "RoostShare", dependencies: ["RoostLinks"], swiftSettings: core),
    .target(
      name: "RoostMedia",
      dependencies: ["RoostIdentity", "RoostNetworking", "RoostDomain"],
      swiftSettings: core),
    .target(
      name: "RoostProtocol",
      dependencies: ["RoostDomain", "RoostIdentity", "RoostLinks", "RoostText"],
      swiftSettings: core),
    .target(name: "RoostText", dependencies: ["RoostLinks"], swiftSettings: core),
    .target(
      name: "RoostNetworking",
      dependencies: ["RoostIdentity", "RoostContracts", "RoostCredentials", "RoostDiagnostics"],
      swiftSettings: core),
    .target(
      name: "RoostPlatform",
      dependencies: [
        "RoostCredentials", "RoostDiagnostics", "RoostDomain", "RoostIdentity", "RoostMedia",
        "RoostNetworking", "RoostPersistence",
      ],
      swiftSettings: core),
    .target(
      name: "RoostApplication",
      dependencies: [
        "RoostDiagnostics", "RoostDomain", "RoostIdentity", "RoostMedia",
        "RoostPersistence", "RoostPlatform", "RoostText",
      ],
      swiftSettings: core),
    .target(
      name: "RoostLive",
      dependencies: [
        "RoostContracts", "RoostDomain", "RoostIdentity",
        "RoostMedia", "RoostNetworking", "RoostPersistence", "RoostPlatform", "RoostProtocol",
        "RoostText",
      ],
      swiftSettings: core),
    .target(
      name: "RoostAppleBridges",
      dependencies: [
        "RoostCredentials", "RoostDiagnostics", "RoostDomain", "RoostIdentity", "RoostMedia",
        "RoostNetworking", "RoostPlatform",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
    .target(
      name: "RoostPersistence",
      dependencies: [
        "RoostIdentity", "RoostDomain", "RoostMedia",
        "RoostShare", "RoostDiagnostics",
        .product(name: "GRDB", package: "GRDB.swift"),
      ],
      swiftSettings: core),
    .target(
      name: "RoostDomain",
      dependencies: [
        "RoostIdentity", "RoostLinks", "RoostText",
      ],
      swiftSettings: core),
    .target(
      name: "RoostCredentials", dependencies: ["RoostIdentity"], swiftSettings: core),
    .target(name: "RoostDiagnostics", dependencies: ["RoostIdentity"], swiftSettings: core),
    .target(name: "RoostContracts", dependencies: ["RoostIdentity"], swiftSettings: core),
    .target(
      name: "RoostUI",
      dependencies: [
        "RoostApplication", "RoostIdentity", "RoostLinks", "RoostDomain",
        "RoostPlatform", "RoostAppleBridges", "RoostMedia", "RoostText", "RoostDiagnostics",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
    .target(
      name: "RoostComposition",
      dependencies: [
        "RoostApplication", "RoostAppleBridges", "RoostCredentials", "RoostDiagnostics",
        "RoostDomain", "RoostIdentity", "RoostLive", "RoostMedia",
        "RoostNetworking", "RoostPersistence", "RoostPlatform", "RoostShare", "RoostUI",
      ],
      swiftSettings: core + [.defaultIsolation(MainActor.self)]),
  ],
  swiftLanguageModes: [.v6]
)
