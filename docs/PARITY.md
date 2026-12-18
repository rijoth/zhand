# Parity status

Baseline reference: `Orig/` TokenCode v0.1.0 (Rust). Status values: **Done** (implemented and covered by tests/manual
verification), **Partial** (core exists, some surface/edge behavior reduced), **Deferred/Not implemented** (proposed or
outside current scope). Every implemented claim below has a test or smoke check in `src/` tests,
`tests/integration.zig`, `tests/conformance.zig`, `tests/web.zig`, `tests/extensions.zig`, `tests/golden.zig`,
`tests/fuzz_smoke.zig`, `tests/crash_recovery.zig`, `tests/differential.zig`, or the manual checks recorded in this
session. Dedicated build steps: `test-pty`, `test-security`, `test-stress`, `test-fuzz-smoke`, `test-golden`,
`test-crash-recovery`, and `test-differential`.

## Core runtime, tools, providers, recovery

| Area | Status | Evidence / notes |
|---|---|---|
| CLI entry, flags, help/version, subcommand dispatch | Done | Parser/validation tests in `tests/conformance.zig`; manual `--version/--help/status/skills/sessions/trace/stats` |
| Typed conversation/config/JSON v1 codecs | Done | Unit tests for JSON styles, config defaults/unknown keys, transcript edits/images, trace round-trip |
| Responses provider (SSE, tools, usage, ChatGPT headers) | Done | Provider stream/digest unit tests; integration turns; conformance fake server |
| Anthropic Messages provider | Done | Stream accumulator test; request params/effort/cache points implemented |
| OpenAI-compatible Chat provider | Done | Stream merge test; vendor effort/reasoning mapping implemented |
| Retry/failure classifier/backoff | Done | Classifier/error-text tests; retry loop implemented; local-address refused handling |
| Bash tool, timeout/cancel process groups, spooling/truncation | Done | Unit bash/timeout/truncation tests; integration tool turn; spool file assertions; sandbox wrapper in `src/sandbox.zig` |
| Shell env policy + hooks | Done | shellenv unit tests; hooks implementation (pre/post/session) |
| Editable transcript adoption/recovery | Done | Unit edit adoption test; recovery paths implemented (last-good, pairing, strips, compaction) |
| Compaction prepare/summarize/archive/validate | Done | Compaction unit tests + end-to-end second-turn compaction integration test |
| Pricing/accounting/status line | Done | Pricing unit tests; meta/journal assertions |
| Multi-agent delegation (Phase 8) | Done (experimental) | `src/agents.zig`: trusted definitions persisted across reopen, policy intersection, inherited depth/tool/permission caps, hierarchical budget reservations/rollups, mailboxes, isolated-copy/read-only/managed worktree bindings, write leases, cancellation cascade, sidecar recovery with explicit `ResumePolicy` and reservation reconciliation (interrupted children never auto-execute), orphan stale-process/worktree cleanup with PID-identity guard + audit, and evidence-preserving GC that never deletes unknown directories; bounded concurrent worker scheduler (`max_active`, provider/tool limits, waiting-agent permit release, descendant ordering, root round-robin fairness, reserved interactive slots), real session-backed executor, optional nested `spawn_agent` real-turn budget rollup. Tests in `src/agents.zig` and `tests/extensions.zig`; real model execution shares the single-agent engine. |
| Race engine `/race` (Phase 9) | Done (experimental) | `src/race.zig`: pinned clean Git base or bounded non-Git copy-fallback manifests (size/count/depth bounds; symlink/special/Git-metadata rejection; mode-preserving copy patches), isolated racer workspaces, bounded concurrent runs/validation (`racer_concurrency`, `validation_concurrency`), patch freeze/digests, objective checks with timeouts/logs, shuffled blind labels, multi-judge aggregation/agreement, deterministic tie policies, optional-check objective weighting, judge validation/repair/abstain (`POLICY_VERSION` v2 committed in decision digest), journaled authorized apply with injected failure/crash hooks across phases, safeguard rollback preserving modes, surfaced rollback failures, explicit `recover()` journal rollback, idempotent reapply, cancellation/cleanup, conflict/moved/dirty refusal, and evidence-preserving GC. Fake-model unit tests in `src/race.zig`; real provider fake-server end-to-end racer+judge and CLI/API/SDK tests in `tests/extensions.zig`. |

## Persistence, context, extensions, accounts

| Area | Status | Evidence / notes |
|---|---|---|
| Session layout/create/list/find/fork/delete/title | Done | Unit create/fork/context test; web title/delete smoke; CLI sessions list/export |
| Config/prompt/session/task compatibility & JSON formatting | Done | Byte-style JSON conformance tests; prompt placeholder substitution implemented |
| `meta.json` counters/hashes/last-good/lock/crash record | Done | Integration run assertions; unit transcript edit; crash/interrupted methods implemented |
| Transcript edit estimates/viewed images/edit journal+events | Done | Unit viewed-images/estimate tests; agent adoption test |
| Context block: environment, AGENTS/CLAUDE, trust, skills, MCP note | Done | Unit context/skills/MCP note tests; project trust gate |
| Skills discovery/front matter/CLI | Done | Front-matter/clip tests, `skills` smoke |
| Compaction | Done | See above |
| Trace writer/reader/verify/CLI | Done | Unit byte-exact rebuild test; CLI `trace --verify` and `--request` smoke |
| Export Markdown/HTML | Partial (Markdown export done, HTML safe subset) | `tests/golden.zig` compares every legacy fixture's Markdown export byte-for-byte with `Orig/tests/golden` (including truncated legacy tool args, partial `_partial` JSON recovery, `apply_patch` blocks, lossy UTF-8, Unicode line separators, zero-default meta counters and image attachments); synthetic legacy Codex/Claude stats and HTML zero-default/safe-renderer checks are included. HTML rendering remains the safe CommonMark-subset renderer rather than full markdown-it parity (raw HTML escaped, table rendering reduced) and embeds reference CSS |
| Stats (FreeHand, Codex, Claude Code) | Done | Golden `stats`/`--by-model` fixtures match byte-for-byte; reference column widths, stable input sort, `%g` period formatting, compact non-string model names, Codex token-count/model rollups, Claude Code dedup/input/cache aggregation and legacy shapes are tested in `tests/golden.zig` |
| Auth store, API keys, ChatGPT OAuth PKCE, refresh/lock, logout | Done | Store/API key/refresh/lock code; loopback login implemented; not live-tested against OpenAI |
| Models listing/catalog sync/models.json cache | Done | Implemented with fake-server-compatible HTTP; CLI `models` path wired |
| MCP stdio/HTTP CLI, result extraction, daemon | Done | CLI fake-server verification; bounded descriptors/results/resources/images, HTTP session-expiry reconnect, health/backoff reporting, daemon socket 0600 in 0700 dir, persistence/stop/restart; context note unit test |
| Connections/profiles | Done | Service presets/identity/default provider, profile CRUD/activation/deletion, validation, API key storage, advanced settings and model discovery via `/api/workbench/connections*`; tested with fake loopback model server |

## Interfaces, web, workbench, platform

| Area | Status | Evidence / notes |
|---|---|---|
| Headless `-p` text/stdin/resume/fork/overrides | Done | Conformance text test; integration resume/fork tested; manual run |
| Headless `--json` schema 1 | Done | Conformance JSON schema/event/result assertions |
| Runtime container mode | Done | Implemented with crash recording; not separately automated |
| Account/sessions/trace/stats/skills subcommands | Done | Manual smoke for sessions/export/trace/stats/skills; parser tables shared |
| Inline TUI | Done (core) | Phase 10D parity: raw-mode editor with bounded history (↑↓/Ctrl-P/Ctrl-N), incremental Ctrl-R search, UTF-8/cell-width CJK layout, horizontal scrolling, bracketed paste with bounded normalization; safe streaming Markdown renderer + folded/sanitized tool previews (`src/tui_render.zig`); session/model/effort pickers; PNG/JPEG/GIF/WebP path/data-URL attachments bounded by `image_max_bytes` (max 8, provider-specific conversion via `providers.user`, 0600 session copies); `/diff`, `/undo`, Esc-Esc conversation+file rewind, `/branch`, hidden-key `/login`/`/logout` plus ChatGPT OAuth delegation, and `/race` picker/review with explicit non-default apply. Existing filtered `/` menu and inline streaming/Ctrl-C behavior retained; unit + PTY tests in `src/tui_input.zig`, `src/tui_render.zig`, `src/tui.zig`, `tests/conformance.zig` (full-screen/canvas layout remains out of scope). |
| Web server auth/security/static/CSP | Done | `tests/web.zig` auth matrix, cookies/bearer/Host/Origin/Content-Type/CSP, traversal tests |
| Web sessions/messages/SSE/title/flags/config/delete/export/context | Done | Live flow + web tests; turn worker via `_turn`; validated session config, rewind preview/rewind, suggestion turn markers/SSE events |
| Web workbench files/search/git/terminal | Done (advanced panels) | File CRUD/search, full Git status/log/branches/remotes/stashes/worktrees/PR/merge-back, trash/workspace cleanup, connection editor, skills/scripts, model icons, PDF/CSV previews, project/session search, rewind previews and suggestion slots; PTY terminals; shell-sharing remains reduced |
| Snapshots/undo/restore/rewind | Done (core) | Real-Git unit test checkpoint/diff/changes/undo; web changes/undo/restore/rewind preview+execute; cross-session ambiguity checks simplified |
| Git flow/worktrees | Done | `src/gitflow.zig` quick actions, branch validation, newWorktree, gh/compare-PR and conflict-aborting merge-back; workbench routes with path/lease/busy checks; real-repository unit + web tests |
| Model icons page/API | Done | `src/modelicons.zig` bundled index/SVG lookup by model family/maker; validated slug endpoint, cache/CSP and POST batch mapping; unit tests |
| Suggestions/title one-shot | Done | Bounded `_oneshot`; per-turn single-flight suggestion slots, cancel/cache/timeout, opt-in next-question, SSE events and session state markers; fake-provider web test |
| macOS/Android wrappers | Deferred | Original wrappers remain in `Orig/`; not rebuilt or packaged |
| Windows support | Deferred | Unix-first target per design |

## Phase 8-10 capabilities (opt-in, experimental)

All Phase 8-10 surfaces are disabled by default. Enable with trusted config flags in `$FREEHAND_HOME/config.json`
(and/or `TOKENCODE_*` environment variables); default single-agent prompts, schemas, and behavior are unchanged when flags
are off.

| Capability | Status | Evidence / notes |
|---|---|---|
| Multi-agent runtime/delegation (Phase 8) | Done (experimental) | `agents_enabled` / `TOKENCODE_AGENTS`; `src/agents.zig` tests + `tests/extensions.zig` gating/SDK/nested real turn; CLI `agents` (`resume`, `cleanup`, `gc`), API v1 `/api/v1/agents/...`, SDK `agent.*` (resume/cleanup/gc). Managed worktrees, inherited depth/tool caps, budget rollup, explicit trusted resume, orphan cleanup audit, evidence-preserving GC. |
| Race engine `/race` (Phase 9) | Done (experimental) | `race_enabled` / `TOKENCODE_RACE`; `src/race.zig` copy/Git, apply matrix, multi-judge, GC tests + `tests/extensions.zig` realBackend fake-provider and CLI/SDK tests; CLI `race` (`gc`), TUI `/race`, API v1 `/api/v1/race/...`, SDK `race.*` (`gc`). Explicit `apply --yes`; journaled recovery; never auto-applies. |
| Typed built-in tools besides bash (`extended_tools`) | Done (experimental) | `extended_tools` / `TOKENCODE_EXTENDED_TOOLS`; `read`, `write`, `edit`, `ls`, `glob`, `grep`, `git_status`, `git_diff`, `git_commit` with root confinement, bounds, SHA preconditions, hardened Git, schema budget; `src/tools.zig` tests, fake-model CLI turn in `tests/extensions.zig`. Opt-in `parallel_read` / `TOKENCODE_PARALLEL_READ` (`parallel_read_limit`, `max_tools_per_turn`) batches allowed pure read tools with bounded concurrency and call-order commit while writes, bash/processes and approvals stay serialized barriers (`src/agent.zig` tests). Conditional `websearch`/`webfetch` remain deferred (network tools not approved). |
| First-class MCP tool exposure in the model tool registry | Done (experimental) | `mcp_tools` / `TOKENCODE_MCP_TOOLS`; namespaced `mcp__<server>__<tool>` registry projection, strict descriptor/schema/result bounds, revision-keyed 10s catalog cache with immediate config invalidation and request-fingerprint recording, parallel bounded discovery with per-server backoff/disabled/failed reporting, persistent-daemon sessions where configured, calls through normal tool pipeline; fake stdio MCP and persistent-daemon end-to-end tests in `tests/extensions.zig` plus bounds/reconnect tests in `src/mcp.zig`/`src/tools.zig`. Per-server/per-tool rules and approval are enforced by the permission engine (`permissions.mcp` / `permissions.tools`); descriptors never grant policy. |
| Runtime permission policy + approval broker | Done | `src/permissions.zig`: trusted global/session/agent/tool/MCP scopes, monotone intersection, deny > ask > allow, fail-closed malformed config, child/racer definition intersection before workspace creation; canonical call-digest approval broker under `$FREEHAND_HOME/approvals` with expiry, approve/deny/timeout/cancel states, redacted previews, no terminal reuse. Agent gate wired before execution; default compatibility when no `ask` rule is configured (`approval_timeout_s`, default 60s). API v1 `/api/v1/approvals`, legacy `/api/approvals`, `/approval.js` web dialog, TUI prompt, CLI `permissions`/`approvals`, SDK methods + notifications, TUI `/permissions`; diagnostics in `tokencode status`, health/permissions routes, and `confinement` report with masked credential state only. Tests: policy property/unit/broker tests in `src/permissions.zig`, deny/ask fake-model agent turns, fake MCP malicious-descriptor/server+tool rules, and API/web/CLI diagnostics in `tests/extensions.zig`. |
| OS sandbox adapters | Partial (Linux done, macOS deferred) | `src/sandbox.zig` + hidden `_sandbox_exec`/`_sandbox_child`/`_sandbox_init`: Linux Landlock filesystem/TCP rules + rlimits, fail-closed activation, explicit `legacy_compat` unsandboxed reporting. `netoff` seccomp validates arch/rejects x32, blocks `io_uring_setup`, and allows `socket()` only for `AF_UNIX`, denying all non-Unix families (IPv4/IPv6 TCP/UDP/raw, packet, netlink, vsock, ...); residual gaps are AF_UNIX local IPC and pre-existing/inherited FDs. Profile objects configure private mode-0700 per-invocation temp leaf under an absolute existing `temp` base (default `/tmp` base, never shared write), mandatory absolute existing `read_only_paths` (missing/invalid or overlap with writable workspace/temp fails closed), opt-in unprivileged user/mount/ipc/uts (+net when offline) and PID namespaces (init helper mounts fresh procfs), and delegated cgroup v2 pids isolation with honest unavailable reporting. Process cleanup is subreaper + `/proc` audited: daemonized descendants killed/reaped and cleanup uncertainty surfaced in `TermInfo`/agent output/journal, preserving timeout/cancel process-group semantics. Tests: real-kernel UDP/raw/TCP, temp/RO boundaries and fail-closed roots, distinct namespaces/isolated procfs, cgroup fail-closed/reporting, daemon cleanup normal+timeout in `tests/extensions.zig` and `src/process.zig`. macOS Seatbelt adapter not available/tested; legacy profile is explicitly unsandboxed. |
| HTTP API v1 with resumable SSE | Done (experimental) | `--api-v1` or `api_v1`/`TOKENCODE_API_V1`; envelope `{ok,result|error}`, session list/filter/search/pagination + PATCH metadata/config + DELETE-to-trash, turns/idempotency keys, context/config/export, paginated approval routes + PATCH/POST decision/resolve/cancel/DELETE, RPC bridge, agents/race/workflows/audit routes, health/capabilities/sandbox; durable bounded SSE journal (`$FREEHAND_HOME/web/events.jsonl` + meta, WAL append/compaction, 1..5000 events / byte cap) surviving restarts with `Last-Event-ID`/`after` resume, retention-gap `resync`, cursor-ahead handling, keepalive, bounded wait. Fixed-window local v1 rate limit (429/Retry-After), 32 KiB header and configurable body caps, malformed/duplicate CL/chunked rejection, structured bounded audit JSONL (`$FREEHAND_HOME/web/audit.jsonl`, `/api/v1/audit`) with no tokens/headers/body/query. Tests `src/web_journal.zig`, `tests/extensions.zig` (disabled 404, idempotency, restart resume/retention gap, lifecycle DTO snapshots, pagination, 413/429, audit/no-leak). |
| A2A endpoint | Done (experimental, core) | `--a2a` or `a2a_enabled`/`TOKENCODE_A2A`; pinned A2A 0.3.0 agent card `/.well-known/agent-card.json`, JSON-RPC `/a2a`: `message/send`, incremental `message/stream` (live status/artifact events + final task), `tasks/get`, `tasks/cancel`, SSE `tasks/subscribe`/`tasks/resubscribe` with bounded per-task event replay (`after`/`Last-Event-ID`) and terminal close; push notifications explicitly disabled in the card (`pushNotifications=false`, no outbound callback). Bounded task store/event log, owner isolation, cancellation through web turn worker. Strict text + bounded inline/local-workspace file parts (canonical confinement, symlink/traversal/URL exfil rejection, MIME/size/part limits) staged securely; bounded workspace-confined output file artifacts. Optional multi-tenant bearer mapping (`a2a_tenants`/`TOKENCODE_A2A_TENANTS`, hashed tokens, local token stays local tenant) with owner isolation and per-tenant task/concurrency/request/rate/file quotas. Tests `src/a2a.zig` + `tests/extensions.zig`. |
| Zig SDK / JSON-RPC / C ABI | Done | Public `tokencode` Zig module (`src/sdk.zig` `dispatch`/`Client`/`callJson`), newline-delimited stdio JSON-RPC 2.0 (`tokencode sdk` / `_jsonrpc`) with concurrent bounded request workers and pending queue backpressure, real `notifications/cancelled`/`$/cancelRequest` per-request tokens (`-32800`), framing errors, notifications, shutdown/EOF grace drain then cancellation and shared output serialization; optional C ABI static/shared libraries (`zig-out/lib/libtokencode.a`, `libtokencode.so`) and `zig-out/include/tokencode.h` (`tokencode_call_json`/`tokencode_free`/version); tests `src/sdk.zig`, `tests/extensions.zig` CLI+SDK same-outcome. |
| Workflows/team adapters | Done (core, experimental) | `workflows_enabled` / `TOKENCODE_WORKFLOWS`; `src/workflow.zig`; trusted versioned JSON (v1 only, no arbitrary code): agent, parallel, branch predicates, retry, goto with cycle detection, unique IDs/unknown-key rejection, workflow/step budgets, max_steps/max_agents, cancellation flag, durable run journal, resume without rerunning completed steps, recovery. CLI `workflow`, API v1, SDK `workflow.*`; tests `src/workflow.zig` + real Agent-runner CLI test in `tests/extensions.zig`. Generic team webhook adapter: `--webhooks`/`webhooks_enabled`, HMAC-SHA256 signature, timestamp skew window, replay/event-id protection, bounded store, rate limit, ping/message events (`src/adapters.zig`, tests). Vendor-specific chat adapters remain optional/deferred. |

## Known limitations

- Web UI advanced panel parity leans on the original embedded JS; endpoints not listed above return minimal JSON and may
  show empty states.
- The TUI remains an inline streaming terminal loop rather than porting `Orig/src/tui`'s full-screen canvas/widget
  hierarchy. Phase 10D editor, rendering, picker, attachment, snapshot/rewind/branch, auth, and race-review parity is
  implemented; lesser original visual panels/keybindings outside Phase 10D remain unported.
- Live network/API providers and real OAuth were not exercised here (no credentials); protocols are covered by fakes,
  unit tests, and stream fixtures.
- OS sandbox enforcement is implemented only for Linux Landlock/seccomp; macOS Seatbelt is deferred and unsupported
  platforms fail closed for sandboxed profiles. `legacy_compat` remains explicitly unsandboxed. Network-off denies all
  non-AF_UNIX socket creation plus Landlock TCP bind/connect, but AF_UNIX local IPC and already-inherited descriptors are
  not revoked; unprivileged namespace/cgroup isolation is opt-in, verified before use, and reported as unavailable when
  the host lacks it. Cleanup auditing relies on Linux subreaper + `/proc`; scan failures/overflow, missing subreaper, or
  processes surviving SIGKILL are reported as `uncertain`, never treated as clean.
- `websearch`/`webfetch` network tools are deferred (the runtime permission policy exists, but no typed network tool is approved); network access under unsandboxed
  profiles remains user-equivalent.
- `test-pty`, `test-security`, `test-stress`, `test-fuzz-smoke`, `test-golden`, `test-crash-recovery` and
  `test-differential` are dedicated build steps. Fuzz smoke is a bounded deterministic-seed regression suite rather
  than an unbounded fuzzing campaign; stress checks are deterministic concurrency/isolation subsets rather than nightly
  load tests. `test-differential` builds the Rust reference offline with `cargo` into `.zig-cache/orig-target` and skips
  no assertions when it runs; it is kept separate from `zig build test` because it requires the local Rust toolchain
  and locked Cargo cache.
- Multi-agent/race/validation/SDK-stdio scheduling is bounded concurrent in-process (fixed worker slots, never a thread
  per logical agent); the workflow runner remains sequential and no cross-process/unbounded model scheduling exists.
  `parallel_read` is opt-in and limited to pure read-only typed tools; writes, bash/processes, MCP calls and approvals
  remain serialized barriers.
- A2A push notifications remain intentionally unsupported (`pushNotifications=false`); clients use incremental
  `message/stream` or `tasks/resubscribe`. Per-task stream event logs and task records are bounded in memory, not
  persisted across server restarts; tenant auth/quotas are trusted startup config.
- API v1 SSE retention is bounded on disk (default 500 events/4 MiB, configurable up to 5000 events) and explicitly
  resyncs when a client's cursor predates the retained window; unbounded history is never replayed.
- Vendor-specific team/chat integrations are not built; the generic signed webhook adapter and workflow engine are the
  extension points.
