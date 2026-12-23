#!/usr/bin/env bash
# ShellCheck does not follow the EXIT handler into receipt generation.
# shellcheck disable=SC2317
set -euo pipefail

SPEC_FILE=""
SUMMARY_FILE=""
META_FILE=""
TIMEOUT_SEC=0
WS_IDLE_LIMIT=${CODEX_MAX_WS_IDLE_RETRIES:-2}
ROSTER_FILE=""
WORK_DIR="$(pwd -P)"
WORKTREE_DIR=""
WORKTREE_BRANCH=""
BASE_REF="HEAD"
BASE_REF_EXPLICIT=0
BRANCH_EXPLICIT=0
SANDBOX="workspace-write"
MODEL=""
REASONING_EFFORT=""
RESUME_LAST=0
SKIP_GIT_CHECK=0
IMAGES=()
RESOLVED_IMAGES=()

die() { echo "[CODEX-WORKER] $*" >&2; exit 2; }

usage() {
  cat <<'EOF'
Usage: run-codex.sh --spec-file FILE --summary-file FILE [options]

  --work-dir DIR          Source directory (default: current directory)
  --meta-file FILE        JSON receipt (default: derived from summary file)
  --timeout SECONDS       Stop Codex after SECONDS (alias: --timeout-sec, default: 0 disables)
  --roster-file FILE      Upsert running and final status in a shared TSV
  --worktree-dir DIR      Create or reuse an isolated Git worktree
  --worktree-branch NAME  Branch for the worktree (required for creation)
  --base-ref REF          Base for a new branch (default: HEAD)
  --sandbox MODE          read-only, workspace-write (default), danger-full-access
  --model MODEL           Override the Codex model
  --reasoning-effort LVL  Override the model's reasoning effort
  --resume-last           Resume the last session
  --skip-git-check        Skip Git checks (in-place only)
  --image FILE            Attach an image (repeatable)
  -h, --help              Show this help and exit
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --spec-file|--summary-file|--meta-file|--timeout|--timeout-sec|--roster-file|--work-dir|--cwd|--workdir|--cd|\
    --worktree-dir|--worktree-branch|--base-ref|--sandbox|--model|--reasoning-effort|--image)
      [[ $# -ge 2 ]] || die "Missing value for $1" ;;
  esac
  case "$1" in
    -h|--help)          usage; exit 0 ;;
    --spec-file)        SPEC_FILE="$2"; shift 2 ;;
    --summary-file)     SUMMARY_FILE="$2"; shift 2 ;;
    --meta-file)        META_FILE="$2"; shift 2 ;;
    --timeout|--timeout-sec) TIMEOUT_SEC="$2"; shift 2 ;;
    --roster-file)      ROSTER_FILE="$2"; shift 2 ;;
    --work-dir|--cwd|--workdir|--cd)
                        WORK_DIR="$2"; shift 2 ;;
    --worktree-dir)     WORKTREE_DIR="$2"; shift 2 ;;
    --worktree-branch)  BRANCH_EXPLICIT=1; WORKTREE_BRANCH="$2"; shift 2 ;;
    --base-ref)         BASE_REF_EXPLICIT=1; BASE_REF="$2"; shift 2 ;;
    --sandbox)          SANDBOX="$2"; shift 2 ;;
    --model)            MODEL="$2"; shift 2 ;;
    --reasoning-effort) REASONING_EFFORT="$2"; shift 2 ;;
    --resume-last)      RESUME_LAST=1; shift ;;
    --skip-git-check|--skip-git-repo-check)
                        SKIP_GIT_CHECK=1; shift ;;
    --image)            IMAGES+=("$2"); shift 2 ;;
    *)
      echo "[CODEX-WORKER] Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ -n "$SPEC_FILE" && -n "$SUMMARY_FILE" ]] || die "--spec-file and --summary-file are required"
[[ $TIMEOUT_SEC =~ ^[0-9]+$ ]] || die "Invalid timeout: $TIMEOUT_SEC"
[[ $WS_IDLE_LIMIT =~ ^[0-9]+$ ]] || die "Invalid CODEX_MAX_WS_IDLE_RETRIES: $WS_IDLE_LIMIT"
# Leading zeroes are invalid in JSON and select octal in Bash arithmetic.
TIMEOUT_SEC=${TIMEOUT_SEC#"${TIMEOUT_SEC%%[!0]*}"}
TIMEOUT_SEC=${TIMEOUT_SEC:-0}
WS_IDLE_LIMIT=${WS_IDLE_LIMIT#"${WS_IDLE_LIMIT%%[!0]*}"}
WS_IDLE_LIMIT=${WS_IDLE_LIMIT:-0}
# An unreachable limit must not wrap to a small retry count.
if (( ${#WS_IDLE_LIMIT} > 18 )); then WS_IDLE_LIMIT=9223372036854775807; fi
case "$SANDBOX" in read-only|workspace-write|danger-full-access) ;; *) die "Invalid sandbox: $SANDBOX" ;; esac
case "$REASONING_EFFORT" in ''|minimal|low|medium|high|xhigh|max|ultra) ;; *) die "Invalid reasoning effort: $REASONING_EFFORT" ;; esac
[[ -z "$WORKTREE_DIR" || $SKIP_GIT_CHECK == 0 ]] || die "--worktree-dir conflicts with --skip-git-check"
[[ -n "$WORKTREE_DIR" || $((BRANCH_EXPLICIT + BASE_REF_EXPLICIT)) == 0 ]] || die "--worktree-branch and --base-ref require --worktree-dir"
[[ -d "$WORK_DIR" ]] || die "Invalid work directory: $WORK_DIR"
[[ -f "$SPEC_FILE" && -r "$SPEC_FILE" && -s "$SPEC_FILE" ]] || die "Expected a readable, non-empty spec file: $SPEC_FILE"

canonicalize_dir() { (CDPATH='' cd -P -- "$1" && pwd -P); }

# Resolve existing directories physically, including the ancestor of a new path.
canonicalize_path() {
  local path=$1 parent leaf
  [[ $path == /* ]] || path="$(pwd -P)/$path"
  if [[ -d "$path" ]]; then canonicalize_dir "$path"; return; fi
  leaf=${path##*/}
  parent=${path%/*}
  parent=$(canonicalize_path "${parent:-/}") || return 1
  case "$leaf" in
    .|'') printf '%s\n' "$parent" ;;
    ..) dirname "$parent" ;;
    *) printf '%s/%s\n' "${parent%/}" "$leaf" ;;
  esac
}

SOURCE_WORK_DIR=$(canonicalize_dir "$WORK_DIR")
SPEC_FILE=$(canonicalize_path "$SPEC_FILE")
if [[ ${#IMAGES[@]} -gt 0 ]]; then
  for img in "${IMAGES[@]}"; do
    [[ -f "$img" ]] || die "Missing image: $img"
    RESOLVED_IMAGES+=("$(canonicalize_path "$img")")
  done
fi
if [[ -z "$META_FILE" ]]; then
  case "$SUMMARY_FILE" in
    *-summary.md) META_FILE="${SUMMARY_FILE%-summary.md}-meta.json" ;;
    *) META_FILE="$SUMMARY_FILE.meta.json" ;;
  esac
fi
[[ $SUMMARY_FILE != */ && $META_FILE != */ && $ROSTER_FILE != */ ]] || die "Output path must name a file"
SUMMARY_FILE=$(canonicalize_path "$SUMMARY_FILE")
META_FILE=$(canonicalize_path "$META_FILE")
OUTPUT_FILES=("$META_FILE" "$SUMMARY_FILE")
if [[ -n $ROSTER_FILE ]]; then
  ROSTER_FILE=$(canonicalize_path "$ROSTER_FILE")
  for path in "$SPEC_FILE" "${OUTPUT_FILES[@]}"; do
    [[ $ROSTER_FILE != "$path" && ! $ROSTER_FILE -ef $path ]] || die "Roster conflicts with: $path"
  done
  OUTPUT_FILES+=("$ROSTER_FILE")
fi
for path in "${OUTPUT_FILES[@]}"; do
  [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || die "Invalid output file: $path"
done
[[ $SUMMARY_FILE != "$SPEC_FILE" && ! $SUMMARY_FILE -ef $SPEC_FILE &&
   $META_FILE != "$SPEC_FILE" && ! $META_FILE -ef $SPEC_FILE &&
   $SUMMARY_FILE != "$META_FILE" && ! $SUMMARY_FILE -ef $META_FILE ]] || die "Spec, summary and meta must be distinct files"

git_dir_path() {
  local result
  result=$(git -C "$1" rev-parse "$2") || return 1
  [[ $result == /* ]] || result="$1/$result"
  canonicalize_dir "$result"
}

in_worktree() (
  if [[ $GIT_IGNORECASE == true ]]; then shopt -s nocasematch; fi
  [[ $1 == "$WORKTREE_DIR" || $1 == "${WORKTREE_DIR%/}/"* ]]
)

check_outputs() {
  local dir=$1 root path tracked magic=literal
  if [[ $(git -C "$dir" config --bool core.ignorecase) == true ]]; then magic=icase,literal; fi
  root=$(git -C "$dir" rev-parse --show-toplevel) || die "Cannot resolve repository: $dir"
  for path in "${OUTPUT_FILES[@]}"; do
    [[ $path == "$root/"* ]] || continue
    tracked=$(git -C "$root" ls-files -- ":($magic)${path#"$root/"}") || die "Cannot check tracked path: $path"
    if [[ -n $tracked ]]; then
      [[ $path != "$META_FILE" ]] || META_READY=0
      [[ $path != "$ROSTER_FILE" ]] || ROSTER_FILE=""
      die "Output is tracked by Git: $path"
    fi
  done
}

GIT_COMMON_DIR=""
if [[ $SKIP_GIT_CHECK == 0 && $(git -C "$SOURCE_WORK_DIR" rev-parse --is-inside-work-tree 2>/dev/null) == true ]]; then
  GIT_COMMON_DIR=$(git_dir_path "$SOURCE_WORK_DIR" --git-common-dir) || die "Cannot resolve Git common directory"
  check_outputs "$SOURCE_WORK_DIR"
fi
WORKTREE_MODE=false
if [[ -n "$WORKTREE_DIR" ]]; then
  [[ -n $GIT_COMMON_DIR ]] || die "--worktree-dir requires a Git repository"
  WORKTREE_DIR=$(canonicalize_path "$WORKTREE_DIR")
  WORKTREE_MODE=true
  GIT_IGNORECASE=$(git -C "$SOURCE_WORK_DIR" config --bool core.ignorecase || true)
  for path in "${OUTPUT_FILES[@]}"; do
    if in_worktree "$path"; then die "Output is inside the worktree: $path"; fi
  done
  if [[ $(git -C "$WORKTREE_DIR" rev-parse --is-inside-work-tree 2>/dev/null) == true ]]; then
    check_outputs "$WORKTREE_DIR"
  fi
fi

hash_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    cksum | awk '{print $1 "-" $2}'
  fi
}

git_head_oid() {
  local oid ref
  if oid=$(git -C "$1" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null); then
    printf '%s' "$oid"
  elif [[ $? == 1 ]] && ref=$(git -C "$1" symbolic-ref -q HEAD 2>/dev/null) && [[ $ref == refs/heads/* ]]; then
    if git -C "$1" show-ref --verify --quiet "$ref"; then return 0
    elif [[ $? == 1 ]]; then printf UNBORN; fi
  fi
}

git_dirty_count() {
  local count
  if count=$(git -C "$1" status --porcelain -uall 2>/dev/null | wc -l); then
    printf '%d' "$count"
  else
    printf null
  fi
}

fingerprint_input() {
  local root=$1 head=$2 ref path mode hash
  ref=$(git -C "$root" symbolic-ref -q HEAD) || {
    [[ $? == 1 ]] || return 1
    ref=DETACHED
  }
  printf 'HEAD=%s\nSYMREF=%s\n' "$head" "$ref"
  git -C "$root" status --porcelain -uall || return 1
  printf '\n---DIFF---\n'
  git -C "$root" diff --no-ext-diff --no-textconv --binary -- || return 1
  printf '\n---CACHED---\n'
  git -C "$root" diff --cached --no-ext-diff --no-textconv --binary -- || return 1
  printf '\n---UNTRACKED---\n'
  git -C "$root" ls-files --others --exclude-standard -z |
    while IFS= read -r -d '' path; do
      printf '%s\0' "$path"
      if [[ -L "$root/$path" ]]; then
        printf 'L:'
        readlink "$root/$path" || return 1
      elif [[ -f "$root/$path" && -r "$root/$path" ]]; then
        mode=$(stat -c '%a' "$root/$path" 2>/dev/null || stat -f '%Lp' "$root/$path") || return 1
        hash=$(git -C "$root" hash-object --no-filters -- "$path") || return 1
        printf '%s:%s' "$mode" "$hash"
      else
        printf MISSING
      fi
      printf '\0'
    done
}

git_state_fingerprint() {
  local dir=$1 head=$2 root digest
  [[ -n $head ]] || return 0
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 0
  if digest=$(fingerprint_input "$root" "$head" | hash_stdin); then printf '%s' "$digest"; fi
}

detect_summary_status() {
  # Use alternation for UTF-8 markers on Bash 3.2. Backticks are Markdown delimiters.
  # shellcheck disable=SC2016
  local line token n=0 regex='^([[:space:]]*(-|•|✓|✔)[[:space:]]+)?[[:space:]#*_`]*STATUS[*_`]*:[[:space:]*_`]*(DONE|BLOCKED)($|[^[:alnum:]])'
  [[ -s "$1" ]] || { printf NONE; return 0; }
  shopt -s nocasematch
  while (( n < 15 )) && { IFS= read -r line || [[ -n $line ]]; }; do
    n=$((n + 1))
    line=${line//$'\r'/}
    if [[ $line =~ $regex ]]; then
      token=${BASH_REMATCH[3]}
      printf '%s' "$token" | tr '[:lower:]' '[:upper:]'
      return 0
    fi
  done < "$1"
  printf UNKNOWN
}

EXEC_WORK_DIR=$SOURCE_WORK_DIR
WORKTREE_CREATED=false
BRANCH_CREATED=false
ACTIVE_WORKTREE_BRANCH=""
SETUP_LOCK_DIR=""
WRITE_LOCK_DIR=""
ROSTER_LOCK_DIR=""
FAILURE_REASON=""
STDERR_DIR=""
STDERR_FIFO=""
STDERR_TMP=""
TEE_PID=0
TIMED_OUT=0
WS_IDLE_TRIPPED=0
SPEC_STDIN_TMP=""
META_READY=0
CODEX_STARTED=0
CODEX_PID=0
CODEX_RECEIPT_PID=null
CODEX_PGID_IS_PID=0
GIT_DIRTY_BEFORE=null
GIT_HEAD_BEFORE=""
GIT_FP_BEFORE=""
STARTED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
START_EPOCH=$(date +%s)
RUN_STATUS=failed
PENDING_SIGNAL=0
DEFER_SIGNAL=0
TASTE_GATE_STATUS="skipped"
TASTE_GATE_ERRORS=0
TASTE_GATE_WARNINGS=0

load_codex_worker_config() {
  local cfg="${CODEX_WORKER_CONFIG:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/codex-worker/env}"
  [[ -n "$cfg" && -f "$cfg" && -r "$cfg" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"
    val="${BASH_REMATCH[3]}"
    # Strip matching surrounding single or double quotes
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi
    if [[ -n "${HOME:-}" ]]; then
      case "$val" in
        "~/"*)     val="${HOME}/${val#\~/}" ;;
        "\$HOME/"*) val="${HOME}/${val#\$HOME/}" ;;
        "\${HOME}/"*) val="${HOME}/${val#\$\{HOME\}/}" ;;
      esac
    fi
    case "$key" in
      CODEX_TASTE_RULE_FILE) [[ -z "${CODEX_TASTE_RULE_FILE+x}" ]] && CODEX_TASTE_RULE_FILE="$val" ;;
      CODEX_TASTE_GATE_BIN)  [[ -z "${CODEX_TASTE_GATE_BIN+x}"  ]] && CODEX_TASTE_GATE_BIN="$val" ;;
    esac
  done < "$cfg"
}

load_codex_worker_config

run_taste_gate() {
  local gate="${CODEX_TASTE_GATE_BIN:-}"
  local out rc=0 header
  [[ "${CODEX_TASTE_GATE_DISABLE:-0}" != "1" ]] || return 0
  [[ "$RUN_STATUS" == "completed" && "$SKIP_GIT_CHECK" == "0" && "$SANDBOX" != "read-only" ]] || return 0
  [[ -n "$gate" && -f "$gate" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  out=$(python3 -B "$gate" --repo "$EXEC_WORK_DIR" 2>&1) || rc=$?
  printf '%s\n' "$out"
  header=${out%%$'\n'*}
  if [[ "$header" =~ errors=([0-9]+)[[:space:]]+warnings=([0-9]+) ]]; then
    TASTE_GATE_ERRORS=${BASH_REMATCH[1]}
    TASTE_GATE_WARNINGS=${BASH_REMATCH[2]}
    if (( TASTE_GATE_ERRORS > 0 )); then TASTE_GATE_STATUS="fail"
    elif (( TASTE_GATE_WARNINGS > 0 )); then TASTE_GATE_STATUS="warn"
    else TASTE_GATE_STATUS="pass"; fi
  elif (( rc != 0 )); then
    TASTE_GATE_STATUS="error"
  fi
}

release_lockdir() {
  local lock=$1
  if [[ -n $lock && -f "$lock/pid" && $(cat "$lock/pid" 2>/dev/null || true) == "$$" ]]; then
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null || true
  fi
}

old_lockdir() {
  local mtime
  mtime=$(stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1" 2>/dev/null) || return 1
  [[ $mtime =~ ^[0-9]+$ ]] && (( $(date +%s) - mtime > 5 ))
}

acquire_lockdir() {
  local lock=$1 timeout=$2 owner current reclaimed reaper=$1.reaping deadline=$((SECONDS + $2))
  local marker markers stop_at=${3:-0}
  if (( stop_at > 0 && stop_at < deadline )); then deadline=$stop_at; fi
  while :; do
    DEFER_SIGNAL=1
    if [[ -d $reaper ]] && old_lockdir "$reaper"; then
      # A slow live reaper keeps its PID-named marker even after the grace period.
      for marker in "$reaper"/*; do
        owner=${marker##*/}
        if [[ $owner =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$owner" 2>/dev/null; then rmdir "$marker" 2>/dev/null || true; fi
      done
      rmdir "$reaper" 2>/dev/null || true
    fi
    if [[ ! -d $reaper ]] && mkdir "$lock" 2>/dev/null; then
      if ! (set -C; printf '%s\n' "$$" > "$lock/pid"); then
        rmdir "$lock" 2>/dev/null || true
        finish_critical_section
        echo "[CODEX-WORKER] Cannot record lock owner: $lock" >&2
        return 1
      fi
      finish_critical_section
      return 0
    fi
    reclaimed=false
    owner=''
    if { IFS= read -r owner 2>/dev/null < "$lock/pid" &&
         [[ $owner =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$owner" 2>/dev/null; } ||
       { [[ ! -e $lock/pid ]] && old_lockdir "$lock"; }; then
      if mkdir "$reaper" 2>/dev/null && mkdir "$reaper/$$" 2>/dev/null; then
        markers=("$reaper"/*)
        if [[ ${#markers[@]} == 1 ]]; then
          if [[ -n $owner ]] && IFS= read -r current 2>/dev/null < "$lock/pid" && [[ $current == "$owner" ]]; then
            rm -f "$lock/pid"
            rmdir "$lock" 2>/dev/null && reclaimed=true
          elif [[ ! -e $lock/pid ]] && old_lockdir "$lock"; then
            rmdir "$lock" 2>/dev/null && reclaimed=true
          fi
        fi
        rmdir "$reaper/$$" "$reaper" 2>/dev/null || true
      fi
    fi
    finish_critical_section
    [[ $reclaimed == false ]] || continue
    if (( timeout == 0 || SECONDS >= deadline )); then
      echo "[CODEX-WORKER] Worker lock busy or unavailable: $lock" >&2
      return 1
    fi
    sleep 0.1
  done
}

upsert_roster() {
  [[ -n $ROSTER_FILE ]] || return 0
  local state=$1 summary=$2 reason=$3 duration=$4 dirty=$5 updated=$6
  local task key row input=/dev/null tmp="${ROSTER_FILE}.tmp.$$" rc=0 stop_at=0
  key=${META_FILE//[$'\t\r\n']/ }
  task=${key##*/}
  case "$task" in
    *-meta.json|*.meta.json) task=${task%?meta.json} ;;
  esac
  [[ $dirty != null ]] || dirty=-
  printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
    "${task:-${key##*/}}" "${ACTIVE_WORKTREE_BRANCH:--}" "$state" "$summary" "${reason:--}" "$duration" "$dirty" "$updated" "$key"

  mkdir -p "$(dirname "$ROSTER_FILE")" || return 1
  # Contention on the running update must not postpone Codex termination.
  if [[ $state == running ]]; then stop_at=$timeout_deadline; fi
  ROSTER_LOCK_DIR="${ROSTER_FILE}.lock"
  if ! acquire_lockdir "$ROSTER_LOCK_DIR" 10 "$stop_at"; then
    ROSTER_LOCK_DIR=""
    return 1
  fi
  DEFER_SIGNAL=1
  if [[ -L $ROSTER_FILE || ( -e $ROSTER_FILE && ! -f $ROSTER_FILE ) || -e $tmp || -L $tmp ]]; then
    rc=1
  else
    [[ ! -f $ROSTER_FILE ]] || input=$ROSTER_FILE
    # -v interprets backslash escapes. Preserve literal paths and row contents.
    if ! (set -C; ROSTER_ROW="$row" awk -v key="${key//\\/\\\\}" '
      BEGIN {
        FS="\t"
        print "task\tbranch\tstatus\tsummary_status\tfailure_reason\tduration_sec\tgit_dirty_after\tupdated_at\tmeta_file"
      }
      NR == 1 { next }
      $9 != key { print; next }
      !found { print ENVIRON["ROSTER_ROW"]; found=1 }
      END { if (!found) print ENVIRON["ROSTER_ROW"] }
    ' "$input" > "$tmp") || ! mv -f "$tmp" "$ROSTER_FILE"; then
      rm -f "$tmp"
      rc=1
    fi
  fi
  release_lockdir "$ROSTER_LOCK_DIR"
  ROSTER_LOCK_DIR=""
  finish_critical_section
  return "$rc"
}

classify_failure_reason() {
  case "$RUN_STATUS" in
    completed) FAILURE_REASON="" ;;
    completed_no_summary) FAILURE_REASON=none_summary ;;
    timed_out) FAILURE_REASON=timeout ;;
    interrupted) FAILURE_REASON=interrupted ;;
    failed)
      if (( WS_IDLE_TRIPPED )); then
        FAILURE_REASON=ws_idle_timeout
      elif (( ! CODEX_STARTED )); then
        if (( EXIT_CODE == 127 )); then FAILURE_REASON=codex_not_found
        else FAILURE_REASON=setup_error; fi
      elif grep -Eiq '(^|[^0-9])429([^0-9]|$)|rate[[:space:]_-]*limit|too many requests|quota exceeded|insufficient_quota' "$STDERR_TMP"; then
        FAILURE_REASON=rate_limited
      elif grep -Eiq 'daybreak|usage policy|safety filter|content_policy|policy violation|flagged by safety' "$STDERR_TMP"; then
        FAILURE_REASON=daybreak_blocked
      elif grep -Eiq '(^|[^0-9])401([^0-9]|$)|unauthorized|invalid[[:space:]_-]*api[[:space:]_-]*key|authentication failed|not logged in|token expired' "$STDERR_TMP"; then
        FAILURE_REASON=auth_error
      elif grep -Eiq 'bwrap|bubblewrap|landlock|seccomp|operation not permitted.*sandbox|sandbox.*failed' "$STDERR_TMP"; then
        FAILURE_REASON=sandbox_error
      elif grep -Eiq 'idle timeout waiting for websocket|stream disconnected|stream_idle_timeout' "$STDERR_TMP"; then
        FAILURE_REASON=ws_idle_timeout
      elif grep -Eiq 'econnrefused|econnreset|etimedout|connection refused|network error|tls handshake|502 bad gateway|503 service unavailable|504 gateway' "$STDERR_TMP"; then
        FAILURE_REASON=network_error
      else FAILURE_REASON=nonzero_exit; fi ;;
  esac
}

json_escape() {
  local s="$1" control escape
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\n'/\\n}"
  while [[ $s =~ [[:cntrl:]] ]]; do
    control=${BASH_REMATCH[0]}
    printf -v escape '\\u%04x' "'$control"
    s=${s//"$control"/"$escape"}
  done
  printf '%s' "$s"
}

write_meta() {
  # on_exit owns the final values shared with the roster.
  local end_epoch summary_present git_state_changed resume_json
  local git_fp_after='' git_head_after=''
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

  if [[ $SKIP_GIT_CHECK == 0 ]]; then
    git_dirty_after=$(git_dirty_count "$EXEC_WORK_DIR")
    git_head_after=$(git_head_oid "$EXEC_WORK_DIR")
    git_fp_after=$(git_state_fingerprint "$EXEC_WORK_DIR" "$git_head_after")
  fi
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

  (set -C; cat > "${META_FILE}.tmp.$$" <<EOF
{
  "status": "$(json_escape "$RUN_STATUS")",
  "exit_code": ${EXIT_CODE},
  "timeout_sec": ${TIMEOUT_SEC},
  "failure_reason": "$(json_escape "$FAILURE_REASON")",
  "launcher_pid": $$,
  "codex_pid": ${CODEX_RECEIPT_PID},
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
  "git_head_before": "${GIT_HEAD_BEFORE}",
  "git_head_after": "${git_head_after}",
  "git_dirty_after": ${git_dirty_after},
  "git_state_changed": ${git_state_changed},
  "taste_gate_status": "$(json_escape "$TASTE_GATE_STATUS")",
  "taste_gate_errors": ${TASTE_GATE_ERRORS},
  "taste_gate_warnings": ${TASTE_GATE_WARNINGS}
}
EOF
  ) && mv -f "${META_FILE}.tmp.$$" "$META_FILE"
}

on_exit() {
  local EXIT_CODE=$?
  local finished_at duration_sec summary_status git_dirty_after=null
  trap - EXIT
  trap '' INT TERM
  # The terminal roster lock also ends a critical section. Never replay the signal.
  PENDING_SIGNAL=0
  set +e
  release_lockdir "$ROSTER_LOCK_DIR"
  ROSTER_LOCK_DIR=""
  if (( TEE_PID > 0 )); then
    kill "$TEE_PID" 2>/dev/null || true
    wait "$TEE_PID" 2>/dev/null || true
  fi
  classify_failure_reason
  if [[ -n $STDERR_DIR ]]; then
    rm -f "$STDERR_FIFO" "$STDERR_TMP"
    rmdir "$STDERR_DIR"
  fi
  [[ -z $SPEC_STDIN_TMP ]] || rm -f "$SPEC_STDIN_TMP"
  if [[ $CODEX_STARTED == 0 && $EXIT_CODE != 0 ]]; then
    if [[ $WORKTREE_MODE == true ]] && in_worktree "$META_FILE"; then META_READY=0; fi
    if [[ $WORKTREE_CREATED == true ]]; then git -C "$SOURCE_WORK_DIR" worktree remove --force "$WORKTREE_DIR"; fi
    if [[ $BRANCH_CREATED == true ]]; then
      git -C "$SOURCE_WORK_DIR" branch -D -- "$WORKTREE_BRANCH" >&2
    fi
  fi
  if [[ $META_READY == 1 ]]; then
    if ! mkdir -p "$(dirname "$META_FILE")" || ! write_meta; then
      echo "[CODEX-WORKER] Cannot publish receipt: $META_FILE" >&2
      (( EXIT_CODE != 0 )) || EXIT_CODE=1
    elif ! upsert_roster "$RUN_STATUS" "$summary_status" "$FAILURE_REASON" "$duration_sec" "$git_dirty_after" "$finished_at"; then
      echo "[CODEX-WORKER] Warning: cannot update roster: $ROSTER_FILE" >&2
    fi
  fi
  release_lockdir "$WRITE_LOCK_DIR"
  release_lockdir "$SETUP_LOCK_DIR"
  exit "$EXIT_CODE"
}

terminate_codex_group() {
  local target i
  if (( CODEX_PID > 0 )); then
    target=$CODEX_PID
    [[ $CODEX_PGID_IS_PID == 0 ]] || target=-$CODEX_PID
    kill -TERM -- "$target" 2>/dev/null || kill -TERM "$CODEX_PID" 2>/dev/null || true
    for ((i=0; i<25; i++)); do
      kill -0 -- "$target" 2>/dev/null || kill -0 "$CODEX_PID" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 -- "$target" 2>/dev/null; then kill -KILL -- "$target" 2>/dev/null || true; fi
    if kill -0 "$CODEX_PID" 2>/dev/null; then kill -KILL "$CODEX_PID" 2>/dev/null || true; fi
  fi
}

on_signal() {
  local rc=$1
  if [[ $DEFER_SIGNAL == 1 ]]; then PENDING_SIGNAL=$rc; return 0; fi
  trap '' INT TERM
  RUN_STATUS=interrupted
  terminate_codex_group
  if (( CODEX_PID > 0 )); then wait "$CODEX_PID" 2>/dev/null || true; fi
  exit "$rc"
}

finish_critical_section() {
  DEFER_SIGNAL=0
  if (( PENDING_SIGNAL )); then on_signal "$PENDING_SIGNAL"; fi
}

trap on_exit EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

rm -f "$META_FILE"
META_READY=1
rm -f "$SUMMARY_FILE"
if CODEX_BIN=$(type -P codex); then CODEX_BIN=$(canonicalize_path "$CODEX_BIN")
elif [[ -n ${HOME:-} && -f "$HOME/.local/bin/codex" && -x "$HOME/.local/bin/codex" ]]; then CODEX_BIN=$(canonicalize_path "$HOME/.local/bin/codex")
elif [[ -n ${HOME:-} && -f "$HOME/.codex/packages/standalone/current/bin/codex" && -x "$HOME/.codex/packages/standalone/current/bin/codex" ]]; then CODEX_BIN=$(canonicalize_path "$HOME/.codex/packages/standalone/current/bin/codex")
else echo "[CODEX-WORKER] Could not locate codex executable" >&2; exit 127; fi

verify_base() {
  local expected actual
  [[ $BASE_REF_EXPLICIT == 1 ]] || return 0
  expected=$(git -C "$SOURCE_WORK_DIR" rev-parse --verify --end-of-options "${BASE_REF}^{commit}") || die "Invalid base ref: $BASE_REF"
  actual=$(git -C "$1" rev-parse --verify "${2}^{commit}") || die "Cannot resolve $2"
  [[ $actual == "$expected" ]] || die "$2 does not match explicit --base-ref $BASE_REF"
}

if [[ -n $GIT_COMMON_DIR ]]; then
  SETUP_LOCK_DIR="$GIT_COMMON_DIR/codex-worker-setup.lock"
  acquire_lockdir "$SETUP_LOCK_DIR" 20 || exit 2
fi
if [[ $WORKTREE_MODE == true ]]; then
  [[ ! $WORKTREE_DIR -ef $SOURCE_WORK_DIR ]] || die "Worktree is the source directory"
  if [[ -e "$WORKTREE_DIR" || -L "$WORKTREE_DIR" ]]; then
    [[ -d "$WORKTREE_DIR" && -f "$WORKTREE_DIR/.git" ]] || die "Expected a linked Git worktree: $WORKTREE_DIR"
    [[ $(git_dir_path "$WORKTREE_DIR" --git-common-dir) == "$GIT_COMMON_DIR" ]] || die "Worktree belongs to another repository: $WORKTREE_DIR"
    wt_admin=$(git_dir_path "$WORKTREE_DIR" --git-dir)
    backlink=$(cat "$wt_admin/gitdir") || die "Missing worktree registration: $WORKTREE_DIR"
    [[ $backlink == /* ]] || backlink="$wt_admin/$backlink"
    [[ $(canonicalize_path "$backlink") == "$WORKTREE_DIR/.git" && ! -L "$WORKTREE_DIR/.git" ]] || die "Worktree registration points elsewhere: $WORKTREE_DIR"
    ACTIVE_WORKTREE_BRANCH=$(git -C "$WORKTREE_DIR" branch --show-current) || die "Cannot resolve worktree branch"
    [[ -z $WORKTREE_BRANCH || $WORKTREE_BRANCH == "$ACTIVE_WORKTREE_BRANCH" ]] || die "Unexpected worktree branch: $ACTIVE_WORKTREE_BRANCH"
    verify_base "$WORKTREE_DIR" HEAD
  else
    [[ -n $WORKTREE_BRANCH ]] || die "--worktree-branch is required to create a worktree"
    [[ $(git -C "$SOURCE_WORK_DIR" check-ref-format --branch "$WORKTREE_BRANCH") == "$WORKTREE_BRANCH" ]] || die "Invalid branch: $WORKTREE_BRANCH"
    git -C "$SOURCE_WORK_DIR" rev-parse --verify 'HEAD^{commit}' >/dev/null || die "Worktree creation requires an initial commit"
    count=$(git_dirty_count "$SOURCE_WORK_DIR")
    if [[ $count != null && $count != 0 ]]; then
      echo "[CODEX-WORKER] Warning: $count uncommitted change(s) in source will be absent in the new worktree" >&2
    fi
    add_args=(worktree add)
    new_branch=false
    if git -C "$SOURCE_WORK_DIR" show-ref --verify --quiet "refs/heads/$WORKTREE_BRANCH"; then
      verify_base "$SOURCE_WORK_DIR" "refs/heads/$WORKTREE_BRANCH"
      add_args+=(-- "$WORKTREE_DIR" "$WORKTREE_BRANCH")
    elif [[ $? == 1 ]]; then
      add_args+=(-b "$WORKTREE_BRANCH" -- "$WORKTREE_DIR" "$BASE_REF")
      new_branch=true
    else die "Cannot check branch: $WORKTREE_BRANCH"; fi
    DEFER_SIGNAL=1
    if ! git -C "$SOURCE_WORK_DIR" "${add_args[@]}"; then
      # A failing post-checkout hook can leave both the registration and branch.
      if [[ -f "$WORKTREE_DIR/.git" && $(git_dir_path "$WORKTREE_DIR" --git-common-dir) == "$GIT_COMMON_DIR" ]]; then WORKTREE_CREATED=true; fi
      if [[ $new_branch == true ]] && git -C "$SOURCE_WORK_DIR" show-ref --verify --quiet "refs/heads/$WORKTREE_BRANCH"; then BRANCH_CREATED=true; fi
      finish_critical_section
      die "Cannot add worktree: $WORKTREE_DIR"
    fi
    BRANCH_CREATED=$new_branch
    WORKTREE_CREATED=true
    ACTIVE_WORKTREE_BRANCH=$WORKTREE_BRANCH
    finish_critical_section
  fi
  EXEC_WORK_DIR=$WORKTREE_DIR
  for path in "${OUTPUT_FILES[@]}"; do
    if in_worktree "$path" || [[ -L $path || $(canonicalize_path "$path") != "$path" ]]; then
      [[ $path != "$META_FILE" ]] || META_READY=0
      [[ $path != "$ROSTER_FILE" ]] || ROSTER_FILE=""
      die "Checkout changed output path: $path"
    fi
  done
  check_outputs "$WORKTREE_DIR"
fi
mkdir -p "$(dirname "$SUMMARY_FILE")" "$(dirname "$META_FILE")"
if [[ -n $GIT_COMMON_DIR ]]; then
  EXCLUDE_FILE="$GIT_COMMON_DIR/info/exclude"
  mkdir -p "$GIT_COMMON_DIR/info"
  if [[ ! -f $EXCLUDE_FILE ]] || ! tr -d '\r' < "$EXCLUDE_FILE" | grep -xF '.codex-tasks/' >/dev/null; then
    printf '\n# Antigravity codex-worker task artifacts\n.codex-tasks/\n' >> "$EXCLUDE_FILE"
  fi
  if [[ $SANDBOX != read-only ]]; then
    EXEC_GIT_DIR=$(git_dir_path "$EXEC_WORK_DIR" --git-dir) || die "Cannot resolve worktree git directory"
    WRITE_LOCK_DIR="$EXEC_GIT_DIR/codex-worker-write.lock"
    acquire_lockdir "$WRITE_LOCK_DIR" 0 || exit 2
  fi
  DEFER_SIGNAL=1
  release_lockdir "$SETUP_LOCK_DIR"
  SETUP_LOCK_DIR=""
  finish_critical_section
fi

if [[ $SKIP_GIT_CHECK == 0 ]]; then
  GIT_DIRTY_BEFORE=$(git_dirty_count "$EXEC_WORK_DIR")
  GIT_HEAD_BEFORE=$(git_head_oid "$EXEC_WORK_DIR")
  GIT_FP_BEFORE=$(git_state_fingerprint "$EXEC_WORK_DIR" "$GIT_HEAD_BEFORE")
fi
ARGS=("exec" "--cd" "$EXEC_WORK_DIR" "--sandbox" "$SANDBOX" "--color" "never")
if [[ "$RESUME_LAST" -eq 1 ]]; then
  ARGS+=("resume" "--last")
fi
ARGS+=("-c" 'approval_policy="never"')
if [[ "$SKIP_GIT_CHECK" -eq 1 ]]; then
  ARGS+=("--skip-git-repo-check")
fi
if [[ -n "$MODEL" ]]; then
  ARGS+=("--model" "$MODEL")
fi
if [[ -n "$REASONING_EFFORT" ]]; then
  ARGS+=("-c" "model_reasoning_effort=\"$REASONING_EFFORT\"")
fi
if [[ ${#RESOLVED_IMAGES[@]} -gt 0 ]]; then
  for img in "${RESOLVED_IMAGES[@]}"; do ARGS+=("--image" "$img"); done
fi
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

INPUT_SPEC_FILE="$SPEC_FILE"
NEED_STATUS_CONTRACT=0
if ! grep -Eiq 'STATUS:[[:space:]]*DONE' "$SPEC_FILE"; then
  NEED_STATUS_CONTRACT=1
fi

TASTE_RULE_FILE=""
if [[ "$SANDBOX" != "read-only" && "${CODEX_TASTE_RULES_DISABLE:-0}" != "1" ]]; then
  candidate_taste_rule="${CODEX_TASTE_RULE_FILE:-}"
  if [[ -n "$candidate_taste_rule" && -f "$candidate_taste_rule" && -r "$candidate_taste_rule" && -s "$candidate_taste_rule" ]] \
      && ! grep -Fq '<!-- code-taste-rules:start -->' "$SPEC_FILE"; then
    TASTE_RULE_FILE="$candidate_taste_rule"
  fi
fi

if (( NEED_STATUS_CONTRACT )) || [[ -n "$TASTE_RULE_FILE" ]]; then
  spec_tmpdir=${TMPDIR:-/tmp}
  spec_tmpdir=${spec_tmpdir%/}
  DEFER_SIGNAL=1
  SPEC_STDIN_TMP=$(mktemp "${spec_tmpdir:-/tmp}/codex-worker-spec.XXXXXX")
  finish_critical_section
  cat "$SPEC_FILE" > "$SPEC_STDIN_TMP"
  if [[ -n "$TASTE_RULE_FILE" ]]; then
    taste_excerpt=$(awk '
      /<!-- code-taste-rules:start -->/ { in_sec=1; found=1; next }
      /<!-- code-taste-rules:end -->/   { in_sec=0; next }
      in_sec { print }
      END { if (!found) exit 42 }
    ' "$TASTE_RULE_FILE" 2>/dev/null) || {
      if (( $? == 42 )); then
        taste_excerpt=$(cat "$TASTE_RULE_FILE")
      else
        taste_excerpt=""
      fi
    }
    if [[ -n "$taste_excerpt" ]]; then
      {
        printf '\n\n---\n[Systems Code Taste & Concurrency Gates (SSOT)]\n<!-- code-taste-rules:start -->\n'
        printf '%s\n' "$taste_excerpt"
        printf '<!-- code-taste-rules:end -->\n'
      } >> "$SPEC_STDIN_TMP"
      echo "[CODEX-WORKER] Note    : appended code-taste rules from $TASTE_RULE_FILE to stdin (spec unchanged)"
    fi
  fi
  if (( NEED_STATUS_CONTRACT )); then
    cat >> "$SPEC_STDIN_TMP" <<'EOF'


---
[Codex Worker Output Contract]
Begin your final response with a single status line: strictly `STATUS: DONE` or `STATUS: BLOCKED` (no leading prefix or ✓).
EOF
    echo "[CODEX-WORKER] Note    : appended STATUS: DONE | BLOCKED contract to stdin (spec unchanged)"
  fi
  INPUT_SPEC_FILE="$SPEC_STDIN_TMP"
fi

set +m
DEFER_SIGNAL=1
STDERR_DIR=$(mktemp -d "${TMPDIR:-/tmp}/codex-worker-stderr.XXXXXX")
STDERR_TMP="$STDERR_DIR/stderr"
STDERR_FIFO="$STDERR_TMP.fifo"
mkfifo "$STDERR_FIFO"
tee "$STDERR_TMP" < "$STDERR_FIFO" >&2 &
TEE_PID=$!
codex_command=("$CODEX_BIN" "${ARGS[@]}")
if command -v setsid >/dev/null 2>&1; then
  codex_command=(setsid "${codex_command[@]}")
  CODEX_PGID_IS_PID=1
elif command -v perl >/dev/null 2>&1; then
  codex_command=(perl -MPOSIX=setsid -e 'defined POSIX::setsid() or die $!; exec @ARGV' -- "${codex_command[@]}")
  CODEX_PGID_IS_PID=1
fi
# Keep the session leader as $! and open the FIFO even if the spec disappears.
(cd "$EXEC_WORK_DIR" && exec "${codex_command[@]}") 2> "$STDERR_FIFO" < "$INPUT_SPEC_FILE" &
CODEX_PID=$!
CODEX_RECEIPT_PID=$CODEX_PID
CODEX_STARTED=1
timeout_deadline=0
if (( ${#TIMEOUT_SEC} > 18 )); then
  # Saturate the deadline before signed arithmetic can wrap.
  timeout_deadline=9223372036854775807
elif [[ $TIMEOUT_SEC != 0 ]]; then
  timeout_deadline=$((SECONDS + TIMEOUT_SEC))
fi
finish_critical_section
if [[ -n $ROSTER_FILE ]]; then
  upsert_roster running - "" 0 "$GIT_DIRTY_BEFORE" "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" ||
    echo "[CODEX-WORKER] Warning: cannot update roster: $ROSTER_FILE" >&2
fi

rc=0
if (( timeout_deadline > 0 || WS_IDLE_LIMIT > 0 )); then
  last_ws_check=-1
  while kill -0 "$CODEX_PID" 2>/dev/null; do
    if (( timeout_deadline > 0 && SECONDS >= timeout_deadline )); then
      TIMED_OUT=1
      terminate_codex_group
      break
    fi
    if (( WS_IDLE_LIMIT > 0 && SECONDS > last_ws_check )) && [[ -s $STDERR_TMP ]]; then
      last_ws_check=$SECONDS
      ws_hits=$(grep -Eic '^(Reconnecting\.\.\.|ERROR:).*(idle timeout waiting for websocket|stream_idle_timeout)' "$STDERR_TMP" 2>/dev/null || true)
      if (( ws_hits >= WS_IDLE_LIMIT )); then
        WS_IDLE_TRIPPED=1
        echo "[CODEX-WORKER] Early-stop: detected $ws_hits WebSocket idle timeout reconnects (limit $WS_IDLE_LIMIT); preserving worktree for --resume-last --reasoning-effort medium" >&2
        terminate_codex_group
        break
      fi
    fi
    sleep 0.2
  done
fi
wait "$CODEX_PID" || rc=$?
CODEX_PID=0
if (( TEE_PID > 0 )); then
  wait "$TEE_PID" 2>/dev/null || true
  TEE_PID=0
fi
if (( TIMED_OUT )); then rc=124; RUN_STATUS=timed_out
elif (( WS_IDLE_TRIPPED )); then rc=124; RUN_STATUS=failed
elif (( rc )); then RUN_STATUS=failed
elif [[ -s "$SUMMARY_FILE" ]]; then RUN_STATUS=completed
else RUN_STATUS=completed_no_summary; fi
run_taste_gate
echo "[CODEX-WORKER] $RUN_STATUS (exit $rc). Receipt: $META_FILE"
exit "$rc"
