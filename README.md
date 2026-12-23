# antigravity-codex-worker

**Use Gemini / Claude Opus in Google Antigravity as your Chief Architect & Code Reviewer, while delegating sandboxed implementation to your local OpenAI Codex CLI (`codex exec`) — zero MCP bridges or third-party middleware required.**

**无需任何第三方桥接插件或 MCP Server：在 Google Antigravity 中用 Gemini / Claude Opus 担任架构师与代码审查员，通过标准化任务契约指挥本地 OpenAI Codex CLI 在沙盒中写代码并完成闭环验收。**

---

## English Guide

### Why This Skill?
Different frontier models excel at different stages of software engineering. `antigravity-codex-worker` establishes a clean **Architect + Worker + Reviewer** separation inside Antigravity using only native Agent Skills and `codex exec` headless mode:

1. **DEFINE** — Antigravity explores the codebase and resolves architectural decisions upfront.
2. **COMPOSE** — Antigravity writes a structured specification file (`.codex-tasks/<id>-spec.md`) using strict scope templates.
3. **SPAWN** — `run-codex.ps1` (Windows) or `run-codex.sh` (macOS/Linux) pipes the spec via UTF-8 `stdin` into `codex exec --sandbox workspace-write` (avoiding shell-quoting truncation or encoding issues) and captures Codex's report via `--output-last-message`.
4. **REVIEW** — Antigravity independently inspects `git status`, line-by-line `git diff`, and runs local test/build suites in its own sandbox rather than trusting the worker's summary blindly.
5. **VERDICT** — Approves and integrates changes (keeping the target tree uncommitted for final `git commit`), resolves `STATUS: BLOCKED` clarifications (up to 2 rounds), or triggers up to 2 targeted rework rounds via `codex exec resume --last`.

```text
Antigravity (Gemini / Opus)           Workspace (.codex-tasks/)           OpenAI Codex CLI
───────────────────────────           ─────────────────────────           ────────────────
1. Architecture & Spec Design  ────>  001-feature-spec.md
2. Invoke run-codex.ps1/.sh    ────   UTF-8 stdin pipe   ──────────────>  codex exec (workspace-write)
   (1 in-place or 2/3/5 worktrees)                                          ├─ Edits files in workspace/wt
                                      001-feature-summary.md <── (-o) ──    └─ Writes DONE / BLOCKED summary
                                      001-feature-meta.json  <── receipt
3. Independent Review Gate:
   ├─ Read meta receipt + summary + inspect `git diff HEAD` & untracked files
   ├─ Run targeted / full-repo tests & linter
   └─ Pass -> Fan-In apply & cleanup | BLOCKED -> clarify resume | Fail -> rework resume
```

### Key Features
- **Native launchers** — Bash and PowerShell run `codex exec` directly. On macOS and Linux, both search `PATH`, then `~/.local/bin`, then the standalone Codex installation.
- **Implementation defaults** — The skill passes `--reasoning-effort high` (`-ReasoningEffort high`) explicitly, overriding even an `xhigh` configuration for that run. Request `low`, `medium`, or `xhigh` to adjust effort, or use `--model` to select a model. Direct launcher calls inherit your configuration when flags are omitted.
- **Summary contract** — If the spec omits `STATUS: DONE`, both launchers append the `STATUS: DONE | BLOCKED` instructions to stdin and leave the spec file unchanged.
- **Parallel worktrees, Wave Contract & Slice Verifier** — Run one worker in place or give each of 2, 3, or 5 workers a separate worktree. For isolated runs, pass `--work-dir <source-repo> --worktree-dir <wt> --worktree-branch <br>` so the launcher handles locking, ownership checks, rollback, and receipts. Multi-slice waves can share one read-only `.codex-tasks/<wave-id>-contract.md` (SSOT frozen interfaces + disjoint ownership matrix) and delegate per-slice diff/test acceptance to independent Slice Verifier subagents (`resources/slice-verifier.md`) so raw diffs don't bloat Coordinator context.
- **Fan-In** — Before staging or applying patches, run `git status --porcelain -uall` in every approved worktree and verify **zero overlap** across changed paths, including untracked files. Resolve overlaps and recheck before proceeding. Apply patches to the clean target, leave changes uncommitted, and run the full suite before cleanup.
- **Early-Stop `STATUS: BLOCKED` Protocol**: Workers stop immediately and escalate contradictions, missing architectural decisions, or any out-of-scope file requirement instead of guessing; clarifications resume the same session with distinct summary receipts without consuming code-rework rounds.
- **Structured Run Receipts, Timeout & Failure Classification**: Every run past CLI validation (including setup failures, completion, timeouts, errors, and bounded process-group interrupts) atomically writes `<task-id>-meta.json` with status, exit code, `timeout_sec`, structured `failure_reason` (`rate_limited`, `daybreak_blocked`, `auth_error`, `sandbox_error`, `ws_idle_timeout`, `network_error`, `timeout`, etc.), launcher & real Codex PIDs, duration, summary status, `git_head_before/after`, and a full working-tree fingerprint. Pass `--timeout <sec>` (`-TimeoutSeconds`) for per-slice soft timeouts (plus a built-in WebSocket idle-reconnect circuit breaker via `CODEX_MAX_WS_IDLE_RETRIES`, default `2`), and `--roster-file <tsv>` (`-RosterFile`) for a concurrent-safe live wave status board.
- **Clean Git Hygiene**: Safely registers `.codex-tasks/` in local Git `info/exclude` under a repo lock (skipping `--skip-git-check` and tolerating CRLF) so task artifacts never pollute `git status` or tracked `.gitignore`.
- **Session-Preserving Rework**: Failed acceptance gates resume the exact Codex session (`resume --last`) with file/line review feedback.

### Prerequisites
- [Google Antigravity](https://antigravity.google/) IDE / CLI
- [OpenAI Codex](https://github.com/openai/codex) CLI installed and signed in (`codex login` or via the OpenAI Codex desktop app)
- `git` initialized in your target project (with at least one baseline commit for `git diff` review)

### Installation

#### Option A: Global Install (Recommended — available in all projects)
```powershell
# Windows (PowerShell)
git clone https://github.com/chuandew/antigravity-codex-worker.git "$HOME\.gemini\config\skills\codex-worker"
```
```bash
# macOS / Linux
git clone https://github.com/chuandew/antigravity-codex-worker.git ~/.gemini/config/skills/codex-worker
chmod +x ~/.gemini/config/skills/codex-worker/scripts/run-codex.sh
```

#### Option B: Workspace-Only Install
```bash
git clone https://github.com/chuandew/antigravity-codex-worker.git .agents/skills/codex-worker
```

### Usage Examples
Run `bash scripts/run-codex.sh -h` or use `--help` to list the canonical flags.

| Option | Bash aliases | PowerShell spellings |
| --- | --- | --- |
| `--work-dir` | `--cwd`, `--workdir`, `--cd` | `-WorkDir`, `-Cwd`, `-Cd` |
| `--timeout` | `--timeout-sec` | `-TimeoutSeconds`, `-Timeout` |
| `--roster-file` | — | `-RosterFile` |
| `--skip-git-check` (in-place only) | `--skip-git-repo-check` | `-SkipGitCheck`, `-SkipGitRepoCheck` |

Try these prompts in Antigravity.
- *"Use `codex-worker`: design the pagination refactor for `src/api/users.ts`, confirm the plan with me, delegate coding to Codex, and review the diff + unit tests."*
- *"Use `codex-worker` to fix this bug; dispatch to Codex with `low` reasoning effort since the fix is straightforward."*
- *"Implement the client and server in separate worktrees at the default `high` effort. Check for overlapping files before applying either patch."*

---

## 中文说明

### 核心设计思路
通过 Antigravity 原生 Skill，Gemini 或 Claude Opus 负责架构设计与验收，OpenAI Codex CLI 负责实现。

在 macOS 和 Linux 上，Bash 和 PowerShell 脚本依次从 `PATH`、`~/.local/bin` 和 Codex 独立安装目录查找可执行文件。

1. **任务契约** — 主模型将设计、文件范围和禁止事项写入 `.codex-tasks/<id>-spec.md`。两个脚本都用 UTF-8 标准输入传递任务。若任务单缺少 `STATUS: DONE`，脚本会自动向 stdin 追加 `STATUS: DONE | BLOCKED` 输出约定，保留原文件不变。
2. **双层安全边界**：Codex 自身运行在 `--sandbox workspace-write`（或只读调研 `read-only`）沙盒中；任务单自动写入本地 `.git/info/exclude`，不污染 `git status`，也不改动项目原本的 `.gitignore`。
3. **客观验收关卡（Review Gate）**：主模型绝不轻信 Codex 的口头总结，先读原子落盘的结构化运行回执（`<task-id>-meta.json`，通过参数校验后的每次运行均落盘，含退出状态、真实 `codex_pid`、`git_head_before/after`、摘要状态及覆盖暂存/未暂存/未跟踪文件内容的 `git_state_changed` 指纹；异常退出禁止盲目重跑），再亲自检查 `git diff HEAD`、未跟踪文件并运行测试；若不达标，自动通过 `-ResumeLast` 续接同一会话打回返工（最多 2 轮）。
4. **早停反问协议（`STATUS: BLOCKED`）**：Codex 发现 Spec 假设与真实代码矛盾、缺关键语义决策或需改范围外文件（即使为了编译）时立刻停手上报，不盲猜硬写；架构师裁决后用 `-ResumeLast` + 独立澄清 summary 路径续跑（独立计次，最多 2 轮澄清，不占用代码返工额度）。
5. **并行隔离** — 单路任务可原地执行。拆成 2、3 或 5 路时，每路都用 `--work-dir <source-repo> --worktree-dir <wt> --worktree-branch <br>` 交给脚本管理独立 worktree，确保加锁、归属校验、失败回滚和回执记录完整。
6. **Fan-In 合并** — 暂存或应用补丁前，必须在每个通过验收的 worktree 中执行 `git status --porcelain -uall`，确认各路改动路径（含未跟踪文件）**零重叠**。如有交集，先协调修改并复查。将补丁依次应用到干净的目标工作区，保留未提交状态，全仓验证通过后再清理临时分支和 worktree。
7. **模型与推理强度** — 实现代码时，Skill 默认显式传入 `--reasoning-effort high`（PowerShell 用 `-ReasoningEffort high`），覆盖配置中更高的 `xhigh`，仅本次生效。可按需改用 `low`、`medium` 或 `xhigh`，也可用 `--model` 指定模型。直接调用脚本时，省略的参数沿用本地配置。

### 快速安装（全局生效）
```powershell
# Windows PowerShell
git clone https://github.com/chuandew/antigravity-codex-worker.git "$HOME\.gemini\config\skills\codex-worker"
```
```bash
# macOS / Linux
git clone https://github.com/chuandew/antigravity-codex-worker.git ~/.gemini/config/skills/codex-worker
chmod +x ~/.gemini/config/skills/codex-worker/scripts/run-codex.sh
```

### 日常对话示例
运行 `bash scripts/run-codex.sh -h` 或使用 `--help` 查看标准参数。

| 标准参数 | Bash 别名 | PowerShell 写法 |
| --- | --- | --- |
| `--work-dir` | `--cwd`、`--workdir`、`--cd` | `-WorkDir`、`-Cwd`、`-Cd` |
| `--timeout` | `--timeout-sec` | `-TimeoutSeconds`、`-Timeout` |
| `--roster-file` | — | `-RosterFile` |
| `--skip-git-check`（仅限原地运行） | `--skip-git-repo-check` | `-SkipGitCheck`、`-SkipGitRepoCheck` |

在 Antigravity 中可以这样说。
- *“用 `codex-worker` 模式：先帮我设计鉴权中间件的方案，确认后交给 Codex 实现，改完你来审 `git diff` 并跑测试验收。”*
- *“这个小改动方案写细一点，让 Codex 用 `low` 思考强度去改就行，省点额度。”*
- *“客户端和服务端分两个 worktree 并行实现，沿用默认的 `high` 推理强度。合并补丁前先确认两边改动的文件没有重叠。”*

---

## Repository Structure
```text
codex-worker/
├── SKILL.md                        # Orchestration & 5-stage review protocol
├── scripts/
│   ├── run-codex.ps1               # Windows PowerShell headless launcher
│   ├── run-codex.sh                # macOS / Linux Bash headless launcher
│   └── fan-in.sh                   # Multi-worktree overlap check, patch Fan-In & cleanup
├── resources/
│   ├── implementation-task.md      # Feature & refactoring spec template
│   ├── bugfix-task.md              # Root-cause & surgical bugfix template
│   ├── research-task.md            # Read-only audit & exploration template
│   ├── wave-contract.md            # SSOT shared contract & ownership matrix template
│   └── slice-verifier.md           # Independent Stage 4 slice verifier rubric
├── tests/
│   └── test-run-codex.sh           # Offline regression suite (mock codex)
└── LICENSE                         # MIT License
```

## Credits
Forked and extended from [lbc9168/antigravity-codex-worker](https://github.com/lbc9168/antigravity-codex-worker), with delegation lifecycle originally inspired by [khanhbkqt/spawn-agent](https://github.com/khanhbkqt/spawn-agent), redesigned natively for Google Antigravity + modern `codex exec` workflows.
