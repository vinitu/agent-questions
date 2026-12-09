# Acceptance battery

Run `make check` first. The interactive checks below use the synthetic batch in `Examples/acceptance-30.json`; keep all session files and results outside the checkout. Start with no Agent Questions window open. Before `make acceptance N=2`, make sure `~/Desktop/agent-questions-acceptance.json` does not exist.

```sh
make acceptance N=2
```

The signed app opens one window and brings it forward. Keep the session ID printed by the CLI.

## Two-question interview flow

1. Confirm the ordered list is on the left with a status icon and an answer preview per row, and `Send` as the last row. The right pane shows the prompt (no question counter), the answer buttons and the answer card. The footer shows the keys that work now and `Send 0/2 ⌘↩`.
2. Without pressing anything, confirm the microphone opens on the first question and the live transcript appears while you speak.
3. Press Enter. The selection moves to the second question at once; the first row gets its final text a moment later, and only then does the microphone open on the second question.
4. Press a number key for a button on the second question. Its label becomes the answer, and the `Send` row opens with a quiet send placeholder and no answer list. Confirm `All questions answered` and that no output file exists yet.
5. Press Enter on the `Send` row. The window closes, the CLI exits 0, and the result has `status: submitted`, both answers, `choice_id` for the button answer, the same session ID and the original question fields in input order.
6. In another session, withdraw the first question with Backspace and send with Command-Return while the second question has no answer. Confirm the result is `partial` with `withdrawn` and `unanswered` items and no text for them.

## Recovery and boundaries

- Start a session, type a synthetic answer (start with any letter), close the app before sending, and confirm no output was written. Run `agent-questions resume <session-id>` and confirm the answer returns.
- Press Space during a take: the microphone pauses, keeps what was said, and does not reopen on the next question until Space is pressed again.
- Press Escape during a take: nothing is saved, and the microphone does not reopen on that question until you leave it and come back.
- Start typing during a take: the typed letters appear after the spoken text once it arrives.
- Hold Enter, Space and Backspace through a key repeat; each must act once. Inside the answer field, Space types a space, Backspace deletes text, Shift-Return adds a line and Escape leaves the field.
- Stay silent during a take and stop it: the question shows the silence error, keeps any earlier answer and does not reopen the microphone by itself.
- Verify a live session cannot be opened by a second app or CLI writer. Verify `resume` reopens a closed draft and uses the original output destination.
- Check permission denial and microphone removal on the signed app: the microphone must stop opening by itself. Record any permission prompt after rebuilding.

## Evidence

Record the app build and macOS version, whether permission prompts reappeared, whether capture and transcription worked offline, and any recovery failures. Do not place real questions, transcripts, recordings or session state in this repository.

- 2026-12-06, macOS 26, ad hoc signed `dist/Agent Questions.app`: the scripted AppleScript dictionary pass `scripts/scripting-check.sh` succeeded end to end (properties, `move down`, `type answer`, `accept answer`, gated `submit answers`; the CLI waiter exported `submitted` with both synthetic answers, original fields and source refs). `submit answers` replies with error -609 because the app terminates synchronously after a commit; the check tolerates it. The pass caught a regression: macOS 26 auto-focuses the first text field when the window keys, which engaged editing at open so Space could land in the editor; the app now drops that first automatic focus and the router hands editor keys to the interview unless `isEditing` is true. Still interactive-only: permission denial and device loss, silence and retry, consecutive recordings, the offline measurement, the supervised pilot, and live skill checks in both agents.
