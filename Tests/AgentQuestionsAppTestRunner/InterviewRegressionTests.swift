import AVFoundation
import Foundation
@testable import AgentQuestionsAppCore
import AgentQuestionsCore

@MainActor
private func reopen(_ f: AppFixture) -> SessionViewModel {
    let model = SessionViewModel(store: f.store, keyboard: FakeKeyboard(), makeSpeech: { _, _ in FakeSpeech() },
                                 terminate: {}, resignFocus: {}, autoListen: false)
    model.prepare(sessionID: f.input.sessionID)
    return model
}

@MainActor
func testQueuedRetakeAndPause() throws {
    let f = try AppFixture()
    defer { f.cleanup() }
    let m = f.model
    m.moveDown()
    m.setAnswerText("old")
    m.moveUp()
    m.handleSpace()
    f.recording()
    m.handleEnter()
    m.handleSpace()
    m.requestCommit()
    f.finish("q1", "first")
    let result = try f.result()
    let draft = try f.draft()
    Harness.check(result == nil && m.reviewRequired == ["q2"], "send cannot silently cancel a queued replacement")
    Harness.check(draft.entries["q2"]?.needsReview == true && m.currentTranscript == "old",
                  "the old answer waits for confirmation on disk and in the window")
    m.handleSpace()
    f.recording()
    f.speech.phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
    Harness.check(m.statusText == "Recording failed.", "a failed replacement supersedes a decision review")
    m.handleEnter()
    m.requestCommit()
    let sent = try f.result()
    Harness.check(sent?.items.last?.answerText == "old", "explicitly keeping the old answer permits submission")

    let g = try AppFixture()
    defer { g.cleanup() }
    g.model.setAnswerText("saved")
    g.model.handleSpace()
    g.recording()
    g.live("q1", "replacement")
    g.model.handleSpace()
    g.model.handleEscape()
    g.finish("q1", "late")
    Harness.check(g.speech.cancelCount == 1 && g.model.currentTranscript == "saved",
                  "Escape after pausing rejects even a late final transcript")
    g.model.handleSpace()
    g.recording()
    g.model.handleSpace()
    g.finish("q1", "")
    Harness.check(!hintKeys(g.model).contains("Enter Skip") && hintKeys(g.model).contains("Enter Next"),
                  "a silent replacement offers Next when the old text remains")
    g.model.handleEnter()
    Harness.check(g.model.texts["q1"] == "saved", "Next kept the answer")
}

@MainActor
func testPendingKeysAcrossQuestions() throws {
    let f = try AppFixture(questions: flowQuestions())
    defer { f.cleanup() }
    let m = f.model
    m.handleSpace()
    f.recording()
    m.typeText("suffix")
    m.handleEscape()
    m.handleEscape()
    Harness.check(f.speech.cancelCount == 0, "repeated Escape cannot discard speech after dismissing typing")
    m.moveDown()
    m.typeText("B")
    m.handleEnter()
    m.select(row: 0)
    Harness.check(f.keyboard.isAwaitingEditor?() == false, "editing B did not undo Escape on A")
    f.finish("q1", "spoken")
    Harness.check(!m.isEditing && m.currentTranscript == "spoken suffix" && m.texts["q2"] == "B",
                  "the suffix stays on A without reopening its editor")

    func action(_ key: Int, _ text: String, _ modifiers: KeyModifiers,
                awaiting: Bool = true, focused: Bool = false) -> InterviewKeyboardAction {
        interviewKeyboardAction(keyCode: key, characters: text, isKeyDown: true, isAutoRepeat: false,
                                isTextEditor: focused, isEditing: !awaiting, modifiers: modifiers,
                                awaitingEditor: awaiting)
    }
    for waiting in [true, false] {
        let repeated = interviewKeyboardAction(keyCode: 53, characters: nil, isKeyDown: true,
            isAutoRepeat: true, isTextEditor: false, isEditing: false, modifiers: .init(), awaitingEditor: waiting)
        Harness.check(repeated == .consume, "Escape auto-repeat cannot drop a pending take")
        Harness.check(action(36, "\r", .init(shift: true), awaiting: waiting) == .type("\n"), "buffer newlines")
        Harness.check(action(27, "—", .init(option: true, shift: true), awaiting: waiting) == .type("—"),
                      "buffer printable Option characters")
        Harness.check(action(9, "v", .init(command: true), awaiting: waiting) == .paste, "buffer paste")
    }
    Harness.check(action(9, "v", .init(command: true), awaiting: false, focused: true) == .forward,
                  "native paste once the editor has focus")
}

@MainActor
func testReviewingWithdrawals() throws {
    let f = try AppFixture(questions: flowQuestions())
    defer { f.cleanup() }
    f.model.setAnswerText("remembered")
    f.model.toggleWithdraw()
    f.model.moveUp()
    Harness.check(f.model.currentTranscript.isEmpty, "withdrawn answers stay hidden")
    f.model.toggleWithdraw()
    Harness.check(f.model.texts["q1"] == "remembered", "restore still has the old text")

    let g = try AppFixture(questions: flowQuestions(), prepare: false)
    defer { g.cleanup() }
    let id = g.input.sessionID
    var record = try g.store.loadRecord(id)
    record.inputDigest = nil
    try g.store.updateRecord(record)
    try g.store.saveDraft(SessionDraft(sessionID: id, entries: [
        "q1": DraftEntry(state: .withdrawn, text: "hidden", updatedAtUnix: 1),
        "q2": DraftEntry(state: .skipped, text: nil, updatedAtUnix: 1)
    ]))
    let launch = UUID()
    g.model.prepare(sessionID: id, attachmentID: launch)
    g.model.closeWithoutSubmitting()
    let closed = try g.store.loadRecord(id)
    Harness.check(closed.attachmentID == launch, "a quick close keeps the matching launch acknowledgement")
    let resumed = reopen(g)
    defer { resumed.closeWithoutSubmitting() }
    Harness.check(hintKeys(resumed).first == "Enter Keep withdrawn" && resumed.currentTranscript.isEmpty,
                  "legacy review describes a withdrawal across a second launch")
    resumed.handleEnter()
    Harness.check(hintKeys(resumed).first == "Enter Keep skipped", "legacy review describes a skip")
    resumed.handleEnter()
    resumed.requestCommit()
    let sent = try g.result()
    Harness.check(sent?.items.first?.answerState == .withdrawn && sent?.items.first?.answerText == nil,
                  "a reviewed withdrawal has no outbound text")
}

@MainActor
func testDraftAndWriterLoss() throws {
    let f = try AppFixture()
    defer { f.cleanup() }
    f.model.setAnswerText("previous")
    f.model.handleSpace()
    f.recording()
    f.speech.phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
    f.model.closeWithoutSubmitting()
    try FileManager.default.removeItem(at: f.store.draftURL(f.input.sessionID))
    let broken = reopen(f)
    defer { broken.closeWithoutSubmitting() }
    broken.requestCommit()
    let result = try f.result()
    if case .failed = broken.phase { Harness.check(result == nil, "missing draft blocks sending") }
    else { Harness.check(false, "missing draft was accepted") }

    let g = try AppFixture()
    defer { g.cleanup() }
    g.model.typeText("unsaved local text")
    let guardFile = g.store.sessionDirectory(g.input.sessionID).appendingPathComponent("app.lock.guard")
    try FileManager.default.moveItem(at: guardFile, to: g.temp.appendingPathComponent("old.guard"))
    let current = reopen(g)
    defer { current.closeWithoutSubmitting() }
    current.select(row: 0)
    Harness.check(current.setAnswerText("second"), "the new owner updates the same question")
    g.model.editDraft("latest local text")
    Harness.check(g.model.writerLost && g.model.unsavedAnswers.contains("latest local text"),
                  "a displaced writer keeps local edits available for copying")
    Harness.check(!g.model.setAnswerText("stale"), "displaced writer rejects edits")
    g.model.requestCommit()
    let saved = try g.draft()
    let stale = try g.result()
    Harness.check(saved.entries["q1"]?.text == "second" && stale == nil, "stale writer cannot save or submit")
    current.requestCommit()
    let sent = try g.result()
    Harness.check(sent?.items.first?.answerText == "second", "current holder can still commit")

    let h = try AppFixture()
    defer { h.cleanup() }
    h.model.setAnswerText("before loss")
    let marker = h.store.sessionDirectory(h.input.sessionID).appendingPathComponent("app.lock")
    try FileManager.default.removeItem(at: marker)
    h.model.requestCommit()
    let blocked = try h.result()
    Harness.check(h.model.writerLost && blocked == nil, "commit checks ownership without requiring another edit")
}

@MainActor
func testHiddenInterview() throws {
    let f = try AppFixture(prepare: false, autoListen: true)
    defer { f.cleanup() }
    let m = f.model
    m.prepare(sessionID: f.input.sessionID, visible: false)
    m.handleSpace()
    Harness.check(f.speech.startedQuestionIDs.isEmpty, "no automatic or manual start while hidden")
    m.setWindowVisible(true)
    m.setWindowVisible(false)
    Harness.check(f.speech.cancelCount == 1, "hiding interrupts startup")
    m.setWindowVisible(true)
    Harness.check(f.speech.startedQuestionIDs == ["q1"], "showing a paused interview does not restart capture")
    m.handleSpace()
    f.recording()
    m.setWindowVisible(false)
    m.setWindowVisible(false)
    Harness.check(f.speech.stopCount == 1, "hiding stops a live take once")
    f.finish("q1", "saved")
    m.moveDown()
    Harness.check(m.texts["q1"] == "saved" && !f.speech.startedQuestionIDs.contains("q2"),
                  "hidden transcription completes without another microphone")

    let g = try AppFixture()
    defer { g.cleanup() }
    g.model.handleSpace()
    g.recording()
    g.model.handleEnter()
    g.model.handleSpace()
    g.model.setWindowVisible(false)
    g.finish("q1", "first")
    g.model.setWindowVisible(true)
    Harness.check(g.speech.startedQuestionIDs == ["q1"], "hidden window cancels a queued microphone")
}

@MainActor
private func makeTake(_ f: AppFixture) throws -> URL {
    f.model.handleSpace()
    let draft = try f.draft()
    guard let file = draft.entries["q1"]?.activeAudioFile else { throw CocoaError(.fileNoSuchFile) }
    let dir = f.store.sessionDirectory(f.input.sessionID).appendingPathComponent("audio")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(file)
    let pcm = sample()
    try AVAudioFile(forWriting: url, settings: pcm.format.settings).write(from: pcm)
    return url
}

@MainActor
func testAudioRecoveryAndDisposal() throws {
    let f = try AppFixture()
    defer { f.cleanup() }
    let file = try makeTake(f)
    f.speech.recoveryAudioFile = file.lastPathComponent
    f.speech.phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
    let failed = try f.draft()
    Harness.check(failed.entries["q1"]?.audioFile == file.lastPathComponent && f.model.reviewRequired == ["q1"],
                  "audio received before a startup failure stays available for review")
    Harness.check(FileManager.default.fileExists(atPath: file.path), "failed audio was retained")
    f.model.handleEnter()
    Harness.check(!FileManager.default.fileExists(atPath: file.path), "resolving the review releases the file")

    let g = try AppFixture()
    defer { g.cleanup() }
    let interrupted = try makeTake(g)
    let snapshot = try g.draft()
    g.model.closeWithoutSubmitting()
    try g.store.saveDraft(snapshot)
    let resumed = reopen(g)
    defer { resumed.closeWithoutSubmitting() }
    Harness.check(resumed.reviewRequired == ["q1"], "interrupted take requires review")
    resumed.moveDown()
    resumed.setAnswerText("another")
    resumed.closeWithoutSubmitting()
    let recovered = try g.draft()
    Harness.check(recovered.entries["q1"]?.audioFile == interrupted.lastPathComponent,
                  "reopening reconnects a nonempty CAF to the recorded question")

    let retry = try AppFixture()
    let folder = retry.store.sessionDirectory(retry.input.sessionID)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        retry.cleanup()
    }
    let pending = try makeTake(retry)
    retry.recording()
    retry.model.handleSpace()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    retry.finish("q1", "saved later")
    Harness.check(FileManager.default.fileExists(atPath: pending.path), "failed autosave retains the CAF")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    retry.model.closeWithoutSubmitting()
    let persisted = try retry.draft()
    Harness.check(persisted.entries["q1"]?.text == "saved later" && !FileManager.default.fileExists(atPath: pending.path),
                  "delete the CAF only after the save succeeds")

    for text in ["done", ""] {
        let h = try AppFixture()
        defer { h.cleanup() }
        let take = try makeTake(h)
        h.recording()
        h.model.handleSpace()
        h.finish("q1", text)
        let saved = try h.draft()
        Harness.check(saved.entries["q1"]?.activeAudioFile == nil && !FileManager.default.fileExists(atPath: take.path),
                      "successful and silent files disappear before submission")
    }
}

func testCaptureHealthAndBuffering() {
    let health = CaptureHealth()
    let device = NSObject()
    let center = NotificationCenter()
    let observers = CaptureObservers(session: NSObject(), device: device, center: center) { health.disconnect() }
    health.received()
    withExtendedLifetime(observers) {
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: device)
        Harness.check(health.failure(stopping: true)?.message == SpeechFailure.deviceUnavailable.message,
                      "stop sees a disconnect before the main queue processes the callback")
    }
    let late = CaptureHealth()
    late.received()
    Harness.check(late.failure(stopping: true) == nil, "normal stop before notification")
    late.disconnect()
    Harness.check(late.signalledFailure?.message == SpeechFailure.deviceUnavailable.message,
                  "disconnect is still detected at transcript delivery")
    Harness.check(CaptureHealth().signalledFailure == nil, "device failure is scoped to the previous run")
    let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                               channels: 1, interleaved: false)!
    for n: UInt32 in [1, 2, 4, 8] {
        let stream = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4 * n,
            mFramesPerPacket: 1, mBytesPerFrame: 4 * n, mChannelsPerFrame: n, mBitsPerChannel: 32, mReserved: 0)
        let format = MicCapture.pcmFormat(stream)
        Harness.check(format?.channelCount == n, "construct PCM for \(n) channels")
        guard let format else { continue }
        for channel in 0..<Int(n) {
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!
            input.frameLength = 2048
            let data = input.floatChannelData![0]
            data.update(repeating: 0, count: 2048 * Int(n))
            for frame in 0..<2048 { data[frame * Int(n) + channel] = 0.4 }
            guard let mono = AudioConverters.mono(input),
                  let converter = AVAudioConverter(from: mono.format, to: target),
                  let output = AudioConverters.convert(buffer: mono, format: mono.format,
                                                       to: target, using: converter)?.first else {
                Harness.check(false, "cannot convert multichannel input")
                continue
            }
            Harness.check(output.frameLength > 100 && output.int16ChannelData![0][100] > 1_000,
                          "speech on channel \(channel + 1) of \(n) survives conversion to mono")
        }
    }
    for kind: AVAudioCommonFormat in [.pcmFormatInt16, .pcmFormatInt32] {
        let planar = AVAudioFormat(commonFormat: kind, sampleRate: 48_000, channels: 2, interleaved: false)!
        let input = AVAudioPCMBuffer(pcmFormat: planar, frameCapacity: 32)!
        input.frameLength = 32
        for channel in 0..<2 {
            input.int16ChannelData?[channel].update(repeating: 16_384, count: 32)
            input.int32ChannelData?[channel].update(repeating: 1_073_741_824, count: 32)
        }
        let mono = AudioConverters.mono(input)
        withExtendedLifetime(mono) {
            Harness.check(mono?.floatChannelData?[0][20] == 0.5,
                          "planar signed PCM is scaled to normalized samples")
        }
    }
    let queue = AnalyzerQueue(capacity: 1)
    Harness.check(!AnalyzerQueue().feed(sample()), "unexpected sample format fails without trapping")
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                               channels: 1, interleaved: false)!
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32)!
    pcm.frameLength = 32
    pcm.int16ChannelData![0].update(repeating: 0, count: 32)
    Harness.check(queue.feed(pcm), "first buffer queued")
    Harness.check(!queue.feed(pcm) && !queue.feed(pcm), "overflow terminates the stream")
    Harness.check(RecordingRun.shouldRetry(nil, completeFile: true), "retry the complete file after overflow")
    let fallback = RecordingRun.resolve(primary: nil, fallback: "whole", heardSpeech: true, fileFailed: false)
    let lost = RecordingRun.resolve(primary: nil, fallback: "", heardSpeech: true, fileFailed: false)
    Harness.check(fallback.text == "whole" && !fallback.failed && lost.failed, "only a complete retry is usable")
}

@MainActor
func testStoredResultIntegrity() throws {
    let f = try AppFixture()
    defer { f.cleanup() }
    f.model.setAnswerText("approved")
    f.model.requestCommit()
    let id = f.input.sessionID
    let record = try f.store.loadRecord(id)
    guard var result = try f.result() else { throw CocoaError(.fileNoSuchFile) }
    _ = try f.store.exportResult(of: record, to: URL(fileURLWithPath: record.outputPath))
    Harness.check(record.resultDigest != nil && f.store.outputReady(record), "committed result is pinned")
    result.items[0].answerText = "modified"
    try AtomicFile.writeJSON(result, to: f.store.resultURL(id))
    let copy = f.temp.appendingPathComponent("copy.json")
    do {
        _ = try f.store.exportResult(of: record, to: copy)
        Harness.check(false, "refuse a changed stored result")
    } catch {
        Harness.check(!FileManager.default.fileExists(atPath: copy.path) && !f.store.outputReady(record),
                      "a changed answer cannot be exported or reported delivered")
    }
}

@MainActor
func testStatusReaderContention() throws {
    let f = try AppFixture(prepare: false)
    defer { f.cleanup() }
    let id = f.input.sessionID
    let path = f.store.sessionDirectory(id).appendingPathComponent("app.lock.guard").path
    let fd = open(path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0, flock(fd, LOCK_SH) == 0 else { throw CocoaError(.fileReadUnknown) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.015) { close(fd) }
    let writer = f.store.appLock(id)
    try writer.acquire()
    defer { writer.releaseIfMine() }
    try writer.checkOwnership()
    Harness.check(writer.liveHolder() != nil, "a status reader cannot cause a false writer conflict")
}
