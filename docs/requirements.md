# Agent Questions Requirements

## Scope

A local agent prepares questions in Russian and launches Agent Questions on the same Mac. The user records or types answers, reviews them, and submits the batch. The original agent reads the reviewed answers and continues its task. The first supported agents are Claude Code and Codex.

Use Swift, Swift Package Manager, SwiftUI, and AVFoundation. Start with Apple Speech `SpeechAnalyzer` and `DictationTranscriber` for `ru-RU`. If the prototype needs a fallback, test `SFSpeechRecognizer` with on-device recognition required. Prepare any required language assets before going offline. Keep typed answers available if offline speech cannot run. The starter targets macOS 26 or later. Verify the exact API and supported macOS versions on the target Macs during the prototype. Keep the app buildable locally with ad hoc signing, a stable bundle identifier and no Apple developer account.

## Interview Window

The window is built for the fewest keys and clicks. The design is in [interview-mockup.html](interview-mockup.html).

- Show one native interview window. On the left is the ordered question list. Each row shows a status icon, the question's `title` (or its prompt) and a short preview of its answer. The list scrolls to the selected row and draws its own scroll bar when the rows do not fit. The last row is `Send`. Clicking a row selects it. On the right are the question, its context, the answer buttons and the answer card. The footer shows the status line, the keys that work right now, and the button `Send N/M ⌘↩`, where N counts the decided questions.
- The microphone opens by itself on a selected question that has no answer yet and no answer buttons; a question with buttons waits for a number key or Space (`AutoListenOnButtons -bool true` lets it open there too). The live transcript shows in the answer card while the user speaks. The user can turn this off with Space (pause) or with `defaults write com.vinitu.agentquestions AutoListen -bool false`. The microphone never opens on an answered, skipped or withdrawn question, on the `Send` row, while the user types, or after the user dropped a take on the same question.
- Keys outside the answer field:
  - **Enter** keeps what was said and selects the next question. With nothing said it moves on and the question stays without an answer. On the `Send` row Enter sends the batch.
  - **Space** pauses the microphone and keeps what was said, or opens it again. Space can re-record an answered question; a silent re-take keeps the old answer.
  - **1…6** press an answer button. The button's label becomes the answer, and the next question opens.
  - **Any letter** (also with Shift) starts typing: the answer field opens with that letter. While a take is running, the keys wait until its text arrives and are added after it.
  - **Backspace** or **Delete** withdraws the question if the agent allowed it, and moves on. On a withdrawn question it brings the question back. No question is ever struck through: a withdrawn one is grey, with its own icon and the label `Withdrawn`.
  - **Escape** drops the current take without saving it.
  - **Up/Down** select a row. Held arrows repeat. Every other key acts once per press; key repeat and key-up do nothing.
  - **Command-Return** sends the batch from anywhere, also from inside the answer field.
- In the answer field, Enter leaves the field and selects the next question, Shift-Return adds a new line, and Escape leaves the field. The field holds the answer: an empty field means no answer. Clicking the answer card opens the field too. macOS 26 may focus the first text field when the window opens; the app drops that automatic focus once.
- The question pane shows no counter (`Question N of M`): the list on the left already shows where the user is.
- The key hints at the bottom stay on one line and every key cap is shown whole. When the pane is too narrow, the status goes first (an error is always kept), then the last hints. The answer card's microphone label is `Microphone off`, `Starting the microphone…` during preparation, or `Listening` only during capture; the key for it is in the hints. Previews in the list start with a capital letter: `No answer`, `Skipped`, `Withdrawn`.
- Answer buttons come from the question: `yes`, then `no`, then up to four `choices`. A spoken answer that names a button highlights it but does not press it. The buttons stand one per line, so choosing one never moves the others, and a question with buttons gets a short answer field (a few lines) under them; a question without buttons gives the rest of the pane to the field. On a withdrawn question the buttons are dimmed and disabled, and the empty field says `Withdrawn: the agent gets no answer. Backspace restores the question`.
- Every take is bound to the question that started it. Enter moves on at once; the final text lands on its own question later, and a dropped take is ignored. Selecting the next question opens the microphone only after the previous take has finished.
- Silence or a failed take shows its error on the question and does not reopen the microphone there; the user can retry with Space, press a button or type. A missing microphone permission or device stops the microphone opening by itself until the user presses Space. A failed replacement or lost speech requires review. Enter on the failed question explicitly keeps its displayed text or leaves the question unanswered. The review flag survives navigation and reopening. A successful replacement, edit, withdrawal or button choice resolves it.
- The `Send` row asks for no review: its pane shows only a quiet send placeholder (a grey paper plane and `Press Enter to send the answers`) and, under it, the titles of the questions that have no answer yet as links that open them; the row itself is grey, not highlighted. Its status line says how many questions have no answer. Sending is allowed with open questions: they export as `unanswered` and the result status is `partial`. Sending while a take is running waits for its text.
- Drafts autosave after every change. Closing during a live recording waits for transcription and persistence. A failure keeps the session open for correction. Closing or quitting before sending leaves a resumable draft and writes no result. The window closes after a successful send.
- Ship a signed AppleScript dictionary for local debugging. It reads the session and selection state and has commands for Up/Down, Space, Enter, the number keys, Backspace, typing an answer and sending. AppleScript commands call the same interview model and cannot bypass capture, validation, single-writer or export rules.

## Agent Exchange

Implement `agent-questions run --input /path/to/questions.json --output /path/to/answers.json`, `agent-questions resume <session-id>` and `agent-questions status <session-id>`. The launcher validates input and opens the app with the prepared session. It waits for a committed submission. The app and persistent session continue independently when the invoking agent interrupts its wait. `resume` uses the original output destination and reopens an unfinished session when no live app holds it.

- In version 1, input is UTF-8 JSON with `schema_version`, UUID `session_id`, `locale` (`ru-RU`) and an ordered `questions` array. Each question has a unique, nonempty `id`, a nonempty `prompt`, an optional short `title` for the list (at most 200 bytes, not blank), optional `context`, optional opaque `source_ref`, and optional answer buttons: `yes` and `no` (`true` for the standard `Yes` / `No` label, or a string with a custom label), `withdraw: true` when the user may withdraw the question, and up to four `choices` with stable IDs and labels. A choice may not use the id `yes` or `no` when that button exists. Define and test input limits before opening the app. Reject unsupported versions, malformed input and duplicate IDs.
- Output has `schema_version`, matching `session_id`, `status` (`submitted` or `partial`) and ordered `items`. Each item contains the source `question`, `answer_state` (`answered`, `skipped`, `withdrawn` or `unanswered`), and `answer_text` (the answer for `answered`, `null` otherwise). When the user pressed a button, an `answered` item also has `choice_id`: `yes`, `no` or the choice id. `answer_text` then holds the button's label; when the user edits the text afterwards, `choice_id` is dropped. `withdrawn` is allowed only for a question with `withdraw: true`. Preserve source question fields and order. `submitted` means every question has an answer, a skip or a withdrawal. `partial` means at least one question is `unanswered`.
- Persist a take marker before opening the microphone and keep pending typing separate from the previous answer. An interrupted take must be reviewed on reopening. Reject changes to a session's original questions and unknown draft questions. Require confirmation of existing decisions from older sessions without a source digest.
- Write the final result atomically after user submission. Reject a stale or mismatched result. A repeat launch for a live session must not create a second writer. Cancellation, invalid input, failed writes and timed-out waits must have distinguishable outcomes. The `status` field `output_ready` confirms that the requested file matches the validated committed result. Closing an interview without sending releases the waiter with code 75. Document the exact CLI behavior and recoverability with the implementation.
- In Claude Code and Codex, verify the original task can retrieve the complete ordered result after interrupting the wait. After the direct CLI and the pilot pass, add one shared skill at `skills/agent-questions/SKILL.md`. Document discovery under `.agents/skills/` for Codex and `.claude/skills/` for Claude Code. The skill prepares questions on explicit request, invokes the CLI, retains the session ID and passes the reviewed result to the same task.

See [example input](../Examples/questions.json) and [example result](../Examples/result.json).

## Storage and Recovery

- Store sessions in user-only directories outside repositories and synced folders. Save drafts atomically and separately from the final output. Keep user content, audio and device identifiers out of logs and review inputs.
- Record only on the selected question, while the window shows that it listens. Stop cleanly after a user stop, device removal or app quit. Keep accepted answers on permission errors, silent audio and transcription failures. Offer typing, retry and skip when capture fails.
- Keep local audio while it is needed for playback or draft recovery. Remove it on submit or discard. Return reviewed text and question data to the agent. The agent validates the session, IDs and current source state before acting. Replaying a result should have no repeated side effect.
- Keep the first version local. Reading questions aloud, remote agent support and installer distribution are follow-up work.

## Acceptance

1. Build from a clean checkout with `make check`. It covers shared JSON and storage validation, the interview state machine and keyboard policy, CLI integration, timeout and cancel recovery, reopening a closed draft, and the signed app bundle.
2. Run the signed app with a synthetic two-question batch. Without clicking, answer one question by voice and Enter, one with a number key, and withdraw or skip as the batch allows. Check that the microphone opens by itself, that Space pauses it and Escape drops a take, and that no output exists before the send. The result must preserve source fields, IDs and order, and carry `choice_id` for the button answer. Run `scripts/scripting-check.sh` against a separate synthetic session.
3. Test microphone permission, denial, device loss, silence, consecutive takes, typing during a take, correcting a transcript, closing with a saved draft, resuming, and a second session while one interview is active. Check the row icons and previews, and that the microphone runs only on the selected unanswered question.
4. Measure 10 synthetic or consented Russian answers up to 30 seconds each while offline with required assets ready. Aim for a median of 5 seconds or less between stop and transcript and for at least 8 of 10 answers to need no meaningful correction. Keep any real audio and transcripts outside the checkout.
5. Run a supervised end-to-end pilot before shipping the skill. Then test skill discovery, a fully accepted batch and interrupted-wait recovery in both supported agents.

## Apple References

- [SwiftUI](https://developer.apple.com/documentation/swiftui)
- [AVFoundation capture devices](https://developer.apple.com/documentation/avfoundation/avcapturedevice)
- [DictationTranscriber](https://developer.apple.com/documentation/speech/dictationtranscriber)
- [Microphone authorization](https://developer.apple.com/documentation/bundleresources/requesting-authorization-for-media-capture-on-macos)
- [Local code identity](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)
