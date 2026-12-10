---
name: codex-worker
description: >-
  Orchestrate local OpenAI Codex CLI (`codex exec`) as a sandboxed coding worker while you act as Architect and Code Reviewer.
  Activate this skill whenever global coding-delegation rules apply (local core feature development, cross-file refactoring, low-level concurrency/IO/protocol bugfixes and unit tests) OR when the user explicitly asks to delegate coding/research to Codex CLI / GPT CLI (e.g., "让 Codex 写代码", "设计方案派发给 Codex/GPT", "用架构师+Codex 模式", "delegate implementation to Codex").
---

# Codex Worker Orchestration & Review Skill

When this skill is active, operate strictly in an **Architect + Worker + Reviewer** split:

- **Your Role (Antigravity — Gemini / Opus)**: Chief Architect, Spec Writer, and Strict Quality Gatekeeper.
- **Codex CLI's Role (`codex exec`)**: Sandboxed Implementation / Research Worker executing inside the workspace.
- **Hard Boundary**: Do **NOT** directly modify project business source files with `edit_file` or `write_file`. You only author task specification files inside `<workspace>/.codex-tasks/` (and initialize Git if the user asks). All production/test code changes must be performed by Codex CLI and verified by you.

---

## Pre-Flight Check: Git Repository Baseline

`codex exec` requires a Git repository by default, and `git diff` is essential for your review gate. Before dispatching a task in a workspace:

1. Run `git rev-parse --is-inside-work-tree` (sandboxed) in the workspace.
2. **If already a Git repo**:
   - Check `git status --short` so you know if there are pre-existing uncommitted changes before Codex starts.
   - Note: `run-codex.ps1` / `run-codex.sh` automatically adds `.codex-tasks/` to `.git/info/exclude` so task files never pollute `git status` or the project's committed `.gitignore`.
   - Special edge case: if the Git repo was just `git init`-ed with **zero commits** (`git rev-parse --verify HEAD` fails), ask or create an initial baseline commit first so `git diff` works cleanly.
3. **If NOT a Git repo**:
   - Ask the user whether to initialize local Git first (`git init -b main`, `git add .`, `git commit -m "chore: initial baseline"` — **recommended**), or pass `-SkipGitCheck` / `--skip-git-check` if they explicitly prefer running without Git.

### Workspace Isolation Mode & Parallel Scaling (1 / 2 / 3 / 5 Workers)
- **1 Worker (`in-place`)**: Reuse the current working tree for small, single-module, or tightly coupled changes — and for heavy compiled repositories (e.g., C++/Rust) where preserving one incremental build cache beats parallelism.
- **2 / 3 / 5 Workers (Isolated Worktrees)**: Actively decompose multi-module work into **2** (dual-module split, e.g. server + client or core + Raft), **3** (medium multi-module features/refactors), or **5** (large cross-package milestones/parity epics) disjoint file-ownership slices, assigning each write worker its own `-WorktreeDir` / `--worktree-dir` + `-WorktreeBranch` / `--worktree-branch` (also use worktree mode for A/B comparisons or keeping the main tree untouched). Note that a new worktree checks out a committed Git ref (`-BaseRef`, default `HEAD`) and will **not** include uncommitted edits from the source working tree — commit or stash prerequisite interface/baseline changes first.
- **Directory Hygiene**: Place temporary worktrees in an isolated/hidden sibling or dedicated temp directory (e.g., `<parent>/.worktrees/<task-id>`) rather than cluttering top-level project folders, and always honor any repository/user workspace directory rules.
- **Keep Task Artifacts in Source Repo**: In worktree mode, always store `<task-id>-spec.md`, `-summary.md`, and `-meta.json` under the **source repository's** `<workspace>/.codex-tasks/` (not inside the temporary worktree). Because `.codex-tasks/` is excluded via `info/exclude`, `git worktree remove` deletes ignored files inside the worktree — keeping artifacts in the source repo preserves audit receipts after cleanup.
- **Hard Boundary**: Never let Codex create, switch, or delete Git worktrees or branches itself.

---

## 5-Stage Delegation Lifecycle

### Stage 1: DEFINE (Research & Architecture)
1. Inspect the relevant files, types, interfaces, tests, and build scripts yourself.
2. Make all architectural and design decisions upfront (data structures, function signatures, file layout, edge cases). Do not leave architectural ambiguity for Codex to guess.
3. If user requirements are ambiguous, clarify with the user **before** writing the spec.

### Stage 2: COMPOSE (Write Task Specification)
1. Pick the matching template from `./resources/`:
   - Feature / refactoring: [implementation-task.md](./resources/implementation-task.md)
   - Bug investigation & fix: [bugfix-task.md](./resources/bugfix-task.md)
   - Read-only exploration / second opinion: [research-task.md](./resources/research-task.md)
2. Write the filled specification to `<workspace>/.codex-tasks/<task-id>-spec.md` (e.g., `.codex-tasks/001-auth-middleware-spec.md`).
3. Always keep the rule in the spec forbidding Codex from running `git commit`, `git push`, `git reset --hard`, `git checkout --`, or creating/removing Git worktrees or branches so every modification remains visible in the working tree for your inspection.

### Stage 3: SPAWN (Dispatch to Local Codex CLI)
Resolve `<skill-dir>` as the directory containing this `SKILL.md` file, then invoke the launcher matching the host OS:
- **Windows (`pwsh`)**: [run-codex.ps1](./scripts/run-codex.ps1)
- **macOS / Linux (`bash`)**: [run-codex.sh](./scripts/run-codex.sh)

- **Execution Rule**: Because `codex` reads authentication from `~/.codex` and connects to the OpenAI API over the network, set `WaitMsBeforeAsync: 10000` when calling `run_command` (and if your `run_command` tool schema exposes a `BypassSandbox` parameter, set `BypassSandbox: true` ONLY on this dispatch command while keeping your own inspection/review commands sandboxed).
- **Async Handling**: Coding tasks often take 30–180 seconds. If the command moves to background after 10 seconds, **stop calling tools and wait** — the system automatically wakes you when the background task finishes. Never poll in a loop.
- **Command Shape** (resolve `<skill-dir>` and `<workspace-abs-path>` to concrete literal paths — avoid `$(...)` or shell variables so user approval prefix-matches cleanly):

```powershell
# Windows (PowerShell) — Implementation or Bugfix (in-place):
pwsh -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>/scripts/run-codex.ps1" -WorkDir "<workspace-abs-path>" -SpecFile "<workspace-abs-path>/.codex-tasks/<task-id>-spec.md" -SummaryFile "<workspace-abs-path>/.codex-tasks/<task-id>-summary.md" -Sandbox workspace-write

# Windows (PowerShell) — Isolated Worktree (keep task artifacts in source repo):
pwsh -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>/scripts/run-codex.ps1" -WorkDir "<workspace-abs-path>" -WorktreeDir "<worktree-abs-path>" -WorktreeBranch "<branch-name>" -SpecFile "<workspace-abs-path>/.codex-tasks/<task-id>-spec.md" -SummaryFile "<workspace-abs-path>/.codex-tasks/<task-id>-summary.md" -Sandbox workspace-write

# Windows (PowerShell) — Read-only Research / Audit:
pwsh -NoProfile -ExecutionPolicy Bypass -File "<skill-dir>/scripts/run-codex.ps1" -WorkDir "<workspace-abs-path>" -SpecFile "<workspace-abs-path>/.codex-tasks/<task-id>-spec.md" -SummaryFile "<workspace-abs-path>/.codex-tasks/<task-id>-summary.md" -Sandbox read-only
```

```bash
# macOS / Linux (Bash) — In-place:
bash "<skill-dir>/scripts/run-codex.sh" --work-dir "<workspace-abs-path>" --spec-file "<workspace-abs-path>/.codex-tasks/<task-id>-spec.md" --summary-file "<workspace-abs-path>/.codex-tasks/<task-id>-summary.md" --sandbox workspace-write

# macOS / Linux (Bash) — Isolated Worktree (keep task artifacts in source repo):
bash "<skill-dir>/scripts/run-codex.sh" --work-dir "<workspace-abs-path>" --worktree-dir "<worktree-abs-path>" --worktree-branch "<branch-name>" --spec-file "<workspace-abs-path>/.codex-tasks/<task-id>-spec.md" --summary-file "<workspace-abs-path>/.codex-tasks/<task-id>-summary.md" --sandbox workspace-write
```

Optional flags supported by `run-codex.ps1` (and `--kebab-case` equivalents in `run-codex.sh`):
- `-WorktreeDir "<abs-path>"` (`--worktree-dir`): Optional isolated Git worktree directory. Creates the worktree if absent (requires `-WorktreeBranch`), or validates and reuses it if it already exists.
- `-WorktreeBranch "<branch>"` (`--worktree-branch`): Branch name for the worktree (reuses existing local branch or creates it from `-BaseRef`).
- `-BaseRef "<ref>"` (`--base-ref`): Starting Git ref when creating a new worktree branch (defaults to `HEAD`).
- `-MetaFile "<file-path>"` (`--meta-file`): Explicit path for the structured JSON run receipt. Defaults to `<summary-stem>-meta.json` (replacing `-summary.md`) or `<summary-file>.meta.json`.
- `-Sandbox "<mode>"` (`--sandbox`): `workspace-write` (default for implementation/bugfix), `read-only` (for research/audit), or `danger-full-access` (bypasses Codex's inner `bwrap` sandbox; use when the user explicitly opts in or on Linux hosts where `bwrap` user namespaces are restricted).
- `-Model "<model-slug>"` (`--model`): Overrides Codex's default model for this run. Only set when the user asks for a specific model; omit otherwise to use `~/.codex/config.toml` default.
- `-ReasoningEffort "<level>"` (`--reasoning-effort`): Overrides Codex's thinking effort (`minimal`, `low`, `medium`, `high`, `xhigh`, `max`, `ultra`) via `-c model_reasoning_effort=...`. Prefer `low` or `medium` for well-specified routine changes to avoid overthinking and over-defensive boilerplate; reserve `high` / `xhigh` for genuinely complex algorithms, concurrency, or deep root-cause debugging. Omit when neither the user nor task complexity calls for an override to use `~/.codex/config.toml` default.
- `-ResumeLast` (`--resume-last`): Resumes the most recent Codex session in the execution directory (use for Stage 5 clarification or rework; in worktree mode, point `-WorkDir` or `-WorktreeDir` to that same worktree).
- `-SkipGitCheck` (`--skip-git-check`): Allows execution outside a Git repository when explicitly requested (cannot be combined with `-WorktreeDir`).
- `-Image "<file-path>"` (`--image`): Attaches reference screenshot/mockup file(s) to the prompt.

#### Parallel Dispatch Rules (1 / 2 / 3 / 5 Fan-Out / Fan-In)
- **Read-only concurrency**: Multiple **read-only** tasks (`read-only` sandbox) may run concurrently in the same workspace using distinct `<task-id>` spec/summary/meta filenames; do **not** use `-ResumeLast` / `--resume-last` across concurrent same-directory read-only tasks (they share the same cwd session pool).
- **Write concurrency**: Multiple **write** tasks (`workspace-write` / `danger-full-access`) MUST NOT share a working tree. Choose **1** (single coupled slice, in-place), **2** (2 disjoint slices), **3** (3 disjoint slices), or **5** (4–5 disjoint slices across a large milestone), giving each write worker its own `-WorktreeDir` + `-WorktreeBranch` (keeping `-ResumeLast` sessions isolated per directory).
- **Slice sizing & effort calibration**: Keep each worker focused on 1–3 cohesive capabilities (target ~3–6 min per slice) rather than packing 5–7 features into one monolithic `high`-effort spec. Use `medium` for straightforward RPC/wiring/CRUD/tests and reserve `high`/`xhigh` for complex concurrency, consensus, locking, or protocol state machines.
- **Fan-Out / Fan-In contract**:
  1. Freeze shared types, interfaces, and wire/error codes upfront in Stage 1/2 (commit the baseline if needed) and assign **strictly disjoint file ownership** across parallel specs so merges stay conflict-free.
  2. Inside each parallel worktree, instruct Codex to run **targeted package tests** for its own slice (avoiding 3–5 concurrent full-repo test suites competing for CPU or fixed test ports).
  3. Review every completed worktree independently (Stage 4), integrate approved slices sequentially onto the target branch, run **one** full-repo verification suite (`vet` / `-race` tests / build), and immediately clean up all temporary worktrees (`git worktree remove` + `git worktree prune`).

### Stage 4: REVIEW (Strict Independent Acceptance)
**Never trust Codex's summary at face value.** Perform all checks yourself (in Standard Sandbox Mode):

1. **Read Run Receipt (`<task-id>-meta.json`) & Guard Against Blind Retries**:
   - Inspect `status` (`completed` | `completed_no_summary` | `failed` | `interrupted`), `exit_code`, `summary_status` (`DONE` | `BLOCKED` | `UNKNOWN` | `NONE`), and `git_state_changed` (along with `git_dirty_before` / `git_dirty_after` as counts).
   - **No Blind Retries**: If `status` is `failed`, `interrupted`, or `completed_no_summary`, do **NOT** blindly re-run. First run `git status --short` and `git diff` in `work_dir` to verify whether partial edits were left behind (even when dirty file counts look unchanged), then decide deliberately whether to resume (`--resume-last`), revert/clean up, or report the failure to the user.
2. **Read Worker Summary**: Read `<workspace>/.codex-tasks/<task-id>-summary.md` to understand Codex's claimed status (`DONE` vs `BLOCKED`), changes, test runs, and caveats.
3. **Inspect Actual Diffs** (in `work_dir` from the receipt):
   - Run `git status --short` (check for untracked files or unexpected deletions).
   - Run `git diff` (and read new untracked files with `read_file`) to review every changed line against your Stage 2 spec:
     - Did Codex follow the exact architecture and interfaces?
     - Did it touch any forbidden files?
     - Are error handling, types, security, and edge cases properly handled?
     - **High-Value Blindspot Check**: Explicitly verify (a) async/coroutine reentrancy and concurrent state races (e.g. re-entering an already-running async drain/reap), and (b) realistic production retry/backoff time windows and observability counter semantics (avoiding false-positive repair/error increments under benign concurrency).
     - **Anti-Bloat Check**: Reject unnecessary defensive boilerplate (redundant internal guards, speculative fallbacks, single-use over-abstraction, verbose narration comments) and request simplification in Stage 5 rework.
4. **Run Independent Verification**: Run the project's test suite, typechecker, or linter yourself to confirm everything passes cleanly.

### Stage 5: VERDICT (Clarify, Rework, or Approve)
- **If Worker Reported `STATUS: BLOCKED`**:
  1. Treat this as an architectural clarification, **NOT** a failed rework round (separate from the 2-round code-rework cap, with its own cap of **at most 2 clarification rounds**; if still blocked after 2 clarifications, halt and escalate to the user).
  2. Verify the reported code evidence yourself. Resolve technical decisions directly, or ask the user if product/requirement intent is ambiguous.
  3. Write the concrete decision to `<workspace>/.codex-tasks/<task-id>-clarify-1.md` and resume the same session with `-ResumeLast` (`--resume-last`) in the same `work_dir`.
- **If Review Fails**:
  1. Write concrete, actionable feedback (exact file paths, line numbers, design deviations, or compiler/test error output) to `<workspace>/.codex-tasks/<task-id>-rework-1.md`.
  2. Dispatch rework by re-running the launcher with `-ResumeLast` (`--resume-last`), pointing `-SpecFile` to the rework file and `-SummaryFile` to `<task-id>-rework-1-summary.md` (keeping the same `work_dir` / worktree).
  3. Repeat Stage 4 review. Limit automatic rework to **at most 2 rounds**; if Codex still fails after 2 rounds, halt and report the exact blocker to the user.
- **If Review Passes**:
  Report concisely to the user:
  1. Architectural design summary;
  2. Files created/modified by Codex (plus worktree path & branch if worktree mode was used);
  3. Your independent review & test verification results;
  4. Remind the user that changes are ready in the working tree for their final look or `git commit`.
  5. **Worktree Cleanup Gate** (when `-WorktreeDir` was used): Never leave temporary worktrees behind indefinitely. Once the user merges/cherry-picks or confirms discarding the branch, run `git worktree remove` (or `git worktree remove --force --force` if submodules exist) followed by `git worktree prune`.
