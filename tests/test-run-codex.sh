#!/usr/bin/env bash
set -euo pipefail

launcher="$(cd "$(dirname "$0")/../scripts" && pwd -P)/run-codex.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
tmp=$(pwd -P)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export XDG_CONFIG_HOME="$tmp/empty-xdg"
unset CODEX_WORKER_CONFIG CODEX_TASTE_RULE_FILE CODEX_TASTE_GATE_BIN CODEX_TASTE_RULES_DISABLE CODEX_TASTE_GATE_DISABLE
unset CODEX_MAX_WS_IDLE_RETRIES
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export GIT_AUTHOR_NAME=worker GIT_AUTHOR_EMAIL=worker@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
repo="$tmp/source repo"
spec="$tmp/spec"
plain_spec="$tmp/no-contract-spec"
summary="$tmp/out/task-summary.md"
meta="$tmp/out/task-meta.json"
mkdir -p "$tmp/bin" "$tmp/out" "$tmp/tdir"
printf 'spec with UTF-8: π\nSTATUS: DONE\n' > "$spec"
export EXPECTED_SPEC="$tmp/expected-spec"
cp "$spec" "$EXPECTED_SPEC"
printf 'plain spec without status' > "$plain_spec"
cat > "$tmp/expected-stdin" <<'EOF'
plain spec without status

---
[Codex Worker Output Contract]
Begin your final response with a single status line: strictly `STATUS: DONE` or `STATUS: BLOCKED` (no leading prefix or ✓).
EOF
export REAL_GIT
REAL_GIT=$(command -v git)
export REAL_TEE
REAL_TEE=$(command -v tee)
export PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/tee" <<'MOCK'
#!/usr/bin/env bash
if [[ -n ${TEE_PID_FILE:-} ]]; then echo "$$" > "$TEE_PID_FILE"; fi
exec "$REAL_TEE" "$@"
MOCK
cat > "$tmp/bin/git" <<'MOCK'
#!/usr/bin/env bash
if [[ -n ${GIT_CALL_LOG:-} ]]; then echo called >> "$GIT_CALL_LOG"; fi
case " $* " in
  *" ${FAIL_GIT:-__unused__} "*) exit 77 ;;
  *" worktree add "*)
    if [[ ${INTERRUPT_ADD:-0} == 1 ]]; then
      "$REAL_GIT" "$@" || exit $?
      kill -TERM "$PPID"
      exit 0
    fi ;;
esac
exec "$REAL_GIT" "$@"
MOCK
cat > "$tmp/bin/codex" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n ${ARGV_FILE:-} ]]; then printf '%s\0' "$@" > "$ARGV_FILE"; fi
approval_seen=0
image=""
while (( $# )); do
  case "$1" in
    -c)
      if [[ $2 == 'approval_policy="never"' ]]; then approval_seen=1; fi
      shift ;;
    --cd) [[ "$PWD" == "$2" ]]; shift ;;
    --output-last-message) output=$2; shift ;;
    --image) image=$2; shift ;;
  esac
  shift
done
if [[ $approval_seen != 1 ]]; then
  echo 'Missing -c approval_policy="never"' >&2
  exit 1
fi
if [[ ${ACTION:-} == broken-pipe ]]; then exec 0<&-; sleep 0.2; exit 42; fi
[[ $image == "${EXPECT_IMAGE:-}" ]]
if [[ -n ${STDIN_FILE:-} ]]; then cat > "$STDIN_FILE"; else cmp - "$EXPECTED_SPEC"; fi
if [[ -n ${STDERR_MSG:-} ]]; then printf '%s\n' "$STDERR_MSG" >&2; fi
case ${ACTION:-noop} in
  dirty) printf 'edit\n' >> tracked ;;
  untracked) printf 'updated\n' > "$FILENAME" ;;
  mode) chmod 700 "$FILENAME" ;;
  link) ln -sfn beta "$FILENAME" ;;
  commit) printf 'commit\n' >> tracked; git add tracked; git commit -qm mock ;;
  hold) echo ready > "$READY"; for ((i=0;i<200;i++)); do [[ ! -f $RELEASE ]] || break; sleep 0.05; done ;;
  recover) sleep 1.2 ;;
  sleep|ws-idle)
    printf 'partial edit\n' > partial
    sleep 30 &
    echo "$$ $!" > "$READY"
    if [[ $ACTION == ws-idle ]]; then
      printf '%s\n' 'Reconnecting... 1/5 (idle timeout waiting for websocket)' 'Reconnecting... 2/5 (Idle timeout waiting for WebSocket)' >&2
    fi
    wait
    ;;
  signal)
    exec python3 - "$READY" "$MARKER" <<'PY'
import os, signal, sys, time
from pathlib import Path
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child = os.fork()
if child == 0:
    time.sleep(12)
    Path(sys.argv[2]).touch()
    os._exit(0)
Path(sys.argv[1]).write_text(f"{os.getpid()} {child}\n")
while True:
    signal.pause()
PY
    ;;
  fail) exit 42 ;;
  silent) exit 0 ;;
esac
printf '%s\n' "${HEADER-STATUS: DONE}" > "$output"
MOCK
chmod +x "$tmp/bin/"*
new_repo() {
  git init -q "$1"
  printf 'baseline\n' > "$1/tracked"
  git -C "$1" add tracked
  git -C "$1" commit -qm initial
}
fail() { echo "FAIL: $*" >&2; cat "$tmp/log" >&2; exit 1; }
expect_rc() {
  local expected=$1 actual=0
  shift
  "$@" > "$tmp/log" 2>&1 || actual=$?
  [[ $expected == "$actual" ]] || fail "$* returned $actual, expected $expected"
}
receipt() {
  python3 - "$meta" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    r = json.load(f)
assert eval(sys.argv[2], {'r': r}), r
PY
}
wait_ready() {
  local i
  for ((i=0; i<200; i++)); do [[ ! -s $1 ]] || return 0; sleep 0.05; done
  fail "timed out waiting for $1"
}
check_capture_cleanup() {
  if compgen -G "$tmp/tdir/codex-worker-*" >/dev/null; then fail 'launcher leaked temp files or FIFO'; fi
  [[ -s $1 ]] || fail 'stderr tee did not start'
  ! kill -0 "$(cat "$1")" 2>/dev/null || fail 'stderr tee survived launcher'
}

check_roster() {
  python3 - "$@" <<'PY'
import json, re, sys
from pathlib import Path
roster = Path(sys.argv[1])
rows = [line.split('\t') for line in roster.read_text(encoding='utf-8').splitlines()]
assert rows.pop(0) == 'task branch status summary_status failure_reason duration_sec git_dirty_after updated_at meta_file'.split()
expected = {}
for path in sys.argv[2:]:
    meta = Path(path).resolve()
    r = json.loads(meta.read_text(encoding='utf-8'))
    task = re.sub(r'[-.]meta\.json$', '', meta.name) or meta.name
    dirty = r['git_dirty_after']
    fields = [task, r['worktree_branch'] or '-', r['status'], r['summary_status'], r['failure_reason'] or '-',
              str(r['duration_sec']), '-' if dirty is None else str(dirty), r['finished_at'], str(meta)]
    row = [re.sub(r'[\t\r\n]', ' ', value) for value in fields]
    expected[row[-1]] = row
assert len(rows) == len(expected) and all(len(row) == 9 for row in rows), rows
assert {row[-1]: row for row in rows} == expected, (rows, expected)
assert not Path(str(roster) + '.lock').exists()
assert not list(roster.parent.glob(roster.name + '.tmp.*'))
PY
}

model=$'test\001\b\f\t\r\n"\\model'
check_resume() {
  ARGV_FILE="$tmp/argv" expect_rc 0 "$@"
  python3 - "$tmp/argv" "$meta" "$model" <<'PY'
import json, os, sys
from pathlib import Path
args = Path(sys.argv[1]).read_bytes().split(b'\0')[:-1]
with open(sys.argv[2], encoding='utf-8') as f:
    r = json.load(f)
assert r['resume_last'] is True and r['model'] == sys.argv[3] and r['reasoning_effort'] == 'high'
resume = args.index(b'resume')
assert args[resume + 1] == b'--last', args
assert args[args.index(b'--model') + 1] == os.fsencode(sys.argv[3])
config_indices = [i for i, arg in enumerate(args) if arg == b'-c']
assert config_indices[0] == resume + 2, args
assert [args[i + 1] for i in config_indices] == [b'approval_policy="never"', b'model_reasoning_effort="high"'], args
PY
}
check_skip() {
  local expected_dir=$1
  shift
  ARGV_FILE="$tmp/argv" GIT_CALL_LOG="$tmp/git-calls" expect_rc 0 "$@"
  [[ ! -e $tmp/git-calls ]] || fail 'skip mode invoked Git'
  python3 - "$tmp/argv" "$meta" "$expected_dir" <<'PY'
import json, os, sys
from pathlib import Path
args = Path(sys.argv[1]).read_bytes().split(b'\0')[:-1]
assert b'resume' not in args and args.count(b'-c') == 1, args
color = args.index(b'--color')
assert args[color + 1:color + 4] == [b'never', b'-c', b'approval_policy="never"'], args
assert args.count(b'--skip-git-repo-check') == 1, args
assert args[args.index(b'--cd') + 1] == os.fsencode(sys.argv[3]), args
r = json.loads(Path(sys.argv[2]).read_text(encoding='utf-8'))
assert r['work_dir'] == r['source_work_dir'] == sys.argv[3] and not r['worktree_mode'], r
assert r['git_head_before'] == r['git_head_after'] == '', r
assert r['git_dirty_before'] is r['git_dirty_after'] is r['git_state_changed'] is None, r
PY
}
check_passthrough() {
  STDIN_FILE="$tmp/stdin" expect_rc 0 "$@"
  cmp "$EXPECTED_SPEC" "$tmp/stdin" || fail 'contracted stdin changed'
  cmp "$EXPECTED_SPEC" "$spec" || fail 'contracted spec changed'
  [[ $(cat "$tmp/log") != *'appended STATUS:'* ]] || fail 'unexpected contract note'
}
check_append() {
  TMPDIR="$tmp/tdir/" STDIN_FILE="$tmp/stdin" expect_rc 0 "$@"
  cmp "$tmp/expected-stdin" "$tmp/stdin" || fail 'incorrect stdin contract'
  printf 'plain spec without status' | cmp - "$plain_spec" || fail 'plain spec changed'
  grep -Fq '[CODEX-WORKER] Note    : appended STATUS: DONE | BLOCKED contract to stdin (spec unchanged)' "$tmp/log" || fail 'missing contract note'
  if compgen -G "$tmp/tdir/codex-worker-spec.*" >/dev/null; then fail 'stdin temp file leaked'; fi
}

for option in -h --help; do
  expect_rc 0 "$launcher" "$option"
  grep -Fq -- '--work-dir' "$tmp/log" || fail "missing --work-dir for $option"
  grep -Fq -- '--spec-file' "$tmp/log" || fail "missing --spec-file for $option"
  for flag in --timeout --timeout-sec --roster-file; do
    grep -Fq -- "$flag" "$tmp/log" || fail "missing $flag for $option"
  done
  expect_rc 0 "$launcher" --summary-file "$summary" --meta-file "$meta" "$option"
  [[ ! -e $summary && ! -e $meta ]] || fail "$option created artifacts"
  printf 'saved summary' > "$summary"
  printf 'saved meta' > "$meta"
  expect_rc 0 "$launcher" --summary-file "$summary" --meta-file "$meta" "$option"
  [[ $(cat "$summary") == 'saved summary' && $(cat "$meta") == 'saved meta' ]] || fail "$option changed artifacts"
  rm "$summary" "$meta"
done
rc=0
"$launcher" --bogus-option > "$tmp/stdout" 2> "$tmp/log" || rc=$?
[[ $rc == 2 ]] || fail "unknown option returned $rc"
grep -Fxq '[CODEX-WORKER] Unknown option: --bogus-option' "$tmp/log" || fail 'missing unknown option error'
grep -Fq 'Usage: run-codex.sh' "$tmp/log" || fail 'missing usage on stderr'
echo 'ok - help and unknown option usage'

new_repo "$repo"
base=("$launcher" --spec-file "$spec" --summary-file "$summary")
for option in --cwd --workdir --cd; do
  check_skip "$repo" "${base[@]}" "$option" "source repo" --skip-git-check
  expect_rc 2 "${base[@]}" "$option"
  grep -Fxq "[CODEX-WORKER] Missing value for $option" "$tmp/log" || fail "missing value check for $option"
done
echo 'ok - Bash work directory aliases and missing values'
run=("${base[@]}" --work-dir "$repo")
plain_run=("$launcher" --spec-file "$plain_spec" --summary-file "$summary" --work-dir "$repo")
check_passthrough "${run[@]}"
check_append "${plain_run[@]}"
echo 'ok - Bash stdin contract, byte-for-byte pass-through and cleanup'
ACTION=dirty expect_rc 0 "${run[@]}"
receipt 'r["timeout_sec"] == 0 and r["failure_reason"] == ""'
receipt 'r["status"] == "completed" and r["summary_status"] == "DONE" and r["git_state_changed"] is True and r["codex_pid"] > 0 and r["git_head_before"] == r["git_head_after"] and len(r["git_head_after"]) >= 40'
echo 'ok - in-place run, empty images and JSON receipt'
check_resume "${run[@]}" --resume-last --model "$model" --reasoning-effort high
echo 'ok - non-interactive approval policy on fresh and resumed runs with optional reasoning effort'

wt="$tmp/nested/linked worktree"
worktree=(--worktree-dir "$wt" --worktree-branch worker)
saved_meta=$(cat "$meta")
for option in --spec-file --summary-file --meta-file --work-dir --worktree-dir --worktree-branch --base-ref --sandbox --model --reasoning-effort --image --timeout --timeout-sec --roster-file; do
  expect_rc 2 "${run[@]}" "${worktree[@]}" "$option"
done
for value in -1 bogus 1.5 ""; do
  expect_rc 2 "${run[@]}" "${worktree[@]}" --timeout "$value"
done
CODEX_MAX_WS_IDLE_RETRIES=abc expect_rc 2 "${run[@]}" "${worktree[@]}"
grep -Fq 'Invalid CODEX_MAX_WS_IDLE_RETRIES: abc' "$tmp/log" || fail 'missing retry limit error'
[[ $(cat "$meta") == "$saved_meta" && ! -e $wt ]] || fail 'invalid retry limit reached setup'
ln -s "$tmp/missing-roster" "$tmp/roster-link"
ln "$spec" "$tmp/spec-hardlink"
mkfifo "$tmp/roster-pipe"
for path in "$tmp/new/" "$tmp/out" "$tmp/roster-link" "$tmp/roster-pipe" "$repo/tracked" \
            "$tmp/spec-hardlink" "$spec" "$summary" "$tmp/out/../out/task-meta.json"; do
  expect_rc 2 "${run[@]}" "${worktree[@]}" --roster-file "$path"
done
[[ $(cat "$meta") == "$saved_meta" && ! -e $wt && -L $tmp/roster-link ]] || fail 'invalid timeout or roster mutated artifacts'
echo 'ok - timeout and roster validation, collisions and tracked output protection'
expect_rc 2 "${run[@]}" "${worktree[@]}" --image absent
expect_rc 2 "${run[@]}" "${worktree[@]}" --sandbox illegal
expect_rc 2 "${run[@]}" "${worktree[@]}" --reasoning-effort wrong
expect_rc 2 "${run[@]}" "${worktree[@]}" --spec-file "$tmp"
expect_rc 2 "${run[@]}" "${worktree[@]}" --work-dir "$tmp/absent"
for option in --skip-git-check --skip-git-repo-check; do
  expect_rc 2 "${run[@]}" "${worktree[@]}" "$option"
  grep -Fq -- '--worktree-dir conflicts with --skip-git-check' "$tmp/log" || fail "missing conflict for $option"
done
expect_rc 2 "${run[@]}" --worktree-branch worker
expect_rc 2 "${run[@]}" --base-ref HEAD
for option in --summary-file --meta-file --roster-file; do
  expect_rc 2 "${run[@]}" "${worktree[@]}" "$option" "$wt/nested/output"
  expect_rc 2 "${run[@]}" "${worktree[@]}" "$option" "$wt"
done
git -C "$repo" config core.ignorecase true
expect_rc 2 "${run[@]}" "${worktree[@]}" --meta-file "$tmp/nested/LINKED WORKTREE/meta"
expect_rc 2 "${run[@]}" "${worktree[@]}" --roster-file "$tmp/nested/LINKED WORKTREE/roster"
git -C "$repo" config --unset core.ignorecase
[[ $(cat "$meta") == "$saved_meta" && -f $summary ]] || fail 'worktree output validation changed artifacts'
[[ ! -e $wt && -z $(git -C "$repo" branch --list worker) ]] || fail 'invalid arguments created a worktree'
echo 'ok - argument and image validation precedes setup'

saved=$(cat "$summary")
expect_rc 2 "${run[@]}" --summary-file "$spec"
expect_rc 2 "${run[@]}" --meta-file "$spec"
expect_rc 2 "${run[@]}" --meta-file "$summary"
expect_rc 2 "${run[@]}" --summary-file "$repo/tracked"
expect_rc 2 "${run[@]}" --meta-file "$repo/tracked"
ln -s "$repo" alias
expect_rc 2 "${run[@]}" --summary-file "$tmp/alias/tracked"
expect_rc 2 "${run[@]}" --summary-file "$tmp/nonexistent/../spec"
cmp "$EXPECTED_SPEC" "$spec" || fail 'path guard clobbered the spec'
[[ $(cat "$summary") == "$saved" && $(tail -1 "$repo/tracked") == edit ]] || fail 'path guard clobbered a file'
echo 'ok - output collisions and tracked files preserved'

touch 'relative image'
EXPECT_IMAGE="$tmp/relative image" expect_rc 0 "${run[@]}" "${worktree[@]}" --image 'relative image'
receipt 'r["worktree_created"] and r["worktree_branch"] == "worker"'
expect_rc 0 "${run[@]}" "${worktree[@]}" --base-ref HEAD
receipt 'not r["worktree_created"]'
mkdir "$tmp/copy"
cp "$wt/.git" "$tmp/copy/.git"
expect_rc 2 "${run[@]}" --worktree-dir "$tmp/copy" --worktree-branch worker
expect_rc 2 "${run[@]}" --worktree-dir "$repo"
new_repo "$tmp/foreign"
git -C "$tmp/foreign" branch -m worker
expect_rc 2 "${run[@]}" --worktree-dir "$tmp/foreign" --worktree-branch worker
git -C "$tmp/foreign" worktree add -qb foreign "$tmp/foreign-linked"
expect_rc 2 "${run[@]}" --worktree-dir "$tmp/foreign-linked" --worktree-branch foreign
expect_rc 2 "${run[@]}" --worktree-dir "$wt" --worktree-branch WORKER
git -C "$repo" commit --allow-empty -qm 'advance base'
expect_rc 2 "${run[@]}" "${worktree[@]}" --base-ref HEAD
git -C "$repo" branch existing HEAD~1
expect_rc 2 "${run[@]}" --worktree-dir "$tmp/other" --worktree-branch existing --base-ref HEAD
expect_rc 0 "${run[@]}" --worktree-dir "$tmp/other" --worktree-branch existing --base-ref HEAD~1
echo 'ok - physical image paths, worktree ownership, branch and explicit base checks'

# Fail Git directory discovery for the write lock, after successful worktree add.
roster="$tmp/new folder/roster.tsv"
FAIL_GIT=--git-dir expect_rc 2 "${run[@]}" --worktree-dir "$tmp/rollback" --worktree-branch doomed --roster-file "$roster"
[[ ! -e $tmp/rollback && -z $(git -C "$repo" branch --list doomed) ]] || fail 'setup rollback incomplete'
[[ $(git -C "$repo" worktree list --porcelain) != *"$tmp/rollback"* ]] || fail 'registration survived rollback'
receipt 'r["status"] == "failed" and r["codex_pid"] is None and r["worktree_created"]'
receipt 'r["failure_reason"] == "setup_error"'
check_roster "$roster" "$meta"
git -C "$repo" branch retained
retained_tip=$(git -C "$repo" rev-parse refs/heads/retained)
FAIL_GIT=--git-dir expect_rc 2 "${run[@]}" --worktree-dir "$tmp/rollback" --worktree-branch retained
[[ ! -e $tmp/rollback && $(git -C "$repo" rev-parse refs/heads/retained) == "$retained_tip" ]] || fail 'rollback damaged existing branch'
receipt 'r["worktree_created"] and r["codex_pid"] is None'
INTERRUPT_ADD=1 expect_rc 143 "${run[@]}" --worktree-dir "$tmp/rollback" --worktree-branch doomed --roster-file "$roster"
receipt 'r["status"] == "interrupted" and r["codex_pid"] is None and r["failure_reason"] == "interrupted"'
check_roster "$roster" "$meta"
printf '#!/bin/sh\nexit 1\n' > "$repo/.git/hooks/post-checkout"
chmod +x "$repo/.git/hooks/post-checkout"
expect_rc 2 "${run[@]}" --worktree-dir "$tmp/rollback" --worktree-branch doomed
rm "$repo/.git/hooks/post-checkout"
[[ ! -e $tmp/rollback && -z $(git -C "$repo" branch --list doomed) ]] || fail 'interrupted or partial add survived rollback'
echo 'ok - failed setup replaces stale receipt and rolls back branch and worktree'

export FILENAME=$'untracked\n spaced'
printf 'initial\n' > "$repo/$FILENAME"
ACTION=untracked expect_rc 0 "${run[@]}"
receipt 'r["git_state_changed"] is True and r["git_dirty_before"] == r["git_dirty_after"]'
ACTION=mode expect_rc 0 "${run[@]}"
receipt 'r["git_state_changed"] is True'
FILENAME="link"
ln -s alpha "$repo/link"
ACTION="link" expect_rc 0 "${run[@]}"
receipt 'r["git_state_changed"] is True'
ACTION=commit expect_rc 0 "${run[@]}" "${worktree[@]}"
receipt 'r["git_state_changed"] is True and r["git_head_before"] != r["git_head_after"] and r["git_dirty_before"] == r["git_dirty_after"] == 0'
for git_arg in diff --others hash-object status; do
  FAIL_GIT=$git_arg expect_rc 0 "${run[@]}"
  receipt 'r["git_state_changed"] is None'
done
git init -q "$tmp/unborn"
expect_rc 0 "${run[@]}" --work-dir "$tmp/unborn"
receipt 'r["git_head_before"] == r["git_head_after"] == "UNBORN" and r["git_state_changed"] is False'
echo 'ok - untracked contents, modes, symlinks, clean commits, unborn HEAD and Git errors'

check_header() {
  HEADER=$1 expect_rc 0 "${@:3}"
  receipt "r['summary_status'] == '$2'"
}
check_summary_headers() {
  check_header 'STATUS: DONE (previously BLOCKED)' DONE "$@"
  check_header '**STATUS:** **BLOCKED**.' BLOCKED "$@"
  check_header 'STATUS: `DONE`' DONE "$@"
  check_header 'status: done' DONE "$@"
  check_header $'# __sTaTuS__: __blocked__, later DONE\r\nSTATUS: DONE' BLOCKED "$@"
  check_header '✓ STATUS: DONE' DONE "$@"
  check_header '✔ **STATUS: BLOCKED**' BLOCKED "$@"
  check_header '- `STATUS: DONE`' DONE "$@"
  check_header $'  •\tSTATUS: BLOCKED' BLOCKED "$@"
  check_header '✓STATUS: DONE' UNKNOWN "$@"
  check_header 'STATUS: DONEish' UNKNOWN "$@"
  check_header 'no status header' UNKNOWN "$@"
  check_header "$(printf 'line\n%.0s' {1..14})"$'\n✓ **STATUS: DONE**' DONE "$@"
  check_header "$(printf 'line\n%.0s' {1..15})"$'\nSTATUS: DONE' UNKNOWN "$@"
}
check_summary_headers "${run[@]}"
TMPDIR="$tmp/tdir" TEE_PID_FILE="$tmp/silent-tee" ACTION=silent expect_rc 0 "${run[@]}" --timeout 0
check_capture_cleanup "$tmp/silent-tee"
receipt 'r["summary_status"] == "NONE" and r["status"] == "completed_no_summary" and r["failure_reason"] == "none_summary"'
TMPDIR="$tmp/tdir" TEE_PID_FILE="$tmp/fail-tee" ACTION=fail expect_rc 42 "${run[@]}"
check_capture_cleanup "$tmp/fail-tee"
receipt 'r["status"] == "failed" and r["exit_code"] == 42 and r["failure_reason"] == "nonzero_exit"'
echo 'ok - summary parser, missing summary and nonzero Codex exit'

check_failure() {
  ACTION=fail STDERR_MSG="$1" expect_rc 42 "${run[@]}" --skip-git-check
  grep -Fxq -- "$1" "$tmp/log" || fail 'missing Codex stderr'
  receipt "r['status'] == 'failed' and r['exit_code'] == 42 and r['failure_reason'] == '$2'"
}
check_failure 'HTTP 429: daybreak' rate_limited
check_failure 'RaTe_LIMIT exceeded' rate_limited
check_failure 'insufficient_quota' rate_limited
check_failure 'Unauthorized by DAYBREAK' daybreak_blocked
check_failure 'Flagged by safety' daybreak_blocked
check_failure 'sandbox failed (401)' auth_error
check_failure 'Invalid-API_key' auth_error
check_failure 'TLS handshake: Operation not permitted inside sandbox' sandbox_error
check_failure 'BWrap: network error' sandbox_error
check_failure 'BWrap: stream disconnected' sandbox_error
check_failure 'Idle timeout waiting for WebSocket: ECONNRESET' ws_idle_timeout
check_failure 'network error: STREAM DISCONNECTED' ws_idle_timeout
CODEX_MAX_WS_IDLE_RETRIES=0 check_failure 'stream_idle_timeout' ws_idle_timeout
check_failure 'port 14012: ECONNRESET' network_error
check_failure '503 Service Unavailable' network_error
check_failure 'pid 1429 port 4010 offset 42900 errno 1401' nonzero_exit
echo 'ok - stderr classification, priority, case folding and HTTP code boundaries'

check_ws_recovery() {
  # Echoed prompt text mentioning WebSocket timeouts must NOT trip the live breaker.
  ACTION=recover STDERR_MSG=$'user\nidle timeout waiting for websocket\nstream_idle_timeout\nidle timeout waiting for websocket' expect_rc 0 "$@"
  receipt 'r["status"] == "completed" and r["failure_reason"] == ""'
  ACTION=recover STDERR_MSG=$'ERROR: stream disconnected\nReconnecting... 1/5 (idle timeout waiting for websocket)' expect_rc 0 "$@"
  receipt 'r["status"] == "completed" and r["failure_reason"] == ""'
  CODEX_MAX_WS_IDLE_RETRIES=0 ACTION=recover STDERR_MSG=$'ERROR: stream_idle_timeout\nERROR: stream_idle_timeout' expect_rc 0 "$@"
  receipt 'r["status"] == "completed" and r["failure_reason"] == ""'
  CODEX_MAX_WS_IDLE_RETRIES=001 ACTION=recover STDERR_MSG='ERROR: STREAM_IDLE_TIMEOUT' expect_rc 124 "$@"
  receipt 'r["status"] == "failed" and r["exit_code"] == 124 and r["failure_reason"] == "ws_idle_timeout"'
}
check_ws_recovery "${run[@]}" --skip-git-check
echo 'ok - single idle hit, generic disconnect, disabled breaker and custom retry limit'

ACTION=hold READY="$tmp/live-ready" RELEASE="$tmp/live-release" STDERR_MSG='live stderr' \
  "${run[@]}" --skip-git-check --timeout-sec 008 --roster-file "$tmp/live.tsv" > "$tmp/live.log" 2> "$tmp/live.err" &
holder=$!
wait_ready "$tmp/live-ready"
wait_ready "$tmp/live.err"
wait_ready "$tmp/live.tsv"
grep -Fxq 'live stderr' "$tmp/live.err" || fail 'stderr buffered until exit'
[[ ! -e $meta ]] || fail 'hold exited before live observation'
# Simulate a post-launch destination failure. The receipt must still publish.
mv "$tmp/live.tsv" "$tmp/saved.tsv"
mkdir "$tmp/live.tsv"
touch "$tmp/live-release"
wait "$holder"
receipt 'r["status"] == "completed" and r["timeout_sec"] == 8 and r["failure_reason"] == ""'
grep -Fq 'Warning: cannot update roster' "$tmp/live.err" || fail 'missing roster warning'
[[ ! -e $tmp/live.tsv.lock ]] || fail 'failed roster update leaked lock'
echo 'ok - live stderr, decimal timeout alias and nonfatal terminal roster error'

wave="$tmp/wave.tsv"
pids=()
metas=()
for i in 1 2 3 4 5; do
  metas+=("$tmp/out/worker[$i].meta.json")
  ACTION=hold READY="$tmp/ready-$i" RELEASE="$tmp/release-wave" "${run[@]}" --skip-git-check \
    --summary-file "$tmp/out/worker[$i]" --roster-file "$wave" > "$tmp/wave-$i.log" 2>&1 &
  pids+=("$!")
done
for i in 1 2 3 4 5; do wait_ready "$tmp/ready-$i"; done
python3 - "$wave" "${metas[@]}" <<'PY'
import re, sys, time
from pathlib import Path
wave = Path(sys.argv[1])
for _ in range(100):
    rows = wave.read_text().splitlines()[1:] if wave.exists() else []
    if len(rows) == 5:
        break
    time.sleep(0.05)
assert len(rows) == 5, rows
for line, meta in zip(sorted(rows), sys.argv[2:]):
    row = line.split('\t')
    assert row[:7] == [Path(meta).name.split('.meta.json')[0], '-', 'running', '-', '-', '0', '-'], row
    assert re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ', row[7]), row
    assert row[8:] == [meta] and not Path(meta).exists(), row
PY
touch "$tmp/release-wave"
for pid in "${pids[@]}"; do wait "$pid" || fail 'concurrent roster worker failed'; done
check_roster "$wave" "${metas[@]}"
special_meta="$tmp/out/"$'literal\\name\tCR\rLF\n.json'
ACTION=fail STDERR_MSG=daybreak expect_rc 42 "${run[@]}" --skip-git-check --meta-file "$special_meta" --roster-file "$wave"
check_roster "$wave" "${metas[@]}" "$special_meta"
echo 'ok - five concurrent running and terminal roster upserts, literal keys, TSV sanitization and cleanup'

parallel="$tmp/parallel"
new_repo "$parallel"
ex="$parallel/.git/info/exclude"
rm -f "$ex"
for n in 5 1 2 3; do
  pids=()
  for ((i=1;i<=n;i++)); do
    "${run[@]}" --work-dir "$parallel" --summary-file "$tmp/out/$i.md" --worktree-dir "$tmp/p$i" --worktree-branch "p$i" > "$tmp/p$i.log" 2>&1 &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || { cat "$tmp"/p*.log >&2; fail 'parallel worker failed'; }; done
  [[ $(grep -cxF '.codex-tasks/' "$ex") == 1 ]] || fail 'duplicate exclusion'
  # Exercise concurrent first registration at every supported fan-out.
  rm "$ex"
done
printf '.codex-tasks/\r\n' > "$ex"
expect_rc 0 "${run[@]}" --work-dir "$parallel"
[[ $(wc -l < "$ex") -eq 1 ]] || fail 'duplicate CRLF exclusion'
mkdir "$parallel/subdir"
printf 'keep me\n' > "$ex"
for option in --skip-git-check --skip-git-repo-check; do
  check_skip "$parallel/subdir" "${base[@]}" --work-dir "$parallel/subdir" "$option"
  [[ $(cat "$ex") == 'keep me' ]] || fail "$option mutated parent exclude"
done
echo 'ok - 1/2/3/5 parallel workers, CRLF and both Git skip flags'

export READY="$tmp/ready" RELEASE="$tmp/released"
ACTION=hold "${run[@]}" "${worktree[@]}" > "$tmp/holder.log" 2>&1 &
holder=$!
wait_ready "$READY"
expect_rc 2 "${run[@]}" "${worktree[@]}" --summary-file "$tmp/second.md"
expect_rc 0 "${run[@]}" "${worktree[@]}" --sandbox read-only --summary-file "$tmp/reader.md"
touch "$RELEASE"
wait "$holder"
receipt 'r["status"] == "completed"'
lock=$(git -C "$wt" rev-parse --git-dir)/codex-worker-write.lock
mkdir "$lock"
echo 2147483647 > "$lock/pid"
expect_rc 0 "${run[@]}" "${worktree[@]}"
[[ ! -e $lock ]] || fail 'stale write lock survived'
mkdir "$lock"
expect_rc 2 "${run[@]}" "${worktree[@]}"
mkdir "$lock.reaping"
mkdir "$lock.reaping/$$"
touch -t 200001010000 "$lock" "$lock.reaping"
expect_rc 2 "${run[@]}" "${worktree[@]}"
[[ -d $lock.reaping/$$ ]] || fail 'live reaper lost ownership'
rmdir "$lock.reaping/$$"
touch -t 200001010000 "$lock.reaping"
expect_rc 0 "${run[@]}" "${worktree[@]}"
[[ ! -e $lock && ! -e $lock.reaping ]] || fail 'orphaned lock or reaper survived'
echo 'ok - active writer exclusion, read-only coexistence and stale lock recovery'

check_stopped() {
  local pid state
  for pid in "$@"; do
    kill -0 "$pid" 2>/dev/null || continue
    state=$(ps -o stat= -p "$pid" || true)
    [[ $state == *Z* ]] || ! kill -0 "$pid" 2>/dev/null || fail "process $pid survived shutdown"
  done
}
start=$SECONDS
TMPDIR="$tmp/tdir" TEE_PID_FILE="$tmp/timeout-tee" READY="$tmp/timeout-ready" ACTION=sleep \
  expect_rc 124 "${run[@]}" --worktree-dir "$tmp/timed" --worktree-branch timed --timeout 1 --roster-file "$roster"
(( SECONDS - start < 10 )) || fail 'timeout exceeded termination bound'
read -r parent child < "$tmp/timeout-ready"
receipt "r['status'] == 'timed_out' and r['exit_code'] == 124 and r['timeout_sec'] == 1 and r['failure_reason'] == 'timeout' and r['codex_pid'] == $parent"
receipt 'r["worktree_created"] and r["git_state_changed"] and r["git_dirty_after"] == 1'
[[ $(cat "$tmp/timed/partial") == 'partial edit' && $(git -C "$tmp/timed" branch --show-current) == timed ]] || fail 'timeout lost worktree or edits'
check_stopped "$parent" "$child"
check_capture_cleanup "$tmp/timeout-tee"
check_roster "$roster" "$meta"
echo 'ok - timeout kills process group, preserves partial worktree edits and publishes receipt and roster'

start=$SECONDS
TMPDIR="$tmp/tdir" TEE_PID_FILE="$tmp/ws-tee" READY="$tmp/ws-ready" ACTION=ws-idle STDERR_MSG='HTTP 429' \
  expect_rc 124 "${run[@]}" --worktree-dir "$tmp/ws" --worktree-branch ws --roster-file "$roster"
(( SECONDS - start < 10 )) || fail 'WebSocket breaker exceeded termination bound'
grep -Fq 'Early-stop: detected 2 WebSocket idle timeout reconnects (limit 2)' "$tmp/log" || fail 'missing early-stop warning'
read -r parent child < "$tmp/ws-ready"
receipt "r['status'] == 'failed' and r['exit_code'] == 124 and r['timeout_sec'] == 0 and r['failure_reason'] == 'ws_idle_timeout' and r['codex_pid'] == $parent"
receipt 'r["worktree_created"] and r["git_state_changed"] and r["git_dirty_after"] == 1'
[[ $(cat "$tmp/ws/partial") == 'partial edit' && $(git -C "$tmp/ws" branch --show-current) == ws ]] || fail 'WebSocket breaker lost worktree or edits'
check_stopped "$parent" "$child"
check_capture_cleanup "$tmp/ws-tee"
check_roster "$roster" "$meta"
echo 'ok - WebSocket breaker kills process group, preserves edits and overrides earlier stderr in receipt and roster'

busy="$tmp/busy.tsv"
mkdir "$busy.lock"
echo "$$" > "$busy.lock/pid"
READY="$tmp/busy-ready" ACTION=sleep "${base[@]}" --skip-git-check --roster-file "$busy" --timeout-sec 2 > "$tmp/busy.log" 2>&1 &
worker=$!
wait_ready "$tmp/busy-ready"
for ((i=0; i<120; i++)); do [[ ! -s $meta ]] || break; sleep 0.05; done
[[ -s $meta && $(cat "$busy.lock/pid") == "$$" ]] || fail 'roster contention delayed timeout or lost lock ownership'
receipt 'r["status"] == "timed_out" and r["timeout_sec"] == 2'
rm "$busy.lock/pid"
rmdir "$busy.lock"
rc=0
wait "$worker" || rc=$?
[[ $rc == 124 ]] || fail 'roster contention changed timeout exit code'
check_roster "$busy" "$meta"
echo 'ok - roster contention respects Codex deadline and retries after receipt publication'

export READY="$tmp/signal-ready" MARKER="$tmp/late-write"
TMPDIR="$tmp/tdir/" TEE_PID_FILE="$tmp/signal-tee" STDIN_FILE="$tmp/stdin" ACTION=signal "${plain_run[@]}" "${worktree[@]}" --roster-file "$roster" > "$tmp/signal.log" 2>&1 &
worker=$!
wait_ready "$READY"
active_spec=$(compgen -G "$tmp/tdir/codex-worker-spec.*" || true)
read -r parent child < "$READY"
start=$SECONDS
kill -TERM "$worker"
python3 - "$worker" "$parent" <<'PYTHON' &
import os, signal, sys, time
time.sleep(10)
try:
    os.kill(int(sys.argv[1]), signal.SIGKILL)
    os.killpg(int(sys.argv[2]), signal.SIGKILL)
except ProcessLookupError:
    pass
PYTHON
watchdog=$!
rc=0
wait "$worker" || rc=$?
kill "$watchdog" 2>/dev/null || true
wait "$watchdog" 2>/dev/null || true
[[ $rc == 143 && $((SECONDS - start)) -le 9 ]] || fail "unbounded or incorrect TERM exit ($rc)"
[[ -n $active_spec ]] || fail 'missing stdin temp file during run'
check_capture_cleanup "$tmp/signal-tee"
receipt "r['status'] == 'interrupted' and r['failure_reason'] == 'interrupted' and r['exit_code'] == 143 and r['codex_pid'] == $parent"
check_stopped "$parent" "$child"
check_roster "$roster" "$meta"
[[ ! -e $MARKER && ! -e $lock ]] || fail 'interrupted process wrote a late marker or leaked a lock'
echo 'ok - bounded process-group termination and interrupted receipt'

fallback_home="$tmp/fallback-home"
mkdir -p "$fallback_home/.local/bin" "$tmp/no-codex-bin"
cp "$tmp/bin/codex" "$fallback_home/.local/bin/codex"
chmod +x "$fallback_home/.local/bin/codex"
ln -s "$REAL_GIT" "$tmp/no-codex-bin/git"
clean_path="$tmp/no-codex-bin"
IFS=':' read -ra _pdirs <<< "$PATH"
for _d in "${_pdirs[@]}"; do
  [[ -n $_d && ! -x "$_d/codex" ]] || continue
  clean_path="$clean_path:$_d"
done
HOME="$tmp/empty-home" PATH="$clean_path" expect_rc 127 "${run[@]}" --roster-file "$roster"
receipt 'r["status"] == "failed" and r["exit_code"] == 127 and r["codex_pid"] is None and r["failure_reason"] == "codex_not_found"'
check_roster "$roster" "$meta"
echo 'ok - missing Codex executable publishes failure receipt and roster'
HOME="$fallback_home" PATH="$clean_path" expect_rc 0 "$launcher" --spec-file "$spec" --summary-file "$summary" --work-dir "$repo"
receipt 'r["status"] == "completed" and r["summary_status"] == "DONE"'
[[ $(cat "$tmp/log") == *"Binary  : $fallback_home/.local/bin/codex"* ]] || fail 'did not fall back to ~/.local/bin/codex'
echo 'ok - fallback to ~/.local/bin/codex when absent from PATH'

taste_rule="$tmp/ssot-taste.md"
cat > "$taste_rule" <<'EOF'
IGNORED_HEAD
<!-- code-taste-rules:start -->
- SSOT_CODEX_TASTE_ALPHA
<!-- code-taste-rules:end -->
IGNORED_TAIL
EOF
CODEX_TASTE_RULE_FILE="$taste_rule" STDIN_FILE="$tmp/taste-write-stdin" expect_rc 0 "${run[@]}" --work-dir "$repo"
grep -Fq 'SSOT_CODEX_TASTE_ALPHA' "$tmp/taste-write-stdin" || fail 'missing injected taste rules on write task'
! grep -Fq 'IGNORED_HEAD' "$tmp/taste-write-stdin" || fail 'leaked text before start marker'
! grep -Fq 'IGNORED_TAIL' "$tmp/taste-write-stdin" || fail 'leaked text after end marker'
CODEX_TASTE_RULE_FILE="$taste_rule" STDIN_FILE="$tmp/taste-ro-stdin" expect_rc 0 "${run[@]}" --work-dir "$repo" --sandbox read-only
! grep -Fq 'SSOT_CODEX_TASTE_ALPHA' "$tmp/taste-ro-stdin" || fail 'read-only task should not inject write taste rules'
CODEX_TASTE_RULES_DISABLE=1 CODEX_TASTE_RULE_FILE="$taste_rule" STDIN_FILE="$tmp/taste-off-stdin" expect_rc 0 "${run[@]}" --work-dir "$repo"
! grep -Fq 'SSOT_CODEX_TASTE_ALPHA' "$tmp/taste-off-stdin" || fail 'CODEX_TASTE_RULES_DISABLE=1 did not disable injection'
CODEX_TASTE_RULE_FILE="$tmp/missing-taste.md" STDIN_FILE="$tmp/taste-missing-stdin" expect_rc 0 "${run[@]}" --work-dir "$repo"
! grep -Fq 'Systems Code Taste' "$tmp/taste-missing-stdin" || fail 'missing taste rule file should fail open cleanly'
mkdir -p "$tmp/xdg-cfg/codex-worker"
printf 'CODEX_TASTE_RULE_FILE="%s"\n' "$taste_rule" > "$tmp/xdg-cfg/codex-worker/env"
XDG_CONFIG_HOME="$tmp/xdg-cfg" STDIN_FILE="$tmp/taste-xdg-stdin" expect_rc 0 "${run[@]}" --work-dir "$repo"
grep -Fq 'SSOT_CODEX_TASTE_ALPHA' "$tmp/taste-xdg-stdin" || fail 'XDG config codex-worker/env did not inject taste rules'
echo 'ok - SSOT code-taste rule injection (env + XDG config), read-only skip, disable flag and missing-file fail-open'

python3 - "${launcher%.sh}.ps1" <<'PY'
import re, sys
from pathlib import Path
script = Path(sys.argv[1]).read_text(encoding='utf-8')
params = script.split('\n)', 1)[0]
# Workdir is the case-insensitive parameter name, so declaring it again would conflict.
assert re.search(r"(?m)^\s*\[Alias\('Cwd', 'Cd'\)\]\s+\[string\]\$WorkDir\b", params)
assert re.search(r"(?m)^\s*\[Alias\('SkipGitRepoCheck'\)\]\s+\[switch\]\$SkipGitCheck\b", params)
assert r"if ($line -match '^(?:\s*[-•✓✔]\s+)?[\s#*_`]*STATUS" in script
lines = [line.strip() for line in script.splitlines()]
resume = lines.index("if ($ResumeLast) { $codexArgs += @('resume', '--last') }")
assert lines[resume + 1] == """$codexArgs += @('-c', 'approval_policy="never"')"""
PY
echo 'ok - PowerShell aliases, summary prefix regex and unconditional approval policy after ResumeLast handling'

# Enable the new parity checks when the companion PowerShell changes land.
ps_swarm=0
# shellcheck disable=SC2016
if grep -Fq '$TimeoutSeconds' "${launcher%.sh}.ps1"; then
  ps_swarm=1
  python3 - "${launcher%.sh}.ps1" <<'PY'
import re, sys
from pathlib import Path
script = Path(sys.argv[1]).read_text(encoding='utf-8')
params = script.split('\n)', 1)[0]
assert re.search(r"\[Alias\('Timeout'\)\]\s*\[int\]\s*\$TimeoutSeconds\s*=\s*0\b", params)
assert re.search(r'\[string\]\s*\$RosterFile\s*=\s*""', params)
for field in ('timeout_sec', 'failure_reason'):
    assert re.search(r'(?m)^\s*' + field + r'\s*=', script), field
assert script.index('$env:CODEX_MAX_WS_IDLE_RETRIES') < script.index('$metaReady = $true')
assert "if ($wsIdleTripped) { return 'ws_idle_timeout' }" in script
assert script.index("'idle timeout waiting for websocket|stream disconnected|stream_idle_timeout'") < script.index("return 'network_error'")
assert r"'(?im)^(Reconnecting\.\.\.|ERROR:)[^\r\n]*(idle timeout waiting for websocket|stream_idle_timeout)'" in script
PY
  echo 'ok - PowerShell timeout alias, roster parameter, receipt fields and WebSocket breaker parity'
fi

if command -v pwsh >/dev/null 2>&1 && [[ $(uname -s) != *NT* ]]; then
  pscommand=("$(command -v pwsh)" -NoProfile -File "${launcher%.sh}.ps1")
  for option in -Cwd -Workdir -Cd; do
    check_skip "$repo" "${pscommand[@]}" -SpecFile "$spec" -SummaryFile "$summary" "$option" "$repo" -SkipGitRepoCheck
  done
  echo 'ok - PowerShell work directory and Git skip aliases'
  pslauncher=("${pscommand[@]}" -WorkDir "$repo")
  psbase=("${pslauncher[@]}" -SpecFile "$spec")
  psrun=("${psbase[@]}" -SummaryFile "$summary")
  check_ws_recovery "${psrun[@]}" -SkipGitCheck
  check_summary_headers "${psrun[@]}"
  echo 'ok - PowerShell summary parser'
  check_passthrough "${psrun[@]}"
  check_append "${pslauncher[@]}" -SpecFile "$plain_spec" -SummaryFile "$summary"
  standalone="$fallback_home/.codex/packages/standalone/current/bin"
  mkdir -p "$standalone"
  cp "$tmp/bin/codex" "$standalone/codex"
  HOME="$fallback_home" PATH="$clean_path" expect_rc 0 "${psrun[@]}"
  grep -Fq "Starting $fallback_home/.local/bin/codex " "$tmp/log" || fail 'PowerShell did not prefer ~/.local/bin/codex'
  mv "$fallback_home/.local/bin/codex" "$fallback_home/.local/bin/backup"
  mkdir "$fallback_home/.local/bin/codex"
  HOME="$fallback_home" PATH="$clean_path" expect_rc 0 "${psrun[@]}"
  grep -Fq "Starting $standalone/codex " "$tmp/log" || fail 'PowerShell did not skip directory for standalone codex'
  echo 'ok - PowerShell stdin contract, byte-for-byte pass-through and executable fallbacks'
  check_skip "$repo" "${psrun[@]}" -SkipGitCheck
  expect_rc 2 "${psrun[@]}" -SkipGitRepoCheck -WorktreeDir "$wt"
  grep -Fq -- '-WorktreeDir conflicts with -SkipGitCheck' "$tmp/log" || fail 'missing PowerShell skip conflict'
  check_resume "${psrun[@]}" -ResumeLast -Model "$model" -ReasoningEffort high
  ln -s "$tmp/missing" "$tmp/dangling"
  expect_rc 2 "${psrun[@]}" -WorktreeDir "$tmp/dangling" -WorktreeBranch dangling
  [[ ! -e $tmp/missing ]] || fail 'PowerShell followed a dangling worktree link'
  expect_rc 2 "${psbase[@]}" -SummaryFile "$tmp/absent/"
  [[ $(cat "$tmp/log") != *'Receipt:'* ]] || fail 'PowerShell advertised a receipt on validation failure'
  ln -s loop "$tmp/loop"
  expect_rc 2 "${psbase[@]}" -SummaryFile "$tmp/loop/output"
  git -C "$repo" config core.ignorecase true
  expect_rc 2 "${psrun[@]}" -MetaFile "$repo/TRACKED"
  expect_rc 2 "${psbase[@]}" -SummaryFile "$tmp/PS-WT/summary" -WorktreeDir "$tmp/ps-wt" -WorktreeBranch ps-wt
  expect_rc 2 "${psrun[@]}" -MetaFile "$tmp/ps-wt/nested/meta" -WorktreeDir "$tmp/ps-wt" -WorktreeBranch ps-wt
  git -C "$repo" config --unset core.ignorecase
  [[ ! -e $tmp/ps-wt && ! -e $tmp/PS-WT ]] || fail 'PowerShell resurrected worktree directory'
  python3 -c 'print("x" * 1024**2)' > "$tmp/large-spec"
  ACTION=broken-pipe expect_rc 42 pwsh -NoProfile -File "${launcher%.sh}.ps1" -SpecFile "$tmp/large-spec" -WorkDir "$repo" -SummaryFile "$summary" -SkipGitCheck
  receipt 'r["exit_code"] == 42 and r["status"] == "failed"'
  EXPECT_IMAGE="$tmp/relative image" ACTION=dirty expect_rc 0 "${psrun[@]}" -WorktreeDir "$wt" -WorktreeBranch worker -Image 'relative image'
  receipt 'r["status"] == "completed" and r["summary_status"] == "DONE" and r["git_state_changed"] is True and r["codex_pid"] > 0'
  FILENAME='PS untracked' ACTION=untracked expect_rc 0 "${psrun[@]}"
  FILENAME='PS untracked' ACTION=mode HEADER='**STATUS:** **blocked**.' expect_rc 0 "${psrun[@]}"
  receipt 'r["git_state_changed"] is True and r["summary_status"] == "BLOCKED"'
  FAIL_GIT=hash-object expect_rc 0 "${psrun[@]}"
  receipt 'r["git_state_changed"] is None'
  expect_rc 2 "${psrun[@]}" -MetaFile "$repo/tracked"
  expect_rc 2 "${psrun[@]}" -WorktreeDir "$tmp/foreign-linked"
  FAIL_GIT=--git-dir expect_rc 2 "${psrun[@]}" -WorktreeDir "$tmp/rollback-ps" -WorktreeBranch doomed-ps
  [[ ! -e $tmp/rollback-ps && -z $(git -C "$repo" branch --list doomed-ps) ]] || fail 'PowerShell rollback incomplete'
  receipt 'r["status"] == "failed" and r["codex_pid"] is None'
  FAIL_GIT=--git-dir expect_rc 2 "${psrun[@]}" -WorktreeDir "$tmp/rollback-ps" -WorktreeBranch retained
  [[ ! -e $tmp/rollback-ps && $(git -C "$repo" rev-parse refs/heads/retained) == "$retained_tip" ]] || fail 'PowerShell rollback damaged existing branch'
  receipt 'r["worktree_created"] and r["codex_pid"] is None'
  rm "$READY" "$RELEASE"
  ACTION=hold "${psrun[@]}" -WorktreeDir "$wt" > "$tmp/ps-holder.log" 2>&1 &
  holder=$!
  wait_ready "$READY"
  expect_rc 2 "${psbase[@]}" -WorktreeDir "$wt" -SummaryFile "$tmp/ps-second.md"
  touch "$RELEASE"
  wait "$holder"
  receipt 'r["status"] == "completed"'
  # Stop the PowerShell pipeline itself, as Ctrl+C does, while a writer holds the lock.
  rm "$READY" "$RELEASE"
  cat > "$tmp/stop.ps1" <<'PS'
param($Launcher, $Spec, $Summary, $Dir, $Model)
$ErrorActionPreference = 'Stop'
$worker = [PowerShell]::Create()
try {
    [void]$worker.AddCommand($Launcher).AddParameter('SpecFile', $Spec).AddParameter('SummaryFile', $Summary).AddParameter('WorkDir', $Dir).AddParameter('Model', $Model)
    $task = $worker.BeginInvoke()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($env:READY)) {
        if ($task.IsCompleted -or $timer.Elapsed.TotalSeconds -gt 10) { throw 'PowerShell writer failed to start' }
        [Threading.Thread]::Sleep(50)
    }
    $worker.Stop()
} finally { $worker.Dispose() }
PS
  ACTION=hold expect_rc 0 pwsh -NoProfile -File "$tmp/stop.ps1" "${launcher%.sh}.ps1" "$spec" "$summary" "$wt" "$model"
  receipt 'r["status"] == "interrupted" and r["exit_code"] == 130 and r["git_state_changed"] is False'
  if (( ps_swarm )); then
    receipt 'len(r) == 27 and r["failure_reason"] == "interrupted" and r["timeout_sec"] == 0'
  else
    receipt 'len(r) == 25'
  fi
  [[ ! -e $lock ]] || fail 'stopped PowerShell writer leaked a lock'
  echo 'ok - PowerShell process, receipt, fingerprint, ownership, rollback and write lock'
fi

# Fan-In uses only isolated repositories below $tmp.
fan_in="${launcher%/*}/fan-in.sh"
[[ -x $fan_in ]] || fail 'fan-in.sh is not executable'
for option in -h --help; do
  expect_rc 0 "$fan_in" "$option"
  grep -Fq 'Usage: fan-in.sh' "$tmp/log" || fail 'missing fan-in usage'
done
expect_rc 2 "$fan_in" --bad-option
expect_rc 2 "$fan_in" --worktree
expect_rc 2 "$fan_in" --base-ref HEAD

fan_repo="$tmp/fan target"
new_repo "$fan_repo"
git -C "$fan_repo" branch -m integration
mkdir "$fan_repo/owned"
printf 'original\n' > "$fan_repo/owned/file"
printf '.codex-tasks/\n' > "$fan_repo/.gitignore"
git -C "$fan_repo" add owned .gitignore
git -C "$fan_repo" commit -qm baseline
fan_base=$(git -C "$fan_repo" rev-parse HEAD)
fan=("$fan_in" --work-dir "$fan_repo")
slices=()
for br in alpha beta gamma; do
  git -C "$fan_repo" worktree add -qb "$br" "$tmp/$br"
  slices+=(--worktree "$tmp/$br")
done
fan_wave=("${fan[@]}" --base-ref "$fan_base" "${slices[@]}")
expect_rc 2 "${fan[@]}" "${slices[@]}"
expect_rc 2 "${fan_wave[@]}" --check --apply
expect_rc 2 "${fan_wave[@]}" --base-ref missing-ref
expect_rc 2 "${fan_wave[@]}" --worktree "$fan_repo"
ln -s "$tmp/alpha" "$tmp/alpha-link"
expect_rc 2 "${fan_wave[@]}" --worktree "$tmp/alpha-link"
expect_rc 1 "${fan_wave[@]}" --check
grep -Fq 'Empty worktree' "$tmp/log" || fail 'missing empty worktree diagnostic'
printf 'edit\n' >> "$tmp/alpha/tracked"
rm "$tmp/alpha/owned/file"
printf 'binary\0content\377' > "$tmp/beta/new"
odd_name=$'file with spaces\tand\na newline'
printf 'odd\n' > "$tmp/gamma/$odd_name"
for br in alpha beta gamma; do
  cp "$(git -C "$tmp/$br" rev-parse --git-dir)/index" "$tmp/$br.index"
done
expect_rc 0 "${fan_wave[@]}"
expect_rc 0 "$fan_in" --cd "$fan_repo" --base-ref HEAD "${slices[@]}" --check
expect_rc 2 "${fan_wave[@]}" --apply --patch-dir "$tmp/alpha-link/out"
expect_rc 2 "${fan_wave[@]}" --apply --patch-dir "$fan_repo/owned"
[[ ! -e $tmp/alpha/out ]] || fail 'export wrote inside worker'
printf 'mine\n' > "$fan_repo/dirty"
expect_rc 1 "${fan_wave[@]}" --apply
[[ $(cat "$fan_repo/dirty") == mine && $(git -C "$fan_repo" status --porcelain) == '?? dirty' &&
   ! -e $fan_repo/.codex-tasks ]] || fail 'dirty target was changed'
rm "$fan_repo/dirty"
expect_rc 0 "${fan_wave[@]}" --apply
patch_files=("$fan_repo/.codex-tasks/fan-in/"*.patch)
[[ ${#patch_files[@]} == 3 ]] || fail 'expected three exported patches'
cmp "$tmp/alpha/tracked" "$fan_repo/tracked"
[[ ! -e $fan_repo/owned/file ]] || fail 'tracked deletion missed'
cmp "$tmp/beta/new" "$fan_repo/new"
cmp "$tmp/gamma/$odd_name" "$fan_repo/$odd_name"
[[ $(git -C "$fan_repo" rev-parse HEAD) == "$fan_base" ]] || fail 'target HEAD changed'
git -C "$fan_repo" diff --cached --quiet || fail 'target edits still staged'
for br in alpha beta gamma; do
  cmp "$tmp/$br.index" "$(git -C "$tmp/$br" rev-parse --git-dir)/index"
  git -C "$tmp/$br" diff --cached --quiet || fail "staged edits leaked to $br"
done
expect_rc 0 "${fan[@]}" --cleanup "${slices[@]}"
for br in alpha beta gamma; do
  [[ ! -e $tmp/$br && -z $(git -C "$fan_repo" branch --list "$br") ]] || fail "cleanup left $br"
done
echo 'ok - fan-in CLI, dirty target, patch safety, binary and unusual paths, index isolation and cleanup'

fan_repo="$tmp/fan gates"
new_repo "$fan_repo"
git -C "$fan_repo" branch -m integration
fan_base=$(git -C "$fan_repo" rev-parse HEAD)
left="$tmp/left"
right="$tmp/right"
git -C "$fan_repo" worktree add -qb left "$left"
git -C "$fan_repo" worktree add -qb right "$right"
pair=("$fan_in" --cwd "$fan_repo" --base-ref "$fan_base" --worktree "$left" --worktree "$right")
git -C "$left" mv tracked 'new name'
printf 'overlap\n' >> "$right/tracked"
git -C "$fan_repo" config core.ignorecase true
printf 'one\n' > "$left/Shared file"
printf 'two\n' > "$right/shared FILE"
for option in --check --apply; do
  expect_rc 1 "${pair[@]}" "$option"
  for item in tracked 'Shared file' 'shared FILE' "$left" "$right"; do
    grep -Fq "$item" "$tmp/log" || fail "missing overlap detail: $item"
  done
  [[ -z $(git -C "$fan_repo" status --porcelain -uall) ]] || fail 'overlap changed target'
done
git -C "$fan_repo" config core.ignorecase false
git -C "$right" mv tracked 'new name'
expect_rc 1 "${pair[@]}" --check
grep -Fq 'new name' "$tmp/log" || fail 'rename destination overlap missed'
git -C "$right" mv 'new name' tracked
git -C "$left" mv 'new name' tracked
expect_rc 0 "${pair[@]}" --check
git -C "$fan_repo" config core.ignorecase true
for option in --check --apply; do
  expect_rc 1 "${pair[@]}" "$option"
  grep -Fq 'shared FILE' "$tmp/log" || fail 'untracked overlap missed'
  [[ -z $(git -C "$fan_repo" status --porcelain -uall) ]] || fail 'untracked overlap changed target'
done
echo 'ok - fan-in reports rename sources, destinations and case-folded untracked overlaps'

# Conflict in the second patch must be detected before applying the first.
rm "$right/shared FILE"
printf 'divergent\n' >> "$fan_repo/tracked"
git -C "$fan_repo" commit -qam divergent
git -C "$left" add 'Shared file'
cp "$(git -C "$left" rev-parse --git-dir)/index" "$tmp/left.index"
expect_rc 1 "${pair[@]}" --apply --patch-dir "$tmp/export patches"
grep -Fq '.patch' "$tmp/log" || fail 'missing failing patch'
[[ -z $(git -C "$fan_repo" status --porcelain -uall) ]] || fail 'partial integration after conflict'
cmp "$tmp/left.index" "$(git -C "$left" rev-parse --git-dir)/index"
git -C "$left" commit -qm unauthorized
printf 'more\n' >> "$left/tracked"
expect_rc 1 "${pair[@]}" --check
grep -Fq 'HEAD' "$tmp/log" || fail 'missed unauthorized commit'

cleanup=("$fan_in" --workdir "$fan_repo" --cleanup --worktree "$right")
expect_rc 2 "${cleanup[@]}" --worktree "$tmp/foreign-linked"
expect_rc 2 "${cleanup[@]}" --worktree "$fan_repo"
mkdir "$tmp/impostor"
cp "$left/.git" "$tmp/impostor/.git"
expect_rc 2 "${cleanup[@]}" --worktree "$tmp/impostor"
for br in main master integration; do
  if [[ $br == integration ]]; then
    git -C "$fan_repo" worktree add -q --force "$tmp/$br" "$br"
  else
    git -C "$fan_repo" worktree add -qb "$br" "$tmp/$br"
  fi
  expect_rc 2 "${cleanup[@]}" --worktree "$tmp/$br"
  [[ -f $tmp/$br/.git && -f $right/.git ]] || fail 'unsafe cleanup removed a worktree'
done
echo 'ok - fan-in conflict preflight, unauthorized commits and protected cleanup'
