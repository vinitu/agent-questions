import AppKit
import AVFoundation
import Foundation
import AgentQuestionsCore

// Fewer-actions interview:
//   The microphone opens by itself on a question that has no answer, and the
//   transcript shows while the user speaks. Enter keeps what was said and moves
//   on. Keys 1…6 pick an answer button, a letter starts typing, Backspace
//   withdraws the question, Escape drops the current take, Command-Return sends.
// Answers autosave. A failed replacement requires confirmation before submission.
// Every take stays bound to the question that started it, so moving on while
// the final text is still on its way is safe.

/// What the window shows for the selected row.
package enum InterviewStage: String, Equatable {
    case ready          // no answer, microphone off
    case starting       // the microphone is starting
    case recording      // listening; the live transcript is shown
    case transcribing   // the final text of the take is on its way
    case answered       // the question has an answer
    case withdrawn      // the user withdrew the question
    case failed         // the last take on this question failed or heard nothing
    case editing        // the answer field has the keyboard
    case review         // the final check row is selected
    case sending
}

/// One key hint of the footer.
package struct InterviewHint: Equatable, Identifiable, Sendable {
    package let key: String
    package let verb: String
    package var id: String { key + verb }

    package init(_ key: String, _ verb: String) {
        self.key = key
        self.verb = verb
    }
}

/// Keeps the app lock transactional with the first session-record update.
/// Callers can safely retry attachment if persistence fails.
package func withSessionAppLock<T>(
    store: SessionStore, sessionID: UUID, operation: (SessionLock) throws -> T
) throws -> (SessionLock, T) {
    let lock = store.appLock(sessionID)
    try lock.acquire()
    do {
        return (lock, try operation(lock))
    } catch {
        lock.releaseIfMine()
        throw error
    }
}

/// The user default that turns off the microphone opening by itself:
/// `defaults write com.vinitu.agentquestions AutoListen -bool false`.
package let autoListenDefaultsKey = "AutoListen"

/// The user default that lets the microphone open by itself on questions with
/// answer buttons too. Off by default: a key answers such a question, and an
/// open microphone there only picks up the room.
/// `defaults write com.vinitu.agentquestions AutoListenOnButtons -bool true`.
package let autoListenOnButtonsDefaultsKey = "AutoListenOnButtons"

@MainActor
package final class SessionViewModel: ObservableObject {
    package enum InterviewPhase: Equatable {
        case loading
        case interviewing
        case finished(ResultStatus)
        case failed(String)
    }
    @Published package private(set) var phase: InterviewPhase = .loading
    /// Speech capture for this session; created in prepare before first use.
    @Published package var speech: (any SpeechCapturing)?
    @Published package private(set) var stage: InterviewStage = .ready
    /// Whether the answer field owns the keyboard.
    @Published package private(set) var isEditing = false
    /// Bumped when the editor must take focus with the cursor at the end.
    @Published package private(set) var editorFocusRequest = 0
    @Published package private(set) var texts: [String: String] = [:]
    @Published package private(set) var progress: [String: QuestionProgress] = [:]
    /// The answer button pressed per question (`yes`, `no` or a choice id).
    @Published package private(set) var choices: [String: String] = [:]
    @Published package private(set) var activeIndex = 0
    @Published package private(set) var isSubmissionSelected = false
    /// The live transcript of the current take and the question it belongs to.
    @Published package private(set) var liveText = ""
    @Published package private(set) var liveQuestionID: String?
    /// The footer: one status line and the key hints for the current state.
    @Published package private(set) var statusText = ""
    @Published package private(set) var statusIsError = false
    @Published package private(set) var hints: [InterviewHint] = []
    /// Whether the microphone opens by itself on a question without an answer.
    /// Space turns it off (pause) and on again.
    @Published package private(set) var autoListen: Bool
    /// Whether the microphone also opens by itself on questions with buttons.
    private let autoListenOnButtons: Bool
    /// The failure of the last take and the question it happened on.
    @Published package private(set) var failureHint = ""
    private var failureQuestionID: String?
    @Published package private(set) var reviewRequired = Set<String>()
    private var recoveryFiles: [String: String] = [:]
    private var supersededAudio = Set<String>()
    private var queuedMicrophone: String?
    private var decisionReview = Set<String>()
    private var activeAudioFile: String?
    private var windowVisible = true
    @Published package private(set) var writerLost = false
    private var firstReview: Int? {
        questions.firstIndex { reviewRequired.contains($0.id) }
    }
    private func revealReview() {
        guard let index = firstReview else { return }
        if isEditing { leaveEditing(refresh: false) }
        activeIndex = index
        isSubmissionSelected = false
        refreshStage()
    }

    package private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?
    private var appLock: SessionLock?
    private var closedWithoutSubmission = false
    private var closeCompletions: [(Bool) -> Void] = []
    private var committing = false
    private var commitFailed = false
    private var saveFailed = false

    /// The question whose next transcript is accepted; nil drops late results.
    private var takeQuestionID: String?
    private var takeDidRecord = false
    private var takeHadSpeech = false
    /// A question where the microphone must not open by itself again until the
    /// user leaves it (silence, a dropped take, typing).
    private var autoListenBlockedFor: String?
    /// Keys typed while a take was finishing; nil when there are none.
    private struct PendingEdit {
        let id: String
        var text: String
        var dismissed = false
    }
    private var pendingTyping: PendingEdit?
    private var awaitingEditor: Bool {
        guard let pendingTyping, !pendingTyping.dismissed else { return false }
        return currentQuestion?.id == pendingTyping.id
    }
    private var pendingCommit = false
    /// Set while one action changes the selection and the take together, so a
    /// synchronous speech callback cannot reopen the microphone in between.
    private var transitioning = false

    let store: SessionStore
    package let keyboard: any KeyboardRouting
    private let makeSpeech: (SessionStore, UUID) -> any SpeechCapturing
    private let terminate: () -> Void
    private let resignFocus: () -> Void

    package init(
        store: SessionStore = SessionStore(),
        keyboard: any KeyboardRouting = KeyboardRouter(),
        makeSpeech: ((SessionStore, UUID) -> any SpeechCapturing)? = nil,
        terminate: @escaping () -> Void = { NSApp.terminate(nil) },
        resignFocus: @escaping () -> Void = { NSApp.keyWindow?.makeFirstResponder(nil) },
        autoListen: Bool = UserDefaults.standard.object(forKey: autoListenDefaultsKey) as? Bool ?? true,
        autoListenOnButtons: Bool = UserDefaults.standard.bool(forKey: autoListenOnButtonsDefaultsKey)
    ) {
        self.store = store
        self.keyboard = keyboard
        self.makeSpeech = makeSpeech ?? { SpeechCaptureController(store: $0, sessionID: $1) }
        self.terminate = terminate
        self.resignFocus = resignFocus
        self.autoListen = autoListen
        self.autoListenOnButtons = autoListenOnButtons
    }

    // MARK: loading

    package func prepare(sessionID id: UUID, attachmentID: UUID? = nil, visible: Bool = true) {
        windowVisible = visible
        do {
            // Read the draft and check completion under the same lock we
            // keep through the last save. A competing opener owns its own FD.
            guard store.sessionExists(id) else { throw SessionError.sessionNotFound(id.uuidString) }
            let (lock, loaded) = try withSessionAppLock(store: store, sessionID: id) { owner in
                var record = try store.loadRecord(id)
                guard record.state != .complete else { return nil as (SessionInput, SessionDraft, String)? }
                let input = try store.loadInput(id)
                var draft = try store.loadDraft(id)
                guard Set(draft.entries.keys).isSubset(of: Set(input.questions.map(\.id))) else {
                    throw SessionError.storeError("Draft contains unknown questions")
                }
                if record.inputDigest == nil {
                    // Older sessions cannot prove which prompts were displayed.
                    // Persist review flags before pinning the current source.
                    for (key, entry) in draft.entries where entry.state != .unanswered {
                        if draft.entries[key]?.needsReview != true {
                            draft.entries[key]?.reviewDecision = true
                            draft.entries[key]?.needsReview = true
                        }
                    }
                    try owner.checkOwnership()
                    try store.saveDraft(draft)
                    record.inputDigest = try store.inputDigest(input)
                }
                record.state = .drafting
                try owner.checkOwnership()
                try store.updateRecord(record)
                return (input, draft, record.outputPath)
            }
            guard let (input, draft, path) = loaded else {
                lock.releaseIfMine()
                terminate()
                return
            }
            appLock = lock
            self.input = input
            outputPath = path
            for question in input.questions {
                let entry = draft.entries[question.id]
                let interrupted = entry?.takeInProgress == true || entry?.pendingText != nil
                if interrupted || entry?.needsReview == true {
                    reviewRequired.insert(question.id)
                    if !interrupted && entry?.reviewDecision == true { decisionReview.insert(question.id) }
                    recoveryFiles[question.id] = entry?.audioFile
                    if let file = entry?.activeAudioFile,
                       let url = audioURL(file, in: id),
                       let audio = try? AVAudioFile(forReading: url), audio.length > 0 {
                        if let prior = recoveryFiles.updateValue(file, forKey: question.id), prior != file {
                            supersededAudio.insert(prior)
                        }
                    }
                }
                let text = appending(entry?.pendingText ?? "", to: entry?.text ?? "")
                let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                texts[question.id] = text
                if interrupted {
                    progress[question.id] = hasText ? .answered : .unanswered
                    choices[question.id] = matchingChoice(entry?.choiceID, question: question, text: text)
                    continue
                }
                switch entry?.state {
                case .answered, .draft:
                    // An older build's unaccepted draft is an answer now.
                    progress[question.id] = hasText ? .answered : .unanswered
                    choices[question.id] = matchingChoice(entry?.choiceID, question: question, text: text)
                case .skipped: progress[question.id] = .skipped
                case .withdrawn:
                    choices[question.id] = matchingChoice(entry?.choiceID, question: question, text: text)
                    progress[question.id] = question.canWithdraw ? .withdrawn
                        : (hasText ? .answered : .unanswered)
                default: progress[question.id] = .unanswered
                }
            }

            let controller = makeSpeech(store, id)
            // The interview has no device picker. Always use the current
            // macOS default instead of restoring an unavailable old choice.
            controller.persistedDeviceUID = nil
            controller.refreshDevices()
            controller.onTranscript = { [weak self] questionID, rawText, _ in
                self?.applyTranscript(questionID: questionID, rawText: rawText)
            }
            controller.onStateChange = { [weak self] phase in
                self?.speechStateChanged(phase)
            }
            controller.onLiveText = { [weak self] questionID, text in
                self?.applyLiveText(questionID: questionID, text: text)
            }
            speech = controller

            sessionID = id

            keyboard.onSpace = { [weak self] in self?.handleSpace() }
            keyboard.onUp = { [weak self] in self?.moveUp() }
            keyboard.onDown = { [weak self] in self?.moveDown() }
            keyboard.onEnter = { [weak self] in self?.handleEnter() }
            keyboard.onSubmit = { [weak self] in self?.requestCommit() }
            keyboard.onEscape = { [weak self] in self?.handleEscape() }
            keyboard.onDigit = { [weak self] in self?.chooseButton(at: $0 - 1) }
            keyboard.onWithdraw = { [weak self] in self?.toggleWithdraw() }
            keyboard.onType = { [weak self] in self?.typeText($0) }
            keyboard.isEditing = { [weak self] in self?.isEditing ?? false }
            keyboard.buttonCount = { [weak self] in self?.currentButtons.count ?? 0 }
            keyboard.isAwaitingEditor = { [weak self] in self?.awaitingEditor ?? false }
            keyboard.onErasePending = { [weak self] in
                guard let self, self.canAct else { return }
                if self.isEditing {
                    self.editDraft(String(self.currentTranscript.dropLast()))
                    return
                }
                guard self.awaitingEditor, self.pendingTyping?.text.isEmpty == false else { return }
                self.pendingTyping?.text.removeLast()
                self.autosave()
            }
            try lock.markReady()
            if let attachmentID {
                var ready = try store.loadRecord(id)
                ready.attachmentID = attachmentID
                try lock.checkOwnership()
                try store.updateRecord(ready)
            }
            keyboard.install()

            // Open on the first question without a decision, or on the check.
            let first = firstReview ?? questions.firstIndex { progress[$0.id] == .unanswered }
            isSubmissionSelected = first == nil
            activeIndex = first ?? max(0, questions.count - 1)
            phase = .interviewing
            refreshStage()
            maybeAutoListen()
        } catch {
            appLock?.releaseIfMine()
            phaseFailed(String(describing: error))
        }
    }

    private func phaseFailed(_ message: String) {
        failureHint = message
        phase = .failed(message)
    }

    // MARK: view helpers

    package var questions: [Question] { input?.questions ?? [] }
    package var currentQuestion: Question? {
        guard !isSubmissionSelected, questions.indices.contains(activeIndex) else { return nil }
        return questions[activeIndex]
    }
    private var currentRow: Int { isSubmissionSelected ? questions.count : activeIndex }
    package var decidedCount: Int {
        questions.filter { (progress[$0.id] ?? .unanswered) != .unanswered }.count
    }
    package var openQuestions: [(offset: Int, element: Question)] {
        questions.enumerated().filter { progress[$0.element.id] == .unanswered }
    }
    package var allDecided: Bool { reviewRequired.isEmpty && !questions.isEmpty && decidedCount == questions.count }
    package var currentTranscript: String {
        guard let question = currentQuestion, progress[question.id] != .withdrawn else { return "" }
        return texts[question.id] ?? ""
    }
    package var currentButtons: [AnswerButton] {
        currentQuestion.map(answerButtons(for:)) ?? []
    }
    package var isListeningOnCurrent: Bool {
        currentQuestion.map(isListening(on:)) ?? false
    }
    package func isListening(on question: Question) -> Bool {
        takeQuestionID == question.id && speech?.phase.isRecording == true
    }
    /// The live transcript when it belongs to this question.
    package func liveText(for question: Question) -> String {
        liveQuestionID == question.id ? liveText : ""
    }
    /// The button the user pressed on the selected question.
    package var selectedButtonIndex: Int? {
        guard let question = currentQuestion, takeQuestionID != question.id, progress[question.id] == .answered,
              let choice = choices[question.id] else { return nil }
        return currentButtons.firstIndex { $0.id == choice }
    }
    /// The button the spoken text points at: the live take, or a spoken answer.
    package var heardButtonIndex: Int? {
        guard let question = currentQuestion else { return nil }
        let buttons = currentButtons
        if takeQuestionID == question.id {
            return spokenButtonIndex(in: liveText(for: question), buttons: buttons)
        }
        guard progress[question.id] == .answered, choices[question.id] == nil else { return nil }
        return spokenButtonIndex(in: texts[question.id] ?? "", buttons: buttons)
    }

    // MARK: selection

    package func moveUp() { select(row: currentRow - 1) }
    package func moveDown() { select(row: currentRow + 1) }

    package var canAct: Bool {
        !writerLost && !closedWithoutSubmission && closeCompletions.isEmpty && phase == .interviewing
            && !committing && !pendingCommit
    }

    /// Selects a question or the final check row (row == question count), by
    /// keyboard or click. Leaving a question keeps what was said in its take.
    package func select(row: Int) {
        guard canAct, !questions.isEmpty else { return }
        let target = max(0, min(questions.count, row))
        guard target != currentRow else { return }
        queuedMicrophone = nil
        if isEditing { leaveEditing(refresh: false) }
        transition {
            finishTakeKeepingSpeech()
            isSubmissionSelected = target == questions.count
            activeIndex = isSubmissionSelected ? questions.count - 1 : target
            autoListenBlockedFor = nil
            commitFailed = false
        }
        refreshStage()
        maybeAutoListen()
    }

    private func transition(_ body: () -> Void) {
        transitioning = true
        body()
        transitioning = false
    }

    // MARK: keys

    /// Enter: done with this question, go to the next one. On the check row it
    /// sends the batch.
    package func handleEnter() {
        guard canAct else { return }
        if isSubmissionSelected {
            requestCommit()
            return
        }
        // Enter on a visible failure explicitly keeps the displayed answer
        // (or skips an empty one). Navigation alone never accepts stale text.
        if let question = currentQuestion, stage == .failed || stage == .editing,
           reviewRequired.remove(question.id) != nil {
            guard autosave() else {
                reviewRequired.insert(question.id)
                refreshStage()
                return
            }
            clearFailure(for: question.id)
        }
        select(row: activeIndex + 1)
    }

    /// Space pauses the microphone, keeping what was said, or opens it again.
    package func handleSpace() {
        guard windowVisible, canAct, !isEditing, !isSubmissionSelected,
              let speech, let question = currentQuestion else { return }
        switch speech.phase {
        case .starting:
            autoListen = false
            transition { discardTake() }
        case .recording:
            autoListen = false
            speech.stopRecording()
        case .transcribing:
            guard takeQuestionID != question.id, progress[question.id] != .withdrawn else { return }
            if queuedMicrophone == question.id {
                queuedMicrophone = nil
                autoListenBlockedFor = question.id
            } else {
                queuedMicrophone = question.id
            }
        case .idle, .done, .failed:
            guard progress[question.id] != .withdrawn else { return }
            autoListen = true
            autoListenBlockedFor = nil
            startTake(on: question)
        }
        refreshStage()
    }

    /// Escape leaves the answer field, or drops the current take unsaved.
    package func handleEscape() {
        guard canAct else { return }
        if isEditing {
            leaveEditing()
            return
        }
        if let pending = pendingTyping, pending.id == currentQuestion?.id {
            pendingTyping?.dismissed = true
            return
        }
        if queuedMicrophone != nil {
            queuedMicrophone = nil
            autoListenBlockedFor = currentQuestion?.id
            refreshStage()
            return
        }
        guard let question = currentQuestion, takeQuestionID == question.id,
              speech?.phase.isBusy == true else { return }
        autoListenBlockedFor = question.id
        transition { discardTake() }
        refreshStage()
    }

    private var editableQuestion: Question? {
        guard canAct, let question = currentQuestion, progress[question.id] != .withdrawn else { return nil }
        return question
    }

    private func clearFailure(for id: String) {
        reviewRequired.remove(id)
        decisionReview.remove(id)
        if failureQuestionID == id {
            failureQuestionID = nil
            failureHint = ""
        }
    }

    /// Merge a pending edit for the tentative decision. Rollback restores
    /// the original text and suffix separately, so a late transcript can still land.
    private func settlePendingInput(on question: Question) {
        guard let pending = pendingTyping, pending.id == question.id else { return }
        pendingTyping = nil
        updateText(appending(pending.text, to: texts[question.id] ?? ""), for: question.id)
    }

    /// Keys 1…6 and clicks on a button: the button's label becomes the answer
    /// and the next question opens.
    package func chooseButton(at index: Int) {
        guard let question = editableQuestion else { return }
        let buttons = answerButtons(for: question)
        guard buttons.indices.contains(index) else { return }
        let button = buttons[index]
        if isEditing { leaveEditing(refresh: false) }
        let saved = snapshot(question.id)
        settlePendingInput(on: question)
        texts[question.id] = button.label
        progress[question.id] = .answered
        choices[question.id] = button.id
        reviewRequired.remove(question.id)
        guard autosave(finishing: question.id) else {
            restore(saved, question.id)
            refreshStage()
            return
        }
        if takeQuestionID == question.id { transition { discardTake(alreadySaved: true) } }
        clearFailure(for: question.id)
        select(row: activeIndex + 1)
    }

    /// Backspace and the "Withdraw question" link: withdraw the question and move
    /// on, or bring a withdrawn question back.
    package func toggleWithdraw() {
        guard canAct, let question = currentQuestion, question.canWithdraw else { return }
        if isEditing { leaveEditing(refresh: false) }
        let saved = snapshot(question.id)
        settlePendingInput(on: question)
        if progress[question.id] == .withdrawn {
            progress[question.id] = hasText(question.id) ? .answered : .unanswered
            guard autosave() else {
                restore(saved, question.id)
                refreshStage()
                return
            }
            autoListenBlockedFor = nil
            refreshStage()
            maybeAutoListen()
            return
        }
        progress[question.id] = .withdrawn
        reviewRequired.remove(question.id)
        guard autosave(finishing: question.id) else {
            restore(saved, question.id)
            refreshStage()
            return
        }
        if takeQuestionID == question.id { transition { discardTake(alreadySaved: true) } }
        clearFailure(for: question.id)
        select(row: activeIndex + 1)
    }

    /// A printable key outside the answer field starts typing: the text is
    /// added to the answer. A take in progress finishes first and keeps what
    /// was said; the keys wait for it.
    package func typeText(_ text: String) {
        guard let question = editableQuestion else { return }
        queuedMicrophone = nil
        if isEditing {
            // Keys that arrived before the editor took focus.
            appendTyped(text, to: question)
            return
        }
        // Only the owner of the in-flight take has to wait. Other rows
        // accept and autosave edits immediately, even during transcription.
        if let speech, speech.phase.isBusy, takeQuestionID == question.id {
            if case .starting = speech.phase {
                autoListenBlockedFor = question.id
                transition { discardTake() }
            } else {
                pendingTyping = PendingEdit(id: question.id, text: (pendingTyping?.text ?? "") + text)
                autosave()
                if speech.phase.isRecording { speech.stopRecording() }
                refreshStage()
                return
            }
        }
        if !text.isEmpty { clearFailure(for: question.id) }
        beginTyping(appending: text, on: question)
    }

    /// A click in the answer area.
    package func enterEditing() {
        typeText("")
    }

    private func appending(_ suffix: String, to text: String) -> String {
        if text.isEmpty || suffix.isEmpty || text.last?.isWhitespace == true || suffix.first?.isWhitespace == true {
            return text + suffix
        }
        return text + " " + suffix
    }

    private func updateText(_ text: String, for id: String) {
        guard texts[id] != text else { return }
        texts[id] = text
        choices[id] = nil
        progress[id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .answered
    }

    private func beginTyping(appending text: String, on question: Question) {
        updateText(appending(text, to: texts[question.id] ?? ""), for: question.id)
        isEditing = true
        autoListenBlockedFor = question.id
        if failureQuestionID == question.id { failureHint = "" }
        autosave()
        editorFocusRequest += 1
        refreshStage()
    }

    private func appendTyped(_ text: String, to question: Question) {
        guard !text.isEmpty else { return }
        editDraft((texts[question.id] ?? "") + text)
        editorFocusRequest += 1
    }

    private func flushPendingTyping() {
        guard let pending = pendingTyping else { return }
        pendingTyping = nil
        if !pending.dismissed,
           let question = editableQuestion, question.id == pending.id {
            beginTyping(appending: pending.text, on: question)
        } else {
            updateText(appending(pending.text, to: texts[pending.id] ?? ""), for: pending.id)
            autosave()
        }
    }

    // MARK: editing

    /// The editor binding: what the field holds is the answer.
    package func editDraft(_ text: String) {
        guard isEditing, let question = editableQuestion, texts[question.id] != text else { return }
        clearFailure(for: question.id)
        updateText(text, for: question.id)
        autosave()
        refreshStage()
    }

    /// AppleScript `type answer`: sets the answer of the selected question
    /// under the same rules as typing, without moving on.
    @discardableResult
    package func setAnswerText(_ text: String) -> Bool {
        guard let question = editableQuestion,
              takeQuestionID != question.id || speech?.phase.isBusy != true else { return false }
        let saved = snapshot(question.id)
        guard !saved.review || saved.text != text else { return false }
        updateText(text, for: question.id)
        reviewRequired.remove(question.id)
        guard autosave() else {
            restore(saved, question.id)
            refreshStage()
            return false
        }
        queuedMicrophone = nil
        if isEditing { leaveEditing(refresh: false) }
        clearFailure(for: question.id)
        autoListenBlockedFor = question.id
        refreshStage()
        return true
    }

    package func leaveEditing(refresh: Bool = true) {
        guard !closedWithoutSubmission else { return }
        isEditing = false
        resignFocus()
        if refresh { refreshStage() }
    }

    // MARK: speech

    /// Hiding the interview pauses capture. A pending transcript may
    /// still finish, but no follow-up microphone can open in the background.
    package func setWindowVisible(_ visible: Bool) {
        guard windowVisible != visible else { return }
        windowVisible = visible
        if visible {
            maybeAutoListen()
        } else {
            if let queued = queuedMicrophone {
                autoListenBlockedFor = queued
                queuedMicrophone = nil
            }
            if let id = takeQuestionID, speech?.phase == .starting || speech?.phase.isRecording == true {
                autoListenBlockedFor = id
                transition { finishTakeKeepingSpeech() }
            }
        }
        refreshStage()
    }

    private func startTake(on question: Question) {
        guard windowVisible, let speech else { return }
        let audioID = UUID()
        activeAudioFile = audioID.uuidString + ".caf"
        takeQuestionID = question.id
        guard autosave() else {
            takeQuestionID = nil
            activeAudioFile = nil
            autoListenBlockedFor = question.id
            return
        }
        if failureQuestionID == question.id { failureHint = "" }
        failureQuestionID = nil
        takeDidRecord = false
        takeHadSpeech = false
        liveText = ""
        liveQuestionID = question.id
        speech.startRecording(questionID: question.id, audioID: audioID)
    }

    /// Leaving a question: a starting microphone is dropped, a live take stops
    /// and its text still lands on its own question.
    private func finishTakeKeepingSpeech() {
        guard let speech else { return }
        switch speech.phase {
        case .starting:
            if pendingCommit, let id = takeQuestionID, hasText(id) { reviewRequired.insert(id) }
            discardTake()
        case .recording: speech.stopRecording()
        default: break
        }
    }

    /// Drops the current take: its late transcript is ignored.
    private func discardTake(alreadySaved: Bool = false) {
        activeAudioFile = nil
        takeQuestionID = nil
        if !alreadySaved { autosave() }
        liveText = ""
        liveQuestionID = nil
        guard let speech else { return }
        switch speech.phase {
        case .starting, .recording, .transcribing: speech.cancelRecording()
        default: break
        }
    }

    /// Opens the microphone on an unanswered selected question when the user
    /// has not paused it and nothing else is going on. A question with answer
    /// buttons waits for Space unless `AutoListenOnButtons` is on.
    private func maybeAutoListen() {
        guard windowVisible, autoListen, canAct, !transitioning, !isEditing, !isSubmissionSelected,
              pendingTyping == nil, !pendingCommit,
              let question = currentQuestion,
              progress[question.id] == .unanswered, !reviewRequired.contains(question.id),
              autoListenOnButtons || answerButtons(for: question).isEmpty,
              autoListenBlockedFor != question.id,
              let speech, !speech.phase.isBusy
        else { return }
        startTake(on: question)
        refreshStage()
    }

    private func applyLiveText(questionID: String, text: String) {
        guard !closedWithoutSubmission, takeQuestionID == questionID else { return }
        liveQuestionID = questionID
        liveText = text
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { takeHadSpeech = true }
        refreshStage()
    }

    /// The final text of a take. It replaces the answer of the question that
    /// started the take, wherever the selection is now; a dropped take is ignored.
    private func applyTranscript(questionID: String, rawText: String) {
        guard !closedWithoutSubmission, takeQuestionID == questionID,
              questions.contains(where: { $0.id == questionID }) else { return }
        let cleaned = TranscriptCleaner.clean(rawText)
        // Silence arrives next as a failed phase, still bound to this take.
        guard !cleaned.isEmpty else { return }
        if let file = activeAudioFile { supersededAudio.insert(file) }
        activeAudioFile = nil
        takeQuestionID = nil
        if liveQuestionID == questionID {
            liveText = ""
            liveQuestionID = nil
        }
        texts[questionID] = cleaned
        choices[questionID] = nil
        if progress[questionID] != .withdrawn { progress[questionID] = .answered }
        clearFailure(for: questionID)
        autosave()
        refreshStage()
    }

    private func speechStateChanged(_ speechPhase: SpeechPhase) {
        guard !closedWithoutSubmission else { return }
        var failedTake = false
        switch speechPhase {
        case .failed(let reason):
            // Only a take nobody dropped reports its failure.
            if let questionID = takeQuestionID {
                // Empty auto-listening is allowed on a partial send. A
                // device error or a lost utterance needs an explicit retry.
                let unavailable = [SpeechFailure.deviceUnavailable.message,
                                   SpeechFailure.permissionDenied.message].contains(reason)
                failedTake = takeHadSpeech || speech?.recoveryAudioFile != nil || (reason != SpeechFailure.silent.message
                    && (!unavailable || takeDidRecord || hasText(questionID) || pendingCommit || !closeCompletions.isEmpty))
                if failedTake {
                    decisionReview.remove(questionID)
                    reviewRequired.insert(questionID)
                    if let file = speech?.recoveryAudioFile {
                        if let prior = recoveryFiles.updateValue(file, forKey: questionID), prior != file {
                            supersededAudio.insert(prior)
                        }
                    }
                }
                failureQuestionID = questionID
                failureHint = reason
                if currentQuestion?.id == questionID { autoListenBlockedFor = questionID }
                // Silence only stops the microphone on this question; a missing
                // permission or device stops it opening by itself at all.
                if [SpeechFailure.permissionDenied.message, SpeechFailure.deviceUnavailable.message,
                    SpeechFailure.unsupportedFormat.message].contains(reason) {
                    autoListen = false
                    if let queuedMicrophone {
                        failureQuestionID = queuedMicrophone
                        self.queuedMicrophone = nil
                    }
                }
            }
            if let file = activeAudioFile { supersededAudio.insert(file) }
            activeAudioFile = nil
            takeQuestionID = nil
            liveText = ""
            liveQuestionID = nil
        case .idle, .done:
            liveText = ""
            liveQuestionID = nil
        case .recording:
            takeDidRecord = true
        case .starting, .transcribing:
            break
        }
        refreshStage()
        guard !speechPhase.isBusy else { return }
        // stopRecording can report a lost device synchronously during selection.
        if case .failed = speechPhase { autosave() }
        guard !transitioning || pendingCommit else { return }
        flushPendingTyping()
        if !closeCompletions.isEmpty {
            if failedTake || (saveFailed && !autosave()) {
                let callbacks = closeCompletions
                closeCompletions.removeAll()
                keyboard.install()
                if failedTake { revealReview() } else { refreshStage() }
                for callback in callbacks { callback(false) }
            } else {
                finishClose()
            }
        } else if pendingCommit {
            pendingCommit = false
            commitAll()
        } else if windowVisible, let id = queuedMicrophone, let question = editableQuestion,
                  question.id == id, !isEditing {
            queuedMicrophone = nil
            autoListen = true
            startTake(on: question)
        } else {
            maybeAutoListen()
        }
    }

    // MARK: footer

    /// Recomputes the stage, the status line and the key hints.
    package func refreshStage() {
        guard phase == .interviewing else { return }
        statusIsError = false
        if committing || pendingCommit {
            stage = .sending
            statusText = pendingCommit ? "Finishing transcription…" : InterviewText.sendingStatus
            hints = []
            return
        }
        defer {
            if writerLost {
                statusText = "Session ownership lost. Copy your unsaved answers before closing."
                statusIsError = true
                hints = []
            } else if saveFailed {
                statusText = InterviewText.saveFailureStatus
                statusIsError = true
            }
        }
        if isSubmissionSelected {
            stage = .review
            let left = questions.count - decidedCount
            if !reviewRequired.isEmpty {
                statusText = "Check failed recordings before sending."
                statusIsError = true
            } else if commitFailed {
                statusText = InterviewText.commitFailureStatus
                statusIsError = true
            } else {
                statusText = left == 0 ? InterviewText.allDecidedStatus
                    : InterviewText.leftStatus(left)
            }
            hints = [InterviewHint(InterviewText.enterKey, InterviewText.sendVerb),
                     InterviewHint("↑", InterviewText.backVerb)]
            return
        }
        guard let question = currentQuestion else { return }
        let state = progress[question.id] ?? .unanswered
        let count = answerButtons(for: question).count
        let digits = count == 0 ? nil
            : InterviewHint(count == 1 ? "1" : "1–\(count)", InterviewText.choiceVerb)
        let listening = takeQuestionID == question.id
        let speechPhase = speech?.phase ?? .idle

        func compose(_ items: InterviewHint?...) -> [InterviewHint] { items.compactMap { $0 } }
        let enterNext = InterviewHint(InterviewText.enterKey, InterviewText.nextVerb)
        let enterSkip = InterviewHint(InterviewText.enterKey, InterviewText.skipVerb)
        let type = InterviewHint(InterviewText.typeKey, InterviewText.typeVerb)
        let speak = InterviewHint(InterviewText.spaceKey, InterviewText.speakVerb)

        if isEditing {
            stage = .editing
            let review = reviewRequired.contains(question.id)
            statusText = review ? (decisionReview.contains(question.id) ? "Check saved answer." : "Recording failed.") : ""
            statusIsError = review
            let confirm = InterviewHint(InterviewText.enterKey, hasText(question.id) ? "Keep answer" : "Skip")
            hints = [review ? confirm : enterNext, InterviewHint(InterviewText.escKey, InterviewText.leaveFieldVerb),
                     InterviewHint("⇧Enter", InterviewText.newLineVerb)]
        } else if listening, case .starting = speechPhase {
            stage = .starting
            statusText = InterviewText.startingStatus
            hints = compose(state == .unanswered ? enterSkip : enterNext,
                            InterviewHint(InterviewText.spaceKey, InterviewText.pauseVerb), digits, type)
        } else if listening, case .recording = speechPhase {
            stage = .recording
            if liveText(for: question).isEmpty {
                statusText = InterviewText.listeningStatus
                hints = compose(state == .unanswered ? enterSkip : enterNext,
                                InterviewHint(InterviewText.spaceKey, InterviewText.pauseVerb), digits, type)
            } else {
                statusText = ""
                hints = [InterviewHint(InterviewText.enterKey, InterviewText.doneVerb),
                         InterviewHint(InterviewText.escKey, InterviewText.dropVerb),
                         InterviewHint(InterviewText.spaceKey, InterviewText.pauseVerb)]
            }
        } else if listening, case .transcribing = speechPhase {
            stage = .transcribing
            statusText = InterviewText.transcribingStatus
            hints = pendingTyping?.id == question.id ? [enterNext]
                : [enterNext, InterviewHint(InterviewText.escKey, InterviewText.dropVerb)]
        } else if queuedMicrophone == question.id {
            stage = .transcribing
            statusText = "Waiting to record…"
            hints = [InterviewHint(InterviewText.spaceKey, "Cancel"), enterNext]
        } else if state == .withdrawn && !reviewRequired.contains(question.id) {
            stage = .withdrawn
            statusText = InterviewText.withdrawnStatus
            hints = [InterviewHint(InterviewText.withdrawKey, InterviewText.restoreVerb), enterNext]
        } else if reviewRequired.contains(question.id), decisionReview.contains(question.id) {
            stage = .failed
            statusIsError = true
            switch state {
            case .withdrawn:
                statusText = "Check saved withdrawal."
                hints = [InterviewHint(InterviewText.enterKey, "Keep withdrawn"),
                         InterviewHint(InterviewText.withdrawKey, InterviewText.restoreVerb)]
            case .skipped:
                statusText = "Check saved skip."
                hints = compose(InterviewHint(InterviewText.enterKey, "Keep skipped"), speak, digits, type)
            default:
                statusText = "Check saved answer."
                hints = compose(InterviewHint(InterviewText.enterKey, hasText(question.id) ? "Keep answer" : "Skip"),
                                speak, digits, type)
            }
        } else if reviewRequired.contains(question.id) {
            stage = .failed
            statusText = "Recording failed."
            statusIsError = true
            hints = compose(InterviewHint(InterviewText.enterKey, hasText(question.id) ? "Keep answer" : "Skip"),
                            speak, digits, type)
        } else if failureQuestionID == question.id, !failureHint.isEmpty {
            stage = .failed
            statusText = failureHint
            statusIsError = true
            hints = compose(speak, digits, type, state == .unanswered ? enterSkip : enterNext)
        } else if state == .answered || state == .skipped {
            stage = .answered
            statusText = state == .skipped ? InterviewText.skippedStatus : InterviewText.savedStatus
            hints = [enterNext, InterviewHint(InterviewText.spaceKey, InterviewText.speakAgainVerb),
                     InterviewHint(InterviewText.typeKey, InterviewText.appendVerb)]
        } else {
            stage = .ready
            statusText = ""
            hints = compose(speak, digits, type, enterSkip)
        }
    }

    // MARK: closing

    /// Closing or quitting keeps the latest autosaved draft and makes the
    /// session attachable again without committing a result.
    /// Returns true if the caller must defer termination until the callback.
    /// A take kept with Space or Enter owns its slot until the final save.
    @discardableResult
    package func closeWithoutSubmitting(onSaved: @escaping (Bool) -> Void = { _ in }) -> Bool {
        guard !closedWithoutSubmission else { return false }
        pendingCommit = false
        queuedMicrophone = nil
        if takeQuestionID != nil, let speech, speech.phase == .transcribing || speech.phase.isRecording {
            if closeCompletions.isEmpty { keyboard.remove() }
            closeCompletions.append(onSaved)
            if speech.phase.isRecording { speech.stopRecording() }
            return true
        }
        if takeQuestionID != nil, speech?.phase == .starting {
            transition { discardTake() }
        }
        if phase == .interviewing && !writerLost && saveFailed && !autosave() {
            // AppKit must receive .terminateLater before we reply.
            Task { @MainActor in onSaved(false) }
            return true
        }
        finishClose()
        return false
    }

    private func finishClose() {
        closedWithoutSubmission = true
        keyboard.remove()
        speech?.onTranscript = nil
        speech?.onStateChange = nil
        speech?.onLiveText = nil
        speech?.cancelRecording()
        speech?.endRunCleanup()
        appLock?.releaseIfMine()
        let callbacks = closeCompletions
        closeCompletions.removeAll()
        for callback in callbacks { callback(true) }
    }

    // MARK: draft persistence

    private func hasText(_ questionID: String) -> Bool {
        !(texts[questionID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A pressed button counts only while the answer is still that button's label.
    private func matchingChoice(_ choice: String?, question: Question, text: String) -> String? {
        guard let choice,
              let button = answerButtons(for: question).first(where: { $0.id.utf8.elementsEqual(choice.utf8) }),
              button.label.utf8.elementsEqual(text.utf8) else { return nil }
        return choice
    }

    private typealias Snapshot = (text: String?, progress: QuestionProgress?, choice: String?,
                                  review: Bool, pending: PendingEdit?)
    private func snapshot(_ id: String) -> Snapshot {
        (texts[id], progress[id], choices[id], reviewRequired.contains(id), pendingTyping)
    }
    private func restore(_ saved: Snapshot, _ id: String) {
        pendingTyping = saved.pending
        texts[id] = saved.text
        progress[id] = saved.progress
        choices[id] = saved.choice
        if saved.review { reviewRequired.insert(id) }
    }

    private func audioURL(_ file: String, in id: UUID) -> URL? {
        guard let uuid = UUID(uuidString: String(file.dropLast(4))),
              file == uuid.uuidString + ".caf" else { return nil }
        return store.sessionDirectory(id).appendingPathComponent("audio").appendingPathComponent(file)
    }

    package var unsavedAnswers: String {
        questions.compactMap { question in
            guard progress[question.id] != .withdrawn else { return nil }
            let pending = pendingTyping?.id == question.id ? pendingTyping?.text : nil
            let text = appending(pending ?? "", to: texts[question.id] ?? "")
            return text.isEmpty ? nil : "\(question.prompt)\n\(text)"
        }.joined(separator: "\n\n")
    }

    private func lostOwnership() {
        guard !writerLost else { return }
        writerLost = true
        pendingCommit = false
        queuedMicrophone = nil
        keyboard.remove()
        if speech?.phase == .starting {
            takeQuestionID = nil
            speech?.cancelRecording()
        } else if speech?.phase.isRecording == true {
            speech?.stopRecording()
        }
        refreshStage()
    }

    @discardableResult
    private func autosave(finishing: String? = nil) -> Bool {
        guard !writerLost, let sessionID else { return false }
        var draft = SessionDraft(sessionID: sessionID)
        draft.inputDeviceUID = speech?.persistedDeviceUID
        for question in questions {
            var state = progress[question.id] ?? .unanswered
            var text = texts[question.id] ?? ""
            var choice = choices[question.id]
            let inFlight = takeQuestionID == question.id && finishing != question.id
            let suffix = pendingTyping?.id == question.id ? pendingTyping?.text : nil
            if !inFlight, let pendingTyping, pendingTyping.id == question.id, !pendingTyping.text.isEmpty {
                text = appending(pendingTyping.text, to: text)
                state = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .unanswered : .answered
                choice = nil
            }
            draft.entries[question.id] = DraftEntry(
                state: draftEntryState(state),
                text: text.isEmpty ? nil : text,
                updatedAtUnix: Date().timeIntervalSince1970,
                choiceID: state == .answered || state == .withdrawn ? choice : nil)
            if inFlight {
                draft.entries[question.id]?.takeInProgress = true
                draft.entries[question.id]?.activeAudioFile = activeAudioFile
                draft.entries[question.id]?.pendingText = suffix
            }
            if reviewRequired.contains(question.id) {
                draft.entries[question.id]?.needsReview = true
                if decisionReview.contains(question.id) { draft.entries[question.id]?.reviewDecision = true }
                draft.entries[question.id]?.audioFile = recoveryFiles[question.id]
            }
        }
        do {
            guard let appLock else { return false }
            try appLock.checkOwnership()
            try store.saveDraft(draft)
            // Never use an arbitrary path read from a draft. Delete only our
            // generated CAF names, and only after the decision is durable.
            for (id, file) in recoveryFiles where !reviewRequired.contains(id) {
                recoveryFiles[id] = nil
                supersededAudio.insert(file)
            }
            for file in supersededAudio.subtracting(recoveryFiles.values) {
                guard let url = audioURL(file, in: sessionID) else { continue }
                try? FileManager.default.removeItem(at: url)
            }
            supersededAudio.removeAll()
            saveFailed = false
            return true
        } catch SessionError.notTheWriter {
            lostOwnership()
            return false
        } catch {
            saveFailed = true
            refreshStage()
            return false
        }
    }

    private func draftEntryState(_ progress: QuestionProgress) -> DraftEntryState {
        switch progress {
        case .unanswered: return .unanswered
        case .answered: return .answered
        case .skipped: return .skipped
        case .withdrawn: return .withdrawn
        }
    }

    // MARK: commit

    /// Enter on the check row, Command-Return and the send button. A take in
    /// progress finishes first; its text is part of the batch.
    package func requestCommit() {
        guard canAct else { return }
        if let id = queuedMicrophone, hasText(id) {
            reviewRequired.insert(id)
            decisionReview.insert(id)
            autosave()
            guard !writerLost else { return }
        }
        queuedMicrophone = nil
        if isEditing { leaveEditing(refresh: false) }
        if let speech, speech.phase.isBusy {
            pendingCommit = true
            transition { finishTakeKeepingSpeech() }
            refreshStage()
            if !speech.phase.isBusy && pendingCommit {
                flushPendingTyping()
                pendingCommit = false
                commitAll()
            }
            return
        }
        commitAll()
    }

    package func commitAll() {
        guard let sessionID, canAct, !(speech?.phase.isBusy ?? false) else { return }
        guard reviewRequired.isEmpty else { revealReview(); return }
        if isEditing { leaveEditing(refresh: false) }
        committing = true
        commitFailed = false
        refreshStage()
        do {
            let input = try store.loadInput(sessionID)
            let result = buildResult()
            try validateSessionResult(result, against: input)
            guard let appLock else { throw SessionError.notTheWriter(sessionID.uuidString) }
            try store.commitResult(result, owner: appLock)
            appLock.releaseIfMine()
            committing = false
            phase = .finished(result.status)
            try? FileManager.default.removeItem(
                at: store.sessionDirectory(sessionID).appendingPathComponent("audio"))
            terminate()
        } catch SessionError.notTheWriter {
            committing = false
            lostOwnership()
        } catch {
            committing = false
            isSubmissionSelected = true
            commitFailed = true
            refreshStage()
        }
    }

    private func buildResult() -> SessionResult {
        guard let input, let sessionID else {
            fatalError("commit without a session")
        }
        let items = input.questions.map { question -> ResultItem in
            let text = texts[question.id] ?? ""
            switch progress[question.id] ?? .unanswered {
            case .answered where hasText(question.id):
                return ResultItem(question: question, answerState: .answered, answerText: text,
                                  choiceID: matchingChoice(choices[question.id], question: question,
                                                           text: text))
            case .skipped:
                return ResultItem(question: question, answerState: .skipped, answerText: nil)
            case .withdrawn where question.canWithdraw:
                return ResultItem(question: question, answerState: .withdrawn, answerText: nil)
            default:
                return ResultItem(question: question, answerState: .unanswered, answerText: nil)
            }
        }
        let status: ResultStatus = items.contains(where: { $0.answerState == .unanswered })
            ? .partial : .submitted
        return SessionResult(
            schemaVersion: exchangeSchemaVersion, sessionID: sessionID,
            status: status, items: items)
    }
}

/// Per-question progress. `skipped` only comes from drafts of older builds.
package enum QuestionProgress: String, Codable, Equatable, Sendable {
    case unanswered
    case answered
    case skipped
    case withdrawn
}

/// Texts of the window, in one place.
package enum InterviewText {
    package static let spaceKey = "Space"
    package static let enterKey = "Enter"
    package static let escKey = "Esc"
    package static let typeKey = "A–Z"
    package static let withdrawKey = "⌫"
    package static let submitKey = "⌘↩"

    static let speakVerb = "Speak"
    static let speakAgainVerb = "Speak again"
    static let pauseVerb = "Pause"
    static let nextVerb = "Next"
    static let doneVerb = "Done, next"
    static let skipVerb = "Skip"
    static let dropVerb = "Discard"
    static let choiceVerb = "Option"
    static let typeVerb = "Type"
    static let appendVerb = "Add text"
    static let restoreVerb = "Restore"
    static let leaveFieldVerb = "Leave the field"
    static let newLineVerb = "New line"
    static let sendVerb = "Send"
    static let backVerb = "Back to questions"

    package static let withdrawVerb = "Withdraw question"
    package static let restoreQuestionVerb = "Restore question"
    package static let checkRowTitle = "Send"
    package static let sendPlaceholder = "Press Enter to send the answers"
    package static let noAnswer = "No answer"
    package static let withdrawnLabel = "Withdrawn"
    package static let skippedLabel = "Skipped"
    package static let withdrawnPlaceholder = "Withdrawn: the agent gets no answer. Backspace restores the question"
    package static let openListTitle = "No answer yet:"
    package static let micOnLabel = "Listening"
    package static let micOffLabel = "Microphone off"
    package static let listeningLabel = "Listening…"
    package static let placeholder = "Say your answer or start typing"
    package static let placeholderWithButtons = "Say your answer, press a number or start typing"

    package static let startingStatus = "Starting the microphone…"
    static let listeningStatus = "Speak"
    static let transcribingStatus = "Transcribing…"
    static let savedStatus = "Answer saved"
    static let skippedStatus = "Question skipped"
    static let withdrawnStatus = "Question withdrawn"
    static let allDecidedStatus = "All questions answered"
    package static let sendingStatus = "Sending…"
    static let commitFailureStatus = "Sending failed. Press Enter to retry."
    static let saveFailureStatus = "Could not save the draft. Check free disk space."

    package static func leftStatus(_ count: Int) -> String {
        "Unanswered: \(count)"
    }

    package static func sendTitle(decided: Int, total: Int) -> String {
        "Send \(decided)/\(total)"
    }

    package static func heardNote(_ label: String, key: Int) -> String {
        "Sounds like “\(label)”. Enter keeps what you said, \(key) picks the option"
    }
}

