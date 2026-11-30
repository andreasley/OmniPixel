// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "OmniPixel",
    platforms: [
        // The library itself only needs Foundation; the viewer's SwiftUI
        // interface sets the macOS floor. Linux is unaffected.
        .macOS(.v13),
        .iOS(.v16),
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "OmniPixel",
            targets: ["OmniPixel"]
        ),
        .executable(
            name: "OmniPixelViewer",
            targets: ["OmniPixelViewer"]
        ),
        // Long-running robustness testing against a release build; see
        // Sources/OmniPixelFuzzer/README.md.
        .executable(
            name: "OmniPixelFuzzer",
            targets: ["OmniPixelFuzzer"]
        ),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "OmniPixel",
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .executableTarget(
            name: "OmniPixelViewer",
            dependencies: ["OmniPixel"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "OmniPixelTests",
            dependencies: ["OmniPixel"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        // What the fuzz test suites and the fuzzer executable share: the input
        // generators, the mutations, the corpus and the on-disk case records.
        // Not a product; a test target cannot be imported by an executable,
        // so this is where that code has to live.
        .target(
            name: "OmniPixelFuzzing",
            dependencies: ["OmniPixel"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        // Unattended fuzzing that keeps its place between sessions. Run it
        // with `swift run -c release OmniPixelFuzzer`.
        .executableTarget(
            name: "OmniPixelFuzzer",
            dependencies: ["OmniPixel", "OmniPixelFuzzing"],
            exclude: ["README.md"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        // Randomized robustness testing. Its suites are skipped unless
        // selected, so the everyday suite stays fast; see the target's README.
        .testTarget(
            name: "OmniPixelFuzzTests",
            dependencies: ["OmniPixel", "OmniPixelFuzzing"],
            exclude: ["README.md"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
    ]
)
