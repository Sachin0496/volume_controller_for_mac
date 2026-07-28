// swift-tools-version: 6.0
import PackageDescription
import Foundation

// swift-testing ships inside the toolchain's Developer frameworks directory. With full
// Xcode, SPM finds it automatically; with Command Line Tools only, it has to be pointed
// at it explicitly. Search both so the package builds either way.
let testFrameworkSearchPaths = [
    "/Library/Developer/CommandLineTools/Library/Developer/Frameworks",
    "/Applications/Xcode.app/Contents/Developer/Library/Frameworks",
].filter { FileManager.default.fileExists(atPath: $0) }

// The Command Line Tools ship swift-testing with a dangling `_Testing_Foundation`
// overlay: importing Testing and Foundation in the same file fails to resolve it. We use
// none of that overlay's conveniences, so switching cross-import overlays off is the
// cheapest fix that keeps the tests runnable without installing Xcode.
let testFlags: [String] = testFrameworkSearchPaths.flatMap { ["-F", $0] }
    + ["-Xfrontend", "-disable-cross-import-overlays"]
let testLinkFlags: [String] = testFrameworkSearchPaths.flatMap { ["-F", $0, "-Xlinker", "-rpath", "-Xlinker", $0] }

let package = Package(
    name: "VolMixer",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "VolMixer", targets: ["VolMixerApp"]),
        .executable(name: "volmix-probe", targets: ["VolMixProbe"]),
        .library(name: "AudioCore", targets: ["AudioCore"]),
    ],
    targets: [
        // Pure logic. No CoreAudio, no UI. Fully unit-testable.
        .target(name: "AudioCore"),

        // Process-tap backend (macOS 14.2+ AudioHardwareCreateProcessTap).
        .target(name: "TapEngine", dependencies: ["AudioCore"]),

        // Virtual-driver backend: installer, control protocol, userland pump.
        .target(name: "DriverControl", dependencies: ["AudioCore"]),

        // Store, persistence, backend selection. Knows nothing about CoreAudio.
        .target(name: "MixerState", dependencies: ["AudioCore", "TapEngine", "DriverControl"]),

        .executableTarget(name: "VolMixerApp", dependencies: ["MixerState", "DriverControl"]),
        .executableTarget(name: "VolMixProbe", dependencies: ["TapEngine", "DriverControl", "MixerState"]),

        // Tests are an executable, not an SPM test target — see Sources/VolMixTests/Runner.swift.
        .executableTarget(
            name: "VolMixTests",
            dependencies: ["AudioCore"],
            swiftSettings: testFlags.isEmpty ? nil : [.unsafeFlags(testFlags)],
            linkerSettings: testLinkFlags.isEmpty ? nil : [.unsafeFlags(testLinkFlags)]
        ),
    ]
)
