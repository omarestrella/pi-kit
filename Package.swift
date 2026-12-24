// swift-tools-version: 6.4
import PackageDescription

// PiKit runs Pi, the coding agent, in JavaScriptCore.
// The TypeScript in src/ holds Pi's own loop, storage and model providers,
// bundled into Resources/pi-kit.js. Apps define their tools in Swift.
let package = Package(
  name: "PiKit",
  platforms: [.iOS(.v27), .macOS(.v27)],
  products: [
    .library(name: "PiKit", targets: ["PiKit"]),
  ],
  targets: [
    .target(
      name: "PiKit",
      path: "Sources/PiKit",
      resources: [
        .copy("Resources/pi-kit.js"),
        .copy("Resources/licenses"),
      ],
      swiftSettings: [
        .swiftLanguageMode(.v5),
      ],
      linkerSettings: [
        .linkedLibrary("sqlite3"),
      ]
    ),
    .testTarget(
      name: "PiKitTests",
      dependencies: ["PiKit"],
      path: "Tests/PiKitTests",
      swiftSettings: [
        .swiftLanguageMode(.v5),
      ]
    ),
  ]
)
