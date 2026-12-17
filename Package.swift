// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DesktopHub",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "DesktopHub", targets: ["DesktopHub"])],
    targets: [
        .systemLibrary(name: "CArchive"),
        .target(name: "HubCore", dependencies: ["CArchive"]),
        .executableTarget(name: "DesktopHub", dependencies: ["HubCore"]),
        .testTarget(name: "HubCoreTests", dependencies: ["HubCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "DesktopHubTests", dependencies: ["DesktopHub"])
    ],
    swiftLanguageModes: [.v5]
)
