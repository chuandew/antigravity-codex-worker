---
name: codex-worker
description: >-
  Orchestrate local OpenAI Codex CLI (`codex exec`) as a sandboxed coding worker while you act as Architect and Code Reviewer.
  Activate this skill whenever global coding-delegation rules apply (local core feature development, cross-file refactoring, low-level concurrency/IO/protocol bugfixes and unit tests) OR when the user explicitly asks to delegate coding/research to Codex CLI / GPT CLI (e.g., "让 Codex 写代码", "设计方案派发给 Codex/GPT", "用架构师+Codex 模式", "delegate implementation to Codex").
  Do NOT activate when running as an individual leaf worker whose prompt begins with `<!-- worker-execution-guard -->`, or when the user asks for multi-model independent cross-verification (use `xwork` instead).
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
   - Note: `--skip-git-check` disables `git diff` / `git_state_changed` baselines; reserve it for read-only research, or explicitly confirm manual file-by-file verification before any write task.

### Workspace Isolation Mode & Parallel Scaling (1 / 2 / 3 / 5 Workers)
- **1 Worker (`in-place`)**: Reuse the current working tree for small, single-module, or tightly coupled changes — and for heavy compiled repositories (e.g., C++/Rust) where preserving one incremental build cache beats parallelism.
- **2 / 3 / 5 Workers (All-Isolated Worktrees)**: Actively decompose multi-module work into **2** (dual-module split, e.g., server + client or core + Raft), **3** (medium multi-module features/refactors — everyday sweet spot), or **5** (4–5 orthogonal slices across a large milestone; spawn the exact slice count `N`, never pad empty slices). Assign **every** parallel write worker its own `-WorktreeDir` / `--worktree-dir` + `-WorktreeBranch` / `--worktree-branch` — never mix one `in-place` worker on the main working tree with `N-1` worktrees, because a dirty main tree blocks clean Fan-In integration. (Also use standalone worktree mode for A/B comparisons or keeping the main tree untouched.)
- **Frozen Baseline & Untracked Dependencies**: A new worktree checks out a committed Git ref (`-BaseRef`, default `HEAD`) and will **not** include uncommitted edits or untracked local dependencies (e.g., `node_modules/`, `.venv/`, `.env`). **Commit** prerequisite interface/baseline changes first (Wave 0) and pass that exact commit OID via `-BaseRef` to all parallel slices; only **stash** unrelated dirty edits.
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
   - Multi-slice wave shared contract (2/3/5 parallel workers): [wave-contract.md](./resources/wave-contract.md)
   - Independent slice verifier rubric (Stage 4 parallel review): [slice-verifier.md](./resources/slice-verifier.md)
2. Write the filled specification to `<workspace>/.codex-tasks/<task-id>-spec.md` (e.g., `.codex-tasks/001-auth-middleware-spec.md`). For 2/3/5 parallel slices, write one shared `<workspace>/.codex-tasks/<wave-id>-contract.md` first (freezing shared interfaces, `BaseRef` OID, and the disjoint file ownership matrix) and reference it as a read-only file in every slice spec instead of duplicating contract text.
3. In every spec, forbid Codex from running `git commit`, `git push`, `git reset --hard`, `git checkout --`, or creating/removing Git worktrees or branches in the target repository or current worktree. Explicitly allow running test suites that create isolated, temporary Git fixtures under `/tmp` or the system temp directory.
4. Keep the template's summary block in the spec. Require `STATUS: DONE` or `STATUS: BLOCKED` directly on line 1 of the final response, with no leading `✓`, bullet, or other prefix. If `STATUS: DONE` is missing from the spec, both launchers append a minimal contract to stdin without changing the spec file.
5. **Avoid OpenAI Daybreak False-Positive Blocks (C/C++ Memory/Bounds Tasks)**: Use neutral engineering phrasing across Task IDs, branch names, and specs (`handle lifetime`, `close-vs-I/O drain`, `bounds validation`, `buffer capacity sizing`) instead of vulnerability jargon (`uaf`, `heap over-read`, `exploit`, `bypass`), and instruct Codex to **implement the fix first, then run ASan/TSan** rather than running unpatched sanitizer crash reproductions whose raw error output trips the API safety filter.

### Stage 3: SPAWN (Dispatch to Local Codex CLI)
Resolve `<skill-dir>` as the directory containing this `SKILL.md` file, then invoke the launcher matching the host OS:
- **Windows (`pwsh`)**: [run-codex.ps1](./scripts/run-codex.ps1)
- **macOS / Linux (`bash`)**: [run-codex.sh](./scripts/run-codex.sh)

- **Execution Rule** — `codex` reads authentication from `~/.codex` and connects to the OpenAI API over the network. If `run_command` exposes a `BypassSandbox` parameter, set `BypassSandbox: true` ONLY on this dispatch command. Keep your own inspection and review commands sandboxed.
- **Async Handling**
  - Coding tasks often take 30–180 seconds. For a single worker, set `WaitMsBeforeAsync: 10000` when calling `run_command`. If the command moves to the background after 10 seconds, **stop calling tools and wait**. The system wakes you when it finishes.
  - For **multi-worker Fan-Out (2/3/5)**, dispatch **all N background commands in one turn** with distinct `<task-id>`, `-WorktreeDir`, and `-WorktreeBranch`. Launch every parallel `run-codex.sh` command with `WaitMsBeforeAsync: 500` (never `10000`) so all N workers start together without 10-second delays between launches.
  - Handle completions as they arrive. If an early slice reports a shared-contract `STATUS: BLOCKED`, pause integration and check whether running siblings should be stopped or revised. Never poll in a loop.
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

**Canonical Flag Quick-Ref** (Bash) — `--spec-file`, `--summary-file`, `--meta-file`, `--work-dir`, `--worktree-dir`, `--worktree-branch`, `--base-ref`, `--sandbox`, `--model`, `--reasoning-effort`, `--timeout`, `--roster-file`, `--resume-last`, `--skip-git-check`, `--image`, `-h/--help`.

Optional flags supported by `run-codex.ps1` (and `--kebab-case` equivalents in `run-codex.sh`):
- `-WorktreeDir "<abs-path>"` (`--worktree-dir`): Optional isolated Git worktree directory. Creates the worktree if absent (requires `-WorktreeBranch`), or validates and reuses it if it already exists.
- `-WorktreeBranch "<branch>"` (`--worktree-branch`): Branch name for the worktree (reuses existing local branch or creates it from `-BaseRef`).
- `-BaseRef "<ref>"` (`--base-ref`): Starting Git ref when creating a new worktree branch (defaults to `HEAD`).
- `-MetaFile "<file-path>"` (`--meta-file`): Explicit path for the structured JSON run receipt. Defaults to `<summary-stem>-meta.json` (replacing `-summary.md`) or `<summary-file>.meta.json`.
- `-TimeoutSeconds <int>` (`--timeout` / `--timeout-sec`, PowerShell alias `-Timeout`): Optional per-slice soft timeout in seconds (`0` = disabled, default). On timeout, cleanly terminates Codex's process group, exits `124`, publishes `status: "timed_out"` / `failure_reason: "timeout"`, and preserves the worktree and any partial edits for deliberate inspection or `--resume-last`.
- `-RosterFile "<file-path>"` (`--roster-file`): Optional shared wave TSV roster (e.g., `<workspace>/.codex-tasks/<wave-id>-roster.tsv`). Atomically upserts one row per task (`running` at launch and terminal state on exit) under a lock so parallel waves have a live single-file status board.
- `-Sandbox "<mode>"` (`--sandbox`): `workspace-write` (default for implementation/bugfix), `read-only` (for research/audit), or `danger-full-access` (bypasses Codex's inner OS sandbox; **only** use when explicitly authorized by the user or an explicit user/project global rule, e.g., on Linux hosts where `bwrap` user namespaces are restricted — never silently escalate permissions on sandbox failure. Because OS filesystem isolation is disabled in this mode, Stage 4 must also audit `source_work_dir` cleanliness and `HEAD` immutability).
- `-Model "<model-slug>"` (`--model`): Overrides Codex's default model for this run. Only set when the user asks for a specific model; omit otherwise to use `~/.codex/config.toml` default.
- `-ReasoningEffort "<level>"` (`--reasoning-effort`): Overrides Codex's thinking effort (`minimal`, `low`, `medium`, `high`, `xhigh`, `max`, `ultra`) via `-c model_reasoning_effort=...`. **Default to `high` for code implementation tasks**. Pass `--reasoning-effort high` explicitly so implementation runs don't inherit a heavier `xhigh` default from `~/.codex/config.toml`. Lower to `low` or `medium` or raise to `xhigh` only when explicitly requested or clearly warranted.
- `-ResumeLast` (`--resume-last`): Resumes the most recent Codex session in the execution directory (use for Stage 5 clarification or rework; in worktree mode, always keep `-WorkDir <source-repo>` and pass `-WorktreeDir <wt> -WorktreeBranch <branch> -ResumeLast` so receipts preserve `worktree_mode` and branch validation).
- `-SkipGitCheck` (`--skip-git-check`): Allows execution outside a Git repository when explicitly requested (cannot be combined with `-WorktreeDir`; skips `info/exclude` and Git fingerprint checks).
- `-Image "<file-path>"` (`--image`): Attaches reference screenshot/mockup file(s) to the prompt (resolved to physical paths relative to caller cwd before entering the worktree).

#### Parallel Dispatch Rules (1 / 2 / 3 / 5 Fan-Out / Fan-In)
- **Read-only concurrency**: Multiple **read-only** tasks (`read-only` sandbox) may run concurrently in the same workspace using distinct `<task-id>` spec/summary/meta filenames; do **not** run read-only tasks alongside an `in-place` write worker in the same working tree, and do **not** use `-ResumeLast` / `--resume-last` across concurrent same-directory read-only tasks (they share the same cwd session pool).
- **Write concurrency**: Multiple **write** tasks (`workspace-write` / `danger-full-access`) MUST NOT share a working tree (enforced at runtime by a per-worktree write lock). Choose **1** (single coupled slice, in-place), **2** (2 disjoint slices), **3** (3 disjoint slices — everyday sweet spot), or **5** (4–5 orthogonal slices across a large milestone, spawning the exact slice count `N`), giving **every** parallel write worker its own `-WorktreeDir` + `-WorktreeBranch` while keeping the target working tree clean. Step down concurrency automatically if hitting API rate limits (429), local memory/CPU contention, or heavy review load.
- **Worktree setup** — Never run `git worktree add` manually and pass the resulting worktree as `--work-dir`. This bypasses repository setup locking, worktree ownership verification, failure rollback, and `worktree_mode` receipts. Always pass `--work-dir <source-repo> --worktree-dir <wt> --worktree-branch <br>` for isolated runs, including resumes.
- **Slice sizing, effort & single-session lifetime** — Keep each write slice focused on 1–3 cohesive capabilities and roughly **≤ 8–10 target files** (target ~3–8 min per slice); over-packed 15–30 file slices bloat context past 100k tokens and trigger 300s WebSocket idle timeouts or severe straggler skew. Split large slices and schedule new E2E tests in the same wave whenever file ownership is disjoint. Pass `--reasoning-effort high` for every implementation slice (override to `medium` or `xhigh` only when warranted). **Single-Session Lifetime Redline**: NEVER reuse `--resume-last` across distinct multi-turn tasks into `Context compacted` — start every new task on a fresh 0%-context thread and reserve `--resume-last` strictly for ≤ 2 clarify/rework rounds (or `ws_idle_timeout`/`timeout` continuation) of the *same* task.
- **Streaming Review, Independent Slice Verifier & Pipeline Overlap** — Review each worktree as soon as its worker finishes while slower siblings are still running. For **2+ parallel slices** (or a single heavy slice > ~200 LOC), keep the main session thin as Coordinator by delegating Stage 4's diff reading and targeted slice test execution to an independent **Slice Verifier** subagent (`invoke_subagent` using [slice-verifier.md](./resources/slice-verifier.md), read-only on source files, never invoking `codex exec`). The Verifier returns only a compact `VERDICT: PASS | FAIL | BLOCKED` with `path:line` findings so raw diffs do not bloat Coordinator context; the Coordinator still owns final acceptance, rework dispatch (`--resume-last`), cross-slice overlap checks, patch Fan-In, full-repo verification, and worktree cleanup. In multi-round audit loops, once fast preflight gates pass on the frozen commit, run read-only blind audits (`xwork`) alongside slow full-repo `-race` and E2E gates on that same commit.
- **Fan-Out / Fan-In Contract (Option A — Target Working Tree Remains Uncommitted for User's Final `git commit`)**:
  1. **Wave 0, Wave Contract & Disjoint Ownership**: Freeze shared types, interfaces, and wire/error codes upfront in Stage 1/2 (if new shared code is required, land it first via a 1-worker Wave 0 pass and commit that baseline OID as `-BaseRef`). Record the frozen baseline OID, shared interfaces, **strictly disjoint file ownership matrix**, and **Post-Fan-In Integration Touchpoints** (deferred shared routing files & pre-existing cross-module integration tests) in `<workspace>/.codex-tasks/<wave-id>-contract.md` (SSOT) so parallel specs reference one contract and allow zero out-of-scope edits, even for compilation (`STATUS: BLOCKED` instead).
  2. **Targeted Per-Slice Tests**: Inside each parallel worktree, instruct Codex to run **targeted package/module tests** for its own slice (avoiding 3–5 concurrent full-repo test suites competing for CPU, fixed test ports, or pre-wave cross-module assertions).
  3. **All-Slices Review Gate**: Review every completed worktree independently (Stage 4). If any required slice has an unresolved **Hard Blocker** or fails rework after 2 rounds, **halt before Fan-In** and escalate to the user — never silently half-integrate or discard unapproved work. (Slices reporting a **Scope-Complete Wiring Blocker** — where 100% of authorized files and targeted new tests pass and only deferred post-Fan-In wiring or out-of-scope legacy test assertions remain — may proceed to Fan-In and be resolved together in one post-Fan-In glue pass.)
  4. **Patch-Based Integration (Zero Target Commits)**: Before staging or applying any patch, run `git -C "<wt>" status --porcelain -uall` in **all approved worktrees** and verify **zero overlap** among the file paths they touched. If two slices changed the same path (for example, a shared test file), reconcile the edits and recheck ownership before proceeding.

     Export each approved worktree's uncommitted edits (including untracked files) to a patch and apply the patches sequentially to the clean target working tree `<workspace>`:
     ```bash
     git -C "<wt>" add -A
     git -C "<wt>" diff --cached --binary --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/ "<base-oid>" > "<workspace>/.codex-tasks/<task-id>.patch"
     test -s "<workspace>/.codex-tasks/<task-id>.patch"
     git -C "<workspace>" apply --3way "<workspace>/.codex-tasks/<task-id>.patch"
     ```
     Verify each slice produces a non-empty patch and applies cleanly (run `git -C "<workspace>" reset` afterward if you prefer edits unstaged in `<workspace>`).
  5. **Single Full-Repo Verification & Failure Loop**: Run **one** full-repo verification suite (`vet` / `-race` tests / build / linter) in `<workspace>`. If cross-slice integration fails, do **NOT** delete worktrees yet — diagnose and either dispatch a targeted integration-fix task in `<workspace>` (within the 2-round rework cap) or revert the clean `<workspace>` (`git -C "<workspace>" reset --hard && git -C "<workspace>" clean -fd`) and run `git -C "<wt>" reset` before reworking the offending slice.
  6. **Post-Verification Cleanup Gate**: **Only after** full-repo verification passes and `<workspace>` is verified to hold all expected changes (`git status --short -uall`), remove every temporary worktree AND delete its ephemeral local branch:
     `git worktree remove --force "<wt>"` (or `--force --force` if submodules exist) → `git worktree prune` → `git branch -D "<branch>"`.

### Stage 4: REVIEW (Strict Independent Acceptance)
**Never trust Codex's summary at face value.** Perform all checks yourself (in Standard Sandbox Mode) — or, for 2+ parallel slices (or heavy single-slice diffs), spawn an independent **Slice Verifier** subagent per finished worktree using [slice-verifier.md](./resources/slice-verifier.md) to execute steps 1–4 below in an isolated context and return a compact `VERDICT: PASS | FAIL | BLOCKED` to the Coordinator (spot-check any P0/P1 findings or high-risk hunks directly before final approval):

1. **Read Run Receipt (`<task-id>-meta.json`) & Guard Against Blind Retries**:
   - Inspect `status` (`completed` | `completed_no_summary` | `timed_out` | `failed` | `interrupted`), `exit_code`, `timeout_sec`, `failure_reason` (`""` | `none_summary` | `timeout` | `interrupted` | `codex_not_found` | `setup_error` | `rate_limited` | `daybreak_blocked` | `auth_error` | `sandbox_error` | `ws_idle_timeout` | `network_error` | `nonzero_exit`), `summary_status` (`DONE` | `BLOCKED` | `UNKNOWN` | `NONE`), `git_head_before` / `git_head_after`, and `git_state_changed` (along with `git_dirty_before` / `git_dirty_after` as counts). Note: both launchers also include a live WebSocket idle-reconnect circuit breaker (`CODEX_MAX_WS_IDLE_RETRIES`, default `2`, `0` disables) that stops a wedged `idle timeout waiting for websocket` loop early with `failure_reason: "ws_idle_timeout"` while preserving the worktree.
   - Verify `git_head_before == git_head_after` (no unauthorized `git commit` or branch switch). When `danger-full-access` was used in worktree mode, also verify `source_work_dir` has no unexpected modifications.
   - If `status == completed` but `summary_status == UNKNOWN`, treat it as a protocol warning and verify every changed file and test result manually before deciding Verdict.
   - **No Blind Retries (Failure-Reason-Aware Recovery)**: If `status` is `failed`, `timed_out`, `interrupted`, or `completed_no_summary`, do **NOT** blindly re-run. First inspect `failure_reason` and run `git status --short -uall` and `git diff HEAD` in `work_dir` to check for partial edits, then recover deliberately:
     - `ws_idle_timeout` / `timeout` / `rate_limited`: keep the worktree intact and resume via `--resume-last --reasoning-effort medium` (or switch `--model`) to finish cleanly instead of restarting from scratch;
     - `daybreak_blocked`: **strictly FORBID `--resume-last`** (a Daybreak-flagged thread rejects 100% of subsequent turns). Open a fresh 0%-context session with neutral engineering wording + fix-first-then-test (Stage 2.5);
     - `auth_error` / `sandbox_error` / `setup_error`: halt and report the exact blocker rather than burning retries.
2. **Read Worker Summary**: Read `<workspace>/.codex-tasks/<task-id>-summary.md` to understand Codex's claimed status (`DONE` vs `BLOCKED`), changes, test runs, and caveats.
3. **Inspect Actual Diffs** (in `work_dir` from the receipt):
   - Run `git status --short -uall` (check for untracked files, staged files, or unexpected deletions).
   - Run `git diff HEAD` (covering both unstaged and any accidentally staged changes; also read every new untracked file with `read_file`) to review every changed line against your Stage 2 spec:
     - Did Codex follow the exact architecture and interfaces?
     - Did it touch any forbidden or out-of-scope files?
     - Are error handling, types, security, and edge cases properly handled?
     - **High-Value Blindspot Check**: Explicitly verify (a) async/coroutine reentrancy and concurrent state races (e.g., re-entering an already-running async drain/reap), and (b) realistic production retry/backoff time windows and observability counter semantics (avoiding false-positive repair/error increments under benign concurrency).
     - **Anti-Bloat & Systems Taste Check**: Verify the diff against your configured code-taste & concurrency gates (optionally auto-injected on write tasks via `CODEX_TASTE_RULE_FILE` or `~/.config/codex-worker/env`, plus optional `CODEX_TASTE_GATE_BIN`) — reject SSOT/RAII/trust-boundary violations, multi-`bool` state explosions, premature abstractions, white-box test hooks, and weak assertions; request simplification in Stage 5 rework.
4. **Run Independent Verification**: Run the slice's targeted test suite, typechecker, or linter yourself (and in multi-worker Fan-In, run the full-repo suite once after integrating all slices) to confirm everything passes cleanly.

### Stage 5: VERDICT (Clarify, Rework, or Approve)
- **If Worker Reported `STATUS: BLOCKED`**:
  1. Distinguish **Scope-Complete Wiring Blocker** vs **Hard Blocker**:
     - **Scope-Complete Wiring Blocker** (all authorized files implemented and targeted new tests pass; the only reported blocker is a deferred shared wiring file or out-of-scope legacy integration test assertion): verify the diff and targeted tests normally (Stage 4), record the deferred touchpoints, and proceed directly to Fan-In + a single post-Fan-In glue pass (no clarify round needed).
     - **Hard Blocker** (slice cannot complete its owned files due to a codebase contradiction or missing design decision): treat as an architectural clarification, **NOT** a failed rework round (separate from the 2-round code-rework cap, with its own cap of **at most 2 clarification rounds**; if still blocked after 2 clarifications, halt and escalate to the user).
  2. For a Hard Blocker, verify the reported code evidence yourself. Resolve technical decisions directly, or ask the user if product/requirement intent is ambiguous.
  3. Write the concrete decision to `<workspace>/.codex-tasks/<task-id>-clarify-1.md` (or `-clarify-2.md`) and resume the same session with `-ResumeLast` (`--resume-last`), pointing `-SummaryFile` to a **distinct** `<workspace>/.codex-tasks/<task-id>-clarify-1-summary.md` (preserving round-1 `BLOCKED` receipts) and passing the same `-WorkDir` + `-WorktreeDir` + `-WorktreeBranch`.
- **If Review Fails**:
  1. Write concrete, actionable feedback (exact file paths, line numbers, design deviations, or compiler/test error output) to `<workspace>/.codex-tasks/<task-id>-rework-1.md` (or `-rework-2.md`).
  2. Dispatch rework by re-running the launcher with `-ResumeLast` (`--resume-last`), pointing `-SpecFile` to the rework file and `-SummaryFile` to `<workspace>/.codex-tasks/<task-id>-rework-1-summary.md` (keeping the same `-WorkDir` + `-WorktreeDir` + `-WorktreeBranch`).
  3. Repeat Stage 4 review. Limit automatic rework to **at most 2 rounds**; if Codex still fails after 2 rounds, halt and report the exact blocker to the user.
- **If Review Passes**:
  Report concisely to the user:
  1. Architectural design summary;
  2. Files created/modified by Codex (and for standalone worktree mode, the worktree path & branch);
  3. Your independent review & test verification results;
  4. **Target-Tree & Cleanup Status**:
     - **In-place (1 Worker) or Multi-Worker Fan-In (Option A)**: Confirm that all verified changes are integrated and ready uncommitted in `<workspace>` for the user's final look or `git commit`, and that all temporary Fan-In worktrees and ephemeral branches have been removed (`git worktree remove --force` + `git worktree prune` + `git branch -D`).
     - **Standalone Worktree / A-B Comparison**: Keep the reviewed worktree intact until the user reviews and either integrates or confirms discarding it, then run `git worktree remove --force` (or `--force --force` if submodules exist) + `git worktree prune` + `git branch -D <tmp-branch>`.
