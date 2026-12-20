// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "agy-swap",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "agy-swap", targets: ["AgySwap"]),
        .executable(name: "agy-swap-test", targets: ["AgySwapTest"])
    ],
    targets: [
        .target(
            name: "AgySwapCore",
            dependencies: []
        ),
        .target(
            name: "AgySwapTestSupport",
            dependencies: ["AgySwapCore"],
            swiftSettings: [
                .define("AGY_SWAP_TEST")
            ]
        ),
        .executableTarget(
            name: "AgySwap",
            dependencies: ["AgySwapCore"],
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "AgySwapTest",
            dependencies: ["AgySwapCore", "AgySwapTestSupport"],
            swiftSettings: [
                .define("AGY_SWAP_TEST")
            ]
        ),
        .testTarget(
            name: "AgySwapTests",
            dependencies: ["AgySwapCore", "AgySwapTestSupport"],
            swiftSettings: [
                .define("AGY_SWAP_TEST")
            ]
        )
    ]
)
