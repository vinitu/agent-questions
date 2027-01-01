#!/bin/bash
# Hermetic CLI integration test: runs against a temporary store through
# AGENT_QUESTIONS_STORE_DIR with a stub app, so no user data is touched.
# Usage: scripts/integration-test.sh <path-to-agent-questions>
set -eu

CLI="$1"
[ -x "$CLI" ] || { echo "cli not executable: $CLI"; exit 1; }

BG_PID=""
WORK="$(mktemp -d -t vq-integration.XXXXXX)"
export WORK
STORE="$WORK/store"
OUT="$WORK"
export AGENT_QUESTIONS_STORE_DIR="$STORE"
cleanup() {
    [ -z "$BG_PID" ] || { kill "$BG_PID" 2>/dev/null || true; }
    for pid_file in "$WORK/stale-app.pid" "$WORK/attach-app.pid" "$WORK/delayed-app.pid"; do
        [ ! -f "$pid_file" ] || kill "$(cat "$pid_file")" 2>/dev/null || true
    done
    find "$STORE" -name test-app.pid -type f -exec sh -c 'kill "$(cat "$1")" 2>/dev/null || true' _ {} \; 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

run_expect() { # expected-exit label command...
    local expected="$1"; shift
    local label="$1"; shift
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    if [ "$expected" != "$rc" ]; then
        echo "FAIL $label: expected exit $expected, got $rc" >&2
        exit 1
    fi
    echo "ok $label"
}

# stub app: a real Mach-O (LaunchServices refuses script bundles), compiled
# once per run. Consumes --session <id>, marks the session complete with a
# valid partial result.
STUB_APP="$WORK/stub.app"
STUB="$STUB_APP/Contents/MacOS/AgentQuestions"
mkdir -p "$(dirname "$STUB")"
cat > "$STUB_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AgentQuestions</string>
<key>CFBundleIdentifier</key><string>com.example.agentquestions.integration</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleName</key><string>Agent Questions Integration Stub</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>9.8.7-stub</string>
</dict></plist>
PLIST
cat > "$WORK/stubmain.swift" <<'SWIFT'
import Foundation
import AppKit
_ = NSApplication.shared.setActivationPolicy(.prohibited)
NSApplication.shared.finishLaunching()

let args = CommandLine.arguments
if !args.contains("--session") {
    let marker = Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("stale-app.pid")
    try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(to: marker)
    Thread.sleep(forTimeInterval: 120)
    exit(0)
}
let idIndex = args.firstIndex(of: "--session").map { $0 + 1 } ?? 0
let sessionID = args.count > idIndex ? args[idIndex] : ""
let storeBase = ProcessInfo.processInfo.environment["AGENT_QUESTIONS_STORE_DIR"] ?? ""
let directory = storeBase + "/" + sessionID
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    .write(to: URL(fileURLWithPath: directory + "/app.lock"))

let inputURL = URL(fileURLWithPath: directory + "/input.json")
let inputData = try! Data(contentsOf: inputURL)
let input = try! JSONSerialization.jsonObject(with: inputData) as! [String: Any]
let questions = input["questions"] as! [[String: Any]]
if questions.first?["source_ref"] as? String == "integration/quick-close" {
    let path = URL(fileURLWithPath: directory + "/session.json")
    var record = try! JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
    record["state"] = "drafting"
    record["attachment_id"] = args[args.firstIndex(of: "--attachment")! + 1]
    try! FileManager.default.removeItem(atPath: directory + "/app.lock")
    try! JSONSerialization.data(withJSONObject: record).write(to: path, options: .atomic)
    exit(0)
}
let half = questions.count / 2

var items: [[String: Any]] = []
for (index, question) in questions.enumerated() {
    var item: [String: Any] = ["question": question]
    if index < half {
        item["answer_state"] = "answered"
        item["answer_text"] = "answered \(index + 1)"
    } else {
        item["answer_state"] = "unanswered"
        item["answer_text"] = NSNull()
    }
    items.append(item)
}

let result: [String: Any] = [
    "schema_version": 1,
    "session_id": sessionID,
    "status": "partial",
    "items": items,
]
let resultData = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
try! resultData.write(to: URL(fileURLWithPath: directory + "/result.json"))

let recordURL = URL(fileURLWithPath: directory + "/session.json")
var record = try! JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as! [String: Any]
record["state"] = "complete"
record["result_status"] = "partial"
record["updated_at_unix"] = Date().timeIntervalSince1970
let recordData = try! JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted])
try! recordData.write(to: recordURL, options: .atomic)
if questions.contains(where: { ($0["source_ref"] as? String) == "integration/delayed-exit" }) {
    let workDirectory = Bundle.main.bundleURL.deletingLastPathComponent()
    let marker = workDirectory.appendingPathComponent("delayed-app.pid")
    let release = workDirectory.appendingPathComponent("delayed-app-release")
    try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(to: marker)
    while !FileManager.default.fileExists(atPath: release.path) {
        Thread.sleep(forTimeInterval: 0.05)
    }
}
SWIFT
swiftc -suppress-warnings -o "$STUB" "$WORK/stubmain.swift" \
    || { echo "stub compile failed"; exit 1; }

export STORE_BASE="$STORE" AGENT_QUESTIONS_APP_BUNDLE="$WORK/stub.app"

python3 - "$WORK" <<'PYEOF'
import json, uuid, sys
work = sys.argv[1]
def question(i, kind):
    q = {"id": f"iq{i:02d}", "prompt": f"Integration question {i}"}
    if kind == "choice":
        q["choices"] = [{"id": "a", "label": "First"}, {"id": "b", "label": "Second"}]
    if i == 1:
        q.update(yes=True, source_ref="caf\u00e9")
    if i % 3 == 0:
        q["source_ref"] = f"integration/{i}"
    return q
doc = {"schema_version": 1, "session_id": str(uuid.uuid4()), "locale": "ru-RU",
       "questions": [question(i, "choice") for i in range(1, 13)]}
json.dump(doc, open(f"{work}/questions.json", "w"), ensure_ascii=False)
PYEOF
SID="$(python3 -c "import json; print(json.load(open('$WORK/questions.json'))['session_id'])")"

run_expect 66 "status unknown session" "$CLI" status 00000000-0000-0000-0000-000000000000
run_expect 64 "status malformed id" "$CLI" status not-a-uuid
run_expect 64 "resume rejects an invalid timeout" "$CLI" resume "$SID" --timeout nope
for invalid in inf nan 1e99 -1 0; do
    run_expect 64 "run rejects timeout $invalid" "$CLI" run --input "$WORK/questions.json" --output "$OUT/no.json" --timeout "$invalid"
    run_expect 64 "resume rejects timeout $invalid" "$CLI" resume "$SID" --timeout "$invalid"
done
for flag in --input --output --timeout; do
    run_expect 64 "run rejects repeated $flag" "$CLI" run --input "$WORK/questions.json" \
        --output "$OUT/no.json" --timeout 1 "$flag" 2
done
python3 - "$WORK" "$CLI" <<'PYEOF'
import json, pathlib, subprocess, sys
work = pathlib.Path(sys.argv[1])
batch = json.loads((work / "questions.json").read_text())
batch["questions"][0]["id"] = batch["questions"][1]["id"] = "PRIVATE_MARK"
path = work / "duplicate.json"
path.write_text(json.dumps(batch))
proc = subprocess.run([sys.argv[2], "run", "--input", str(path), "--output", str(work / "unused")],
                      capture_output=True)
assert proc.returncode == 65 and b"Question 2" in proc.stderr and b"PRIVATE_MARK" not in proc.stdout + proc.stderr
print("ok duplicate question IDs are not logged")
PYEOF
run_expect 74 "destination parent is a file" "$CLI" run --input "$WORK/questions.json" --output "$WORK/questions.json/out.json"
run_expect 66 "run missing input" "$CLI" run --input "$WORK/nope.json" --output "$OUT/a.json"

printf '{"schema_version":9}' > "$WORK/bad.json"
run_expect 65 "run unsupported schema" "$CLI" run --input "$WORK/bad.json" --output "$OUT/b.json"

echo stale > "$OUT/c.json"
run_expect 73 "run refuses existing output" "$CLI" run --input "$WORK/questions.json" --output "$OUT/c.json"
rm "$OUT/c.json"

run_expect 69 "run without app" env AGENT_QUESTIONS_APP_BUNDLE=/nonexistent.app "$CLI" run --input "$WORK/questions.json" --output "$OUT/d.json"
version_out=$("$CLI" --version)
[ "$version_out" = "agent-questions 9.8.7-stub" ] || { echo "FAIL --version reads the bundle: got '$version_out'" >&2; exit 1; }
echo "ok --version reads the launched bundle's version"
version_out=$(env AGENT_QUESTIONS_APP_BUNDLE=/nonexistent.app "$CLI" --version)
case "$version_out" in "agent-questions unknown"*) echo "ok --version without an app says unknown";;
    *) echo "FAIL --version without app: got '$version_out'" >&2; exit 1;; esac
COUNT="$(find "$STORE" -name session.json 2>/dev/null | wc -l | tr -d ' ')"
if [ "$COUNT" != "0" ]; then echo "FAIL launch failure left $COUNT sessions" >&2; exit 1; fi
echo "ok launch failure leaves no session"

mkdir "$STORE/launch.lock.guard"
run_expect 74 "run reports launch lock I/O" "$CLI" run --input "$WORK/questions.json" --output "$OUT/final.json"
rmdir "$STORE/launch.lock.guard"
run_expect 0 "run happy path" "$CLI" run --input "$WORK/questions.json" --output "$OUT/final.json"
python3 - "$OUT/final.json" <<'PYEOF'
import json, sys
result = json.load(open(sys.argv[1]))
items = result["items"]
assert result["status"] == "partial", result["status"]
assert len(items) == 12
assert items[0]["answer_text"].startswith("answered"), items[0]["answer_text"]
assert items[0]["answer_state"] == "answered"
assert items[-1]["answer_state"] == "unanswered" and items[-1]["answer_text"] is None
assert items[2]["question"].get("source_ref") == "integration/3"
print("ok result binding preserved")
PYEOF

python3 - "$WORK" <<'PYEOF'
import json, pathlib, sys, uuid
work = pathlib.Path(sys.argv[1])
batch = json.loads((work / "questions.json").read_text())
batch["session_id"] = str(uuid.uuid4())
batch["questions"][0]["source_ref"] = "integration/quick-close"
(work / "quick.json").write_text(json.dumps(batch))
PYEOF
run_expect 75 "immediate close after attaching" "$CLI" run --input "$WORK/quick.json" --output "$OUT/quick-out.json" --timeout 1
[ ! -e "$OUT/quick-out.json" ] || exit 1

# A successful run can return before the just-submitted app process exits.
# Starting another run during that short window should wait for termination.
SID_DELAY="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); d['questions'][0]['source_ref']='integration/delayed-exit'; json.dump(d, open('$WORK/delayed-exit.json','w')); print(d['session_id'])")"
run_expect 0 "run with delayed app exit" "$CLI" run --input "$WORK/delayed-exit.json" --output "$OUT/delayed-first.json"
DELAY_PID="$(cat "$WORK/delayed-app.pid")"
kill -0 "$DELAY_PID" || { echo "FAIL app exited before immediate next run" >&2; exit 1; }
SID_NEXT="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); json.dump(d, open('$WORK/next-run.json','w')); print(d['session_id'])")"
NEXT_LOG="$WORK/next-run.log"
"$CLI" run --input "$WORK/next-run.json" --output "$OUT/next-answers.json" >"$NEXT_LOG" 2>&1 &
NEXT_PID="$!"
BG_PID="$NEXT_PID"
sleep 0.2
if ! kill -0 "$NEXT_PID" 2>/dev/null; then
    cat "$NEXT_LOG" >&2
    echo "FAIL back-to-back run exited before the previous app was released" >&2
    exit 1
fi
NEXT_STATE="$("$CLI" status "$SID_NEXT" | python3 -c "import json,sys; print(json.load(sys.stdin)['state'])")"
if [ "$NEXT_STATE" != "waiting" ]; then
    cat "$NEXT_LOG" >&2
    echo "FAIL back-to-back run did not wait for the previous app: $NEXT_STATE" >&2
    exit 1
fi
touch "$WORK/delayed-app-release"
if ! wait "$NEXT_PID"; then
    BG_PID=""
    cat "$NEXT_LOG" >&2
    echo "FAIL back-to-back run failed after previous app exited" >&2
    exit 1
fi
BG_PID=""
echo "ok run while previous app exits"
echo "ok back-to-back run waits for app termination"

run_expect 73 "repeat run refused" "$CLI" run --input "$WORK/questions.json" --output "$OUT/x.json"
run_expect 73 "resume with existing output refused" "$CLI" resume "$SID"

"$CLI" status "$SID" | python3 -c 'import json,sys; assert json.load(sys.stdin)["output_ready"] is True'
python3 - "$CLI" "$WORK" "$SID" <<'PYEOF'
import json, pathlib, subprocess, sys
cli, root, sid = sys.argv[1:]
work = pathlib.Path(root)
helper = "skills/agent-questions/scripts/vq_batch.py"
original = (work / "questions.json").read_text()
(work / "input.json").write_text(original)
output = work / "final.json"
valid = output.read_text()
def verify(raw, expected):
    output.write_text(raw)
    (work / "answers.json").write_text(raw)
    ready = json.loads(subprocess.check_output([cli, "status", sid]))["output_ready"]
    summary = subprocess.run([sys.executable, helper, "summarize", root, "--session-id", sid],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    assert ready is expected and summary.returncode == (0 if expected else 3), (ready, summary.returncode, raw[:50])
verify(valid, True)
for target, field, value in [
    ("item", "choice_id", None), ("question", "title", None), ("root", "schema_version", 1.0),
    ("question", "yes", 1), ("item", "extra", 1), ("root", "extra", 1),
    ("root", "session_id", sid.replace("-", "")),
    ("question", "source_ref", "cafe\u0301"), ("question", "withdraw", False),
]:
    data = json.loads(valid)
    item = data["items"][0]
    {"root": data, "item": item, "question": item["question"]}[target][field] = value
    verify(json.dumps(data), False)
verify(valid.rstrip()[:-1] + ", }", False)
output.write_text(valid)
for field, value in [("prompt", "\u200b"), ("id", "\u200b"), ("choices", []), ("source_ref", " "),
                     ("context", " "), ("withdraw", False), ("title", None), ("yes", 1)]:
    data = json.loads(original)
    data["questions"][0][field] = value
    invalid = work / "invalid.json"
    invalid.write_text(json.dumps(data))
    raw = work / "raw.json"
    raw.write_text(json.dumps(data["questions"]))
    for command, code in [([cli, "run", "--input", str(invalid), "--output", str(work / "invalid-out.json")], 65),
                          ([sys.executable, helper, "prepare", str(raw), "--dir", str(work / "invalid")], 2)]:
        check = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        assert check.returncode == code, (field, check.returncode)
print("ok CLI and helper agree on source and result validation")
PYEOF
python3 - "$OUT/final.json" <<'PYEOF'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(json.dumps(json.loads(p.read_text()))[:-1] + r', "sta\u0074us":"submitted"}')
PYEOF
"$CLI" status "$SID" | python3 -c 'import json,sys; assert not json.load(sys.stdin)["output_ready"]'
echo "ok status rejects duplicate escaped fields"
rm "$OUT/final.json"
"$CLI" status "$SID" | python3 -c 'import json,sys; assert json.load(sys.stdin)["output_ready"] is False'
echo "ok status distinguishes submission from delivery"
cp "$STORE/$SID/session.json" "$WORK/original-record"
python3 - "$STORE/$SID/session.json" "$SID_NEXT" <<'PYEOF'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
d = json.loads(p.read_text())
d["session_id"] = sys.argv[2]
p.write_text(json.dumps(d))
PYEOF
run_expect 70 "resume rejects a record from another complete session" "$CLI" resume "$SID"
[ ! -e "$OUT/final.json" ] || exit 1
python3 - "$WORK/original-record" "$STORE/$SID/session.json" "$WORK/blocked/result.json" <<'PYEOF'
import json, sys, pathlib
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
d["output_path"] = sys.argv[3]
pathlib.Path(sys.argv[2]).write_text(json.dumps(d))
PYEOF
touch "$WORK/blocked"
run_expect 74 "resume rejects a file as destination parent" "$CLI" resume "$SID"
rm "$WORK/blocked"
mkdir -m 500 "$WORK/blocked"
run_expect 74 "resume handles a read-only destination" "$CLI" resume "$SID"
chmod 700 "$WORK/blocked"
cp "$WORK/original-record" "$STORE/$SID/session.json"
run_expect 0 "resume re-exports committed result" "$CLI" resume "$SID" --timeout 0.75
[ -f "$OUT/final.json" ] || { echo "FAIL resume exported nothing" >&2; exit 1; }
echo "ok resume re-export wrote the file"

# A stale process with the same bundle identifier cannot accept a new
# --session argument from LaunchServices. The CLI must detect it before open.
open -a "$STUB_APP"
for _ in $(seq 1 100); do
    [ -f "$WORK/stale-app.pid" ] && break
    sleep 0.1
done
if [ ! -f "$WORK/stale-app.pid" ]; then
    echo "FAIL stale app process did not start" >&2
    exit 1
fi
SID_STALE="$(python3 - "$WORK/questions.json" "$WORK/stale.json" <<'PYEOF'
import json, sys, uuid
doc = json.load(open(sys.argv[1]))
doc["session_id"] = str(uuid.uuid4())
json.dump(doc, open(sys.argv[2], "w"))
print(doc["session_id"])
PYEOF
)"
run_expect 69 "stale running app rejected before launch" \
    "$CLI" run --input "$WORK/stale.json" --output "$OUT/stale-answers.json"
run_expect 66 "stale app rejection removes empty session" "$CLI" status "$SID_STALE"
kill "$(cat "$WORK/stale-app.pid")" 2>/dev/null || true
rm -f "$WORK/stale-app.pid"
echo "ok stale app does not swallow session arguments"

# fresh session: timeout path; the test app attaches and then waits without submitting.
SID2="$(python3 -c "import json,uuid; d=json.load(open('$WORK/questions.json')); d['session_id']=str(uuid.uuid4()); json.dump(d, open('$WORK/q2.json','w')); print(d['session_id'])")"
SLOW_APP_BUNDLE="$WORK/slow.app"
SLOW_APP="$SLOW_APP_BUNDLE/Contents/MacOS/AgentQuestions"
mkdir -p "$(dirname "$SLOW_APP")"
cp "$STUB_APP/Contents/Info.plist" "$SLOW_APP_BUNDLE/Contents/Info.plist"
python3 - "$SLOW_APP_BUNDLE/Contents/Info.plist" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("com.example.agentquestions.integration", "com.example.agentquestions.integration.slow"))
PYEOF
cat > "$WORK/slowmain.swift" <<'SWIFT'
import Foundation
import AppKit
_ = NSApplication.shared.setActivationPolicy(.prohibited)
NSApplication.shared.finishLaunching()
let args = CommandLine.arguments
let i = args.firstIndex(of: "--session")! + 1
let id = args[i]
let base = ProcessInfo.processInfo.environment["AGENT_QUESTIONS_STORE_DIR"]!
let fd = open(base + "/" + id + "/app.lock.guard", O_CREAT | O_RDWR, 0o600)
precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    .write(to: URL(fileURLWithPath: base + "/" + id + "/app.lock"))
let directory = URL(fileURLWithPath: base + "/" + id)
// The CLI must wait for readiness before starting its timeout.
Thread.sleep(forTimeInterval: 2)
try! Data("\(getpid())\n".utf8).write(to: directory.appendingPathComponent("app.lock.ready"))
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    .write(to: directory.appendingPathComponent("test-app.pid"))
let path = directory.appendingPathComponent("session.json")
var record = try! JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
record["attachment_id"] = args[args.firstIndex(of: "--attachment")! + 1]
try! JSONSerialization.data(withJSONObject: record).write(to: path, options: .atomic)
Thread.sleep(forTimeInterval: 120)
SWIFT
swiftc -suppress-warnings -o "$SLOW_APP" "$WORK/slowmain.swift"

run_expect 75 "run timeout" env AGENT_QUESTIONS_APP_BUNDLE="$SLOW_APP_BUNDLE" "$CLI" run --input "$WORK/q2.json" --output "$OUT/slow.json" --timeout 1.5
run_expect 0 "status after timeout exists" "$CLI" status "$SID2"
touch "$OUT/slow.json"
run_expect 73 "resume rejects an occupied path while drafting" "$CLI" resume "$SID2" --timeout 1
rm "$OUT/slow.json"
mv "$STORE/$SID2/wait.lock.guard" "$WORK/original-wait-guard"
mkdir "$STORE/$SID2/wait.lock.guard"
run_expect 74 "resume reports wait lock I/O" "$CLI" resume "$SID2" --timeout 1
rmdir "$STORE/$SID2/wait.lock.guard"
mv "$WORK/original-wait-guard" "$STORE/$SID2/wait.lock.guard"
STATE="$(AGENT_QUESTIONS_STORE_DIR="$STORE" "$CLI" status "$SID2" | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")"
if [ "$STATE" != "drafting" ]; then echo "FAIL state after timeout: $STATE" >&2; exit 1; fi
echo "ok status reports the attached app after timeout"
APP_PID="$(cat "$STORE/$SID2/test-app.pid")"
kill -0 "$APP_PID" || { echo "FAIL synthetic app exited before the cancel check" >&2; exit 1; }

# A second waiter attaches to the already-open app without launching another
# process. Its signal handler must preserve the resumable session.
"$CLI" resume "$SID2" --timeout 60 >"$WORK/resume-live.log" 2>&1 &
BG_PID="$!"
for _ in $(seq 1 350); do
    [ -f "$STORE/$SID2/wait.lock" ] \
        && [ "$(cat "$STORE/$SID2/wait.lock")" = "$BG_PID" ] && break
    sleep 0.1
done
if [ ! -f "$STORE/$SID2/wait.lock" ] \
    || [ "$(cat "$STORE/$SID2/wait.lock")" != "$BG_PID" ]; then
    echo "FAIL resume did not attach to the existing app" >&2
    cat "$WORK/resume-live.log" >&2
    exit 1
fi
sleep 0.2
run_expect 73 "parallel resume waiter refused" "$CLI" resume "$SID2" --timeout 1
kill -TERM "$BG_PID"
wait "$BG_PID" 2>/dev/null || RC=$?
BG_PID=""
RC="${RC:-0}"
if [ "$RC" != "130" ]; then echo "FAIL cancel: expected 130, got $RC" >&2; exit 1; fi
echo "ok launcher cancel leaves the session resumable"
rc=0
"$CLI" run --input "$WORK/stale.json" --output "$OUT/busy.json" 2>"$WORK/busy-error" || rc=$?
[ "$rc" = 73 ] || exit 1
python3 - "$WORK/busy-error" "$SID_STALE" <<'PYEOF'
import json, sys
error = json.load(open(sys.argv[1]))
assert error["error"] == "busy" and error["session_id"].lower() == sys.argv[2].lower()
print("ok another interview is busy and diagnostics identify only the requested ID")
PYEOF
run_expect 66 "busy launch leaves the requested ID free to retry" "$CLI" status "$SID_STALE"
"$CLI" resume "$SID2" --timeout 60 >"$WORK/resume-close.log" 2>&1 &
BG_PID=$!
for _ in $(seq 1 50); do
    [ -f "$STORE/$SID2/wait.lock" ] && break
    sleep 0.1
done
[ "$(cat "$STORE/$SID2/wait.lock")" = "$BG_PID" ] || exit 1
sleep 0.3
kill "$APP_PID"
for _ in $(seq 1 50); do
    kill -0 "$BG_PID" 2>/dev/null || break
    sleep 0.1
done
if kill -0 "$BG_PID" 2>/dev/null; then echo "FAIL waiter stuck after close"; exit 1; fi
RC=0
wait "$BG_PID" || RC=$?
BG_PID=""
[ "$RC" = 75 ] && [ ! -e "$STORE/$SID2/wait.lock" ] || { echo "FAIL close exit $RC"; exit 1; }
echo "ok closing the interview promptly releases the waiting CLI"
STATE="$(AGENT_QUESTIONS_STORE_DIR="$STORE" "$CLI" status "$SID2" | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")"
if [ "$STATE" != "waiting" ]; then echo "FAIL state after cancel: $STATE" >&2; exit 1; fi
echo "ok cancelled session still resumable"
mv "$STORE/launch.lock.guard" "$WORK/original-launch-guard"
mkdir "$STORE/launch.lock.guard"
run_expect 74 "resume reports launch lock I/O" "$CLI" resume "$SID2" --timeout 1
rmdir "$STORE/launch.lock.guard"
mv "$WORK/original-launch-guard" "$STORE/launch.lock.guard"

# A drafting record with only a dead app lock represents a closed interview.
# resume must reclaim it, reopen the app, and preserve the original destination.
python3 - "$STORE/$SID2" <<'PYEOF'
import json, pathlib, sys
directory = pathlib.Path(sys.argv[1])
record_path = directory / "session.json"
record = json.loads(record_path.read_text())
record["state"] = "drafting"
record_path.write_text(json.dumps(record))
(directory / "app.lock").write_text("99999999\n")
PYEOF
run_expect 69 "resume launch failure keeps the draft" \
    env AGENT_QUESTIONS_APP_BUNDLE=/nonexistent.app \
    "$CLI" resume "$SID2" --timeout 1
[ -f "$STORE/$SID2/draft.json" ] || { echo "FAIL closed draft was lost after launch failure" >&2; exit 1; }
[ ! -e "$OUT/slow.json" ] || { echo "FAIL launch failure wrote an output file" >&2; exit 1; }
echo "ok resume launch failure preserves state without output"
run_expect 0 "resume reopens a closed drafting session" \
    env AGENT_QUESTIONS_APP_BUNDLE="$WORK/stub.app" \
    "$CLI" resume "$SID2" --timeout 10
python3 - "$OUT/slow.json" <<'PYEOF'
import json, sys
result = json.load(open(sys.argv[1]))
assert result["status"] == "partial", result["status"]
assert len(result["items"]) == 12
print("ok closed draft resumes to original output")
PYEOF

# Cancel while LaunchServices has opened an app that never attaches. The
# signal handler must be active before the attach poll and release wait.lock.
ATTACH_APP_BUNDLE="$WORK/attach.app"
ATTACH_APP="$ATTACH_APP_BUNDLE/Contents/MacOS/AgentQuestions"
mkdir -p "$(dirname "$ATTACH_APP")"
cp "$STUB_APP/Contents/Info.plist" "$ATTACH_APP_BUNDLE/Contents/Info.plist"
python3 - "$ATTACH_APP_BUNDLE/Contents/Info.plist" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("com.example.agentquestions.integration", "com.example.agentquestions.integration.attach"))
PYEOF
cat > "$WORK/attachmain.swift" <<'SWIFT'
import Foundation
import AppKit
_ = NSApplication.shared.setActivationPolicy(.prohibited)
NSApplication.shared.finishLaunching()
let marker = Bundle.main.bundleURL.deletingLastPathComponent()
    .appendingPathComponent("attach-app.pid")
try! Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8).write(to: marker)
Thread.sleep(forTimeInterval: 120)
SWIFT
swiftc -suppress-warnings -o "$ATTACH_APP" "$WORK/attachmain.swift"
SID_ATTACH="$(python3 - "$WORK/questions.json" "$WORK/attach.json" <<'PYEOF'
import json, sys, uuid
doc = json.load(open(sys.argv[1]))
doc["session_id"] = str(uuid.uuid4())
json.dump(doc, open(sys.argv[2], "w"))
print(doc["session_id"])
PYEOF
)"
env AGENT_QUESTIONS_APP_BUNDLE="$ATTACH_APP_BUNDLE" \
    "$CLI" run --input "$WORK/attach.json" --output "$OUT/attach-answers.json" --timeout 60 \
    >"$WORK/attach-cancel.log" 2>&1 &
BG_PID="$!"
for _ in $(seq 1 350); do
    [ -f "$WORK/attach-app.pid" ] \
        && [ -f "$STORE/$SID_ATTACH/wait.lock" ] \
        && [ "$(cat "$STORE/$SID_ATTACH/wait.lock")" = "$BG_PID" ] && break
    sleep 0.1
done
if [ ! -f "$WORK/attach-app.pid" ] \
    || [ ! -f "$STORE/$SID_ATTACH/wait.lock" ] \
    || [ "$(cat "$STORE/$SID_ATTACH/wait.lock")" != "$BG_PID" ]; then
    echo "FAIL CLI did not reach the LaunchServices attachment wait" >&2
    cat "$WORK/attach-cancel.log" >&2
    exit 1
fi
run_expect 73 "parallel launch while the first app prepares" "$CLI" run --input "$WORK/stale.json" --output "$OUT/second.json"
kill -TERM "$BG_PID"
RC=0
wait "$BG_PID" 2>/dev/null || RC=$?
BG_PID=""
if [ "$RC" != "130" ]; then
    echo "FAIL attach cancel: expected 130, got $RC" >&2
    cat "$WORK/attach-cancel.log" >&2
    exit 1
fi
grep -q "Cancelled before the session" "$WORK/attach-cancel.log" \
    || { echo "FAIL attach cancellation message missing" >&2; cat "$WORK/attach-cancel.log" >&2; exit 1; }
[ -f "$STORE/$SID_ATTACH/session.json" ] \
    || { echo "FAIL attach cancellation discarded the session" >&2; exit 1; }
[ ! -e "$STORE/$SID_ATTACH/wait.lock" ] \
    || { echo "FAIL attach cancellation kept the wait lock" >&2; exit 1; }
[ ! -e "$OUT/attach-answers.json" ] \
    || { echo "FAIL attach cancellation wrote an output file" >&2; exit 1; }
kill "$(cat "$WORK/attach-app.pid")" 2>/dev/null || true
rm -f "$WORK/attach-app.pid"
echo "ok cancel during app attachment preserves the session and releases waiter"

echo "integration: all scenarios green"
