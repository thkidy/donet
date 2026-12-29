// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Donet",
    defaultLocalization: "ru",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "Donet", targets: ["AuraApp"])],
    targets: [
        .target(name: "AuraPublicHTTP", linkerSettings: [.linkedLibrary("curl")]),
        .target(name: "AuraAI", dependencies: ["AuraPublicHTTP"]),
        .target(name: "AuraTools"),
        .target(name: "AuraAgent"),
        .target(name: "AuraMemory", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "AuraVoice"),
        .executableTarget(name: "AuraApp", dependencies: ["AuraAI", "AuraTools", "AuraAgent", "AuraMemory", "AuraVoice"]),
        .testTarget(name: "AuraAITests", dependencies: ["AuraAI"]),
        .testTarget(name: "AuraToolsTests", dependencies: ["AuraTools"]),
        .testTarget(name: "AuraAgentTests", dependencies: ["AuraAgent"]),
        .testTarget(name: "AuraMemoryTests", dependencies: ["AuraMemory"]),
        .testTarget(name: "AuraVoiceTests", dependencies: ["AuraVoice"]),
        .testTarget(name: "AuraAppTests", dependencies: ["AuraApp"])
    ]
)
