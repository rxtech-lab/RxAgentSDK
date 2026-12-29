// swift-tools-version: 6.2
import PackageDescription

#if os(Linux)
let clientExtras: [Target.Dependency] = []
#else
let clientExtras: [Target.Dependency] = ["RxAgentVoice"]
#endif

let headless = Product.library(name: "RxAgentHeadless", targets: ["RxAgentCore", "RxAgentClients", "RxAgentProcess"])
let portableTargets: [Target] = [
    .target(name: "RxAgentCore"),
    .target(name: "RxAgentContext", dependencies: ["RxAgentCore"]),
    .target(name: "RxAgentProcess", dependencies: [
        "RxAgentCore",
        .target(name: "CRxAgentProcess", condition: .when(platforms: [.linux]))
    ]),
    .target(name: "CRxAgentProcess"),
    .target(name: "RxAgentBridge", dependencies: ["RxAgentCore", "RxAgentContext", "RxAgentProcess"]),
    .target(name: "RxAgentClients", dependencies: [
        "RxAgentCore", "RxAgentContext", "RxAgentProcess", "RxAgentBridge"
    ] + clientExtras),
    .testTarget(name: "RxAgentBridgeTests", dependencies: ["RxAgentBridge"]),
    .testTarget(name: "RxAgentProcessTests", dependencies: ["RxAgentProcess"]),
    .testTarget(name: "RxAgentClientsTests", dependencies: ["RxAgentClients"])
]

#if os(Linux)
let package = Package(name: "RxAgentSDK", products: [headless], targets: portableTargets, swiftLanguageModes: [.v6])
#else
let package = Package(
    name: "RxAgentSDK",
    platforms: [.macOS(.v26), .iOS(.v26), .visionOS(.v26)],
    products: [
        headless,
        .library(name: "RxAgentSDK", targets: ["RxAgentSDK"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.13.0"),
        .package(url: "https://github.com/nalexn/ViewInspector", from: "0.10.0"),
    ],
    targets: portableTargets + [
        .target(name: "RxAgentManagement"),
        .target(
            name: "AgentManagementUI",
            dependencies: [
                "RxAgentManagement", "RxAgentClients", "RxAgentCore", "RxAgentProcess",
                .product(name: "SwiftTerm", package: "SwiftTerm", condition: .when(platforms: [.macOS])),
            ]
        ),
        .testTarget(name: "AgentManagementUITests", dependencies: ["AgentManagementUI", "RxAgentClients"]),
        .testTarget(name: "RxAgentManagementTests", dependencies: ["RxAgentManagement"]),
        .target(name: "RxAgentVoice", dependencies: ["RxAgentCore"]),
        .target(name: "AgentVoiceUI", dependencies: ["RxAgentVoice"]),

        // MARK: - In-process model clients. All platforms — these spawn nothing.

        .target(name: "RxAgentLLM", dependencies: ["RxAgentCore"]),

        // MARK: - In-process coding agent harness (opencode-style tools, permissions,
        // compaction, pluggable session storage). Shell tools are macOS-only.

        .target(
            name: "RxAgentHarness",
            dependencies: ["RxAgentCore", "RxAgentLLM", "RxAgentProcess"]
        ),

        // MARK: - CLI transcript history (unguarded; simply finds nothing on iOS)

        .target(name: "RxAgentSessions", dependencies: ["RxAgentCore"]),

        // MARK: - SwiftUI

        .target(name: "RxAgentUISupport"),
        .target(name: "AgentMarkdownUI", dependencies: ["RxAgentUISupport"]),
        .target(
            name: "AgentMessageListUI",
            dependencies: ["RxAgentUISupport"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .target(
            name: "AgentChatUI",
            dependencies: [
                "RxAgentCore",
                "RxAgentContext",
                "AgentMarkdownUI",
                "AgentMessageListUI",
                "RxAgentUISupport",
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),

        // MARK: - Umbrella

        .target(
            name: "RxAgentSDK",
            dependencies: [
                "RxAgentCore",
                "RxAgentContext",
                "RxAgentLLM",
                "RxAgentProcess",
                "RxAgentBridge",
                "RxAgentClients",
                "RxAgentHarness",
                "RxAgentManagement",
                "AgentManagementUI",
                "RxAgentSessions",
                "RxAgentVoice",
                "AgentVoiceUI",
                "AgentMarkdownUI",
                "AgentMessageListUI",
                "AgentChatUI",
            ]
        ),

        // MARK: - Tests

        .testTarget(name: "RxAgentVoiceTests", dependencies: ["RxAgentVoice"]),
        .testTarget(name: "RxAgentCoreTests", dependencies: ["RxAgentCore"]),
        .testTarget(name: "RxAgentContextTests", dependencies: ["RxAgentContext"]),
        .testTarget(name: "RxAgentLLMTests", dependencies: ["RxAgentLLM"]),
        .testTarget(name: "RxAgentHarnessTests", dependencies: ["RxAgentHarness"]),
        .testTarget(name: "RxAgentSessionsTests", dependencies: ["RxAgentSessions"]),
        .testTarget(name: "AgentMarkdownUITests", dependencies: ["AgentMarkdownUI"]),
        .testTarget(
            name: "AgentChatUITests",
            dependencies: [
                "AgentChatUI",
                .product(name: "ViewInspector", package: "ViewInspector"),
            ]
        ),
        .testTarget(
            name: "AgentMessageListUITests",
            dependencies: [
                "AgentMessageListUI",
                .product(name: "ViewInspector", package: "ViewInspector"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
#endif
