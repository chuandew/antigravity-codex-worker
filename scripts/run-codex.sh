#!/usr/bin/env bash
set -euo pipefail

SPEC_FILE=""
SUMMARY_FILE=""
META_FILE=""
WORK_DIR="$(pwd)"
WORKTREE_DIR=""
WORKTREE_BRANCH=""
BASE_REF="HEAD"
SANDBOX="workspace-write"
MODEL=""
REASONING_EFFORT=""
RESUME_LAST=0
SKIP_GIT_CHECK=0
IMAGES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec-file)        SPEC_FILE="$2"; shift 2 ;;
    --summary-file)     SUMMARY_FILE="$2"; shift 2 ;;
    --meta-file)        META_FILE="$2"; shift 2 ;;
    --work-dir)         WORK_DIR="$2"; shift 2 ;;
    --worktree-dir)     WORKTREE_DIR="$2"; shift 2 ;;
    --worktree-branch)  WORKTREE_BRANCH="$2"; shift 2 ;;
    --base-ref)         BASE_REF="$2"; shift 2 ;;
    --sandbox)          SANDBOX="$2"; shift 2 ;;
    --model)            MODEL="$2"; shift 2 ;;
    --reasoning-effort) REASONING_EFFORT="$2"; shift 2 ;;
    --resume-last)      RESUME_LAST=1; shift ;;
    --skip-git-check)   SKIP_GIT_CHECK=1; shift ;;
    --image)            IMAGES+=("$2"); shift 2 ;;
    *)
      echo "[CODEX-WORKER] Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$SPEC_FILE" || -z "$SUMMARY_FILE" ]]; then
  echo "[CODEX-WORKER] --spec-file and --summary-file are required." >&2
  exit 2
fi

if [[ -n "$WORKTREE_DIR" && "$SKIP_GIT_CHECK" -eq 1 ]]; then
  echo "[CODEX-WORKER] --worktree-dir cannot be combined with --skip-git-check." >&2
  exit 2
fi

if command -v codex >/dev/null 2>&1; then
  CODEX_BIN="$(command -v codex)"
elif [[ -x "$HOME/.codex/packages/standalone/current/bin/codex" ]]; then
  CODEX_BIN="$HOME/.codex/packages/standalone/current/bin/codex"
else
  echo "[CODEX-WORKER] Could not locate codex executable in PATH." >&2
  exit 127
fi

if [[ ! -d "$WORK_DIR" ]]; then
  echo "[CODEX-WORKER] Work directory does not exist: $WORK_DIR" >&2
  exit 2
fi
if [[ ! -s "$SPEC_FILE" ]]; then
  echo "[CODEX-WORKER] Spec file missing or empty: $SPEC_FILE" >&2
  exit 2
fi

SOURCE_WORK_DIR="$(cd "$WORK_DIR" && pwd)"
SPEC_FILE="$(cd "$(dirname "$SPEC_FILE")" && pwd)/$(basename "$SPEC_FILE")"

EXEC_WORK_DIR="$SOURCE_WORK_DIR"
WORKTREE_MODE="false"
WORKTREE_CREATED="false"
ACTIVE_WORKTREE_BRANCH=""
CODEX_STARTED=0

cleanup_early_worktree() {
  local rc=$?
  if [[ "$rc" -ne 0 && "$WORKTREE_CREATED" == "true" && "$CODEX_STARTED" -eq 0 && -n "$WORKTREE_DIR" ]]; then
    echo "[CODEX-WORKER] Setup failed before Codex launch; removing newly created worktree: $WORKTREE_DIR" >&2
    git -C "$SOURCE_WORK_DIR" worktree remove --force "$WORKTREE_DIR" >/dev/null 2>&1 || true
  fi
}
trap cleanup_early_worktree EXIT

if [[ -n "$WORKTREE_DIR" ]]; then
  if ! command -v git >/dev/null 2>&1; then
    echo "[CODEX-WORKER] git is required for --worktree-dir." >&2
    exit 2
  fi
  if ! git -C "$SOURCE_WORK_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "[CODEX-WORKER] --work-dir is not a Git repository: $SOURCE_WORK_DIR" >&2
    exit 2
  fi
  if ! git -C "$SOURCE_WORK_DIR" rev-parse --verify HEAD >/dev/null 2>&1; then
    echo "[CODEX-WORKER] Repository has no commits yet; create an initial commit before using --worktree-dir." >&2
    exit 2
  fi

  WT_PARENT="$(dirname "$WORKTREE_DIR")"
  mkdir -p "$WT_PARENT"
  WORKTREE_DIR="$(cd "$WT_PARENT" && pwd)/$(basename "$WORKTREE_DIR")"
  WORKTREE_MODE="true"

  if [[ -e "$WORKTREE_DIR" ]]; then
    if [[ ! -d "$WORKTREE_DIR" || ! -e "$WORKTREE_DIR/.git" ]] || ! git -C "$WORKTREE_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      echo "[CODEX-WORKER] Existing --worktree-dir is not a valid Git worktree: $WORKTREE_DIR" >&2
      exit 2
    fi
    EXISTING_BRANCH="$(git -C "$WORKTREE_DIR" branch --show-current 2>/dev/null || true)"
    if [[ -n "$WORKTREE_BRANCH" && "$EXISTING_BRANCH" != "$WORKTREE_BRANCH" ]]; then
      echo "[CODEX-WORKER] Existing worktree is on branch '${EXISTING_BRANCH:-(detached)}', expected '$WORKTREE_BRANCH': $WORKTREE_DIR" >&2
      exit 2
    fi
    ACTIVE_WORKTREE_BRANCH="${EXISTING_BRANCH:-$WORKTREE_BRANCH}"
  else
    if [[ -z "$WORKTREE_BRANCH" ]]; then
      echo "[CODEX-WORKER] --worktree-branch is required when creating a new --worktree-dir." >&2
      exit 2
    fi
    SOURCE_DIRTY_CNT="$(git -C "$SOURCE_WORK_DIR" status --porcelain 2>/dev/null | wc -l | tr -d '[:space:]')"
    if [[ "$SOURCE_DIRTY_CNT" -gt 0 ]]; then
      echo "[CODEX-WORKER] Warning: source repo has $SOURCE_DIRTY_CNT uncommitted change(s); new worktree checks out committed ref without them." >&2
    fi
    if git -C "$SOURCE_WORK_DIR" show-ref --verify --quiet "refs/heads/$WORKTREE_BRANCH"; then
      git -C "$SOURCE_WORK_DIR" worktree add "$WORKTREE_DIR" "$WORKTREE_BRANCH"
    else
      git -C "$SOURCE_WORK_DIR" worktree add -b "$WORKTREE_BRANCH" "$WORKTREE_DIR" "$BASE_REF"
    fi
    WORKTREE_CREATED="true"
    ACTIVE_WORKTREE_BRANCH="$WORKTREE_BRANCH"
  fi
  EXEC_WORK_DIR="$WORKTREE_DIR"
fi

mkdir -p "$(dirname "$SUMMARY_FILE")"
SUMMARY_FILE="$(cd "$(dirname "$SUMMARY_FILE")" && pwd)/$(basename "$SUMMARY_FILE")"
rm -f "$SUMMARY_FILE"

if [[ -z "$META_FILE" ]]; then
  if [[ "$SUMMARY_FILE" == *-summary.md ]]; then
    META_FILE="${SUMMARY_FILE%-summary.md}-meta.json"
  else
    META_FILE="${SUMMARY_FILE}.meta.json"
  fi
fi
mkdir -p "$(dirname "$META_FILE")"
META_FILE="$(cd "$(dirname "$META_FILE")" && pwd)/$(basename "$META_FILE")"
rm -f "$META_FILE"

if command -v git >/dev/null 2>&1; then
  EXCLUDE_FILE="$(git -C "$EXEC_WORK_DIR" rev-parse --git-path info/exclude 2>/dev/null || true)"
  if [[ -n "$EXCLUDE_FILE" ]]; then
    [[ "$EXCLUDE_FILE" = /* ]] || EXCLUDE_FILE="$EXEC_WORK_DIR/$EXCLUDE_FILE"
    mkdir -p "$(dirname "$EXCLUDE_FILE")"
    [[ -f "$EXCLUDE_FILE" ]] || touch "$EXCLUDE_FILE"
    if ! grep -qxF ".codex-tasks/" "$EXCLUDE_FILE"; then
      printf "\n# Antigravity codex-worker task artifacts\n.codex-tasks/\n" >> "$EXCLUDE_FILE"
    fi
  fi
fi

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\n'/\\n}"
  printf '%s' "$s"
}

hash_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    cksum | awk '{print $1 "-" $2}'
  fi
}

git_dirty_count() {
  local dir="$1"
  if command -v git >/dev/null 2>&1 && git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$dir" status --porcelain -uall 2>/dev/null | wc -l | tr -d '[:space:]'
  else
    printf '%s' "null"
  fi
}

git_state_fingerprint() {
  local dir="$1"
  if ! command -v git >/dev/null 2>&1 || ! git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf '%s' ""
    return
  fi
  {
    git -C "$dir" status --porcelain -uall 2>/dev/null || true
    printf '\n---DIFF---\n'
    if git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1; then
      git -C "$dir" diff HEAD -- 2>/dev/null || true
    else
      git -C "$dir" diff -- 2>/dev/null || true
      git -C "$dir" diff --cached -- 2>/dev/null || true
    fi
  } | hash_stdin
}

detect_summary_status() {
  local file="$1"
  if [[ ! -s "$file" ]]; then
    printf '%s' "NONE"
    return
  fi
  local match=""
  match="$(head -n 15 "$file" | tr -d '\r' | grep -m1 -E '^[[:space:]#*`]*STATUS:[[:space:]]*(DONE|BLOCKED)([[:space:]*`]|$)' || true)"
  if [[ -n "$match" ]]; then
    if printf '%s' "$match" | grep -q 'BLOCKED'; then
      printf '%s' "BLOCKED"
    else
      printf '%s' "DONE"
    fi
  else
    printf '%s' "UNKNOWN"
  fi
}

GIT_DIRTY_BEFORE="$(git_dirty_count "$EXEC_WORK_DIR")"
GIT_FP_BEFORE="$(git_state_fingerprint "$EXEC_WORK_DIR")"
STARTED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
START_EPOCH="$(date +%s)"
LAUNCHER_PID=$$
CODEX_PID=0
EXIT_CODE=1
RUN_STATUS="interrupted"
META_WRITTEN=0

write_meta() {
  if [[ "$META_WRITTEN" -eq 1 ]]; then
    return
  fi
  META_WRITTEN=1

  local finished_at end_epoch duration_sec summary_present summary_status git_dirty_after git_fp_after git_state_changed resume_json codex_pid_json
  finished_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  end_epoch="$(date +%s)"
  duration_sec=$(( end_epoch - START_EPOCH ))
  if [[ "$duration_sec" -lt 0 ]]; then
    duration_sec=0
  fi

  if [[ -s "$SUMMARY_FILE" ]]; then
    summary_present="true"
  else
    summary_present="false"
  fi
  summary_status="$(detect_summary_status "$SUMMARY_FILE")"

  git_dirty_after="$(git_dirty_count "$EXEC_WORK_DIR")"
  git_fp_after="$(git_state_fingerprint "$EXEC_WORK_DIR")"
  if [[ -n "$GIT_FP_BEFORE" && -n "$git_fp_after" ]]; then
    if [[ "$GIT_FP_BEFORE" == "$git_fp_after" ]]; then
      git_state_changed="false"
    else
      git_state_changed="true"
    fi
  else
    git_state_changed="null"
  fi

  if [[ "$RESUME_LAST" -eq 1 ]]; then
    resume_json="true"
  else
    resume_json="false"
  fi

  if [[ "$CODEX_PID" -gt 0 ]]; then
    codex_pid_json="$CODEX_PID"
  else
    codex_pid_json="null"
  fi

  cat > "$META_FILE" <<EOF
{
  "status": "$(json_escape "$RUN_STATUS")",
  "exit_code": ${EXIT_CODE},
  "launcher_pid": ${LAUNCHER_PID},
  "codex_pid": ${codex_pid_json},
  "started_at": "$(json_escape "$STARTED_AT")",
  "finished_at": "$(json_escape "$finished_at")",
  "duration_sec": ${duration_sec},
  "work_dir": "$(json_escape "$EXEC_WORK_DIR")",
  "source_work_dir": "$(json_escape "$SOURCE_WORK_DIR")",
  "worktree_mode": ${WORKTREE_MODE},
  "worktree_created": ${WORKTREE_CREATED},
  "worktree_branch": "$(json_escape "$ACTIVE_WORKTREE_BRANCH")",
  "sandbox": "$(json_escape "$SANDBOX")",
  "model": "$(json_escape "$MODEL")",
  "reasoning_effort": "$(json_escape "$REASONING_EFFORT")",
  "resume_last": ${resume_json},
  "spec_file": "$(json_escape "$SPEC_FILE")",
  "summary_file": "$(json_escape "$SUMMARY_FILE")",
  "summary_present": ${summary_present},
  "summary_status": "$(json_escape "$summary_status")",
  "git_dirty_before": ${GIT_DIRTY_BEFORE},
  "git_dirty_after": ${git_dirty_after},
  "git_state_changed": ${git_state_changed}
}
EOF
}

on_signal() {
  local sig="$1"
  # Non-interactive bash starts async jobs with SIGINT ignored (POSIX),
  # so always terminate the child via SIGTERM while preserving 130/143 exit codes.
  if [[ "$CODEX_PID" -gt 0 ]] && kill -0 "$CODEX_PID" 2>/dev/null; then
    kill -TERM "$CODEX_PID" 2>/dev/null || true
    wait "$CODEX_PID" 2>/dev/null || true
  fi
  if [[ "$sig" == "INT" ]]; then
    EXIT_CODE=130
  else
    EXIT_CODE=143
  fi
  RUN_STATUS="interrupted"
  write_meta
  exit "$EXIT_CODE"
}

trap 'on_signal INT' INT
trap 'on_signal TERM' TERM

ARGS=("exec" "--cd" "$EXEC_WORK_DIR" "--sandbox" "$SANDBOX" "--color" "never")
if [[ "$RESUME_LAST" -eq 1 ]]; then
  ARGS+=("resume" "--last")
fi
if [[ "$SKIP_GIT_CHECK" -eq 1 ]]; then
  ARGS+=("--skip-git-repo-check")
fi
if [[ -n "$MODEL" ]]; then
  ARGS+=("--model" "$MODEL")
fi
if [[ -n "$REASONING_EFFORT" ]]; then
  ARGS+=("-c" "model_reasoning_effort=\"$REASONING_EFFORT\"")
fi
for img in "${IMAGES[@]}"; do
  ARGS+=("--image" "$img")
done
ARGS+=("--output-last-message" "$SUMMARY_FILE" "-")

echo "[CODEX-WORKER] Binary  : $CODEX_BIN"
echo "[CODEX-WORKER] WorkDir : $EXEC_WORK_DIR"
if [[ "$WORKTREE_MODE" == "true" ]]; then
  echo "[CODEX-WORKER] Worktree: branch=${ACTIVE_WORKTREE_BRANCH:-(detached)} | created=$WORKTREE_CREATED | source=$SOURCE_WORK_DIR"
fi
echo "[CODEX-WORKER] Sandbox : $SANDBOX | ResumeLast: $RESUME_LAST | Model: ${MODEL:-(default)} | Effort: ${REASONING_EFFORT:-(default)}"
echo "[CODEX-WORKER] Spec    : $SPEC_FILE"
echo "[CODEX-WORKER] Summary : $SUMMARY_FILE"
echo "[CODEX-WORKER] Meta    : $META_FILE"
echo "------------------------------------------------------------"

CODEX_STARTED=1
(
  cd "$EXEC_WORK_DIR"
  exec "$CODEX_BIN" "${ARGS[@]}"
) < "$SPEC_FILE" &
CODEX_PID=$!

set +e
wait "$CODEX_PID"
EXIT_CODE=$?
set -e

if [[ "$EXIT_CODE" -ne 0 ]]; then
  RUN_STATUS="failed"
elif [[ -s "$SUMMARY_FILE" ]]; then
  RUN_STATUS="completed"
else
  RUN_STATUS="completed_no_summary"
fi

write_meta

echo "------------------------------------------------------------"
if [[ "$EXIT_CODE" -ne 0 ]]; then
  echo "[CODEX-WORKER] Codex exited with non-zero code: $EXIT_CODE (receipt: $META_FILE)" >&2
  exit "$EXIT_CODE"
fi
if [[ ! -s "$SUMMARY_FILE" ]]; then
  echo "[CODEX-WORKER] Warning: Codex exited 0, but summary file was missing or empty: $SUMMARY_FILE (receipt: $META_FILE)" >&2
else
  echo "[CODEX-WORKER] Completed successfully ($(detect_summary_status "$SUMMARY_FILE")). Summary: $SUMMARY_FILE | Meta: $META_FILE"
fi
