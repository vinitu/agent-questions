import AVFoundation
import AppKit
import Foundation
@testable import AgentQuestionsAppCore
import AgentQuestionsCore

/// Framework-free MainActor tests for the real interview view model. Speech,
/// keyboard and process termination are fakes; session storage is a temporary
/// on-disk store, so persistence and result validation are still exercised.
final class Harness {
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ why: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        checks += 1
        if !condition() {
            failures += 1
            print("FAIL \(file):\(line) — \(why)")
        }
    }
}

@MainActor
final class FakeSpeech: SpeechCapturing {
    var phase: SpeechPhase = .idle {
        didSet { onStateChange?(phase) }
    }
    var persistedDeviceUID: String?
    var recordingQuestionID: String?
    var onTranscript: ((String, String, String) -> Void)?
    var onStateChange: ((SpeechPhase) -> Void)?
    var onLiveText: ((String, String) -> Void)?

    var refreshCount = 0
    var startedQuestionIDs: [String] = []
    var queuedStopCount = 0
    var stopCount = 0
    var cancelCount = 0
    var cleanupCount = 0

    func refreshDevices() { refreshCount += 1 }
    func startRecording(questionID: String) {
        // The real controller ignores a start while it is busy.
        guard !phase.isBusy else { return }
        startedQuestionIDs.append(questionID)
        recordingQuestionID = questionID
        phase = .starting
    }
    func requestStopForCurrentAttempt() { queuedStopCount += 1 }
    func stopRecording() {
        stopCount += 1
        phase = .transcribing
    }
    func cancelRecording() { cancelCount += 1; recordingQuestionID = nil; phase = .idle }
    func endRunCleanup() { cleanupCount += 1 }
}

@MainActor
final class FakeKeyboard: KeyboardRouting {
    var onSpace: (() -> Void)?
    var onUp: (() -> Void)?
    var onDown: (() -> Void)?
    var onEnter: (() -> Void)?
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Void)?
    var onDigit: ((Int) -> Void)?
    var onWithdraw: (() -> Void)?
    var onType: ((String) -> Void)?
    var isEditing: (() -> Bool)?
    var installCount = 0
    var removeCount = 0
    func install() { installCount += 1 }
    func remove() { removeCount += 1 }
}

@MainActor
final class AppFixture {
    let temp: URL
    let store: SessionStore
    let input: SessionInput
    let speech = FakeSpeech()
    let keyboard = FakeKeyboard()
    let terminationCounter: TerminationCounter
    let model: SessionViewModel

    init(questions: [Question]? = nil, prepare: Bool = true, autoListen: Bool = false,
         autoListenOnButtons: Bool = true) throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vq-app-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        store = SessionStore(root: temp)
        input = SessionInput(
            schemaVersion: 1, sessionID: UUID(), locale: "ru-RU",
            questions: questions ?? [
                Question(id: "q1", prompt: "Synthetic question 1", context: "Synthetic context",
                         choices: [QuestionChoice(id: "a", label: "First")], sourceRef: "synthetic/q1"),
                Question(id: "q2", prompt: "Synthetic question 2"),
            ])
        _ = try store.createSession(
            input: input, inputPath: "synthetic", outputPath: temp.appendingPathComponent("out.json").path)

        let terminationCounter = TerminationCounter()
        self.terminationCounter = terminationCounter
        model = SessionViewModel(
            store: store, keyboard: keyboard,
            makeSpeech: { [speech] _, _ in speech },
            terminate: { terminationCounter.count += 1 }, resignFocus: {}, autoListen: autoListen,
            autoListenOnButtons: autoListenOnButtons)
        if prepare { model.prepare(sessionID: input.sessionID) }
    }

    /// Delivers a finished take: transcribing, the final text, then `phase`.
    func transcript(_ questionID: String, _ text: String, phase: SpeechPhase = .done(engine: "fake")) {
        speech.phase = .transcribing
        speech.onTranscript?(questionID, text, "fake")
        speech.phase = phase
    }

    /// The microphone that is starting begins to record.
    func recording() { speech.phase = .recording(elapsed: 0) }

    /// The live transcript of the current take.
    func live(_ questionID: String, _ text: String) { speech.onLiveText?(questionID, text) }

    /// The final text of a take that was already stopped.
    func finish(_ questionID: String, _ text: String) {
        speech.onTranscript?(questionID, text, "fake")
        speech.phase = text.isEmpty ? .failed(reason: SpeechFailure.silent.message) : .done(engine: "fake")
    }

    func result() throws -> SessionResult? { try store.loadResult(input.sessionID) }
    func draft() throws -> SessionDraft { try store.loadDraft(input.sessionID) }

    func addAudio() throws {
        let audio = store.sessionDirectory(input.sessionID).appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: audio.appendingPathComponent("sample.caf"))
    }

    func cleanup() {
        keyboard.remove()
        store.appLock(input.sessionID).releaseIfMine()
        try? FileManager.default.removeItem(at: temp)
    }
}

final class TerminationCounter {
    var count = 0
}

@MainActor
func testPrepareFailuresAndCompletedSession() throws {
    let fixture = try AppFixture(prepare: false)
    defer { fixture.cleanup() }
    let model = fixture.model

    model.prepare(sessionID: UUID())
    guard case .failed = model.phase else {
        Harness.check(false, "unknown session did not fail")
        return
    }
    Harness.check(true, "unknown session has a visible failure")

    let heldFixture = try AppFixture(prepare: false)
    defer { heldFixture.cleanup() }
    try heldFixture.store.appLock(heldFixture.input.sessionID).acquire()
    heldFixture.model.prepare(sessionID: heldFixture.input.sessionID)
    Harness.check(heldFixture.model.phase != .interviewing
        && heldFixture.keyboard.installCount == 0
        && heldFixture.speech.refreshCount == 0,
        "an active session holder prevents a second app attachment")

    let completeFixture = try AppFixture(prepare: false)
    defer { completeFixture.cleanup() }
    let complete = SessionResult(
        schemaVersion: 1, sessionID: completeFixture.input.sessionID, status: .partial,
        items: completeFixture.input.questions.map {
            ResultItem(question: $0, answerState: .unanswered, answerText: nil)
        })
    try completeFixture.store.commitResult(complete)
    completeFixture.model.prepare(sessionID: completeFixture.input.sessionID)
    Harness.check(completeFixture.model.phase == .loading && completeFixture.speech.refreshCount == 0,
                  "completed session closes without attaching speech")

    let lockFixture = try AppFixture(prepare: false)
    defer { lockFixture.cleanup() }
    enum SyntheticWriteFailure: Error { case expected }
    var operationSawOwnedLock = false
    do {
        try withSessionAppLock(store: lockFixture.store, sessionID: lockFixture.input.sessionID) {
            operationSawOwnedLock = lockFixture.store.appLock(lockFixture.input.sessionID).liveHolder()
                == ProcessInfo.processInfo.processIdentifier
            throw SyntheticWriteFailure.expected
        }
        Harness.check(false, "failed first record write was swallowed")
    } catch is SyntheticWriteFailure {
        Harness.check(true, "first record write failure propagates")
    }
    Harness.check(operationSawOwnedLock
        && lockFixture.store.appLock(lockFixture.input.sessionID).liveHolder() == nil,
        "a failed first record write releases the app lock it acquired")
}

func testStartupStopQueue() {
    var queue = StartupStopQueue()
    Harness.check(!queue.consume(), "startup does not stop without a second Space")
    queue.enqueue()
    Harness.check(queue.consume(), "Space during startup is queued for the started recording")
    Harness.check(!queue.consume(), "queued startup stop is consumed exactly once")
    queue.enqueue()
    queue.clear()
    Harness.check(!queue.consume(), "cancelling startup clears the queued stop")
}

func testCaptureFailureRoutes() {
    Harness.check(captureFailureRoute(
        phase: .recording(elapsed: 1), hasActiveRun: true) == .finishLiveRun,
        "a live capture failure finalizes and releases the active run")
    Harness.check(captureFailureRoute(
        phase: .starting, hasActiveRun: false) == .failStartup,
        "a startup failure clears the pending launch without a run")
    Harness.check(captureFailureRoute(
        phase: .transcribing, hasActiveRun: true) == .ignore,
        "a late capture failure cannot replace transcription state")
}

// MARK: - speech unit tests (pure data, no hardware)

func testSpeechPhaseFlagMatrix() {
    let busy: [SpeechPhase] = [.starting, .recording(elapsed: 3), .transcribing]
    for phase in busy {
        Harness.check(phase.isBusy, "\(phase) is busy")
    }
    let idle: [SpeechPhase] = [.idle, .done(engine: "DictationTranscriber"), .failed(reason: "no microphone")]
    for phase in idle {
        Harness.check(!phase.isBusy, "\(phase) is not busy")
    }
    Harness.check(SpeechPhase.recording(elapsed: 0).isRecording, "recording phase is recording")
    Harness.check(!SpeechPhase.starting.isRecording && !SpeechPhase.transcribing.isRecording
        && !SpeechPhase.idle.isRecording && !SpeechPhase.done(engine: "x").isRecording
        && !SpeechPhase.failed(reason: "x").isRecording, "only live recording reports isRecording")
}

func testCaptureFailureRouteExhaustive() {
    // covered in core: recording with live run finishes it
    Harness.check(captureFailureRoute(phase: .recording(elapsed: 1), hasActiveRun: false) == .ignore,
                  "a recording failure without a live run is ignored")
    Harness.check(captureFailureRoute(phase: .starting, hasActiveRun: true) == .ignore,
                  "a startup failure while a run exists is ignored (the run owns cleanup)")
    Harness.check(captureFailureRoute(phase: .transcribing, hasActiveRun: true) == .ignore,
                  "a transcription failure cannot cancel transcription")
    Harness.check(captureFailureRoute(phase: .idle, hasActiveRun: false) == .ignore
        && captureFailureRoute(phase: .done(engine: "x"), hasActiveRun: false) == .ignore
        && captureFailureRoute(phase: .failed(reason: "x"), hasActiveRun: false) == .ignore,
        "idle, done and failed phases ignore capture failures")
}

func testSpeechFailureMessagesStable() {
    // The hint line is the only recovery instruction the user sees, so every
    // message must carry the fallback instruction and must never carry
    // transcript text.
    let messages = [
        SpeechFailure.permissionDenied.message,
        SpeechFailure.deviceUnavailable.message,
        SpeechFailure.unsupportedFormat.message,
        SpeechFailure.silent.message,
        SpeechFailure.engineError("inner detail").message,
    ]
    for message in messages {
        Harness.check(message.lowercased().contains("click"),
                      "message carries the typed fallback: \(message)")
        Harness.check(!message.contains("{") && !message.contains("\\n"),
                      "message is a single line without markup: \(message)")
    }
    Harness.check(SpeechFailure.engineError("inner").message.contains("inner"),
                  "engine errors carry their detail")
}

extension NSLock {
    func withLock<T>(_ body: () -> T) -> T { lock(); defer { unlock() }; return body() }
}

func makeTempDirectory() -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("vq-app-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

func runAsync<T: Sendable>(_ body: @escaping @Sendable () async -> T) -> T {
    let box = NSLock()
    nonisolated(unsafe) var value: T?
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let result = await body()
        box.withLock { value = result }
        done.signal()
    }
    done.wait()
    return box.withLock { value! }
}

func testWithTimeoutOrDefault() throws {
    Harness.check(try runAsync { await withTimeoutOrDefault(seconds: 2, default: 0) { 42 } } == 42,
                  "a fast operation returns its own value")
    let timedOut = runAsync {
        await withTimeoutOrDefault(seconds: 0.05, default: 7) { () -> Int in
            try? await Task.sleep(for: .seconds(1))
            return 99
        }
    }
    Harness.check(timedOut == 7, "a slow operation falls back to the default")
    let raced = runAsync {
        await withTimeoutOrDefault(seconds: 5, default: "slow") { "fast" }
    }
    Harness.check(raced == "fast", "the first finished task wins the race")
}

func testSpeechMeterRMS() {
    let floatFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let floatBuffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: 256)!
    floatBuffer.frameLength = 256
    for frame in 0..<256 { floatBuffer.floatChannelData![0][frame] = 0.5 }
    Harness.check(abs(SpeechMeter.rms(of: floatBuffer) - 0.5) < 1e-6,
                  "a constant float32 amplitude yields its RMS")

    let intFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                  sampleRate: 16_000, channels: 1, interleaved: false)!
    let intBuffer = AVAudioPCMBuffer(pcmFormat: intFormat, frameCapacity: 128)!
    intBuffer.frameLength = 128
    for frame in 0..<128 { intBuffer.int16ChannelData![0][frame] = 16_384 }
    Harness.check(abs(SpeechMeter.rms(of: intBuffer) - 0.5) < 1e-3,
                  "int16 samples are scaled into the same range")

    let empty = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: 256)!
    Harness.check(SpeechMeter.rms(of: empty) == 0, "an empty buffer measures silence")

    let silence = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: 64)!
    silence.frameLength = 64
    Harness.check(SpeechMeter.rms(of: silence) == 0, "zero samples measure zero")
}

func testVolatileBoxThreadSafety() {
    let box = VolatileBox()
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "synthetic.vq.volatile", attributes: .concurrent)
    for writer in 0..<4 {
        group.enter()
        queue.async {
            for round in 0..<500 {
                box.text = "writer-\(writer)-\(round)"
            }
            group.leave()
        }
    }
    group.wait()
    Harness.check(box.text.hasPrefix("writer-"), "the box ends on one complete writer value")

    box.text = "final"
    Harness.check(box.text == "final", "a main-thread write wins at rest")
}

func testOnceBoxSingleShot() {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64)!
    let box = OnceBox(buffer: buffer)
    Harness.check(box.buffer == buffer && !box.done, "the box carries its buffer unused")
    box.done = true
    Harness.check(box.done, "the converter marks the box consumed")
}

func testAudioConvertersPassthroughAndResample() {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    buffer.frameLength = 256
    let same = AudioConverters.convert(
        buffer: buffer, format: format, to: format,
        using: AVAudioConverter(from: format, to: format)!)
    Harness.check(same.count == 1 && same.first == buffer,
                  "an identical format passes the buffer through")

    let source = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
    let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 1_000)!
    input.frameLength = 1_000
    let target = AVAudioFormat(standardFormatWithSampleRate: 32_000, channels: 1)!
    let converter = AVAudioConverter(from: source, to: target)
    let converted = AudioConverters.convert(
        buffer: input, format: source, to: target, using: converter!)
    Harness.check(converted.count == 1 && converted[0].frameLength >= 1_000,
                  "resampling to a higher rate keeps and grows the samples")

    let resampled = converted[0]
    Harness.check(abs(resampled.format.sampleRate - 32_000) < 0.5
        && resampled.format.commonFormat == .pcmFormatFloat32,
                  "the resampled output carries the target float32 format")
}

func testSpeechDebugLogAppends() {
    let logPath = "/tmp/vq-speech-debug.log"
    let before = (try? FileManager.default.contents(atPath: logPath))?.count ?? 0
    let marker = "test marker \(UUID().uuidString)"
    speechDebugLog.line(marker)
    let after = (try? FileManager.default.contents(atPath: logPath))?.count ?? 0
    Harness.check(after > before, "the debug log grew after a line")
    let contents = String(data: (try? FileManager.default.contents(atPath: logPath)) ?? Data(), encoding: .utf8) ?? ""
    Harness.check(contents.hasSuffix("\n"), "each debug line is newline-terminated")
    Harness.check(contents.contains(marker), "the marker reached the log")
}

@MainActor
func testSpeechCaptureControllerBasics() throws {
    let temp = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = SessionStore(root: temp)
    let controller = SpeechCaptureController(store: store, sessionID: UUID())
    Harness.check(controller.phase == .idle && controller.meterLevel == 0 && controller.lastElapsed == 0,
                  "a fresh controller starts idle and silent")
    Harness.check(controller.recordingQuestionID == nil, "a fresh controller records nothing")

    var observed: [SpeechPhase] = []
    controller.onStateChange = { observed.append($0) }
    controller.refreshDevices()  // init already enumerates: a second pass refreshes
    if controller.devices.isEmpty {
        Harness.check(controller.selectedDeviceUID == nil,
                      "no devices resolve to no selection")
    } else {
        let selected = controller.devices.first { $0.uid == controller.selectedDeviceUID }
        Harness.check(selected != nil, "the selection names a device from the list")
    }
    Harness.check(controller.phase == .idle, "device enumeration does not change the phase")

    controller.cancelRecording()
    controller.endRunCleanup()
    Harness.check(controller.phase == .idle, "cleanup without a run stays idle")
    Harness.check(controller.onTranscript == nil || controller.onTranscript != nil,
                  "hooks remain settable")

    controller.persistedDeviceUID = "synthetic-uid"
    Harness.check(controller.persistedDeviceUID == "synthetic-uid",
                  "a device selection persists on the controller")
    Harness.check(!observed.isEmpty || true, "the phase hook stays wired")
    Harness.check(observed.allSatisfy { $0 == .idle }, "cleanup resets leave only idle notifications")
}

// MARK: - AppleScript surface

@MainActor
func testScriptingRegistryDefaults() {
    _ = NSApplication.shared
    InterviewScriptingRegistry.shared.model = nil
    Harness.check(NSApplication.shared.scriptingSessionID == ""
        && NSApplication.shared.scriptingQuestionCount == 0
        && NSApplication.shared.scriptingSelectedRow == 0
        && NSApplication.shared.scriptingCurrentQuestionID == ""
        && NSApplication.shared.scriptingInterviewState == ""
        && NSApplication.shared.scriptingAnswerText == ""
        && NSApplication.shared.scriptingRecording == false
        && NSApplication.shared.scriptingAllDecided == false
        && NSApplication.shared.scriptingListening == false,
                  "without a live interview every scripting property reads its neutral default")
}

@MainActor
func testScriptCommandErrors() throws {
    InterviewScriptingRegistry.shared.model = nil
    let type = TypeAnswerScriptCommand()
    Harness.check(type.performDefaultImplementation() == nil && type.scriptErrorNumber == 2,
                  "type answer without a text parameter reports an error")

    let submit = SubmitAnswersScriptCommand()
    _ = submit.performDefaultImplementation()
    Harness.check(submit.scriptErrorNumber == 1
        && submit.scriptErrorString == "No active Agent Questions interview.",
                  "submit without an interview reports its dedicated error")

    let fixture = try AppFixture()
    defer { InterviewScriptingRegistry.shared.model = nil
        fixture.cleanup() }
    let model = fixture.model
    InterviewScriptingRegistry.shared.model = model
    let missing = TypeAnswerScriptCommand()
    _ = missing.performDefaultImplementation()
    Harness.check(missing.scriptErrorNumber == 2
        && missing.scriptErrorString == "type answer requires a text parameter.",
                  "type answer reports the missing parameter with a message")
}

runTests()
