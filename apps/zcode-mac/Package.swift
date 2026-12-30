// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "zLudicrous",
  platforms: [
    .macOS(.v14),
  ],
  products: [
    .library(name: "ZuluCore", targets: ["ZuluCore"]),
    .executable(name: "ZuluMac", targets: ["ZuluMac"]),
    .executable(name: "zludicrous", targets: ["ZuluCLI"]),
  ],
  targets: [
    .target(
      name: "ZuluCore",
      linkerSettings: [
        .linkedLibrary("sqlite3"),
        .linkedFramework("Security"),
        .linkedFramework("PDFKit"),
        .linkedFramework("Vision"),
        .linkedFramework("CoreGraphics"),
        .linkedFramework("ImageIO"),
        .linkedFramework("UniformTypeIdentifiers"),
      ]
    ),
    .executableTarget(
      name: "ZuluCLI",
      dependencies: ["ZuluCore"]
    ),
    .executableTarget(
      name: "ZuluMac",
      dependencies: ["ZuluCore"],
      resources: [
        .copy("Resources/PluginIcons"),
      ],
      linkerSettings: [
        .linkedFramework("AVFoundation"),
        .linkedFramework("Speech"),
      ]
    ),
    .testTarget(
      name: "ZuluCoreTests",
      dependencies: ["ZuluCore"]
    ),
  ]
)
