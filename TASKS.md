# Pending tasks

Status legend:

- `[ ]` **TODO** — not started
- `[~]` **IN PROGRESS** — partially implemented or actively being worked
- `[!]` **BLOCKED** — needs external tooling, credentials, platform, or decision
- `[x]` **DONE** — implemented, documented, and covered by tests

Update the checkbox and the **Status** column as work lands; add the date and test/file evidence in the Notes column.
Reference `docs/PARITY.md` for the current capability/limitation matrix.

## Completed baseline (Phase 8–10 core)

- `[x]` **DONE** — Phase 8 bounded multi-agent runtime (`src/agents.zig`, tests in `src/agents.zig` / `tests/extensions.zig`)
- `[x]` **DONE** — Phase 9 Git-worktree race engine, validation, blind judge, safe apply (`src/race.zig`)
- `[x]` **DONE** — Phase 10A typed built-in tools + first-class MCP tool exposure (`src/tools.zig`)
- `[x]` **DONE** — Phase 10B Linux Landlock/seccomp/rlimit sandbox adapter (`src/sandbox.zig`)
- `[x]` **DONE** — Phase 10C HTTP API v1, resumable SSE, A2A, SDK/stdio JSON-RPC, C ABI, workflows, signed webhooks
- `[x]` **DONE** — Full Debug + ReleaseSafe suites: 85/85 tests pass; `zig fmt --check` passes
- `[x]` **DONE** — Permission engine, approval broker, API/SDK/web/TUI approval surfaces, and diagnostics (T-101..T-105, 2026-12-18; 61/61 tests)

## 1. Permissions, approvals, and policy

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-101 | Implement runtime permission engine: global/session/agent/tool scopes, allow/ask/deny precedence, child/racer policy intersection | `[x]` **DONE** (2026-12-18) | `src/permissions.zig`: trusted `permissions` schema (`default`, `tools`, `mcp`, `agents`) parsed into layered policies; monotone intersection, specificity + deny > ask > allow within a layer; global settings ∩ session config ∩ agent overrides ∩ agent/racer definition allowlists/read-only layers. Malformed policy fails closed; model/tool descriptors never edit policy. Property/unit tests for intersection/precedence and effective scopes; `src/agents.zig` intersects child policies before workspace creation; integration tests in `tests/extensions.zig`. |
| T-102 | Add approval broker with call-digest binding, expiry, approve/deny/timeout/cancel states | `[x]` **DONE** (2026-12-18) | `src/permissions.zig` file broker under `$FREEHAND_HOME/approvals` (0600 atomic JSON, lock-protected): canonical sorted-key argument normalization, SHA-256 digest over session+agent+tool+args, bounded redacted preview, pending/approved/denied/timed_out/canceled states, single-use terminal transitions, short expiry (`approval_timeout_s`, default 60s), interrupt cancellation, binding re-verification before tool execution. Unit tests cover normalization/binding/reuse/expiry/cancel; fake-model agent tests prove deny/ask/approval end-to-end. |
| T-103 | Add approval APIs/UI: API v1 `/api/v1/approvals`, web approval dialog, TUI prompt, SDK notifications | `[x]` **DONE** (2026-12-18) | API v1 GET list/detail + POST `/api/v1/approvals/{id}/decision`; legacy web `/api/approvals` routes and embedded `/approval.js` dialog (textContent-only rendering, approve-once/deny); TUI synchronous approval prompt; CLI `permissions` and `approvals list|show|approve|deny|cancel`; SDK `approval.list/get/decide/cancel` + `approval.requested`/`approval.resolved` JSON-RPC notifications and `permissions.effective`; default allow compatibility when no `ask` rule is configured. Tests in `tests/extensions.zig` and unit broker tests. |
| T-104 | Per-server/per-tool MCP permission rules and approval integration | `[x]` **DONE** (2026-12-18) | `mcp.<server>` scalar or `{default, tools}` rules plus exact `tools["mcp__..."]` rules; no explicit server default means no server-wide grant; descriptor text/names only produce sanitized schemas, never policy. Fake stdio MCP test in `tests/extensions.zig` covers server ask + tool deny, sanitized malicious `../danger` name/description, approval once, and blocked execution. |
| T-105 | Permission diagnostics in status/health/sandbox reports (effective profile, confinement, policy source) | `[x]` **DONE** (2026-12-18) | Diagnostics JSON (`profile`, `default`, `policy_source`, sources, rule counts, broker/timeout, masked credential key state, nested sandbox confinement report) exposed through `tokencode status`, `tokencode permissions`, `/api/health`, `/api/permissions`, API v1 `/api/v1/health`, `/api/v1/permissions`, SDK capabilities/`permissions.effective`, and TUI `/permissions`; tests assert profile/source/confinement and that secret env/request values never appear. |

## 2. Concurrency and scheduling

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-201 | Bounded concurrent AgentManager execution (logical agents, not thread-per-agent) | `[x]` **DONE** (2026-12-18) | `src/agents.zig` uses a mutex/condition-protected manager with a fixed bounded worker pool per drain (at most `max_active`, capped by `provider_limit`); global `tool_limit` permits gate concurrent tool work; `wait` outcomes release the worker permit and requeue the agent; running cancellation is finalized on return; parent scheduling waits for descendants. Tests in `src/agents.zig` cover provider/max_active caps, wait requeue/order, running cancellation, tool permits, and bounded worker count; existing recovery tests cover crash reopen. |
| T-202 | Bounded concurrent racer execution and concurrent validation runs | `[x]` **DONE** (2026-12-18) | `src/race.zig` `racer_concurrency` (auto min(racers,4), capped at 8) and `validation_concurrency` (1..8) run backend/check tasks through `scheduler.concurrentMap`; worker results commit in racer/check order with per-racer validation artifact directories; race real backend uses a serialized allocator. Target repository lock is held only for worktree setup/cleanup, allowing multiple races to execute concurrently against one repo; tests cover racer cap, overlapping validation checks, two races sharing the lock, and clean worktree removal. |
| T-203 | Opt-in parallel execution for `parallel_read` tools (`ls`, `glob`, `grep`, `git_status`, `git_diff`, `read`), call-order result commit | `[x]` **DONE** (2026-12-18) | `parallel_read` / `TOKENCODE_PARALLEL_READ` feature gate (default off) with `parallel_read_limit` (1..8, default 4) and `max_tools_per_turn` (1..256, default 64). `src/tools.zig` `isParallelRead`; `src/agent.zig` batches consecutive explicitly-allowed pure read calls, runs them with per-call arenas/tool permits, and commits results in model call order. Writes, bash/git_commit, MCP, invalid calls and ask/deny approvals are serialized barriers; unit test covers default-off, gating, bounded concurrency, ordering, barriers, per-turn cap and approval exclusion; `src/tools.zig` covers the read set. |
| T-204 | Concurrent stdio JSON-RPC request handling and real `notifications/cancelled` cancellation | `[x]` **DONE** (2026-12-18) | `src/sdk.zig` `runStdioWith`: bounded worker pool and bounded pending queue with reader backpressure, shared output lock, parse/validation errors, per-request cancellation tokens (`core.request_cancel` threadlocal + active request map), `notifications/cancelled` and `$/cancelRequest` keyed by string/number id with `-32800` responses, and shutdown/EOF grace drain then cancellation. Tests use temp input/output files with injected handlers for concurrency barriers, cancel, backpressure/worker bounds, cancel-before-dispatch, graceful shutdown drain and slow-request cancellation. |
| T-205 | Scheduler fairness/reserved interactive capacity for fan-out load | `[x]` **DONE** (2026-12-18) | `Limits.interactive_reserved` (default 1) caps batch runs at `max_active - reserved` while interactive agents (`SpawnOptions.interactive`) may use all slots; round-robin service across root agents with descendant-before-parent ordering and FIFO within a root. Deterministic tests in `src/agents.zig`: root fairness with max_active=1, barrier-stalled 64-agent fan-out with 8 worker slots + interactive agent starting before batch drains and exact 7/8 effect ceilings. |

## 3. Network tools (`network_tools`)

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-301 | Implement typed `webfetch` behind `network_tools` with URL/SSRF policy | `[ ]` **TODO** | HTTP(S) only by default; reject loopback/private/link-local/metadata addresses; DNS resolve + connect-time checks, redirect revalidation, size/decompression/content-type/time caps, untrusted-content markers. |
| T-302 | Implement typed `websearch` provider client behind `network_tools` | `[ ]` **TODO** | Auth via auth store/env; configurable provider/endpoint; bounded results; no credential leakage in trace/logs. |
| T-303 | Network-tool security suite (SSRF, redirects, DNS rebinding, content bombs, wrong content-type, timeouts) | `[ ]` **TODO** | Fake-server tests; verifies legacy/default requests remain unchanged with feature off. |
| T-304 | Per-domain/network allow rules + approval integration | `[ ]` **TODO** | Enforced in-process for typed tools; unsandboxed bash cannot claim network confinement. |

## 4. MCP hardening

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-401 | Registry revision/prompt fingerprint recording and cache invalidation on server config changes | `[x]` **DONE** (2026-12-18) | `src/mcp.zig` stable `registryRevision`/`serverRevision` hashes; `src/agent.zig` keys its 10s catalog cache by revision so config changes invalidate immediately, records `mcp_registry_revision`/tool count in session meta + journal/observer events, and `compaction.requestFingerprintRev` mixes the revision into the request/prompt fingerprint. Tests in `src/mcp.zig` and `tests/extensions.zig` cover stable/changed revisions and immediate cache refresh within the window. |
| T-402 | MCP reconnect/disconnect/backoff handling and disabled/failed server reporting | `[x]` **DONE** (2026-12-18) | Per-server health map with exponential backoff (1s doubling, capped 60s) skipped during bounded parallel discovery; disabled (`disabled: true`), invalid, failed/backoff, and ready states via `mcp.reports`/`reportsJson`, `mcp status [--json]`, and `mcp list` tags. Healthy servers still expose tools when another fails; explicit calls bypass backoff and surface typed server/tool errors. HTTP 404/session-expiry re-handshakes and retries, persistent proxy/socket disconnects reconnect/restart, daemon backend reopens once. Health tests and HTTP reconnect test in `src/mcp.zig`; disabled/failed reporting and persistent restart in `tests/extensions.zig`. |
| T-403 | MCP schema validation/projection limits and malicious descriptor tests | `[x]` **DONE** (2026-12-18) | `tools.projectMcpTool` validates untrusted descriptors: object/root `type: object` schema, local refs only, depth/node/property/required/alternative limits, 32KB schema cap, 256 tools/server, sanitized names/exposed names, control-stripped 4000-char descriptions; bounded results (60k chars), 128 parts, 60k resources, 4MB/image with 16MB media budget, 4MB RPC lines, HTTP/daemon payload caps, safe base64 decoding, bounded CLI tool output. Unit tests cover malicious names/descriptions and invalid/oversized/deep/remote-ref schemas in `src/tools.zig` and result/resource/image bounds in `src/mcp.zig`; permission/integration malicious-descriptor test in `tests/extensions.zig`. |
| T-404 | Persistent daemon integration for first-class MCP tools where configured | `[x]` **DONE** (2026-12-18) | `mcp.openSession`/public `Session` routes both first-class discovery and calls through the persistent stdio proxy when `persistent` is set; daemon reuses `socketPath` (0700 dir, socket 0600 with umask 077), idle expiry, backend reconnect, and clean socket removal on stop/exit. CLI/daemon behavior remains compatible. Test in `tests/extensions.zig` verifies first-class persistent turn, socket permissions, daemon reuse, stop, and restart; socket mode/disabled tests in `src/mcp.zig`. |

## 5. Agents and race engine edge cases

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-501 | Real-provider fake-server end-to-end race test through `race.realBackend` (racers + judge) | `[x]` **DONE** (2026-12-18) | `tests/extensions.zig` drives real Git worktrees and `race.realBackend` against a loopback fake Responses server: tool-using racers write via the `write` tool, objective checks run, blind judge JSON is repaired once, a second race forces judge repair failure -> abstain -> `needs_human`, and the selected winner applies with idempotent reapply. |
| T-502 | Race non-Git copy-fallback workspace adapter with bounded manifest | `[x]` **DONE** (2026-12-18) | `src/race.zig` captures a sorted SHA-256 manifest (5000 entries, 8 MiB/file, 64 MiB total, depth 64), rejects symlinks/special files/Git metadata/unsafe paths, copies isolated racer workspaces preserving modes, freezes JSON copy patches (upserts/deletes with base64 data/modes/sha), verifies base before apply, and applies/rolls back atomically with mode preservation. Copy-fallback end-to-end, executable-mode/deletion, symlink/FIFO/oversize rejection tests in `src/race.zig`. |
| T-503 | Race apply failure injection and rollback matrix across every apply phase | `[x]` **DONE** (2026-12-18) | `race.applyWithHooks` supports injected normal failures at every phase (`after_backup`, `after_stage`, `after_mutate`, `before_verify`, `after_verify`, `before_record`), simulated crashes leaving a persistent `apply_journal.json`, forced conflicts and per-path rollback failure. `apply`/`recover` roll back through safeguard backups with saved modes, audit `apply_rollback`/`apply_recovery`, surface failed paths, refuse moved/dirty targets, and preserve idempotent reapply. Matrix test in `src/race.zig`. |
| T-504 | Multi-judge agreement, deterministic tie policies, and objective weighting policy versioning | `[x]` **DONE** (2026-12-18) | Race request supports `judge_count` 1..5, `judge_agreement` 0.5..1.0, `tie_policy` (`needs_human`, `highest_confidence`, `lowest_label`) and `objective_weight` 0..50. Judges are aggregated with top-vote agreement, deterministic tie breaking, optional-check penalties, and full policy descriptor + scores committed by `POLICY_VERSION = "v2"` in the decision digest. Parser and behavior tests in `src/race.zig`. |
| T-505 | AgentManager resume policy and orphan process/worktree cleanup with audit | `[x]` **DONE** (2026-12-18) | Recovery marks non-terminal agents `interrupted`, reconciles budget reservations, and never auto-runs. Explicit trusted `ResumePolicy.retry_interrupted` resumes only root agents (interrupted children always refused); `cleanupOrphans` terminates identity-verified stale owner processes (PID start-time guard, TERM/KILL), cleans only managed workspace paths, reports paths/failures and emits `agent_orphan_cleanup`/`agent_resumed` audit events. Recovery/resume/stale-process tests in `src/agents.zig`; `agents resume`/`cleanup` CLI and SDK. |
| T-506 | Manager-managed Git worktree binding for agents and nested `spawn_agent` real-turn test | `[x]` **DONE** (2026-12-18) | Agent records persist full trusted definition configs and managed bindings across reopen; worktree workspaces are created/cleaned under manager state. Effective max depth is inherited down the ancestor chain, spawn enforces allow-spawn/tools/permission/depth caps, and read-only definitions with explicit `allow_spawn` may delegate only constrained read-only children. `tests/extensions.zig` runs real nested `spawn_agent` turns through a fake provider, proving writer tool-escalation refusal, child `read`, inherited depth hiding `spawn_agent`, token/turn rollup, worktree cleanup and child audit record. |
| T-507 | Race/agent artifacts retention/GC policy and cleanup CLI commands | `[x]` **DONE** (2026-12-18) | `race.gc` and `Manager.gc` enforce age/keep-latest/byte policies, prune only managed workspaces + transient validation/agent state and loser patches, preserve winner patch, safeguard, race/decision/events/agents audit evidence, and report/never delete unknown directories. CLI `race gc`, `agents gc`, `agents cleanup --orphans`, SDK `race.gc`/`agent.gc`/`agent.cleanup`; unit GC tests and CLI/SDK JSON tests in `tests/extensions.zig`. |

## 6. API v1, SSE, A2A

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-601 | Persist bounded SSE event journal across server restarts with resume cursor | `[x]` **DONE** (2026-12-18) | `src/web_journal.zig` `EventJournal` writes `$FREEHAND_HOME/web/events.jsonl` + sequence/session watermark `.meta.json` (0700 dir/0600 files, WAL appends, partial-line recovery, atomic compaction). Default retention 500 events/4 MiB (`web_sse_retention` 1..5000 or `TOKENCODE_WEB_SSE_RETENTION`; `web_sse_journal_bytes` 64 KiB..64 MiB), per-event 256 KiB truncation marker. Restart restores global sequence and per-session watermark; SSE replay resumes via `Last-Event-ID`/`after`, reopening a compacted gap emits `resync` with `retention_gap`, and a new post-restart event continues monotonically. Unit tests in `src/web_journal.zig`; restart/resume/retention-gap integration test in `tests/extensions.zig`. |
| T-602 | API v1 approval routes and session lifecycle completeness (delete/patch/search/pagination) | `[x]` **DONE** (2026-12-18) | Envelope-preserving v1 routes: sessions list with filters/q/`limit`/`cursor`/`total`/`next_cursor`, detail (`session` DTO plus existing state/history/context/config), PATCH metadata (`title`/`pinned`/`archived`/allowlisted `config`), DELETE to `$FREEHAND_HOME/trash`, POST `/delete` alias, GET `/sessions/search` and `/search`, SDK `session.search`/`update`/`delete`; approvals paginated list/status/session filters, get/DTO, PATCH decision, POST decision/resolve, POST cancel, DELETE cancel; SDK `approval.list` pagination. Stable 12-field session/approval DTO snapshot assertions in `tests/extensions.zig`. |
| T-603 | API v1 rate limiting, request-size/body limits, and structured audit events | `[x]` **DONE** (2026-12-18) | Fixed-window local v1 limiter (default 600/min; `api_rate_limit`/env `TOKENCODE_API_RATE_LIMIT`, 0 disables) returns 429 envelope `-32029` + `Retry-After`. Request head capped 32 KiB; body default 8 MiB with `web_body_max_bytes`/`api_body_max_bytes` (or `TOKENCODE_*`, min 64 B), malformed/duplicate Content-Length and chunked bodies rejected, oversize returns 413 envelope/audit. Bounded structured JSONL audit `$FREEHAND_HOME/web/audit.jsonl` (2000 entries/4 MiB) records seq/ts/tenant/actor/method/path/status/outcome/duration_ms/bytes_in only — no query/header/body/token — with cursor-paginated `GET /api/v1/audit`. Local token auth remains mandatory; tests cover 413, 429, audit fields, pagination, file bounds, and secret absence in `tests/extensions.zig`. |
| T-604 | A2A incremental task streaming/subscription and push-notification capability decision | `[x]` **DONE** (2026-12-18) | Turn workers are parsed line-by-line with live observer callbacks. `message/stream` emits the initial task, live `status-update` tool progress and `artifact-update` text deltas, output file artifacts, and final task; each task keeps a bounded 256-event log. `tasks/subscribe`/`tasks/resubscribe` stream backfill after `after`/`Last-Event-ID` plus terminal close (`stream:false` snapshot fallback). Capability decision: `streaming=true`, `stateTransitionHistory=true`, `pushNotifications=false` (no outbound callback by design; clients stream/resubscribe), advertised in the card. Unit tests `src/a2a.zig`; live SSE/resubscribe test in `tests/extensions.zig`. |
| T-605 | A2A artifact/file part support with strict size/type/path limits | `[x]` **DONE** (2026-12-18) | `extractMessageForWorkspace` accepts text plus bounded file parts: inline base64 or local `file://` URIs only when canonical realpath is a regular file inside the configured workspace (symlink/traversal/outside/`http`/`https`/data/remote-host URIs rejected). Enforces per-tenant file/part/type/MIME allowlists (default 1 MiB/4 parts), stages allowed attachments 0600 under the session and injects bounded text safely into the prompt while preserving text-only flow. Workspace-confined snapshot changes become bounded output file artifacts (8 files, allowlisted MIME/size, base64 file part) in `taskJ` and incremental `artifact-update` events. Unit tests `src/a2a.zig`; end-to-end exfil/type/size/count rejects, staging visibility, and `made.txt` output artifact assertions in `tests/extensions.zig`. |
| T-606 | Multi-tenant A2A auth mapping and per-tenant quotas/rate limits | `[x]` **DONE** (2026-12-18) | `a2a_tenants` settings (object id→string/object or array) or `TOKENCODE_A2A_TENANTS` JSON maps tenant ids to tokens (`token`, `token_env`, or `token_sha256`; tokens hashed in memory, constant-time compare) while the local web token remains the `local` tenant. Tenant tokens authorize only card/A2A (never API v1). Task owners are tenant-scoped for read/cancel/publish isolation; per-tenant `max_tasks`, `max_active`/`max_concurrent`, `rate_limit`/`requests_per_min`, `max_request_bytes`, `max_file_bytes`, `max_file_parts`, and MIME allowlists are enforced (429 `-32029` rate, `-32000` quota/413 body), with tenant labels in audit and no token leakage. Unit tests `src/a2a.zig`; integration isolation/rate/quota/body tests in `tests/extensions.zig`. |

## 7. Workflows, webhooks, team adapters

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-701 | Durable approval-gated workflow pause/resume and human input steps | `[ ]` **TODO** | Extend versioned schema without allowing arbitrary code; journal inputs/decisions. |
| T-702 | Workflow triggers (scheduled/webhook) and bounded concurrency | `[ ]` **TODO** | Trusted config only; caps, cancellation, replay safety. |
| T-703 | Webhook key rotation/key-id support and delivery retry/outbox audit | `[ ]` **TODO** | Verify by configured key id; preserve timestamp/replay protection. |
| T-704 | Optional vendor-specific team adapters (out-of-process over SDK/API with signed delivery) | `[ ]` **TODO** | No core vendor dependency; explicit opt-in config. |

## 8. TUI Phase 10D parity

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-801 | Raw-mode editor with history, cursor editing, CJK cell-width layout, bracketed paste | `[ ]` **TODO** | Partial (T-805): raw-mode single-line editing with UTF-8 cursor/backspace/kill and non-TTY fallback landed; history, Ctrl-R, CJK cell-width layout, bracketed paste remain. Preserve functional inline streaming behavior and Ctrl-C semantics. |
| T-802 | Markdown terminal rendering and tool-result folding/preview | `[ ]` **TODO** | Bounded output; no ANSI injection from tool output. |
| T-803 | Session/model/effort pickers; image paste/attachments within provider limits | `[ ]` **TODO** | Provider-specific image part formats; bounds/errors surfaced inline. |
| T-804 | Slash commands `/diff`, `/undo`, Esc-Esc rewind, `/branch`, in-session login/logout | `[ ]` **TODO** | Wire existing snapshot/auth/session services; `/race` picker/review UI. |
| T-805 | Slash command drop-down in the inline TUI: `/` lists available commands, filters as the person types, ↑↓/Ctrl-P/Ctrl-N navigate, Tab completes, Enter accepts/runs, Esc dismisses | `[x]` **DONE** (2026-12-18) | Shared command catalog in `src/tui_input.zig` also drives `/help`; raw-mode TTY input with plain fallback for pipes; unit tests for filtering/selection/completion/key parsing/rendering and PTY end-to-end test in `tests/conformance.zig` (menu, filter, Tab completion, command run, clean exit). |

## 9. Workbench advanced panels

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-901 | Full Git worktree/PR/merge-back helpers in workbench | `[ ]` **TODO** | Human-only actions; safe path/lease checks; no target corruption. |
| T-902 | Trash/workspace cleanup flows, connection profile editor UI | `[ ]` **TODO** | Preserve existing legacy routes and auth checks. |
| T-903 | Model icon generation endpoint, PDF/CSV previews, project search, rewind previews | `[ ]` **TODO** | Bounded reads/render safety; no traversal. |
| T-904 | Suggestion worker slot orchestration and next-message UI integration | `[ ]` **TODO** | Keep `_oneshot` bounded and opt-in. |

## 10. Sandbox hardening

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-1001 | Broaden network denial to UDP/raw sockets and document exact enforced scope | `[ ]` **TODO** | Current Linux seccomp blocks AF_INET/AF_INET6/AF_PACKET socket creation; verify Landlock TCP rules and residual gaps. |
| T-1002 | Configurable per-profile temp/read-only path roots instead of shared `/tmp` | `[ ]` **TODO** | Fail closed if allowed root missing/invalid; tests for temp boundaries. |
| T-1003 | cgroup/namespace isolation where unprivileged and verifiable | `[ ]` **TODO** | Only enable capabilities proven by tests; report confinement honestly. |
| T-1004 | Process-tree cleanup audit (daemonized descendants, cleanup uncertainty reporting) | `[ ]` **TODO** | Preserve compatibility for timeout/cancel behavior. |

## 11. Testing, hardening, and parity gaps

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-1101 | Add dedicated `test-pty`, `test-security`, `test-stress`, `test-fuzz-smoke` build steps | `[ ]` **TODO** | Promote current PTY/web/sandbox/concurrency checks into dedicated suites. |
| T-1102 | Fuzz/property suites for JSON/SSE/MCP/A2A/webhook parsers and archive/compaction codecs | `[ ]` **TODO** | Crash-safe fuzz smoke with deterministic seeds. |
| T-1103 | Crash-injection tests for session/agent/race/workflow journals and lock recovery | `[ ]` **TODO** | No auto-execution of interrupted work; preserve evidence. |
| T-1104 | Full Markdown export parity and uncommon legacy stats formats | `[ ]` **TODO** | Compare against reference fixtures; keep safe renderer. |
| T-1105 | Differential conformance checks against `Orig/` for legacy single-agent flags-off behavior | `[ ]` **TODO** | Must remain byte/prompt-compatible with Phase 8–10 disabled. |

## 12. Blocked by external platform/tooling

| ID | Task | Status | Notes / acceptance |
|---|---|---|---|
| T-1201 | macOS Seatbelt sandbox adapter + platform security tests | `[!]` **BLOCKED** | Requires macOS runtime/kernel to verify; do not claim confinement without tests. |
| T-1202 | macOS WKWebView and Android wrapper rebuild/package tests | `[!]` **BLOCKED** | Requires macOS/Xcode and Android SDK/NDK/emulator tooling. |
| T-1203 | Live provider and real OAuth smoke tests | `[!]` **BLOCKED** | Requires credentials/accounts; protocol coverage remains fake-server/unit based. |
| T-1204 | Windows first-class port (paths/ACL/locks/ConPTY/Job Objects) | `[!]` **BLOCKED** | Separate platform subproject; current implementation is Unix-first. |
