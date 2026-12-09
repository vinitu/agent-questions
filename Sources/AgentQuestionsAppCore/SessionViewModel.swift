import AppKit
import AVFoundation
import Foundation
import AgentQuestionsCore

// Fewer-actions interview:
//   The microphone opens by itself on a question that has no answer, and the
//   transcript shows while the user speaks. Enter keeps what was said and moves
//   on. Keys 1…6 pick an answer button, a letter starts typing, Backspace
//   withdraws the question, Escape drops the current take, Command-Return sends.
// There is no draft and no accept step: whatever the answer holds is the answer.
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
    store: SessionStore, sessionID: UUID, operation: () throws -> T
) throws -> T {
    let lock = store.appLock(sessionID)
    try lock.acquire()
    do {
        return try operation()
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

    package private(set) var sessionID: UUID?
    private(set) var input: SessionInput?
    private(set) var outputPath: String?
    private var closedWithoutSubmission = false
    private var committing = false
    private var commitFailed = false
    private var saveFailed = false

    /// The question whose next transcript is accepted; nil drops late results.
    private var takeQuestionID: String?
    /// A question where the microphone must not open by itself again until the
    /// user leaves it (silence, a dropped take, typing).
    private var autoListenBlockedFor: String?
    /// Keys typed while a take was finishing; nil when there are none.
    private var pendingTyping: String?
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

    package func prepare(sessionID id: UUID) {
        speechDebugLog.line("prepare: start")
        do {
            let record = try store.loadRecord(id)
            if record.state == .complete {
                // A committed session has nothing left to interview.
                terminate()
                return
            }
            if let holder = store.appLock(id).liveHolder() {
                phaseFailed("The session is open in another process (pid \(holder)).")
                return
            }

            input = try store.loadInput(id)
            outputPath = record.outputPath

            let draft = try store.loadDraft(id)
            for question in input!.questions {
                let entry = draft.entries[question.id]
                let text = entry?.text ?? ""
                let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                texts[question.id] = text
                switch entry?.state {
                case .answered, .draft:
                    // An older build's unaccepted draft is an answer now.
                    progress[question.id] = hasText ? .answered : .unanswered
                    choices[question.id] = matchingChoice(entry?.choiceID, question: question, text: text)
                case .skipped: progress[question.id] = .skipped
                case .withdrawn:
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

            // The interview window holds the session until it is committed:
            // take the lock and reflect it in the stored state.
            try withSessionAppLock(store: store, sessionID: id) {
                var opened = record
                opened.state = .drafting
                try store.updateRecord(opened)
            }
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
            keyboard.install()

            // Open on the first question without a decision, or on the check.
            let first = questions.firstIndex { progress[$0.id] == .unanswered }
            isSubmissionSelected = first == nil
            activeIndex = first ?? max(0, questions.count - 1)
            phase = .interviewing
            refreshStage()
            maybeAutoListen()
        } catch {
            store.appLock(id).releaseIfMine()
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
    package var allDecided: Bool { !questions.isEmpty && decidedCount == questions.count }
    package var currentTranscript: String {
        guard let question = currentQuestion else { return "" }
        return texts[question.id] ?? ""
    }
    package var currentButtons: [AnswerButton] {
        currentQuestion.map(answerButtons(for:)) ?? []
    }
    /// Whether the microphone is starting or listening for the selected question.
    package var isListeningOnCurrent: Bool {
        guard let question = currentQuestion, let phase = speech?.phase else { return false }
        switch phase {
        case .starting, .recording: return takeQuestionID == question.id
        default: return false
        }
    }
    package func isListening(on question: Question) -> Bool {
        guard let phase = speech?.phase, takeQuestionID == question.id else { return false }
        switch phase {
        case .starting, .recording: return true
        default: return false
        }
    }
    /// The live transcript when it belongs to this question.
    package func liveText(for question: Question) -> String {
        liveQuestionID == question.id ? liveText : ""
    }
    /// The button the user pressed on the selected question.
    package var selectedButtonIndex: Int? {
        guard let question = currentQuestion, progress[question.id] == .answered,
              let choice = choices[question.id] else { return nil }
        return currentButtons.firstIndex { $0.id == choice }
    }
    /// The button the spoken text points at: the live take, or a spoken answer.
    package var heardButtonIndex: Int? {
        guard let question = currentQuestion else { return nil }
        let buttons = currentButtons
        if isListeningOnCurrent {
            return spokenButtonIndex(in: liveText(for: question), buttons: buttons)
        }
        guard progress[question.id] == .answered, choices[question.id] == nil else { return nil }
        return spokenButtonIndex(in: texts[question.id] ?? "", buttons: buttons)
    }

    // MARK: selection

    package func moveUp() { select(row: currentRow - 1) }
    package func moveDown() { select(row: currentRow + 1) }

    private var canAct: Bool {
        !closedWithoutSubmission && phase == .interviewing && !committing
    }

    /// Selects a question or the final check row (row == question count), by
    /// keyboard or click. Leaving a question keeps what was said in its take.
    package func select(row: Int) {
        guard canAct, !questions.isEmpty else { return }
        let target = max(0, min(questions.count, row))
        if isEditing { leaveEditing(refresh: false) }
        pendingTyping = nil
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
        select(row: activeIndex + 1)
    }

    /// Space pauses the microphone, keeping what was said, or opens it again.
    package func handleSpace() {
        guard canAct, !isEditing, !isSubmissionSelected,
              let speech, let question = currentQuestion else { return }
        switch speech.phase {
        case .starting:
            autoListen = false
            transition { discardTake() }
        case .recording:
            autoListen = false
            speech.stopRecording()
        case .transcribing:
            return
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
        guard let question = currentQuestion, isListeningOnCurrent else { return }
        autoListenBlockedFor = question.id
        transition { discardTake() }
        refreshStage()
    }

    /// Keys 1…6 and clicks on a button: the button's label becomes the answer
    /// and the next question opens.
    package func chooseButton(at index: Int) {
        guard canAct, let question = currentQuestion else { return }
        let buttons = answerButtons(for: question)
        guard buttons.indices.contains(index) else { return }
        let button = buttons[index]
        if isEditing { leaveEditing(refresh: false) }
        pendingTyping = nil
        if takeQuestionID == question.id { transition { discardTake() } }
        let saved = snapshot(question.id)
        texts[question.id] = button.label
        progress[question.id] = .answered
        choices[question.id] = button.id
        guard autosave() else {
            restore(saved, question.id)
            refreshStage()
            return
        }
        select(row: activeIndex + 1)
    }

    /// Backspace and the "Withdraw question" link: withdraw the question and move
    /// on, or bring a withdrawn question back.
    package func toggleWithdraw() {
        guard canAct, let question = currentQuestion, question.canWithdraw else { return }
        if isEditing { leaveEditing(refresh: false) }
        pendingTyping = nil
        let saved = snapshot(question.id)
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
        if takeQuestionID == question.id { transition { discardTake() } }
        progress[question.id] = .withdrawn
        guard autosave() else {
            restore(saved, question.id)
            refreshStage()
            return
        }
        select(row: activeIndex + 1)
    }

    /// A printable key outside the answer field starts typing: the text is
    /// added to the answer. A take in progress finishes first and keeps what
    /// was said; the keys wait for it.
    package func typeText(_ text: String) {
        guard canAct, let question = currentQuestion else { return }
        if isEditing {
            // Keys that arrived before the editor took focus.
            appendTyped(text, to: question)
            return
        }
        if let speech, speech.phase.isBusy {
            pendingTyping = (pendingTyping ?? "") + text
            if takeQuestionID == question.id {
                switch speech.phase {
                case .recording: speech.stopRecording()
                case .starting:
                    autoListenBlockedFor = question.id
                    transition { discardTake() }
                default: break
                }
            }
            refreshStage()
            if !(speech.phase.isBusy) { flushPendingTyping() }
            return
        }
        beginTyping(appending: text, on: question)
    }

    /// A click in the answer area.
    package func enterEditing() {
        typeText("")
    }

    private func beginTyping(appending text: String, on question: Question) {
        var answer = texts[question.id] ?? ""
        if !text.isEmpty {
            if answer.isEmpty || answer.last?.isWhitespace == true || text.first?.isWhitespace == true {
                answer += text
            } else {
                answer += " " + text
            }
        }
        texts[question.id] = answer
        choices[question.id] = nil
        progress[question.id] = answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .answered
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
        guard let text = pendingTyping else { return }
        pendingTyping = nil
        guard let question = currentQuestion else { return }
        beginTyping(appending: text, on: question)
    }

    // MARK: editing

    /// The editor binding: what the field holds is the answer.
    package func editDraft(_ text: String) {
        guard !closedWithoutSubmission, isEditing, let question = currentQuestion else { return }
        texts[question.id] = text
        choices[question.id] = nil
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .answered
        autosave()
        refreshStage()
    }

    /// AppleScript `type answer`: sets the answer of the selected question
    /// under the same rules as typing, without moving on.
    package func setAnswerText(_ text: String) {
        guard canAct, !(speech?.phase.isBusy ?? false), let question = currentQuestion else { return }
        if isEditing { leaveEditing(refresh: false) }
        texts[question.id] = text
        choices[question.id] = nil
        progress[question.id] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unanswered : .answered
        autoListenBlockedFor = question.id
        autosave()
        refreshStage()
    }

    package func leaveEditing(refresh: Bool = true) {
        guard !closedWithoutSubmission else { return }
        isEditing = false
        resignFocus()
        if refresh { refreshStage() }
    }

    // MARK: speech

    private func startTake(on question: Question) {
        guard let speech else { return }
        if failureQuestionID == question.id { failureHint = "" }
        failureQuestionID = nil
        takeQuestionID = question.id
        liveText = ""
        liveQuestionID = question.id
        speech.startRecording(questionID: question.id)
    }

    /// Leaving a question: a starting microphone is dropped, a live take stops
    /// and its text still lands on its own question.
    private func finishTakeKeepingSpeech() {
        guard let speech else { return }
        switch speech.phase {
        case .starting: discardTake()
        case .recording: speech.stopRecording()
        default: break
        }
    }

    /// Drops the current take: its late transcript is ignored.
    private func discardTake() {
        takeQuestionID = nil
        liveText = ""
        liveQuestionID = nil
        guard let speech else { return }
        switch speech.phase {
        case .starting, .recording: speech.cancelRecording()
        default: break
        }
    }

    /// Opens the microphone on an unanswered selected question when the user
    /// has not paused it and nothing else is going on. A question with answer
    /// buttons waits for Space unless `AutoListenOnButtons` is on.
    private func maybeAutoListen() {
        guard autoListen, canAct, !transitioning, !isEditing, !isSubmissionSelected,
              pendingTyping == nil, !pendingCommit,
              let question = currentQuestion,
              progress[question.id] == .unanswered,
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
        takeQuestionID = nil
        if liveQuestionID == questionID {
            liveText = ""
            liveQuestionID = nil
        }
        texts[questionID] = cleaned
        choices[questionID] = nil
        if progress[questionID] != .withdrawn { progress[questionID] = .answered }
        if failureQuestionID == questionID { failureHint = "" }
        autosave()
        refreshStage()
    }

    private func speechStateChanged(_ speechPhase: SpeechPhase) {
        guard !closedWithoutSubmission else { return }
        switch speechPhase {
        case .failed(let reason):
            // Only a take nobody dropped reports its failure.
            if let questionID = takeQuestionID {
                failureQuestionID = questionID
                failureHint = reason
                autoListenBlockedFor = questionID
                // Silence only stops the microphone on this question; a missing
                // permission or device stops it opening by itself at all.
                if reason != SpeechFailure.silent.message { autoListen = false }
            }
            takeQuestionID = nil
            liveText = ""
            liveQuestionID = nil
        case .idle, .done:
            liveText = ""
            liveQuestionID = nil
        case .starting, .recording, .transcribing:
            break
        }
        refreshStage()
        guard !speechPhase.isBusy, !transitioning else { return }
        if pendingCommit {
            pendingCommit = false
            commitAll()
        } else if pendingTyping != nil {
            flushPendingTyping()
        } else {
            maybeAutoListen()
        }
    }

    // MARK: footer

    /// Recomputes the stage, the status line and the key hints.
    package func refreshStage() {
        guard phase == .interviewing else { return }
        statusIsError = false
        if committing {
            stage = .sending
            statusText = InterviewText.sendingStatus
            hints = []
            return
        }
        if isSubmissionSelected {
            stage = .review
            let left = questions.count - decidedCount
            if commitFailed {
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
            statusText = ""
            hints = [enterNext, InterviewHint(InterviewText.escKey, InterviewText.leaveFieldVerb),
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
            hints = [enterNext]
        } else if state == .withdrawn {
            stage = .withdrawn
            statusText = InterviewText.withdrawnStatus
            hints = [InterviewHint(InterviewText.withdrawKey, InterviewText.restoreVerb), enterNext]
        } else if state == .unanswered, failureQuestionID == question.id, !failureHint.isEmpty {
            stage = .failed
            statusText = failureHint
            statusIsError = true
            hints = compose(speak, digits, type, enterSkip)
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
        if saveFailed {
            statusText = InterviewText.saveFailureStatus
            statusIsError = true
        }
    }

    // MARK: closing

    /// Closing or quitting keeps the latest autosaved draft and makes the
    /// session attachable again without committing a result.
    package func closeWithoutSubmitting() {
        guard !closedWithoutSubmission else { return }
        closedWithoutSubmission = true
        keyboard.remove()
        speech?.onTranscript = nil
        speech?.onStateChange = nil
        speech?.onLiveText = nil
        speech?.cancelRecording()
        speech?.endRunCleanup()
        if let sessionID {
            store.appLock(sessionID).releaseIfMine()
        }
    }

    // MARK: draft persistence

    private func hasText(_ questionID: String) -> Bool {
        !(texts[questionID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A pressed button counts only while the answer is still that button's label.
    private func matchingChoice(_ choice: String?, question: Question, text: String) -> String? {
        guard let choice,
              let button = answerButtons(for: question).first(where: { $0.id == choice }),
              button.label == text else { return nil }
        return choice
    }

    private typealias Snapshot = (text: String?, progress: QuestionProgress?, choice: String?)
    private func snapshot(_ id: String) -> Snapshot { (texts[id], progress[id], choices[id]) }
    private func restore(_ saved: Snapshot, _ id: String) {
        texts[id] = saved.text
        progress[id] = saved.progress
        choices[id] = saved.choice
    }

    @discardableResult
    private func autosave() -> Bool {
        guard let sessionID else { return false }
        var draft = SessionDraft(sessionID: sessionID)
        draft.inputDeviceUID = speech?.persistedDeviceUID
        for question in questions {
            let state = progress[question.id] ?? .unanswered
            let text = texts[question.id] ?? ""
            draft.entries[question.id] = DraftEntry(
                state: draftEntryState(state),
                text: text.isEmpty ? nil : text,
                updatedAtUnix: Date().timeIntervalSince1970,
                choiceID: state == .answered ? choices[question.id] : nil)
        }
        do {
            try store.saveDraft(draft)
            saveFailed = false
            return true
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
        if isEditing { leaveEditing(refresh: false) }
        pendingTyping = nil
        if let speech, speech.phase.isBusy {
            pendingCommit = true
            transition { finishTakeKeepingSpeech() }
            refreshStage()
            if !speech.phase.isBusy {
                pendingCommit = false
                commitAll()
            }
            return
        }
        commitAll()
    }

    package func commitAll() {
        guard let sessionID, !committing, !(speech?.phase.isBusy ?? false) else { return }
        if isEditing { leaveEditing(refresh: false) }
        committing = true
        commitFailed = false
        refreshStage()
        do {
            let input = try store.loadInput(sessionID)
            let result = buildResult()
            try validateSessionResult(result, against: input)
            try store.commitResult(result)
            speechDebugLog.line("commit ok: \(result.items.count) items")
            store.appLock(sessionID).releaseIfMine()
            committing = false
            phase = .finished(result.status)
            try? FileManager.default.removeItem(
                at: store.sessionDirectory(sessionID).appendingPathComponent("audio"))
            terminate()
        } catch {
            committing = false
            commitFailed = true
            speechDebugLog.line("commit FAILED: \(error)")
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

    static let startingStatus = "Starting the microphone…"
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

