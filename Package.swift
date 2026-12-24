// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Latch",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Latch", targets: ["Latch"])],
    targets: [
        // Pure logic: the lock's phases, which input passes while locked or while the unlock
        // prompt is up, the prompt's outcomes, the shortcut, the strings and the update feed.
        // No AppKit, so it is fully unit-tested.
        .target(name: "LatchCore"),
        .executableTarget(name: "Latch", dependencies: ["LatchCore"], linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("Carbon"), .linkedFramework("IOKit"),
            .linkedFramework("LocalAuthentication"), .linkedFramework("ServiceManagement")
        ]),
        .testTarget(name: "LatchCoreTests", dependencies: ["LatchCore"]),
        // The lock controller with stand-ins for the tap, the prompt and the power assertion,
        // and the updater. Nothing here installs an event tap or shows a prompt.
        .testTarget(name: "LatchTests", dependencies: ["Latch", "LatchCore"])
    ]
)
