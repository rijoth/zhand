# zhand Zig Redesign — Implementation Plan

| Field | Value |
|---|---|
| Status | Actionable engineering roadmap; no implementation started |
| Design basis | [`DESIGN_DOC.MD`](DESIGN_DOC.MD), especially §§6–29 and ADRs 001–018 |
| Reference baseline | the FreeHand reference tree commit `c157660`; 184 existing tests pass |
| Compiler | Zig 0.16.0, pinned |
| Roadmap shape | 12 phases (0–11), split from the suggested 11-phase outline so complete single-agent parity (Phase 7) precedes proposed orchestration |
| First shippable parity point | End of Phase 7 / Milestone M4; proposed Phase 10 features are optional after that |
| Rule | Never modify the reference tree; never begin a phase by adding empty placeholder modules or fake feature claims |

---

## 1. How to use this plan

This plan turns the design into increments that **build, test, and demonstrate value at every phase boundary**. Phases are ordered by architectural dependency, not by how visible a feature is. The proposed multi-agent and race work is deliberately after a complete single-agent parity gate so that the new scheduler/types are proven against known behavior before they carry new product capabilities.

Definitions used throughout:

- **Parity item:** behavior present in the reference tree that must be preserved. A parity item is not optional just because it is difficult.
- **Proposed item:** behavior absent from the reference tree (typed tools, enforced permissions beyond legacy, multi-agent, race, A2A, workflows, SDK, team adapters). It is feature-gated and must never be advertised as parity.
- **Gate:** measurable acceptance criteria that must pass before dependants begin or before the phase is declared done.
- **Buildable increment:** the repository compiles and its tests run without real API credentials; incomplete user-facing features are either not exposed or clearly typed as unsupported in the phase’s scope, not half-wired.
- **No placeholder Zig files:** a module is created when it has a real contract, tests, or an adapter used by its phase. Directory sketches in the design are destinations.

### 1.1 Global engineering rules

1. Never edit, move, or generate build output inside the reference tree. Set `CARGO_TARGET_DIR` outside it for any baseline checks.
2. Pin Zig 0.16.0 in developer setup and CI. Verify any std API used in a new phase against the installed compiler; do not copy Zig 0.13–0.15 examples.
3. Pass `std.Io` and `std.mem.Allocator` explicitly. Follow the ownership rules in DESIGN §10: arena for transient work, owner + `deinit` for durable values, ref-counted immutable snapshots across effects, no borrowed pointer across async boundaries.
4. Every potentially blocking operation exposes cancellation. Scheduler owns `Future.cancel`; workers do not call it on another task’s future. External process cancellation targets the process group.
5. Provider-specific data stays in provider profiles/codecs. Tools stay behind the registry/executor. UI/server code calls application services, never `Agent` internals.
6. Errors are typed and classified before formatting. Tool failures are model-visible outcomes, not core crashes. No `catch unreachable` on allocation/I/O paths.
7. Security decisions are enforced in runtime code. A prompt, trust flag, regex command filter, or environment filter is never described as a sandbox.
8. Before enabling any v2/advanced feature on an existing session, preserve v1 compatibility files and create additive sidecars. Existing readers must ignore what they do not need.
9. No new third-party dependency without an ADR update, license review, pinned source/hash, and a compatibility test against Zig 0.16.0. Prefer std and small owned modules.
10. Tests are hermetic, no credentials/network by default, and every bug fix adds a regression test. Golden changes require explicit rationale.

### 1.2 Definition of done (applies to every phase)

A phase is done only when:

- `zig fmt --check build.zig src tests` passes;
- `zig build` and the phase’s required `zig build test-*` steps pass in a clean checkout with no network/API secrets;
- public behavior has tests at the lowest sensible layer plus one integration path where OS/protocol boundaries matter;
- owned memory/resources have `defer`/`deinit`/error-path coverage and Debug allocator leak checks pass;
- cancellation, timeout, and limit behavior for new blocking operations are tested, not assumed;
- changed compatibility outputs have golden/differential evidence;
- user-visible unsupported features return typed, actionable messages rather than panic or silently substitute;
- documentation/ADR/open-question status is updated for decisions made;
- the reference tree remains untouched (verify `reference checkout status check` is empty);
- the phase’s specific deliverables and acceptance criteria below are met.

---

## 2. Build system, commands, and test steps

### 2.1 Initial build shape (Phase 0 deliverable, illustrative)

```zig
// Illustrative target configuration, not application implementation.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lib_mod = b.addModule("zhand", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // platform adapters need POSIX C APIs on Unix
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zhand", .module = lib_mod }},
    });
    const exe = b.addExecutable(.{ .name = "zhand", .root_module = exe_mod });
    b.installArtifact(exe);

    const unit = b.addTest(.{ .name = "unit", .root_module = lib_mod });
    const run_unit = b.addRunArtifact(unit);
    const unit_step = b.step("test-unit", "Unit and property tests");
    unit_step.dependOn(&run_unit.step);

    // Additional steps (test-integration, test-conformance, test-pty, test-web,
    // test-security, test-stress, test-fuzz-smoke, bench) are added when their
    // suites exist. "test" depends on all fast hermetic suites, never live APIs.
    const test_all = b.step("test", "All hermetic fast tests");
    test_all.dependOn(unit_step);
}
```

The real build will add separate test roots/modules for integration suites and generated embedded-asset and Unicode-table modules. Do not use one monolithic test binary for PTY/server tests requiring separate processes or slow stress runs. Build options should include at least:

- `-Doptimize=Debug` default for development/tests, `ReleaseSafe` for release candidate;
- `-Dtest-clock=...` only through test-only modules, not production globals;
- feature flags for proposed capabilities (`-Dexperimental-agents=false`, `-Dexperimental-race=false`, `-Dexperimental-a2a=false`, etc.) default **off** until their phase gates;
- `-Dsandbox=<auto|required|off>` only after Phase 10 sandbox adapters exist;
- `--summary all` for CI diagnostics.

### 2.2 Canonical commands

| Purpose | Command |
|---|---|
| Format check | `zig fmt --check build.zig src tests` |
| Build default binary | `zig build` |
| Fast unit/property suite | `zig build test` |
| Unit only | `zig build test-unit --summary all` |
| Integration (processes/files/fake HTTP) | `zig build test-integration` |
| Provider/session/web/TUI conformance | `zig build test-conformance` |
| PTY/terminal and web suites | `zig build test-pty`; `zig build test-web` |
| Security corpus | `zig build test-security` |
| Scheduler/race stress | `zig build test-stress` (longer; CI nightly or release gate) |
| Fuzz smoke | `zig build test-fuzz-smoke` |
| Benchmarks | `zig build bench -- --suite core` |
| Run CLI/version | `zig build run -- --version` |
| Headless once available | `zig build run -- -p "task"`; `zig build run -- -p "task" --json` |
| Fresh interactive session | `zig build run --` in a PTY |
| Web once available | `zig build run -- web --no-open --port 0` |
| Release-shaped build | `zig build -Doptimize=ReleaseSafe` |
| Verify reference untouched | `reference checkout status check` (must print nothing) |
| Optional baseline Rust tests | `cd <reference> && CARGO_TARGET_DIR=/tmp/zhand-rust-target cargo test --locked` (read-only source; output outside) |

Test step names are contracts: each phase adds suites to the relevant step and CI invokes `zig build test` for blocking tests, with stress/fuzz/bench scheduled separately. A missing suite step must not be added as a no-op that reports success; steps exist only when tests exist.

### 2.3 Incremental per-phase verification matrix

| Phase | Required commands before exit |
|---|---|
| 0 | `zig build`, `zig build test`, `zig fmt --check ...`, probe report, `reference checkout status check` |
| 1 | `zig build test`, property/codec suites, allocator leak checks |
| 2 | `zig build test`, `zig build test-conformance` provider subset, cancellation tests |
| 3 | `zig build test`, deterministic agent scenarios, scheduler stress-smoke |
| 4 | `zig build test`, `test-integration`, `test-security`, minimal `-p` smoke against fake model |
| 5 | `zig build test`, golden v1 suites, crash/fault-injection, auth fake-server suite |
| 6 | `zig build test`, `test-conformance`, `test-pty`, CLI/headless/JSON goldens |
| 7 | `zig build test`, `test-web`, `test-integration`, PTY/snapshot/MCP suites, full compatibility gate |
| 8 | all fast suites + `test-stress` agent subset (proposed flag on) |
| 9 | all fast suites + race real-Git matrix + race stress/crash suites |
| 10 | every enabled feature suite + interface/auth/security tests; feature flags off still pass parity |
| 11 | full CI matrix, fuzz/stress/bench runs, release packaging smoke, security review checklist |

---

## 3. Phase dependency graph, milestones, and critical path

### 3.1 Dependency graph

```mermaid
flowchart TD
    P0["Phase 0: Foundation"] --> P1["Phase 1: Core primitives"]
    P1 --> P2["Phase 2: LLM integration"]
    P2 --> P3["Phase 3: Agent runtime"]
    P3 --> P4["Phase 4: Tools, process, permissions"]
    P4 --> P5["Phase 5: Sessions, context, accounts"]
    P5 --> P6["Phase 6: CLI and TUI parity"]
    P4 --> P6
    P6 --> P7["Phase 7: Web and workbench parity"]
    P5 --> P7
    P7 --> M4["M4: complete single-agent parity"]
    P3 --> P8["Phase 8: Multi-agent runtime"]
    P4 --> P8
    P7 --> P8
    P8 --> P9["Phase 9: Race engine"]
    P7 --> P9
    P9 --> P10["Phase 10: Interfaces and proposed tools"]
    P8 --> P10
    P7 --> P10
    P10 --> P11["Phase 11: Hardening and release"]
    P9 --> P11
    P7 --> P11
```

Edges into Phase 8/9 from Phase 7 are **enablement gates** for user-facing stable release, while internal prototypes may start after Phases 3–5 if they do not delay the parity critical path. Phase 10 sub-work has separate gates (below); it is not necessary to finish every optional integration before hardening the parity release. A 1.0 parity release can ship at M4; proposed phases version independently and remain feature-flagged until their own gates pass.

### 3.2 Prioritized milestone list

| Priority | Milestone | Exit content | Phases | Evidence |
|---|---|---|---|---|
| P0 | M0 — Trusted foundation | Pinned Zig, build/test steps, fakes, risk spikes resolved, ownership/cancel idioms compile | 0 | Green CI; probe report and ADR updates |
| P0 | M1 — Protocol and engine skeleton | Typed conversation/config/events, three provider adapters against fakes, bounded scheduler, deterministic single-agent state machine, basic v1 session commit | 1–3 | Provider fixtures, agent scenario tests, no-credential run |
| P0 | M2 — Headless single-agent MVP | Real bash through process/permission baseline, minimal `-p` end-to-end against fake provider, spooling/hooks/legacy profile | 4 | Headless fake-server integration, process/security suites |
| P0 | M3 — Terminal parity | Full session/context/compaction/recovery/accounts data, CLI/headless JSON, TUI, commands, auth/account CLI | 5–6 | v1 goldens, PTY TUI suite, auth fake OAuth suite |
| P0 | M4 — Complete single-agent parity | MCP, web/workbench, snapshots, Git flow, PTYs, titles/suggestions, all PORTING gaps dispositioned | 7 | Existing 184-test intents ported; differential/golden gate; JS works with server |
| P1 | M5 — Experimental multi-agent | Bounded AgentManager, budgets, isolation, cancellation, nested agents behind flag | 8 | Stress/budget/security tests |
| P1 | M6 — Experimental race | Worktree isolation, validators, blind judge, selection, safe apply, accounting behind flag | 9 | Real-Git/crash/cancel matrix |
| P2 | M7 — Interfaces and advanced tools | First-class typed/MCP tools, sandbox adapters, API v1, A2A, SDK, workflows, team adapters, each independently flagged | 10A–10D | Per-subsystem security/contract tests |
| P0/P2 | M8 — Hardened release | Fuzz/security/stress/perf, packaging, docs/migration, platform scope | 11 | Release checklist signed; no critical security defects |

“P0/P2” for M8 means hardening runs alongside later phases and is mandatory before any stable release; Windows and optional proposed integrations are not allowed to block the parity 1.0 milestone unless product scope changes.

### 3.3 Critical path analysis

The **parity critical path** is:

`Phase 0 → Phase 1 → Phase 2 → Phase 3 → Phase 4 → Phase 5 → Phase 6 → Phase 7 (including compatibility gate)`

Key dependency reasons:

- Phase 2 cannot start effectively without Phase 1's typed requests/stream events, cancellation, budgets, and codecs.
- Phase 3's deterministic engine needs provider contract stability and the scheduler/ownership primitives; otherwise agent tests become coupled to transient HTTP behavior.
- Phase 4 turns tool and security contracts into real OS behavior; it must precede full headless/TUI claims because the only original model tool is bash.
- Phase 5 cannot safely finalize edits/recovery/compaction until transcript and provider projections exist; auth/profile data must precede login/TUI session credential behavior.
- Phase 6 exposes CLI/TUI over stable services; doing it earlier would force rewrites when compaction/session/auth contracts settle.
- Phase 7 reuses snapshots/worktrees/PTYs for web/workbench and validates the unchanged browser UI against the server; it completes the real original surface.

**Parallelizable work after M1/M2:** deterministic race of the provider adapter fixtures (Anthropic/Chat) once Responses works; pure TUI width/editor/Markdown components can be prototyped after Phase 1; security/fuzz corpus and test harness work can grow continuously. **Not parallelizable shortcuts:** starting AgentManager before scheduler/cancellation and snapshots are stable; starting race before workspace/Git/process capability layers and permissions exist; exposing A2A before v1 API/services and tenant policy exist.

**Proposed-track critical path:** Phase 8 (`AgentManager`) → Phase 9 (`RaceService`) → Phase 10C (race/A2A workflow integrations). Phase 10A typed tools/sandbox and 10B API/SDK can run in parallel with Phases 8–9 after Phase 7, because they reuse Phase 4/7 capabilities. Phase 11 release hardening must consume whichever Phase 10 subfeatures are declared in scope.

### 3.4 Phase overview

| Phase | Name | Depends on | Primary modules | Proposed? | Size |
|---|---|---|---|---|---|
| 0 | Foundation and risk retirement | — | `build`, `main`, test harness, CI | No | M |
| 1 | Core primitives and typed model | 0 | `core`, `config`, `conversation`, `observability` basics | No | L |
| 2 | LLM transport and providers | 1 | `llm`, `transport_http`, minimal `auth` resolver | No | XL |
| 3 | Agent runtime and basic sessions | 2 | `scheduler`, `agent`, `session` minimal, `events` | No | XL |
| 4 | Tools, process execution, permissions, hooks | 3 | `tools`, `process`, `workspace`, `permissions`, `hooks` | Parity + permission baseline | XL |
| 5 | Sessions, context, recovery, compaction, accounts | 4 | `session`, `context`, `compaction`, `auth`, `trace`, `export` backends | No | XL |
| 6 | CLI, headless JSON, TUI, local commands | 5 (and 4) | `cli`, `app/headless`, `tui`, `usercommands` | No | XL |
| 7 | Web/workbench parity, MCP, snapshots, Git, PTYs | 6, 5, 4 | `web`, `mcp`, `workspace/snapshot`, `vcs`, `process/pty`, `daemon` | No | XL |
| 8 | Multi-agent runtime | 7 gate, 3–4 | `agents`, scheduler extensions, events | **Yes** | XL |
| 9 | Race engine | 8, 7 | `race`, `vcs/worktree`, validator/judge/apply | **Yes** | XL |
| 10 | Advanced tools/security and interfaces | 7; 8–9 for integrations | typed built-ins, sandbox, `web` API, `protocol/a2a`, `protocol/sdk`, `workflow` | **Yes** | XL (split 10A–10D) |
| 11 | Hardening, optimization, platform/release | all scoped phases | cross-cutting | No | L–XL |

Size estimates are relative engineering effort (S/M/L/XL), not calendar promises. Each XL phase should be developed in the sub-increments listed under its tasks, with tests merged continuously.

---
## 4. Detailed phase plans

### Phase 0 — Foundation and risk retirement

| Field | Value |
|---|---|
| Depends on | Nothing |
| Unlocks | Every phase |
| Relative effort | M |
| Primary modules | `build.zig`, `src/main.zig`, `src/lib.zig`, minimal `app`, `observability`, `tests/support` |
| Proposed work | None |

**Objectives**

1. Make Zig 0.16.0 a reproducible, pinned toolchain with a build that can produce a binary and hermetic tests.
2. Create the test seams every later phase needs: temporary homes/workspaces, fake model/auth servers, controllable clock/random, subprocess/PTY wrappers, golden fixture storage.
3. Retire the risky std assumptions identified in DESIGN §6/§23 with timeboxed probes before building on them.
4. Establish logging, version/capabilities, configuration path resolution, and CI rules without implementing agent behavior.

**Features to implement (infrastructure only)**

- CLI entry skeleton that can report version/help and an explicit “feature not present” error.
- Build steps listed in §2.2; Debug allocator leak checking in tests; `ReleaseSafe` build option.
- Temp `$FREEHAND_HOME`/workspace support for tests; child-process environment isolation; fixture copy policy from the reference `tests` (copies only, never writes to the reference tree).
- Structured diagnostic/log interface with bounded fields; no global mutable logger.
- Initial `docs/architecture.md`/ADR update convention if implementation deviates from design. (These are implementation-time docs; the only current deliverables are the two design/plan MDs.)

**Modules affected**

`build.zig`, `build.zig.zon` (only if truly needed; no packages expected), `src/main.zig`, `src/lib.zig`, `src/app/bootstrap.zig`, `src/core/{ids,time,random}.zig` minimal, `src/observability/log.zig`, `tests/support/{temp,process,fake_http}.zig`, CI config and scripts under `scripts/`.

**Engineering tasks**

- **0.1 Pin toolchain and CI.** Add `.zig-version`/equivalent and CI matrices for Linux and macOS with Zig 0.16.0. Cache only the compiler/global Zig cache; CI runs `zig fmt --check`, `zig build`, `zig build test`. Record exact compiler version in `--version` output.
- **0.2 Build graph and test harness.** Implement the illustrative build in §2.1; add a tiny real unit test and an integration binary-spawn test. Create hermetic temporary directory helpers that allocate unique homes/workspaces, set env for child processes only, and clean up; build a loopback fake HTTP server helper and a scripted model/SSE response helper skeleton. Confirm tests run offline and in parallel without sharing `$FREEHAND_HOME`.
- **0.3 Ownership/leak harness.** Decide the production allocator wiring from `init.gpa`; add test helpers that fail on leaks/bounds. Add an arena/`defer` example test and a `std.Io.Mutex` lock/unlock helper pattern with explicit `io`; do not build a global wrapper that hides `io`.
- **0.4 Transport/streaming probe.** In a test module, use `std.http.Client` with `io`/allocator against the fake server to verify: POST JSON, chunked/SSE body incremental reads, response head/status/headers, abrupt close, cancellation of a running request Future via the owner, redirect/limit behavior as configured, proxy env behavior if std supports it, custom CA/native cert loading path, and HTTP/1.1 keep-alive. Record limitations and decide whether ADR-007 remains accepted or needs a libcurl transport adapter task.
- **0.5 Process/PTY probe.** Verify `std.process.spawn(io, ...)` with pipes, cwd/env, `process_group`/`pgid` or POSIX fork/setpgid fallback, TERM→KILL group cleanup, timeout/cancel/reap, and PTY allocation/resize on Linux/macOS. Record whether platform code uses std spawn options or a small fork/exec adapter (no secret/untested assumptions).
- **0.6 JSON/format probe.** Compare `std.json` output with representative the reference `tests/golden` exports/config/auth/transcript files; identify Python-style formatting differences (indent, newlines, Unicode escaping, float formatting, ordering). Produce a test-backed plan for the v1 formatter (Phase 1). Confirm `std.crypto` SHA-256/random/base64 output for known vectors.
- **0.7 Logging/version/config path skeleton.** Implement bounded log record writing to stderr and a file path supplied by caller, version constants from build options, home-path resolution honoring `FREEHAND_HOME`, and read-only “settings file exists but cannot be parsed” setup. No runtime config merge beyond what Phase 1 will type.
- **0.8 Reference guard and baseline scripts.** Add a check that the reference tree is untouched; document the external `CARGO_TARGET_DIR` command for baseline tests. Copy needed golden fixtures (with provenance note) into `tests/conformance/fixtures`; do not alter originals.

**Deliverables**

- Building binary and test executable under Zig 0.16.0.
- Working hermetic test harness, fake HTTP/SSE server helper, process helper, fixture corpus location.
- Written probe results (short document/issue) for 0.4–0.6 with ADR status changes if needed.
- CI running format/build/tests; no credentials.

**Tests required**

- Build smoke/version test; temp-home isolation tests run in parallel; leak-check test; process pipe/env/cwd smoke; fake HTTP POST; SSE/chunked incremental parse smoke; cancellation probe; JSON golden-format comparison report converted to failing/expected tests where appropriate.

**Acceptance criteria**

- Clean checkout builds with one documented command and runs tests offline.
- Two tests can run concurrently with different homes without interference.
- Transport probe proves or refutes every capability required by DESIGN §13.4/§23.2 with evidence; any gap has an explicit decision and owner before Phase 2.
- Process probe proves timeout/cancel can terminate a child and a grandchild in the configured group on Linux/macOS.
- the reference tree is untouched.

**Risks and mitigations**

- *Std HTTP gap discovered early:* stop and decide fallback (narrow C transport adapter) now rather than letting provider code compensate. Keep all probes behind `transport` abstractions.
- *Probe scope expands:* timebox each, write findings, and do not solve every future feature in Phase 0.
- *Test flakiness/timeouts:* loopback random port helpers, bounded waits, event/condition-based synchronization rather than sleeps.

**Definition of done**

All global DoD criteria plus probe evidence and CI are present; no agent, provider, tool, TUI, or web functionality is claimed.

---

### Phase 1 — Core primitives and typed conversation model

| Field | Value |
|---|---|
| Depends on | Phase 0 |
| Unlocks | Phase 2 and all domain layers |
| Relative effort | L |
| Primary modules | `core`, `config`, `conversation`, `observability` trace/log values, `compat` formatter |
| Proposed work | None |

**Objectives**

1. Establish the ownership/error/event/budget/cancellation vocabulary used everywhere.
2. Implement typed conversation items, content blocks, tool calls/results, wire-extension preservation, estimates, and v1 JSON codecs.
3. Implement typed configuration with unknown-key preservation and FreeHand-compatible formatting/validation.
4. Implement an in-memory event stream with sequence and bounded subscribers, suitable for the runtime and later transports.

**Features to implement**

- IDs (`SessionId`, `TurnId`, `ToolCallId`, `AgentId`, `TaskId`, `ApprovalId`, `RaceId`, `Revision`), clocks/timers, secure random, retry jitter input, stable domain diagnostic types.
- `CancelToken` tree values and atomic state with coordinator-owned cancellation requests (no `Future.cancel` call from arbitrary threads yet; integration in Phase 3).
- `Shared(T)` immutable ref-count helper, arena helper, bounded queues/buffers; ownership test utilities.
- Typed config known fields/defaults, validation, unknown map, load/save through injectable file I/O; v1 Python-compatible JSON formatter; FreeHand config defaults mapping.
- Typed conversation model (DESIGN §9.2–9.4), canonical serialization/hash helpers, token estimate, fingerprints, provider-extension preservation, v1 transcript decode/encode, open-call pairing canonical hooks.
- Event envelope/sequence, typed core events, bounded subscriber queue, subscription removal; event ownership copy rules.
- Structured log/trace record values (writers arrive when files are needed).

**Modules affected**

`src/core/{ids,ownership,cancel,time,random,error,budget,events}.zig`, `src/config/{schema,defaults,settings}.zig`, `src/conversation/{model,codec,legacy_v1,estimate,edit,repair}.zig`, `src/compat/freehand_v1.zig`, `src/observability/{log,trace}.zig` data types, tests under `tests/unit` and `tests/conformance`.

**Engineering tasks**

- **1.1 Ownership primitives.** Implement `Shared(T)` with atomic refcount, allocator capture, acquire/release; test concurrent acquire/release and zero leaks. Implement arena helpers and bounded buffer types. Add a written ownership checklist in module docs. Avoid generic abstractions that hide allocator ownership; each type exposes explicit `deinit`.
- **1.2 Core values.** Define typed IDs/revisions, clock/time source (real via `Io`, fake via test module), random source, durations/deadlines. Error categories and diagnostic types from DESIGN §11; a `Diagnostic` must not depend on UI text. Budget structs/ledger primitives with atomic debit/reserve/release and overflow checks.
- **1.3 Cancellation tree.** Implement token parent/child registration under an owner/coordinator, idempotent `request(reason)`, downward propagation, completed-state checks, and an atomic fast-path readable by effect loops. Write tests for parent cancel, leaf cancel, double cancel, late child registration, and no dependency on a global flag. Leave scheduler Future integration to Phase 3.
- **1.4 Config schema/codec.** Type known settings from DESIGN/reference `config.rs` (`model`, provider, base, auth/key env, stream, reasoning, retries, budgets, workspace/bash limits, compaction, progress/status, shell env policy, accounts, etc.). Preserve unknown keys and `_doc`; implement validation errors with field paths. Implement v1 indented/escaped writer and compare against golden config/auth/session files; implement atomic-save interface as a port (real filesystem writer can arrive in Phase 5, but tests use temp files now).
- **1.5 Conversation model/codec.** Define `Item`, `ContentBlock`, `ToolCall`, `ToolResult`, `ReasoningPart`, `ExtensionPart`, `OwnedJson`; implement deep clone/free, snapshot creation, text extraction, open-call pairing algorithms with placement hooks, `truncateMiddle`, token estimates with image handling, canonical hashing/fingerprints. Implement v1 transcript decode/encode that preserves unknown fields/native JSON, with round-trip fixtures for Responses/Anthropic/Chat shapes. Do not implement provider request bodies yet.
- **1.6 Transcript edit diff/edit primitives (no live file watcher yet).** Implement typed diff/tokenization for image-view detection and “does this edit only add images/text” classification using canonical content; tests mirror `transcript.rs::viewed_images`/truncation behavior. Live adoption is Phase 5.
- **1.7 Events.** Implement event envelope with sequence assignment under an owner, typed payload union for every DESIGN §7.3 core event, bounded subscriber queues with coalescing policy hooks for deltas, slow-subscriber disconnect/resync signal, and journal projection data. Test ordering, no-use-after-free when subscriber retains copied payloads, overflow policy, and 100k event stress without leaks.
- **1.8 Compatibility formatter.** Finish README/metrics for Python-style number/Unicode formatting needed by v1 JSON; use property/differential comparisons against checked-in expected files where available, not an external Python dependency at test time. Keep it isolated: v2 canonical JSON uses Zig-native semantics unless explicitly versioned.

**Deliverables**

- Compiling typed library modules with unit/property tests and no runtime I/O except injected file ports.
- Golden round-trip tests for config/transcript/auth-like JSON fragments and formatter.
- Ownership/cancellation/event/budget test suites and docs.

**Tests required**

- Property tests for round-trip typed↔v1 JSON, unknown-field preservation, ordering/escaping/float formatting, Unicode truncation/estimates, image detection, call pairing, budget overflow, cancellation concurrency, shared refcount; leak checks. Deterministic event sequence/overflow tests.

**Acceptance criteria**

- Every DESIGN §9 type needed by Phases 2–3 has an implementation or a minimal stub-free alternative agreed in code review; no placeholder structs without use.
- v1 codec round-trips representative real transcripts byte-for-byte where formatting is compatibility-sensitive and semantically where raw spacing is not.
- Provider-specific extension fields survive decode→encode for all three provider shapes.
- Cancel/budget/event primitives pass multithreaded stress/smoke tests under the Debug allocator with no leaks/races detected by the chosen test tooling.

**Risks and mitigations**

- *Over-generalizing types before adapters exist:* keep only fields/shapes required by fixtures and DESIGN; add through adapter-driven changes.
- *Golden formatting complexity:* isolate formatter and use explicit tests, not scattered formatting calls.
- *Refcount bugs:* make `Shared` small, well-tested, non-copyable by convention, and avoid it where single ownership suffices.

**Definition of done**

Global DoD plus no provider/tool/runtime code yet; all core primitives are proven by tests and the v1 formatter risk from Phase 0 is closed.

---

### Phase 2 — LLM integration and provider conformance

| Field | Value |
|---|---|
| Depends on | Phase 1 (and Phase 0 transport/process probes as applicable) |
| Unlocks | Phase 3, later compaction/summaries/account calls |
| Relative effort | XL |
| Primary modules | `src/llm/*`, `src/transport_http.zig`, minimal `src/auth/credentials.zig`, provider fixtures/tests |
| Proposed work | None |

**Objectives**

1. Implement an incremental HTTP/SSE transport with limits, deadlines/cancellation hooks, and no credentials in traces.
2. Implement the provider-neutral request/response/stream/failure contract and all three existing provider profiles with fidelity to reference quirks.
3. Implement retry decorators over injectable clock/sleep and the typed failure classifier; verify every recovery signal needed later is recognized.
4. Prove provider behavior entirely with fixtures/fake servers, without an agent or real API key.

**Features to implement**

- HTTP transport port and `std.http` implementation (or approved fallback if Phase 0 requires it): streaming request body/response reader, content-type/event-stream handling, redirects, max head/body/frame, idle timeout, Retry-After parsing, cancellation, TLS/CA behavior, proxy setup, connection pool lifecycle.
- Incremental SSE parser and provider stream decoders for Responses, Anthropic Messages, Chat Completions.
- Request body builders/projectors for canonical conversation/tool specs/config/user/session IDs.
- Response digests, usage normalization, normalized statuses/refusals, tool-call captures/partial invalid reasons, vendor extensions.
- Failure classifier/recovery-signal flags and retry policy decorator: request/stream/connection layers, backoff/jitter/budget, 401 auth hook, oversized/empty/incomplete handling.
- Minimal credential resolver: env/session override/saved-key interface + `chatgpt` flag behavior using injected values; no real OAuth login yet.
- Content-addressed request snapshot capture for trace/tests (headers stripped of auth).

**Modules affected**

`src/llm/{gateway,types,sse,retry}.zig`; `src/llm/providers/{responses,anthropic,chat}.zig`; `src/transport_http.zig`; `src/auth/credentials.zig` (interface only); `src/agent/failures` equivalent under llm/classification; `tests/conformance/providers/*`, fake server helpers.

**Engineering tasks**

- **2.1 Transport implementation.** Build request/response streaming adapters over Phase 0 probe. Enforce limits and deadlines; classify connect/TLS/timeout/refused/closed/reset errors without strings; implement Retry-After seconds/HTTP-date parser; preserve headers needed for content-type/retry; ensure response body close on all paths. Test with fake server for chunked SSE and abrupt close.
- **2.2 SSE parser.** Implement incremental CR/LF/comment/multi-data event parsing, final EOF event, bounded frame size, UTF-8-safe buffering (bytes may split codepoints across reads), and error on malformed/oversized frames. Test every split boundary and random chunk sizes.
- **2.3 Provider contract and profile registry.** Define `ModelRequestView`, `ModelResponse`, `StreamEvent`, `Usage`, `ModelFailure` + diagnostic detail, `ProviderProfile` operations (user/note/tool result, pair/strip/open calls, body/params, tools, stream, digest, usage, capabilities). Implement a provider selection registry by config; avoid `switch provider` in agent.
- **2.4 Responses adapter.** Implement request fields/defaults/flags (`instructions`, `input`, `tools`, `parallel_tool_calls`, reasoning summary/effort, store=false/include encrypted content, stream, prompt_cache_key, max output, model/account deployment). Implement sendable filtering/id stripping, SSE output-item ordering/terminal events, failure/error mapping, JSON fallback, digest preserving encrypted reasoning and text/calls, usage/cost fields. Cover ChatGPT route differences and session header behind config; refresh is a hook, not implemented auth.
- **2.5 Anthropic adapter.** Implement system prompt separation, user image conversion/data URLs, tools/input_schema, adaptive-thinking model gates and old-model behavior, max token defaults, tool_choice parallel disable, cache_control/breakpoints from request history, direct HTTP headers/URL. Implement snapshot stream accumulator for message_start/content blocks/text/thinking/signature/tool JSON/citations/usage/message_delta/stop; missing stop reason → interrupted; refusal/incomplete normalization; request-end history bounded to last three. Preserve SDK-style error body serialization used in trace tests.
- **2.6 Chat adapter.** Implement message system+conversation projection, tool schema wrapping, stream options and 400 fallback retry, target host/model classification, effort/thinking field mappings, reasoning replay policy (`send_reasoning` auto/true/false), Mistral ID rewriting, OpenRouter session/cache markers, Gemini/vendor extra fields on tool calls, interleaved reasoning gates. Implement stream merge of text/reasoning/reasoning_details/tool_calls by index, finish reasons, [DONE]/completion checks, JSON fallback, usage normalization.
- **2.7 Failure classifier and retry decorator.** Encode the DESIGN §11.2 table as typed predicates over `FailureDetail` plus narrow tested text-only recognizers where APIs are unstructured (context/image/unpaired/reasoning/effort/usage codes). Implement `RetryPolicy.plan(failure, attempt counters, budget, config, now, jitter)` as a pure value; decorator executes sleeps via injectable sleeper/cancel hook and emits retry events. Test every recovery action signal and no-retry cases; localhost refused special handling and unbounded connection policy configurable.
- **2.8 Credentials interface and request authorization.** Implement precedence decisions with injected env/key-store values and provider `planSigns` rules (default Responses host only, key env/gateway checks, session override). Never let a provider read env/store directly; it receives resolved header/token/`chatgpt` flag from gateway. Add tests that trace/request snapshots contain no Authorization header/secret.
- **2.9 Provider conformance harness.** Build fixture format (HTTP status/headers/body/chunk splits + expected semantic events/final digest/failure/recovery flags). Add representative fixtures for each provider quirks from reference tests (`providers` unit tests) plus split-boundary and cancellation cases. Add opt-in live smoke harness design/docs but no CI dependency.

**Deliverables**

- Provider library that can execute a typed request against a fake server and return `ModelResponse`/typed failure while emitting semantic stream events.
- SSE/HTTP transport with tests; provider profile registry; pure retry planner/classifier; fake credential resolver.
- Fixture corpus and test report covering all three providers and failure/recovery matrix.

**Tests required**

- Golden request-body tests for each provider/profile/config (ordering where compatibility requires); stream decoder fixtures split at arbitrary boundaries; fake-server integration for headers/status/404/500/429/401/stream drop/oversize/JSON fallback/Chunked/SSE; cancellation during connect/head/stream and idle timeout; retry schedule/budget tests with fake clock; credential precedence/no-leak tests. No real network/credentials.

**Acceptance criteria**

- All existing provider behavior represented by the reference `src/providers` tests has a passing Zig test/fixture or a documented incompatibility accepted by an ADR.
- A typed conversation can be submitted to each provider fake server and decoded to canonical items with correct calls/text/usage/status.
- Cancellation of an in-flight stream completes promptly and leaves no leaked reader/connection/future.
- Every row of DESIGN §11.2 has at least one classifier/recovery-signal test.
- HTTP/TLS transport meets the Phase 0 decision; any fallback adapter is behind the port and not yet required unless proven.

**Risks and mitigations**

- *Provider quirks are numerous:* fixture-first porting from reference tests; do not simplify to a lowest-common wire model.
- *Retry logic becomes entangled with adapters:* keep policy/classification outside adapters; decorators compose.
- *Std HTTP lacks feature:* Phase 0 gate already identifies; fallback transport task can proceed without provider rewrites.
- *Unknown live API changes:* opt-in smoke tests and easily updated profiles; compatibility baseline is reference behavior.

**Definition of done**

Global DoD plus provider test fixture corpus, transport decision closed, and no agent/tool code yet. Credentials OAuth/account storage remains Phase 5; static/injected credentials are sufficient here.

---

### Phase 3 — Agent runtime, scheduler, and basic session state

| Field | Value |
|---|---|
| Depends on | Phase 2 |
| Unlocks | Phase 4 end-to-end tool execution and all higher phases |
| Relative effort | XL |
| Primary modules | `scheduler`, `agent/{engine,turn,recover,context,status}`, minimal `session/{store,lease,journal,recovery}`, `observability/trace` writer, test-only tool executor |
| Proposed work | None |

**Objectives**

1. Implement the bounded scheduler/effect executor over Zig 0.16 `Io.concurrent` futures with deadlines, class/global limits, cancellation coordination, and injectable test controls.
2. Implement the single-agent turn state machine against provider/tool/session ports, including stop conditions, recovery actions, notes/status, empty-reply handling, queued inputs, and interruption semantics.
3. Implement enough v1 session persistence/lease/journal to run and resume a deterministic single-agent session; Phase 5 hardens and extends it.
4. Provide a deterministic test harness proving the loop without OS/network timing dependencies.

**Features to implement**

- Scheduler logical jobs/effects, permits/limits, deadline/timer selection, Future ownership, cancel requests, completion mailbox, shutdown/drain, injectable scheduler test driver.
- Effect adapters for model calls, fake tool calls, sleeps/timers; completion delivery serialized to owning agent.
- Agent instance/turn state machine per DESIGN §14; snapshot-based commits through a SessionStore port; single-writer lease port; suspension while awaiting effects.
- Turn preparation/loop/recovery evaluator/internal notes/status line/usage/cost accounting into meta; empty-response retries, incomplete note, stop conditions.
- Transcript edit candidate adoption port and last-good restore/recovery hooks (actual file watcher/integration Phase 5).
- Minimal v1 session layout create/load/commit/meta/journal/last-good; basic nonblocking lease; test-only in-memory equivalents.
- Trace writer recording exact request snapshots/digests/edits/notes from observer hooks.
- Deterministic test model/tool/clock/session fixtures.

**Modules affected**

`src/scheduler/*`, `src/agent/*`, `src/session/{store,lease,journal,recovery}.zig` minimal, `src/observability/trace.zig`, `src/conversation/edit` integration, `tests/support/scheduler`, `tests/agent/*`.

**Engineering tasks**

- **3.1 Scheduler core.** Implement queues/limits/permits, `Io.concurrent` submission with configured limits, coordinator-owned `Future.cancel`, deadline timers via `Io.Select`/verified mechanism, cancellation reasons, shutdown. Avoid `Io.async` inline fallback for blocking work. Provide a deterministic in-process test scheduler that runs jobs in explicit order and can advance fake time/cancel at chosen points. Test ConcurrencyUnavailable, queue full, cancel before/during/after, deadline, repeated cycles/leaks.
- **3.2 Effect boundary.** Define owned/transferable effect requests/results; model effect copies/ref-counts snapshot and calls gateway; sleep effect; test tool effect. Ensure no stack/arena pointer crosses into a Future task; coordinator applies cancellation; worker observes token via I/O cancellation points/checks. Add a real-I/O stress smoke with fake slow servers (small).
- **3.3 Agent state machine.** Implement states/transitions and step orchestration without blocking inside UI. Inputs: turn request, snapshot handle, config, inbox, notes. Steps call scheduler effects and resume via owned completion messages. Enforce one active transition per agent. Property-test state legality (no tool result before call, no commit after terminal without outcome, cancellation idempotent).
- **3.4 Turn loop parity.** Implement all stop conditions and order from DESIGN §14.4: max turns/cost, context threshold hook, model call/recovery, refusal, account, empty replies x3, incomplete note, calls sequential in order, results append, mid-turn edit hook, notes/status line, reply vs done statuses. Use explicit `TerminationPolicy`/status map so v1 strings are output at boundary only. Test scripted scenarios with exact event/order/status assertions.
- **3.5 Recovery evaluator.** Implement pure decision table (retry, auth refresh stub, compaction stub port, restore last-good, repair calls, strip images/reasoning, stop) with one-shot guards and context flags. Integrate `conversation/repair` and edit acceptance. Tests cover every DESIGN §11.2 row; providers only return typed failures.
- **3.6 Conversation commit/session port.** Define `SessionStore`/`Lease`/`Clock` ports. Implement a minimal file-backed v1 store: create session dirs/files, load/save state/meta/transcript with atomic write helper, append journal/harness activity, lock via Phase 0 process lock, hold lease across turn commit. Keep scope to what runtime needs; Phase 5 extends fork/list/export/migration. Test stale lock/reload and partial-write recovery basics. Implement in-memory store for deterministic tests.
- **3.7 Trace writer.** Hook gateway sending/response/stream summary/edit/notes into content-addressed blobs + index under `$FREEHAND_HOME/trace`; provide read/verify subset from reference `calltrace` as tests. Do not store Authorization headers. Minimal writer enough for runtime; CLI Phase 6.
- **3.8 Context/status basics.** Assemble system prompt text from injected `prompt.md`/default, basic note placement via provider profiles, progress/status stubs as data, token accounting/context estimate baseline from usage. Full environment/AGENTS/skills/MCP context arrives Phase 5; use empty injection now.
- **3.9 Interruption and crash state.** Implement interrupt token path that cancels effect, closes open tool calls with interrupted results, optionally retains partial assistant item per application policy, records status/meta. Implement crash marking (`last_error`) and load-state repair of open calls. File transcript edit/watch actual integration deferred Phase 5; interfaces tested with edit candidates.
- **3.10 Deterministic scenario harness.** Build fake model (scripted responses/stream/failure), fake tool, fake clock, in-memory store; record event/transaction traces. Add real integration smoke with loopback fake provider and test tool that returns text (not shipped as product tool).

**Deliverables**

- Working scheduler/effect runtime with cancellation/deadline tests.
- Typed single-agent engine executing scripted multi-step turns and committing v1-compatible basic session files.
- Recovery decision table, status/counters/accounting, minimal trace writer, deterministic scenario harness.
- No public full CLI/TUI yet; a test-only/dev runner may execute a fake-model turn.

**Tests required**

- Scheduler deterministic suite + real-I/O stress smoke + leak checks.
- Agent state machine/property tests; every stop/recovery/empty/incomplete/interruption scenario; queued input delivery/return; edit acceptance at between/mid/before phases using port; max turns/cost/context.
- Basic session atomic write/load/resume/crash test using temp dirs; trace record/verify subset; no secret leakage.

**Acceptance criteria**

- The same scripted sequence always yields identical event sequence, committed item list, counters, status, and transcript hash semantics (given fixed clock/IDs).
- Cancellation never leaves a running future, pending permit, or open tool call after the completion barrier; no memory leaks in stress loops.
- A session can be interrupted, reloaded, and resumed with unanswered calls repaired; no tool is re-executed during repair.
- Runtime failures are typed values; no user-formatted text is produced inside agent/scheduler/provider logic.
- 8 logical agents/effects (test-only) share configured limits without thread growth beyond scheduler configured concurrency.

**Risks and mitigations**

- *Scheduler/future cancellation complexity:* implement minimal correct coordinator first, test with deterministic scheduler, then real Io stress; do not add multi-agent features here.
- *Agent class grows god-object-like:* keep ports/small structs; turn loop, recovery, context, status, compaction orchestration in separate files with pure helpers.
- *Persistence scope creep:* Phase 3 only supports runtime needs; full lifecycle/recovery/edit/compaction lands in Phase 5.
- *Timing flakiness:* deterministic fake scheduler for logic; real I/O tests only for integration with generous deadlines and explicit conditions.

**Definition of done**

Global DoD plus scripted headless-like engine runs and cancellation/session recovery proofs. No claim of usable bash/TUI/web parity yet.

---
### Phase 4 — Tools, process execution, permissions, and hooks

| Field | Value |
|---|---|
| Depends on | Phase 3 |
| Unlocks | Phase 5 end-to-end sessions, Phase 6 headless/TUI, all proposed tool work |
| Relative effort | XL |
| Primary modules | `tools/*`, `process/*`, `workspace/{root,path,walk}`, `permissions/*`, `hooks/*`, `app/headless` minimal |
| Proposed work | Registry/framework is foundational; typed additional built-ins are deferred to Phase 10. Permission engine baseline includes proposed modes/rules, but default is legacy compatibility. |

**Objectives**

1. Replace test tools with the real, parity-preserving `bash` tool backed by a cancellable process runner, workspace handling, output spooling, env policy, and hooks.
2. Implement the composable tool registry/validation/execution/result pipeline with security boundaries and model-correctable tool errors.
3. Implement runtime permission decisions, approval records, redaction, and the explicit `legacy_compat` profile; noninteractive approval policy is denied/requires explicit preauthorization until UI arrives.
4. Prove a real headless turn end-to-end against a fake provider, using environment API-key credentials only.

**Features to implement**

- `ProcessRunner`: spawn argv/shell, cwd, explicit environment, stdin null, stdout/stderr capture to spool with bounded memory/ring, exit/signal/timeout/cancel, POSIX process-group/session setup, TERM grace → KILL, reaping, fd/resource cleanup.
- `WorkspaceRoot`/path validation for typed tools and process cwd: safe component handling, symlink/no-follow rules, root capabilities, bounded walks; spool/log capability separate from user workspace.
- Tool registry/descriptors/schema/tool-call parsing/validation; executor pipeline stages and outcomes; artifact/output normalization/truncation; `bash` descriptor/schema and behavior; unknown/invalid tool results.
- Shell env policy filter (inherit all/core/none, excludes/include-only/globs, set; explicit non-security note), `FREEHAND_SESSION` injection.
- Permission modes/rules/capabilities/precedence; legacy compat mapping; approval broker interface (request/decide/timeout/cancel), exact call-digest binding; baseline redactor for registered secrets and common token patterns.
- Hook config loader (global settings only), bounded `sh -c` runner with stdin JSON/timeout/env, `session_start`, `pre_tool`, `post_tool`, `post_turn`, compatibility aliases for `pre_bash`/`post_bash`/`on_session_start`.
- Minimal headless entry point (`-p TASK` text only, environment API key) as the first real end-to-end path; full flags/JSON/TUI arrive Phase 6.

**Modules affected**

`src/process/{runner,group}.zig`, `src/workspace/{root,path,walk}.zig`, `src/tools/{registry,spec,validate,executor,result}.zig`, `src/tools/{bash,shellenv}.zig`, `src/permissions/{policy,engine,approval,redact}.zig`, `src/hooks/{config,runner}.zig`, `src/app/headless.zig` minimal, tests under integration/security.

**Engineering tasks**

- **4.1 Process runner and process groups.** Implement spawn using verified `std.process.spawn(io, ...)`/POSIX adapter; construct argv/env/cwd explicitly; pipes to caller-provided writers; enforce output/total limits; asynchronously wait/timer/cancel. POSIX creates new session/process group; timeout/cancel sends group signal, grace wait, KILL, reap. Capture exit code/signal/timeout/cancel cleanly. Test grandchild killing, background/daemon limitations, fd leaks, stdin null, binary/large output, cancellation before/after spawn, and repeated leak loops.
- **4.2 Output spooling.** File naming under session `log/outputs` (`tNNN_cK.txt` compatibility), pre-write preamble if v1 output expected, stream stdout+stderr, bounded ring for fast preview, read head/tail window, middle truncation by Unicode scalar/byte caps, footer formatting. Ensure full output persists and preview text matches reference golden cases. Add artifact reference/metadata type.
- **4.3 Workspace/path capability.** Implement root construction from a directory handle/absolute canonical path; relative path resolver; reject traversal/absolute unless capability allows; no-follow path walk for create/open/rename/delete; containment checks via dir handles; basic bounded `ls/glob/walk` primitives prepared for Phase 10. Security tests: `..`, `/etc`, prefix collision, symlinks escaping, dangling symlink creation/writes, FIFO/device skip, race attempts where testable. Process cwd uses root handle/path; clearly document that commands can still leave it without sandbox.
- **4.4 Tool registry/schema/validation/executor.** Implement immutable registry snapshot; descriptors with name/description/schema/side-effect/concurrency/capability; schema serializer to neutral JSON schema and provider profiles; two-stage validate/normalize. Executor takes call/snapshot/context, handles unknown tool, malformed JSON/missing fields/timeouts, permission decision, approval, hooks, execution, result normalization/redaction/spool, event emission; guarantees no side effect before allow/approval. Test pipeline with fake tools for every outcome (`ok`, `tool_error`, `denied`, `cancelled`) and malformed args never executing.
- **4.5 Bash parity.** Implement schema (required command/description, optional timeout_s), argument acceptance rules, shell discovery (`bash` then `sh`), `-lc`, cwd default/config, timeout config/default/range, process call, hooks block/observe, output footer/killed marker, error text on spawn failure. Run reference bash-related unit/PTY expectations as integration fixtures. Add setting for immediate-vs-grace kill; default decision recorded (DESIGN §15.6 proposes grace with compat option).
- **4.6 Shell environment and hooks.** Port `shellenv` semantics (fnmatch globs, inherit modes, default excludes when `ignore_default_excludes=false`, include_only, set). Mark non-security in docs/tests; never pass API keys recovered from auth store into child env. Implement hook config parsing from settings only, command/timeout constraints (default 15 s, max 120 s), JSON event schema, bounded stdout/stderr, pre-hook exit/timeout denial reason, post/observer hook non-blocking failure isolation. Tests with real shell/malicious config (bad JSON, missing command, timeout, output spam).
- **4.7 Permissions baseline.** Define modes/rules/capabilities/decisions from DESIGN §19.2. Implement deterministic precedence (deny > ask > allow > mode), scope intersection for future child agents, rule matching over tool name/path/workdir/side-effect (not shell command parsing as a security guarantee). Map default/no-policy sessions to `legacy_compat`: bash allowed under original trust gate, no false confinement; typed tool roots enforced. Approval broker creates records keyed by call digest and blocks/returns decision; headless without approver denies `ask` unless explicit preauthorization policy is provided; journal approval decisions. Tests for precedence, child subset later, digest reuse denial, noninteractive fail-closed.
- **4.8 Redaction.** Secret wrapper/redactor with registered active secrets and patterns (Bearer/API key query/common forms); integrate before journal/log/event/spool persistence where feasible. Test direct secret values and header removal; document transformed/encoded-secret limitation. No secrets in argv/env by default.
- **4.9 Minimal headless path and integration.** Wire CLI `-p TASK` (single task, env key, provider defaults) through app/service/engine/store/tool pipeline. Use Phase 3 minimal session store; output final reply stdout, activity stderr, exit code/status mapping. Against loopback fake model, run a turn that calls bash (`echo`, timeout, output truncation) and verify transcript/trace/journal. Add dev-only tool tests for unknown tool/invalid args.

**Deliverables**

- Real bash tool, process runner/spooler, workspace/path primitives, registry/executor/validator, permissions/approval/redactor, env policy, hook runner.
- Minimal but genuine `zhand -p` headless turn with API-key/env credentials and real bash.
- Security/process integration suites and updated ADRs if behavior defaults differ from reference.

**Tests required**

- Process: timeout kills descendants/background, cancellation/reap, output limits/spool preview, env/cwd, exit/signal; real shell only in integration; no leaked children/fds.
- Tools: schema/golden tool specs per provider projection, validation matrix, unknown tool, JSON truncation, blocked hook, approval/deny/cancel, parallel-call sequential parity, spool artifact.
- Permissions/path/redaction: traversal/symlink corpus, precedence property tests, noninteractive ask denial, secret values absent from outputs/logs/events.
- Minimal headless fake-server test: text reply, tool call + result, invalid tool call recovery, max turns/cancel/signal; compare transcript/meta/event statuses with expected v1 semantics where applicable.

**Acceptance criteria**

- A fake provider requesting `bash` causes the real command to run only after validation/authorization and its result is appended in provider-native shape; full output file and bounded model preview meet limits.
- Timeout and cancellation end the child and a deliberately spawned descendant in tests within grace+bound, with no zombie/leak.
- No file/path tool capability bypass through symlink/traversal corpus; `legacy_compat` is clearly reported as unsandboxed.
- Hooks/env behave per existing tests; secrets are not sent to child env or stored logs by default.
- `-p` works with no credentials if fake server allows none / uses explicit API key env, and fails cleanly with missing credentials without making a request.

**Risks and mitigations**

- *Process/signal portability and cleanup:* isolate in `process/group`, real-process tests, explicit reaping, avoid global signal handler coupling.
- *Path security TOCTOU:* use directory-handle operations; do not claim bash confinement; defer OS sandbox to Phase 10.
- *Permission UI missing:* fail closed for `ask`, keep defaults compatibility so headless behavior doesn’t silently change; full approval UX Phase 6/7.
- *Bash behavior drift:* golden compare output/truncation/exit metadata and keep compat settings where grace kill differs.

**Definition of done**

Global DoD plus real headless turn with bash succeeds against a fake provider; security/process gates pass; no TUI/web claimed.

---

### Phase 5 — Sessions, context, recovery, compaction, and accounts

| Field | Value |
|---|---|
| Depends on | Phase 4 |
| Unlocks | Phase 6/7 and all reliable multi-turn use |
| Relative effort | XL (split internally into 5A session/context and 5B accounts/catalog if staffing allows) |
| Primary modules | `session/*`, `context/*`, `agent/compaction`, `agent/recover` integration, `auth/*`, `connections`, `models`, `export`, `stats`, `trace` completion |
| Proposed work | None; persistence/security fixes that strengthen v1 behavior are allowed if observable v1 semantics preserved |

**Objectives**

1. Replace Phase 3's minimal store with the full session lifecycle: revisioned atomic persistence, leases, fork/list/delete, crash recovery, last-good transcript, live transcript-edit adoption, journals and traces.
2. Implement full context assembly (environment, instructions, skills, MCP note), compaction, exports/timeline reconstruction, stats backends, and v1-compatible formatting.
3. Implement accounts: OAuth PKCE login/refresh/logout, saved API keys/session override, connection profiles/gateway routing, model refresh/catalog sync/context windows; keep secret handling hardened.
4. Preserve and test v1 goldens/crash cases before UI work consumes them.

**Features to implement**

- Session store lifecycle: create/list/find by cwd/prefix/fork/delete/set title/export data; metadata/milestones; atomic temp-fsync-rename; revision/CAS; process lease compatibility; archive/retention basics; session search bounded.
- Crash recovery: running/stale state marking, last-good restore, open-call repair, notes/returned inbox behavior, `last_error.txt`; concurrency conflict handling.
- Live transcript edit adoption: hash/revision watcher at all original points, tail semantics, candidate validation, diff/event/journal/trace/estimate updates, pending acceptance/revert on 400, conflict-safe replacement/compaction abort.
- Context builder: environment block (OS/cwd/shell/date/git root), personal/project AGENTS/CLAUDE files, trust gating, skills front matter/discovery/path listing, MCP note generation, truncation limits, interactive suffix/prompt placeholders.
- Compaction: settings/threshold/reserve/keep recent/model overrides; prepare/cut/split; summary requests without tools; validate/non-reducing rejection; archive; trace edit; concurrency/edit guard; events/journals/accounting.
- Trace full writer/reader/verify/replay/edit/cache-point markers, CLI-ready data; export timeline/Markdown/HTML with stored CSS/assets/images/compaction notes; stats aggregation for zhand/FreeHand/Codex/Claude logs and pricing.
- Auth store: auth.json layout/modes/lock, OAuth PKCE loopback callback/state/nonce/ID-token checks/client ID rules/plan scope, token refresh rotation/margin/terminal errors, logout revoke; saved API keys precedence/session override; private host_id.
- Connections/profiles/gateway routes; model list refresh, Anthropic model pagination/API headers, models.dev catalog sync, context-window lookup, pricing tables/generated tables.
- Config reload/validation persistence through locked save; settings merge for new sessions and model overrides; profiles sync.

**Modules affected**

`src/session/{store,lease,journal,recovery,trace,export,stats,search}.zig`, `src/context/{builder,skills}.zig`, `src/agent/compaction.zig`, `src/auth/{store,oauth,keys,connections,models}.zig`, `src/pricing.zig`, `src/workspace` snapshot-independent helpers, tests/conformance/golden fixtures.

**Engineering tasks**

- **5.1 Store lifecycle, leases, revisions.** Implement full path layout/codecs using Phase 1 compatibility formatter; atomic commit with revision/CAS, unique temp cleanup, fsync policy, process lock/lease + diagnostic owner, read views. Create/list/info/find/fork/delete/title with safe ID/dir validation. Fork copies required files/snapshots/history, resets status/ownership/IDs correctly. Test multi-process contention, stale writer conflict, crash at each write/rename stage, ephemeral files, permissions.
- **5.2 Recovery and transcript edit integration.** Implement live digest/revision check and adopt/validate edits at before-call/mid-turn/between-turns points; maintain saved-length/tail semantics; journal/event/trace/estimate/image view diffs. Set `edited_pending`, update last-good only after accepted API call, restore on reject with note, detect stale conflict after compaction and abort appropriately. Recovery loader handles incomplete/truncated JSON/JSONL, invalid transcript → last good, interrupted status, open calls. Test all race orders with deterministic barriers.
- **5.3 Context builder and skills.** Port environment/instructions/trust/skills/MCP note semantics from reference, including simple front matter parser, directory precedence, truncation lengths and safe XML escaping as original. Inject trusted/project flag from policy/config; no sandbox claims. Keep MCP note source injectable (actual MCP client Phase 7). Unit/golden tests for paths/instructions/trust/skills/front matter; bounded file reads.
- **5.4 Compaction.** Implement settings validation/merging/model overrides/thresholds; prepare cut algorithm (call/result integrity, split-turn behavior); prompt construction/serialization for provider; summary model calls through gateway without user tools, limits/output caps/retry/auth; response completeness/nonempty/no-calls/no-refusal checks; replacement estimate reduction; archive/trace/edit/journal/event. Integrate threshold/overflow/recovery and manual service call. Golden/unit tests mirroring `compaction.rs` cases + concurrent edit abort + cancellation/budget effects.
- **5.5 Trace/export/stats.** Complete trace writer half (open/put/request/response/note/edit/writer) and reader/verify/rebuild for CLI; request content excludes auth. Reconstruct export timeline from journal/outputs/transcript; Markdown/HTML formatting exact against reference goldens for all fixture sessions (hidden/msg-only/broken/no-keyt/large); store images; HTML escaping/CSP-safe output. Implement pricing built-in/cache/session overrides/long-context rules and stats aggregation/report data. Add fixtures copied from reference tests; no code import.
- **5.6 Auth store and OAuth.** Implement auth.json read/defaults/locked saves 0700/0600 atomic; active account/record handling; host_id; API key save/delete; ChatGPT token refresh (margin, locking, rotated refresh/token fields, terminal error clears tokens/keeps registration, failed transport distinction), logout revoke and IDs retained. Implement login state machine/PKCE S256/verifier/state/nonce, loopback callback validation/first request only/timeout/denial/error, client ID/registration rules, ID-token claims validation (iss/aud/nonce/exp per existing code), exchange, account replacement rules. Test with fake auth server/browser callback as reference `tests/auth.rs` plus concurrent refresh lock.
- **5.7 Credential resolution integration.** Replace Phase 2 injected resolver with real Store/env/saved-key/session override; `planSigns` exact default-host/key/gateway/session-override rules; missing credentials problem messages at service validation; never attach ChatGPT token to gateway/custom host. Keep provider auth header-only; trace/log tests. Connection profiles materialize/activate/switch/default provider; gateway route model-family behavior and context window model overrides.
- **5.8 Model/catalog cache.** Implement models.json locked merge/refresh for Responses/Chat/Anthropic and models.dev sync (context/pricing), built-in context window fallbacks; helpers for sessions/models command data. Fake HTTP server tests for pagination/headers/merge/invalid data; no live network in tests.
- **5.9 Settings/profile persistence.** Implement locked read-modify-write with unique temp, unknown preservation, sync active connection, trust store key by repo/folder, validation errors that refuse to overwrite broken settings. `new_config` merge semantics/gateway route/model defaults/interactive defaults; compare with reference session config fixtures. Ensure title/config writes use atomic/revisioned path (no original direct-write race).

**Deliverables**

- Full working session service/store and recovery/edit/compaction with v1-compatible files and tests.
- Context blocks/skills/prompts, full trace/export/stats data, auth/OAuth/keys/profiles/models services with fake-server tests.
- Expanded conformance fixture suite for sessions/auth/exports/compaction.

**Tests required**

- Golden sessions list/export/trace/stats outputs; file round-trip and formatter; crash/fault injection at all commit boundaries; multi-process lease/CAS; edit-before/mid/after/compaction races; compaction prepare/no-tool/refusal/archive/reduction; trust/skills/front matter/context block; OAuth fake server/callback/refresh/lock/revoke/ID token/client ID; key precedence/session override/no leakage; catalog/refresh/merge; config merge/gateway/unknown preservation.

**Acceptance criteria**

- All existing session/export/trace/stats/auth unit/integration test intents in the reference `tests` and `src` pass against Zig using checked-in fixtures or fake servers.
- A crash injected at every step leaves either prior or new valid revision; two writers cannot both commit; stale writer gets conflict; transcript edits during compaction are preserved and compaction aborts safely.
- No API key/OAuth token appears in any persisted trace/log/event/export produced by tests.
- Compaction never runs tools, never cuts call/result, never installs a non-reducing summary, archives original items and updates counters.
- OAuth callback rejects forged state/nonce/wrong client ID and refresh locking rotates once across concurrent processes.

**Risks and mitigations**

- *Large phase scope:* split 5A (store/context/compaction/trace/export) and 5B (auth/profiles/models) with separate gates; both precede Phase 6 user-facing login/TUI.
- *Exact goldens/Python formatting:* use Phase 1 formatter, fixtures, and a compatibility adapter rather than sprinkling special cases.
- *OAuth security details:* port decision logic from reference with fake-server tests; never log tokens; security review before real use.
- *File locking differences:* revision/CAS in addition to advisory locks; tests with real child processes.

**Definition of done**

Global DoD plus parity backend data/services pass; minimal `-p` now uses full context/session/recovery/compaction; no full TUI/web yet.

---

### Phase 6 — CLI, headless JSON, inline TUI, and local commands

| Field | Value |
|---|---|
| Depends on | Phase 5 and Phase 4 |
| Unlocks | Phase 7 web server (uses CLI objects/services/commands), usable single-agent terminal product |
| Relative effort | XL |
| Primary modules | `src/app/{service,commands,headless,account_cmd,sessions_cmd}.zig`, `src/tui/*`, `src/context/usercommands.zig`, `src/auth` CLI wrappers, `src/tracecmd`, `src/stats` CLI |
| Proposed work | TUI approval dialog for permission modes is a proposed UX addition; default behavior remains compatibility unless Q2 resolved. Optional missing TUI features are deferred to Phase 10. |

**Objectives**

1. Complete the CLI argument surface and subcommands present in reference except `mcp`/`web` (Phase 7), with correct exit codes, help/version, resume/continue/fork, credential/model/session/trace/stats/skills commands.
2. Complete headless `-p` modes including `-p -`, text stderr/stdout split, `--json` NDJSON schema 1 with events/final result, runtime container mode, hook/post-turn behavior, and credential checks.
3. Implement the full inline TUI architecture from DESIGN §20 preserving existing interaction and terminal behavior, plus approval prompts for the new permission engine.
4. Implement user commands and local skill/command menus, session pickers/replay, editor history/paste/width/Markdown, and PTY tests.

**Features to implement**

- CLI parser (flags/inline values/choices/error messages/help per command), command dispatch, config preflight failure, provider/openai-chat required args check, credentials checks, SIGINT scoping, version/usage.
- Headless runner: new/resumed/forked sessions, overrides pinned rules (ignore provider/base/key env on resumed session with warning), task/context block/task.md, hooks, text/NDJSON output, result line/schema/session id, exit code mapping, interrupt/crash/login errors, stdin task.
- Subcommands: `login`/`logout`/`status`/`models` (provider/sync/catalog URL), `sessions [list/export/rm]` flags/html/output/yes, `trace [ID] [--request/--verify/-o]`, `stats [--days/--by-model]`, `skills`; `runtime` container mode and crash marking. `mcp`/`web` dispatch added Phase 7.
- TUI terminal adapter/input decoder/editor/width tables/Markdown renderer/reducer/renderer/presenter/commands/pickers/approval dialog; inline scrollback layout, live activity/input/footer/context bar/cost.
- Slash command set/aliases/user commands/skills list/`!` shell sharing/`@` file index/history/trust prompt/paste placeholders/Ctrl-R/editor handoff/session resume/fork/new/rename/export/copy/context/model/effort/thinking/theme/status/usage/quit.
- Queue mid-turn messages/unqueue/returned; Esc/cancel preserving partial text; tool cards/retries/compaction/edits/refusal/retry; resume replay with earlier-step marker; config writes through service locks.
- `_oneshot` helper only if needed for web next-title in Phase 7; no TUI auto-title parity requirement.

**Modules affected**

`src/cli/*` or `src/app/{cli,commands,headless,*_cmd}.zig`, `src/app/service.zig` final facade, `src/tui/{terminal,input,editor,width,markdown,state,render,commands}.zig`, `src/usercommands` under context, `src/observability` signal/wakeup integration, `tests/tui`, CLI/conformance fixtures.

**Engineering tasks**

- **6.1 Application service facade.** Finalize typed operations used by all interfaces: open/create/fork/session list; submit/queue/approval/cancel; subscribe/resume; config get/patch; compact/context/export. Ensure interfaces never construct Agent directly. Add command/result DTOs and error mapping; tests calling facade in-process.
- **6.2 CLI parser/dispatch.** Port every flag/subcommand/usage/help/default validation from reference CLI and account/sessions/trace/stats/skills commands; preserve stdout/stderr/exit codes. Add `--approval-policy` only as an explicit extension if approved in Q2; default parity. Tests table-drive parse success/failure and help text essentials; no clap-style dependency.
- **6.3 Headless text/JSON.** Implement new/resume/fork flows, first-run context/task.md, credential/check before request, hooks attach/post_turn, output buffering semantics, NDJSON schema 1 event mapping (`session`, `text`, `reasoning`, `model_call`, `tool_start`, `tool_end`, `context_edit`, `retry`, `compaction*`, `result`), stdout-only final for text mode, errors to stderr/result. Golden tests from reference `cli/print.rs`/JSON event tests and fake-server E2E; interruption exit/status and cancellation cleanup.
- **6.4 Runtime/container mode.** Implement `zhand runtime` using `$FREEHAND_SESSION`/default, injected prompt/config/task, crash recording on early stop, SIGINT translation. Test crash reason/result file and no interactive assumptions.
- **6.5 TUI core primitives.** Implement terminal raw-mode/cleanup (cursor/paste/color/OSC background where available), incremental key/paste decoder, UTF-8 editor with layout/history/kill/yank/word/soft-wrap/CJK/`$EDITOR`, generated width tables/tests, safe Markdown renderer/sanitizer. Unit tests pure; PTY tests restoration/split reads/resize.
- **6.6 TUI reducer/render/presenter.** Implement typed event->view reducer; scrollback emission; bottom live region/activity/queue/input/menu/footer/context bar/cost/usage; tool card state by call ID with bounded live tail; approvals serialized dialog; pickers; notices; turn boundaries. Coalesce deltas without blocking input; no raw model control sequences. Snapshot tests different sizes/colors/modes plus PTY full-turn/stop/resume/queue tests.
- **6.7 Commands and session navigation.** Implement built-in slash commands/aliases and usercommands/skills expansion, `@` index, `/copy`/export/context editor, model/effort/thinking/theme changes through service/config, session new/fork/resume/rename, `!` shell sharing/status, trust prompt and skills/mcp lists (MCP list can show configured servers before client Phase 7). Clearly retain original unported commands (`/diff`, `/undo`, rewind, in-session login) as typed “not available” until Phase 10 rather than fake them. Preserve original pause/busy command rules and queued input behavior.
- **6.8 Local commands (auth/sessions/trace/stats/skills).** Wire service backends to CLI output/format goldens; login browser/device text callbacks, loopback wait, key prompt handling, logout/status/models; sessions export/delete/list; trace verify/request; stats days/by-model. Tests fake auth server/browser opener and golden outputs.
- **6.9 Permission approval UX.** TUI modal shows tool, redacted args, rule/reason, workspace, timeout; Approve once/Deny choices; serialize across calls; cancellation ends wait; headless ask remains fail-closed unless explicit policy. Add tests. Changing default mode is deferred to Q2 decision and release note.
- **6.10 PTY/conformance suite.** Port existing TUI test intents (full turn, Esc stop, queued message, slash/file completion, resume, CJK, colors, terminal restore) using a virtual terminal harness. Run against fake provider/process shell. Ensure no timing-only flakiness (wait conditions).

**Deliverables**

- Complete terminal product surface: CLI/help, headless text/JSON, runtime mode, local commands, interactive TUI with approvals and user commands.
- PTY test harness and passing parity scenarios; CLI/NDJSON goldens; auth command tests.
- Updated docs for any proposed approval behavior; v1 defaults unchanged unless decision logged.

**Tests required**

- Parser/help/exit-code tables; headless text/JSON golden + fake-provider E2E incl resume/fork/overrides/credentials/signals; runtime crash/container; account fake OAuth/key flows; sessions/trace/stats/skills golden outputs; TUI pure editor/width/input/Markdown/reducer/render tests and PTY full-turn/stop/queue/resume/CJK/colors/restore; approval prompt allow/deny/cancel/noninteractive deny; queued message returned on failure/cancel.

**Acceptance criteria**

- Original TUI scenarios represented by the reference `tests/tui.rs` and CLI print tests pass in Zig with fake models; `--json` schema 1 event names/order/final result match required fixtures.
- Headless uses stdout only for final reply/events and stderr for activity; exit statuses match reference conditions; no raw error debug names leak.
- PTY tests prove terminal modes/cursor/paste restored on all tested exits and cancellation affects only the current turn.
- No TUI/web code accesses Agent/store files directly; all mutations go through services and honor locks/revisions.
- Approval `ask` cannot proceed without an explicit decision; `legacy_compat` behavior is clearly reported.

**Risks and mitigations**

- *TUI scope/Markdown fidelity:* use tested safe subset initially; md4c decision via Q13/ADR-017, renderer interface prevents rewrite of state.
- *CLI behavior drift:* table/golden tests ported from reference; preserve wording/exit code where scripts depend on it.
- *Approval UX changes behavior:* keep `legacy_compat` default pending Q2; feature flag modes; document.
- *Flaky PTY tests:* condition waits, virtual screen, generous CI timeouts; keep pure reducer tests primary.

**Definition of done**

Global DoD plus complete CLI/headless/TUI parity without web/MCP; all existing terminal-facing flows demonstrated against fakes; no transport/web claim yet.

---

### Phase 7 — Web parity, workbench, MCP, snapshots, Git, and PTYs

| Field | Value |
|---|---|
| Depends on | Phase 6, Phase 5, Phase 4 |
| Unlocks | Complete single-agent parity (M4); Phase 8–10 application surfaces |
| Relative effort | XL (split 7A local services/MCP/PTY/snapshots and 7B web/workbench if staffing allows) |
| Primary modules | `src/mcp/*`, `src/daemon`, `src/workspace/snapshot`, `src/vcs/{git,worktree,flow}`, `src/process/pty`, `src/web/*`, `src/observability/suggestions` (oneshot), embedded assets, workbench service |
| Proposed work | None required; optional changed mechanism (in-process controller/scheduler with optional worker) must preserve API/event behavior |

**Objectives**

1. Implement all remaining original subsystems: MCP clients/CLI/persistent daemon, snapshots/undo/rewind/branch, Git flow/worktrees for human workbench, integrated PTY terminals, web server/auth/routes/SSE/workbench/static assets, model icons, next-message/title suggestions.
2. Serve the existing embedded browser application unchanged or with only explicitly necessary compatibility fixes; prove auth/security, event semantics, and workbench actions through integration tests.
3. Run the complete parity gate against the feature inventory/matrix and optional differential tests; declare single-agent parity independently of proposed features.

**Features to implement**

- MCP protocol client: stdio JSON-RPC handshake/list/call, streamable HTTP transport, configured servers from settings, CLI `mcp list/add/remove/tools/call`, image/resource saving/bounds, error/timeout reporting, persistent stdio daemon (0600 Unix socket) and idle expiration; MCP context note into sessions (Phase 5 builder injection).
- Snapshots: shared Git-object store outside project repo, checkpoint/commit/diff/changes/undo/restore paths/preview/rewind/branch, exclusions/large generated files, safe path handling, overlapping-turn ambiguity rules, legacy compatibility where needed.
- Git flow: status/diff/log/branch/quick-action/commit/push/create-PR helpers, worktree create/merge-back, remote URL/branch policy, hardened Git invocation and missing-git/gh errors; human workbench operations.
- PTY terminals: allocation/spawn shell in workspace, read loop/scrollback ring/UTF-8 decoder, resize/write/close/owner lifecycle, cleanup; `web/terminal.js` compatibility. Terminal actions are human-only and permission-scoped.
- Web server: loopback bind/port/ephemeral, token/cookie, Host/Origin/Content-Type/constant-time auth, strict request limits/timeouts, keep-alive/bounded connections, routes for original APIs + static assets, SSE event streams, CSP/security headers, errors/status codes; compatibility event projection from typed bus.
- Web controllers/session integration: in-process default or optional worker process, sequence/since cursors, busy/elsewhere/queue/unqueue/interrupt behavior, image upload/storage/provider parts (limits/8), session create/fork/delete/pin/archive/title/export/PDF/context/config/model/auth/settings/connections/MCP/projects/search/commands/skills/model icons.
- Workbench: files tree/read/write/upload/download/mkdir/rename/delete/preview/open, search, trash, project/workspaces, scripts, advanced settings/connections, health, state revisions/JS bootstrap, usage/skills views; path authorization through workspace roots and auth checks.
- Suggestions/titles: `_oneshot` process path/ask-once model call for next-message prediction and auto-title, cancellation slots/cache, settings off switch; web integration only as original (TUI auto-title not parity).
- Embedded web assets generated at build from `web/` equivalents; preserve licenses/model icon generation/assets; page theme/NO_COLOR/CSP behavior.

**Modules affected**

`src/mcp/{protocol,client,stdio,http,daemon,catalog}.zig`, `src/workspace/snapshot.zig`, `src/vcs/{git,worktree,flow}.zig`, `src/process/pty.zig`, `src/web/{server,auth,routes,events,workbench,static}.zig`, `src/app/workbench_service.zig`, `src/suggestions.zig`/worker, `src/modelicons.zig`, `web/` assets copied/adapted, workbench node modules/JS tests if any, `tests/web`, `tests/mcp_cli`, `tests/sessions`.

**Engineering tasks**

- **7A.1 MCP client/protocol/transports.** Port protocol version/headers/session behavior, JSON-RPC IDs, stdio framing/buffering/stderr diagnostics/exit handling, HTTP JSON and event-stream responses, timeouts, tool list/call result text/image/resource mapping. CLI service and tests against fake stdio/HTTP servers copied from reference fixtures. Validate server names/config, env expansion, paired arguments parsing; keep config in global settings locked.
- **7A.2 Persistent MCP daemon.** Implement Unix-socket daemon path derivation, 0600 permissions/ownership/stale cleanup, request/response protocol, idle shutdown, client fallback if daemon unavailable, persistent vs per-call server policy. Tests: stays up between calls, concurrent clients, crash recovery, no arbitrary socket permissions.
- **7A.3 Snapshots/undo.** Port snapshot store algorithms with Git plumbing outside target repo (environment isolation, temporary index, exclusions, object borrowing/large-file skip), entries/checkpoint/finish/diff/undo/restore/restore paths/ambiguity checks, safety against symlinks/outside root. Use real Git temp repos tests from reference `snapshots.rs` and integrate session/turn/journal changes events.
- **7A.4 Git flow/worktrees/terminals.** Implement hardened Git runner (version/availability, no shell interpolation, `core.fsmonitor=false`, safe env, hooks policy) and status/diff/commit/push/PR/worktree operations; parse stable output with bounded sizes. Add PTY implementation/tests with split UTF-8/scrollback/resize/exit/close cleanup. Human workbench only; proposed race will reuse primitives later.
- **7A.5 Suggestions/one-shot.** Implement process/oneshot entry and in-process ask-once service with bounded context/timeout/cancel/slots/cache, clean title/next message, off setting. Fake model tests; no auto titles added to TUI unless product decision.
- **7B.1 Web server/security foundation.** Build bounded HTTP/1.1 server over verified std primitives; request parser with limits/timeouts; static embedded asset serving; loopback bind; token generation/cookie/secret compare; Host/Origin/Content-Type/auth middleware; error envelope/status mapping; graceful shutdown. Security tests ported/expanded from reference `tests/web.rs` (missing/wrong token, evil Host/Origin, form content type, bootstrap cookie, no token leaks in logs).
- **7B.2 Controllers/SSE/app service.** Implement controller/session registry and subscriptions over typed events, sequence/since reconnect/buffer/overflow, busy/elsewhere/lock detection, turn scheduling via scheduler (or optional worker protocol), queue/unqueue/steer-as-next-step semantics, interrupt scoping, post-turn hooks, config/title events, sync with CLI turns via leases. Verify original JS event expectations and auth message flow through fake model.
- **7B.3 Legacy routes and features.** Implement all original GET/POST/session actions needed by `web/app.js`/`workbench.js`: overview/sessions/projects/search/commands/settings/models/auth/connections/MCP/skills/workbench/file/git/terminal/trash/workspaces/usage/health/state/export/PDF/images/context/config/model/title/pin/archive/branch/rewind/undo/approval (new additive). Keep route compatibility tests and clear 404/403 semantics. `/api/shutdown`/background remain unsupported with explicit error until deferred decision.
- **7B.4 Workbench service/files/Git/terminals.** Implement files operations with workspace path checks, size/content limits, preview MIME detection, open/reveal/download restrictions, upload to session/workspace, trash/workspaces/scripts/settings/health; Git actions via 7A.4; terminal ownership/scrollback/resize/write/close through PTY service and event bus; shared state revisions/bootstrap JS semantics. Tests human actions, path traversal/authorization, concurrent revisions, terminal cleanup.
- **7B.5 Web auth/account/settings flows.** Wire login/logout/status/keys/service selection/models/connection profile editing/gateway settings/MCP add-remove/trust to existing services under auth and JSON validation; never return key values; model list/icons fetchers fake-tested.
- **7B.6 Asset embedding/build.** Embed `web/*` at build, preserve license notices and content hashes, no runtime dependency on working directory `web/`; test static paths/CSP/404/traversal and model icon generation/API shapes. Build output stays outside the reference tree.
- **7C Compatibility gate.** Run full existing-suite intent matrix: unit/porting.tsv features, session/export/trace/stats goldens, auth/web/terminal/snapshot/MCP tests; optional differential scripts against Rust `reference` binary/external FreeHand. Record every intentional difference (e.g., in-process turn mechanism, TERM grace, JSON v2 sidecars) with ADR/release note. No unresolved parity row.

**Deliverables**

- Complete original advanced subsystems under Zig with real Git/PTY/loopback tests.
- Embedded web UI served with original API compatibility and security; MCP CLI/daemon; snapshots/undo/rewind; Git/worktrees/terminals; suggestions/titles.
- Parity report mapping every inventory row to passing tests/disposition; release candidate M4.

**Tests required**

- MCP fake stdio/HTTP/persistent daemon, timeouts/images/errors; snapshots real Git matrix + path safety; Git flow/worktree temp repos; PTY real pty tests; web auth/security/routes/SSE/reconnect/queue/interrupt/fake model full turn + unchanged JS smoke (browserless HTTP and maybe headless browser if available); workbench path/auth; suggestions fake model; full conformance/golden/differential gate.

**Acceptance criteria**

- Every **existing** row in the feature parity matrix (§6 below) is Done or has an explicit approved disposition; no claimed parity row lacks an automated/manual gate.
- Original web page can load, authenticate, start a session, run a streamed turn with bash, reconnect to events, and use workbench file/Git/terminal actions against the Zig server in integration tests.
- Local web rejects unauthorized/malicious-origin/form requests and has no path traversal in static/workbench tests.
- Snapshot undo/restore and Git worktree tests demonstrate no writes to the project’s own `.git` history beyond Git-standard worktree metadata outside; race capability not yet claimed.
- MCP CLI parity tests pass and MCP note appears in context; daemon socket is 0600 and expires.
- M4 parity report signed; proposed features remain flagged off.

**Risks and mitigations**

- *Web JS compatibility is broad:* keep existing JS/assets and add routes incrementally, using its calls/tests as the contract; avoid simultaneous UI rewrite.
- *PTY/snapshot/Git platform quirks:* real OS tests with temp dirs/processes; isolate adapters; fail with typed messages when tools unavailable.
- *Scope of workbench/control:* split 7A/7B milestones; deliver MCP/snapshots/PTY before web integration if needed, but parity gate covers both.
- *Security regression:* auth middleware default-deny, route tests, path capabilities, fuzz HTTP later in Phase 11.
- *Optional worker-process mode introduces dual paths:* default one path; if implemented, enforce same black-box conformance suite for both.

#### Phase 7D — macOS and Android wrapper preservation

**Dependencies:** Phase 7B web server/API and web assets; macOS 12+/Xcode CLT for the desktop artifact; Android SDK/NDK and a compatible Zig Android target/toolchain for the APK.

The wrappers are real existing deliverables, not the agent core. Preserve their host code and workflow while replacing the embedded service binary; do not let wrapper work alter core semantics.

- **7D.1 macOS WKWebView host.** Keep `desktop/macos/main.swift`, `Info.plist`, icons, native folder/save/notification bridge, menu/localization behavior, and lifecycle that starts/stops `zhand web`. Update `desktop/macos/build.sh` to package the Zig release binary (universal/arch as supported), retain ad-hoc/Developer ID signing variables and bundle layout/licensing. Add a smoke test/checklist on a macOS runner that launches the app's service with a temp `$FREEHAND_HOME`, verifies the page loads and service stops on quit; notarization remains a Phase 11 distribution task when signing credentials exist.
- **7D.2 Android wrapper.** Keep the existing Java WebView, `Agent`/`AgentService` foreground-service, trust bootstrap, notification, file-picker, and restart behavior. Update `mobile/android/build.sh` to cross-compile the Zig binary for the Android target (verify Zig 0.16 Android libc/linker support in a Phase 7 spike), package it under the required `libzhand.so`/native-library path or an equivalent executable strategy that Android permits, and retain PATH/shell/cert env setup. Provide an emulator/device smoke checklist: start web service, load UI with auth token, run a fake-model turn, background service survives, stop cleans process; if no runner exists, at minimum build/lint APK and document the manual check. If Zig cannot target an Android executable that Android will launch, stop and resolve (cross-compile fix or documented blocker) rather than claiming parity.
- **7D.3 Shared assets/licenses.** Keep native wrapper licenses (MIT/FreeHand), icons/notices, and model icon/web embedded assets consistent between CLI and wrappers. Do not ship dev paths or credentials.

**Acceptance:** both wrapper build scripts consume the Zig binary rather than Cargo; host UI/bridge source remains behaviorally intact; macOS smoke and Android build/device-or-documented-manual smoke are recorded in the M4 parity report. These requirements do not block Linux/macOS terminal parity if a mobile SDK is unavailable in CI, but the parity row remains visibly open until its build/smoke evidence exists.

**Definition of done**

Global DoD plus M4 complete single-agent parity. Proposed components (typed tools beyond bash, enforced sandbox, agents, race, A2A/SDK/workflow/team) are still not claimed.

---
### Phase 8 — Multi-agent runtime (proposed)

| Field | Value |
|---|---|
| Depends on | Phases 3–4 internally; Phase 7 parity gate before public enablement |
| Unlocks | Phase 9 race, Phase 10 workflow/orchestration integrations |
| Relative effort | XL |
| Primary modules | `src/agents/{definition,manager,mailbox,ledger}.zig`, scheduler/event/permission/workspace extensions, app commands, tests/stress |
| Proposed work | **All of this phase** |

**Objectives**

1. Implement bounded logical agent instances (`AgentManager`) over the existing single-agent engine and scheduler, without creating threads per agent.
2. Make isolation explicit: separate conversations/context, permissions subsets, budgets, cancellation branches, event namespaces, and workspace bindings.
3. Implement parent/child delegation, bounded mailboxes, result/artifact transfer, nested-agent lifecycle, fairness, deadlock avoidance, recovery, and observable status behind an experimental flag.

**Features to implement**

- `AgentDefinition` (instructions, model/config profile, tool allowlist, permission policy, budgets/defaults, max depth/children, context/output policy); trusted definition registry from built-in/config/workflow (no model-defined capabilities).
- Agent instance/record/tree, statuses, IDs, parent/children links, terminal result retention, event namespace/rollup.
- Admission controls: logical agent cap, nesting depth, child count, tool/network scope intersection, budget reservation from parent, workspace isolation policy.
- Mailboxes: bounded typed messages/status/question/result/artifacts; parent-child/sibling policy; immutable artifact references; no shared mutable conversation.
- Agent execution as scheduled state machine using engine/turn effects; waiting parents hold no workers/permits; fair queues/reserved interactive capacity; wait-for/deadlock detection.
- Budget ledger hierarchy with grants/reservations/atomic debits/rollup/unused release; token/cost/tool/time limits per agent and root.
- Workspace binding modes (shared read-only snapshot, isolated copy, Git worktree hook for Phase 9); exclusive write lease per root; no ambient cwd.
- Cancellation propagation and cleanup barrier; cascade on parent termination; optional explicit detach only at trusted orchestration level.
- Sidecar persistence/recovery/events: definitions/IDs/parent tree/budget/status/results; interrupted child recovery policy; orphan detection/cleanup.
- Orchestration application commands and experimental CLI/TUI/web status views (`spawn` via trusted API/CLI config or test; no unapproved model tool by default); proposed `spawn_agent` tool gated by policy/depth.

**Modules affected**

`src/agents/*`, `src/scheduler/{limits,scheduler}` extensions for logical agents/fairness, `src/core/budget`, `src/permissions/engine` scope intersection, `src/workspace/binding`, `src/session` sidecars, `src/core/events` namespaces, `src/app` commands, new tests/agent_tree, tests/stress/agents.

**Engineering tasks**

- **8.1 Definition and policy intersection.** Implement immutable `AgentDefinition` validation/registry and effective policy calculation: child tools/permissions are intersection with parent; workspace/network/budget capabilities only granted from trusted top-level policy; no prompt/task fields can expand. Unit/property tests: monotonic capability reduction, invalid definitions, missing model/tool policy.
- **8.2 Agent records/tree/manager lifecycle.** Implement admission/start/run/wait/complete/fail/cancel states; parent/child ownership; configurable caps (logical agents, depth, children); registry lookup by session/agent ID. Register before first effect so cancel/find always works. State-machine tests/property checks for illegal transitions, no terminal mutation by late completions.
- **8.3 Budget hierarchy.** Extend Budget to reserve/transfer/roll up; atomic reservation at admission; child debit updates ancestors once; unused release exactly once; exhaustion cancels/limits child with typed reason. Tests nested spend totals, race conditions, partial spend on failure/cancel, no double release; root overspend impossible.
- **8.4 Scheduler/fairness integration.** Add logical-agent scheduling/fair ready queues, class priorities, reserved interactive slots, per-provider/tool limits already existing, waiting state that holds no permits; wait-for graph/cycle detection. Stress with 64 agents and 8 effects; verify thread count bounded, fair progress, no starvation of interactive turn, deterministic deadlock error injection.
- **8.5 Execution and conversation isolation.** Create fresh child engine instance/session view from definition + task input; explicit context builder (not parent hidden messages/tools); each has its own snapshot/inbox/cancel node; parent receives summaries/artifacts only. Test no cross-read of parent conversation/secrets; outputs copied/owned.
- **8.6 Mailbox/messages/results/artifacts.** Bounded mailbox queues per agent; typed messages with sender/recipient/kind/budget-safe payloads; parent notifications/status/result; artifact store digests/paths with access policy; backpressure/overflow behavior. Tests ordering, bounds, no mutable sharing, cancellation wakeups, result retention after conversation cleanup.
- **8.7 Workspace binding and leases.** Implement binding types over `WorkspaceRoot`: shared read-only, isolated copy with bounded manifest, reserved handle for Git worktree (Phase 9 adapter), exclusive write lease acquisition/release. Child gets only binding; typed error if another agent owns write lease. Tests sibling writes blocked, read-only rejection, cleanup after cancel; no writes to parent target.
- **8.8 Cancellation, failure, recovery.** Propagate cancel to children/effects/process groups; wait barriers; cleanup/release leases; failure results flow to parent policy; manager restart reads sidecars and marks interrupted (no auto-run); orphan scan reports stale records/workspaces. Fault-injection tests at spawn/wait/result/cleanup, late result drop, process kill, cancellation races.
- **8.9 Events/queries/UI-API.** Namespaced events (`agent_id`, parent path, seq) with parent summary/status/rollups; query agent state/usage/result/artifacts; journal persistence; experimental commands to inspect/cancel. Do not flood parent context with child raw logs. Add bounded event tests/reconnect projection when HTTP API comes Phase 10.
- **8.10 Orchestration tool/policy (optional proposed surface).** If approved, add a `spawn_agent`/delegation tool through normal tool registry, requiring explicit policy capability, child definition IDs/budget limits, and preventing model-specified policy expansion. Until enabled, agents are spawned only by trusted app/workflow APIs. Tests deny by default, depth/budget violations, prompt injection cannot self-authorize.

**Deliverables**

- AgentManager/definitions/mailboxes/budgets/workspace bindings/events with sidecar durability and experimental commands.
- Deterministic + stress suites proving bounded concurrency, isolation, cancellation, and no overspend.
- Documentation that this is proposed/experimental and how to enable safely.

**Tests required**

Admission/cap/depth tests; permission intersection property tests; budget nested/rollup/concurrency tests; scheduler fairness/deadlock/thread-bound stress; isolation/conversation/workspace/lease tests; mailbox bounds/order; cancel/failure/recovery and restart; event namespace/replay; model/tool cannot expand policy; secrets not copied to child; allocator leak checks.

**Acceptance criteria**

- N logical agents (test N=64, limits=8 effects) run concurrently without one thread per agent, with no class/global limit violation, no lost completion, and interactive task progress under load.
- Total spend across a tree never exceeds granted root; unused reservations reconcile on completion/cancel/failure; late reports never double-count.
- A child cannot access parent conversation, sibling workspace, unauthorized tool, or extra budget by any message/definition path.
- Canceling a parent cancels descendants/effects/processes and waits for cleanup; no agent/lease/future leaks after repeated races.
- Restart/recovery yields deterministic interrupted state and never auto-executes children.

**Risks and mitigations**

- *Runaway delegation/cost:* depth/agent caps, reserved budgets, explicit policy, default no model spawn tool; feature flag and audit.
- *Deadlock/starvation:* waiting consumes no permits, wait-for cycle detection, reserved interactive slots, stress tests.
- *Shared state leaks:* owned messages/artifacts, separate snapshots/workspaces, no shared mutable references; security tests.
- *Scope creep into workflows:* keep this phase only lifecycle/orchestration primitives; workflow DSL/logic Phase 10.

**Definition of done**

Global DoD plus proposed multi-agent gate; feature disabled by default and parity suite unchanged with flag off; race still not implemented.

---

### Phase 9 — Race execution engine (proposed)

| Field | Value |
|---|---|
| Depends on | Phase 8, Phase 7 (Git/worktrees/process/Permissions), Phase 4 |
| Unlocks | Phase 10C race-aware API/UI/workflow; experimental `/race` |
| Relative effort | XL |
| Primary modules | `src/race/{service,racer,workspace,validator,judge,select,apply,ledger}.zig`, `src/vcs/worktree` extensions, app commands, experimental CLI/TUI/web UI, tests/race |
| Proposed work | **All of this phase** |

**Objectives**

1. Implement the DESIGN §18 ten-step race engine over AgentManager/Scheduler/VCS/Validator/Judge with immutable base pinning, per-racer Git worktrees, objective validation, blind judging, deterministic selection, safe apply, and complete budget/cancel accounting.
2. Make racers unable to affect the target, siblings, policy, or final selection beyond producing evidence.
3. Prove conflict/failure/cancel/crash cases with real Git repositories and injected faults before exposing an experimental `/race` command.

**Features to implement**

- Race request/validation/state machine/journal sidecar and outcome/winner decision artifacts.
- Agent definitions/racer IDs/config diversity/budget reservations; racer agents over Phase 8 with fresh conversation/task, workspace, permissions subset (no apply/spawn rights unless policy), cancellation.
- Pinned base commit/snapshot; Git worktree creation/detached or unique branch, path isolation under controlled race dir, dirty-target policy, untracked/submodule/binary/symlink handling; isolated copy fallback with manifest.
- Patch freeze/result collection (diff against base, changed-file manifest/digests/modes/deletes/untracked), ineligible failed racers preserved evidence.
- Objective validation runner per racer: plans/commands, timeouts/output/cpu/mem limits, required/advisory, isolated worktrees/fresh checkout, pass/fail/log summaries.
- Blind judge packets/normalization/random labels/structured scoring/rubric validation/multi-judge/tie/abstention/injection handling; judge tool-free and separately budgeted.
- Eligibility gates, weighted/deterministic selection policy, confidence/tie/needs-human, immutable winner decision.
- Safe apply: lease, expected target/base/revision verification, safeguard snapshot/temp index/dry-run, apply/verify/post-smoke, rollback on failure, idempotency; human approval/default no auto-apply.
- Cancellation modes/deadlines; ledger reservations/debits/release for racers/validation/judgers; cleanup/preserve artifacts/permissions; crash/restart/orphan worktree recovery.
- Experimental command/API (`race`/`/race`) and status/progress/selection UI behind flag; prompt/CLI docs clearly proposed.

**Modules affected**

`src/race/*`, `src/vcs/{worktree,git}`, `src/workspace/snapshot` reuse, `src/agents`, `src/scheduler`/`budget`, `src/process/runner` validator, `src/permissions`, `src/app/race_cmd`, TUI/web experimental routes/events, tests/race/real_git.

**Engineering tasks**

- **9.1 Request validation/state/ledger.** Implement typed RaceRequest, limits/caps, policy capability, target/base resolution, total/per-racer/judge/validation budgets, state transitions/journal. Reject dirty/disallowed target and oversized scope before side effects. Unit tests invalid configs, reservations, transitions.
- **9.2 Worktree/workspace manager.** Implement pinned base, race directory safety, create/list/remove worktrees with hardened Git flags/unique names, sparse/submodule/untracked policy; isolated-copy fallback with bounded manifest; target dirty snapshot policy. Track ownership and cleanup manifest. Real-Git tests clean/detached/dirty/untracked/binary/symlink/size/unavailable/no-repo/crash leftovers.
- **9.3 Racer orchestration.** Spawn racers through AgentManager with fresh context/tool/permission scopes, worktree bindings, budgets/deadlines/cancel tokens, namespaced events; forbid racer spawn/apply/target access. Run concurrent bounded steps; collect artifacts on completion/failure/cancel. Isolation/security tests sibling/target access, prompt override, policy expansion, model diversity.
- **9.4 Result freeze/patch artifacts.** Convert workspace state to diff/manifest against pinned base, include allowed untracked adds, capture digests/stats/final reply/usage and invalidation reason. Freeze immutably; reject late changes; tests binary/delete/rename/mode/untracked/path escape/patch reproducibility.
- **9.5 Objective validator.** Implement validation plan execution in frozen worktree/fresh checkout through hardened process runner with per-check limits/timeouts/env policy/network rules; record required/advisory status/counts/log references. Cancel/timeout/cleanup; tests pass/fail/flaky timeout/command not found/output flood/worktree unchanged by validator (or reset between checks).
- **9.6 Judge.** Build blind packets from task/rubric/diff/manifest/objective summary/final answer with untrusted-content delimiters; randomize/shuffle labels without exposing identity; deterministic mapping recorded; model call through gateway with no tools and separate budget/timeouts. Define structured score schema/validation/repair-once/abstain/multi-judge. Prompt-injection/malformed/refusal/rate-limit tests using fake models; judge cannot call tools or alter policy.
- **9.7 Selector.** Implement versioned selection policy: hard gates, required validation, optional objective weights, judge scores/thresholds/tie rules, deterministic tie hash/order, `needs_human` on low confidence/no eligible. Pure property tests for score boundaries/ties/malformed judge output/no eligible; identities not used in score.
- **9.8 Apply service.** Implement separate authorization/lease/verification: target still at expected base/revision, safeguard snapshot, dry-run/temp-index apply, path/mode validation, actual apply, post-apply checks, rollback on failure, idempotent decision digest. Tests target moved/conflict/dirty after race/crash mid-apply/rollback/reapply/idempotent success; no racer writes target.
- **9.9 Cancellation/accounting/recovery/cleanup.** Wire race/racer cancel/deadline, child process cancellation, judge/validation stop, state barriers, ledger finalize/release unused, events. Sidecar recovery marks interrupted, lists orphan worktrees, never auto-applies. Cleanup preserves artifacts/winner patch, removes temp workspace only when safe; cleanup failure recorded. Tests cancel at every state, double cancel/late completions, budget reconciliation, crash restart, cleanup failures.
- **9.10 Experimental UX.** Add `zhand race` and TUI `/race`/status/picker behind `-Dexperimental-race` or runtime flag default off; progress per racer, validation/judge summaries, winner review, explicit Apply/Deny; web endpoint/UI additive after API Phase 10 can reuse service. Ensure parity tests/flags off unaffected; docs label experimental/proposed.

**Deliverables**

- Working race service with Git-worktree isolation, validation/judging/selection/apply/cleanup and sidecar recovery.
- Real-Git and fault-injection test matrix; experimental CLI/TUI (and later web/API) gated off by default.
- Race accounting/report artifact with per-racer usage, scores, winner/decision rationale and cleanup status.

**Tests required**

All DESIGN §18.9 failure cases: no Git/repo/detached/dirty/untracked/submodule/symlink/size; worktree creation/apply conflicts; binary/delete/rename; validation pass/fail/timeout/output; judge malformed/abstain/tie/multi-judge; zero eligible/confidence low; permissions/target/sibling isolation; cancel every state; budget reservations/reconciliation; crash/restart/orphan cleanup; apply rollback/idempotency; race stress with multiple concurrent races and shared repo Git limit.

**Acceptance criteria**

- End-to-end fake-model race in temp Git repo: N racers work only in worktrees, validation runs in isolation, blind judge output selects according to policy, winner apply changes target only after authorization/base checks, and cleanup leaves no active child/unknown worktree.
- No target modification occurs before the explicit apply step; injected failure at any apply phase restores target exactly.
- Cancellation at any state yields a single terminal race record, stops all racers/validators/judges, releases unused reservations, accounts spent usage, and preserves evidence.
- Selector never uses racer identity/completion order; malformed judge/zero eligible returns `needs_human`/typed failure.
- Flag off: no agents/race routes/commands or altered parity behavior; flag on remains labeled experimental.

**Risks and mitigations**

- *Git edge cases/target corruption:* real temp-repo matrix, base pinning, target lease + apply verification/rollback, no auto-apply.
- *Cost/latency explosion:* caps/default 4 racers (max 8), hard budgets/reservations, concurrency limits, judge budget, cancellation deadlines.
- *Judge bias/prompt injection:* blind shuffled packets, structured schema, objective gates, no tools, score validation, multi-judge/needs-human.
- *Cleanup destroys evidence:* freeze artifacts before cleanup; cleanup failure surfaces paths; recovery never deletes unknown dirs.
- *Scope swings into team workflows:* race only here; general workflow/A2A later.

**Definition of done**

Global DoD plus proposed M6 race gate; no parity regression with flag off; all race artifacts/accounting persisted; security review of target/racer isolation complete.

---

### Phase 10 — Advanced tools, enforcement, interfaces, and workflows (proposed)

| Field | Value |
|---|---|
| Depends on | Phase 7; 10A/10B can run after 7; 10C/10D orchestration integrations also need Phases 8–9 as noted |
| Unlocks | Optional product integrations beyond the original FreeHand |
| Relative effort | XL overall; each subphase is independently gated |
| Primary modules | typed built-ins under `tools/builtin`, sandbox adapters, `web` API v1/SSE, `protocol/{a2a,sdk}`, `workflow`, integration adapters, advanced TUI/UI improvements |
| Proposed work | **All of this phase** |

This phase is deliberately split into four independently shippable subphases. None is required for parity M4. Each subphase has its own feature flag, tests, security review, and documentation. Do not start “big-bang Phase 10”; ship 10A/10B/10C/10D as separate increments.

**Objectives**

1. Add optional, permission-aware capabilities without changing the bash-first single-agent product or its parity defaults.
2. Provide stable external integration surfaces (HTTP API v1, A2A, SDK, workflows) over application services rather than runtime internals.
3. Enforce stronger process confinement where the OS supports it and report honestly where it does not.
4. Keep every advanced capability independently gated, documented as proposed, and removable from a build without breaking parity.

**Features to implement**

- Phase 10A: typed filesystem/Git built-in tools, first-class MCP tool exposure, conditional safe web search/fetch, tool-set rollout controls.
- Phase 10B: sandbox profile interface and verified Linux/macOS adapters where feasible, confinement reporting/approval integration, Q2 default-mode decision.
- Phase 10C: versioned HTTP API v1 with resumable SSE, A2A adapter, public Zig SDK and stdio JSON-RPC, bounded workflow engine, conditional team/webhook adapters.
- Phase 10D: optional UI/CLI enhancements and previously unported convenience features, each separately specified.

**Modules affected**

`src/tools/builtin/*`, `src/tools/mcp.zig`, `src/mcp/catalog.zig`, `src/permissions/*`, `src/process/sandbox.zig` + platform sandbox adapters, `src/web/{routes_v1,events,auth}.zig`, `src/protocol/{a2a,sdk,jsonrpc}.zig`, `src/workflow/*`, optional integration adapters, `src/tui`/`src/web` enhancement modules, new tests/security, tests/race, tests/api, tests/workflow.

**Deliverables**

- For each selected subphase: code behind its flag, contract/schema docs, migration/compatibility note, tests, security review, and an explicit supported/unsupported matrix. Unselected subphases remain deferred in §7 with no half-wired routes/commands.
- Tool/MCP registry revisioning and prompt/schema budget evidence (10A); sandbox activation/enforcement report (10B); API/A2A/SDK contracts and docs (10C); individually reviewed UI enhancement changes (10D).

**Tests required**

- 10A: capability/traversal corpus, tool schema/result/provider round-trip, stale edit/write atomicity, Git matrix, MCP malicious fixtures, web SSRF/limits when enabled, default-off parity request unchanged.
- 10B: real-kernel confinement tests per adapter (write outside root/network/subprocess/symlink), activation-failure fail-closed, status/approval reporting, legacy unsandboxed behavior unchanged.
- 10C: API DTO/idempotency/auth/limits/SSE replay-resync, A2A contract/tenant isolation/approval/cancel/artifact safety, SDK same-outcome test/framing/cancel/shutdown, workflow caps/cycles/cancel/recovery, adapter signature/replay tests.
- 10D: each enhancement owns focused unit/integration/PTY/web tests and cannot alter parity fixtures by default.

**Acceptance criteria (phase-level)**

- Each delivered subphase passes its own acceptance criteria below with the flag on, while the full parity suite passes with flags off and no v1 behavior/prompt/request changes.
- No advanced route/command/tool is advertised when disabled; build variants omitting Phase 10 features still build/test cleanly.
- Security-sensitive capabilities (10A network tools, 10B sandbox, 10C inbound A2A/adapters) cannot be enabled without the named policy/authentication prerequisites.

**Risks and mitigations**

- *Scope explosion across unrelated features:* four independent subphases with separate flags/gates; prioritize 10A/10B/10C by product value, defer 10D freely.
- *External protocol/vendor churn:* pin spec/version and isolate adapters; no core dependency; behind SDK/API mapping.
- *Permission bypass via new tools/inbound requests:* reuse the same registry/permission/tenant pipeline; deny by default; security suites before enablement.
- *Sandbox platform fragility:* verify syscall/profile support with real tests; unsupported capability rejects required mode; never label unconfined as confined.
- *Parity drift:* default-off tests that compare request/schema/event/CLI output against the parity baseline.

**Definition of done (phase and per selected subphase)**

Global DoD plus the acceptance criteria for each subphase actually claimed as delivered; docs/matrix updated to “proposed, experimental/stable” accurately; flags off preserve M4 parity. Subphases not selected stay listed as deferred and are not required to call this phase complete for a given release.


#### Phase 10A — First-class built-in tools, MCP tools, and web access

**Dependencies:** Phase 7 parity; Phase 4 registry/pipeline. **Proposed only.**

**Tasks**

- **10A.1 Typed filesystem tools.** Implement `read` (text line/range, binary detection, bounded), `write` (atomic create/replace, precondition if given, workspace root), `edit` (exact/hunk replacements with content hash/preconditions, stale/ambiguous rejection), `ls`, `glob`, `grep` (bounded traversal; internal literal/NFA regex subset per ADR-017). Every tool uses `WorkspaceRoot` capabilities, spool/bounds, permissions/approvals, structured metadata, model-visible tool errors. Tests traversal/symlink/TOCTOU corpus, large/binary files, Unicode/NFA limits, stale edits, atomicity.
- **10A.2 Git tools.** Implement `git_status`, `git_diff`, `git_commit` (staged selection policy, message validation, hooks policy, no arbitrary flags/path escapes) using VCS adapter; read-only parallel class for status/diff, commit exclusive/approval. Real-Git tests dirty/index/branch/rename/binary/error/no-repo; typed permission classes.
- **10A.3 MCP as first-class tools.** Extend Phase 7 MCP client/catalog into registry snapshots: namespaced names, schema projection/validation, config revision/caching/reconnect, registry revision/prompt fingerprint, per-server/per-tool permissions/approvals, bounded result spool/images/resources, disabled/failed servers. Preserve CLI/daemon. Tests malicious descriptors/results, schema unsupported, approval, revision changes, no implicit capability grant.
- **10A.4 Web search/fetch (conditional).** If product approves, add `websearch`/`webfetch` behind network policy: provider API clients, URL/SSRF address checks on connect/redirect, size/decompression/content-type/time bounds, DNS rebinding defenses where feasible, cache/rate limits, credentials via auth store, fetched content marked untrusted. Security suite per DESIGN §19.5. If not approved, keep deferred; do not half-implement a network tool.
- **10A.5 Tool rollout/prompt budget.** Tool registration feature sets/config (`extended_tools` off default); tool schema count/size token budget; prompt guidance; compatibility tests prove default bash-only prompts/requests unchanged. Update feature matrix with proposed tools only.

**Acceptance:** every typed tool enforces root/permission/size/timeout, cannot escape through corpus; default-off parity requests unchanged; enabling invokes through normal engine with results in provider-native format; MCP tool registry revision prevents mid-turn changes.

#### Phase 10B — OS sandbox adapters and security-mode completion

**Dependencies:** Phase 4 process/permissions, Phase 7; Phase 10A optional. **Proposed only.**

**Tasks**

- **10B.1 Sandbox interface/profiles.** Define `SandboxProfile` capabilities (workspace read/write roots, allowed temp, network off/allowlist, process limits, env) and adapter activation/result reporting. No-op adapter explicitly reports `unsandboxed`; required mode fails closed if unavailable.
- **10B.2 Linux adapter.** Explore Landlock filesystem restrictions, seccomp syscall policy where practical, user/mount/network namespaces if available without privileges, rlimits/cgroups where permitted. Implement the subset proven by integration tests; unsupported restrictions reject profile rather than pretend.
- **10B.3 macOS adapter.** Explore Seatbelt profile or container integration for workspace/network/process constraints; test if usable on supported OS without private/deprecated APIs risk. If not reliable, mark unavailable and rely on ask/deny/container deployments; do not ship a false sandbox.
- **10B.4 Policy/status/approval integration.** `bash`/typed process tools run under profile when required; status/UI/API display confinement level; fallback `legacy_compat`/unsandboxed explicit. Approval dialog explains confinement. Tests activation failure/escape corpus (write outside root, symlink, network, subprocess) per available kernel.
- **10B.5 Default transition decision.** Revisit Q2 with UX/data; if approved, change default new-install profile to a safer mode only with release notes/migration and clear compatibility flag. Existing sessions retain recorded policy unless user changes it.

**Acceptance:** required sandbox mode cannot execute a process if adapter activation fails; tested profiles block the specified operations in real kernel tests; unsandboxed capability is always reported honestly; parity mode unchanged when opt-in.

#### Phase 10C — HTTP API v1, resumable events, A2A, and SDK

**Dependencies:** Phase 7 web/server/events; Phase 8 for agent commands; Phase 9 for race commands if included. **Proposed only.**

**Tasks**

- **10C.1 Versioned command/DTO layer.** Implement typed DTOs/errors/idempotency/pagination independent of legacy web/CLI objects; API v1 route table over app service; auth middleware reuse; schema snapshot tests; compatibility legacy routes unchanged.
- **10C.2 Resumable SSE and session APIs.** Add cursor/replay/resync/backpressure, session/turn/approval/context/config/export endpoints, explicit feature capability health; ensure sequence journal/buffer semantics across closes/restarts (retained window policy). Tests reconnect at every gap/overflow, duplicate idempotency key, authorization, no drops/reordering.
- **10C.3 A2A adapter.** Pin an A2A specification version after review; implement Agent Card (no secret/path leaks), JSON-RPC task/message/stream/get/cancel mapping to top-level agents/sessions, artifact/file bounds, auth/tenant/owner mapping, per-task workspace/policy/budget/concurrency, rate limits, audit. Disabled by default, no personal token exposure. Contract/security tests incl cross-tenant, cancellation, input-required approval, malformed parts, SSRF/file exfil attempts. Remote transport via reverse proxy TLS; no native public bind by default.
- **10C.4 SDK.** Stabilize public Zig `zhand` module API for embedders; add stdio JSON-RPC SDK mode exposing v1 commands/events with bounded framing/backpressure/cancellation/shutdown. Generate/author docs for language-neutral clients. Optional C ABI only if justified by a concrete consumer; otherwise defer. Tests echo same domain outcome across CLI/web/SDK, protocol version errors, concurrent requests.
- **10C.5 Workflow engine.** Implement trusted versioned workflow definitions and bounded executor over AgentManager/tools/approvals (sequential/parallel fan-out/wait rules, typed branches, retries/budgets, cancellation, durable step journal, no arbitrary code). Integrate via app/API/CLI with feature flag. Tests graph validation/cycle, limits, failure/cancel/resume, no privilege expansion, deadlock caps.
- **10C.6 Team/webhook adapters (conditional).** If prioritized, implement as out-of-process/optional adapters over SDK/API (identity mapping, signed webhook verification/replay protection/idempotency, rate limits, artifact links, explicit policy). No core dependency on a chat vendor. Tests signature/replay/tenant isolation. Otherwise defer with decision.

**Acceptance:** v1 command through CLI/web/SDK yields identical domain outcome/session commit; SSE never silently loses events; A2A tasks are tenant-isolated and cannot gain shell/user permissions; workflows enforce caps/cancellation; all adapters off by default and do not alter legacy API.

#### Phase 10D — Additional UI/product enhancements

**Dependencies:** Phases 6/7; related services. **Proposed only; optional.**

Candidate backlog, pulled only when prioritized:

- TUI `/diff`, `/undo`, Esc-Esc rewind, `/branch`, in-session `/login`/`/logout` using snapshots/auth services; session picker for bare `--resume`; automatic titles; remote model picker; vi mode/mouse; optional alternate-screen/full-screen mode; TUI image paste/attachments within provider limits.
- Web improvements beyond parity (shared v2 state, background server/daemon lifecycle, WebSocket mid-turn steering) only after protocol/security design updates. These were explicitly absent in reference; no parity requirement.
- `doctor`, `gc`, `update`, `check` CLI and cleanup/retention/update channels if product wants; define network/update security, signatures, no auto-overwrite of configs.

Each item requires its own scope/ADR/tests; do not bundle into 10A–10C gates.

---

### Phase 11 — Hardening, performance, platform scope, and release

| Field | Value |
|---|---|
| Depends on | Phase 7 parity for 1.0; every Phase 8–10 subfeature included in a given release |
| Unlocks | Stable release candidate(s) |
| Relative effort | L–XL |
| Primary modules | Cross-cutting tests, fuzz harnesses, benchmarks, packaging, docs/migration, platform adapters |
| Proposed work | Hardening only; no new features except fixes required by audit |

**Objectives**

1. Prove reliability, security, bounded resource behavior, and performance under stress/fuzzing/fault injection.
2. Finalize packaging, cross-platform scope, release profiles, migration/compatibility documentation, and known-limitations/security posture.
3. Gate releases on measurable evidence; proposed features may remain experimental/flagged and must not destabilize the parity release.

**Features to implement**

- No new product features. This phase delivers hardening work: audit fixes, fuzz/property targets, stress/fault suites, security validation, performance baselines/optimizations within existing contracts, platform scope finalization, packaging, migration/release documentation, and release gates.

**Modules affected**

Cross-cutting: `src/core/*` ownership/cancellation/events review, `src/process/*` + `src/platform/*`, `src/session/*` persistence/recovery, `src/llm/*` transports/providers, `src/tools/*`/`src/permissions/*`, `src/scheduler/*`, `src/agents/*`/`src/race/*` when in scope, `src/tui/*`, `src/web/*`, `src/protocol/*`, `src/auth/*`, build/packaging/CI scripts, `tests/{stress,security,fuzz,conformance}` and release docs. No module is exempt from review.

**Tasks**

- **11.1 Code and ownership audit.** Review every `unsafe`/C/OS integration (process, PTY, signals, syscalls, descriptor handles, sandbox), allocator/arena lifetimes, `Shared` refcounts, error swallowing, cancellation barriers, thread/queue shutdown. Add checklist and fix findings with tests. Remove dead compatibility code only with evidence.
- **11.2 Fuzzing and property suite.** Continuous fuzz targets for HTTP request/head parsing, SSE frames, v1 transcript/config/auth JSON, workspace paths/symlinks, tool args/schema, Markdown/TUI escape input, permission rules, A2A/SDK frames. Crash/hang/OOM predicates; seed corpus; time/size limits; issues become regressions. Run sanitizer/Valgrind tools where available; Debug allocator leak/bounds checks.
- **11.3 Stress/concurrency/fault suite.** Long-running scheduler/agent-tree/race stress with randomized cancel/deadlines/provider failures/process kills; repeated session open/commit/lease contention; HTTP slowloris/SSE disconnect; tool output/disk quota/ENOSPC; process table/fd limits; memory plateau verification. No leaked children/fds/futures/permits/temp files/worktrees.
- **11.4 Security validation.** Map tests to DESIGN §19.8 enforcement matrix; web auth/CSRF/CSP/traversal corpus; secret redaction/no-leak across trace/log/event/export; OAuth callback/refresh race; MCP malicious server; sandbox escape tests where adapters exist; race/agent isolation/tenant tests; dependency/license audit and secret scanning. Document residual risks (unsandboxed bash, transformed secret exfil) prominently.
- **11.5 Performance baseline and optimization.** Measure targets in DESIGN §25.3 on a reproducible reference environment: startup, idle RSS, session open/save/estimate, SSE decode, cancellation latency, 64-agent fan-out, output spool constant memory, web first byte/event. Fix measured bottlenecks without weakening bounds/security; store baseline and regression bands. Decide release optimization mode (default `ReleaseSafe`; document any change).
- **11.6 Compatibility/upgrade validation.** Run checked-in goldens + optional differential against the reference FreeHand + cross-directory resume using v1 shared home. Verify mixed-version file handling (Rust/FreeHand reading Zig files), v2 sidecar isolation, auth refresh interop, trace reader compatibility. Write upgrade/migration/rollback and downgrade-limitations docs (especially if v2 features used, newer schemas, default permission changes).
- **11.7 Platform scope.** Finalize Linux/macOS packaging and CI. If Windows is in the release scope, execute a separate portability subproject (not a checkbox here): path/case/ACL/locks, console signals, ConPTY, Windows process/Job Object/sandbox, shell tool semantics, Git, web server, tests. It may ship as a later release if Q3 says so. The existing macOS and Android wrapper behavior is already preserved in Phase 7D; new iOS/desktop shells or broader mobile productization remain out unless separately scoped; web assets remain embeddable for a wrapper.
- **11.8 Packaging/distribution.** Reproducible release builds, version/commit metadata, static/runtime dependency declaration, embedded asset licenses, no debug secrets, deterministic-ish build notes, checksums/signatures where distribution requires, install/update docs. No auto-update service unless separately designed/security-reviewed.
- **11.9 Documentation and release notes.** User migration guide from the Rust FreeHand reference implementation to `zhand`: session compatibility, new default/security profile, changed mechanisms (in-process turns, TERM grace kill, Ctrl-C semantics), commands parity/known gaps, experimental flags, data locations. Maintain feature matrix statuses, ADR decisions/open questions resolved. Security guide and threat model pointer.
- **11.10 Release gates and rollback.** Freeze scope, run full CI matrix/blocks, sign release checklist, tag candidate, smoke test install on supported platforms, verify rollback of migration/backups and no writes to reference. Publish known issues/deferred list.

**Deliverables**

- Fuzz/stress/security/performance reports and regression gates.
- Release build artifacts/checksums, migration/usage docs, signed parity/feature matrix, known risks/deferred list.
- Fixed defects with tests; no new unapproved features.

**Tests required**

Full `zig build test`; integration/conformance/PTY/web/security/stress/fuzz-smoke/bench results; platform CI; packaging smoke; optional differential suite; migration/rollback drill; stress soak with bounded resources; manual security checklist review.

**Acceptance criteria (release gate)**

- Zero open critical/high security findings in scoped features; medium risks documented/mitigated; enforcement matrix tests pass.
- All parity matrix rows claimed for release are Done and pass; every remaining row has an explicit deferred/known-gap disposition.
- No test flakes/leaks in required CI over the release observation window; stress/fault suites show bounded threads/memory/fds/children and clean shutdown.
- Performance within agreed regression bands and no unbounded growth; cancellation/shutdown meet budgets.
- Packaging installs/runs on supported platforms without dev tree/credentials; docs accurately distinguish existing parity, proposed flags, and unsandboxed limitations.
- the reference tree remains untouched; no accidental application dependency on its Rust artifacts.

**Risks and mitigations**

- *Late security finding blocks release:* include security testing continuously from Phase 4/7, not only at Phase 11; allow scope reduction of proposed features rather than shipping unsafe defaults.
- *Performance optimization compromises safety:* no unsafe shortcuts without tests/ADR; keep budgets.
- *Windows/scope overrun:* Q3 gate; treat as separate release if needed, do not destabilize parity.
- *Compatibility regressions during cleanup:* conformance/differential gates, no mass deletion of compat code before replacement proof.
- *Release pressure skips proposed flag gates:* version proposed features separately/experimental; parity 1.0 can ship without them.

**Definition of done**

Global DoD plus release checklist signed for the declared scope. Any features not meeting gates stay flagged off/deferred, never silently shipped.

---
## 6. Feature parity matrix

Every major capability verified in the reference tree has a disposition below. `reference` evidence points to the implementing source/tests; the Phase column is where the Zig behavior reaches its gate. `R` = behavior preserved through a changed mechanism. `D` = direct parity implementation. `G` = parity implementation with a platform runner/external tool requirement for evidence. Proposed-only capabilities are **not** listed as parity rows; they are tracked in §7.

Verification references are repositories of tests/commands from §§4–5 and the measurable gates in DESIGN §24.3. A parity row is not “Done” until its cited suite exists and passes.

### 6.1 Core runtime, tools, providers, recovery

| # | Original capability | reference evidence | Phase | Disposition | Zig verification / notes |
|---|---|---|---|---|---|
| C1 | One-turn model/tool loop; model decides stop via no tool calls | `src/agent/mod.rs` `run_turn` | 3 | D | Scripted agent state-machine suite; every step/commit/order |
| C2 | Only model tool `bash` (`bash -lc`, description, timeout, workdir, combined output, exit footer) | `agent::tool_bash`, `agent/transcript.rs` | 4 | D | Process/PTY integration, output/truncation goldens, timeout/cancel descendants |
| C3 | Provider-native transcript JSON as sent/persisted context | `providers/*`, `transcript.json` | 2, 5 | R | Typed model + lossless wire codecs; request/transcript round-trip fixtures |
| C4 | Prompt-directed transcript editing, tail preservation, before/mid/between-turn adoption | `load_transcript_if_edited` | 5 | D | Edit-race tests at all hook points, tail/image diff, events/trace |
| C5 | 400 transcript revert to last-good + harness note; open-call pairing; image/reasoning strip; effort rejection | `Agent::recover`, provider helpers | 3, 5 | D | Recovery table row tests + injected HTTP 400 suites |
| C6 | All stop conditions: max turns, max cost, context full, refusal, usage limit, 3 empty replies, incomplete continuation, cancellation | `run_turn`, `handle_refusal`, `max_cost_reached` | 3 | D | Scenario matrix asserting status/outcome/items/events/exit codes |
| C7 | Request/stream/connection retry layers, exponential backoff/jitter, Retry-After, retry budget, throttle counters | `call_model`, `send_request`, `backoff` | 2, 3 | D | Pure retry planner tests + fake-server timing/fake-clock/cancel tests |
| C8 | Typed failure recognition & actionable messages (context, image, reasoning, effort, usage, localhost refused, 401 refresh) | `agent/failures.rs`, auth rules | 2, 3, 5 | D | Each classifier/recovery row fixture; message formatting boundary tests |
| C9 | Streaming normalized text/reasoning/tool/terminal events from all providers | provider streams, `Wire` | 2, 3 | R | Semantic `StreamEvent` contract + provider fixtures; no pseudo-SSE leaking to core |
| C10 | Usage normalization, token counters, context estimate baseline/fingerprints, cost/pricing/unknown-cost | `account`, `compaction.rs`, `pricing.rs` | 2, 5 | D | Usage fixture tests, estimate/fingerprint tests, price table goldens |
| C11 | Prompt placeholders, default/interactive prompt, progress reminders, status line/harness notes | `load_prompt`, `progress.rs`, `status_line` | 3, 5 | D | Prompt/note placement + progress/status scenario tests |
| C12 | Context compaction (threshold/overflow, cut rules, two-part summary, archive, reduction/non-tool validation, concurrent edit guard) | `compaction.rs`, `Agent::compact_context/summarize` | 5 | D | Compaction suite incl. split/no-call-tools/refusal/archive/edit abort |
| C13 | Per-request content-addressed call trace, notes, edits, cache markers, verification/replay | `calltrace.rs`, `tracecmd.rs` | 3, 5, 6 | D | Trace round-trip/tamper/CLI golden tests; no auth headers |
| C14 | OpenAI Responses provider and ChatGPT route behavior | `providers/responses.rs` | 2 | D | Request/stream/digest fixtures, ChatGPT flags/headers, failure cases |
| C15 | Anthropic Messages direct HTTP, thinking/signatures, cache breakpoints, system-message model gates | `providers/anthropic.rs` | 2 | D | Profile/stream snapshot/cache/refusal fixtures, model gates |
| C16 | OpenAI-compatible Chat provider with vendor quirk matrix | `providers/chat.rs` | 2 | D | Host/model policy fixtures, stream tool merge, JSON fallback, stream_options retry |
| C17 | SSE event parser and incremental HTTP transport (TLS/proxy/retry parsing/cancel-aware reads) | `providers/sse.rs`, `http.rs` | 2 | R | Zig transport/SSE boundary tests + fake server; Phase 0 probe evidence |
| C18 | Credential choice (ChatGPT plan vs API key vs session override) and no ChatGPT token to gateways | `plan_signs`, `credentials` | 2, 5 | D | Credential precedence/no-leak tests; real store integration |
| C19 | Auth login/refresh/logout and saved keys/profiles/gateway/catalog | `auth.rs`, `account.rs`, `connections.rs`, `models.rs` | 5, 6 | D | Fake OAuth/token server, callback validation, lock rotation, profile merge/catalog tests |
| C20 | Hooks (`on_session_start`, `pre_bash`, `post_bash`, interactive `post_turn`) | `hooks.rs` | 4, 6 | D | Real shell hook timeout/block/observe; pre/post tool mapping; config trusted-only |
| C21 | Shell env filter policy/globs/set (non-security) | `shellenv.rs` | 4 | D | Unit matrix; explicit docs that it is not a sandbox |
| C22 | Legacy compatibility profile for original unrestricted bash/trust behavior | `settings::trust`, prompt gating; `bash` behavior | 4, 7 | D | Flag/profile tests; UI/status reports unsandboxed; no silent default change (Q2) |

### 6.2 Persistence, context, extensions, and account utilities

| # | Original capability | reference evidence | Phase | Disposition | Zig verification / notes |
|---|---|---|---|---|---|
| S1 | FreeHand-compatible session directory layout/create/list/find/fork/delete/title/messages | `session.rs`, `sessions.rs` | 5, 6 | D | Golden lists/exports/config/session files; real-dir fork/delete tests |
| S2 | `prompt.md`, `config.json`, `session.json`, `transcript.json`, `task.md` compatibility and config merge/defaults | `session.rs`, `config.rs`, `settings.rs` | 1, 5 | D | Byte golden set + unknown-key preservation + merge fixtures |
| S3 | `.state/meta.json` counters/status/hashes/IDs/counters, last-good, crash record, `result.md`, harness log | `Agent::open/start/finish/crashed`, `home.rs` | 3, 5 | D | Crash injection, recovery/load-state tests, meta goldens |
| S4 | Session advisory lock and single-writer execution | `session_lock`, `home::FileLock` | 3, 5 | R | Lock + revision/CAS + multi-process conflict tests |
| S5 | Crash recovery: last-good transcript, interrupted status, unanswered-call repair, no re-execution | `load_state`, `repair_tool_pairs`, web/turn recovery | 3, 5 | D | Crash-state fixtures, open-call pairing provider cases |
| S6 | Transcript edit estimates, viewed-image sizes, diff journals/events | `agent/transcript.rs`, edit adoption | 1, 5 | D | Estimate/property tests + edit diff/event goldens |
| S7 | Session context block (environment, personal/project `AGENTS.md`/`CLAUDE.md`, trust gate, skills, MCP note) | `session.rs::context_block`, `skills.rs`, `mcp.rs` | 5 | D | Golden context/trust/skills/front-matter tests |
| S8 | Skills discovery/front matter/path listing and `skills` CLI | `skills.rs` | 5, 6 | D | Trusted/untrusted, precedence, folded/quoted front matter, CLI golden |
| S9 | User-defined slash commands/skills expansion (`/init`, `/review`, `$ARGUMENTS`) | `usercommands.rs` | 6 | D | Expansion/argument/precedence tests and TUI menu |
| S10 | MCP stdio + streamable HTTP client, `mcp list/add/remove/tools/call`, image/resource saving | `mcp.rs` | 7 | D | Fake stdio/HTTP suites, malformed/error/image tests, CLI config tests |
| S11 | Persistent stdio MCP daemon on 0600 Unix socket + idle expiry | `daemon.rs`, `mcp.rs` | 7 | G (Unix) | Real daemon lifecycle/socket mode/concurrent client tests; Windows later adapter |
| S12 | MCP configuration/context note and env expansion | `mcp.rs`, `session.rs` | 5, 7 | D | Config parse/expand/note snapshot tests |
| S13 | Custom prompt replacements (`{transcript_path}`, `{image_part}`), interactive suffix, prompt reload policy | `load_prompt`, `session.rs::PROMPT` | 3, 5 | D | Prompt-specific tests/goldens |
| S14 | Export timeline to Markdown/HTML with images, diffs, compaction/edit notes, CSS, escaping | `export.rs`, `webui.rs`, golden files | 5, 6 | D | All reference golden export fixtures byte-identical; TUI/CLI command tests |
| S15 | Stats across zhand/FreeHand, Codex, Claude Code logs with pricing | `stats.rs`, `pricing.rs` | 5, 6 | D | Golden stats fixtures + date/by-model/filter tests |
| S16 | Title/next-message suggestions via one-shot model call; auto-title in web, settings off/cache/cancel | `suggestions.rs`, `_oneshot` | 7 | D | Fake model one-shot tests, slots/cancel/title cleaning; web integration |
| S17 | Credentials/settings errors and locked settings writes/profiles | `settings.rs`, `auth.rs` | 5 | D | Broken settings refusal, lock/profile sync, secret-mode tests |
| S18 | Trace CLI (`trace`, `--request`, `--verify`, output) and session/trace export stats commands | `tracecmd.rs`, `sessions.rs`, `stats.rs` | 6 | D | Golden trace/session/stats CLI tests incl tamper/missing |
| S19 | Model catalog sync/models cache/context windows and model icons API data | `models.rs`, `modelicons.rs`, `web/model-icons.json` | 5, 7 | D | Fake catalog/model list tests; icons API shape/goldens; derived JSON/cache bounded |

### 6.3 Interfaces, TUI, web, workbench, and platform wrappers

| # | Original capability | reference evidence | Phase | Disposition | Zig verification / notes |
|---|---|---|---|---|---|
| I1 | CLI argument surface, flags/defaults/help/version, config preflight, provider choice constraints | `cli/mod.rs`, `cliargs.rs` | 6 | D | Parser/help/error/exit table tests |
| I2 | Headless `-p` new/resume/fork, stdin `-`, overrides/resumed pinning, stdout final/stderr activity, exit codes | `cli/print.rs` | 4, 6 | D | Fake-model E2E incl resume/fork/override/signal/login errors |
| I3 | Headless `--json` NDJSON schema 1 (`session`, text/reasoning, tools, edits, retries, compaction, result) | `cli/print.rs` | 6 | D | Schema/event-order/result goldens + fake provider |
| I4 | Container `runtime` mode (`$FREEHAND_SESSION`, task.md, crash recording) | `cli::runtime` | 6 | D | Temp container dir, interruption/crash test |
| I5 | Subcommands `login/logout/status/models/sessions/trace/stats/skills` | `account.rs`, `sessions.rs`, `tracecmd.rs`, `stats.rs`, `skills.rs` | 6 | D | Fake auth/browser + golden commands (MCP/web in 7) |
| I6 | Interactive inline TUI: scrollback conversation, Markdown, tool cards, diffs, activity/footer/context bar/cost, colors/themes | `tui/{app,thread,markdown,style,width}.rs` | 6 | D | Reducer/render snapshots + PTY full turn/colors/CJK |
| I7 | TUI input editor: multiline/CJK cell layout, history, Ctrl-R, word/kill, `$EDITOR`, Emacs keys, paste, mode toggles | `tui/{editor,inputs,width}.rs`, `inputs.py` port status | 6 | D | Pure editor/key tests + PTY bracket paste/split escape/CJK |
| I8 | Slash menu/aliases/user commands, `@` file completion, queries, pickers, help, trust prompt, shortcuts | `tui/commands.rs`, `usercommands.rs`, trust prompt | 6 | D | PTY command/menu/completion/trust tests + pure menu tests |
| I9 | Mid-turn queue/unqueue, message delivery before next step, failed/canceled return; Esc stop keeps partial reply | `tui/worker.rs`, `app.rs` | 6 | D | Deterministic queue/cancel tests + PTY scripts |
| I10 | Resume/new/fork/rename/copy/export/context/editor/model/effort/thinking/theme/status/usage skills/mcp commands | `tui/commands.rs`, export/session services | 6 | D | Command service tests; local picker/session replay PTY test |
| I11 | Ported websocket-less provider/UI behaviors: retries, compaction notes, transcript edits, image-view notices, model controls | `tui/thread.rs`, app | 6 | D | Event rendering fixtures |
| I12 | Local web server auth/security/static page/assets, 127.0.0.1 token/cookie, Host/Origin/Content-Type checks, CSP | `server.rs`, `web/index.html` | 7 | D | Auth/security matrix tests from `tests/web.rs`; static/CSP/traversal tests |
| I13 | Web routes/sessions overview/projects/search/settings/auth/connections/MCP/trust/commands/models/capabilities | `server.rs`, `web/app.js` | 7 | D | Route/API tests + unchanged JS integration; fake models |
| I14 | Web turns/events/queue/unqueue/interrupt/config/title/archive/pin/branch/rewind/undo/image/context/export | `control.rs`, `turn.rs`, `server.rs` | 7 | R (in-process/optional worker) | SSE cursor/reconnect + controller tests; same black-box conformance in optional worker mode |
| I15 | One turn per process isolation model (`_turn` role, stdin commands/stdout events, SIGINT) | `control.rs`, `turn.rs`, `cancel.rs` | 7 | R | In-process scheduler default; optional worker protocol exposed/tested if retained; typed JSONL cancellation/queue tests. Original per-turn process is not required if observable safety holds |
| I16 | Workbench files: tree/read/write/create/rename/delete/upload/download/search/preview/open; scripts, health, advanced settings | `workbench.rs`, `web/workbench.js` | 7 | D | Real temp workspace tests, path auth corpus, JS call compatibility |
| I17 | Workbench projects/workspaces/trash and shared JSON state revision/bootstrap | `workbench.rs`, `web/state.js` | 7 | D | CRUD/trash/state revision/conflict tests; no SQLite required by reference |
| I18 | Human Git workbench: status/diff/log/branch/commit/push/quick action/PR, worktree create/merge | `workbench.rs`, `gitflow.rs` | 7 | G (git/gh) | Real Git temp repos; gh optional fake/PATH stub; missing-tool errors |
| I19 | Git-backed snapshots outside project repo: checkpoint/diff/changes/undo/restore paths/preview/rewind/branch, ambiguity rules, exclusions | `snapshots.rs`, `control.rs` | 7 | G (git) | Real-Git temp suites incl symlink/ignore/overlap/legacy/chinese-path cases |
| I20 | Integrated PTY terminals: create/read/scrollback/UTF-8/resize/write/close/owner cleanup; web terminal renderer | `terminals.rs`, `web/terminal.js` | 7 | G (Unix) | Real PTY tests + browser JS unit/integration; Windows ConPTY later |
| I21 | Web image attachments up to 8/4 MB, storage, provider parts, image_file endpoint | `control.rs`, `webui.rs`, `server.rs` | 7 | D | Upload limits/format/storage/provider-part tests |
| I22 | Model icons page data/endpoints and header/footer/theme/web polish | `modelicons.rs`, `web/*.css/js` | 7 | D | API shape/golden assets, static CSP; unchanged UI screenshot/manual smoke |
| I23 | macOS WKWebView app hosting/starting `zhand web`, native panels/notifications/menus/lifecycle | `desktop/macos/main.swift`, `build.sh` | 7D | G (macOS runner) | Build packages Zig binary; app launch/service smoke checklist on macOS |
| I24 | Android WebView app + foreground service + packaged executable/trust bootstrap | `mobile/android/java`, `build.sh` | 7D | G (Android SDK/device) | Cross-compiled Zig binary packaged; APK build/device-or-documented smoke |
| I25 | Existing exported assets/licenses (CopyFreeHand/FreeHand license, icons, fonts, model icons) | `LICENSE*`, `web/*.LICENSE`, build.rs | 0, 7, 11 | D | License inventory/embedding check in packaging |

Parity matrix coverage summary: 22 core/tool/provider rows + 19 persistence/extension/account rows + 25 interface/workbench/wrapper rows = **66 tracked existing capability areas**. All have a phase and disposition. Rows marked G require their external runtime/runner for final evidence; that requirement must appear as an explicit open release item, not a false “Done.”

---

## 7. Deferred, conditional, and excluded work

### 7.1 Original gaps that remain deferred (not existing in the reference tree)

These are mentioned in README/PORTING as not ported/planned upstream gaps. They are **not parity debt**, and no phase claims them unless separately prioritized:

- CLI `doctor`, `gc`, `update`, `check`; bare `--resume` session picker (unless added in 10D).
- Web `--background`/desktop background server and `/api/shutdown`.
- WebSocket mid-turn steering (`wsclient`).
- TUI `/diff`, `/undo`, Esc-Esc rewind, in-session `/login`/`/logout`, vi mode, mouse support, image input, remote model list picker, automatic TUI titles, full-screen/alternate-screen mode, live terminal appearance following.
- SQLite workbench state/store; current JSON state is preserved instead.
- Electron desktop app mentioned as later upstream work (the implemented macOS Swift wrapper is preserved in Phase 7D).
- Harbor/Python benchmark adapter, external FreeHand differential tools as runtime product features.

Some appear as optional Phase 10D backlog if product later prioritizes them; they are not allowed to delay M4 or be mislabeled parity.

### 7.2 Plan-deferred proposed capabilities

| Capability | Status / gate | Why deferred / condition |
|---|---|---|
| Typed built-in `read/write/edit/ls/glob/grep/git_*` tools | Proposed, Phase 10A behind `extended_tools` | Original has only bash; requires permissions/capability maturity first |
| Web search/fetch tools | Conditional Phase 10A | Requires SSRF/network policy and provider credentials; omit if not approved |
| First-class MCP tool exposure | Proposed Phase 10A | CLI/daemon parity lands Phase 7; registry exposure needs permission/registry revisions |
| OS sandbox enforcement | Proposed Phase 10B | Platform-specific; must fail closed; parity uses explicit compat profile |
| Multi-agent manager/delegation | Proposed Phase 8 | Needs scheduler/budgets/parity first; off by default |
| Race engine and `/race` | Proposed Phase 9 | Needs agents + worktrees; experimental until real-Git/security gates |
| HTTP API v1/resumable SSE | Proposed Phase 10C | Legacy web API persists; v1 adds stable external contract |
| A2A | Proposed Phase 10C | Version/auth/tenant spec review required; disabled by default |
| Public Zig SDK / stdio JSON-RPC / optional C ABI | Proposed Phase 10C; C ABI conditional | Zig module + JSON-RPC first; C ABI only if concrete consumer |
| Workflows and team/chat/webhook adapters | Proposed Phase 10C; adapters conditional | Needs AgentManager/SDK/API and tenant policy; no core vendor dependency |
| Windows first-class support | Separate later platform subproject (Phase 11 decision) | POSIX shell/PTY/locks/signals/sandbox differ; not in parity 1.0 unless Q3 changes scope |
| WASI/browser agent | Excluded | Host lacks process/filesystem model for bash/Git agent identity |
| Stable plugin ABI | Excluded for first release(s) | Security/versioning burden; MCP/tools compiled in |
| Persistent background agents after UI disconnect | Deferred (Q16) | No implicit detached execution; explicit background tasks require service policy |
| Native server TLS/public bind | Excluded for first release | Loopback default; remote A2A via reverse proxy/TLS termination |
| Android/iOS/desktop beyond preserved wrappers | Deferred | Existing wrappers preserved; new mobile shells separate product scope |

### 7.3 Feature flags and defaults

| Flag/setting | Default | Phase enabled by option | Requirement before default-on |
|---|---|---|---|
| `extended_tools` | Off | 10A | Capability/permission corpus + prompt/schema budget and user docs |
| `sandbox` requirement mode | Off/unsandboxed compat | 10B | Kernel adapter tests + honest activation failure; Q2/Q9 |
| `experimental_agents` | Off | 8 | M5 stress/isolation/budget gate; Q4 |
| `experimental_race` | Off | 9 | M6 real-Git/crash/security gate; race UI approval |
| `web_api_v1` | Off or additive for new clients | 10C | DTO/version/auth/idempotency/SSE resumability tests |
| `a2a` | Off | 10C | Tenant/auth/version review and security suite |
| `workflows` | Off | 10C | Bounded executor/cancel/recovery tests |
| `experimental_web_ui_enhancements` | Off | 10D | Individual feature design/tests |
| Default safe permission mode | Legacy compat pending Q2 | Post-10B decision | Approval UX/security docs/change management; never silently switch existing sessions |

No flag may be turned on by default merely because code exists. A feature crosses its gate only with the evidence named in its phase.

---

## 8. Design traceability, execution discipline, and finish criteria

### 8.1 ADR-to-phase traceability

| DESIGN ADR | Main implementation phases | Gate evidence |
|---|---|---|
| ADR-001 Zig pin/std boundaries | 0, 1–2, 11 | Probe report, CI compiler pin, adapter tests |
| ADR-002 typed conversation/extensions | 1, 2, 5 | Codec round-trips, provider request/digest fixtures, v1 goldens |
| ADR-003 bounded scheduler over Io | 0, 3, 8 | Deterministic scheduler suite, real-I/O stress, agent fan-out bounds |
| ADR-004 arenas/shared snapshots | 1, 3–4, 8 | Leak checks, ownership review, cancel/free stress |
| ADR-005 event-first core | 1, 3, 6–7, 10C | Ordering/replay tests; server/TUI/SDK same outcomes |
| ADR-006 streaming provider profiles | 2, 5 | Provider fixtures, SSE split tests, recovery tests, compaction no-tools |
| ADR-007 std.http with Transport port | 0, 2, 11 | Transport probe, fake server matrix, fallback decision |
| ADR-008 bash core + additive tools | 4, 10A | Bash parity suite, extended-tool capability/security tests |
| ADR-009 tool outcomes/diagnostics | 1, 3–4, 10A | Error category tests, malformed tool call suites |
| ADR-010 permission/capability model | 4, 6–7, 10B | Permission precedence/path/process/approval/security matrix |
| ADR-011 leases/revisions/atomic JSON | 3, 5, 7, 11 | Crash injection, multi-process contention/goldens |
| ADR-012 worktree races/apply | 9, 10C/10D | Race real-Git/cancel/apply/rollback/accounting suites |
| ADR-013 custom inline TUI | 6, 10D | Reducer/render/PTY tests; optional enhancements gated |
| ADR-014 embedded web/compat API | 7, 10C | Existing JS integration, auth/routes tests, API v1 contracts |
| ADR-015 first-class MCP | 7 (CLI), 10A (tools) | MCP fixture/CLI/daemon and registry/permission tests |
| ADR-016 versioned APIs/A2A/SDK | 6 (JSON schema), 7 (legacy web), 10C | Schema/event tests, auth/tenant/SDK equivalence |
| ADR-017 minimal dependencies | 0–11 | Dependency/license review, md4c decision if needed |
| ADR-018 parity before proposed | All | Milestone order; flags off parity suite in CI |

### 8.2 Phase exit review checklist

At each phase review, the owner answers explicitly:

1. Which parity rows in §6 advanced to Done, and which tests prove it? Any regression in prior rows?
2. Which proposed tasks were added, and are they behind the correct flag? Did the parity critical path slip?
3. Were all new blocking calls cancellation/deadline-aware? Any unbounded queues/buffers/allocations/processes?
4. Were ownership/lifetime boundaries respected (no borrowed pointers across effects, proper `defer`, snapshot refcounts, output spooling)?
5. Were all new errors classified/typed and no secrets written to logs/traces/events? Any changes to permission/sandbox claims?
6. Did the reference the reference tree stay untouched, and are golden/fixture provenance and licenses updated?
7. Which ADR/open question was resolved or newly raised? Update `DESIGN_DOC.MD` through a reviewed change if a binding decision changes; this plan then updates affected phases/matrix.

### 8.3 Stop-the-line conditions

Stop feature work and fix before continuing if any of these occur:

- a parity fixture/golden intentionally changes without review or a documented ADR;
- a test/crash leaves target files corrupted, session files half-written, a child process group alive, or a worktree/race artifact unaccounted;
- a cancellation leaks futures/threads/fds/semaphores or a parent reports terminal before children clean up;
- a path/permission/secret/web-auth test shows an escape or unauthorized action, or `bash`/sandbox capabilities are overstated;
- a proposed feature is exposed on the parity path/default without its phase gate and flag;
- the reference tree has been modified;
- a new dependency/toolchain change has no pinned version, license, and compatibility test.

### 8.4 Completion criteria for the whole plan

The plan is successfully executed when:

1. **Single-agent parity release:** Phase 7 and Phase 7D evidence complete for supported platforms; all 66 parity rows Done or explicitly dispositioned with release approval; existing workflows and shared FreeHand files continue to work where promised; security profile/compat limitations are documented.
2. **Proposed extensions:** one or more of Phases 8–10 pass their own gates and ship feature-flagged/versioned; none is required to call M4 “complete,” and none is misrepresented as existing behavior.
3. **Hardening:** Phase 11 release gate passes for the declared scope; fuzz/stress/security/performance evidence exists; packaging and migration docs are usable.
4. **No implementation debt hidden as documentation:** every “Done” claim has a test/command; every deferred item appears in §7 with an owner/decision; open questions in DESIGN §28 are resolved or remain clearly blocking only the relevant later phase.

This plan is intentionally more detailed than a schedule: a coding agent should be able to take any phase, read its tasks/gates alongside the referenced DESIGN sections/ADRs, implement it without rediscovering the Rust architecture or making a new foundational choice, and know exactly when it is finished. **No Zig application implementation was written while producing this plan.**

*End of IMPLEMENTATION_PLAN.MD.*
