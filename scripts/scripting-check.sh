#!/usr/bin/env bash
# Scripted AppleScript dictionary check on a live synthetic session. Exercises
# read properties, navigation, typed answers, answer buttons, withdrawing and
# submission through the real signed app and the waiting CLI. The microphone
# must stay closed, so the check turns AutoListen off for its run and puts the
# old value back afterwards. This is an acceptance check,
# not part of `make check`: it needs a desktop session and the window takes
# keyboard focus while the app is open. Run `make app` first, keep hands off
# the keyboard while it runs (~20 s), and treat -609 on `submit answers` as the
# documented connection close at synchronous termination after a commit.
set -euo pipefail
APP_ID="com.vinitu.agentquestions"
HOME_DIR="$HOME"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI_BIN="${1:-$(swift build --show-bin-path)/agent-questions}"
INPUT="$HOME_DIR/.config/AgentQuestions/scripting-check.json"
OUTPUT="$HOME_DIR/.config/AgentQuestions/scripting-check-result.json"
mkdir -p "$(dirname "$INPUT")"

PASSED=""
OLD_AUTO_LISTEN=$(defaults read "$APP_ID" AutoListen 2>/dev/null || echo unset)
restore_auto_listen() {
  if [ "$OLD_AUTO_LISTEN" = "unset" ]; then
    defaults delete "$APP_ID" AutoListen 2>/dev/null || true
  elif [ "$OLD_AUTO_LISTEN" = "1" ]; then
    defaults write "$APP_ID" AutoListen -bool true
  else
    defaults write "$APP_ID" AutoListen -bool false
  fi
}
cleanup() {
  pkill -f "agent-questions run --input.*scripting-check" 2>/dev/null
  sleep 1
  pkill -f "Agent ?Questions\.app/Contents/MacOS" 2>/dev/null
  sleep 1
  local sid
  sid=$(python3 -c "import json;print(json.load(open('$INPUT'))['session_id'])")
  rm -rf "$HOME_DIR/Library/Application Support/AgentQuestions/sessions/$sid"
}
trap 'restore_auto_listen; [ -z "$PASSED" ] && { cleanup; echo "ABORTED: synthetic session scrubbed"; }' EXIT

if pgrep -f "Agent ?Questions\.app/Contents/MacOS" >/dev/null; then
  echo "FAIL: Agent Questions is already running"; exit 1
fi
pgrep -f "agent-questions run --input" >/dev/null && { echo "FAIL: a CLI wait is already active"; exit 1; }

python3 - "$INPUT" "$REPO_DIR" <<'PY'
import json, uuid, os, sys
src = json.load(open(os.path.join(sys.argv[2], "Examples/questions.json")))
src["session_id"] = str(uuid.uuid4())
json.dump(src, open(sys.argv[1], "w"), ensure_ascii=False, indent=2)
print("session:", src["session_id"])
PY
rm -f "$OUTPUT"
defaults write "$APP_ID" AutoListen -bool false

"$CLI_BIN" run --input "$INPUT" --output "$OUTPUT" --timeout 600 > /tmp/vq-run-log 2>&1 &
waiter=$!

app_up=""
for _ in $(seq 1 30); do
  sleep 2
  if pgrep -f "Agent ?Questions\.app/Contents/MacOS" >/dev/null; then app_up=1; break; fi
done
[ -n "$app_up" ] || { echo "FAIL: app did not launch"; cat /tmp/vq-run-log; exit 1; }
sleep 2  # prepare + scripting registry

timeout_run() {
  local secs="$1"; shift
  "$@" & local pid=$!; local n=0
  while kill -0 "$pid" 2>/dev/null && [ "$n" -lt "$secs" ]; do sleep 1; n=$((n + 1)); done
  if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid"; return 124; fi
  wait "$pid"
}
os() { timeout_run 20 osascript -e "tell application id \"$APP_ID\" to $1"; }
chk() {
  local got="$1" want="$2" msg="$3"
  if [ "$got" = "$want" ]; then echo "ok $msg ($got)"; else
    echo "FAIL $msg: got '[$got]', want '[$want]'"; exit 1
  fi
}
quiet() { chk "$(os 'get interview state')" "$2" "$1"; chk "$(os 'get is recording')" "false" "$1 no capture"; }

session_id=$(python3 -c "import json;print(json.load(open('$INPUT'))['session_id'])")
chk "$(os 'get session id')" "$(python3 -c "print('$session_id'.upper())")" "AppleScript reads session id"
chk "$(os 'get question count')" "2" "question count"
quiet "open" "ready"
chk "$(os 'get auto listen')" "false" "the microphone does not open by itself"
chk "$(os 'get selected row')" "1" "initial selected row"

os 'type answer "Synthetic answer one"'
chk "$(os 'get answer text')" "Synthetic answer one" "q1 answer visible via scripting"
quiet "after typing q1" "answered"
chk "$(os 'get selected row')" "1" "type answer does not move on"
os 'next question'
chk "$(os 'get selected row')" "2" "next question selects row 2"

quiet "before q2" "ready"
os 'choose option 1'
chk "$(os 'get selected row')" "3" "a button answers and moves to the check row"
chk "$(os 'get all decided')" "true" "all decided via scripting"
quiet "check row" "review"

os 'move up'
os 'move up'
chk "$(os 'get selected row')" "1" "back on row 1"
os 'withdraw question'
chk "$(os 'get selected row')" "2" "withdraw question moves on"
os 'move up'
quiet "q1 withdrawn" "withdrawn"
os 'withdraw question'
chk "$(os 'get selected row')" "1" "bringing a question back stays on it"
quiet "q1 back" "answered"
chk "$(os 'get answer text')" "Synthetic answer one" "the typed answer survived the withdrawal"
os 'move down'
os 'move down'
chk "$(os 'get selected row')" "3" "submit row selected"
quiet "submit row" "review"

set +e
submit_out=$(os 'submit answers' 2>&1)
submit_rc=$?
set -e
if [ "$submit_rc" -eq 0 ]; then
  echo "ok submit answers replied"
elif [ "$submit_rc" -eq 124 ]; then
  echo "FAIL submit answers timed out"; exit 1
elif echo "$submit_out" | grep -q -e -609 -e "Connection is invalid"; then
  echo "ok submit answers sent (connection closed at synchronous termination; -609 tolerated)"
else
  echo "FAIL submit answers: $submit_out"; exit 1
fi

rc=0; wait "$waiter" || rc=$?
chk "$rc" "0" "CLI waiter exits after scripted submit"
PASSED=1

python3 - "$OUTPUT" "$session_id" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
assert result["schema_version"] == 1
assert result["session_id"].lower() == sys.argv[2].lower()
assert result["status"] == "submitted", result["status"]
items = result["items"]
assert [i["question"]["id"] for i in items] == ["meeting-day", "reminder"]
assert all(i["answer_state"] == "answered" for i in items)
assert items[0]["answer_text"] == "Synthetic answer one"
assert "choice_id" not in items[0]
assert items[1]["answer_text"] == "Yes" and items[1]["choice_id"] == "yes"
assert items[1]["question"]["no"] == "No, not needed"
assert items[0]["question"]["source_ref"] == "example:training-schedule"
assert items[0]["question"]["choices"][0]["label"] == "Wednesday"
print("ok result: submitted, ordered, button choice, fields and source refs preserved")
PY
echo "PASS: AppleScript dictionary round trip via CLI run"
