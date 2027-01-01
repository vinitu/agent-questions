#!/usr/bin/env python3
"""Helpers for the agent-questions skill (standard library only).

  vq_batch.py prepare QUESTIONS.json [--dir DIR]
      Build the version-1 input file from a simple list of questions, in a new
      private directory, and print where everything is.

  vq_batch.py summarize DIR --session-id UUID [--legacy-submitted]
      Check the result file of a finished interview against its input and print
      a compact summary of the answers.

Both commands print one JSON document on stdout. A failure prints
{"error": "..."} on stderr and exits non-zero: 2 for bad arguments or input,
3 when a result does not match its input.
"""
import argparse
import json
import os
import sys
import tempfile
import uuid
import unicodedata
from pathlib import Path

SCHEMA_VERSION = 1
LOCALE = "ru-RU"
MAX_QUESTIONS = 200
MAX_CHOICES = 4
MAX_LABEL_BYTES = 2_000
MAX_INPUT_BYTES = 512_000
MAX_RAW_BYTES = 4_096_000  # Allows whitespace and escaped Unicode in the source list.
FIELD_BYTES = {"id": 2000, "title": 200, "prompt": 10000, "context": 10000, "source_ref": 2000}
QUESTION_KEYS = {"id", "title", "prompt", "context", "choices", "source_ref", "yes", "no", "withdraw"}
RESERVED_CHOICE_IDS = {"yes", "no"}


def fail(message, code=2):
    print(json.dumps({"error": message}, ensure_ascii=False), file=sys.stderr)
    raise SystemExit(code)


def nonblank(value):
    return isinstance(value, str) and bool(value.replace("\u200b", "").strip())


def text_field(raw, key, index, required=False):
    value = raw.get(key)
    if value is None:
        if required:
            fail(f"question {index}: '{key}' is required")
        return None
    if not nonblank(value):
        fail(f"question {index}: '{key}' must be a nonblank string")
    if key not in ("id", "source_ref"):
        value = value.strip()
    if len(value.encode("utf-8")) > FIELD_BYTES[key]:
        fail(f"question {index}: '{key}' exceeds {FIELD_BYTES[key]} bytes")
    return value


def build_choices(raw, index):
    choices = raw.get("choices")
    if choices is None:
        return None
    if not isinstance(choices, list) or not choices:
        fail(f"question {index}: 'choices' must be a nonempty list")
    if len(choices) > MAX_CHOICES:
        fail(f"question {index}: at most {MAX_CHOICES} choices")
    built, seen = [], set()
    for number, item in enumerate(choices, start=1):
        if isinstance(item, str):
            choice = {"id": f"c{number}", "label": item.strip()}
        elif isinstance(item, dict) and set(item) == {"id", "label"}:
            if not all(isinstance(item[k], str) for k in ("id", "label")):
                fail(f"question {index}: choice id and label must be strings")
            choice = {"id": item["id"], "label": item["label"].strip()}
        else:
            fail(f"question {index}: a choice is a string or an object with id and label")
        if not nonblank(choice["id"]) or not nonblank(choice["label"]):
            fail(f"question {index}: a choice has an empty id or label")
        if len(choice["id"].encode()) > 500 or len(choice["label"].encode()) > MAX_LABEL_BYTES:
            fail(f"question {index}: choice id or label too long")
        normalized = unicodedata.normalize("NFC", choice["id"])
        if normalized in seen:
            fail(f"question {index}: choice id appears twice")
        if choice["id"] in RESERVED_CHOICE_IDS and raw.get(choice["id"]) is not None:
            fail(f"question {index}: the choice id '{choice['id']}' is taken by the {choice['id']} button")
        seen.add(normalized)
        built.append(choice)
    return built


def build_question(index, raw):
    if not isinstance(raw, dict):
        fail(f"question {index}: must be an object")
    if any(value is None for value in raw.values()):
        fail(f"question {index}: omit optional fields instead of null")
    unknown = sorted(set(raw) - QUESTION_KEYS)
    if unknown:
        fail(f"question {index}: unknown fields")
    question = {"id": text_field(raw, "id", index) or f"q{index:02d}"}
    title = text_field(raw, "title", index)
    if title:
        question["title"] = title
    question["prompt"] = text_field(raw, "prompt", index, required=True)
    context = text_field(raw, "context", index)
    if context:
        question["context"] = context
    choices = build_choices(raw, index)
    if choices:
        question["choices"] = choices
    for key in ("yes", "no"):
        label = raw.get(key)
        if label is None:
            continue
        if label is True:
            question[key] = True
        elif nonblank(label):
            if len(label.strip().encode("utf-8")) > MAX_LABEL_BYTES:
                fail(f"question {index}: the '{key}' label is too long")
            question[key] = label.strip()
        else:
            fail(f"question {index}: '{key}' is true or a nonblank label; leave it out instead of false")
    withdraw = raw.get("withdraw")
    if withdraw is not None:
        if withdraw is not True:
            fail(f"question {index}: 'withdraw' is true; leave it out otherwise")
        question["withdraw"] = True
    source_ref = text_field(raw, "source_ref", index)
    if source_ref:
        question["source_ref"] = source_ref
    return question


def same_session(left, right):
    """Session ids are UUIDs: the app writes them in capitals, so compare the values."""
    try:
        return (isinstance(left, str) and isinstance(right, str)
                and str(uuid.UUID(left)) == left.lower() == right.lower())
    except ValueError:
        return False


def write_private(path, content):
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    descriptor = os.open(path, flags, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        handle.write(content)


def unique_fields(pairs):
    fields = {}
    seen = set()
    for key, value in pairs:
        normalized = unicodedata.normalize("NFC", key)
        if normalized in seen:
            raise ValueError("duplicate key")
        seen.add(normalized)
        fields[key] = value
    return fields


def read_document(path, limit=None):
    with path.open("rb") as stream:
        data = stream.read(limit + 1 if limit is not None else -1)
    if limit is not None and len(data) > limit:
        raise ValueError("size limit exceeded")
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique_fields)


def prepare(args):
    raw = read_document(Path(args.questions), MAX_RAW_BYTES)
    if isinstance(raw, dict) and isinstance(raw.get("questions"), list):
        raw = raw["questions"]
    if not isinstance(raw, list) or not raw:
        fail("the questions file must hold a nonempty JSON list")
    if len(raw) > MAX_QUESTIONS:
        fail(f"at most {MAX_QUESTIONS} questions in one batch")

    questions = [build_question(number, item) for number, item in enumerate(raw, start=1)]
    ids = [unicodedata.normalize("NFC", q["id"]) for q in questions]
    if len(ids) != len(set(ids)):
        fail("question ids must be unique")

    session_id = str(uuid.uuid4())
    payload = {"schema_version": SCHEMA_VERSION, "session_id": session_id,
               "locale": LOCALE, "questions": questions}
    serialized = json.dumps(payload, ensure_ascii=False, indent=2)
    if len(serialized.encode("utf-8")) > MAX_INPUT_BYTES:
        fail(f"the encoded batch exceeds {MAX_INPUT_BYTES} bytes")
    if args.dir:
        directory = Path(args.dir)
        # Exclusive creation also rejects symlinks. Never chmod a caller's directory.
        directory.mkdir(parents=True, exist_ok=False, mode=0o700)
    else:
        directory = Path(tempfile.mkdtemp(prefix="agent-questions.", dir=os.environ.get("TMPDIR") or None))
    input_path, output_path = directory / "input.json", directory / "answers.json"
    write_private(input_path, serialized)
    print(json.dumps({"dir": str(directory), "session_id": session_id,
                      "input": str(input_path), "output": str(output_path),
                      "questions": len(questions)}, ensure_ascii=False))


def summarize(args):
    directory = Path(args.dir)
    source = read_document(directory / "input.json", MAX_INPUT_BYTES)
    result = read_document(directory / "answers.json")
    for data in (source, result):
        if (not isinstance(data, dict) or type(data.get("schema_version")) is not int
                or data["schema_version"] != SCHEMA_VERSION):
            fail("expected a schema version 1 object", 3)
    if set(source) != {"schema_version", "session_id", "locale", "questions"} or set(result) != {
            "schema_version", "session_id", "status", "items"}:
        fail("unexpected document fields", 3)
    if (source.get("locale") != LOCALE or not isinstance(source.get("questions"), list)
            or not source["questions"] or not all(isinstance(q, dict) for q in source["questions"])):
        fail("invalid source questions", 3)
    if not all(same_session(doc.get("session_id"), args.session_id) for doc in (source, result)):
        fail("the result belongs to another session", 3)
    status = result.get("status")
    if status not in ("submitted", "partial"):
        fail("unexpected result status", 3)
    items = result.get("items")
    if not isinstance(items, list):
        fail("the result has no items", 3)
    questions = source["questions"]
    if len(items) != len(questions):
        fail("the result has the wrong number of questions", 3)

    counts = {"answered": 0, "withdrawn": 0, "skipped": 0, "unanswered": 0}
    summary = []
    for question, item in zip(questions, items):
        # Python considers True == 1. Compare typed JSON values instead.
        if (not isinstance(item, dict)
                or set(item) - {"question", "answer_state", "answer_text", "choice_id"}
                or json.dumps(item.get("question"), sort_keys=True) != json.dumps(question, sort_keys=True)):
            fail("the result must preserve the original questions and order", 3)
        state = item.get("answer_state")
        if not isinstance(state, str) or state not in counts:
            fail("unknown answer_state", 3)
        text = item.get("answer_text")
        if "answer_text" not in item or (text is not None) != (state == "answered"):
            fail("answer_text must be present exactly for answered items", 3)
        if state == "answered" and not nonblank(text):
            fail("an answer must have nonblank text", 3)
        if "choice_id" in item:
            buttons = {c["id"]: c["label"] for c in question.get("choices", [])}
            for key in ("yes", "no"):
                if key in question:
                    buttons[key] = key.title() if question[key] is True else question[key]
            choice = item["choice_id"]
            if (state != "answered" or not isinstance(choice, str)
                    or buttons.get(choice) != text):
                fail("choice_id does not match the original button and answer", 3)
        if state == "withdrawn" and question.get("withdraw") is not True:
            fail("withdrawal is not allowed for this question", 3)
        counts[state] += 1
        entry = {"id": question["id"], "title": question.get("title") or question["prompt"],
                 "state": state, "answer": text}
        if item.get("choice_id"):
            entry["choice_id"] = item["choice_id"]
        if question.get("source_ref"):
            entry["source_ref"] = question["source_ref"]
        summary.append(entry)
    # Match the CLI's read-only compatibility with older completed batches.
    if status == "submitted" and counts["unanswered"]:
        if not args.legacy_submitted:
            fail("submitted result has unanswered questions", 3)
        status = "partial"
    if status == "partial" and not counts["unanswered"]:
        fail("the result status does not match the unanswered questions", 3)
    print(json.dumps({"session_id": str(uuid.UUID(args.session_id)), "status": status,
                      "counts": counts, "items": summary},
                     ensure_ascii=False, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    prepare_parser = sub.add_parser("prepare")
    prepare_parser.add_argument("questions")
    prepare_parser.add_argument("--dir")
    prepare_parser.set_defaults(run=prepare)
    summarize_parser = sub.add_parser("summarize")
    summarize_parser.add_argument("dir")
    summarize_parser.add_argument("--session-id", required=True, action="append")
    summarize_parser.add_argument("--legacy-submitted", action="store_true",
                                  help="read known pre-digest results with the old submitted status")
    summarize_parser.set_defaults(run=summarize)
    args = parser.parse_args()
    if args.command == "summarize":
        if len(args.session_id) != 1:
            fail("--session-id must be supplied exactly once")
        args.session_id = args.session_id[0]
    try:
        args.run(args)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RecursionError) as error:
        fail(f"invalid or unreadable batch ({type(error).__name__})", 3 if args.command == "summarize" else 2)


if __name__ == "__main__":
    main()
