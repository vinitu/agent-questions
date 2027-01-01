#!/usr/bin/env bash
# Static, synthetic contract checks for the shared agent skill. Live discovery
# and interview runs are separate acceptance checks because they need an agent
# CLI, a desktop, and user-reviewed answers.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR

python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

root = Path(os.environ["ROOT_DIR"])
skill_path = root / "skills/agent-questions/SKILL.md"
text = skill_path.read_text(encoding="utf-8")
readme = (root / "README.md").read_text(encoding="utf-8")

errors = []
def require(condition, message):
    if not condition:
        errors.append(message)

require(text.startswith("---\n"), "SKILL.md must start with YAML front matter")
parts = text.split("---\n", 2)
require(len(parts) == 3, "SKILL.md front matter must be closed")
if len(parts) == 3:
    metadata = {}
    for line in parts[1].splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            metadata[key.strip()] = value.strip()
    require(metadata.get("name") == "agent-questions", "skill name must be agent-questions")
    require(bool(metadata.get("description")), "skill description must be nonempty")
    require("explicitly" in metadata.get("description", ""),
            "description must limit invocation to an explicit user request")

required_skill_text = [
    "agent-questions run",
    "agent-questions resume",
    "agent-questions status",
    "output_ready",
    "schema_version",
    "session_id",
    "source_ref",
    "answer_state",
    "answer_text",
    "submitted",
    "interrupted",
    "withdrawn",
    "choice_id",
    '"withdraw"',
    '"yes"',
    ".agents/skills/",
    ".claude/skills/",
]
# Discovery commands are documented in README; the skill itself links agents to
# the same installation contract through the required directories.
for needle in required_skill_text:
    require(needle in text or needle in readme, f"missing contract text: {needle}")

for needle in ["make check && make install", "~/.local/bin", "~/Applications",
               ".agents/skills/agent-questions", ".claude/skills/agent-questions"]:
    require(needle in readme, f"README installation is missing: {needle}")

require("/Users/" not in text, "skill must not hardcode a machine-specific home directory")
require("partial" in text and "unanswered" in text and "Do not act" in text,
        "skill must say that unanswered and skipped items are never acted on")
require("title" in text and "choice_id" in text,
        "skill must document the title and choice_id fields")
require("same task" in text, "skill must return answers to the initiating task")

questions = json.loads((root / "Examples/questions.json").read_text(encoding="utf-8"))
result = json.loads((root / "Examples/result.json").read_text(encoding="utf-8"))
require(questions["schema_version"] == 1, "example input schema must be version 1")
require(questions["locale"] == "ru-RU", "example locale must be ru-RU")
uuid.UUID(questions["session_id"])
ids = [question["id"] for question in questions["questions"]]
require(len(ids) == len(set(ids)) and all(ids), "example question IDs must be unique and nonempty")
require(result["session_id"] == questions["session_id"], "example result session must match")
require([item["question"]["id"] for item in result["items"]] == ids,
        "example result must preserve question order")
for item in result["items"]:
    require(item["question"] in questions["questions"],
            "example result must preserve the complete source question")
    require((item["answer_text"] is not None) == (item["answer_state"] == "answered"),
            "example answer_text must match answer_state")
    if "choice_id" in item:
        require(item["answer_state"] == "answered", "choice_id needs an answered item")
    if item["answer_state"] == "withdrawn":
        require(item["question"].get("withdraw") is True, "withdrawn needs withdraw: true")
require(any("choice_id" in item for item in result["items"]),
        "the example result must show a button answer")

# --- the helper script: prepare builds a valid input, summarize checks a result ---
helper = root / "skills/agent-questions/scripts/vq_batch.py"
require(helper.is_file(), "the skill must ship scripts/vq_batch.py")
require("scripts/vq_batch.py" in text, "SKILL.md must point at the helper script")

def run_helper(*args):
    return subprocess.run([sys.executable, str(helper), *args], capture_output=True, text=True)

if helper.is_file():
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        sample = [
            {"title": "Storage: renewal", "prompt": "Renew the storage?",
             "context": "It ends today.", "choices": ["Renew", "Do not renew"],
             "withdraw": True, "source_ref": "synthetic:one"},
            {"prompt": "Is a key needed?", "yes": True, "no": "No, the shared one is enough"},
            {"id": "own-id", "prompt": "Third question?"},
            {"prompt": "Fourth question?", "withdraw": True},
        ]
        (scratch / "questions.json").write_text(json.dumps(sample, ensure_ascii=False), encoding="utf-8")
        done = run_helper("prepare", str(scratch / "questions.json"), "--dir", str(scratch / "batch"))
        require(done.returncode == 0, f"prepare failed: {done.stderr}")
        if done.returncode == 0:
            info = json.loads(done.stdout)
            made = json.loads((scratch / "batch/input.json").read_text(encoding="utf-8"))
            uuid.UUID(made["session_id"])
            require(made["schema_version"] == 1 and made["locale"] == "ru-RU", "prepared input header")
            require([q["id"] for q in made["questions"]] == ["q01", "q02", "own-id", "q04"], "generated ids")
            require(made["questions"][0]["choices"] == [{"id": "c1", "label": "Renew"},
                                                         {"id": "c2", "label": "Do not renew"}],
                    "string choices become id and label objects")
            require(made["questions"][0]["withdraw"] is True, "withdraw is kept")
            require(made["questions"][1]["yes"] is True and made["questions"][1]["no"] == "No, the shared one is enough",
                    "yes and no buttons are kept")
            require(oct((scratch / "batch").stat().st_mode & 0o777) == "0o700", "batch dir is private")
            require(oct((scratch / "batch/input.json").stat().st_mode & 0o777) == "0o600", "input is private")
            require(info["session_id"] == made["session_id"], "prepare reports the session id")

            # a result: a choice button, a yes button, one unanswered, one withdrawn
            items = [
                {"question": made["questions"][0], "answer_state": "answered",
                 "answer_text": "Renew", "choice_id": "c1"},
                {"question": made["questions"][1], "answer_state": "answered",
                 "answer_text": "Yes", "choice_id": "yes"},
                {"question": made["questions"][2], "answer_state": "unanswered", "answer_text": None},
                {"question": made["questions"][3], "answer_state": "withdrawn", "answer_text": None},
            ]
            result = {"schema_version": 1, "session_id": made["session_id"],
                      "status": "partial", "items": items}
            answers = scratch / "batch/answers.json"
            answers.write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")
            def summarize():
                return run_helper("summarize", str(scratch / "batch"), "--session-id", info["session_id"])

            require(run_helper("summarize", str(scratch / "batch")).returncode == 2,
                    "summarize requires the original session id")
            different = str(uuid.uuid4())
            for first in (different, info["session_id"]):
                repeated = run_helper("summarize", str(scratch / "batch"), "--session-id", first,
                                      "--session-id", info["session_id"])
                require(repeated.returncode == 2, "reject a repeated session id even when the last one matches")
            source = scratch / "batch/input.json"
            source.write_text(json.dumps(dict(made, session_id=different)))
            answers.write_text(json.dumps(dict(result, session_id=different)))
            require(summarize().returncode == 3, "reject a matching pair from another interview")
            source.write_text(json.dumps(made))
            answers.write_text(json.dumps(result).replace('"answer_text": "Renew"',
                r'"answer_text": "Renew", "answer_\u0074ext": "Changed"'))
            require(summarize().returncode == 3, "reject duplicate escaped keys in nested answers")
            answers.write_text(json.dumps(result))
            summary = summarize()
            require(summary.returncode == 0, f"summarize failed: {summary.stderr}")
            if summary.returncode == 0:
                report = json.loads(summary.stdout)
                require(report["session_id"] == info["session_id"], "summary reports verified session")
                require(report["status"] == "partial"
                        and report["counts"] == {"answered": 2, "withdrawn": 1, "skipped": 0, "unanswered": 1},
                        "summarize counts")
                require(report["items"][0]["choice_id"] == "c1"
                        and report["items"][0]["source_ref"] == "synthetic:one"
                        and report["items"][1]["choice_id"] == "yes",
                        "summarize keeps choice_id and source_ref")

            legacy = dict(result, status="submitted")
            answers.write_text(json.dumps(legacy), encoding="utf-8")
            require(summarize().returncode == 3, "new submitted results cannot have unanswered items")
            legacy_summary = run_helper("summarize", str(scratch / "batch"), "--session-id",
                                        info["session_id"], "--legacy-submitted")
            require(legacy_summary.returncode == 0 and json.loads(legacy_summary.stdout)["status"] == "partial",
                    "legacy submitted batches with unanswered questions are reported as partial")

            for change in (
                {"question": dict(items[0]["question"], source_ref="synthetic:other")},
                {"question": dict(items[0]["question"], prompt="Different?")},
                {"choice_id": "c2"},
                {"choice_id": "missing"},
                {"answer_text": " "},
            ):
                damaged = dict(result, items=[dict(items[0], **change), *items[1:]])
                answers.write_text(json.dumps(damaged), encoding="utf-8")
                require(summarize().returncode == 3,
                        "summarize must reject mismatched source fields, buttons and answers")

            # the app writes the session id in capitals; it is the same session
            result["session_id"] = made["session_id"].upper()
            answers.write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")
            require(summarize().returncode == 0,
                    "summarize must accept the session id in capitals")
            result["session_id"] = str(uuid.uuid4())
            answers.write_text(json.dumps(result), encoding="utf-8")
            require(summarize().returncode == 3,
                    "summarize must reject a result of another session")
            result["session_id"] = made["session_id"]
            result["items"] = [items[1], items[0], items[2], items[3]]
            answers.write_text(json.dumps(result), encoding="utf-8")
            require(summarize().returncode == 3,
                    "summarize must reject changed question order")
            result["items"] = [items[0], items[1],
                               {"question": made["questions"][2], "answer_state": "withdrawn",
                                "answer_text": None}, items[3]]
            answers.write_text(json.dumps(result), encoding="utf-8")
            require(summarize().returncode == 3,
                    "summarize must reject a withdrawal the question does not allow")

            for malformed in ("[]", "null", "{", '{"schema_version":true}', '{"items":{}}'):
                answers.write_text(malformed, encoding="utf-8")
                rejected = summarize()
                require(rejected.returncode == 3 and "error" in json.loads(rejected.stderr),
                        "malformed output must give JSON and exit 3")
            answers.unlink()
            absent = summarize()
            require(absent.returncode == 3 and "error" in json.loads(absent.stderr), "missing answers give 3")
            (scratch / "batch").chmod(0o755)
            existing = run_helper("prepare", str(scratch / "questions.json"), "--dir", str(scratch / "batch"))
            require(existing.returncode == 2 and (scratch / "batch").stat().st_mode & 0o777 == 0o755,
                    "an existing directory is never changed")
            (scratch / "boundary.json").write_text(json.dumps([{"prompt":"x"*10000, "title":"🚲"*50}]))
            require(run_helper("prepare", str(scratch / "boundary.json"), "--dir", str(scratch / "edge")).returncode == 0,
                    "exact byte limits are inclusive")

        exact = [{"prompt": "Synthetic", "id": " item ", "source_ref": " ref ",
                  "choices": [{"id": " opt ", "label": "Option"}]}]
        raw_path = scratch / "opaque.json"
        raw_path.write_text(json.dumps(exact))
        kept = run_helper("prepare", str(raw_path), "--dir", str(scratch / "exact"))
        require(kept.returncode == 0 and json.loads((scratch / "exact/input.json").read_text())["questions"] == exact,
                "preserve opaque ids and source references verbatim")
        exact_info = json.loads(kept.stdout)
        exact_item = {"question": exact[0], "answer_state": "answered", "answer_text": "Option", "choice_id": " opt "}
        (scratch / "exact/answers.json").write_text(json.dumps({
            "schema_version": 1, "session_id": exact_info["session_id"], "items": [exact_item], "status": "submitted"}))
        verified = run_helper("summarize", str(scratch / "exact"), "--session-id", exact_info["session_id"])
        row = json.loads(verified.stdout)["items"][0]
        require((row["id"], row["source_ref"], row["choice_id"]) == (" item ", " ref ", " opt "),
                "opaque references survive the complete handoff")
        for raw in (' ' * 4_096_001 + json.dumps(exact), r'[{"prompt":"a","pr\u006fmpt":"b"}]',
                    '[{"prompt":"x","choices":[{"id":"PRIVATE_MARK","label":"A"},{"id":"PRIVATE_MARK","label":"B"}]}]'):
            raw_path.write_text(raw)
            rejected = run_helper("prepare", str(raw_path), "--dir", str(scratch / "invalid"))
            require(rejected.returncode == 2 and "PRIVATE_MARK" not in rejected.stderr + rejected.stdout,
                    "reject oversized or ambiguous input without printing ids")

        for bad, why in (
            ([{"prompt": "x", "id": " " + "x"*2000}], "count leading bytes of ids"),
            ([{"prompt": "x", "choices": [{"id": " ", "label": "X"}]}], "blank choice id"),
            ([{"prompt": "  "}], "blank prompt"),
            ([{"prompt": "x"*10001}], "long prompt"),
            ([{"prompt": "x", "context": "я"*5001}], "long context"),
            ([{"prompt": "x", "source_ref": "x"*2001}], "long source"),
            ([{"prompt": "x", "id": "x"*2001}], "long ID"),
            ([{"prompt": "x", "choices": [{"id": None, "label": 13}]}], "invalid choice types"),
            ([{"prompt": "x", "choices": [{"id": "x"*501, "label": "a"}]}], "choice ID limit"),
            ([{"prompt": "x", "choices": ["я"*1001]}], "long label"),
            ([{"prompt": "a"*10000} for _ in range(52)], "encoded input limit"),
            ([{"id":"é","prompt":"x"},{"id":"e\u0301","prompt":"y"}], "canonical duplicate"),
            ([{"prompt": "x", "title": "🚲" * 51}], "long title"),
            ([{"prompt": "x", "surprise": 1}], "unknown field"),
            ([{"id": "a", "prompt": "x"}, {"id": "a", "prompt": "y"}], "duplicate ids"),
            ([{"prompt": "x", "choices": ["a", ""]}], "blank choice"),
            ([{"prompt": "x", "choices": ["a", "b", "c", "d", "e"]}], "five choices"),
            ([{"prompt": "x", "yes": False}], "yes: false"),
            ([{"prompt": "x", "withdraw": False}], "withdraw: false"),
            ([{"prompt": "x", "no": True, "choices": [{"id": "no", "label": "No"}]}], "reserved choice id"),
            ([], "empty list"),
        ):
            (scratch / "bad.json").write_text(json.dumps(bad), encoding="utf-8")
            require(run_helper("prepare", str(scratch / "bad.json"), "--dir", str(scratch / "bad")).returncode == 2,
                    f"prepare must reject: {why}")

with tempfile.TemporaryDirectory() as tmp:
    fake = Path(tmp)
    trace = fake / "unexpected"
    for command in ["pgrep", "pkill", "defaults", "rm", "mktemp"]:
        stub = fake / command
        stub.write_text("#!/bin/sh\n" + ("exit 0\n" if command == "pgrep" else 'echo called >> "$TRACE"\n'))
        stub.chmod(0o700)
    guard = subprocess.run(["bash", str(root / "scripts/scripting-check.sh")],
        env=dict(os.environ, PATH=tmp + ":" + os.environ["PATH"], TRACE=str(trace), HOME=tmp),
        capture_output=True, text=True)
    require(guard.returncode == 1 and "already running" in guard.stdout and not trace.exists(),
            "a live interview must abort GUI checks before preferences, cleanup or launch")
for folder in ("AgentQuestionsApp", "AgentQuestionsAppCore"):
    for path in (root / "Sources" / folder).glob("*.swift"):
        source = path.read_text()
        require("speechDebugLog" not in source and "/tmp/vq-speech-debug" not in source,
                f"{path.name} must not silently record interview diagnostics")
view = (root / "Sources/AgentQuestionsApp/InterviewView.swift").read_text()
require("ScrollView { sendPlaceholder }" in view and "ScrollView {\n                            questionPane" in view,
        "both long questions and the list on Send must scroll")
require(view.count(".onTapGesture { model.enterEditing() }") >= 2 and "editorFocusRequest, initial: true" in view,
        "live and committed answers both open the editor with focus")

if errors:
    for error in errors:
        print(f"FAIL skill contract: {error}", file=os.sys.stderr)
    raise SystemExit(1)
print("skill contract: all checks green")
PY
