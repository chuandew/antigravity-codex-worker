# Implementation Task Specification: {{TASK_ID}}

## 1. Objective
<!-- State clearly in 1-3 sentences what feature or refactoring is being built and why. -->

## 2. Scope & File Boundaries
- **Files to Create / Modify**:
  - `path/to/target_file` — purpose of changes
- **Read-Only Reference Files** (inspect for types/conventions, do NOT modify):
  - `path/to/reference_file`
- **Strict Constraints (Forbidden Actions)**:
  - Do NOT modify files outside the allowed scope above under any circumstances (even if needed for compilation — stop immediately and report `STATUS: BLOCKED` so the architect can update shared contracts or expand scope without breaking parallel file ownership).
  - In the target repository or current worktree, do NOT run `git commit`, `git push`, `git reset --hard`, `git checkout --`, or create/remove Git worktrees or branches. Leave all edits unstaged for review. You may run test suites that create isolated, temporary Git fixtures under `/tmp` or the system temp directory.
  - Do NOT touch `.codex-tasks/`.
  - **Early-Stop on Blockers (`STATUS: BLOCKED`)**:
    - Do NOT guess or hack around a real blocker. Stop immediately and report `STATUS: BLOCKED` if: (a) a spec assumption contradicts the actual codebase, (b) an unresolved design/semantic choice with multiple valid options is not decided here, or (c) finishing requires editing files outside the allowed scope above. If all authorized files and new targeted tests are 100% complete and only deferred post-Fan-In wiring or out-of-scope legacy test assertions remain, explicitly mark `Blocker Type: Scope-Complete (Post-Fan-In Wiring Only)` with exact `path:line` items so the Coordinator can Fan-In directly.
  - **Systems Code Taste & Craft**: Follow the SSOT code-taste & concurrency gates (auto-injected by the launcher when configured): preserve SSOT and RAII ownership, validate untrusted boundaries/overflows strictly, keep control flow flat (Rule of Three), and write honest public-contract tests without white-box hooks.

## 3. Architectural Design & Implementation Plan
<!-- Provide concrete, unambiguous engineering instructions: data models, function/method signatures, algorithms, error handling, and edge cases. -->
1. **Step 1**: ...
2. **Step 2**: ...
3. **Edge Cases & Error Handling**: ...

## 4. Self-Verification Requirements
Run the following targeted command(s) inside the workspace before finishing and fix any errors introduced by your changes (in parallel worktree mode, run only the targeted package/module tests for this slice — full-repo verification runs once after Fan-In):
```text
{{VERIFY_COMMANDS}}
```

## 5. Required Final Summary Format
Begin your final response with a single status line — strictly `STATUS: DONE` or `STATUS: BLOCKED` (no leading ✓, bullet, or prefix) — followed by:

- **If `STATUS: DONE`**:
  1. **Changed Files**: List of every created/modified file and a 1-line summary of each change.
  2. **Verification Output**: Exact command(s) run and pass/fail status.
  3. **Deviations / Risks**: Any assumptions made or edge cases requiring the architect's attention.
- **If `STATUS: BLOCKED`**:
  1. **Blocker & Evidence**: Exact contradiction, missing decision, or scope conflict with file paths and line numbers.
  2. **Candidate Options**: 2–3 concrete options for the architect to choose from.
  3. **Working-Tree State**: Confirm whether the workspace is clean or list any files already modified.
