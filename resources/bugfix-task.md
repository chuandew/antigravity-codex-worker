# Bugfix Task Specification: {{TASK_ID}}

## 1. Symptom & Reproduction
- **Observed Bug**: <!-- Describe failing behavior, error message, or stack trace -->
- **Expected Behavior**: <!-- Describe exact expected behavior -->
- **Reproduction Command / Scenario**:
  ```text
  {{REPRO_COMMAND}}
  ```

## 2. Root-Cause Hypothesis & Scope
- **Suspected Location(s)**:
  - `path/to/file` (around function/lines ...)
- **Files Allowed to Create / Modify**:
  - `path/to/target_file` — fix location
  - `path/to/test_file` — regression test
- **Read-Only Reference Files** (inspect for context, do NOT modify):
  - `path/to/reference_file`
- **Strict Constraints (Forbidden Actions)**:
  - Do NOT modify files outside the allowed scope above under any circumstances (even if needed for compilation — stop immediately and report `STATUS: BLOCKED` instead).
  - Keep the fix minimal, targeted, and surgical — do NOT bundle unrelated refactoring or formatting sweeps.
  - Add or update a regression test covering this exact bug.
  - In the target repository or current worktree, do NOT run `git commit`, `git push`, `git reset --hard`, `git checkout --`, or create/remove Git worktrees or branches. Leave all edits unstaged for review. You may run test suites that create isolated, temporary Git fixtures under `/tmp` or the system temp directory.
  - Do NOT touch `.codex-tasks/`.
  - **Early-Stop on Blockers (`STATUS: BLOCKED`)**:
    - Do NOT guess or apply a speculative workaround. Stop immediately and report `STATUS: BLOCKED` if: (a) reproduction fails or the true root cause contradicts the spec's scope/assumptions, (b) fixing the bug requires an unresolved API/behavioral trade-off, or (c) the fix requires touching files outside the allowed scope above.
  - **Systems Code Taste & Craft**:
    - **SSOT & Valid-by-Construction**: Do NOT duplicate state/caches already maintained by an authoritative lower layer. Publish only valid, initialized objects (no `nullptr` sentinels on concurrent read paths); eliminate special-case branches through clean data structures and deep, narrow interfaces.
    - **Ownership, RAII & Hot/Cold Restraint**: Encode ownership and lock scope in types (non-copyable or explicit move-only RAII guards; never return raw non-owning handles across lock release). Keep cold paths simple (plain mutex); use sharded/lock-free atomics only on hot paths with explicit memory-order & lock-order comments.
    - **Trust-Boundary Discipline**: Validate untrusted inputs strictly at system boundaries (API/CLI/wire/disk); trust internal contracts and fail-fast via assertions rather than masking bugs with silent fallbacks or speculative `try/catch`.
    - **Flat, Minimal & Honest Tests**: Prefer flat control flow with early returns and explicit `enum class` state machines over multi-`bool` flag combinations; follow the Rule of Three (avoid single-use thin wrappers or premature abstractions); never add white-box `#ifdef *_TEST` state getters to production code (verify public contracts + deterministic sync points with honest assertions).
    - **Naming, Diagnostics & High-Signal Comments**: Put units in variable names (`timeout_ms`, `offset_bytes`), expose blocking/failure cost in verbs (`try_*`, `*AndWait`), attach context (`ino`/`fh`/`offset`/status) to errors without swallowing root errors, and comment only non-obvious ownership, lock order (`A ; B` non-nested vs `A -> B` nested), memory-order pairing, or "why".

## 3. Fix Plan
1. Confirm the root cause in code (if the actual root cause differs from the hypothesis **within the allowed file scope and without unresolved API/behavioral trade-offs**, fix the real root cause and explain clearly in your summary; otherwise stop immediately and report `STATUS: BLOCKED`). For C/C++ memory-lifecycle or bounds issues, implement the fix first before running ASan/TSan verification rather than printing raw unpatched sanitizer crash output.
2. Apply the minimal fix: ...
3. Add/update regression test in: ...

## 4. Verification
Run and ensure all pass:
```text
{{VERIFY_COMMANDS}}
```

## 5. Required Final Summary Format
Begin your final response with a single status line — strictly `STATUS: DONE` or `STATUS: BLOCKED` (no leading ✓, bullet, or prefix) — followed by:

- **If `STATUS: DONE`**:
  1. **Confirmed Root Cause**: File, line, and mechanism of the defect.
  2. **Fix & Regression Test**: Summary of code changes and test added.
  3. **Verification Results**: Output summary of test runs.
- **If `STATUS: BLOCKED`**:
  1. **Blocker & Evidence**: Observed behavior, code citations (file/line), and why progress cannot safely continue without a decision.
  2. **Candidate Options**: 2–3 concrete options for the architect to choose from.
  3. **Working-Tree State**: Confirm whether the workspace is clean or list any files already modified.
