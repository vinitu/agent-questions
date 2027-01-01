# Agent Questions

**Give your AI agent the answers it needs without turning your conversation into a long questionnaire.**

Agent Questions is a native macOS app for collecting a batch of decisions from a person. The agent prepares the questions and opens a single window. You answer by voice, choose a button or type, then send the answers back together.

![Agent Questions window showing a question with answer choices and the remaining questions in a sidebar](docs/screenshots/questions.png)

## Why Agent Questions?

An agent often needs several decisions before it can continue. Asking them one at a time interrupts the task, while a long message full of questions is hard to navigate and easy to answer incompletely. This app gives those questions a dedicated place: you can see the list, move between questions, and answer each in the way that suits it.

- **Speak, choose or type.** Use the microphone for an open answer or press a number to choose an option.
- **See your progress.** The sidebar shows each question and its current status. You can return to an earlier answer before sending.
- **Send one result.** The agent receives the original questions in order, together with the decisions you send. Unanswered questions remain marked as unanswered.
- **Keep control.** The app saves a local draft. Closing the window does not send answers, and an interrupted agent can resume the same session.
- **Run speech recognition on your Mac.** Russian dictation uses Apple's on-device speech APIs. Audio and session files stay local. The agent receives the answers you send.

![Agent Questions window with answered questions, answer previews and a selected option](docs/screenshots/answered.png)

*Screenshots show a synthetic interview with example questions and answers.*

## How it works

1. An agent prepares a list of questions and starts an interview through the CLI.
2. You answer in the app. The microphone opens automatically on an unanswered question without buttons. **Space** pauses or restarts it, **Enter** moves to the next question, and number keys choose options.
3. You send the batch by pressing **Enter** on the **Send** row or with **⌘↩**. The agent validates the result and continues the task.

The app currently supports macOS 26 or later on Apple silicon and Russian speech recognition. Questions and typed answers may be written in other languages. See [Speech](#speech) for microphone permissions and Russian dictation setup.

[Get started](#build-and-run) · [Connect an agent](#install-for-agents) · [Keyboard controls](#interview-app) · [CLI reference](#agent-exchange-cli) · [Requirements](docs/requirements.md)

## Build and Run

Use macOS 26 or later and the Swift 6.2+ toolchain from Xcode or its Command Line Tools. The app bundle is ad hoc signed on the build Mac. A local build needs no Apple developer account.

```sh
make check && make install
~/.local/bin/agent-questions --help
```

To try a synthetic two-question interview, create a fresh session ID and run the installed CLI:

```sh
work="$(mktemp -d)" || exit 1
python3 - "$work" <<'PYEXAMPLE'
import json, pathlib, sys, uuid

work = pathlib.Path(sys.argv[1])
questions = json.loads(pathlib.Path("Examples/questions.json").read_text())
questions["session_id"] = str(uuid.uuid4())
(work / "questions.json").write_text(json.dumps(questions, ensure_ascii=False))
PYEXAMPLE
~/.local/bin/agent-questions run --input "$work/questions.json" --output "$work/answers.json"
```

Answer in the window, select the **Send** row, and press **Enter**. The CLI writes the result to `"$work/answers.json"`. The example uses synthetic data. A real agent can use the [shared skill](skills/agent-questions/SKILL.md) to prepare and validate batches.

`make check` builds both products, runs the core, app state machine, AppKit keyboard and capture tests, validates the shared agent skill contract, exercises the CLI, runs a hermetic CLI integration suite (`scripts/integration-test.sh`: LaunchServices attachment, stale-app rejection, cancellation during attachment, stub-app round trips, timeout, cancel, second-writer and closed-draft recovery in a temporary store via `$AGENT_QUESTIONS_STORE_DIR`) and verifies the signature of `dist/Agent Questions.app`.

The version comes from git, not from the sources: CI checks each push to `main` and then creates a tag and release (`vX.Y.Z`), `make app` writes `git describe --tags` without the `v` into the app's `CFBundleShortVersionString`, and `agent-questions --version` prints the version of the app it would launch. `make version` shows the value a build would use. The existing `dev` branch has its own release workflow and shares the same tag sequence, so releasing from both branches can produce releases from different histories.

On Macs whose toolchain is the Command Line Tools (no Xcode), the Makefile builds against the bundled `MacOSX26.sdk`: the macOS 27 SDK expresses the SwiftUI property wrappers as macros whose plugin ships with full Xcode only. A full Xcode toolchain ignores this override and uses its default SDK.

## Install for Agents

Install the CLI and signed app for the current macOS account, without sudo:

```sh
make check && make install
```

This copies `agent-questions` to `~/.local/bin` and Agent Questions.app to `~/Applications`. Ensure `~/.local/bin` is on `PATH`. The CLI locates the app in `dist/`, `~/Applications`, or `/Applications`; `$AGENT_QUESTIONS_APP_BUNDLE` overrides that lookup. `make install` replaces a previous current-user installation.

The canonical shared skill is [`skills/agent-questions/SKILL.md`](skills/agent-questions/SKILL.md). To expose it from a consuming project, run these commands at that project's root, replacing the repository path with the actual checkout:

```sh
repo=/path/to/agent-questions
mkdir -p .agents/skills .claude/skills
ln -s "$repo/skills/agent-questions" .agents/skills/agent-questions
ln -s "$repo/skills/agent-questions" .claude/skills/agent-questions
```

Codex discovers `.agents/skills/`; Claude Code discovers `.claude/skills/`. The `ln` commands deliberately fail rather than replace an existing skill. The skill launches interviews only on an explicit user request, retains the session ID across an interrupted wait, and returns validated ordered answers to the initiating task.

## Agent Exchange CLI

Commands:

```sh
agent-questions run --input questions.json --output answers.json [--timeout <seconds>]
agent-questions resume <session-id> [--timeout <seconds>]
agent-questions status <session-id>
```

- `run` validates the input (schema version 1, `ru-RU`, unique non-empty question ids, size limits), creates the session, records the output destination in the session state, opens the signed app with `--session <id>` and waits. On submission it writes the result atomically to the output path — exactly once; an existing output file is never overwritten.
- `resume` finds a session by id and waits on its original output destination, even if the first launcher was interrupted or timed out. If an unfinished session has no live app holder, it reopens the signed app for that session; if the app is still open, it waits on the existing session. Only one CLI waiter can hold a session at a time.
- `status` prints one machine-readable JSON line: `session_id`, `state` (`waiting`, `drafting`, `submitted`, `partial`), `result_status`, `output_path`, `output_ready` and `holder_pid`. The app publishes `drafting` only once the draft has loaded. A `submitted` or `partial` session has an internal result. Wait for CLI success or `output_ready: true` before reading the destination. This flag compares the delivered result with the validated session result. New commits also pin the exact internal result bytes. The `legacy_submitted` flag identifies a submitted result from before source and result digests. Only those sessions can use the helper’s `--legacy-submitted` compatibility option.

Exit codes: `0` success; `64` bad arguments; `65` invalid input; `66` unknown session or missing input file; `69` app missing or failed to launch; `70` internal error; `73` session exists, is held by another writer, or the output file already exists; `74` write failure; `75` the interview closed without submitting or the wait timed out; `130` cancelled by signal.

For exit `73`, stderr contains a JSON object with `error` and `message`. Preserve an existing file on `output_exists`. For `session_exists` or `busy`, check `status` using the requested `session_id`. If a busy `run` left no session (status exits `66`), wait for the other interview to finish and retry `run` with the same input, ID and output. Resume an existing unfinished interview. Both commands check the destination before waiting and again at publication. Lock I/O failures use exit `74`.

Closing the interview releases the waiter and saves the draft. After cancellation, timeout or closure, use `resume` with the same ID. If delivery fails, restore access to the original destination and available disk space, then resume. Preserve any different file at that path. An empty failed launch can be retried after cleanup. The CLI and app use an exclusive file lock for ownership and a separate readiness marker. A PID file alone is treated as stale. Close older versions before upgrading the app and CLI together.

## Interview App

One window, built for the fewest keys: the list of questions on the left, the selected question and its answer on the right. Each row shows a status icon and a preview of the answer; the last row, `Send`, lists links to the remaining unanswered questions, and Enter there sends the batch. Clicking a row selects it. The design is in [docs/interview-mockup.html](docs/interview-mockup.html).

The microphone opens by itself on a question that has no answer yet and no answer buttons, and the live transcript shows while you speak. A question with buttons waits for a number key or Space, so the room is not recorded as its answer. Then:

| Key | Action |
|---|---|
| Enter | Keep what was said and go to the next question. On the `Send` row: send. |
| Space | Pause the microphone (keeps what was said) or open it again. |
| 1…6 | Select a numbered option and advance. Digits without a matching button start a text answer. |
| Any letter | Start typing; the answer field opens with that letter. |
| Backspace | Withdraw the question (only when the agent allowed it); again to bring it back. |
| Escape | Drop the current take. In the answer field: leave the field. |
| Up/Down | Select a row. |
| Command-Return | Send from anywhere. |

Hiding or minimizing the interview stops capture and cancels queued microphone starts. The current transcription can finish in the background. Press Space to resume a paused take on the same row. Escape during transcription after Space discards that replacement. Escape during a pending text edit dismisses the editor and keeps the words.

Pressing Space during transcription of the previous question queues the microphone for the selected question. Space again cancels the request. Clicking a live transcript opens the editor after the final words arrive. If a recording fails, the app keeps the previous text and flags that question for review. Retry, edit, choose a button or press Enter to keep the displayed answer or leave it unanswered. Moving away preserves the warning, including after reopening the draft. Closing during a recording waits for the final words and their save. A failed close keeps the interview available for correction.

The footer shows the available keys and `Send N/M ⌘↩`. During submission it shows progress and disables repeat sends. Sending with open questions is allowed: they arrive as `unanswered` and the status is `partial`. Drafts autosave. Closing or quitting keeps a resumable draft and writes no result. A launch without a session does not leave an idle window; `resume` reopens an unfinished session when no live interview holds it.

To keep the microphone closed until you press Space:

```sh
defaults write com.vinitu.agentquestions AutoListen -bool false
```

To let it open by itself on questions with buttons too:

```sh
defaults write com.vinitu.agentquestions AutoListenOnButtons -bool true
```

The result is bound to the session: `schema_version`, the matching `session_id`, the ordered source questions with all original fields, and `answer_text` for every item, with a value of `null` unless the item is `answered`. A button answer also has `choice_id` (`yes`, `no` or the choice id). Withdrawn questions arrive as `withdrawn`.

### Answer buttons

A question can ask for buttons. All of them are optional:

```json
{
  "id": "reminder",
  "title": "Reminder",
  "prompt": "Is a reminder needed?",
  "yes": true,
  "no": "No, not needed",
  "withdraw": true,
  "choices": [{"id": "later", "label": "Decide later"}]
}
```

`title` is the short name shown in the list (the prompt is used without it). `yes` and `no` take `true` for the standard `Yes` / `No` label or a string for your own label. `withdraw: true` lets the user withdraw the question. `choices` holds up to four more buttons. The buttons are numbered in this order: yes, no, then the choices.

## Session Storage

The app was called Voice Questions until 2026-12-07 (repository `vinitu/voice-questions`, CLI `voice-questions`, bundle id `com.vinitu.voicequestions`). Sessions under the old `~/Library/Application Support/VoiceQuestions/` and the old `VOICE_QUESTIONS_*` variables are not read; the new bundle id asks for microphone and speech-recognition permission once, and `AutoListen` is read from `com.vinitu.agentquestions`.

Sessions live in `~/Library/Application Support/AgentQuestions/sessions/<uuid>/` (directories `0700`, files `0600`), outside repositories and synced folders. Each holds `input.json`, `session.json` (state, result status, output path), an atomically saved `draft.json` separate from the final output, and `result.json` once submitted. User content never goes into logs; the CLI prints only counts and paths.

Each new session pins the original ordered questions with a digest. A changed input or an unknown question in the draft stops reopening and leaves the draft intact. Older drafts without a digest require review of existing decisions on first use. Both the CLI and the skill reject duplicate JSON keys. Pass the session ID returned by `prepare` to `vq_batch.py summarize "$dir" --session-id "$session_id"`.

## Speech

New takes use the macOS default input. The window has no device picker or playback.

The primary engine is `SpeechAnalyzer` + `DictationTranscriber` (`progressiveLongDictation`, `ru-RU`, on-device). It gives the live transcript while you speak and the same final text as `longDictation`. Russian dictation assets must be enabled once per Mac (Системные настройки → Клавиатура → Диктовка). When the dictation pipeline yields nothing, the recorded file is transcribed through `SFSpeechRecognizer` with `requiresOnDeviceRecognition` as the documented fallback. Measurements are recorded in [docs/prototype-evidence.md](docs/prototype-evidence.md).

Every take is bound to its question. Enter moves on at once and the final text lands on its own question when it is ready; a dropped take is ignored. Silence or a failed take shows its error on the question and keeps any earlier answer; the microphone does not reopen there until you press Space. A denied permission or a missing device stops the microphone opening by itself. Draft text is cleaned from dictation-command markup before export.

A take is marked in the draft before capture starts. Text typed during recognition stays separate until the take finishes. After an interruption, check the displayed text before sending. Enter confirms it. If the device failed, any recorded fragment stays local until a new fragment replaces it, you resolve the question or you submit. A partial audio file cannot supply a final answer through fallback recognition.

## AppleScript Debugging

The signed bundle includes `AgentQuestions.sdef`. AppleScript targets the same live interview model as the keyboard; it cannot bypass capture, validation or export rules.

```applescript
tell application id "com.vinitu.agentquestions"
    get {session id, selected row, question count, current question id, interview state}
    type answer "Synthetic answer" -- sets the answer, stays on the question
    next question                   -- Enter
    choose option 1                 -- key 1
    withdraw question               -- Backspace
    toggle recording                -- Space
    move up
    move down
    submit answers                  -- Command-Return
end tell
```

Read-only properties: `session id`, `selected row` (one-based; `question count + 1` is the `Send` row), `question count`, `current question id`, `interview state` (`ready`, `starting`, `recording`, `transcribing`, `answered`, `withdrawn`, `failed`, `editing`, `review`, `sending`), `answer text`, `is recording`, `all decided` and `auto listen`. Query answer text only when needed for local debugging; do not put real transcripts into logs. `scripts/scripting-check.sh` drives the dictionary against a synthetic session through the waiting CLI. It uses a private temporary store and disables auto-listening for that launch only. It refuses to run during an existing interview. Otherwise, it opens a synthetic interview on your desktop. Leave its keyboard focus undisturbed until the check finishes.

## Review

Install [RevMux](https://github.com/umputun/revmux) and authenticate Claude Code and Codex. `make review-config` shows the resolved `focused` profile. Create a review round and use the `scope` path printed by RevMux to describe the diff and checks reviewers should examine.

```sh
revmux new --task feature-review --run 01-initial
revmux --task feature-review --run 01-initial
```

For changes to the interview, ask reviewers to check that accepted answers survive delayed updates and that the launcher reads only a result the user submitted. Use synthetic data for review context. RevMux keeps round files under `.revmux/tasks/`.

## License

MIT. See [LICENSE](LICENSE).
