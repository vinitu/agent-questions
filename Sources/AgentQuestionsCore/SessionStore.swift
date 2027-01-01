import CryptoKit
import Foundation

/// Writes that must never leave a partial file behind. Every persisted file in a
/// session is written through `AtomicFile`: the payload goes to a temporary file
/// in the same directory, then a rename over the destination completes the
/// commit. Permissions are restricted to the current user in every case.
public enum AtomicFile {
    /// Writes `data` to `url`, replacing any previous content atomically. The
    /// file ends up readable only by the current user.
    public static func write(_ data: Data, to url: URL, permissions: Int = 0o600,
                             replace: Bool = true) throws {
        let directory = url.deletingLastPathComponent()
        let temporaryURL = directory.appendingPathComponent(
            ".aq-\(UUID().uuidString)")

        guard FileManager.default.createFile(
            atPath: temporaryURL.path, contents: data,
            attributes: [.posixPermissions: permissions])
        else {
            throw SessionError.storeError(
                "cannot create temporary file at '\(temporaryURL.path)'")
        }
        do {
            // Set the mode before the atomic rename so a permission error can
            // never be reported after the destination has already changed.
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: temporaryURL.path)
            // RENAME_EXCL checks and publishes in one filesystem operation.
            let published = replace
                ? rename(temporaryURL.path, url.path)
                : renamex_np(temporaryURL.path, url.path, UInt32(RENAME_EXCL))
            if published != 0 {
                // Some volumes lack exclusive rename. A hard link also
                // publishes the complete file without replacing a winner.
                if !replace && (errno == ENOTSUP || errno == EINVAL) {
                    if link(temporaryURL.path, url.path) == 0 {
                        try? FileManager.default.removeItem(at: temporaryURL)
                        return
                    }
                }
                let code = errno
                if !replace && code == EEXIST { throw SessionError.outputExists(url.path) }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            if let error = error as? SessionError { throw error }
            throw SessionError.storeError("cannot commit '\(url.path)': \(error)")
        }
    }

    /// Encodes a `Codable` value and writes it atomically.
    public static func writeJSON<T: Encodable>(
        _ value: T, to url: URL, pretty: Bool = true, permissions: Int = 0o600
    ) throws {
        let encoder = JSONEncoder()
        if pretty { encoder.outputFormatting = [.prettyPrinted] }
        let data = try encoder.encode(value)
        try write(data, to: url, permissions: permissions)
    }

    /// Guarantees a directory exists; permissions are tightened to user-only
    /// only when this call creates the directory. Pre-existing directories
    /// (like /tmp as an output parent) are left as they are.
    public static func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return
        }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

/// Root of the on-disk session store:
/// `~/Library/Application Support/AgentQuestions/sessions/<uuid>/`.
///
/// The directory sits in the user's own Library, outside repositories and synced
/// folders by macOS convention. Everything below it is user-only (0700 dirs,
/// 0600 files).
public struct SessionStore: Sendable, Equatable {
    public let root: URL

    /// The default root is `~/Library/Application Support/AgentQuestions/sessions`.
    /// `$AGENT_QUESTIONS_STORE_DIR` overrides it exactly (the variable names the
    /// directory that holds per-session folders); an escape hatch for hermetic
    /// integration tests, not for regular use (the default keeps sessions in
    /// user-only storage outside repositories and synced folders).
    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let override = ProcessInfo.processInfo
            .environment["AGENT_QUESTIONS_STORE_DIR"], !override.isEmpty {
            self.root = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support")
            self.root = support.appendingPathComponent("AgentQuestions/sessions")
        }
    }

    public func sessionDirectory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    // MARK: Session files

    public func inputURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("input.json")
    }

    public func recordURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("session.json")
    }

    public func draftURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("draft.json")
    }

    public func resultURL(_ id: UUID) -> URL {
        sessionDirectory(id).appendingPathComponent("result.json")
    }

    public func appLock(_ id: UUID) -> SessionLock {
        SessionLock(fileURL: sessionDirectory(id).appendingPathComponent("app.lock"))
    }

    public func waitLock(_ id: UUID) -> SessionLock {
        SessionLock(fileURL: sessionDirectory(id).appendingPathComponent("wait.lock"))
    }

    // MARK: Existing sessions

    public func sessionExists(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: recordURL(id).path)
    }

    /// Row for the launcher picker: persistent state plus a draft glance.
    public struct SessionSummary: Equatable, Sendable {
        public let id: UUID
        public let state: SessionState
        public let resultStatus: ResultStatus?
        public let answered: Int
        public let skipped: Int
        public let drafts: Int
        public let updatedAtUnix: Double
    }

    public func listSummaries() throws -> [SessionSummary] {
        var rows: [SessionSummary] = []
        for id in try existingSessionIDs() {
            guard let record = try? loadRecord(id) else { continue }
            let draft = try? loadDraft(id)
            let entries: [String: DraftEntry] = draft?.entries ?? [:]
            rows.append(SessionSummary(
                id: id, state: record.state, resultStatus: record.resultStatus,
                answered: entries.values.filter { $0.state == .answered }.count,
                skipped: entries.values.filter { $0.state == .skipped }.count,
                drafts: entries.values.filter { $0.state == .draft }.count,
                updatedAtUnix: record.updatedAtUnix))
        }
        return rows.sorted { $0.updatedAtUnix > $1.updatedAtUnix }
    }

    public func existingSessionIDs() throws -> [UUID] {
        let contents = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])
        return contents.filter(\.hasDirectoryPath).compactMap {
            UUID(uuidString: $0.lastPathComponent)
        }
    }

    // MARK: Lifecycle

    /// Bind the original question order, references, button labels and prompts.
    package func inputDigest(_ input: SessionInput) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(SHA256.hash(data: try encoder.encode(input))).base64EncodedString()
    }

    /// Creates the session from validated input and keeps the original output
    /// destination in the state. Throws when the session id was already used.
    public func createSession(
        input: SessionInput, inputPath: String, outputPath: String
    ) throws -> SessionRecord {
        try AtomicFile.ensureDirectory(root)
        let directory = sessionDirectory(input.sessionID)
        let staging = root.appendingPathComponent(".creating-\(UUID().uuidString)", isDirectory: true)
        try AtomicFile.ensureDirectory(staging)
        defer { try? FileManager.default.removeItem(at: staging) }

        let now = Date().timeIntervalSince1970
        var record = SessionRecord(
            sessionID: input.sessionID, state: .waiting, resultStatus: nil,
            outputPath: outputPath, inputPath: inputPath,
            createdAtUnix: now, updatedAtUnix: now)

        record.inputDigest = try inputDigest(input)
        try AtomicFile.writeJSON(input, to: staging.appendingPathComponent("input.json"))
        try AtomicFile.writeJSON(SessionDraft(sessionID: input.sessionID), to: staging.appendingPathComponent("draft.json"))
        try AtomicFile.writeJSON(record, to: staging.appendingPathComponent("session.json"))
        // A directory rename can replace an empty orphan from an older
        // launcher, but never a nonempty directory (including a racing winner).
        guard rename(staging.path, directory.path) == 0 else {
            if errno == ENOTEMPTY || errno == EEXIST {
                throw SessionError.sessionAlreadyExists(input.sessionID.uuidString)
            }
            throw SessionError.storeError("Cannot publish session (\(errno))")
        }
        return record
    }

    private func checkIdentity(_ actual: UUID, _ version: Int, expected: UUID) throws {
        guard actual == expected, version == exchangeSchemaVersion else {
            throw SessionError.storeError("Mismatched session ID or unsupported schema")
        }
    }

    public func loadRecord(_ id: UUID) throws -> SessionRecord {
        let url = recordURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SessionError.sessionNotFound(id.uuidString)
        }
        do {
            let record = try decodeDocument(SessionRecord.self, from: Data(contentsOf: url))
            try checkIdentity(record.sessionID, record.schemaVersion, expected: id)
            guard (record.state == .complete) == (record.resultStatus != nil) else {
                throw SessionError.storeError("Inconsistent completion state")
            }
            return record
        } catch {
            throw SessionError.storeError("corrupt session state at '\(url.path)': \(error)")
        }
    }

    public func loadInput(_ id: UUID) throws -> SessionInput {
        do {
            let input = try decodeDocument(SessionInput.self, from: Data(contentsOf: inputURL(id)))
            try checkIdentity(input.sessionID, input.schemaVersion, expected: id)
            // Older releases persisted empty optional fields and false
            // withdrawal flags. Preserve them verbatim for existing sessions.
            try validateSessionInput(input, allowStoredDefaults: true)
            if let expected = try loadRecord(id).inputDigest, try inputDigest(input) != expected {
                throw SessionError.storeError("Source questions changed")
            }
            return input
        } catch {
            throw SessionError.storeError("corrupt input at '\(inputURL(id).path)': \(error)")
        }
    }

    public func loadDraft(_ id: UUID) throws -> SessionDraft {
        let url = draftURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if sessionExists(id) {
                let record = try loadRecord(id)
                guard record.state != .drafting && record.inputDigest == nil else {
                    throw SessionError.storeError("The saved draft is missing. Restore it before reopening.")
                }
            }
            return SessionDraft(sessionID: id)
        }
        do {
            let draft = try decodeDocument(SessionDraft.self, from: Data(contentsOf: url))
            try checkIdentity(draft.sessionID, draft.schemaVersion, expected: id)
            return draft
        } catch {
            throw SessionError.storeError("corrupt draft at '\(url.path)': \(error)")
        }
    }

    public func loadResult(_ id: UUID) throws -> SessionResult? {
        let url = resultURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let bytes = try Data(contentsOf: url)
            if let expected = try loadRecord(id).resultDigest,
               expected != Data(SHA256.hash(data: bytes)).base64EncodedString() {
                throw SessionError.storeError("Committed answers changed")
            }
            let result = try decodeDocument(SessionResult.self, from: bytes)
            try checkIdentity(result.sessionID, result.schemaVersion, expected: id)
            return result
        } catch {
            throw SessionError.storeError("corrupt result at '\(url.path)': \(error)")
        }
    }

    /// Removes a session that has never been opened by the app and holds no
    /// user content (no accepted answers, no draft). Used when the launcher
    /// fails to open the app so a retry does not hit a dead session id.
    public func removeWaitingSession(_ id: UUID) {
        let waiter = waitLock(id)
        let app = appLock(id)
        guard (try? waiter.acquire()) != nil else { return }
        defer { waiter.releaseIfMine() }
        guard (try? app.acquire()) != nil else { return }
        defer { app.releaseIfMine() }
        guard let record = try? loadRecord(id), record.state == .waiting,
              let draft = try? loadDraft(id), draft.entries.isEmpty,
              !FileManager.default.fileExists(atPath: resultURL(id).path),
              !FileManager.default.fileExists(atPath: sessionDirectory(id).appendingPathComponent("audio").path)
        else { return }
        // Unpublish in one operation. A late attachment cannot observe a
        // half-deleted draft or publish readiness during cleanup.
        let retired = root.appendingPathComponent(".unused-\(UUID().uuidString)")
        if rename(sessionDirectory(id).path, retired.path) == 0 {
            try? FileManager.default.removeItem(at: retired)
        }
    }

    public func updateRecord(_ record: SessionRecord) throws {
        var updated = record
        updated.updatedAtUnix = Date().timeIntervalSince1970
        try AtomicFile.writeJSON(updated, to: recordURL(updated.sessionID))
    }

    /// The app persists its draft; separate from any final output.
    public func saveDraft(_ draft: SessionDraft) throws {
        try AtomicFile.writeJSON(draft, to: draftURL(draft.sessionID))
    }

    /// Commits the final result of a completed interview. The caller must have
    /// validated the result against the session input; this persists it atomically
    /// and marks the record complete. The output destination is written by the
    /// waiting CLI, never here.
    public func commitResult(_ result: SessionResult, owner: SessionLock? = nil) throws {
        guard schemaAndIDMatch(result) else {
            throw SessionError.resultSessionMismatch(
                resultID: result.sessionID.uuidString, inputID: result.sessionID.uuidString)
        }
        var record = try loadRecord(result.sessionID)
        guard record.state != .complete else {
            throw SessionError.notTheWriter(result.sessionID.uuidString)
        }
        try validateSessionResult(result, against: loadInput(result.sessionID))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(result)
        record.resultDigest = Data(SHA256.hash(data: bytes)).base64EncodedString()
        try owner?.checkOwnership()
        try AtomicFile.write(bytes, to: resultURL(result.sessionID))
        try owner?.checkOwnership()
        record.state = .complete
        record.resultStatus = result.status
        try updateRecord(record)
    }

    func schemaAndIDMatch(_ result: SessionResult) -> Bool {
        guard result.schemaVersion == exchangeSchemaVersion,
              sessionExists(result.sessionID) else { return false }
        return true
    }

    /// An internal submission can outlive the waiter that delivers it.
    public func outputReady(_ record: SessionRecord) -> Bool {
        guard record.state == .complete, let result = try? loadResult(record.sessionID),
              record.resultStatus == result.status,
              let input = try? loadInput(record.sessionID),
              (try? validateSessionResult(result, against: input, allowLegacySubmittedUnanswered: record.allowsLegacySubmitted)) != nil,
              let bytes = try? Data(contentsOf: URL(fileURLWithPath: record.outputPath)),
              let delivered = try? decodeDocument(SessionResult.self, from: bytes)
        else { return false }
        return (try? sameDocument(delivered, result)) == true
    }

    /// Copies the committed result to the destination the agent asked for,
    /// atomically, after verifying the binding to the session input.
    public func exportResult(of record: SessionRecord, to destination: URL) throws -> SessionResult {
        let result = try loadResult(record.sessionID)
        guard let result else {
            throw SessionError.storeError("session is marked complete but has no result file")
        }
        guard record.state == .complete, record.resultStatus == result.status,
              try loadRecord(record.sessionID) == record else {
            throw SessionError.resultShapeMismatch(detail: "Session state does not match the committed result")
        }
        let input: SessionInput
        do { input = try loadInput(record.sessionID) }
        catch { throw SessionError.resultShapeMismatch(detail: "Cannot bind the result to its original input") }
        // Older app builds emitted `submitted` for a batch that could still
        // contain unanswered items. Preserve export compatibility for those
        // already completed sessions; new commits remain strict.
        try validateSessionResult(
            result, against: input, allowLegacySubmittedUnanswered: record.allowsLegacySubmitted)

        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw SessionError.outputExists(destination.path)
        }
        try AtomicFile.ensureDirectory(destination.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        try AtomicFile.write(try encoder.encode(result), to: destination, replace: false)
        return result
    }
}
