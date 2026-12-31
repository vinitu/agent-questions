import SwiftUI
import AgentQuestionsAppCore
import AgentQuestionsCore

@main
struct AgentQuestionsApp: App {
    @State private var model: SessionViewModel?
    @NSApplicationDelegateAdaptor(InterviewDelegate.self) private var delegate

    var body: some Scene {
        Window("Agent Questions", id: "main") {
            RootView(model: $model)
        }
        .defaultSize(width: 940, height: 660)
    }
}

@MainActor
private final class InterviewDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = InterviewScriptingRegistry.shared.model else { return .terminateNow }
        let waiting = model.closeWithoutSubmitting { saved in
            // Stopping a device without samples can fail synchronously.
            Task { @MainActor in sender.reply(toApplicationShouldTerminate: saved) }
        }
        return waiting ? .terminateLater : .terminateNow
    }
}
