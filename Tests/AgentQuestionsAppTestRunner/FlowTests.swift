import AppKit
import Foundation
@testable import AgentQuestionsAppCore
import AgentQuestionsCore

// The fewer-actions interview: the microphone opens by itself, Enter keeps what
// was said and moves on, 1…6 pick a button, letters start typing, Backspace
// withdraws, Escape drops a take, Command-Return sends.

@MainActor
func flowQuestions() -> [Question] {
    [
        Question(id: "q1", prompt: "Which day?", context: "Synthetic context",
                 choices: [QuestionChoice(id: "wed", label: "Wednesday"), QuestionChoice(id: "thu", label: "Thursday")],
                 sourceRef: "synthetic/q1", withdraw: true),
        Question(id: "q2", prompt: "Need a reminder?", yes: .standard, no: .custom("No, not needed")),
        Question(id: "q3", prompt: "What to discuss?"),
    ]
}

@MainActor
func hintKeys(_ model: SessionViewModel) -> [String] { model.hints.map { "\($0.key) \($0.verb)" } }

@MainActor
func testVoiceButtonAndTypedFlowSendsOneBatch() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    Harness.check(model.phase == .interviewing && model.activeIndex == 0 && !model.isSubmissionSelected,
                  "the window opens on the first question")
    Harness.check(speech.startedQuestionIDs == ["q1"] && model.stage == .starting,
                  "the microphone opens by itself on the first question")
    Harness.check(hintKeys(model).first == "Enter Skip",
                  "with nothing said yet, Enter skips: \(hintKeys(model))")

    fixture.recording()
    Harness.check(model.stage == .recording && model.statusText == "Speak",
                  "an empty live take asks the user to speak")
    fixture.live("q1", "Let's do Thursday")
    Harness.check(model.liveText(for: fixture.input.questions[0]) == "Let's do Thursday"
        && hintKeys(model).first == "Enter Done, next",
                  "the live transcript shows and Enter now means done")
    Harness.check(model.heardButtonIndex == 1, "the spoken day highlights its button")
    fixture.live("q2", "someone else's text")
    Harness.check(model.liveText(for: fixture.input.questions[0]) == "Let's do Thursday",
                  "live text of another question is ignored")

    model.handleEnter()
    Harness.check(speech.stopCount == 1 && model.activeIndex == 1 && model.texts["q1"] == "",
                  "Enter stops the take and moves on at once; the text is still on its way")
    Harness.check(speech.startedQuestionIDs == ["q1"],
                  "the next question waits for the previous take to finish")
    fixture.finish("q1", "Let's do Thursday after lunch")
    Harness.check(model.texts["q1"] == "Let's do Thursday after lunch" && model.progress["q1"] == .answered,
                  "the final text lands on its own question")
    Harness.check(speech.startedQuestionIDs == ["q1", "q2"], "then the microphone opens on the next question")
    let spokenDraft = try fixture.draft()
    Harness.check(spokenDraft.entries["q1"]?.state == .answered, "a spoken answer is saved at once")

    model.chooseButton(at: 0)
    Harness.check(speech.cancelCount == 1 && model.texts["q2"] == "Yes" && model.choices["q2"] == "yes",
                  "key 1 drops the take and answers with the yes button")
    Harness.check(model.activeIndex == 2 && speech.startedQuestionIDs == ["q1", "q2", "q3"],
                  "a button moves on, and the microphone opens on the next question")

    model.typeText("D")
    Harness.check(speech.cancelCount == 2 && model.isEditing && model.texts["q3"] == "D"
        && model.editorFocusRequest == 1,
                  "a letter while the microphone starts drops the take and starts typing with that letter")
    model.editDraft("Discuss deadlines")
    Harness.check(model.progress["q3"] == .answered && model.stage == .editing,
                  "what the field holds is the answer")
    model.handleEnter()
    Harness.check(!model.isEditing && model.isSubmissionSelected && model.stage == .review,
                  "Enter in the field leaves it and opens the final check")
    Harness.check(model.statusText == "All questions answered" && model.allDecided,
                  "the check says everything is ready")
    Harness.check(speech.startedQuestionIDs.count == 3, "the check row never opens the microphone")

    model.handleEnter()
    let result = try fixture.result()
    Harness.check(model.phase == .finished(.submitted) && result?.status == .submitted,
                  "Enter on the check sends a complete batch")
    Harness.check(result?.items.map(\.answerState) == [.answered, .answered, .answered]
        && result?.items[0].choiceID == nil
        && result?.items[1].choiceID == "yes" && result?.items[1].answerText == "Yes"
        && result?.items[2].answerText == "Discuss deadlines",
                  "the result keeps spoken, button and typed answers")
    Harness.check(result?.items.map(\.question) == fixture.input.questions,
                  "source questions, fields and order are preserved")
    Harness.check(fixture.terminationCounter.count == 1, "the app closes once after sending")
}

@MainActor
func testSpacePausesAndOpensTheMicrophone() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.recording()
    fixture.live("q1", "part of the answer")
    model.handleSpace()
    Harness.check(speech.stopCount == 1 && !model.autoListen, "Space during a take pauses the microphone")
    fixture.finish("q1", "part of the answer")
    Harness.check(model.progress["q1"] == .answered && speech.startedQuestionIDs == ["q1"],
                  "the paused take keeps what was said and does not reopen")
    Harness.check(hintKeys(model).contains("Space Speak again"), "an answered question offers to speak again")

    model.moveDown()
    Harness.check(model.activeIndex == 1 && speech.startedQuestionIDs == ["q1"] && model.stage == .ready,
                  "while paused, the next question does not open the microphone")
    Harness.check(hintKeys(model).first == "Space Speak", "the hint offers Space to speak")
    model.handleSpace()
    Harness.check(model.autoListen && speech.startedQuestionIDs == ["q1", "q2"], "Space opens it again")
    model.handleSpace()
    Harness.check(!model.autoListen && speech.cancelCount == 1 && speech.phase == .idle,
                  "Space while the microphone starts drops the attempt")

    model.moveUp()
    model.handleSpace()
    Harness.check(speech.startedQuestionIDs == ["q1", "q2", "q1"], "Space can re-record an answered question")
    fixture.recording()
    model.handleSpace()
    fixture.finish("q1", "new answer")
    Harness.check(model.texts["q1"] == "new answer", "a new take replaces the answer")
    model.handleSpace()
    fixture.recording()
    model.handleSpace()
    fixture.finish("q1", "")
    Harness.check(model.texts["q1"] == "new answer" && model.progress["q1"] == .answered,
                  "a silent re-take keeps the old answer")
}

@MainActor
func testEscapeDropsTheTake() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.recording()
    fixture.live("q1", "not that")
    Harness.check(hintKeys(model).contains("Esc Discard"), "a live take can be dropped")
    let late = speech.onTranscript
    model.handleEscape()
    Harness.check(speech.cancelCount == 1 && model.liveText.isEmpty && model.stage == .ready,
                  "Escape drops the take")
    late?("q1", "not that", "fake")
    Harness.check(model.progress["q1"] == .unanswered && model.texts["q1"] == "",
                  "a late transcript of a dropped take is ignored")
    Harness.check(speech.startedQuestionIDs == ["q1"], "the microphone does not reopen on the same question")

    model.moveDown()
    model.moveUp()
    Harness.check(speech.startedQuestionIDs == ["q1", "q2", "q1"] && speech.cancelCount == 2,
                  "leaving and coming back opens it again; the starting take on q2 was dropped")
    model.handleEscape()
    model.handleEscape()
    Harness.check(speech.cancelCount == 3, "Escape with nothing to drop does nothing")
}

@MainActor
func testSilenceAndMicrophoneFailures() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.recording()
    speech.phase = .failed(reason: SpeechFailure.silent.message)
    Harness.check(model.stage == .failed && model.statusIsError
        && model.statusText == SpeechFailure.silent.message,
                  "silence shows its error on the question")
    Harness.check(model.autoListen && speech.startedQuestionIDs == ["q1"] && model.progress["q1"] == .unanswered,
                  "silence keeps the question open and does not loop the microphone")
    Harness.check(hintKeys(model).first == "Space Speak", "the user can retry with Space")

    model.moveDown()
    Harness.check(speech.startedQuestionIDs == ["q1", "q2"] && model.statusText != SpeechFailure.silent.message,
                  "the next question opens the microphone; the old error stays behind")
    speech.phase = .failed(reason: SpeechFailure.permissionDenied.message)
    Harness.check(!model.autoListen && model.statusText == SpeechFailure.permissionDenied.message,
                  "a denied microphone stops it opening by itself")
    model.moveDown()
    Harness.check(speech.startedQuestionIDs.count == 2 && model.stage == .ready,
                  "after a denial the next question waits for Space")

    model.moveUp()
    model.moveUp()
    Harness.check(model.stage == .ready && !model.statusIsError,
                  "only the latest failure shows; the first question is ready again")
    model.typeText("t")
    Harness.check(model.isEditing && model.stage == .editing, "typing still works after a failure")
}

@MainActor
func testLateTranscriptLandsOnItsQuestion() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.recording()
    model.handleEnter()
    Harness.check(model.activeIndex == 1 && speech.phase == .transcribing, "q1 is transcribing behind")
    model.chooseButton(at: 1)
    Harness.check(model.texts["q2"] == "No, not needed" && model.choices["q2"] == "no" && model.activeIndex == 2,
                  "a button on the next question works while q1 is still transcribing")
    Harness.check(speech.startedQuestionIDs == ["q1"], "the microphone waits for the previous take")
    fixture.finish("q1", "on Wednesday")
    Harness.check(model.texts["q1"] == "on Wednesday" && model.texts["q2"] == "No, not needed",
                  "the late text lands on q1 only")
    Harness.check(speech.startedQuestionIDs == ["q1", "q3"], "then q3 opens the microphone")
    model.moveUp()
    model.moveUp()
    Harness.check(model.heardButtonIndex == 0 && model.selectedButtonIndex == nil,
                  "a spoken answer highlights the button it names, without choosing it")
    model.moveDown()
    Harness.check(model.selectedButtonIndex == 1, "a pressed button stays selected")
}

@MainActor
func testTypingWhileRecordingWaitsForTheTake() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.recording()
    fixture.live("q1", "Let's do")
    model.typeText("and")
    model.typeText(" ")
    Harness.check(speech.stopCount == 1 && !model.isEditing && model.stage == .transcribing,
                  "a letter stops the take and waits for its text")
    fixture.finish("q1", "Let's do Thursday")
    Harness.check(model.isEditing && model.texts["q1"] == "Let's do Thursday and " && model.editorFocusRequest == 1,
                  "the typed keys follow the spoken text")
    model.typeText("more")
    Harness.check(model.texts["q1"] == "Let's do Thursday and more",
                  "keys before the field takes focus are added without extra spaces")
    model.handleEscape()
    Harness.check(!model.isEditing && model.progress["q1"] == .answered && speech.startedQuestionIDs == ["q1"],
                  "Escape leaves the field, keeps the text and does not reopen the microphone")

    model.moveDown()
    fixture.recording()
    model.enterEditing()
    Harness.check(speech.stopCount == 2 && !model.isEditing, "a click in the field while recording stops the take")
    fixture.finish("q2", "Yes, needed")
    Harness.check(model.isEditing && model.texts["q2"] == "Yes, needed", "then the field opens with the spoken text")
    model.editDraft("")
    Harness.check(model.progress["q2"] == .unanswered, "an emptied field means no answer")
}

@MainActor
func testButtonQuestionsWaitForSpace() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true, autoListenOnButtons: false)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    Harness.check(speech.startedQuestionIDs.isEmpty && model.stage == .ready
        && hintKeys(model) == ["Space Speak", "1–2 Option", "A–Z Type", "Enter Skip"],
                  "a question with buttons keeps the microphone closed and offers Space")
    model.chooseButton(at: 1)
    Harness.check(model.texts["q1"] == "Thursday" && model.activeIndex == 1 && speech.startedQuestionIDs.isEmpty,
                  "a key answers it; the yes/no question after it waits too")
    model.handleSpace()
    Harness.check(speech.startedQuestionIDs == ["q2"] && model.stage == .starting,
                  "Space still opens the microphone on a question with buttons")
    model.chooseButton(at: 0)
    Harness.check(speech.cancelCount == 1 && model.activeIndex == 2 && speech.startedQuestionIDs == ["q2", "q3"],
                  "a question without buttons opens the microphone by itself")
}

@MainActor
func testWithdrawAndRestore() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model
    let speech = fixture.speech

    fixture.recording()
    model.toggleWithdraw()
    Harness.check(speech.cancelCount == 1 && model.progress["q1"] == .withdrawn && model.activeIndex == 1,
                  "Backspace drops the take, withdraws the question and moves on")
    let withdrawnDraft = try fixture.draft()
    Harness.check(withdrawnDraft.entries["q1"]?.state == .withdrawn, "the withdrawal is saved")
    model.toggleWithdraw()
    Harness.check(model.progress["q2"] != .withdrawn, "a question without withdraw cannot be withdrawn")

    model.moveUp()
    Harness.check(model.stage == .withdrawn && hintKeys(model).first == "⌫ Restore"
        && speech.startedQuestionIDs == ["q1", "q2"],
                  "a withdrawn question shows how to bring it back and keeps the microphone closed")
    model.handleSpace()
    Harness.check(speech.startedQuestionIDs.count == 2, "Space does nothing on a withdrawn question")
    model.toggleWithdraw()
    Harness.check(model.progress["q1"] == .unanswered && model.activeIndex == 0
        && speech.startedQuestionIDs == ["q1", "q2", "q1"],
                  "bringing it back stays on it and opens the microphone")

    model.toggleWithdraw()
    model.chooseButton(at: 0)
    model.chooseButton(at: 0)
    Harness.check(model.activeIndex == 2 && model.texts["q3"] == "", "a number on a question without buttons does nothing")
    model.handleEnter()
    Harness.check(model.isSubmissionSelected && model.decidedCount == 2, "q2 answered by button, q3 open")
    model.requestCommit()
    let result = try fixture.result()
    Harness.check(result?.status == .partial
        && result?.items.map(\.answerState) == [.withdrawn, .answered, .unanswered]
        && result?.items[0].answerText == nil,
                  "the result reports the withdrawn question")
}

@MainActor
func testEnterSkipsAndReviewSendsPartial() throws {
    let fixture = try AppFixture(questions: flowQuestions())
    defer { fixture.cleanup() }
    let model = fixture.model

    Harness.check(fixture.speech.startedQuestionIDs.isEmpty && model.stage == .ready,
                  "with AutoListen off nothing opens by itself")
    Harness.check(hintKeys(model) == ["Space Speak", "1–2 Option", "A–Z Type", "Enter Skip"],
                  "an empty question lists its keys: \(hintKeys(model))")
    model.handleEnter()
    model.handleEnter()
    model.handleEnter()
    Harness.check(model.isSubmissionSelected && model.statusText == "Unanswered: 3",
                  "the check counts the questions without an answer")
    Harness.check(model.decidedCount == 0, "skipping is not a decision")
    model.handleEnter()
    let skipped = try fixture.result()
    Harness.check(model.phase == .finished(.partial)
        && skipped?.items.allSatisfy { $0.answerState == .unanswered } == true,
                  "Enter on the check sends a partial batch")
}

@MainActor
func testCommandReturnSendsWhileRecording() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model

    fixture.recording()
    fixture.live("q1", "on Wednesday")
    model.requestCommit()
    let early = try fixture.result()
    Harness.check(fixture.speech.stopCount == 1 && model.phase == .interviewing && early == nil,
                  "sending during a take waits for its text")
    fixture.finish("q1", "on Wednesday")
    let result = try fixture.result()
    Harness.check(model.phase == .finished(.partial) && result?.items.first?.answerText == "on Wednesday",
                  "the spoken answer is part of the sent batch")
    Harness.check(fixture.speech.startedQuestionIDs == ["q1"], "sending never opens the microphone again")

    let starting = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { starting.cleanup() }
    starting.model.requestCommit()
    Harness.check(starting.speech.cancelCount == 1 && starting.model.phase == .finished(.partial),
                  "sending while the microphone starts drops the attempt and sends")
}

@MainActor
func testCommitFailureCanRetry() throws {
    let fixture = try AppFixture(questions: flowQuestions())
    defer { fixture.cleanup() }
    let model = fixture.model
    model.select(row: 3)
    let inputURL = fixture.store.inputURL(fixture.input.sessionID)
    let saved = try Data(contentsOf: inputURL)
    try Data("broken".utf8).write(to: inputURL)
    model.handleEnter()
    Harness.check(model.phase == .interviewing && model.stage == .review && model.statusIsError
        && model.statusText == "Sending failed. Press Enter to retry.",
                  "a failed send stays on the check with its error")
    try saved.write(to: inputURL)
    model.handleEnter()
    Harness.check(model.phase == .finished(.partial), "Enter retries the send")
}

@MainActor
func testDraftRestoreAndOlderDrafts() throws {
    let questions = flowQuestions() + [Question(id: "q4", prompt: "Four")]
    let fixture = try AppFixture(questions: questions, prepare: false)
    defer { fixture.cleanup() }
    var draft = SessionDraft(sessionID: fixture.input.sessionID)
    draft.entries["q1"] = DraftEntry(state: .draft, text: "old draft", updatedAtUnix: 1)
    draft.entries["q2"] = DraftEntry(state: .answered, text: "Yes", updatedAtUnix: 1, choiceID: "yes")
    draft.entries["q3"] = DraftEntry(state: .withdrawn, text: nil, updatedAtUnix: 1)
    draft.entries["q4"] = DraftEntry(state: .skipped, text: nil, updatedAtUnix: 1, choiceID: "c1")
    try fixture.store.saveDraft(draft)
    fixture.model.prepare(sessionID: fixture.input.sessionID)
    let model = fixture.model

    Harness.check(model.progress["q1"] == .answered && model.texts["q1"] == "old draft",
                  "an older build's draft loads as an answer")
    Harness.check(model.progress["q2"] == .answered && model.choices["q2"] == "yes", "a pressed button is restored")
    Harness.check(model.progress["q3"] == .unanswered, "a withdrawal is dropped when the question cannot be withdrawn")
    Harness.check(model.progress["q4"] == .skipped, "an older skip stays a decision")
    Harness.check(model.activeIndex == 2 && !model.isSubmissionSelected, "the window opens on the first open question")

    model.chooseButton(at: 0)
    model.typeText("answer")
    model.handleEnter()
    model.requestCommit()
    let result = try fixture.result()
    Harness.check(result?.status == .submitted
        && result?.items.map(\.answerState) == [.answered, .answered, .answered, .skipped],
                  "restored answers and skips go out with the batch")

    let decided = try AppFixture(questions: flowQuestions(), prepare: false, autoListen: true)
    defer { decided.cleanup() }
    var full = SessionDraft(sessionID: decided.input.sessionID)
    for id in ["q1", "q2", "q3"] { full.entries[id] = DraftEntry(state: .answered, text: "t", updatedAtUnix: 1) }
    try decided.store.saveDraft(full)
    decided.model.prepare(sessionID: decided.input.sessionID)
    Harness.check(decided.model.isSubmissionSelected && decided.speech.startedQuestionIDs.isEmpty,
                  "a fully answered draft opens on the check without the microphone")
}

@MainActor
func testCloseKeepsDraftAndResumes() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let model = fixture.model

    let late = fixture.speech.onTranscript
    model.closeWithoutSubmitting()
    late?("q1", "after closing", "fake")
    Harness.check(fixture.speech.phase == .idle && model.texts["q1"] == ""
        && fixture.store.appLock(fixture.input.sessionID).liveHolder() == nil,
                  "closing while the microphone starts cancels it and ignores late text")
    Harness.check(fixture.keyboard.removeCount == 1 && fixture.speech.cleanupCount == 1,
                  "closing removes the keyboard and stops speech")
    model.handleSpace()
    model.typeText("x")
    Harness.check(fixture.speech.startedQuestionIDs == ["q1"] && !model.isEditing,
                  "a closed interview ignores keys")

    let resumedSpeech = FakeSpeech()
    let resumed = SessionViewModel(
        store: fixture.store, keyboard: FakeKeyboard(),
        makeSpeech: { [resumedSpeech] _, _ in resumedSpeech },
        terminate: {}, resignFocus: {}, autoListen: false)
    resumed.prepare(sessionID: fixture.input.sessionID)
    resumed.typeText("Answer")
    resumed.closeWithoutSubmitting()
    let saved = try fixture.draft()
    let noResult = try fixture.result()
    Harness.check(saved.entries["q1"]?.state == .answered && saved.entries["q1"]?.text == "Answer"
        && noResult == nil,
                  "closing keeps the typed answer in the draft and writes no result")

    let again = SessionViewModel(
        store: fixture.store, keyboard: FakeKeyboard(),
        makeSpeech: { _, _ in FakeSpeech() }, terminate: {}, resignFocus: {}, autoListen: false)
    again.prepare(sessionID: fixture.input.sessionID)
    Harness.check(again.texts["q1"] == "Answer" && again.activeIndex == 1,
                  "resuming restores the answer and opens on the next open question")
    again.closeWithoutSubmitting()
}

@MainActor
func testSaveFailureShowsAnErrorAndKeepsGoing() throws {
    let fixture = try AppFixture(questions: flowQuestions())
    let directory = fixture.store.sessionDirectory(fixture.input.sessionID)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        fixture.cleanup()
    }
    let model = fixture.model
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    model.handleSpace()
    Harness.check(fixture.speech.startedQuestionIDs.isEmpty && model.statusIsError,
                  "a take cannot start without its recovery marker")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    model.handleSpace()
    fixture.recording()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    model.handleSpace()
    fixture.finish("q1", "will not be saved")
    Harness.check(model.statusIsError && model.statusText.hasPrefix("Could not save"),
                  "a failed draft write shows its error")
    Harness.check(model.texts["q1"] == "will not be saved", "the answer stays in the window")
    model.chooseButton(at: 0)
    Harness.check(model.activeIndex == 0 && model.progress["q1"] == .answered && model.texts["q1"] == "will not be saved",
                  "a button whose save fails keeps the old answer and stays")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    model.moveDown()
    model.chooseButton(at: 0)
    Harness.check(!model.statusIsError && model.activeIndex == 2, "the error clears once saving works")
}

@MainActor
func testKeyboardWiresToTheModel() throws {
    let fixture = try AppFixture(questions: flowQuestions())
    defer { fixture.cleanup() }
    let keyboard = fixture.keyboard
    let model = fixture.model

    Harness.check(keyboard.installCount == 1 && keyboard.isEditing?() == false, "prepare installs the keyboard")
    keyboard.onDigit?(2)
    Harness.check(model.texts["q1"] == "Thursday" && model.activeIndex == 1, "key 2 picks the second button")
    keyboard.onDigit?(6)
    Harness.check(model.activeIndex == 1, "a number without a button does nothing")
    keyboard.onUp?()
    keyboard.onWithdraw?()
    Harness.check(model.progress["q1"] == .withdrawn, "Backspace withdraws")
    keyboard.onType?("T")
    Harness.check(model.isEditing && keyboard.isEditing?() == true && model.texts["q2"] == "T",
                  "a letter starts typing")
    keyboard.onEscape?()
    keyboard.onDown?()
    keyboard.onSpace?()
    Harness.check(fixture.speech.startedQuestionIDs == ["q3"], "Space opens the microphone")
    keyboard.onEnter?()
    Harness.check(model.isSubmissionSelected, "Enter moves to the check")
    keyboard.onSubmit?()
    Harness.check(model.phase == .finished(.partial), "Command-Return sends")
}

func testKeyboardEventPolicy() {
    func action(_ key: Int, _ characters: String? = nil, down: Bool = true, repeatKey: Bool = false,
                editor: Bool = false, editing: Bool = false,
                mods modifiers: KeyModifiers = KeyModifiers()) -> InterviewKeyboardAction {
        interviewKeyboardAction(
            keyCode: key, characters: characters, isKeyDown: down, isAutoRepeat: repeatKey,
            isTextEditor: editor, isEditing: editing || editor, modifiers: modifiers)
    }
    let command = KeyModifiers(command: true)
    let shift = KeyModifiers(shift: true)

    Harness.check(action(49, " ") == .space, "Space pauses or opens the microphone")
    Harness.check(action(49, down: false) == .consume && action(49, " ", repeatKey: true) == .consume,
                  "Space key-up and repeat do nothing")
    Harness.check(action(49, " ", editor: true) == .forward, "Space types in the field")
    Harness.check(action(36) == .enter && action(76) == .enter, "Return and keypad Enter")
    Harness.check(action(36, down: false) == .consume && action(36, repeatKey: true) == .consume,
                  "Enter acts once per press")
    Harness.check(action(36, editor: true) == .enter, "Enter in the field means done")
    Harness.check(action(36, editor: true, mods: shift) == .forward, "Shift-Return makes a new line")
    Harness.check(action(36, mods: command) == .submit && action(36, editor: true, mods: command) == .submit,
                  "Command-Return sends from anywhere")
    Harness.check(action(36, repeatKey: true, mods: command) == .consume, "a held Command-Return sends once")
    Harness.check(action(126) == .moveUp && action(125) == .moveDown && action(125, repeatKey: true) == .moveDown,
                  "arrows move, held arrows repeat")
    Harness.check(action(125, editor: true) == .forward && action(126, mods: shift) == .forward,
                  "arrows in the field and with Shift stay with macOS")
    Harness.check(action(53) == .escape && action(53, editor: true) == .escape, "Escape drops or leaves")
    Harness.check(action(51) == .withdraw && action(117) == .withdraw, "Backspace and Delete withdraw")
    Harness.check(action(51, repeatKey: true) == .consume && action(51, editor: true) == .forward,
                  "a held Backspace withdraws once; in the field it deletes text")
    Harness.check(action(18, "1") == .digit(1) && action(22, "6") == .digit(6) && action(87, "5") == .digit(5),
                  "keys 1…6 and the keypad pick buttons")
    Harness.check(action(18, "1", editor: true) == .forward, "digits type in the field")
    Harness.check(action(18, "!", mods: shift) == .type("!"), "Shift-1 types its symbol")
    Harness.check(action(26, "7") == .type("7"), "7 is not a button key, it starts typing")
    Harness.check(action(0, "ф") == .type("ф") && action(0, "Ф", mods: shift) == .type("Ф"),
                  "a letter, also with Shift, starts typing")
    Harness.check(action(0, "ф", down: false) == .forward, "key-up never types")
    Harness.check(action(12, "q", mods: command) == .forward && action(0, "a", mods: KeyModifiers(option: true)) == .forward,
                  "menu shortcuts stay with macOS")
    Harness.check(action(48, "\t") == .forward && action(123, "\u{F702}") == .forward,
                  "Tab and Left arrow do not type")
    Harness.check(action(49, " ", editing: true) == .type(" ") && action(0, "а", editing: true) == .type("а"),
                  "before the field takes focus, keys still reach the answer")
    Harness.check(action(36, editing: true) == .enter && action(53, editing: true) == .escape,
                  "Enter and Escape work before the field takes focus")
    let flags = interviewKeyModifiers([.capsLock, .function])
    Harness.check(flags == KeyModifiers(), "Caps Lock and Fn are not modifiers")
    Harness.check(interviewKeyModifiers([.command, .shift]) == KeyModifiers(command: true, shift: true),
                  "Command and Shift are read")
}

@MainActor
func testScriptingDrivesTheSameModel() throws {
    let fixture = try AppFixture(questions: flowQuestions())
    defer {
        InterviewScriptingRegistry.shared.model = nil
        fixture.cleanup()
    }
    let model = fixture.model
    InterviewScriptingRegistry.shared.model = model
    let app = NSApplication.shared

    Harness.check(app.scriptingSessionID == fixture.input.sessionID.uuidString.uppercased()
        && app.scriptingQuestionCount == 3 && app.scriptingSelectedRow == 1
        && app.scriptingCurrentQuestionID == "q1" && app.scriptingInterviewState == "ready"
        && !app.scriptingAllDecided && !app.scriptingListening,
                  "the open interview reads through scripting")

    let type = TypeAnswerScriptCommand()
    type.directParameter = "Scripted answer"
    Harness.check(type.performDefaultImplementation() == nil && type.scriptErrorNumber == 0
        && app.scriptingAnswerText == "Scripted answer" && app.scriptingInterviewState == "answered"
        && app.scriptingSelectedRow == 1,
                  "type answer sets the answer without moving on")
    Harness.check(NextQuestionScriptCommand().performDefaultImplementation() == nil && app.scriptingSelectedRow == 2,
                  "next question works like Enter")
    let choose = ChooseOptionScriptCommand()
    choose.directParameter = 2
    Harness.check(choose.performDefaultImplementation() == nil && model.texts["q2"] == "No, not needed"
        && app.scriptingSelectedRow == 3,
                  "choose option works like the number keys")
    let missing = ChooseOptionScriptCommand()
    _ = missing.performDefaultImplementation()
    Harness.check(missing.scriptErrorNumber == 2, "choose option needs a number")
    Harness.check(ToggleRecordingScriptCommand().performDefaultImplementation() == nil
        && fixture.speech.startedQuestionIDs == ["q3"] && app.scriptingListening,
                  "toggle recording works like Space")
    fixture.speech.cancelRecording()
    Harness.check(MoveUpScriptCommand().performDefaultImplementation() == nil
        && MoveUpScriptCommand().performDefaultImplementation() == nil && app.scriptingSelectedRow == 1,
                  "move up")
    Harness.check(WithdrawQuestionScriptCommand().performDefaultImplementation() == nil
        && model.progress["q1"] == .withdrawn && app.scriptingSelectedRow == 2,
                  "withdraw question works like Backspace")
    Harness.check(MoveDownScriptCommand().performDefaultImplementation() == nil
        && MoveDownScriptCommand().performDefaultImplementation() == nil
        && app.scriptingSelectedRow == 4 && app.scriptingInterviewState == "review",
                  "the check row is question count + 1 in the review state")
    Harness.check(SubmitAnswersScriptCommand().performDefaultImplementation() == nil
        && model.phase == .finished(.partial) && fixture.terminationCounter.count == 1,
                  "submit answers sends once")
}

@MainActor
func testStageNamesAndTexts() {
    let names = [InterviewStage.ready, .starting, .recording, .transcribing, .answered, .withdrawn,
                 .failed, .editing, .review, .sending].map(\.rawValue)
    Harness.check(names == ["ready", "starting", "recording", "transcribing", "answered", "withdrawn",
                            "failed", "editing", "review", "sending"],
                  "the scripting dictionary names stay stable")
    Harness.check(InterviewText.sendTitle(decided: 3, total: 6) == "Send 3/6"
        && InterviewText.leftStatus(2) == "Unanswered: 2",
                  "window texts")
    Harness.check(InterviewText.heardNote("Thursday", key: 2)
        == "Sounds like “Thursday”. Enter keeps what you said, 2 picks the option", "the heard note")
    let captureFailureText = [
        SpeechFailure.permissionDenied.message, SpeechFailure.deviceUnavailable.message,
        SpeechFailure.unsupportedFormat.message, SpeechFailure.silent.message,
        SpeechFailure.engineError("synthetic").message,
    ].joined(separator: " ")
    Harness.check(!captureFailureText.localizedCaseInsensitiveContains("choose a device"),
                  "capture errors mention only actions the window offers")
}

@MainActor
func runTests() {
    let tests: [@MainActor () throws -> Void] = [
        testQueuedRetakeAndPause, testPendingKeysAcrossQuestions, testReviewingWithdrawals,
        testDraftAndWriterLoss, testHiddenInterview, testAudioRecoveryAndDisposal,
        testCaptureHealthAndBuffering, testStoredResultIntegrity, testStatusReaderContention,
        testDelayedMicrophoneDecisions,
        testInterruptedDraftRecovery,
        testDraftOrigin,
        testRetakeControls,
        testRejectedScriptRollback,
        testCaptureIntegrity,
        testAudioRecovery,
        testEditingAcrossFailureAndSubmit,
        testQueuedRetryRequiresConfirmation,
        testFailedDecisionDoesNotCancelTake,
        testCorruptDraftNeverAdvertisesReady,
        testPersistentFailedRetakes,
        testLiveTakeCloseAndFailure,
        testQueuedSpaceAndLiveClick,
        testScriptAndPendingCommit,
        testSendListAndAutosave,
        testDigitAndMonitorDelivery,
        testCaptureHealthAndDeviceRefresh,
        testPendingInputSurvivesNavigationAndSubmit,
        testFailedTakeDoesNotSend,
        testClosedTakeIsSavedBeforeUnlock,
        testFailedDeferredCloseKeepsDraft,
        testRecognitionErrorsAndButtonRetry,
        testWithdrawnAndUneditedButtons,
        testSendFailureFromQuestion,
        testStoppedRecordingRejectsLateAudio,
        testUncooperativeSpeechDeadline,
        testVoiceButtonAndTypedFlowSendsOneBatch,
        testSpacePausesAndOpensTheMicrophone,
        testEscapeDropsTheTake,
        testSilenceAndMicrophoneFailures,
        testLateTranscriptLandsOnItsQuestion,
        testTypingWhileRecordingWaitsForTheTake,
        testButtonQuestionsWaitForSpace,
        testWithdrawAndRestore,
        testEnterSkipsAndReviewSendsPartial,
        testCommandReturnSendsWhileRecording,
        testCommitFailureCanRetry,
        testDraftRestoreAndOlderDrafts,
        testCloseKeepsDraftAndResumes,
        testSaveFailureShowsAnErrorAndKeepsGoing,
        testKeyboardWiresToTheModel,
        testScriptingDrivesTheSameModel,
        testStageNamesAndTexts,
        testPrepareFailuresAndCompletedSession,
        testSpeechPhaseFlagMatrix,
        testCaptureFailureRouteExhaustive,
        testSpeechFailureMessagesStable,
        testWithTimeoutOrDefault,
        testSpeechMeterRMS,
        testVolatileBoxThreadSafety,
        testOnceBoxSingleShot,
        testAudioConvertersPassthroughAndResample,
        testSpeechCaptureControllerBasics,
        testScriptingRegistryDefaults,
        testScriptCommandErrors,
    ]
    for test in tests {
        do { try test() } catch {
            Harness.failures += 1
            Harness.checks += 1
            print("FAIL app test threw: \(error)")
        }
    }
    testStartupStopQueue()
    testCaptureFailureRoutes()
    testKeyboardEventPolicy()
    print("agent-questions app tests: \(Harness.checks) checks, \(Harness.failures) failures")
    if Harness.failures > 0 { exit(1) }
}
