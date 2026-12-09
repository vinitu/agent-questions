import AppKit

/// The single live interview exposed to AppleScript. Commands execute on the
/// same main-actor model as keyboard input, so automation cannot bypass
/// capture, validation, or submission rules.
@MainActor
package final class InterviewScriptingRegistry {
    package static let shared = InterviewScriptingRegistry()
    package weak var model: SessionViewModel?
    package init() {}
}

package func executeScriptAction(
    action: @MainActor (SessionViewModel) -> Void
) -> String? {
    // AppKit evaluates application script commands on the main thread.
    MainActor.assumeIsolated {
        guard let model = InterviewScriptingRegistry.shared.model else {
            return "No active Agent Questions interview."
        }
        action(model)
        return nil
    }
}

package func reportScriptError(_ message: String?, command: NSScriptCommand) {
    guard let message else { return }
    command.scriptErrorNumber = 1
    command.scriptErrorString = message
}

package func scriptValue<Value: Sendable>(
    _ default: Value,
    read: @MainActor @Sendable (SessionViewModel) -> Value
) -> Value {
    MainActor.assumeIsolated {
        InterviewScriptingRegistry.shared.model.map(read) ?? `default`
    }
}

extension NSApplication {
    @objc(aqSessionID)
    var scriptingSessionID: String {
        scriptValue("") { $0.sessionID?.uuidString ?? "" }
    }

    @objc(aqSelectedRow)
    var scriptingSelectedRow: Int {
        scriptValue(0) { $0.isSubmissionSelected ? $0.questions.count + 1 : $0.activeIndex + 1 }
    }

    @objc(aqQuestionCount)
    var scriptingQuestionCount: Int {
        scriptValue(0) { $0.questions.count }
    }

    @objc(aqCurrentQuestionID)
    var scriptingCurrentQuestionID: String {
        scriptValue("") { $0.currentQuestion?.id ?? "" }
    }

    @objc(aqInterviewState)
    var scriptingInterviewState: String {
        scriptValue("") { $0.stage.rawValue }
    }

    @objc(aqAnswerText)
    var scriptingAnswerText: String {
        scriptValue("") { $0.currentTranscript }
    }

    @objc(aqRecording)
    var scriptingRecording: Bool {
        scriptValue(false) { $0.speech?.phase.isRecording ?? false }
    }

    @objc(aqAllDecided)
    var scriptingAllDecided: Bool {
        scriptValue(false) { $0.allDecided }
    }

    @objc(aqListening)
    var scriptingListening: Bool {
        scriptValue(false) { $0.autoListen }
    }
}

@objc(AQMoveUpCommand)
final class MoveUpScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.moveUp() }, command: self)
        return nil
    }
}

@objc(AQMoveDownCommand)
final class MoveDownScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.moveDown() }, command: self)
        return nil
    }
}

@objc(AQToggleRecordingCommand)
final class ToggleRecordingScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.handleSpace() }, command: self)
        return nil
    }
}

@objc(AQTypeAnswerCommand)
final class TypeAnswerScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let text = directParameter as? String else {
            scriptErrorNumber = 2
            scriptErrorString = "type answer requires a text parameter."
            return nil
        }
        reportScriptError(executeScriptAction { $0.setAnswerText(text) }, command: self)
        return nil
    }
}

@objc(AQNextQuestionCommand)
final class NextQuestionScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.handleEnter() }, command: self)
        return nil
    }
}

@objc(AQChooseOptionCommand)
final class ChooseOptionScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let number = directParameter as? Int else {
            scriptErrorNumber = 2
            scriptErrorString = "choose option requires a button number."
            return nil
        }
        reportScriptError(executeScriptAction { $0.chooseButton(at: number - 1) }, command: self)
        return nil
    }
}

@objc(AQWithdrawQuestionCommand)
final class WithdrawQuestionScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.toggleWithdraw() }, command: self)
        return nil
    }
}

@objc(AQSubmitAnswersCommand)
final class SubmitAnswersScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { $0.requestCommit() }, command: self)
        return nil
    }
}
