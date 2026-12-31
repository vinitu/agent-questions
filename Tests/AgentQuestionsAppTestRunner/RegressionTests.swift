import AVFoundation
import Foundation
@testable import AgentQuestionsAppCore
import AgentQuestionsCore

@MainActor
func testPendingInputSurvivesNavigationAndSubmit() throws {
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    let keyboard = fixture.keyboard
    fixture.recording()
    keyboard.onType?("plus")
    func route(_ code: Int, _ text: String) -> InterviewKeyboardAction {
        interviewKeyboardAction(keyCode: code, characters: text, isKeyDown: true,
            isAutoRepeat: false, isTextEditor: false, isEditing: keyboard.isEditing?() == true,
            modifiers: KeyModifiers(), awaitingEditor: keyboard.isAwaitingEditor?() == true)
    }
    Harness.check(route(49, " ") == .type(" ") && route(18, "1") == .type("1")
        && route(51, "\u{7f}") == .erasePending, "pending text owns spaces, digits and Backspace")
    keyboard.onType?(" 12")
    keyboard.onErasePending?()
    let saved = try fixture.draft()
    Harness.check(saved.entries["q1"]?.pendingText == "plus 1", "typed suffix autosaves before transcription")
    keyboard.onEnter?()
    keyboard.onType?("second")
    keyboard.onEnter?()
    keyboard.onSubmit?()
    fixture.finish("q1", "first")
    let result = try fixture.result()
    Harness.check(result?.items[0].answerText == "first plus 1"
        && result?.items[1].answerText == "second" && result?.items[2].answerText == nil,
        "moving twice and sending preserves both the suffix and the other row")

    let direct = try AppFixture(autoListen: true)
    defer { direct.cleanup() }
    direct.recording()
    direct.model.typeText("correction")
    direct.model.requestCommit()
    direct.finish("q1", "voice")
    let sent = try direct.result()
    Harness.check(sent?.items.first?.answerText == "voice correction", "merge precedes Command-Return")

    let other = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { other.cleanup() }
    other.recording()
    other.model.typeText("suffix")
    other.model.handleEnter()
    other.model.chooseButton(at: 0)
    other.finish("q1", "before")
    Harness.check(other.model.texts["q1"] == "before suffix" && other.model.choices["q2"] == "yes",
                  "a choice on another question does not discard pending keys")
}

@MainActor
func testFailedTakeDoesNotSend() throws {
    for reason in [SpeechFailure.deviceUnavailable.message, SpeechFailure.silent.message,
                   SpeechFailure.engineError("timeout").message] {
        let fixture = try AppFixture(questions: flowQuestions())
        defer { fixture.cleanup() }
        let model = fixture.model
        model.setAnswerText("previous")
        model.handleSpace()
        fixture.recording()
        if reason == SpeechFailure.silent.message { fixture.live("q1", "new words") }
        model.handleEnter()
        model.requestCommit()
        fixture.speech.phase = .failed(reason: reason)
        let result = try fixture.result()
        Harness.check(result == nil && model.phase == .interviewing && model.activeIndex == 0
            && model.statusIsError && model.texts["q1"] == "previous"
            && fixture.terminationCounter.count == 0, "a failed replacement never sends an old answer")
        model.setAnswerText("corrected")
        Harness.check(!model.statusIsError, "scripted correction clears the old error")
        model.requestCommit()
        let corrected = try fixture.result()
        Harness.check(corrected?.items[0].answerText == "corrected", "explicit correction and retry work")
    }
    let silent = try AppFixture(autoListen: true)
    defer { silent.cleanup() }
    silent.recording()
    silent.model.requestCommit()
    silent.finish("q1", "")
    let partial = try silent.result()
    Harness.check(partial?.status == .partial, "silent auto-listening still permits an intentional partial send")
}

@MainActor
func testClosedTakeIsSavedBeforeUnlock() throws {
    for advance in [false, true] {
        let fixture = try AppFixture(autoListen: true)
        defer { fixture.cleanup() }
        let model = fixture.model
        fixture.recording()
        if advance { model.handleEnter() } else { model.handleSpace() }
        model.requestCommit()
        var replies = 0
        let waiting = model.closeWithoutSubmitting { saved in if saved { replies += 1 } }
        let lock = fixture.store.appLock(fixture.input.sessionID)
        Harness.check(waiting && replies == 0 && lock.liveHolder() != nil, "kept take delays quit and unlock")
        fixture.finish("q1", "saved after close")
        let draft = try fixture.draft()
        let result = try fixture.result()
        Harness.check(replies == 1 && lock.liveHolder() == nil && result == nil
            && draft.entries["q1"]?.text == "saved after close", "close saves without submitting")
        let resumed = SessionViewModel(store: fixture.store, keyboard: FakeKeyboard(),
            makeSpeech: { _, _ in FakeSpeech() }, terminate: {}, resignFocus: {}, autoListen: false)
        resumed.prepare(sessionID: fixture.input.sessionID)
        Harness.check(resumed.texts["q1"] == "saved after close", "resuming restores the final transcript")
        resumed.closeWithoutSubmitting()
    }
}

@MainActor
func testWithdrawnAndUneditedButtons() throws {
    let fixture = try AppFixture(questions: flowQuestions())
    defer { fixture.cleanup() }
    let model = fixture.model
    model.chooseButton(at: 1)
    model.moveUp()
    model.enterEditing()
    model.editDraft("Thursday")
    model.handleEscape()
    Harness.check(model.choices["q1"] == "thu", "opening and leaving the editor preserves a choice")
    model.toggleWithdraw()
    model.moveUp()
    fixture.keyboard.onDigit?(1)
    fixture.keyboard.onType?("ignored")
    model.setAnswerText("ignored")
    model.enterEditing()
    Harness.check(model.activeIndex == 0 && !model.isEditing && model.progress["q1"] == .withdrawn
        && model.texts["q1"] == "Thursday", "withdrawn rows reject keys and script edits")
    model.closeWithoutSubmitting()
    let resumed = SessionViewModel(store: fixture.store, keyboard: FakeKeyboard(),
        makeSpeech: { _, _ in FakeSpeech() }, terminate: {}, resignFocus: {}, autoListen: false)
    resumed.prepare(sessionID: fixture.input.sessionID)
    resumed.select(row: 0)
    resumed.toggleWithdraw()
    resumed.requestCommit()
    let result = try fixture.result()
    Harness.check(result?.items[0].choiceID == "thu" && result?.items[0].answerText == "Thursday",
                  "withdraw, resume and restore preserve choice metadata")
    let edited = try AppFixture(questions: flowQuestions())
    defer { edited.cleanup() }
    edited.model.chooseButton(at: 0)
    edited.model.moveUp()
    edited.model.enterEditing()
    edited.model.editDraft("Different")
    Harness.check(edited.model.choices["q1"] == nil, "a real edit removes the choice")
}

@MainActor
func testSendFailureFromQuestion() throws {
    let fixture = try AppFixture()
    defer { fixture.cleanup() }
    let model = fixture.model
    model.typeText("keep")
    let url = fixture.store.inputURL(fixture.input.sessionID)
    let input = try Data(contentsOf: url)
    try Data("invalid".utf8).write(to: url)
    fixture.keyboard.onSubmit?()
    Harness.check(model.isSubmissionSelected && model.statusIsError
        && model.statusText == InterviewText.commitFailureStatus, "direct send exposes retry on failure")
    try input.write(to: url)
    fixture.keyboard.onEnter?()
    let result = try fixture.result()
    Harness.check(result?.items[0].answerText == "keep", "retry sends the original answer")
}

func testStoppedRecordingRejectsLateAudio() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let url = temp.appendingPathComponent("synthetic.caf")
    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
    buffer.frameLength = 1600
    buffer.floatChannelData![0].update(repeating: 0.1, count: 1600)
    let run = RecordingRun(token: CaptureToken(questionID: "test", recordingID: 1), audioURL: url)
    run.start(pipeline: nil)
    run.handle(buffer: buffer, format: format)
    run.stop()
    run.handle(buffer: buffer, format: format)
    let frames = try AVAudioFile(forReading: url).length
    Harness.check(frames == 1600, "only samples accepted before stop reach the closed file")
    run.discard()
    run.handle(buffer: buffer, format: format)
    Harness.check(!FileManager.default.fileExists(atPath: url.path), "discard removes audio and late buffers stay ignored")
}

func testUncooperativeSpeechDeadline() throws {
    // Simulate an API that does not observe cancellation while awaiting a callback.
    let start = Date()
    let value = runAsync {
        await withTimeoutOrDefault(seconds: 0.05, default: 42) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { continuation.resume(returning: 1) }
            }
        }
    }
    Harness.check(value == 42 && Date().timeIntervalSince(start) < 1.5,
                  "deadline returns without waiting for a stalled callback")
}

@MainActor
func testFailedDeferredCloseKeepsDraft() throws {
    let fixture = try AppFixture(autoListen: true)
    let directory = fixture.store.sessionDirectory(fixture.input.sessionID)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        fixture.cleanup()
    }
    let model = fixture.model
    fixture.recording()
    model.handleSpace()
    var saved: Bool?
    model.closeWithoutSubmitting { saved = $0 }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    fixture.finish("q1", "keep this")
    let holder = fixture.store.appLock(fixture.input.sessionID)
    Harness.check(saved == false && holder.liveHolder() != nil && model.statusIsError
        && model.texts["q1"] == "keep this", "a failed close keeps the interview, lock and answer")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    model.closeWithoutSubmitting()
    let draft = try fixture.draft()
    Harness.check(draft.entries["q1"]?.text == "keep this" && holder.liveHolder() == nil,
                  "retry after disk recovery saves before releasing the lock")
}

@MainActor
func testRecognitionErrorsAndButtonRetry() throws {
    Harness.check(FileFallback.noSpeech(NSError(domain: "kAFAssistantErrorDomain", code: 1110))
        && !FileFallback.noSpeech(NSError(domain: "Other", code: 1110)),
        "only a documented no-speech result counts as silence")
    let fixture = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { fixture.cleanup() }
    fixture.recording()
    fixture.speech.phase = .failed(reason: SpeechFailure.engineError("timeout").message)
    Harness.check(fixture.model.autoListen, "a recognition timeout does not disable auto-listening elsewhere")
    fixture.model.chooseButton(at: 1)
    fixture.model.moveUp()
    Harness.check(fixture.model.stage == .answered && !fixture.model.statusIsError,
                  "a button answer clears the old failure")
}
