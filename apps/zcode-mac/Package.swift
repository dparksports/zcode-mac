// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ZCodeMac",
  platforms: [
    .macOS(.v14),
  ],
  products: [
    .library(name: "ZCodeCore", targets: ["ZCodeCore"]),
    .executable(name: "ZCodeMac", targets: ["ZCodeMac"]),
    .executable(name: "zcode-swift", targets: ["ZCodeCLI"]),
  ],
  targets: [
    .target(
      name: "ZCodeCore",
      linkerSettings: [
        .linkedLibrary("sqlite3"),
        .linkedFramework("Security"),
        .linkedFramework("PDFKit"),
        .linkedFramework("Vision"),
        .linkedFramework("CoreGraphics"),
        .linkedFramework("ImageIO"),
        .linkedFramework("UniformTypeIdentifiers"),
        .linkedFramework("Network"),
        .linkedFramework("WebKit"),
      ]
    ),
    .executableTarget(
      name: "ZCodeCLI",
      dependencies: ["ZCodeCore"]
    ),
    .executableTarget(
      name: "ZCodeMac",
      dependencies: ["ZCodeCore"],
      resources: [
        .copy("Resources/PluginIcons"),
      ]
    ),
    .testTarget(
      name: "ZCodeCoreTests",
      dependencies: ["ZCodeCore"]
    ),
  ]
)
