// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ChatGPTProjectManager",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "InventoryCore", targets: ["InventoryCore"]),
        .executable(name: "project-audit", targets: ["AuditCLI"])
    ],
    targets: [
        .target(name: "InventoryCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "AuditCLI", dependencies: ["InventoryCore"]),
        .testTarget(name: "InventoryCoreTests", dependencies: ["InventoryCore"])
    ]
)
