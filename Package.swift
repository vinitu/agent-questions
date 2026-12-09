// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentQuestions",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "agent-questions", targets: ["AgentQuestionsCLI"]),
        .executable(name: "AgentQuestions", targets: ["AgentQuestionsApp"]),
        .executable(name: "agent-questions-prototype", targets: ["AgentQuestionsPrototype"]),
        .library(name: "AgentQuestionsCore", targets: ["AgentQuestionsCore"]),
    ],
    targets: [
        .target(name: "AgentQuestionsCore"),
        .target(name: "AgentQuestionsAppCore", dependencies: ["AgentQuestionsCore"]),
        .executableTarget(
            name: "AgentQuestionsCLI",
            dependencies: ["AgentQuestionsCore"]
        ),
        .executableTarget(
            name: "AgentQuestionsApp",
            dependencies: ["AgentQuestionsCore", "AgentQuestionsAppCore"]
        ),
        .executableTarget(name: "AgentQuestionsPrototype"),
        .executableTarget(
            name: "AgentQuestionsTestRunner",
            dependencies: ["AgentQuestionsCore"],
            path: "Tests/AgentQuestionsTestRunner"
        ),
        .executableTarget(
            name: "AgentQuestionsAppTestRunner",
            dependencies: ["AgentQuestionsAppCore", "AgentQuestionsCore"],
            path: "Tests/AgentQuestionsAppTestRunner"
        ),
    ]
)
