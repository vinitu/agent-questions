import SwiftUI
import AgentQuestionsAppCore
import AgentQuestionsCore

@main
struct AgentQuestionsApp: App {
    init() {
        speechDebugLog.line("app init; args=\(CommandLine.arguments.joined(separator: " "))")
    }

    var body: some Scene {
        Window("Agent Questions", id: "main") {
            RootView()
        }
        .defaultSize(width: 940, height: 660)
    }
}
