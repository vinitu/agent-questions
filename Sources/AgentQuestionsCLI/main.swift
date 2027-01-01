import AppKit
import Darwin
import Foundation
import AgentQuestionsCore

// Exit codes are documented in the README:
// 0   success
// 64  EX_USAGE        bad arguments
// 65  EX_DATAERR      invalid session input
// 66  EX_NOINPUT      missing input file or unknown session
// 69  EX_UNAVAILABLE  the app bundle is missing or failed to launch
// 70  EX_SOFTWARE     unexpected internal error
// 73  EX_CANTCREAT    session exists, another writer holds it, or output exists
// 74  EX_IOERR        a write failed
// 75  EX_TEMPFAIL     the window closed or the wait timed out
// 130 cancelled by signal; the session stays resumable

let defaultTimeoutSeconds = 3600.0

let usage = """
Usage: agent-questions <command> [options]

Commands:
  run --input <questions.json> --output <answers.json> [--timeout <seconds>]
      Validate the question batch, create the session, open the app and wait
      for the user to submit the reviewed answers. On success the result is
      written atomically to the output path. The original output path is kept
      with the session, so a timed-out wait can be resumed later.
  resume <session-id> [--timeout <seconds>]
      Find an existing session by id and wait on its original output
      destination. Reopen an unfinished session when no interview is active.
  status <session-id>
      Print one machine-readable line describing the session state.
  --help, -h        Show this help.
  --version         Print the release version of the app this CLI launches.

Exit codes:
  0 success; 64 bad arguments; 65 invalid input; 66 unknown session or missing
  input file; 69 app missing or failed to launch; 70 internal error;
  73 session or output already exists, or another writer holds the session;
  74 write failure; 75 window closed or wait timed out; 130 cancelled by signal.

A cancelled or timed-out wait leaves the session and its draft resumable.
The output file is written exactly once, only after explicit submission.
"""

// MARK: - argument helpers

func exitWithUsage(_ message: String) -> Never {
    let text = "\(message)\n\n\(usage)\n"
    FileHandle.standardError.write(Data(text.utf8))
    exit(EX_USAGE)
}

func expandPath(_ path: String) -> String {
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") {
        return (expanded as NSString).standardizingPath
    }
    let cwd = FileManager.default.currentDirectoryPath as NSString
    return cwd.appendingPathComponent(expanded) as String
}

func parseID(_ raw: String?, for command: String) -> UUID {
    guard let raw, let id = UUID(uuidString: raw) else {
        exitWithUsage("\(command) needs a valid session id.")
    }
    return id
}

func parseTimeout(_ raw: String?) -> Double {
    guard let raw else { return defaultTimeoutSeconds }
    guard let seconds = Double(raw), seconds.isFinite, seconds > 0, seconds < Double(Int.max) else {
        exitWithUsage("--timeout must be a positive number of seconds, got '\(raw)'.")
    }
    return seconds
}

func parseRunArguments(_ arguments: [String]) -> (input: String, output: String, timeout: Double) {
    let flags: Set<String> = ["--input", "--output", "--timeout"]
    var values: [String: String] = [:]
    var args = arguments.makeIterator()
    while let name = args.next() {
        guard flags.contains(name) else { exitWithUsage("Unknown argument for run.") }
        guard values[name] == nil else { exitWithUsage("\(name) may be given once.") }
        guard let value = args.next(), !value.isEmpty, !flags.contains(value) else {
            exitWithUsage("\(name) needs an argument.")
        }
        values[name] = value
    }
    guard let input = values["--input"], let output = values["--output"] else {
        exitWithUsage("run requires --input and --output.")
    }
    return (input, output, parseTimeout(values["--timeout"]))
}

// MARK: - cancellation

/// Set by the signal handler (async-signal-safe single store) and checked by
/// the wait loop. `usleep` returns early on the interrupt, so cancellation is
/// seen within milliseconds.
nonisolated(unsafe) var cancelRequested: Int32 = 0

private func handleSignal(_ sig: Int32) {
    cancelRequested = 1
}

func installSignalHandlers() {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, handleSignal)
    }
}

// MARK: - waiting

enum WaitOutcome {
    case submitted(record: SessionRecord)
    case cancelled
}

/// Polls the session until it is complete, the wait is cancelled, or the
/// countdown expires. The session and its draft survive every non-success exit.
func waitForSession(_ id: UUID, store: SessionStore, timeout: Double) -> WaitResult {
    installSignalHandlers()
    let start = Date()

    while true {
        if cancelRequested != 0 { return .cancelled }
        do {
            let record = try store.loadRecord(id)
            if record.state == .complete {
                guard try store.loadResult(id) != nil else {
                    exitWithFailure(.writeFailure)
                }
                return .completed(record)
            }
        } catch let error as SessionError {
            if case .sessionNotFound = error {
                exitWithFailure(.unknownSession(id.uuidString))
            }
            exitWithFailure(.internalError(error))
        } catch {
            exitWithFailure(.internalError(error))
        }
        if store.appLock(id).readyHolder() == nil {
            // The app may have submitted between the first read and unlock.
            if let latest = try? store.loadRecord(id), latest.state == .complete {
                return .completed(latest)
            }
            return .closed
        }
        if Date().timeIntervalSince(start) >= timeout { return .timedOut }
        usleep(500_000)
    }
}

enum WaitResult {
    case completed(SessionRecord)
    case closed
    case cancelled
    case timedOut
}

// MARK: - failures

enum Failure {
    case invalidInput(ValidationError, question: Int? = nil)
    case missingInput(String)
    case unknownSession(String)
    case sessionExists(String)
    case outputExists(String)
    case busy(String, pid: pid_t)
    case writeFailure
    case appUnavailable(String)
    case timedOut(String)
    case internalMessage(String)
    case internalError(Error)
}

// stderr may be redirected into an agent log. Never include a coding path,
// a question identifier or a value supplied by the batch in diagnostics.
func diagnostic(_ error: ValidationError) -> String {
    switch error {
    case .duplicateQuestionID: return "Duplicate question id."
    case .duplicateChoiceID: return "Duplicate choice id."
    case .invalidChoice: return "Invalid choice."
    case .invalidButton: return "Invalid button."
    case .tooManyChoices: return "Too many choices."
    case .emptyTitle: return "Empty question title."
    case .unsupportedLocale: return "Unsupported locale."
    case .malformedJSON: return "Invalid JSON or unreadable input."
    case .tooLarge: return "Input exceeds the size limit."
    case .limitExceeded(let field, _, _): return "Field \(field) exceeds the size limit."
    default: return error.description
    }
}

func exitWithFailure(_ failure: Failure) -> Never {
    let code: Int32
    let message: String
    var conflict: [String: String] = [:]
    switch failure {
    case .invalidInput(let error, let question):
        code = EX_DATAERR
        message = (question.map { "Question \($0). " } ?? "") + diagnostic(error)
    case .missingInput(let path):
        code = EX_NOINPUT
        message = "Input file not found: \(path)"
    case .unknownSession(let id):
        code = EX_NOINPUT
        message = "No session with id '\(id)'. Use agent-questions run to create one."
    case .sessionExists(let id):
        conflict = ["error": "session_exists", "session_id": id]
        code = EX_CANTCREAT
        message = "Session '\(id)' already exists. Use resume or status instead of run."
    case .outputExists(let path):
        conflict = ["error": "output_exists"]
        code = EX_CANTCREAT
        message = "Output '\(path)' already exists; a result is only written once. "
            + "Pick a different --output or delete the file deliberately."
    case .busy(let id, let pid):
        conflict = ["error": "busy", "session_id": id]
        code = EX_CANTCREAT
        message = "Interview busy (process \(pid)). Check status for requested session \(id). "
            + "If status returns 66 after a busy run, retry run with the same input and output once free."
    case .writeFailure:
        code = EX_IOERR
        message = "Session or output I/O failed. Check the destination and free space, then resume the saved session if present."
    case .appUnavailable(let detail):
        code = EX_UNAVAILABLE
        message = detail
    case .timedOut(let id):
        code = EX_TEMPFAIL
        message = """
        Timed out before the session '\(id)' was submitted. \
        The draft is kept; resume with: agent-questions resume \(id)
        """
    case .internalMessage(let detail):
        code = EX_SOFTWARE
        message = detail
    case .internalError:
        code = EX_SOFTWARE
        message = "Invalid session state or result. Check the original session before retrying."
    }
    if !conflict.isEmpty {
        conflict["message"] = message
        if let json = try? JSONEncoder().encode(conflict) {
            FileHandle.standardError.write(json + Data([10]))
            exit(code)
        }
    }
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(code)
}

// MARK: - launching the app

/// Locates the signed app bundle for launching. `$AGENT_QUESTIONS_APP_BUNDLE`
/// wins, then a bundle next to the repository (`dist/`), then per-user and
/// system application installations.
func locateAppBundle() -> URL? {
    if let override = ProcessInfo.processInfo.environment["AGENT_QUESTIONS_APP_BUNDLE"],
       !override.isEmpty {
        let url = URL(fileURLWithPath: expandPath(override))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    let candidates = [
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/Agent Questions.app"),
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Agent Questions.app"),
        URL(fileURLWithPath: "/Applications/Agent Questions.app"),
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
}

/// The release version of the CLI and app pair. `make app` writes it from the
/// git tag into the bundle's Info.plist; the CLI reports the bundle it would
/// launch, because the two are built and shipped together.
func releaseVersion() -> String {
    guard let bundle = locateAppBundle(),
          let info = NSDictionary(
              contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
          let version = info["CFBundleShortVersionString"] as? String,
          !version.isEmpty
    else { return "unknown (no Agent Questions.app found)" }
    return version
}

func launchApp(for sessionID: UUID) async throws {
    guard let bundle = locateAppBundle() else {
        throw SessionError.appNotInstalled(
            "no Agent Questions.app in dist/, ~/Applications, /Applications "
                + "or $AGENT_QUESTIONS_APP_BUNDLE")
    }
    let binary = bundle.appendingPathComponent("Contents/MacOS/AgentQuestions")
    guard FileManager.default.fileExists(atPath: binary.path) else {
        throw SessionError.appNotInstalled(bundle.path)
    }

    // Serialize discovery and launch across different session IDs. After
    // attach the app's own guard takes over, including while its draft loads.
    let store = SessionStore()
    let launch = SessionLock(fileURL: store.root.appendingPathComponent("launch.lock"))
    try launch.acquire()
    defer { launch.releaseIfMine() }
    if try store.loadRecord(sessionID).state == .complete { return }
    for id in try store.existingSessionIDs() {
        guard let holder = store.appLock(id).liveHolder(),
              (try? store.loadRecord(id).state) != .complete else { continue }
        if id == sessionID, store.appLock(id).readyHolder() == holder { return }
        throw SessionError.sessionBusy(id.uuidString, pid: holder)
    }

    guard let bundleIdentifier = Bundle(url: bundle)?.bundleIdentifier else {
        throw SessionError.appNotInstalled("missing bundle identifier in \(bundle.path)")
    }
    if let existing = NSWorkspace.shared.runningApplications.first(where: {
        $0.bundleIdentifier == bundleIdentifier && !$0.isTerminated
    }) {
        // A successful submission releases the session lock before the app
        // process exits. Give that short termination window a chance to finish
        // so an immediately following run does not reject a completed app.
        let terminationDeadline = Date().addingTimeInterval(3)
        func isExistingProcessRunning() -> Bool {
            if kill(existing.processIdentifier, 0) == 0 { return true }
            return errno != ESRCH
        }
        while isExistingProcessRunning() && Date() < terminationDeadline {
            if cancelRequested != 0 { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if cancelRequested != 0 { return }
        guard !isExistingProcessRunning() else {
            throw SessionError.appNotInstalled(
                "Agent Questions is already open without an active interview (pid \(existing.processIdentifier)); close its window and retry")
        }
    }

    let configuration = NSWorkspace.OpenConfiguration()
    // A terminating instance can remain registered with LaunchServices
    // after its PID disappears. It cannot consume new launch arguments.
    configuration.createsNewApplicationInstance = true
    let attachmentID = UUID()
    configuration.arguments = ["--session", sessionID.uuidString, "--attachment", attachmentID.uuidString]
    if let storeDirectory = ProcessInfo.processInfo.environment["AGENT_QUESTIONS_STORE_DIR"] {
        var environment = ["AGENT_QUESTIONS_STORE_DIR": storeDirectory]
        if ProcessInfo.processInfo.environment["AGENT_QUESTIONS_DISABLE_AUTO_LISTEN"] == "1" {
            environment["AGENT_QUESTIONS_DISABLE_AUTO_LISTEN"] = "1"
        }
        configuration.environment = environment
    }

    let application: NSRunningApplication
    do {
        application = try await NSWorkspace.shared.openApplication(
            at: bundle, configuration: configuration)
    } catch {
        throw SessionError.appNotInstalled("cannot open \(bundle.path): \(error)")
    }

    // LaunchServices may report a successful process launch before the app has
    // parsed --session or claimed the session. Do not start the long wait until
    // that attachment is visible in the shared store.
    let deadline = Date().addingTimeInterval(30)
    while Date() < deadline {
        if cancelRequested != 0 { return }
        // The per-launch receipt is written after readiness. A PID marker
        // alone can be visible while the final store write is still pending.
        if let record = try? store.loadRecord(sessionID),
           record.state == .complete || record.attachmentID == attachmentID {
            return
        }
        if application.isTerminated {
            // The interview may have opened and closed between the last
            // readiness check and this termination observation.
            if let final = try? store.loadRecord(sessionID),
               final.state == .complete || final.attachmentID == attachmentID { return }
            throw SessionError.appNotInstalled(
                "Agent Questions quit before attaching to session \(sessionID.uuidString)")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    if cancelRequested != 0 { return }
    throw SessionError.appNotInstalled(
        "Agent Questions launched but did not attach to session \(sessionID.uuidString)")
}

// MARK: - completion printing

func printCompletion(_ result: SessionResult) {
    let answered = result.items.filter { $0.answerState == .answered }.count
    let skipped = result.items.filter { $0.answerState == .skipped }.count
    let unanswered = result.items.filter { $0.answerState == .unanswered }.count
    let withdrawn = result.items.filter { $0.answerState == .withdrawn }.count
    print("Session \(result.sessionID.uuidString) \(result.status.rawValue): "
        + "answered \(answered), skipped \(skipped), unanswered \(unanswered), "
        + "withdrawn \(withdrawn)")
}

// MARK: - commands

func finishWaiting(_ waitResult: WaitResult, record: SessionRecord,
                   store: SessionStore, waitLock: SessionLock) -> Never {
    switch waitResult {
    case .completed(let completedRecord):
        let destination = URL(fileURLWithPath: completedRecord.outputPath)
        do {
            let result = try store.exportResult(of: completedRecord, to: destination)
            waitLock.releaseIfMine()
            printCompletion(result)
            exit(0)
        } catch let error as SessionError {
            waitLock.releaseIfMine()
            if case .outputExists(let path) = error {
                exitWithFailure(.outputExists(path))
            }
            if case .storeError = error { exitWithFailure(.writeFailure) }
            exitWithFailure(.internalError(error))
        } catch let error as ValidationError {
            waitLock.releaseIfMine()
            exitWithFailure(.internalError(error))
        } catch {
            waitLock.releaseIfMine()
            exitWithFailure(.writeFailure)
        }
    case .closed:
        waitLock.releaseIfMine()
        FileHandle.standardError.write(Data("Interview closed. Resume with: agent-questions resume \(record.sessionID.uuidString)\n".utf8))
        exit(EX_TEMPFAIL)
    case .cancelled:
        waitLock.releaseIfMine()
        let text = """
        Cancelled before the session '\(record.sessionID.uuidString)' was submitted. \
        The draft is kept; check it with: agent-questions status \(record.sessionID.uuidString)
        """
        FileHandle.standardError.write(Data(text.utf8))
        exit(130)
    case .timedOut:
        waitLock.releaseIfMine()
        exitWithFailure(.timedOut(record.sessionID.uuidString))
    }
}

func checkDestination(_ outputURL: URL) {
    var info = stat()
    if lstat(outputURL.path, &info) == 0 { exitWithFailure(.outputExists(outputURL.path)) }
    guard errno == ENOENT else { exitWithFailure(.writeFailure) }
    do {
        try AtomicFile.ensureDirectory(outputURL.deletingLastPathComponent())
        guard FileManager.default.isWritableFile(atPath: outputURL.deletingLastPathComponent().path) else {
            exitWithFailure(.writeFailure)
        }
    } catch { exitWithFailure(.writeFailure) }
}

func runCommand(_ arguments: [String]) async -> Never {
    let (inputArgument, outputArgument, timeout) = parseRunArguments(arguments)
    let inputURL = URL(fileURLWithPath: expandPath(inputArgument))
    let outputURL = URL(fileURLWithPath: expandPath(outputArgument))
    let store = SessionStore()

    guard FileManager.default.fileExists(atPath: inputURL.path) else {
        exitWithFailure(.missingInput(inputURL.path))
    }

    let input: SessionInput
    var question: Int?
    do {
        input = try loadSessionInput(from: inputURL) { question = $0 }
    } catch let error as ValidationError {
        exitWithFailure(.invalidInput(error, question: question))
    } catch {
        exitWithFailure(.invalidInput(.malformedJSON(String(describing: error))))
    }

    checkDestination(outputURL)

    let record: SessionRecord
    do {
        record = try store.createSession(
            input: input, inputPath: inputURL.path, outputPath: outputURL.path)
    } catch let error as SessionError {
        switch error {
        case .sessionAlreadyExists:
            exitWithFailure(.sessionExists(input.sessionID.uuidString))
        case .storeError:
            exitWithFailure(.writeFailure)
        default:
            exitWithFailure(.internalError(error))
        }
    } catch {
        exitWithFailure(.writeFailure)
    }

    let waitLock = store.waitLock(input.sessionID)
    do {
        try waitLock.acquire()
    } catch let error as SessionError {
        if case .sessionBusy(_, let pid) = error {
            exitWithFailure(.busy(input.sessionID.uuidString, pid: pid))
        }
        exitWithFailure(.writeFailure)
    } catch {
        exitWithFailure(.writeFailure)
    }

    installSignalHandlers()
    do {
        try await launchApp(for: input.sessionID)
    } catch let error as SessionError {
        if cancelRequested != 0 {
            finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
        }
        waitLock.releaseIfMine()
        store.removeWaitingSession(input.sessionID)
        if case .storeError = error { exitWithFailure(.writeFailure) }
        if case .sessionBusy(_, let pid) = error { exitWithFailure(.busy(input.sessionID.uuidString, pid: pid)) }
        exitWithFailure(.appUnavailable(String(describing: error)))
    } catch {
        if cancelRequested != 0 {
            finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
        }
        waitLock.releaseIfMine()
        store.removeWaitingSession(input.sessionID)
        exitWithFailure(.internalError(error))
    }
    if cancelRequested != 0 {
        finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
    }

    print("Session \(input.sessionID.uuidString) created for \(input.questions.count) "
        + "questions; waiting for the app to submit (timeout \(timeout)s).")

    finishWaiting(
        waitForSession(input.sessionID, store: store, timeout: timeout),
        record: record, store: store, waitLock: waitLock)
}

func resumeCommand(_ arguments: [String]) async -> Never {
    var rawID: String?
    var rawTimeout: String?
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--timeout" {
            guard index + 1 < arguments.count else {
                exitWithUsage("--timeout needs a seconds argument.")
            }
            guard rawTimeout == nil else { exitWithUsage("--timeout may be given once.") }
            rawTimeout = arguments[index + 1]
            _ = parseTimeout(rawTimeout)
            index += 2
        } else if argument.hasPrefix("-") {
            exitWithUsage("Unknown option '\(argument)' for resume.")
        } else {
            guard rawID == nil else { exitWithUsage("resume needs exactly one session id.") }
            rawID = argument
            index += 1
        }
    }
    let id = parseID(rawID, for: "resume")
    let timeout = parseTimeout(rawTimeout)
    let store = SessionStore()

    let record: SessionRecord
    do {
        record = try store.loadRecord(id)
    } catch let error as SessionError {
        if case .sessionNotFound = error {
            exitWithFailure(.unknownSession(id.uuidString))
        }
        exitWithFailure(.internalError(error))
    } catch {
        exitWithFailure(.internalError(error))
    }

    checkDestination(URL(fileURLWithPath: record.outputPath))
    let waitLock = store.waitLock(id)
    do {
        try waitLock.acquire()
    } catch let error as SessionError {
        if case .sessionBusy(_, let pid) = error {
            exitWithFailure(.busy(id.uuidString, pid: pid))
        }
        exitWithFailure(.writeFailure)
    } catch {
        exitWithFailure(.writeFailure)
    }

    installSignalHandlers()
    if record.state != .complete, store.appLock(id).readyHolder() == nil {
        do {
            try await launchApp(for: id)
        } catch let error as SessionError {
            if cancelRequested != 0 {
                finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
            }
            waitLock.releaseIfMine()
            if case .storeError = error { exitWithFailure(.writeFailure) }
            if case .sessionBusy(_, let pid) = error { exitWithFailure(.busy(id.uuidString, pid: pid)) }
            exitWithFailure(.appUnavailable(String(describing: error)))
        } catch {
            if cancelRequested != 0 {
                finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
            }
            waitLock.releaseIfMine()
            exitWithFailure(.internalError(error))
        }
    }
    if cancelRequested != 0 {
        finishWaiting(.cancelled, record: record, store: store, waitLock: waitLock)
    }

    print("Waiting again for session \(id.uuidString) "
        + "(destination \(record.outputPath), timeout \(timeout)s).")
    finishWaiting(
        waitForSession(id, store: store, timeout: timeout),
        record: record, store: store, waitLock: waitLock)
}

func statusCommand(_ arguments: [String]) -> Never {
    for argument in arguments {
        if argument.hasPrefix("-") {
            exitWithUsage("Unknown option '\(argument)' for status.")
        }
    }
    guard arguments.count == 1 else {
        exitWithUsage("status needs exactly one session id.")
    }
    let id = parseID(arguments.first, for: "status")
    let store = SessionStore()

    let record: SessionRecord
    do {
        record = try store.loadRecord(id)
    } catch let error as SessionError {
        if case .sessionNotFound = error {
            exitWithFailure(.unknownSession(id.uuidString))
        }
        exitWithFailure(.internalError(error))
    } catch {
        exitWithFailure(.internalError(error))
    }

    var state: String
    var pid: pid_t?
    if record.state == .complete {
        state = record.resultStatus?.rawValue ?? "submitted"
    } else if let holder = store.appLock(id).readyHolder() {
        state = "drafting"
        pid = holder
    } else {
        state = "waiting"
    }

    let payload: [String: Any?] = [
        "session_id": id.uuidString,
        "state": state,
        "result_status": record.resultStatus?.rawValue,
        "output_path": record.outputPath,
        "output_ready": store.outputReady(record),
        "legacy_submitted": record.allowsLegacySubmitted && record.resultStatus == .submitted,
        "holder_pid": pid == nil ? nil : Int(pid!),
    ]
    guard let data = try? JSONSerialization.data(
        withJSONObject: payload, options: [.sortedKeys]) else {
        exitWithFailure(.internalMessage("status encoding failed"))
    }
    print(String(data: data, encoding: .utf8) ?? "\(state)")
    exit(0)
}

// MARK: - dispatch

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case nil, "--help", "-h":
    print(usage)
case "--version":
    print("agent-questions \(releaseVersion())")
case "run":
    await runCommand(Array(arguments.dropFirst()))
case "resume":
    await resumeCommand(Array(arguments.dropFirst()))
case "status":
    statusCommand(Array(arguments.dropFirst()))
default:
    exitWithUsage("Unknown arguments.")
}
