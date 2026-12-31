import AVFoundation
import Foundation
@testable import AgentQuestionsAppCore
import AgentQuestionsCore

@MainActor
func testDelayedMicrophoneDecisions() throws {
    for cancelWithSpace in [true, false] {
        for failure in [SpeechFailure.silent, .engineError("timeout")] {
            let f = try AppFixture(autoListen: true)
            defer { f.cleanup() }
            f.recording()
            f.model.handleEnter()
            f.model.handleSpace()
            if cancelWithSpace { f.model.handleSpace() } else { f.model.handleEscape() }
            f.speech.phase = .failed(reason: failure.message)
            Harness.check(f.speech.startedQuestionIDs == ["q1"] && f.model.stage == .ready,
                          "a late failure must not undo the user's microphone cancellation")
        }
    }
    for failure in [SpeechFailure.engineError("timeout"), .deviceUnavailable, .permissionDenied, .unsupportedFormat] {
        let f = try AppFixture(questions: flowQuestions(), autoListen: false, autoListenOnButtons: false)
        defer { f.cleanup() }
        f.model.handleSpace()
        f.recording()
        f.model.handleEnter()
        f.model.handleSpace()
        f.speech.phase = .failed(reason: failure.message)
        Harness.check(f.model.reviewRequired == ["q1"], "a failed take stays with its own question")
        if case .engineError = failure {
            Harness.check(f.speech.startedQuestionIDs == ["q1", "q2"], "manual request on a button row survives")
        } else {
            Harness.check(f.speech.startedQuestionIDs == ["q1"] && f.model.statusText == failure.message,
                          "unavailable device explains why the next take was cancelled")
        }
    }
}

@MainActor
func testInterruptedDraftRecovery() throws {
    for suffix in ["", "suffix"] {
        let f = try AppFixture()
        defer { f.cleanup() }
        let m = f.model
        _ = m.setAnswerText("earlier")
        m.handleSpace()
        f.recording()
        f.live("q1", "replacement")
        if !suffix.isEmpty { m.typeText(suffix) }
        let snapshot = try f.draft()
        let item = snapshot.entries["q1"]
        Harness.check(item?.takeInProgress == true && item?.text == "earlier"
                      && (item?.pendingText ?? "") == suffix, "separate pending text from accepted answer")
        // Recreate the last on-disk snapshot after releasing the original lock.
        m.closeWithoutSubmitting()
        f.finish("q1", "finished")
        let finished = try f.draft()
        Harness.check(finished.entries["q1"]?.takeInProgress == nil, "successful finalization clears marker")
        try f.store.saveDraft(snapshot)
        let reopened = SessionViewModel(store: f.store, keyboard: FakeKeyboard(),
            makeSpeech: { _, _ in FakeSpeech() }, terminate: {}, resignFocus: {}, autoListen: true)
        defer { reopened.closeWithoutSubmitting() }
        reopened.prepare(sessionID: f.input.sessionID)
        reopened.requestCommit()
        let result = try f.result()
        Harness.check(result == nil && reopened.stage == .failed && reopened.reviewRequired == ["q1"],
                      "an interrupted take requires review on reopening")
        Harness.check(reopened.currentTranscript == (suffix.isEmpty ? "earlier" : "earlier suffix"),
                      "all typed text remains available for review")
        reopened.handleEnter()
        reopened.handleEscape()
        reopened.requestCommit()
        let accepted = try f.result()
        Harness.check(accepted?.items[0].answerText == reopened.texts["q1"], "explicit review permits delivery")
    }
}

@MainActor
func testDraftOrigin() throws {
    for mutation in ["prompt", "source", "buttons", "remove", "orphan", "legacy"] {
        let f = try AppFixture(prepare: false)
        defer { f.cleanup() }
        let id = f.input.sessionID
        var draft = SessionDraft(sessionID: id)
        draft.entries["q1"] = DraftEntry(state: .answered, text: "saved", updatedAtUnix: 1)
        if mutation == "orphan" { draft.entries["unknown"] = draft.entries["q1"] }
        try f.store.saveDraft(draft)
        var input = f.input
        switch mutation {
        case "prompt": input.questions[0].prompt = "Changed"
        case "source": input.questions[0].sourceRef = "other"
        case "buttons": input.questions[0].choices = nil
        case "remove": input.questions.removeLast()
        case "legacy":
            var record = try f.store.loadRecord(id)
            record.inputDigest = nil
            try f.store.updateRecord(record)
        default: break
        }
        try AtomicFile.writeJSON(input, to: f.store.inputURL(id))
        f.model.prepare(sessionID: id)
        let stored = try f.draft()
        if mutation == "legacy" {
            let record = try f.store.loadRecord(id)
            Harness.check(f.model.reviewRequired == ["q1"] && record.inputDigest != nil
                          && stored.entries["q1"]?.needsReview == true, "migrate unbound drafts into review")
        } else {
            if case .failed = f.model.phase { Harness.check(true, "incompatible draft rejected") }
            else { Harness.check(false, "unexpectedly accepted change to \(mutation)") }
            Harness.check(stored == draft, "rejected source leaves every entry intact")
        }
    }
}

@MainActor
func testRetakeControls() throws {
    let f = try AppFixture()
    defer { f.cleanup() }
    let m = f.model
    _ = m.setAnswerText("First")
    Harness.check(m.heardButtonIndex == 0, "previous answer matches the first button")
    m.handleSpace()
    Harness.check(m.stage == .starting && !m.isListeningOnCurrent && !m.isListening(on: m.questions[0])
                  && m.heardButtonIndex == nil, "startup does not advertise an active recording or stale choice")
    m.handleEscape()
    Harness.check(f.speech.cancelCount == 1 && m.heardButtonIndex == 0, "Escape cancels startup")
    m.handleSpace()
    m.moveDown()
    m.moveUp()
    Harness.check(m.reviewRequired.isEmpty && m.currentTranscript == "First",
                  "intentional navigation during startup keeps the original decision")
    m.handleSpace()
    m.requestCommit()
    Harness.check(m.phase == .interviewing && m.reviewRequired == ["q1"], "confirm a cancelled replacement")
    m.handleSpace()
    f.recording()
    Harness.check(m.isListeningOnCurrent, "recording is visible after startup")
    m.typeText("suffix")
    Harness.check(m.heardButtonIndex == nil && f.keyboard.isAwaitingEditor?() == true,
                  "transcription does not restore the old button")
    m.handleEscape()
    f.keyboard.onErasePending?()
    Harness.check(f.keyboard.isAwaitingEditor?() == false, "Escape releases pending keyboard routing")
    f.finish("q1", "new")
    Harness.check(m.currentTranscript == "new suffix" && !m.isEditing, "preserve suffix without reopening")
    let repeated = interviewKeyboardAction(keyCode: 0, characters: "a", isKeyDown: true,
        isAutoRepeat: true, isTextEditor: false, isEditing: false, modifiers: KeyModifiers())
    Harness.check(repeated == .consume, "repeat outside the editor must not start another edit")
}

@MainActor
func testRejectedScriptRollback() throws {
    let f = try AppFixture()
    let dir = f.store.sessionDirectory(f.input.sessionID)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        InterviewScriptingRegistry.shared.model = nil
        f.cleanup()
    }
    let m = f.model
    InterviewScriptingRegistry.shared.model = m
    _ = m.setAnswerText("earlier")
    m.handleSpace()
    f.recording()
    f.speech.phase = .failed(reason: SpeechFailure.engineError("timeout").message)
    Harness.check(!m.setAnswerText("earlier") && m.reviewRequired == ["q1"], "no-op cannot waive review")
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    let command = TypeAnswerScriptCommand()
    command.directParameter = "rejected"
    _ = command.performDefaultImplementation()
    Harness.check(command.scriptErrorNumber != 0 && m.currentTranscript == "earlier"
                  && m.reviewRequired == ["q1"], "failed script rolls back text and review")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    m.select(row: m.questions.count)
    let next = NextQuestionScriptCommand()
    _ = next.performDefaultImplementation()
    Harness.check(next.scriptErrorNumber != 0 && m.stage == .failed, "a blocked send reports a script error")
    m.handleEnter()
    m.requestCommit()
    let result = try f.result()
    Harness.check(result?.items.first?.answerText == "earlier", "a rejected edit is never sent")
}

private func sample(_ rate: Double = 16_000) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
    buffer.frameLength = 1024
    buffer.floatChannelData![0].update(repeating: 0.1, count: 1024)
    return buffer
}

func testCaptureIntegrity() throws {
    let health = CaptureHealth(now: 0)
    Harness.check(health.failure(stopping: false, now: 0.01) == nil, "startup grace period")
    Harness.check(health.failure(stopping: true, now: 0.01)?.message == SpeechFailure.silent.message,
                  "quick stop before first buffer is silence")
    Harness.check(health.failure(stopping: true, now: 0.5)?.message == SpeechFailure.deviceUnavailable.message,
                  "missing audio beyond the initial grace period requires review")
    Harness.check(health.failure(stopping: true, now: 5)?.message == SpeechFailure.deviceUnavailable.message,
                  "no samples after timeout means device failure")

    typealias Summary = DictationPipeline.ResultSummary
    Harness.check(RecordingRun.shouldRetry(Summary(), completeFile: true)
                  && RecordingRun.shouldRetry(nil, completeFile: true), "retry even a quiet word with no partial")
    Harness.check(!RecordingRun.shouldRetry(Summary(), completeFile: false)
                  && !RecordingRun.shouldRetry(Summary(text: "ok"), completeFile: true),
                  "do not retry a partial file or replace valid primary text")
    for heard in [false, true] {
        for fallback: String? in [nil, "", "recovered"] {
            let outcome = RecordingRun.resolve(primary: Summary(), fallback: fallback,
                                               heardSpeech: heard, fileFailed: false)
            Harness.check(outcome.failed == (heard && (fallback ?? "").isEmpty)
                          && outcome.text == (fallback ?? ""), "silence and speech loss are distinct")
        }
    }
    Harness.check(RecordingRun.resolve(primary: Summary(failed: true), fallback: nil,
                                       heardSpeech: false, fileFailed: false).failed, "both recognizers failed")
    Harness.check(RecordingRun.resolve(primary: Summary(volatileCount: 1), fallback: nil,
                                       heardSpeech: false, fileFailed: false).failed, "earlier partial was lost")

    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let token = CaptureToken(questionID: "q", recordingID: 1)
    let pcm = sample()
    let different = sample(48_000)
    let run = RecordingRun(token: token, audioURL: dir.appendingPathComponent("format.caf"))
    run.start(pipeline: nil)
    run.handle(buffer: pcm, format: pcm.format)
    run.handle(buffer: different, format: different.format)
    run.stop()
    Harness.check(run.health.failure(stopping: true)?.message == SpeechFailure.unsupportedFormat.message,
                  "format switch fails before a truncated result can be accepted")
    let converter = AVAudioConverter(from: pcm.format, to: different.format)!
    Harness.check(AudioConverters.convert(buffer: different, format: different.format,
                                          to: different.format, using: converter) == nil,
                  "a converter cannot be reused for a different source")

    var writes = 0
    let broken = RecordingRun(token: token, audioURL: dir.appendingPathComponent("partial.caf")) { file, buffer in
        writes += 1
        if writes == 3 { throw CocoaError(.fileWriteOutOfSpace) }
        try file.write(from: buffer)
    }
    broken.start(pipeline: nil)
    for _ in 0..<4 { broken.handle(buffer: pcm, format: pcm.format) }
    broken.stop()
    Harness.check(broken.fileFailed && writes == 3, "stop writing after the first failed buffer")
    let failed = RecordingRun.resolve(primary: nil, fallback: "prefix", heardSpeech: true, fileFailed: broken.fileFailed)
    let ok = RecordingRun.resolve(primary: Summary(text: "complete"), fallback: "prefix",
                                  heardSpeech: true, fileFailed: broken.fileFailed)
    Harness.check(failed.failed && failed.text.isEmpty, "partial CAF cannot supply a final answer")
    Harness.check(!ok.failed && ok.text == "complete", "streaming recognition still succeeds")
    let missing = RecordingRun(token: token, audioURL: dir.appendingPathComponent("missing/audio.caf"))
    missing.start(pipeline: nil)
    missing.handle(buffer: pcm, format: pcm.format)
    missing.stop()
    Harness.check(missing.fileFailed && missing.preserveForReview() == nil, "failure opening file is tracked")
}

@MainActor
func testAudioRecovery() throws {
    let f = try AppFixture(autoListen: true)
    defer { f.cleanup() }
    let dir = f.store.sessionDirectory(f.input.sessionID).appendingPathComponent("audio")
    try AtomicFile.ensureDirectory(dir)
    let url = dir.appendingPathComponent(UUID().uuidString + ".caf")
    let token = CaptureToken(questionID: "q1", recordingID: 1)
    let pcm = sample()
    let run = RecordingRun(token: token, audioURL: url)
    run.start(pipeline: nil)
    run.handle(buffer: pcm, format: pcm.format)
    f.recording()
    f.speech.recoveryAudioFile = run.preserveForReview()
    f.speech.phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
    let saved = try f.draft()
    let file = try AVAudioFile(forReading: url)
    Harness.check(file.length == 1024 && saved.entries["q1"]?.audioFile == url.lastPathComponent,
                  "device loss leaves readable local audio associated with its question")
    f.model.requestCommit()
    Harness.check(f.model.reviewRequired == ["q1"] && f.model.currentTranscript.isEmpty,
                  "do not accept interrupted audio automatically")
    let next = dir.appendingPathComponent(UUID().uuidString + ".caf")
    try FileManager.default.copyItem(at: url, to: next)
    f.model.handleSpace()
    f.recording()
    f.speech.recoveryAudioFile = next.lastPathComponent
    f.speech.phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
    let replaced = try f.draft()
    Harness.check(replaced.entries["q1"]?.audioFile == next.lastPathComponent
                  && !FileManager.default.fileExists(atPath: url.path)
                  && FileManager.default.fileExists(atPath: next.path), "replace recovery audio after saving the retry")
    f.model.handleEnter()
    let confirmed = try f.draft()
    Harness.check(!FileManager.default.fileExists(atPath: next.path) && confirmed.entries["q1"]?.audioFile == nil,
                  "confirmation releases recovery audio")
    let dropped = RecordingRun(token: token, audioURL: url)
    dropped.start(pipeline: nil)
    dropped.handle(buffer: pcm, format: pcm.format)
    dropped.discard()
    Harness.check(!FileManager.default.fileExists(atPath: url.path), "discard removes the take")
    try f.addAudio()
    f.model.requestCommit()
    Harness.check(!FileManager.default.fileExists(atPath: dir.path), "submission clears session audio")
}
