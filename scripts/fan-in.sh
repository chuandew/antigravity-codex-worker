#!/usr/bin/env bash
set -euo pipefail

WORK_DIR="$(pwd -P)"
WORKTREES=()
BASE_REF=""
PATCH_DIR=""
MODE=""

die() { echo "[CODEX-WORKER] $*" >&2; exit 2; }
fail() { echo "[CODEX-WORKER] $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: fan-in.sh --work-dir DIR --worktree DIR [--worktree DIR ...] [options]

  --work-dir DIR      Target repository root (default: current directory; aliases: --cwd, --workdir, --cd)
  --worktree DIR      Approved linked worktree (repeatable, required)
  --base-ref REF      Expected base commit (required for --check and --apply)
  --patch-dir DIR     Export directory (default: <work-dir>/.codex-tasks/fan-in)
  --check             Check ownership, base HEAD, non-empty changes and disjoint paths (default)
  --apply             Check, export binary patches and apply --3way to a clean target, then unstage
  --cleanup           Force-remove approved worktrees, prune and delete their ephemeral branches
  -h, --help          Show this help and exit
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --work-dir|--cwd|--workdir|--cd|--worktree|--base-ref|--patch-dir)
      [[ -n ${2:-} && $2 != --* ]] || die "Missing value for $1" ;;
  esac
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --work-dir|--cwd|--workdir|--cd) WORK_DIR="$2"; shift 2 ;;
    --worktree) WORKTREES+=("$2"); shift 2 ;;
    --base-ref) BASE_REF="$2"; shift 2 ;;
    --patch-dir) PATCH_DIR="$2"; shift 2 ;;
    --check|--apply|--cleanup)
      [[ -z $MODE || $MODE == "$1" ]] || die "$1 conflicts with $MODE"
      MODE="$1"; shift ;;
    *) echo "[CODEX-WORKER] Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
MODE=${MODE:---check}
(( ${#WORKTREES[@]} )) || die "--worktree is required"
[[ $MODE == --cleanup || -n $BASE_REF ]] || die "--base-ref is required for $MODE"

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

git_dir_path() {
  local result
  result=$(git -C "$1" rev-parse "$2") || return 1
  [[ $result == /* ]] || result="$1/$result"
  canonicalize_dir "$result"
}

# Resolve each checkout independently, even when invoked from a Git hook.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export GIT_OPTIONAL_LOCKS=0
WORK_DIR=$(canonicalize_dir "$WORK_DIR") || die "Invalid work directory"
root=$(git -C "$WORK_DIR" rev-parse --show-toplevel) || die "Expected a Git repository: $WORK_DIR"
[[ $root -ef $WORK_DIR ]] || die "Expected repository root: $WORK_DIR"
common=$(git_dir_path "$WORK_DIR" --git-common-dir) || die "Cannot resolve Git common directory"
admins=()
for i in "${!WORKTREES[@]}"; do
  wt=$(canonicalize_dir "${WORKTREES[i]}") || die "Invalid worktree: ${WORKTREES[i]}"
  [[ ! $wt -ef $WORK_DIR && $WORK_DIR != "$wt/"* ]] || die "Worktree contains the target: $wt"
  for ((j=0; j<i; j++)); do
    [[ ! $wt -ef ${WORKTREES[j]} ]] || die "Duplicate worktree: $wt"
  done
  [[ -f "$wt/.git" && ! -L "$wt/.git" ]] || die "Expected a linked Git worktree: $wt"
  [[ $(git_dir_path "$wt" --git-common-dir) == "$common" ]] || die "Worktree belongs to another repository: $wt"
  admin=$(git_dir_path "$wt" --git-dir) || die "Cannot resolve worktree git directory: $wt"
  backlink=$(cat "$admin/gitdir") || die "Missing worktree registration: $wt"
  [[ $backlink == /* ]] || backlink="$admin/$backlink"
  [[ $(canonicalize_path "$backlink") == "$wt/.git" ]] || die "Worktree registration points elsewhere: $wt"
  WORKTREES[i]=$wt
  admins+=("$admin")
done

if [[ $MODE == --cleanup ]]; then
  target=$(git -C "$WORK_DIR" branch --show-current) || die "Cannot resolve target branch"
  branches=()
  # Finish all safety checks before the first destructive operation.
  for wt in "${WORKTREES[@]}"; do
    br=$(git -C "$wt" branch --show-current) || die "Cannot resolve branch: $wt"
    [[ -z $br || ( $br != main && $br != master && $br != "$target" ) ]] ||
      die "Refusing to delete protected branch $br in $wt"
    branches+=("$br")
  done
  for wt in "${WORKTREES[@]}"; do
    git -C "$WORK_DIR" worktree remove --force "$wt" || fail "Cannot remove worktree: $wt"
  done
  git -C "$WORK_DIR" worktree prune || fail "Cannot prune worktrees"
  for br in "${branches[@]}"; do
    [[ -n $br ]] || continue
    git -C "$WORK_DIR" branch -D -- "$br" || fail "Cannot delete branch: $br"
  done
  echo "[CODEX-WORKER] Removed ${#WORKTREES[@]} worktree(s)"
  exit 0
fi

base_oid=$(git -C "$WORK_DIR" rev-parse --verify --end-of-options "${BASE_REF}^{commit}") ||
  die "Invalid base ref: $BASE_REF"
ignorecase=$(git -C "$WORK_DIR" config --bool --default false core.ignorecase) ||
  die "Cannot read core.ignorecase: $WORK_DIR"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/fan-in.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
scratch=$(canonicalize_dir "$scratch")

# Keep the original bytes for diagnostics. Sort shell-quoted keys so embedded
# tabs and newlines never delimit records, even with BSD sort.
paths=()
owners=()
record_path() {
  printf '%q\t%d\n' "$2" "${#paths[@]}"
  paths+=("$2")
  owners+=("$1")
}

check_paths() {
  local LC_ALL=C i wt head start entry path key index previous="" first=0 overlap=0
  local sort_key=1,1
  if [[ $ignorecase == true ]]; then
    shopt -s nocasematch
    sort_key=1,1f
  fi
  for i in "${!WORKTREES[@]}"; do
    wt=${WORKTREES[i]}
    head=$(git -C "$wt" rev-parse --verify 'HEAD^{commit}') || fail "Cannot resolve HEAD: $wt"
    [[ $head == "$base_oid" ]] || fail "HEAD $head does not match base $base_oid: $wt"
    git -C "$wt" status --porcelain -uall -z > "$scratch/status" || fail "Cannot inspect: $wt"
    start=${#paths[@]}
    while IFS= read -r -d '' entry; do
      record_path "$i" "${entry:3}"
      case "${entry:0:2}" in
        *R*|*C*)
          IFS= read -r -d '' path || fail "Incomplete rename or copy: $wt"
          record_path "$i" "$path" ;;
      esac
    done < "$scratch/status" >> "$scratch/keys"
    (( ${#paths[@]} > start )) || fail "Empty worktree: $wt"
  done
  LC_ALL=C sort -t $'\t' -k "$sort_key" "$scratch/keys" > "$scratch/sorted"
  while IFS=$'\t' read -r key index; do
    if [[ $key == "$previous" && ${owners[index]} != "${owners[first]}" ]]; then
      echo "[CODEX-WORKER] Overlap: ${paths[first]} (${WORKTREES[owners[first]]}) and ${paths[index]} (${WORKTREES[owners[index]]})" >&2
      overlap=1
    else
      previous=$key
      first=$index
    fi
  done < "$scratch/sorted"
  shopt -u nocasematch
  (( ! overlap )) || exit 1
}

check_paths
if [[ $MODE == --check ]]; then
  echo "[CODEX-WORKER] Checked ${#WORKTREES[@]} worktree(s), ${#paths[@]} paths"
  exit 0
fi

status=$(git -C "$WORK_DIR" status --porcelain -uall) || fail "Cannot inspect target: $WORK_DIR"
[[ -z $status ]] || fail "Dirty target: $WORK_DIR"

PATCH_DIR=$(canonicalize_path "${PATCH_DIR:-$WORK_DIR/.codex-tasks/fan-in}") || die "Invalid patch directory"
magic=literal
if [[ $ignorecase == true ]]; then
  shopt -s nocasematch
  magic=icase,literal
fi
for dir in "${WORKTREES[@]}" "$common"; do
  [[ $PATCH_DIR != "$dir" && $PATCH_DIR != "$dir/"* ]] || die "Unsafe patch directory inside $dir"
done
if [[ $PATCH_DIR == "$WORK_DIR" || $PATCH_DIR == "$WORK_DIR/"* ]]; then
  [[ $PATCH_DIR != "$WORK_DIR" ]] || die "Patch directory is the target root"
  tracked=$(git -C "$WORK_DIR" ls-files -- ":($magic)${PATCH_DIR#"$WORK_DIR/"}") ||
    die "Cannot check tracked paths: $PATCH_DIR"
  [[ -z $tracked ]] || die "Patch directory is tracked by Git: $PATCH_DIR"
fi
shopt -u nocasematch
mkdir -p "$PATCH_DIR" || die "Cannot create patch directory: $PATCH_DIR"

patches=()
for i in "${!WORKTREES[@]}"; do
  wt=${WORKTREES[i]}
  tmp_idx="$scratch/index"
  if [[ -f ${admins[i]}/index ]]; then cp "${admins[i]}/index" "$tmp_idx"; fi
  GIT_INDEX_FILE="$tmp_idx" git -C "$wt" add -A || fail "Cannot stage temporary index: $wt"
  patch="$PATCH_DIR/${scratch##*/}-$i.patch"
  (set -C
   GIT_INDEX_FILE="$tmp_idx" git -C "$wt" diff --cached --binary --no-ext-diff --no-textconv \
     --src-prefix=a/ --dst-prefix=b/ "$base_oid" > "$patch") || fail "Cannot export patch: $patch"
  rm -f "$tmp_idx"
  [[ -s $patch ]] || fail "Empty patch: $patch"
  patches+=("$patch")
done

# Preflight the whole sequence on a disposable target index. A late merge
# conflict should not strand earlier patches in the user's checkout.
GIT_INDEX_FILE="$scratch/target" git -C "$WORK_DIR" read-tree HEAD || fail "Cannot read target HEAD"
for patch in "${patches[@]}"; do
  GIT_INDEX_FILE="$scratch/target" git -C "$WORK_DIR" apply --cached --3way --quiet "$patch" ||
    fail "Cannot apply patch: $patch"
done
for patch in "${patches[@]}"; do
  git -C "$WORK_DIR" apply --3way "$patch" || fail "Cannot apply patch: $patch"
done
git -C "$WORK_DIR" reset -q || fail "Cannot unstage target: $WORK_DIR"
echo "[CODEX-WORKER] Applied ${#patches[@]} patches from $PATCH_DIR, ${#paths[@]} paths unstaged"
