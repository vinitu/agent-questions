import Foundation

/// Errors shared by the CLI and the app. Mapping to CLI exit codes is documented
/// in the README; every case stays distinguishable.
public enum SessionError: Error, Equatable, Sendable, CustomStringConvertible {
    case sessionNotFound(String)
    case sessionAlreadyExists(String)
    case sessionBusy(String, pid: pid_t)
    case notTheWriter(String)
    case outputExists(String)
    case resultSessionMismatch(resultID: String, inputID: String)
    case resultShapeMismatch(detail: String)
    case storeError(String)
    case appNotInstalled(String)

    public var description: String {
        switch self {
        case .sessionNotFound(let id):
            return "No session with id '\(id)' exists in the local store."
        case .sessionAlreadyExists(let id):
            return "Session '\(id)' already exists; a session id is used once."
        case .sessionBusy(let id, let pid):
            return "Session '\(id)' is already held by the running process \(pid)."
        case .notTheWriter(let id):
            return "Session '\(id)' is held by another writer, refusing to write."
        case .outputExists(let path):
            return "Output file '\(path)' already exists; the result is only written once."
        case .resultSessionMismatch(let resultID, let inputID):
            return "Result session_id '\(resultID)' does not match session '\(inputID)'."
        case .resultShapeMismatch(let detail):
            return "The result does not match the source batch: \(detail)"
        case .storeError(let detail):
            return "Persistent session storage failed: \(detail)"
        case .appNotInstalled(let path):
            return "The Agent Questions app was not found at '\(path)'."
        }
    }
}

/// Persistent lifecycle of a session as stored in `session.json`.
public enum SessionState: String, Codable, Equatable, Sendable {
    /// Created by the launcher, the app has not taken over yet.
    case waiting
    /// The app holds the session and may be drafting.
    case drafting
    /// The user submitted the batch; the result is committed in the session dir.
    case complete
}

/// The committed result status if the session is complete.
public typealias CommittedStatus = ResultStatus

/// The on-disk session state next to `input.json`.
public struct SessionRecord: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sessionID: UUID
    public var inputDigest: String?
    public var resultDigest: String?
    /// Unique per launch, retained after a quick close so the waiter can
    /// distinguish a successful attachment from a process that never opened.
    public var attachmentID: UUID?

    public var allowsLegacySubmitted: Bool {
        state == .complete && inputDigest == nil && resultDigest == nil
    }
    public var state: SessionState
    /// The committed result status when `state == .complete`.
    public var resultStatus: CommittedStatus?
    /// Absolute destination the initiating agent asked for.
    public var outputPath: String
    /// Absolute path of the original input file, kept for provenance.
    public var inputPath: String
    public var createdAtUnix: Double
    public var updatedAtUnix: Double

    public init(sessionID: UUID, state: SessionState, resultStatus: CommittedStatus?,
                outputPath: String, inputPath: String, createdAtUnix: Double, updatedAtUnix: Double) {
        self.schemaVersion = exchangeSchemaVersion
        self.sessionID = sessionID
        self.state = state
        self.resultStatus = resultStatus
        self.outputPath = outputPath
        self.inputPath = inputPath
        self.createdAtUnix = createdAtUnix
        self.updatedAtUnix = updatedAtUnix
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case inputDigest = "input_digest"
        case resultDigest = "result_digest"
        case attachmentID = "attachment_id"
        case state
        case resultStatus = "result_status"
        case outputPath = "output_path"
        case inputPath = "input_path"
        case createdAtUnix = "created_at_unix"
        case updatedAtUnix = "updated_at_unix"
    }
}

/// Per-question draft state persisted while the interview is running.
public enum DraftEntryState: String, Codable, Equatable, Sendable {
    case unanswered
    /// Written by older builds for an unaccepted transcript; loads as answered.
    case draft
    case answered
    case skipped
    case withdrawn
}

public struct DraftEntry: Codable, Equatable, Sendable {
    public var state: DraftEntryState
    public var text: String?
    public var updatedAtUnix: Double
    /// File name (inside the session directory) of the latest local audio
    /// recording for playback and draft recovery; removed on submit/discard.
    public var audioFile: String?
    /// The answer button the user pressed (`yes`, `no` or a choice id).
    public var choiceID: String?
    /// A failed take must be reviewed even after closing and reopening.
    public var needsReview: Bool?
    /// A replacement is provisional until the final transcript arrives.
    public var takeInProgress: Bool?
    public var activeAudioFile: String?
    public var reviewDecision: Bool?
    public var pendingText: String?

    public init(state: DraftEntryState, text: String?, updatedAtUnix: Double,
                audioFile: String? = nil, choiceID: String? = nil) {
        self.state = state
        self.text = text
        self.updatedAtUnix = updatedAtUnix
        self.audioFile = audioFile
        self.choiceID = choiceID
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case text
        case updatedAtUnix = "updated_at_unix"
        case audioFile = "audio_file"
        case choiceID = "choice_id"
        case needsReview = "needs_review"
        case takeInProgress = "take_in_progress"
        case activeAudioFile = "active_audio_file"
        case reviewDecision = "review_decision"
        case pendingText = "pending_text"
    }
}

/// The autosaved draft, keyed by question id. Kept in the session directory and
/// separate from the final output path.
public struct SessionDraft: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sessionID: UUID
    public var entries: [String: DraftEntry]
    /// Input device uid chosen in the toolbar; kept across resumes while the
    /// device is still available. nil = system default.
    public var inputDeviceUID: String?

    public init(sessionID: UUID, entries: [String: DraftEntry] = [:],
                inputDeviceUID: String? = nil) {
        self.schemaVersion = exchangeSchemaVersion
        self.sessionID = sessionID
        self.entries = entries
        self.inputDeviceUID = inputDeviceUID
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case sessionID = "session_id"
        case entries
        case inputDeviceUID = "input_device_uid"
    }
}

/// The PID file is for discovery (including older launchers). The adjacent
/// guard has a stable inode and stays exclusively locked until release or exit.
public final class SessionLock: @unchecked Sendable {
    let fileURL: URL
    private let mutex = NSLock()
    private var descriptor: Int32 = -1

    public init(fileURL: URL) { self.fileURL = fileURL }

    private var readyURL: URL { fileURL.appendingPathExtension("ready") }

    /// The PID alone cannot prove ownership after a crash and PID reuse.
    public func liveHolder() -> pid_t? {
        let fd = open(fileURL.path + ".guard", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else { return nil }
        return markerPID()
    }

    private func markerPID() -> pid_t? {
        guard let data = try? Data(contentsOf: fileURL),
              let pid = parsePID(data), processIsAlive(pid) else { return nil }
        return pid
    }

    public func readyHolder() -> pid_t? {
        guard let pid = liveHolder(), let data = try? Data(contentsOf: readyURL),
              parsePID(data) == pid else { return nil }
        return pid
    }

    private func ownsCurrentGuard(_ fd: Int32) -> Bool {
        var held = stat(), current = stat()
        return fd >= 0 && fstat(fd, &held) == 0 && lstat(fileURL.path + ".guard", &current) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    public func checkOwnership() throws {
        try mutex.withLock {
            guard ownsCurrentGuard(descriptor), markerPID() == getpid() else {
                throw SessionError.notTheWriter(fileURL.lastPathComponent)
            }
        }
    }

    public func markReady() throws {
        mutex.lock()
        defer { mutex.unlock() }
        guard ownsCurrentGuard(descriptor) else { throw SessionError.notTheWriter(fileURL.lastPathComponent) }
        try AtomicFile.write(Data("\(getpid())\n".utf8), to: readyURL)
    }

    public func acquire() throws {
        mutex.lock()
        defer { mutex.unlock() }
        let pid = ProcessInfo.processInfo.processIdentifier
        guard descriptor == -1 else { throw SessionError.sessionBusy(fileURL.lastPathComponent, pid: pid) }
        let fd = open(fileURL.path + ".guard", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SessionError.storeError("Cannot open session lock (\(errno))") }
        do {
            // A liveHolder probe briefly holds LOCK_SH. Only fail after
            // giving concurrent readers a chance to release their descriptors.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.1
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else {
                    throw SessionError.storeError("Cannot lock session (\(errno))")
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    throw SessionError.sessionBusy(fileURL.lastPathComponent, pid: liveHolder() ?? 0)
                }
                usleep(2_000)
            }
            guard ownsCurrentGuard(fd) else { throw SessionError.notTheWriter(fileURL.lastPathComponent) }
            if unlink(readyURL.path) != 0 && errno != ENOENT {
                throw SessionError.storeError("Cannot clear old readiness marker")
            }
            try AtomicFile.write(Data("\(pid)\n".utf8), to: fileURL)
            descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }

    @discardableResult
    public func releaseIfMine() -> Bool {
        mutex.lock()
        defer { mutex.unlock() }
        guard descriptor >= 0 else { return false }
        defer {
            close(descriptor)
            descriptor = -1
        }
        guard ownsCurrentGuard(descriptor), markerPID() == getpid() else { return false }
        try? FileManager.default.removeItem(at: readyURL)
        do {
            try FileManager.default.removeItem(at: fileURL)
            return true
        } catch {
            return false
        }
    }

    deinit { releaseIfMine() }
}

func parsePID(_ data: Data) -> pid_t? {
    guard let text = String(data: data, encoding: .utf8),
          let line = text.split(separator: "\n").first,
          let pid = pid_t(line.trimmingCharacters(in: .whitespaces))
    else { return nil }
    return pid > 0 ? pid : nil
}

func processIsAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0
}
