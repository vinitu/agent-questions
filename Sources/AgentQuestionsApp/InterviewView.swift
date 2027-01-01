import AppKit
import SwiftUI
import AgentQuestionsAppCore
import AgentQuestionsCore

// The interview window, as in docs/interview-mockup.html:
// left — a clickable list of questions with each answer under its question and
// a final "Send" row; right — the question, its answer
// buttons and the answer, or a quiet send placeholder; bottom — key hints and the send
// button. All behavior lives in SessionViewModel; this view only renders it.

struct RootView: View {
    @Binding var model: SessionViewModel?
    @State private var minimized = false
    @State private var hidden = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let model {
                switch model.phase {
                case .loading:
                    ProgressView("Loading the session…")
                case .failed(let message):
                    ContentUnavailableView(
                        "The session did not open",
                        systemImage: "exclamationmark.triangle",
                        description: Text(message))
                case .finished(let status):
                    ContentUnavailableView(
                        status == .submitted ? "Answers sent to the agent"
                            : "Sent; some questions have no answer",
                        systemImage: "checkmark.circle.fill",
                        description: Text("You can close the window."))
                case .interviewing:
                    InterviewContentView(model: model)
                }
            } else {
                ProgressView("Waiting for the session…")
            }
        }
        .onAppear {
            loadSessionFromLaunchArguments()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
            hidden = true
            model?.setWindowVisible(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            hidden = false
            model?.setWindowVisible(!minimized)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willMiniaturizeNotification)) { note in
            guard (note.object as? NSWindow)?.canBecomeMain == true else { return }
            minimized = true
            model?.setWindowVisible(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { note in
            guard (note.object as? NSWindow)?.canBecomeMain == true else { return }
            minimized = false
            model?.setWindowVisible(!hidden)
        }
        .onDisappear {
            guard let current = model else { return }
            // Keep the draft in memory and reopen on a failed final write.
            let detach = { (saved: Bool) in
                guard saved else {
                    openWindow(id: "main")
                    return
                }
                if InterviewScriptingRegistry.shared.model === current {
                    InterviewScriptingRegistry.shared.model = nil
                }
                if model === current { model = nil }
            }
            if !current.closeWithoutSubmitting(onSaved: detach) { detach(true) }
        }
        .frame(minWidth: 820, minHeight: 540)
    }

    private func loadSessionFromLaunchArguments() {
        guard model == nil else { return }
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--session"),
              index + 1 < arguments.count,
              let id = UUID(uuidString: arguments[index + 1])
        else {
            // No session: leave no idle instance that could swallow a later
            // launch with ignored arguments.
            NSApp.terminate(nil)
            return
        }
        let quiet = ProcessInfo.processInfo.environment["AGENT_QUESTIONS_DISABLE_AUTO_LISTEN"] == "1"
        let prepared = quiet ? SessionViewModel(autoListen: false) : SessionViewModel()
        let attachment = arguments.firstIndex(of: "--attachment").flatMap { index in
            arguments.indices.contains(index + 1) ? UUID(uuidString: arguments[index + 1]) : nil
        }
        hidden = NSApp.isHidden
        prepared.prepare(sessionID: id, attachmentID: attachment, visible: !hidden && !minimized)
        model = prepared
        InterviewScriptingRegistry.shared.model = prepared
        NSApp.activate(ignoringOtherApps: true)
    }
}

private enum ListRowID: Hashable {
    case question(String)
    case check
}

private struct InterviewContentView: View {
    @ObservedObject var model: SessionViewModel
    @FocusState private var editorFocused: Bool
    @State private var droppedInitialFocus = false
    @State private var scrollMetrics = ListScrollMetrics()

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 260, idealWidth: 300, maxWidth: 380)
            VStack(spacing: 0) {
                if model.writerLost {
                    ScrollView {
                        Text(model.unsavedAnswers)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                } else if model.isSubmissionSelected {
                    ScrollView { sendPlaceholder }
                        .scrollBounceBehavior(.basedOnSize)
                } else if let question = model.currentQuestion {
                    GeometryReader { available in
                        ScrollView {
                            questionPane(question)
                                .frame(minHeight: available.size.height, alignment: .top)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .id(question.id)
                    }
                }
                Divider()
                footer
            }
            .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
            .disabled(!model.canAct && !model.writerLost)
        }
    }

    // MARK: left — clickable list with answers

    private var sidebar: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.questions.enumerated()), id: \.element.id) { index, question in
                        QuestionRow(
                            prompt: question.title ?? question.prompt,
                            progress: model.progress[question.id] ?? .unanswered,
                            preview: model.reviewRequired.contains(question.id)
                                ? "Check recording" : preview(for: question),
                            isLive: model.isListening(on: question),
                            isCurrent: !model.isSubmissionSelected && model.activeIndex == index)
                        .id(ListRowID.question(question.id))
                        .onTapGesture { model.select(row: index) }
                    }
                    CheckRow(isCurrent: model.isSubmissionSelected)
                        .padding(.top, 6)
                        .id(ListRowID.check)
                        .onTapGesture { model.select(row: model.questions.count) }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // macOS hides its overlay scroller unless "always show scroll bars" is
            // on, so the list draws its own bar, only when the rows do not fit.
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: ListScrollMetrics.self) { geometry in
                ListScrollMetrics(
                    offset: geometry.contentOffset.y + geometry.contentInsets.top,
                    content: geometry.contentSize.height,
                    visible: geometry.containerSize.height)
            } action: { _, metrics in
                scrollMetrics = metrics
            }
            .overlay(alignment: .trailing) { ListScrollBar(metrics: scrollMetrics) }
            .onAppear {
                // A resumed session can start far down the list.
                DispatchQueue.main.async { followSelection(proxy) }
            }
            .onChange(of: model.activeIndex) { _, _ in followSelection(proxy) }
            .onChange(of: model.isSubmissionSelected) { _, _ in followSelection(proxy) }
        }
        .background(.quaternary.opacity(0.35))
    }

    /// Keeps the selected row inside the visible part of the list.
    private func followSelection(_ proxy: ScrollViewProxy) {
        let target: ListRowID? = model.isSubmissionSelected
            ? .check : model.currentQuestion.map { .question($0.id) }
        guard let target else { return }
        proxy.scrollTo(target)
    }

    private func preview(for question: Question) -> String {
        if model.stage == .starting, model.currentQuestion?.id == question.id {
            return InterviewText.startingStatus
        }
        if model.isListening(on: question) {
            let live = model.liveText(for: question)
            return live.isEmpty ? InterviewText.listeningLabel : live
        }
        switch model.progress[question.id] ?? .unanswered {
        case .withdrawn: return InterviewText.withdrawnLabel
        case .skipped: return InterviewText.skippedLabel
        case .answered: return model.texts[question.id] ?? ""
        case .unanswered: return InterviewText.noAnswer
        }
    }

    // MARK: right — one question

    private func questionPane(_ question: Question) -> some View {
        let withdrawn = model.progress[question.id] == .withdrawn
        let buttons = model.currentButtons
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                // The prompt takes every point the withdraw button leaves; a
                // Spacer beside it would take half of the line.
                Text(question.prompt)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(withdrawn ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                if question.canWithdraw {
                    Button { model.toggleWithdraw() } label: {
                        HStack(spacing: 6) {
                            Text(withdrawn ? InterviewText.restoreQuestionVerb : InterviewText.withdrawVerb)
                            KeyCap(InterviewText.withdrawKey)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(withdrawn ? .semibold : .regular))
                    .foregroundStyle(withdrawn ? Color.orange : Color.secondary)
                    .fixedSize()
                }
            }
            if let context = question.context, !context.isEmpty {
                Text(context)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !buttons.isEmpty {
                // One option per line: a chosen option turns bold and wider, and
                // in a wrapping row that pushed its neighbours onto a new line.
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(buttons.enumerated()), id: \.offset) { index, button in
                        AnswerButtonView(
                            number: index + 1, label: button.label,
                            isSelected: model.selectedButtonIndex == index,
                            isHeard: model.heardButtonIndex == index && model.selectedButtonIndex != index
                        ) { model.chooseButton(at: index) }
                    }
                }
                .padding(.top, 2)
                .disabled(withdrawn)
                .opacity(withdrawn ? 0.45 : 1)
            }
            answerCard(question, withdrawn: withdrawn, hasButtons: !buttons.isEmpty)
                .frame(minHeight: buttons.isEmpty ? 180 : 128)
        }
        .padding(.horizontal, 28)
        .padding(.top, 22)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func answerCard(_ question: Question, withdrawn: Bool, hasButtons: Bool) -> some View {
        let live = model.liveText(for: question)
        let showLive = !model.isEditing
            && (model.isListeningOnCurrent || (model.stage == .transcribing && !live.isEmpty))
        let border: Color = model.isEditing ? .accentColor
            : (model.isListeningOnCurrent ? Color.red.opacity(0.55) : Color.secondary.opacity(0.3))
        return VStack(alignment: .leading, spacing: 8) {
            if showLive {
                ScrollView {
                    Text(live.isEmpty ? InterviewText.listeningLabel : live)
                        .font(.system(size: 16))
                        .foregroundStyle(live.isEmpty ? .tertiary : .primary)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .textSelection(.disabled)
                }
                .contentShape(Rectangle())
                .onTapGesture { model.enterEditing() }
            } else {
                editor(withdrawn: withdrawn, hasButtons: hasButtons)
            }
            HStack(spacing: 12) {
                if model.isListeningOnCurrent, let heard = model.heardButtonIndex {
                    Text(InterviewText.heardNote(model.currentButtons[heard].label, key: heard + 1))
                        .font(.callout)
                        .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 0)
                if !withdrawn && !model.isEditing {
                    MicButton(isListening: model.isListeningOnCurrent, isStarting: model.stage == .starting) { model.handleSpace() }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(border, lineWidth: model.isEditing ? 2 : 1))
        // With buttons the field holds a short note at most; without them it
        // takes the rest of the pane for a spoken answer.
        .frame(height: hasButtons ? 128 : nil)
        .frame(maxHeight: hasButtons ? nil : .infinity)
    }

    private func editor(withdrawn: Bool, hasButtons: Bool) -> some View {
        TextEditor(text: Binding(
            get: { model.currentTranscript },
            set: { model.editDraft($0) }))
        .font(.system(size: 16))
        .foregroundStyle(withdrawn ? .secondary : .primary)
        .scrollContentBackground(.hidden)
        .overlay(alignment: .topLeading) {
            if model.currentTranscript.isEmpty {
                Text(withdrawn ? InterviewText.withdrawnPlaceholder
                    : (hasButtons ? InterviewText.placeholderWithButtons : InterviewText.placeholder))
                    .font(.system(size: 16))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        .focused($editorFocused)
        .disabled(withdrawn)
        .onChange(of: model.editorFocusRequest, initial: true) { _, _ in
            guard model.isEditing else { return }
            let questionIDForFocus = model.currentQuestion?.id
            editorFocused = true
            // Put the cursor after the typed key, not at the start.
            DispatchQueue.main.async {
                if model.isEditing, model.currentQuestion?.id == questionIDForFocus,
                   let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
                    let end = (textView.string as NSString).length
                    textView.setSelectedRange(NSRange(location: end, length: 0))
                }
            }
        }
        .onChange(of: model.isEditing) { _, isEditing in
            if !isEditing { editorFocused = false }
        }
        .onChange(of: editorFocused) { _, isFocused in
            // macOS 26 may hand focus to the first text field the moment the
            // window keys. Drop that first automatic focus once; editing starts
            // from a typed key or a click, which set isEditing first.
            if isFocused, !droppedInitialFocus, !model.isEditing {
                droppedInitialFocus = true
                editorFocused = false
            }
        }
        .onTapGesture { model.enterEditing() }
    }

    // MARK: right — send placeholder

    /// The last row asks for nothing: Enter sends. The pane stays quiet so it
    /// does not compete with the questions.
    private var sendPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "paperplane")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
            Text(InterviewText.sendPlaceholder)
                .foregroundStyle(.secondary)
            let open = model.openQuestions
            if !open.isEmpty {
                LazyVStack(spacing: 4) {
                    Text(InterviewText.openListTitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    ForEach(open, id: \.element.id) { index, question in
                        Button(question.title ?? question.prompt) { model.select(row: index) }
                            .buttonStyle(.link)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 16)
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: bottom — hints and send

    private var footer: some View {
        HStack(alignment: .center, spacing: 14) {
            // The footer keeps one line: when the pane is narrow it drops the
            // status first (an error excepted), then the last hints, rather than
            // wrapping and changing the height of the window's bottom.
            ViewThatFits(in: .horizontal) {
                footerLine(status: true, hints: model.hints.count)
                footerLine(status: false, hints: model.hints.count)
                footerLine(status: false, hints: 2)
                footerLine(status: false, hints: 1)
            }
            .font(.callout)
            Spacer(minLength: 0)
            sendButton
                .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
    }

    private func footerLine(status: Bool, hints count: Int) -> some View {
        HStack(spacing: 14) {
            if (status || model.statusIsError), !model.statusText.isEmpty {
                Text(model.statusText)
                    .foregroundStyle(model.statusIsError ? Color.red
                        : (model.stage == .recording ? Color.red : Color.primary))
                    .lineLimit(model.statusIsError ? 3 : 1)
                    .fixedSize(horizontal: !model.statusIsError, vertical: true)
            }
            ForEach(model.hints.prefix(count)) { hint in
                HStack(spacing: 6) {
                    KeyCap(hint.key)
                    Text(hint.verb).foregroundStyle(.secondary).lineLimit(1)
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var sendButton: some View {
        let label = HStack(spacing: 8) {
            Text(model.stage == .sending ? InterviewText.sendingStatus
                : InterviewText.sendTitle(decided: model.decidedCount, total: model.questions.count))
            KeyCap(InterviewText.submitKey)
        }
        if model.allDecided || model.isSubmissionSelected {
            Button { model.requestCommit() } label: { label }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.stage == .sending)
        } else {
            Button { model.requestCommit() } label: { label }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(model.stage == .sending)
        }
    }
}

// MARK: - parts

private struct QuestionRow: View {
    let prompt: String
    let progress: QuestionProgress
    let preview: String
    let isLive: Bool
    let isCurrent: Bool
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StatusIcon(progress: progress, isLive: isLive)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(prompt)
                    .lineLimit(2)
                    .foregroundStyle(progress == .withdrawn ? .secondary : .primary)
                Text(preview)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(isLive ? AnyShapeStyle(Color.red)
                        : (progress == .answered ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isCurrent ? Color.accentColor.opacity(0.14)
                : (hovering ? Color.primary.opacity(0.06) : .clear),
            in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

private struct CheckRow: View {
    let isCurrent: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "paperplane")
            Text(InterviewText.checkRowTitle)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(
            isCurrent ? Color.accentColor.opacity(0.14)
                : (hovering ? Color.primary.opacity(0.06) : .clear),
            in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

private struct StatusIcon: View {
    let progress: QuestionProgress
    let isLive: Bool

    var body: some View {
        Group {
            if isLive {
                Image(systemName: "mic.fill").foregroundStyle(.red)
            } else {
                switch progress {
                case .answered: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .withdrawn: Image(systemName: "xmark.circle.fill").foregroundStyle(.orange)
                case .skipped: Image(systemName: "forward.circle.fill").foregroundStyle(.secondary)
                case .unanswered: Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: 16)
    }
}

private struct AnswerButtonView: View {
    let number: Int
    let label: String
    let isSelected: Bool
    let isHeard: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text("\(number)")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 18, height: 18)
                    .background(
                        (isSelected ? Color.white.opacity(0.25) : Color.secondary.opacity(0.15)),
                        in: RoundedRectangle(cornerRadius: 5))
                Text(label)
                    .fontWeight(isSelected ? .semibold : .regular)
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .padding(.vertical, 7)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor : Color(nsColor: .textBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isHeard ? Color.accentColor
                        : (isSelected ? Color.accentColor : Color.secondary.opacity(0.3)),
                        lineWidth: isHeard ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(number). \(label)")
    }
}

private struct MicButton: View {
    let isListening: Bool
    let isStarting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                LevelBars(active: isListening)
                Text(isStarting ? InterviewText.startingStatus : (isListening ? InterviewText.micOnLabel : InterviewText.micOffLabel))
            }
            .font(.callout)
            .foregroundStyle(isListening ? Color.red : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LevelBars: View {
    let active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.08, paused: !active)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule()
                        .frame(width: 3, height: active ? 4 + 10 * abs(sin(time * 4 + Double(index) * 0.7)) : 4)
                }
            }
            .frame(height: 14)
        }
    }
}

private struct KeyCap: View {
    let key: String
    init(_ key: String) { self.key = key }

    var body: some View {
        Text(key)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .lineLimit(1)
            .fixedSize()
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5)))
    }
}

/// Where the list is scrolled to, as far as the custom scroll bar needs to know.
struct ListScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var content: CGFloat = 0
    var visible: CGFloat = 0
}

/// A thin, non-interactive scroll bar for the question list. It exists only while
/// the rows do not fit the window.
private struct ListScrollBar: View {
    let metrics: ListScrollMetrics

    var body: some View {
        if metrics.visible > 0, metrics.content > metrics.visible + 1 {
            GeometryReader { proxy in
                let track = proxy.size.height
                let thumb = max(28, track * metrics.visible / metrics.content)
                let maxOffset = metrics.content - metrics.visible
                let progress = min(max(metrics.offset / maxOffset, 0), 1)
                Capsule()
                    .fill(Color.secondary.opacity(0.55))
                    .frame(width: 6, height: thumb)
                    .offset(y: (track - thumb) * progress)
                    .padding(.trailing, 3)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
