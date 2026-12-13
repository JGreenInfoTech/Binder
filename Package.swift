// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Binder",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "BinderCore",
            targets: ["BinderCore"]
        ),
        .executable(
            name: "binder-mcp",
            targets: ["binder-mcp"]
        ),
        .executable(
            name: "BinderApp",
            targets: ["BinderApp"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.3"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.0")
    ],
    targets: [
        .target(
            name: "BinderCore",
            dependencies: [
                .product(name: "Yams", package: "Yams")
            ]
        ),
        .executableTarget(
            name: "binder-mcp",
            dependencies: [
                "BinderCore",
                .product(name: "MCP", package: "swift-sdk")
            ]
        ),
        .executableTarget(
            name: "BinderApp",
            dependencies: ["BinderCore"]
        ),
        .executableTarget(
            name: "BinderCoreTests",
            dependencies: ["BinderCore"],
            path: "Tests/BinderCoreTests"
        )
    ]
)
