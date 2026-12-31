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
    action: @MainActor (SessionViewModel) -> Bool
) -> String? {
    // AppKit evaluates application script commands on the main thread.
    MainActor.assumeIsolated {
        guard let model = InterviewScriptingRegistry.shared.model else {
            return "No active Agent Questions interview."
        }
        guard model.canAct, action(model) else { return "Action unavailable or the answer could not be saved." }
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
        reportScriptError(executeScriptAction { model in
            let index = model.activeIndex
            let selected = model.isSubmissionSelected
            model.moveUp()
            return model.activeIndex != index || model.isSubmissionSelected != selected
        }, command: self)
        return nil
    }
}

@objc(AQMoveDownCommand)
final class MoveDownScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { model in
            let index = model.activeIndex
            let selected = model.isSubmissionSelected
            model.moveDown()
            return model.activeIndex != index || model.isSubmissionSelected != selected
        }, command: self)
        return nil
    }
}

@objc(AQToggleRecordingCommand)
final class ToggleRecordingScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { model in
            let phase = model.speech?.phase
            let stage = model.stage
            model.handleSpace()
            return model.speech?.phase != phase || model.stage != stage
        }, command: self)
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
        reportScriptError(executeScriptAction { model in
            let index = model.activeIndex
            let selected = model.isSubmissionSelected
            model.handleEnter()
            if selected { return model.stage == .sending || model.phase != .interviewing }
            return model.activeIndex != index || model.isSubmissionSelected
        }, command: self)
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
        reportScriptError(executeScriptAction { model in
            guard number > 0, number <= model.currentButtons.count else { return false }
            let index = model.activeIndex
            model.chooseButton(at: number - 1)
            return model.activeIndex != index || model.isSubmissionSelected
        }, command: self)
        return nil
    }
}

@objc(AQWithdrawQuestionCommand)
final class WithdrawQuestionScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { model in
            let progress = model.progress
            model.toggleWithdraw()
            return model.progress != progress
        }, command: self)
        return nil
    }
}

@objc(AQSubmitAnswersCommand)
final class SubmitAnswersScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        reportScriptError(executeScriptAction { model in
            model.requestCommit()
            return model.stage == .sending || model.phase != .interviewing
        }, command: self)
        return nil
    }
}
