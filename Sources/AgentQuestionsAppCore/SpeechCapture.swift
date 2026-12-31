import AVFoundation
import CoreMedia
import Speech
import SwiftUI
import AgentQuestionsCore

// Speech capture for the interview: device selection, input meter, elapsed
// time, per-question local audio for playback, and transcription through
// DictationTranscriber (primary) with an SFSpeechRecognizer on-device fallback
// transcribing the same recorded file. Every capture is bound to a question id
// and a recording id; see the view model for the late-result rule.

struct SpeechDevice: Identifiable, Equatable {
    let uid: String
    let name: String
    let isDefault: Bool
    var id: String { uid }
}

package enum SpeechPhase: Equatable {
    case idle
    case starting
    case recording(elapsed: Int)
    case transcribing
    case done(engine: String)
    case failed(reason: String)

    package var isBusy: Bool {
        if case .starting = self { return true }
        if case .recording = self { return true }
        if case .transcribing = self { return true }
        return false
    }

    package var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

/// Latches a Space press that arrives while microphone startup is awaiting
/// permission or preparing the speech pipeline.
package struct StartupStopQueue {
    private var pending = false

    package mutating func enqueue() { pending = true }

    package mutating func consume() -> Bool {
        defer { pending = false }
        return pending
    }

    package mutating func clear() { pending = false }
}

package enum CaptureFailureRoute: Equatable {
    case finishLiveRun
    case failStartup
    case ignore
}

package func captureFailureRoute(
    phase: SpeechPhase, hasActiveRun: Bool
) -> CaptureFailureRoute {
    if phase.isRecording && hasActiveRun { return .finishLiveRun }
    if case .starting = phase, !hasActiveRun { return .failStartup }
    return .ignore
}

enum SpeechFailure: Error {
    case permissionDenied
    case deviceUnavailable
    case unsupportedFormat
    case silent
    case engineError(String)

    var message: String {
        switch self {
        case .permissionDenied:
            return "Microphone access is not granted. Click the answer field to type."
        case .deviceUnavailable:
            return "The microphone is unavailable. Click the answer field to type."
        case .unsupportedFormat:
            return "The microphone cannot record. Click the answer field to type."
        case .silent:
            return "No speech recognized (silence or noise). Press Space to record again, or click the answer field to type."
        case .engineError(let detail):
            return "Recognition failed: \(detail). Press Space to record again, or click the answer field to type."
        }
    }
}

struct CaptureToken: Equatable {
    let questionID: String
    let recordingID: Int
}

final class PCMFormatError: Error, CustomStringConvertible {
    let formatID: FourCharCode
    var description: String { "audio format id \(formatID)" }
    init(formatID: FourCharCode) { self.formatID = formatID }
}

// MARK: - capture session

/// Measure the arrival of PCM, including silent buffers. An interruption
/// without an AVFoundation notification must not leave the UI listening.
final class CaptureHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBuffer: TimeInterval?
    private var invalidFormat = false

    func rejectFormat() { lock.withLock { invalidFormat = true } }

    func failure(stopping: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> SpeechFailure? {
        if lock.withLock({ invalidFormat }) { return .unsupportedFormat }
        if stalled(now: now) { return .deviceUnavailable }
        // An immediate Enter can beat the first buffer. Beyond that short
        // grace period a zero-buffer take is a device failure, not silence.
        if stopping && !hasSamples {
            return lock.withLock { now - start < 0.5 ? .silent : .deviceUnavailable }
        }
        return nil
    }

    private var start: TimeInterval

    init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) { start = now }

    func started(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { start = now }
    }

    func received(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { lastBuffer = now }
    }

    func stalled(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock { now - (lastBuffer ?? start) >= 5 }
    }

    var hasSamples: Bool { lock.withLock { lastBuffer != nil } }
}

final class CaptureObservers {
    private let center: NotificationCenter
    private var tokens = [NSObjectProtocol]()

    init(session: NSObject, device: NSObject, center: NotificationCenter = .default,
         failure: @escaping @Sendable () -> Void) {
        self.center = center
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            tokens.append(center.addObserver(forName: name, object: session, queue: nil) { _ in failure() })
        }
        tokens.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                         object: device, queue: nil) { _ in failure() })
    }

    deinit { tokens.forEach(center.removeObserver) }
}

/// Wraps AVCaptureSession for one microphone and forwards PCM buffers. PCM
/// sources only; non-PCM sources surface `.unsupportedFormat`.
/// ONE capture session per controller, reused across questions: creating a
/// fresh AVCaptureSession for the same device made every recording after the
/// first deliver silence. configure() rebinds a changed device; run()/stop()
/// just start and stop the flow of buffers.
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    // All device and session operations run in order here. Sample delivery
    // and the identity of the current attempt belong to delegateQueue.
    private let sessionQueue = DispatchQueue(label: "agentquestions.session")
    private var activeID: UUID?
    private let session = AVCaptureSession()
    private var observers: CaptureObservers?
    private var deviceInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var outputConfigured = false
    private let delegateQueue = DispatchQueue(label: "agentquestions.capture")
    private var onBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioFormat) -> Void)?
    private var onError: (@Sendable (Error) -> Void)?


    private func configure(device: AVCaptureDevice) throws {
        if let current = deviceInput, current.device.isConnected, current.device.uniqueID == device.uniqueID,
           outputConfigured, audioOutput != nil {
            return // already bound to this device with a live output
        }
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
        }
        session.sessionPreset = .high
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw SpeechFailure.deviceUnavailable
        }
        if let current = deviceInput {
            session.removeInput(current)
        }
        deviceInput = nil
        guard session.canAddInput(input) else { throw SpeechFailure.deviceUnavailable }
        session.addInput(input)
        deviceInput = input

        // THE output: without it buffers never flow. Added exactly once and
        // kept across rebinds.
        if audioOutput == nil || !outputConfigured {
            let output = AVCaptureAudioDataOutput()
            guard session.canAddOutput(output) else { throw SpeechFailure.deviceUnavailable }
            output.setSampleBufferDelegate(self, queue: delegateQueue)
            session.addOutput(output)
            if let existing = audioOutput { session.removeOutput(existing) }
            audioOutput = output
            outputConfigured = true
        }
    }

    func start(_ run: RecordingRun, deviceUID: String, onError: @escaping @Sendable (Error) -> Void) -> AsyncStream<Bool> {
        let id = UUID()
        delegateQueue.sync { activeID = id }
        let (stream, result) = AsyncStream<Bool>.makeStream()
        sessionQueue.async { [self] in
            defer { result.finish() }
            guard delegateQueue.sync(execute: { activeID == id }),
                  let device = AVCaptureDevice(uniqueID: deviceUID) else { return }
            do { try configure(device: device) } catch { return }
            let attached = delegateQueue.sync {
                guard activeID == id else { return false }
                onBuffer = { buffer, format in run.handle(buffer: buffer, format: format) }
                self.onError = { error in
                    if error is PCMFormatError { run.health.rejectFormat() }
                    onError(error)
                }
                return true
            }
            guard attached else { return }
            observers = CaptureObservers(session: session, device: device) {
                onError(SpeechFailure.deviceUnavailable)
            }
            if !session.isRunning { session.startRunning() }
            result.yield(session.isRunning)
        }
        return stream
    }

    func stop() {
        // Detach synchronously even if the driver is blocked in startRunning.
        // The queued stop precedes any subsequent device change or new take.
        delegateQueue.sync {
            activeID = nil
            onBuffer = nil
            onError = nil
        }
        sessionQueue.async { [self] in
            observers = nil
            if session.isRunning { session.stopRunning() }
        }
    }

    static func didStart(_ stream: AsyncStream<Bool>, seconds: Double = 8) async -> Bool {
        await withTimeoutOrDefault(seconds: seconds, default: false) {
            for await started in stream { return started }
            return false
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else { return }
        guard asbd.pointee.mFormatID == kAudioFormatLinearPCM else {
            onError?(PCMFormatError(formatID: asbd.pointee.mFormatID))
            return
        }
        guard let format = AVAudioFormat(streamDescription: asbd) else {
            onError?(PCMFormatError(formatID: asbd.pointee.mFormatID))
            return
        }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else { return }
        buffer.frameLength = frameCount
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frameCount),
            into: buffer.mutableAudioBufferList) == noErr
        else {
            onError?(PCMFormatError(formatID: asbd.pointee.mFormatID))
            return
        }
        onBuffer?(buffer, format)
    }
}

// MARK: - dictation pipeline

/// Analyzer + DictationTranscriber(longDictation) fed converted buffers, as
/// validated in the prototype (see docs/prototype-evidence.md). All mutable
/// state is set up before the capture starts; afterwards the pipeline only
/// receives buffers and is finished once.
final class DictationPipeline: @unchecked Sendable {
    private let module: DictationTranscriber
    private let analyzer: SpeechAnalyzer
    private let inputSource: AsyncStream<AnalyzerInput>.Continuation
    private var resultsTask: Task<ResultSummary, Error>?
    /// Live transcript: the finals so far plus the newest non-final segment.
    private let volatileBox = VolatileBox()
    private let finalsBox = VolatileBox()

    struct ResultSummary: Sendable {
        var text = ""
        var failed = false
        var finalCount = 0
        /// Partial results while the user speaks: zero means no live transcript.
        var volatileCount = 0
        var lastFinalArrival: Date?
    }

    let bestFormat: AVAudioFormat

    init(locale: Locale) async throws {
        // The progressive preset reports volatile results while the user speaks
        // and the same finals as `.longDictation` (checked 2026-12-07 on
        // synthesized Russian speech); the window shows them live.
        module = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        analyzer = SpeechAnalyzer(modules: [module])
        guard let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechFailure.engineError("no best-available format")
        }
        bestFormat = best
        try await analyzer.prepareToAnalyze(in: best, withProgressReadyHandler: nil)
        try Task.checkCancellation()
        let (stream, source) = AsyncStream<AnalyzerInput>.makeStream(
            of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        inputSource = source
        try await analyzer.start(inputSequence: stream)
        if Task.isCancelled {
            source.finish()
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        }
        let module = self.module
        let volatileBox = self.volatileBox
        let finalsBox = self.finalsBox
        resultsTask = Task { () -> ResultSummary in
            var summary = ResultSummary()
            for try await result in module.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    summary.text += " \(text)"
                    summary.finalCount += 1
                    summary.lastFinalArrival = Date()
                    finalsBox.text = summary.text
                    volatileBox.text = ""
                } else {
                    summary.volatileCount += 1
                    volatileBox.text = text
                }
            }
            return summary
        }
    }

    static func prepare(locale: Locale) async -> DictationPipeline? {
        await withTimeoutOrDefault(seconds: 15, default: nil) {
            try? await DictationPipeline(locale: locale)
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        inputSource.yield(AnalyzerInput(buffer: buffer))
    }

    /// The live text: finals so far followed by the newest partial segment.
    func currentVolatile() -> String {
        [finalsBox.text, volatileBox.text]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func cancel() {
        inputSource.finish()
        resultsTask?.cancel()
        Task { await analyzer.cancelAndFinishNow() }
    }

    /// The deadline covers both analyzer finalization and the results stream.
    func finish(timeoutSeconds: Double = 15) async -> ResultSummary {
        inputSource.finish()
        let failure = ResultSummary(failed: true)
        let summary = await withTimeoutOrDefault(seconds: timeoutSeconds, default: failure) { [self] in
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                guard let resultsTask else { return failure }
                return try await resultsTask.value
            } catch {
                return failure
            }
        }
        if summary.failed { cancel() }
        return summary
    }
}

/// Thread-safe box for the newest partial transcript.
final class VolatileBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    var text: String {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

/// SFSpeechRecognizer on-device transcription of the saved audio file; the
/// fallback when the dictation pipeline yields nothing.
enum FileFallback {
    // Apple's documented no-speech result is distinct from a service error
    // or a timeout. Ambient volume alone cannot tell us whether anyone spoke.
    static func noSpeech(_ error: NSError) -> Bool {
        error.domain == "kAFAssistantErrorDomain" && error.code == 1110
    }

    static func transcribe(fileURL: URL, timeoutSeconds: Double = 60) async -> String? {
        // No requestAuthorization here on purpose: on-device recognition does
        // not need it (the prototype measured 10/10 without it), and the TCC
        // prompt path aborts the process when the launcher was a terminal.
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")),
              recognizer.isAvailable
        else {
            return nil
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = true

        // AsyncStream finishes once even if cancellation and a final result
        // arrive together. A timed-out consumer cancels the real recognizer.
        let (stream, continuation) = AsyncStream<String?>.makeStream()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                continuation.yield(result.bestTranscription.formattedString)
            } else if let error {
                continuation.yield(noSpeech(error as NSError) ? "" : nil)
            } else if result == nil {
                continuation.yield(nil)
            } else {
                return
            }
            continuation.finish()
        }
        defer {
            continuation.finish()
            task.cancel()
        }
        return await withTimeoutOrDefault(seconds: timeoutSeconds, default: nil) {
            for await text in stream { return text }
            return nil
        }
    }
}

/// A structured task group waits even for cancelled children. Apple Speech
/// can stop delivering callbacks entirely, so race independent tasks and
/// cancel both on return. Late completions cannot resume the caller twice.
package func withTimeoutOrDefault<T: Sendable>(
    seconds: Double, default defaultValue: T, _ operation: @escaping @Sendable () async -> T
) async -> T {
    let (stream, continuation) = AsyncStream<T>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let work = Task {
        guard !Task.isCancelled else { return }
        continuation.yield(await operation())
    }
    let timer = Task {
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        continuation.yield(defaultValue)
    }
    defer {
        continuation.finish()
        work.cancel()
        timer.cancel()
    }
    for await result in stream { return result }
    return defaultValue
}

// MARK: - recording run

/// One recording lifecycle, off the main actor: capture -> meter -> file ->
/// pipeline. Created per question recording; a newer token always wins over a
/// late finish.
final class RecordingRun: @unchecked Sendable {
    struct Outcome: Sendable {
        let token: CaptureToken
        let text: String
        let engine: String
        let audioURL: URL
    }

    let token: CaptureToken
    let health = CaptureHealth()
    private(set) var active = false
    private var pipeline: DictationPipeline?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var audioFile: AVAudioFile?
    private(set) var audioURL: URL
    private var sourceFormat: AVAudioFormat?
    private(set) var fileFailed = false
    private var wroteAudio = false
    private let writeBuffer: (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    var onLevel: (@Sendable (Double) -> Void)?

    init(token: CaptureToken, audioURL: URL,
         writeBuffer: @escaping (AVAudioFile, AVAudioPCMBuffer) throws -> Void = { try $0.write(from: $1) }) {
        self.writeBuffer = writeBuffer
        self.token = token
        self.audioURL = audioURL
    }

    /// The run goes live: buffers from the SHARED capture start flowing here.
    func start(pipeline: DictationPipeline?) {
        if let pipeline {
            self.pipeline = pipeline
            analyzerFormat = pipeline.bestFormat
        }
        active = true
    }

    /// Stops the flow of buffers into this run without finishing it.
    func stop() {
        active = false
        audioFile = nil
    }

    /// Only call after detaching the capture delegate. Even an incomplete
    /// take may contain useful audio, but it cannot be a final transcript.
    func preserveForReview() -> String? {
        stop()
        pipeline?.cancel()
        guard wroteAudio else {
            try? FileManager.default.removeItem(at: audioURL)
            return nil
        }
        return audioURL.lastPathComponent
    }

    func discard() {
        stop()
        pipeline?.cancel()
        try? FileManager.default.removeItem(at: audioURL)
    }

    /// Live partial transcript from the dictation pipeline, if any.
    func currentVolatile() -> String {
        pipeline?.currentVolatile() ?? ""
    }

    typealias Recognition = (text: String, engine: String, failed: Bool)

    static func resolve(primary: DictationPipeline.ResultSummary?, fallback: String?,
                        heardSpeech: Bool, fileFailed: Bool) -> Recognition {
        if let primary, !primary.failed, !TranscriptCleaner.clean(primary.text).isEmpty {
            return (primary.text, "DictationTranscriber", false)
        }
        let lostSpeech = heardSpeech || (primary?.volatileCount ?? 0) > 0
        if !fileFailed, let fallback {
            let empty = TranscriptCleaner.clean(fallback).isEmpty
            return (fallback, "SFSpeechRecognizer", empty && lostSpeech)
        }
        return ("", "DictationTranscriber", primary?.failed != false || lostSpeech || fileFailed)
    }

    static func shouldRetry(_ primary: DictationPipeline.ResultSummary?, completeFile: Bool) -> Bool {
        completeFile && (primary?.failed != false || TranscriptCleaner.clean(primary?.text ?? "").isEmpty)
    }

    func finish() async -> Recognition {
        precondition(!active)
        let primary = await pipeline?.finish(timeoutSeconds: 15)
        let heard = !currentVolatile().isEmpty
        var fallback: String?
        if Self.shouldRetry(primary, completeFile: wroteAudio && !fileFailed) {
            fallback = await FileFallback.transcribe(fileURL: audioURL)
        }
        return Self.resolve(primary: primary, fallback: fallback, heardSpeech: heard, fileFailed: fileFailed)
    }

    func handle(buffer: AVAudioPCMBuffer, format: AVAudioFormat) {
        guard active else { return }
        guard buffer.format == format, sourceFormat == nil || sourceFormat == format else {
            health.rejectFormat()
            return
        }
        sourceFormat = format
        health.received()
        let level = SpeechMeter.rms(of: buffer)
        let clamped = min(max(level * 4, 0), 1)
        onLevel?(clamped)

        if !fileFailed {
            do {
                if audioFile == nil {
                    audioFile = try AVAudioFile(
                        forWriting: audioURL, settings: format.settings,
                        commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                }
                if let audioFile {
                    try writeBuffer(audioFile, buffer)
                    wroteAudio = true
                }
            } catch {
                fileFailed = true
                audioFile = nil
            }
        }

        guard let pipeline, let analyzerFormat else { return }
        if converter == nil, format != analyzerFormat {
            converter = AVAudioConverter(from: format, to: analyzerFormat)
        }
        if format == analyzerFormat {
            pipeline.feed(buffer)
        } else if let converter, let pieces = AudioConverters.convert(
            buffer: buffer, format: format, to: analyzerFormat, using: converter) {
            for piece in pieces { pipeline.feed(piece) }
        } else {
            health.rejectFormat()
        }
    }
}

// MARK: - controller

@MainActor
package protocol SpeechCapturing: AnyObject {
    var phase: SpeechPhase { get }
    var recoveryAudioFile: String? { get }
    var persistedDeviceUID: String? { get set }
    var recordingQuestionID: String? { get }
    var onTranscript: ((_ questionID: String, _ rawText: String, _ engine: String) -> Void)? { get set }
    var onStateChange: ((_ phase: SpeechPhase) -> Void)? { get set }
    /// The live transcript of the current recording while the user speaks.
    var onLiveText: ((_ questionID: String, _ text: String) -> Void)? { get set }
    func refreshDevices()
    func startRecording(questionID: String)
    func requestStopForCurrentAttempt()
    func stopRecording()
    func cancelRecording()
    func endRunCleanup()
}

/// Main-actor controller for the interview: device list and selection, the
/// current recording, elapsed time and the meter. One controller per session.
@MainActor
final class SpeechCaptureController: ObservableObject, SpeechCapturing {
    @Published private(set) var devices: [SpeechDevice] = []
    @Published private(set) var selectedDeviceUID: String?
    @Published package private(set) var phase: SpeechPhase = .idle {
        didSet { onStateChange?(phase) }
    }
    @Published private(set) var meterLevel: Double = 0
    @Published private(set) var lastElapsed: Int = 0
    /// uid kept across resumes; nil = system default.
    package var persistedDeviceUID: String?

    package var onTranscript: ((_ questionID: String, _ rawText: String, _ engine: String) -> Void)?
    package var onStateChange: ((_ phase: SpeechPhase) -> Void)?
    package var onLiveText: ((_ questionID: String, _ text: String) -> Void)?

    private(set) var recoveryAudioFile: String?
    private var run: RecordingRun?
    private var transcription: Task<Void, Never>?
    /// One shared capture for the whole interview: a fresh AVCaptureSession
    /// per question made every recording after the first deliver silence.
    private let capture = MicCapture()
    /// A prepared dictation pipeline kept for the next recording, so a Space
    /// press starts instantly instead of paying the model warm-up.
    private var warmPipeline: DictationPipeline?
    private var warmingPipeline = false
    private var cleanedUp = false
    private var elapsedTimer: Timer?
    private var startedAt: Date?
    private var recorderID = 0
    private var micPermissionGranted = false
    /// Set while the launch task is between the space press and the engine
    /// start; blocks re-entrant starts (the repeat key presses that otherwise
    /// spawned parallel recordings and permission prompts).
    private var launchingRecording = false
    private var launchAttemptID: UUID?
    /// Question whose recording is live, for the sidebar mic icon.
    @Published package private(set) var recordingQuestionID: String?
    /// Latest volatile transcript text, if the module reports any.
    @Published private(set) var liveVolatile: String = ""

    private let store: SessionStore
    private let sessionID: UUID
    private let locale = Locale(identifier: "ru-RU")

    private let discover: () -> [SpeechDevice]

    init(store: SessionStore, sessionID: UUID, discover: (() -> [SpeechDevice])? = nil) {
        self.discover = discover ?? Self.systemDevices
        self.store = store
        self.sessionID = sessionID
        refreshDevices()
    }

    // MARK: devices

    private static func systemDevices() -> [SpeechDevice] {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        let defaultDevice = AVCaptureDevice.default(for: .audio)
        return found.map { device in
            SpeechDevice(
                uid: device.uniqueID, name: device.localizedName,
                isDefault: device.uniqueID == defaultDevice?.uniqueID)
        }
    }

    package func refreshDevices() {
        devices = discover()
        let resolved = resolveDeviceUID(
            stored: persistedDeviceUID,
            availableDevices: devices.map { ($0.uid, $0.name, $0.isDefault) })
        selectedDeviceUID = resolved?.uid
    }

    func select(deviceUID: String) {
        guard !phase.isBusy else { return }
        guard devices.contains(where: { $0.uid == deviceUID }) else { return }
        selectedDeviceUID = deviceUID
        let defaultUID = AVCaptureDevice.default(for: .audio)?.uniqueID
        persistedDeviceUID = deviceUID == defaultUID ? nil : deviceUID
        persistDeviceSelection()
    }

    private func persistDeviceSelection() {
        guard var draft = try? store.loadDraft(sessionID) else { return }
        draft.inputDeviceUID = persistedDeviceUID
        try? store.saveDraft(draft)
    }

    // MARK: recording lifecycle

    /// A new recording can start whenever nothing is running.
    var canRecord: Bool { !phase.isBusy && !launchingRecording && run == nil }

    package func startRecording(questionID: String) {
        guard canRecord else { return }
        recoveryAudioFile = nil
        launchingRecording = true
        let attemptID = UUID()
        launchAttemptID = attemptID
        queuedStopForLaunch.clear()
        phase = .starting
        recordingQuestionID = questionID
        Task { await beginRecording(questionID: questionID, attemptID: attemptID) }
    }

    /// Queued when Space presses again while the launch is still starting.
    private var queuedStopForLaunch = StartupStopQueue()

    /// A Space press during the asynchronous startup queues the stop.
    package func requestStopForCurrentAttempt() {
        guard launchingRecording, case .starting = phase else {
            return
        }
        queuedStopForLaunch.enqueue()
    }

    private func beginRecording(questionID: String, attemptID: UUID) async {
        defer {
            if launchAttemptID == attemptID {
                launchAttemptID = nil
                launchingRecording = false
                if case .starting = phase {
                    queuedStopForLaunch.clear()
                    phase = .failed(reason: SpeechFailure.engineError("the recording did not start").message)
                    recordingQuestionID = nil
                }
            }
        }
        if !micPermissionGranted {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard launchAttemptID == attemptID else { return }
            micPermissionGranted = granted
        }
        guard launchAttemptID == attemptID else { return }
        guard micPermissionGranted else {
            phase = .failed(reason: SpeechFailure.permissionDenied.message)
            return
        }
        // A pipeline warmed right after the previous recording starts serving
        // this press instantly; otherwise prepare one here (slower).
        let pipeline: DictationPipeline?
        if let warm = warmPipeline {
            warmPipeline = nil
            pipeline = warm
        } else {
            pipeline = await DictationPipeline.prepare(locale: locale)
        }
        guard launchAttemptID == attemptID else {
            pipeline?.cancel()
            return
        }

        // The default input may have changed while preparing dictation.
        refreshDevices()
        guard let uid = selectedDeviceUID ?? AVCaptureDevice.default(for: .audio)?.uniqueID else {
            pipeline?.cancel()
            phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
            return
        }
        recorderID += 1
        let token = CaptureToken(questionID: questionID, recordingID: recorderID)
        let directory = store.sessionDirectory(sessionID).appendingPathComponent("audio")
        try? AtomicFile.ensureDirectory(directory)
        let url = directory.appendingPathComponent("\(UUID().uuidString).caf")

        let newRun = RecordingRun(token: token, audioURL: url)
        newRun.onLevel = { [weak self, weak newRun] level in
            Task { @MainActor [weak self, weak newRun] in
                guard let self, let newRun, self.run === newRun, self.phase.isRecording else { return }
                self.meterLevel = level
            }
        }
        newRun.start(pipeline: pipeline)
        run = newRun
        let startup = capture.start(newRun, deviceUID: uid) { [weak self, weak newRun] error in
            let reason = (error as? SpeechFailure)?.message ?? SpeechFailure.unsupportedFormat.message
            Task { @MainActor [weak self, weak newRun] in
                guard let self, let newRun, self.run === newRun else { return }
                if self.launchAttemptID == attemptID {
                    self.launchAttemptID = nil
                    self.launchingRecording = false
                    self.finishFailedRun(newRun, reason: reason)
                } else {
                    self.failCurrentRun(reason: reason)
                }
            }
        }
        let started = await MicCapture.didStart(startup)
        guard launchAttemptID == attemptID, run === newRun else { return }
        guard started else {
            finishFailedRun(newRun, reason: SpeechFailure.deviceUnavailable.message)
            return
        }
        newRun.health.started()
        startedAt = Date()
        lastElapsed = 0
        phase = .recording(elapsed: 0)
        startElapsedTimer()
        if queuedStopForLaunch.consume() {
            stopRecording()
        }
    }

    /// Stop accepting samples *before* changing the visible microphone state.
    private func stopInput() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        capture.stop()
        run?.stop()
        meterLevel = 0
    }

    package func stopRecording() {
        guard case .recording = phase, let current = run else { return }
        stopInput()
        if let failure = current.health.failure(stopping: true) {
            finishFailedRun(current, reason: failure.message)
            return
        }
        phase = .transcribing
        transcription = Task {
            let outcome = await current.finish()
            guard self.run === current, !Task.isCancelled else { return }
            self.transcription = nil
            self.run = nil
            self.recordingQuestionID = nil
            self.liveVolatile = ""
            if !outcome.failed {
                self.onTranscript?(current.token.questionID, outcome.text, outcome.engine)
            }
            if outcome.failed {
                self.recoveryAudioFile = current.preserveForReview()
                self.phase = .failed(reason: SpeechFailure.engineError("audio could not be transcribed").message)
            } else if TranscriptCleaner.clean(outcome.text).isEmpty {
                self.phase = .failed(reason: SpeechFailure.silent.message)
            } else {
                self.phase = .done(engine: outcome.engine)
            }
            if !self.cleanedUp { self.ensureWarmPipeline() }
        }
    }

    /// Stops and releases a live run after the capture layer reports a format
    /// or device error. Late callbacks are scoped to their recording.
    private func failCurrentRun(reason: String) {
        switch captureFailureRoute(phase: phase, hasActiveRun: run != nil) {
        case .ignore:
            return
        case .failStartup:
            queuedStopForLaunch.clear()
            launchAttemptID = nil
            launchingRecording = false
            capture.stop()
            phase = .failed(reason: reason)
            recordingQuestionID = nil
        case .finishLiveRun:
            guard let current = run else { return }
            finishFailedRun(current, reason: reason)
        }
    }

    private func finishFailedRun(_ current: RecordingRun, reason: String) {
        stopInput()
        run = nil
        recoveryAudioFile = current.preserveForReview()
        recordingQuestionID = nil
        liveVolatile = ""
        phase = .failed(reason: reason)
        ensureWarmPipeline()
    }

    /// Abort without recognizing a discarded take or retaining its audio.
    package func cancelRecording() {
        queuedStopForLaunch.clear()
        launchAttemptID = nil
        launchingRecording = false
        stopInput()
        transcription?.cancel()
        transcription = nil
        run?.discard()
        run = nil
        recordingQuestionID = nil
        liveVolatile = ""
        phase = .idle
    }

    package func endRunCleanup() {
        cleanedUp = true
        stopInput()
        warmPipeline?.cancel()
        warmPipeline = nil
    }

    /// Called when the session window opens.
    func warmUp() {
        ensureWarmPipeline()
    }

    /// Prepares a dictation pipeline in the background so the next Space
    /// press starts recording with zero warm-up delay.
    private func ensureWarmPipeline() {
        guard !cleanedUp, warmPipeline == nil, !warmingPipeline else { return }
        warmingPipeline = true
        Task {
            let pipeline = await DictationPipeline.prepare(locale: locale)
            await MainActor.run {
                if cleanedUp { pipeline?.cancel() } else { warmPipeline = pipeline }
                warmingPipeline = false
            }
        }
    }

    private func startElapsedTimer() {
        // A quarter second keeps the live transcript readable and current.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.startedAt else { return }
                let seconds = Int(Date().timeIntervalSince(startedAt))
                self.lastElapsed = seconds
                if case .recording = self.phase {
                    if let failure = self.run?.health.failure(stopping: false) {
                        self.failCurrentRun(reason: failure.message)
                        return
                    }
                    self.phase = .recording(elapsed: seconds)
                    if let run = self.run {
                        let live = Self.cleanVolatile(run.currentVolatile())
                        if live != self.liveVolatile {
                            self.liveVolatile = live
                            self.onLiveText?(run.token.questionID, live)
                        }
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    static func cleanVolatile(_ raw: String) -> String {
        TranscriptCleaner.clean(raw)
    }
}

// MARK: - metering and conversion

/// Level metering for both float and int16 buffers.
enum SpeechMeter {
    static func rms(of buffer: AVAudioPCMBuffer) -> Double {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channel = buffer.floatChannelData?[0] else { return 0 }
            var square = 0.0
            for frame in 0..<frames {
                let sample = Double(channel[frame])
                square += sample * sample
            }
            return (square / Double(frames)).squareRoot()
        case .pcmFormatInt16:
            guard let base = buffer.int16ChannelData?[0] else { return 0 }
            var square = 0.0
            for frame in 0..<frames {
                let sample = Double(base[frame]) / 32768.0
                square += sample * sample
            }
            return (square / Double(frames)).squareRoot()
        default:
            return 0
        }
    }
}

/// Reference-cell box for the one-shot converter input block. AVAudioConverter
/// invokes the block synchronously, so the box safely carries the non-Sendable
/// input buffer without capturing it directly in the @Sendable closure.
final class OnceBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var done = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

/// Buffer-by-buffer conversion into the analyzer format, mirroring the
/// prototype's converter.
enum AudioConverters {
    static func convert(
        buffer: AVAudioPCMBuffer, format source: AVAudioFormat,
        to target: AVAudioFormat, using converter: AVAudioConverter
    ) -> [AVAudioPCMBuffer]? {
        guard buffer.format == source, converter.inputFormat == source,
              converter.outputFormat == target else { return nil }
        if source == target { return [buffer] }
        let ratio = Double(target.sampleRate) / Double(source.sampleRate)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 2048
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            return nil
        }
        let box = OnceBox(buffer: buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if box.done {
                status.pointee = .noDataNow
                return nil
            }
            box.done = true
            status.pointee = .haveData
            return box.buffer
        }
        guard status != .error, error == nil else { return nil }
        return output.frameLength > 0 ? [output] : []
    }
}
