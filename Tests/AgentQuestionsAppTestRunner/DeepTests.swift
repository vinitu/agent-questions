import AVFoundation
import AppKit
import Foundation
@testable import AgentQuestionsAppCore
import AgentQuestionsCore

@MainActor
func testPersistentFailedRetakes() throws {
    let silent = try AppFixture(autoListen: true)
    defer { silent.cleanup() }
    silent.recording()
    silent.live("q1", "brief")
    silent.live("q1", "")
    silent.model.requestCommit()
    silent.finish("q1", "")
    let result = try silent.result()
    Harness.check(result == nil && silent.model.reviewRequired.contains("q1"),
                  "a transient empty partial cannot turn previously heard speech into ordinary silence")
    for suffix in ["", "suffix"] {
        let f = try AppFixture(questions: flowQuestions(), autoListenOnButtons: false)
        defer { f.cleanup() }
        let m = f.model
        m.setAnswerText("earlier")
        m.handleSpace()
        f.recording()
        if !suffix.isEmpty { m.typeText(suffix) }
        m.handleEnter()
        f.speech.phase = .failed(reason: SpeechFailure.engineError("timeout").message)
        let draft = try f.draft()
        let expected = suffix.isEmpty ? "earlier" : "earlier suffix"
        Harness.check(draft.entries["q1"]?.needsReview == true && draft.entries["q1"]?.text == expected,
                      "late failure stores review separately from the answer and suffix")
        m.handleSpace()
        f.recording()
        f.finish("q2", "second")
        m.select(row: m.questions.count)
        m.requestCommit()
        let sent = try f.result()
        Harness.check(sent == nil && m.activeIndex == 0 && m.statusIsError && !m.isSubmissionSelected,
                      "starting the next microphone cannot erase a previous failure")
        m.enterEditing()
        m.leaveEditing()
        m.moveDown()
        m.closeWithoutSubmitting()
        let reopened = SessionViewModel(store: f.store, keyboard: FakeKeyboard(),
            makeSpeech: { _, _ in FakeSpeech() }, terminate: {}, resignFocus: {}, autoListen: false)
        reopened.prepare(sessionID: f.input.sessionID)
        reopened.requestCommit()
        Harness.check(reopened.statusIsError && reopened.reviewRequired == ["q1"]
            && reopened.currentTranscript == expected, "reopen, navigation and focus do not acknowledge failure")
        reopened.handleEnter()
        reopened.requestCommit()
        let result = try f.result()
        Harness.check(result?.items.first?.answerText == expected, "explicitly keeping the displayed answer works")
    }
}

@MainActor
func testLiveTakeCloseAndFailure() throws {
    for success in [true, false] {
        let f = try AppFixture(autoListen: true)
        defer { f.cleanup() }
        let m = f.model
        f.recording()
        f.live("q1", "provisional")
        if !success { m.handleSpace() }
        var callbacks = [Bool]()
        let deferred = m.closeWithoutSubmitting { callbacks.append($0) }
        let again = m.closeWithoutSubmitting { callbacks.append($0) }
        Harness.check(deferred && again && !m.canAct && f.speech.stopCount == 1, "window close and quit share a stop")
        if success { f.finish("q1", "saved") }
        else { f.speech.phase = .failed(reason: SpeechFailure.deviceUnavailable.message) }
        let draft = try f.draft()
        let result = try f.result()
        let ready = f.store.appLock(f.input.sessionID).readyHolder()
        Harness.check(callbacks == [success, success] && result == nil, "both close requests get the real outcome")
        if success {
            Harness.check(ready == nil && draft.entries["q1"]?.text == "saved", "live close saves final words")
        } else {
            Harness.check(ready != nil && m.canAct && m.statusIsError && draft.entries["q1"]?.text == nil
                && draft.entries["q1"]?.needsReview == true, "lost take reopens without accepting live text")
        }
    }
}

@MainActor
func testQueuedSpaceAndLiveClick() throws {
    for action in ["start", "space", "escape", "navigate", "type"] {
        let f = try AppFixture(questions: flowQuestions(), autoListenOnButtons: false)
        defer { f.cleanup() }
        let m = f.model
        m.handleSpace()
        f.recording()
        m.handleEnter()
        m.handleSpace()
        Harness.check(m.stage == .transcribing && hintKeys(m).contains("Space Cancel"), "Space is queued")
        switch action {
        case "space": m.handleSpace()
        case "escape": m.handleEscape()
        case "navigate": m.moveUp()
        case "type": m.typeText("e")
        default: break
        }
        f.finish("q1", "first")
        Harness.check(f.speech.startedQuestionIDs == (action == "start" ? ["q1", "q2"] : ["q1"]),
                      "one queued microphone with cancellation by \(action)")
    }
    let f = try AppFixture(autoListen: true)
    defer { f.cleanup() }
    let m = f.model
    f.recording()
    f.live("q1", "live")
    let before = m.editorFocusRequest
    m.enterEditing()
    Harness.check(f.speech.stopCount == 1 && !m.isEditing, "click waits for final speech")
    f.finish("q1", "final")
    Harness.check(m.isEditing && m.editorFocusRequest > before, "mounted editor gets a new focus request")
    m.editDraft("fina pasted")
    let draft = try f.draft()
    Harness.check(draft.entries["q1"]?.text == "fina pasted", "editing the final transcript persists")
}

@MainActor
func testScriptAndPendingCommit() throws {
    let f = try AppFixture(autoListen: true)
    defer { InterviewScriptingRegistry.shared.model = nil; f.cleanup() }
    let m = f.model
    InterviewScriptingRegistry.shared.model = m
    f.recording()
    Harness.check(executeScriptAction { $0.setAnswerText("rejected") } != nil, "script rejects edits of active take")
    m.handleEnter()
    Harness.check(executeScriptAction { $0.setAnswerText("second") } == nil, "script can edit independent question")
    let draft = try f.draft()
    Harness.check(draft.entries["q2"]?.text == "second", "script success corresponds to persisted text")
    m.handleEnter()
    Harness.check(executeScriptAction { $0.setAnswerText("ignored") } != nil, "Send row rejects scripting edits")
    m.requestCommit()
    m.moveUp()
    let command = MoveUpScriptCommand()
    _ = command.performDefaultImplementation()
    Harness.check(m.stage == .sending && m.hints.isEmpty && !m.canAct && m.isSubmissionSelected
        && command.scriptErrorNumber == 1, "pending commit disables actions and hints, including automation")
    f.finish("q1", "first")
    let sent = try f.result()
    Harness.check(sent?.items.map(\.answerText) == ["first", "second"] && f.terminationCounter.count == 1,
                  "single submission includes both edited and delayed answers")
}

@MainActor
func testSendListAndAutosave() throws {
    let questions = (1...200).map { Question(id: "q\($0)", prompt: $0 == 1 ? String(repeating: "a", count: 10000) : "Q") }
    let f = try AppFixture(questions: questions, prepare: false)
    let directory = f.store.sessionDirectory(f.input.sessionID)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        f.cleanup()
    }
    var draft = SessionDraft(sessionID: f.input.sessionID)
    draft.entries["q2"] = DraftEntry(state: .skipped, text: nil, updatedAtUnix: 1)
    try f.store.saveDraft(draft)
    let m = f.model
    m.prepare(sessionID: f.input.sessionID)
    Harness.check(m.currentQuestion?.prompt.count == 10000 && m.openQuestions.count == 199
        && m.openQuestions.last?.offset == 199, "long prompt and entire ordered open list excluding legacy skips")
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    Harness.check(!m.setAnswerText("new"), "unsaved script edit reports failure")
    m.select(row: 200)
    Harness.check(m.stage == .review && m.statusIsError && m.statusText == InterviewText.saveFailureStatus,
                  "Send cannot hide the save warning")
}

@MainActor
func testDigitAndMonitorDelivery() {
    for count in [0, 1, 6] {
        for (index, key) in [18, 19, 20, 21, 23, 22].enumerated() {
            let digit = index + 1
            for code in [key, 83 + index] {
                let action = interviewKeyboardAction(keyCode: code, characters: String(digit),
                    isKeyDown: true, isAutoRepeat: false, isTextEditor: false, isEditing: false,
                    modifiers: KeyModifiers(), buttonCount: count)
                Harness.check(action == (digit <= count ? .digit(digit) : .type(String(digit))),
                              "digit \(digit) with \(count) buttons on key \(code)")
            }
        }
    }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
    let router = KeyboardRouter()
    var hits = 0
    router.onSpace = { hits += 1 }
    func space(_ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
    }
    let plain = space([]), chord = space(.command)
    Harness.check(KeyboardRouter.monitored(plain, router: router, window: window) == nil && hits == 1,
                  "consumed Space is not dispatched again to the first responder")
    Harness.check(KeyboardRouter.monitored(chord, router: router, window: window) === chord
        && KeyboardRouter.monitored(plain, router: nil, window: window) === plain && hits == 1,
                  "system shortcut and absent monitor owner pass events through")
    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
    window.contentView?.addSubview(field)
    Harness.check(window.makeFirstResponder(field), "test editor owns keyboard focus")
    router.isEditing = { true }
    var advances = 0
    router.onEnter = { advances += 1 }
    func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code)!
    }
    Harness.check(KeyboardRouter.monitored(key(36, "\r"), router: router, window: window) == nil
        && advances == 1, "Enter in the editor advances once and does not insert a newline")
    for edit in [key(51, "\u{7f}"), key(9, "v", .command), key(36, "\r", .shift), plain] {
        Harness.check(KeyboardRouter.monitored(edit, router: router, window: window) === edit,
                      "the focused editor owns delete, paste, newline and space")
    }
}

@MainActor
func testCaptureHealthAndDeviceRefresh() {
    let (startup, signal) = AsyncStream<Bool>.makeStream()
    let timedOut = runAsync { await MicCapture.didStart(startup, seconds: 0.03) }
    signal.yield(true)
    signal.finish()
    Harness.check(!timedOut, "driver startup deadline applies even if the driver reports success later")
    let started = AsyncStream<Bool> { $0.yield(true); $0.finish() }
    Harness.check(runAsync { await MicCapture.didStart(started) }, "started driver is accepted")
    let health = CaptureHealth(now: 0)
    Harness.check(!health.hasSamples && !health.stalled(now: 4.99) && health.stalled(now: 5), "no initial buffers")
    health.started(now: 5)
    Harness.check(!health.stalled(now: 6), "time preparing the device does not count as a stalled stream")
    health.received(now: 6)
    Harness.check(health.hasSamples && !health.stalled(now: 10) && health.stalled(now: 11), "stream stalls after PCM")
    let center = NotificationCenter(), session = NSObject(), device = NSObject()
    let calls = VolatileBox()
    var observers: CaptureObservers? = CaptureObservers(session: session, device: device, center: center) {
        calls.text += "x"
    }
    center.post(name: AVCaptureSession.runtimeErrorNotification, object: session)
    center.post(name: AVCaptureSession.wasInterruptedNotification, object: session)
    center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: session)
    center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: device)
    Harness.check(observers != nil && calls.text == "xxx", "only this session and its microphone trigger failure")
    observers = nil
    center.post(name: AVCaptureSession.runtimeErrorNotification, object: session)
    Harness.check(calls.text == "xxx", "release detaches notifications")
    var first = true
    let controller = SpeechCaptureController(store: SessionStore(root: FileManager.default.temporaryDirectory),
        sessionID: UUID(), discover: {
            [SpeechDevice(uid: "a", name: "A", isDefault: first), SpeechDevice(uid: "b", name: "B", isDefault: !first)]
        })
    Harness.check(controller.selectedDeviceUID == "a", "initial system device")
    first = false
    controller.refreshDevices()
    Harness.check(controller.selectedDeviceUID == "b", "new default wins while both devices remain connected")
}

@MainActor
func testCorruptDraftNeverAdvertisesReady() throws {
    let f = try AppFixture(prepare: false)
    defer { f.cleanup() }
    let id = f.input.sessionID
    try Data("invalid".utf8).write(to: f.store.draftURL(id))
    f.model.prepare(sessionID: id)
    let lock = f.store.appLock(id)
    Harness.check(f.model.phase != .interviewing && lock.liveHolder() == nil && lock.readyHolder() == nil,
                  "failure before draft load neither claims readiness nor leaves a lock")
    f.store.removeWaitingSession(id)
    Harness.check(f.store.sessionExists(id), "launch cleanup preserves the broken draft for recovery")
}

@MainActor
func testEditingAcrossFailureAndSubmit() throws {
    let f = try AppFixture(questions: flowQuestions(), autoListen: true)
    defer { f.cleanup() }
    let m = f.model
    f.recording()
    m.typeText("after ")
    f.speech.phase = .failed(reason: SpeechFailure.engineError("timeout").message)
    Harness.check(m.isEditing && m.statusIsError && m.reviewRequired.contains("q1"),
                  "a failed take keeps pending typing in the editor with a warning")
    func route(_ key: Int, _ text: String) -> InterviewKeyboardAction {
        interviewKeyboardAction(keyCode: key, characters: text, isKeyDown: true, isAutoRepeat: false,
            isTextEditor: false, isEditing: f.keyboard.isEditing?() == true,
            modifiers: KeyModifiers(), buttonCount: 2, awaitingEditor: f.keyboard.isAwaitingEditor?() == true)
    }
    Harness.check(route(19, "2") == .type("2") && route(49, " ") == .type(" ")
        && route(51, "\u{7f}") == .erasePending, "keys cannot become shortcuts during editor focus transfer")
    f.keyboard.onType?("2")
    f.keyboard.onType?(" ")
    f.keyboard.onErasePending?()
    Harness.check(m.currentTranscript == "after 2" && m.activeIndex == 0 && m.choices.isEmpty,
                  "the edit does not press a choice, open the mic or withdraw")
    m.leaveEditing()
    m.handleSpace()
    f.recording()
    m.typeText("suffix")
    m.requestCommit()
    f.keyboard.onErasePending?()
    let draft = try f.draft()
    Harness.check(draft.entries["q1"]?.text == "after 2" && draft.entries["q1"]?.pendingText == "suffix", "Backspace cannot change a pending submission")
    f.finish("q1", "final")
    let result = try f.result()
    Harness.check(result?.items[0].answerText == "final suffix", "the submitted suffix is unchanged")
}

@MainActor
func testQueuedRetryRequiresConfirmation() throws {
    let f = try AppFixture(questions: flowQuestions(), autoListenOnButtons: false)
    defer { f.cleanup() }
    let m = f.model
    m.moveDown()
    m.setAnswerText("earlier")
    m.handleSpace()
    f.recording()
    f.speech.phase = .failed(reason: SpeechFailure.engineError("failure").message)
    m.moveUp()
    m.handleSpace()
    f.recording()
    m.handleEnter()
    m.handleSpace()
    Harness.check(m.stage == .transcribing && hintKeys(m).contains("Enter Next"), "retry is queued")
    m.handleEnter()
    f.finish("q1", "first")
    m.requestCommit()
    let result = try f.result()
    let draft = try f.draft()
    Harness.check(result == nil && m.activeIndex == 1 && m.stage == .failed && draft.entries["q2"]?.needsReview == true,
                  "Next on a queued retry cannot accept the failed answer")
}

@MainActor
func testFailedDecisionDoesNotCancelTake() throws {
    for withdraw in [false, true] {
        let f = try AppFixture(questions: flowQuestions(), autoListen: true)
        let path = f.store.sessionDirectory(f.input.sessionID).path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            f.cleanup()
        }
        f.recording()
        f.model.typeText("suffix")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        if withdraw { f.model.toggleWithdraw() } else { f.model.chooseButton(at: 0) }
        Harness.check(f.model.statusIsError && f.speech.cancelCount == 0 && f.model.activeIndex == 0,
                      "failed button or withdrawal leaves the transcription active")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        f.finish("q1", "voice")
        let draft = try f.draft()
        Harness.check(draft.entries["q1"]?.text == "voice suffix" && draft.entries["q1"]?.choiceID == nil,
                      "rollback recovers the transcript and pending text exactly once")
    }
}
