# Architecture notes

## Layers

- **Core primitives**: `core.zig` (time, UUID/hash/random, global + thread-local request cancellation, SIGINT, atomic helpers), `json.zig`, `scheduler.zig` (bounded `concurrentMap` and mutex-serialized `LockedAllocator` for shared arenas),
  (dynamic JSON with insertion-ordered objects, deep clone, Python-compatible `json.dumps` styles), `fsutil.zig`
  (atomic temp+rename writes, FreeHand JSON files, advisory file locks via `Io.Dir` file locking, tree copy/remove).
- **Domain**: `config.zig` (typed defaults/overlay preserving unknown keys), `conversation` model lives in
  `transcript.zig`/`compaction.zig` over the dynamic JSON values (provider-native item shapes are preserved losslessly
  in transcripts), `pricing.zig`, `failures.zig`, `settings.zig`, `session.zig`.
- **Ports/adapters**: `providers/*` (HTTP transport, SSE, Responses/Anthropic/Chat codecs, converters), `process.zig`
  (child spawn/wait/timeout/process-group kill), `clipboard.zig` (bounded system clipboard image read and text/image copy
  through `wl-paste`/`xclip`/macOS `osascript` or OSC 52 fallback), `hooks.zig`, `shellenv.zig`, `mcp.zig` (stdio/HTTP/daemon), `auth.zig`
  (credential store + OAuth), `models.zig` (catalog cache), `trace.zig` (content-addressed call trace), `snapshots.zig`
  (Git plumbing outside the project repo), `terminals.zig` (POSIX PTY).
- **Application/runtime**: `agent.zig` (single-agent turn state machine, recovery, compaction orchestration, editable
  transcript adoption, bash tool, usage/cost accounting), `commands.zig` (account/session/trace/stats/mcp/web handlers and
  the hidden `_turn` worker), `suggestions.zig` (`_oneshot`, title cleanup, bounded per-turn suggestion slots),
  `gitflow.zig` (Git worktree/PR/merge-back), `modelicons.zig` (bundled model icon lookup), and
  `web.zig`/`workbench.zig` (local server, previews, search, connections, trash/workspaces and workbench operations).
- **Permissions and approvals**: `permissions.zig` parses trusted layered rules (`global` settings ∩ `session` config
  ∩ named-agent overrides ∩ agent/definition layers) with monotone intersection and allow < ask < deny precedence.
  Policy evaluation happens in the agent tool gate before execution; `ask` opens a short-lived file-backed approval
  record bound by SHA-256 to session+agent+tool+canonical arguments. TUI prompts synchronously; headless/web/SDK wait
  on the broker while `approvals` CLI, legacy `/api/approvals`, API v1 `/api/v1/approvals`, or `/approval.js` resolve it.
  `agents.zig` intersects child/racer definition policies (declared tools/read-only/permissions) before workspace creation.
  `skills.zig` parses skill front matter and optional invocation metadata (`arguments`, `permissions`,
  `allowed-tools`); with the opt-in `skill_tools` gate the agent exposes `invoke_skill`, renders the body with
  single-pass argument substitution, and intersects the skill's policy layer into the tool gate and parallel-read
  eligibility for the rest of that turn. Skill metadata can only restrict; malformed metadata fails closed.
- **Phase 8-10 extensions (opt-in)**: `features.zig` gates (including `parallel_read`); `scheduler.zig` bounded task/allocator helpers; `tools.zig` typed built-ins/MCP registry; `network.zig` opt-in typed network tools (`webfetch`/`websearch`) with SSRF/address policy, pinned timed HTTP/TLS client, bounded decoding and search-provider clients;
  `sandbox.zig` Linux Landlock/seccomp wrapper; `gitutil.zig` hardened Git; `agents.zig` bounded logical agent manager,
  hierarchical budgets, mailboxes, managed worktree/copy bindings and leases, persisted definitions, explicit resume
  policy, orphan process/worktree cleanup audit, evidence-preserving GC; `race.zig` Git-worktree or bounded copy-fallback
  racers, validation, multi-judge/tie/objective policy v2, journaled apply/rollback/recovery, evidence-preserving GC;
  `workflow.zig` trusted v1 JSON runner with journal/resume; `sdk.zig`
  Zig SDK + stdio JSON-RPC; `a2a.zig` A2A card/task store, tenant policies/quotas, bounded task event/artifact support; `adapters.zig` signed webhook verification/replay;
  `cmd_ext.zig` experimental CLI commands; `c_api.zig` optional C ABI over the SDK.
- **Interfaces**: `cli.zig`, `tui.zig` + `tui_input.zig` + `tui_render.zig` (raw-mode line editor with bounded history persisted/shared in `$FREEHAND_HOME/history`,
  Ctrl-R incremental search, cell-width CJK layout, bracketed paste with large-paste placeholders, turn-end status closures/context warning and filtered `/` command menu; safe streaming
  Markdown/tool-preview renderer; pickers and image attachments; reference-style in-place live region with a persistent
  boxed input/footer and, during turns, a bounded plain pending-reply preview above it via synchronized `Screen`
  paint/commit/cursor tracking),
  `web.zig` + `web_journal.zig` + embedded assets under
  `src/web/` (API v1, durable bounded resumable SSE journal, structured audit/rate limits, A2A/webhook routes gated off
  by default).

## Ownership and lifetimes

JSON trees and request/response documents are allocated from an explicit `std.mem.Allocator` (usually a per-request or
per-agent arena). The agent owns its transcript/meta/config JSON; long-lived file state is written atomically and
re-read rather than shared by pointer. Shared web-hub session pid maps use `std.heap.c_allocator` and `std.Io.Mutex`;
the bounded SSE journal/audit log and rate limiter own c-allocator state (journal/audit persisted under
`$FREEHAND_HOME/web`, files 0600, directory 0700), and each connection task owns a private arena freed on return.

## Effects, deadlines, cancellation

- Process execution uses a new process group (`pgid = 0`) and a polling `waitpid` loop that checks the global
  cancellation flag and a deadline, then sends SIGKILL to `-pid` and reaps. The bash tool streams combined output into a
  spool file and reads a bounded 4 MB head/tail window.
- `core.sleep` sleeps in 50 ms slices so SIGINT wakes waits (retries, empty-reply backoff, setup polls).
- HTTP requests are synchronous over `std.http.Client` with connection-close semantics; cancellation is checked before
  requests and between stream chunks. MCP stdio/daemon/HTTP reads poll with deadlines, cap RPC lines/payloads and
  descriptors/results, reconnect HTTP sessions or persistent proxies once on disconnect, and use bounded parallel
  discovery with per-server exponential backoff (1s..60s) for failed servers. Retry loops use the configured retry
  budgets/limits and backoff.
- Web turn workers run as separate `zhand _turn` child processes, giving each turn its own cancellation flag and
  session lock; interrupt signals the child's process group. SDK stdio requests run in bounded worker threads with a
  thread-local request token (`core.request_cancel`) layered under the global cancellation flag.

## Concurrency and scheduling

- `src/scheduler.zig`: `LockedAllocator` serializes an otherwise non-thread-safe allocator (arenas) with an `Io.Mutex`
  for the manager/race/SDK worker tasks; `concurrentMap` runs a bounded window of `Io.concurrent` tasks and stores
  per-index results so callers commit in deterministic call order. No task model uses thread-per-logical-agent.
- `agents.Manager`: all state is guarded by `Io.Mutex` + `Io.Condition`; a drain spawns at most `Limits.max_active`
  worker threads (also capped by `provider_limit`) from a fixed slot pool. `wait` outcomes release the slot and requeue
  the record with a new FIFO sequence; descendants settle before ancestors; roots are served round-robin with FIFO
  order within a root; `interactive_reserved` keeps batch runs at `max_active - reserved` so `SpawnOptions.interactive`
  agents can use reserved capacity immediately. `Limits.tool_limit` is a manager-wide permit count exposed to tools;
  cancellation while running is finalized deterministically when the executor returns; persisted non-terminal records
  recover as `interrupted`, settle reservations and never auto-run. Explicit root-only `ResumePolicy.retry_interrupted`
  is required to requeue; interrupted children are always refused. Orphan cleanup verifies PID start times before
  signaling stale owners and removes only canonical managed workspace paths; GC keeps `agents.json`/events/artifacts
  and reports unknown directories without deleting them.
- `race.zig`: `racer_concurrency` (auto `min(racer_count, 4)`, max 8) and `validation_concurrency` (1..8) bound task
  windows; worker results are committed by the coordinator in racer/check order and validation artifacts use per-racer
  directories. The target repository lock is held only while adding/removing workspaces, so multiple races can execute
  concurrently against one target; non-Git targets use a bounded sorted manifest (file/count/byte/depth limits, no
  symlinks/special files) and mode-preserving copy patches. Multi-judge responses are aggregated with top-vote
  agreement and deterministic tie policies, optional-check penalties and policy-versioned (`v2`) decision digests.
  Apply writes a phase journal with safeguard backups; failures/crashes roll back or recover explicitly with failed-path
  reporting and idempotent reapply. GC prunes only managed/transient paths and preserves winner patch + audit evidence;
  the real backend allocates through `LockedAllocator`.
- `parallel_read` (opt-in feature): only consecutive explicitly-allowed pure reads (`read`, `ls`, `glob`, `grep`,
  `git_status`, `git_diff`) enter a batch (`parallel_read_limit`), with per-call `c_allocator` arenas copied back into
  the agent allocator before release. Writes, bash/`git_commit`, MCP tools, invalid calls and ask/deny approvals are
  serialized barriers; `max_tools_per_turn` caps tool execution per model turn (extra calls receive an error result).
- SDK stdio server (`sdk.runStdioWith`): bounded worker pool plus bounded pending queue (reader blocks for backpressure),
  a mutex-protected active request map keyed by canonical JSON id, and per-request cancellation tokens. Workers set
  `core.request_cancel` thread-local before dispatch; `notifications/cancelled` and `$/cancelRequest` set the active
  token and handlers observe `core.requested()`; canceled responses use JSON-RPC `-32800`. Shutdown/EOF stops reading,
  waits a grace period for active/queued work, then requests cancellation of all remaining tokens and waits for clean
  exit before writing the final shutdown response. Responses/notifications share one output mutex.

## Persistence and compatibility

- `fsutil.writeJson` writes `pyjson.indented` (ensure_ascii=False) plus newline via temp+rename, matching FreeHand's
  session files; new session `config.json`/`session.json` use indented ASCII like the reference. Settings/auth writes use
  uniquely named temp files and 0600 for credentials.
- The call trace stores each distinct JSON value once (`blobs.jsonl`) and reconstructs requests from a frame plus shared
  item prefixes (`requests.jsonl`), verifying the SHA-256 of Python-default JSON bytes.
- Compaction cuts only at valid turn boundaries, never between a tool call and result; summaries are validated for
  completeness, refusal, tool calls, and estimated reduction; originals are archived in `log/outputs/`.
- Append-only journals (`journal.jsonl`, `events.jsonl`, web SSE journal/audit) insert a separating newline when a
  crashed writer left a partial tail, so later valid records stay parseable while damaged bytes remain inspectable.
  Corrupt `transcript.json`, `meta.json` or manager `agents.json` state is preserved as a `.corrupt` neighbour before a
  healthy save can replace it; last-good transcripts restore the session, and interrupted agent/workflow/race work is
  marked terminal-with-evidence rather than auto-run or auto-applied.
- Export/stat codecs follow the reference formats exactly for legacy sessions: Python-compatible line splitting and
  lossy UTF-8 decoding for archived journals, partial old tool-argument recovery/`apply_patch` blocks in Markdown, and
  stable column formatting/aggregation for FreeHand, Codex and Claude Code stats.

## Security posture

- Path capabilities for workbench file APIs reject absolute paths and `..`, resolve real paths, and require containment
  inside the workspace root (symlink escapes rejected).
- Web auth requires the loopback Host header, matching Origin when present, JSON Content-Type for POST, and a
  constant-time match of the per-process token from an HttpOnly SameSite=Strict cookie or Bearer header. CSP is set on
  the page/static assets.
- No Authorization header or OAuth/API key value is written into call traces or session files; MCP header/env expansion
  happens in memory and transport error URLs redact userinfo/query/fragment. MCP descriptors are validated/sanitized and
  bounded before exposure; results/resources/images and media budgets are capped; disabled/failed servers report
  bounded health state without blocking healthy tools. Persistent MCP sockets live in 0700 dirs with 0600 socket mode.
- `bash` remains unsandboxed under the default `legacy_compat` profile; no sandbox claim is made. Opt-in
  `sandbox_profile` (`workspace_write`, `read_only`, `strict`, or object fields `temp`, `read_only_paths`, `namespaces`,
  `pid_namespace`, `cgroup`) uses two-stage `_sandbox_exec`/`_sandbox_child` (+ `_sandbox_init` for PID namespaces):
  Linux Landlock filesystems + TCP bind/connect rules, seccomp AF_UNIX-only socket allowlist with arch/x32 checks and
  `io_uring_setup` denial, rlimits, private per-invocation temp leaves under the configured base, mandatory read-only
  path roots, opt-in unprivileged namespaces and delegated cgroup v2 pids confinement. Missing/invalid roots or
  unavailable requested isolation fail closed; reports state requested namespaces/cgroup availability, per-invocation
  temp scope, and exact network scope. AF_UNIX local IPC and inherited FDs are residual gaps, not claimed confinement.
  Process cleanup uses `PR_SET_CHILD_SUBREAPER` + `/proc` identity snapshots to kill/reap daemonized descendants on
  normal/timeout/cancel completion and reports descendant counts/cleanup uncertainty; timeout/cancel process-group
  SIGKILL behavior is unchanged. Other platforms fail closed.
- Phase 8-10 routes/commands/tools are feature-gated (config keys or `ZHAND_*`); API v1 requires `--api-v1`, A2A
  requires `--a2a`, webhooks require `--webhooks` plus a configured HMAC secret. API v1 requires the local loopback
  token/cookie/Bearer with Host/Origin/JSON checks, fixed-window rate limiting, bounded headers/bodies, and writes only
  structured non-secret audit metadata (no headers/query/body/tokens). A2A accepts the local token plus optional
  configured multi-tenant bearer tokens mapped to isolated owners with per-tenant task/concurrency/rate/request/file
  quotas; tenant tokens cannot access API v1. A2A file parts and output artifacts are MIME/size/count bounded and
  path-confined to the canonical workspace; push notifications are explicitly disabled while streaming/resubscribe is
  incremental from a bounded per-task event log.
- Typed tools and race/agent workspaces confine paths to canonical capability roots and reject traversal/symlink escape;
  agent/race/apply operations acquire exclusive workspace/target leases and roll back failed applies with safeguard
  backups (including file modes); copy-fallback manifests reject symlinks/special files/oversized trees. Agent worktree
  and orphan cleanup verifies managed path containment before deletion; GC never deletes unknown directories.
- Permission rules are trusted config only and never derived from model output, tool results, or MCP descriptors;
  malformed rules fail closed. Approval files are 0600 with lock-protected atomic updates, redact sensitive argument
  keys in bounded previews, bind one normalized call and agent/session, expire, and cannot be re-decided once terminal.
  Diagnostics (`status`, `permissions`, health/permissions routes, SDK/TUI) report profile/source/confinement and
  masked credential-key state only.

## Phase 0 probe findings (Zig 0.16.0)

- `std.Io`/`std.http.Client` POST + chunked/SSE streaming, GET, response headers, and abrupt close work against loopback
  servers. Connections are created per request and closed (`keep_alive = false`); response and client objects must be
  heap-stable because `Request.client` points back at the client.
- `std.process.spawn` supports pipes, explicit env/cwd, and `pgid = 0` to create a process group on Linux/macOS.
  `waitpid(WNOHANG)` + `poll` drive timeouts/cancellation; `kill(-pid, SIG)` reaches descendants.
- POSIX PTYs work via libc `openpty` + `fork`/`setsid`/`TIOCSCTTY`/`execve`; master reads use nonblocking fds + `poll`.
- Python-compatible JSON formatting differences are isolated in `json.zig` (`dumps` styles, shortest-round-trip float
  formatting, Unicode/ASCII escaping, indentation).
- `std.json` dynamic values preserve object insertion order (`StringArrayHashMap`), which is required for byte-compatible
  session/config/trace files.

## Testing and compatibility gates

- `zig build test` runs the hermetic unit, integration, web, conformance, extension, reference-golden, crash-recovery
  and deterministic fuzz-smoke suites. Focused entry points select subsets of the same roots: `test-pty` (raw PTY/TUI
  interaction), `test-security` (web auth/traversal, real-kernel sandbox, permissions/approval, MCP/A2A bounds),
  `test-stress` (bounded scheduler/race/SDK concurrency stress), plus `test-golden`, `test-crash-recovery` and
  `test-fuzz-smoke`.
- `tests/fuzz_smoke.zig` drives deterministic PRNG seeds over bounded JSON, SSE/provider-stream, MCP descriptor/result,
  A2A message/tenant/file, webhook signature/replay, compaction/archive codec and export lossy-line inputs. Every case
  resets an arena, asserts parser bounds and never lets a malformed input abort the harness.
- `tests/differential.zig` runs `test-differential`: it builds a local reference checkout (passed with `-Dreference-root=<path>`) offline into `.zig-cache/ref-target` and executes
  both binaries on the same fixed container session against a scripted fake Responses server. Simple and bash-tool
  turns compare request bytes (excluding the per-session cache key), transcript, meta counters, journal events, stderr
  and exit codes after normalizing only ids, timestamps and wall-clock tool durations. This guards the flags-off
  legacy single-agent prompt/schema contract.
