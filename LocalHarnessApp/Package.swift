// swift-tools-version:6.0
// Local Harness: STATE-IS-TRUTH monitor. SwiftUI app (macOS) + MonitorUI library (macOS/iOS/iPadOS) + Swift core + MCP diagnostics CLI.
import PackageDescription

let package = Package(
    name: "LocalHarness",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .executable(name: "LocalHarness", targets: ["LocalHarness"]),
        .executable(name: "harness-cli", targets: ["harness-cli"]),
        .executable(name: "goal-progress-adapter", targets: ["goal-progress-adapter"]),   // example exec adapter
        .executable(name: "mac-operator-adapter", targets: ["mac-operator-adapter"]),     // Mac operation adapter (AX -> AppleScript -> Shortcuts -> OCR+CGEvent)
        .library(name: "HarnessCore", targets: ["HarnessCore"]),
        .library(name: "MonitorUI", targets: ["MonitorUI"]),   // add this to an iPhone/iPad app target
    ],
    dependencies: [
        // Official MCP Swift SDK, https://github.com/modelcontextprotocol/swift-sdk (used by harness-cli for MCP diagnostics; macOS/Linux only)
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.0.0"),
    ],
    targets: [
        .target(name: "HarnessCore"),
        .target(name: "MonitorUI", dependencies: ["HarnessCore"]),
        .target(name: "HarnessMCP", dependencies: ["HarnessCore", .product(name: "MCP", package: "swift-sdk"), .product(name: "SystemPackage", package: "swift-system")]),
        .executableTarget(name: "harness-cli", dependencies: ["HarnessCore", "HarnessMCP"]),
        .executableTarget(name: "goal-progress-adapter", dependencies: ["HarnessCore"]),
        .executableTarget(name: "mac-operator-adapter", dependencies: ["HarnessCore"]),
        .executableTarget(name: "LocalHarness", dependencies: ["HarnessCore", "MonitorUI"]),
        .testTarget(name: "HarnessCoreTests", dependencies: ["HarnessCore"]),
    ]
)
