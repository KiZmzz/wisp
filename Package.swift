// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DesktopHub",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "DesktopHub", targets: ["DesktopHub"])],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.0")
    ],
    targets: [
        .systemLibrary(name: "CArchive"),
        .target(name: "HubCore", dependencies: ["CArchive"]),
        .executableTarget(
            name: "DesktopHub",
            dependencies: [
                "HubCore",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .testTarget(name: "HubCoreTests", dependencies: ["HubCore"], resources: [.copy("Fixtures")]),
        .testTarget(
            name: "DesktopHubTests",
            dependencies: ["DesktopHub"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
