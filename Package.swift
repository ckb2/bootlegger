// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "bootlegger",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "bootlegger",
            path: "Sources/bootlegger",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/Info.plist",
                ])
            ]
        ),
        .testTarget(
            name: "bootleggerTests",
            dependencies: ["bootlegger"],
            path: "Tests/bootleggerTests"
        ),
    ]
)
