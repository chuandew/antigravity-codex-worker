# Wave Contract: {{WAVE_ID}}

> **SSOT Shared Contract** — Read-only reference for every parallel slice in this wave.
> Individual slice specs (`<task-id>-spec.md`) inherit this contract instead of duplicating shared interfaces.

## 1. Frozen Baseline & Wave Objective
- **Base Commit OID (`--base-ref`)**: `{{BASE_OID}}`
- **Objective**: <!-- 1-2 sentences stating what this parallel wave delivers -->

## 2. Frozen Shared Interfaces & Invariants
<!-- Freeze all cross-slice types, function signatures, CLI flags, receipt/JSON schemas, error codes, and concurrency/lock invariants here BEFORE spawning any worker. -->
- **Interfaces / Schemas**:
  - `...`
- **Invariants**:
  - `...`

## 3. Disjoint File Ownership Matrix
Every path below belongs to **at most one** slice. Zero overlap is allowed across write slices (including test files and docs).

| Slice ID | Worktree & Branch | Allowed Write Paths | Shared Read-Only Paths | Targeted Verify Command |
| --- | --- | --- | --- | --- |
| `{{SLICE_1}}` | `<wt-1>` (`<branch-1>`) | `path/a`, `path/a_test` | `path/shared` | `...` |
| `{{SLICE_2}}` | `<wt-2>` (`<branch-2>`) | `path/b`, `path/b_test` | `path/shared` | `...` |

## 4. Post-Fan-In Integration Touchpoints (Deferred)
<!-- List shared routing/registration files (e.g., central RPC dispatchers, CLI wiring) and pre-existing cross-module integration tests whose assertions intentionally change across this wave. Slices MUST NOT edit these files; the Coordinator updates them once after Fan-In. -->
- **Shared Wiring Files (Deferred)**: `...` (or "None")
- **Legacy Cross-Module Tests (Deferred)**: `...` (or "None")
- **Slice Verification Scope**: Run your slice's new and package-scoped tests. If an out-of-scope legacy integration test fails solely because it asserts pre-wave behavior or needs a deferred wiring hook above, leave it untouched and note it clearly as a post-Fan-In touchpoint.

## 5. Cross-Slice Escalation Rule
- Do **NOT** modify files owned by another slice, deferred post-Fan-In files in §4, or any frozen interface in §2, even to make compilation pass.
- If a slice hits a genuine contradiction or cannot complete its owned files, stop immediately and report `STATUS: BLOCKED` (Hard Blocker) with exact file/line evidence so the Coordinator can resolve it cleanly before Fan-In.
