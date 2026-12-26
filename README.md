# zhand - native Zig implementation

`zhand` is a native Zig implementation of the FreeHand coding agent, following `DESIGN_DOC.MD` and `IMPLEMENTATION_PLAN.MD`.
It is a small terminal coding agent: the model receives one editable transcript, one tool (`bash`),
and one loop. It runs shell commands, edits its own context, and stops by replying without a tool call.

Compatible with the FreeHand legacy formats.

## Build

Requires Zig 0.16.0 (pinned in `.zig-version`). No third-party Zig packages are used; only libc is linked.

```sh
zig build                       # build zig-out/bin/zhand
zig build test                  # unit + integration + conformance + web + extensions + golden + crash + fuzz suites (hermetic)
zig build test-unit
zig build test-integration
zig build test-conformance
zig build test-web
zig build test-extensions
zig build test-pty              # focused PTY/TUI interaction subset
zig build test-security         # focused auth/traversal/sandbox/permission/MCP/A2A bounds subset
zig build test-stress           # deterministic scheduler/race/SDK concurrency stress subset
zig build test-fuzz-smoke       # deterministic-seed parser/codec fuzz smoke
zig build test-golden           # byte-exact reference Markdown export and stats fixtures
zig build test-crash-recovery   # damaged journals, stale locks, no auto-run checks
zig build test-differential -Dreference-root=<path>   # live flags-off differential check (needs cargo offline cache)
zig fmt --check build.zig src tests
```

`test-differential` builds a local Rust reference checkout (passed with `-Dreference-root=<path>`) offline into `.zig-cache/ref-target` and compares normalized requests, transcripts, meta, journals, stderr and exit codes against the Zig binary.

## Usage

```sh
zhand                         # interactive session (starts with MESSAGE if given)
zhand -p "fix the tests"      # headless: final reply on stdout, activity on stderr
zhand -p "task" --json        # NDJSON schema 1 event stream
zhand -p - < task.txt         # read the task from stdin
zhand -c                      # continue the most recently active session in this folder
zhand --resume [ID] [--fork]  # resume/fork a session by unique ID (a unique prefix works too)
zhand --provider anthropic --model claude-opus-5-5 -p "..."
```

Model/profile flags: `--model`, `--effort low|medium|high|xhigh|max`, `--provider NAME` (`openai-responses`, `anthropic`,
`openai-chat`, or a named preset: `openai`, `openrouter`, `gemini`, `deepseek`, `kimi`/`kimi-cn`, `qwen`/`qwen-cn`, `zai`,
`zhipu`, `minimax`/`minimax-cn`, `xai`, `groq`, `mistral`, `opencode`, `opencode-go`, `chatgpt`, `ollama`, `lmstudio`, `vllm`, `custom`: presets fill the
endpoint, key variable, default model and auth; see [`docs/PROVIDERS.md`](docs/PROVIDERS.md)), `--api-base`, `--api-key-env`.
Credentials can be set in the environment, saved with `zhand login SERVICE`, or placed in `$FREEHAND_HOME/env`
(default `~/.config/zhand/env`, mode 0600) as `export KEY=value` lines; zhand loads that file at startup and its values
override the inherited environment like a sourced shell file. Without `--provider`, zhand uses the saved default
provider from `$FREEHAND_HOME/config.json` (`openai-responses` if none); `zhand login SERVICE --default` switches it and
reuses an already configured key instead of prompting for it again.
Sessions live in `$FREEHAND_HOME` (default `~/.config/zhand`, falling back to a pre-existing `~/.freehand` when `~/.config/zhand` is absent), in the FreeHand-compatible layout:
`prompt.md`, `config.json`, `session.json`, `transcript.json`, `task.md`, `messages.json`, `snapshots.json`,
`log/{journal.jsonl,harness.log,outputs/,result.md}`, `.state/{meta.json,transcript.last_good.json,session.lock}`,
and the call trace beside the session in `trace/<id>/` (`blobs.jsonl`, `requests.jsonl`).
Prompt history is shared across folders in `$FREEHAND_HOME/history` (FreeHand's `# time · folder` plus `+`-line format,
with the current folder's entries last).
Each session directory is named by its unique ID (`YYYYMMDD-HHMMSS-<6 hex>`, also stored in `session.json`):
`/new` prints the ID it created, `zhand sessions list` shows IDs in the first column, `/session` prints the active
session path, `zhand --resume <session_id>` jumps directly to a session (a unique prefix also works), and
`zhand -c` resumes the most recently active session in the current folder.

Subcommands:

| Command | Purpose |
|---|---|
| `login [SERVICE]`, `logout [SERVICE]`, `status` | ChatGPT OAuth PKCE loopback sign-in / API keys / credential overview |
| `models [--provider P] [--sync] [--catalog-url URL]` | List provider models (`P` accepts protocol kinds or named presets); sync models.json from the provider and models.dev |
| `sessions [list\|export\|rm] [--all] [--limit N] [-o FILE] [--html] [-y] [ID]` | Session listing, Markdown/HTML export, trash-by-delete |
| `trace [ID] [--request N] [--verify] [-o FILE]` | Rebuild and verify call-trace requests byte-exactly from hashes |
| `stats [--days N] [--by-model]` | Token/cost rollups over FreeHand, Codex, and Claude Code logs |
| `mcp [list\|add\|remove\|status\|tools\|call] ...` | MCP stdio/HTTP servers, tools, calls, bounded descriptors/results, health/backoff status, persistent Unix-socket daemon |
| `skills [show NAME \| render NAME [key=value ...]]` | Skills visible to a new session in this folder; full metadata/body and rendered argument templates |
| `web [--port PORT] [--no-open] [--json] [--api-v1] [--a2a] [--webhooks]` | Local-only browser workbench server (token/cookie auth, SSE, PTY terminals); optional gated API v1/resumable SSE, A2A, signed webhooks |
| `race start|status|list|apply|cancel|cleanup|recover|gc` | Experimental Phase 9 race engine over Git worktrees or bounded non-Git copy workspaces (enable `race_enabled`/`ZHAND_RACE`) |
| `workflow validate|run|status|list|cancel|resume|recover` | Experimental Phase 10 trusted JSON workflow engine (enable `workflows_enabled`/`ZHAND_WORKFLOWS`) |
| `agents list|spawn|run|status|cancel|resume|cleanup|gc|recover` | Experimental Phase 8 bounded multi-agent manager (enable `agents_enabled`/`ZHAND_AGENTS`) |
| `permissions [--session DIR] [--agent NAME] [--tool TOOL] [--json]` | Effective permission profile, policy source, approval timeout, confinement, and optional tool decision |
| `approvals list|show|approve|deny|cancel` | Inspect/resolve pending permission approvals through the shared file broker |
| `sdk [--stdio]` | Newline-delimited JSON-RPC 2.0 SDK facade (also `_jsonrpc`; Zig module `zhand` and C ABI library) |
| `runtime` | Container mode using `$FREEHAND_SESSION` (task.md, crash recording) |

## What is implemented

Core runtime and persistence:

- Typed configuration defaults/overlay with unknown-key preservation and FreeHand/Python-compatible JSON formatting.
- Three provider profiles over `std.http` + an incremental SSE parser: Responses (including ChatGPT header/flag behavior),
  Anthropic Messages (stream accumulator, adaptive thinking gates, cache breakpoints, tool input JSON fragments),
  OpenAI-compatible Chat (vendor reasoning/effort fields, Mistral IDs, OpenRouter caching, streamed tool merging).
- Named provider support for every API service mentioned by the reference plus OpenCode: the 16 original `login`
  services (OpenAI, Anthropic, OpenRouter, Gemini, DeepSeek, Kimi, Qwen, Z.ai/Zhipu, MiniMax, xAI, Groq, Mistral),
  OpenCode (`opencode`) and OpenCode Go (`opencode-go`, `OPENCODE_API_KEY` or `OPENCODE_GO_API_KEY`), plus ChatGPT sign-in, Ollama, LM Studio,
  vLLM and custom compatible services. Names work in `--provider`, `config.json`, `models --provider`, login/logout,
  connection profiles and the workbench; canonical session configs keep the three protocol kinds for FreeHand parity.
  `zhand login --help` and `models --help` list them; see [`docs/PROVIDERS.md`](docs/PROVIDERS.md).
- Failures/retry classification, backoff/budget, transcript recovery (last-good restore, unpaired call repair, image/reasoning strip,
  compaction on overflow), empty-reply retries, refusal handling, usage/cost accounting with the built-in pricing table,
  model catalog cache and pricing overrides.
- Full agent turn loop with editable-transcript adoption (hash check, tail preservation, token re-estimate, viewed-image
  detection, edit journal/trace/events), progress reminders, status line, max turns/cost, interruption, crash state.
  Stopping (Ctrl-C, SIGINT, or web interrupt) shuts down active provider HTTP sockets so a stalled request body,
  response head, or stream unblocks immediately instead of waiting for the network timeout.
- `bash` tool: `bash -lc` in configured workdir, own process group, timeout/cancel group kill, full output spooled under
  `log/outputs/tNNN_cK.txt`, head/tail 4 MB window, middle truncation in transcript, non-UTF-8 output decoded lossily
  (`U+FFFD`, matching reference) before it enters the transcript/providers, shell environment policy filtering, and non-blocking `on_session_start`/`pre_bash`/`post_bash`/`post_turn` lifecycle hooks.
- FreeHand-compatible session create/list/find/fork/delete/title, context block (environment, AGENTS/CLAUDE files, trust,
  skills, MCP note), compaction (prepare/split/summarize/validate/archive), call trace writer/reader/verify,
  Markdown/HTML export (Markdown byte-matches all reference legacy fixtures, including truncated legacy tool arguments,
  lossy UTF-8 and Python Unicode line breaks; HTML uses the safe CommonMark-subset renderer plus patch/view blocks),
  stats (reference-formatted FreeHand, Codex and Claude Code rollups including legacy fixture shapes),
  skills front matter/discovery/CLI (`show`/`render`), opt-in `invoke_skill` with argument templating and restrict-only skill permissions, MCP context note.
- Auth store (`auth.json` 0600, host ID, API keys), OAuth PKCE loopback login with state/nonce/ID-token checks,
  token refresh rotation under a lock, logout revocation, model listing.

Interfaces and tools:

- CLI parser/dispatch, headless text and `--json` schema 1, resume/continue/fork/overrides, stdin task, runtime mode,
  account/sessions/trace/stats/skills commands, `_oneshot` worker for titles/suggestions.
- Inline interactive terminal session (functional streaming loop with raw-mode input when on a TTY): first-run
  project trust yes/no prompt before a new session in an untrusted folder (saves the answer, Esc backs out without
  creating a session, resumed sessions skip it), bounded prompt
  history persisted and shared across folders in `$FREEHAND_HOME/history`, and reference filterable Ctrl-R history picker, UTF-8/CJK cell-width wrapped multiline editing (Alt/Ctrl/Shift-Enter
  or Ctrl-J new lines, backslash-Enter continuation, word/line motions, Ctrl-A/E/B/F/H/K/U/W, Alt-Backspace, Home/End),
  bracketed paste (large pastes collapse into `[Pasted text #N +M lines]` placeholders expanded on submit),
  reference-style
  streaming Markdown replies (`●` blocks with the reference palette, headings, lists, tables, quotes and wrapping) and
  reasoning summaries (when a model exposes reasoning, each step renders as a collapsible `◇ Thinking` block: the default
  `show_thinking=titles` commits a collapsed dim-italic `◇ Thinking (ctrl+o to expand)` line, and Ctrl-O toggles the dim
  reasoning body (indented to column 2 with no connector) in a repaintable viewer above the live region/idle composer;
  `/thinking full` commits the expanded body permanently, `off` hides reasoning entirely, and the mode persists; models
  that expose no reasoning render nothing),
  folded/sanitized tool previews (`$ Bash(arg)` header with bold name, dim arg and status color amber running /
  green success / red failure, or `●`/`✓`/`✗` status glyphs under NO_COLOR; results start on the line below with
  `  ⎿  ` and dim text, show the first line plus `… (+N lines, ctrl+o to expand)` when truncated, color git-style
  diffs (bold headers, green additions, red deletions, accent hunks), and prepend `exit N` in red on failure; while
  a bash command runs, the last four non-empty output lines stream live dimmed under the
  active tool line, refreshed every 80 ms and cleared when it finishes),
  a live activity line for the running phase (Thinking… / Writing… / Running…) with the amber pulsing `◇ ◈ ◆ ◈`
  glyph (250 ms per frame, `status_pulse` config on by default; `false` keeps a static `◇`) followed by the label and
  the dim elapsed/token/interrupt group (the pulse stays glyph-based under NO_COLOR),
  turn-end status closures (`✓ Worked for Xs`, `■ Interrupted · tell the model what to do instead`, `✗ …` errors and the `context_full` `/context`/`/new`/`/model` hint) with a warn-colored 85%-context warning, and a non-blocking `post_turn` hook after completed outcomes,
  strict message-stream grid (bullets/glyphs at column 0, all text at column 2, wrapped continuations at column 2,
  wrap width `terminal width - 2 - right margin`, and result continuations at column 5; `> ` user prompts, `● `
  assistant replies, `$ ` tool calls, `◇ ` reasoning and `· ` notices; exactly one blank line between blocks and none
  between a tool header and its result, never leading/trailing/doubled blanks; display-width aware for wide chars,
  combining marks and emoji; `ascii_glyphs` config or `ZHAND_ASCII_GLYPHS` switches `⎿`→`|_`, `●`→`*`, `◇`→`o`,
  `◈`→`O`, `◆`→`@`; a
  blank spacer row above the composer box remains, with no full-width borders or background tint so committed lines
  stay clean in native scrollback and copy-paste),
  an inline startup header printed once into scrollback above the conversation and composer: a compact five-line thin
  line-art `ZHAND` wordmark split beside a metadata block with the version tag, active workspace path, Git branch and clean/dirty
  status, connected model name, and max session token limit (stacked on medium terminals, collapsed to `zhand v…` with
  truncated paths/metadata on narrow ones, with no tagline, outer border, or background fill),
  a full-screen in-place live region (synchronized repaint with finished lines committed above it; the reference-style boxed
  input and status bar stay visible while idle, and during turns the in-progress reply is previewed as plain wrapped
  text above the box with an activity/tool line; terminal resizes trigger an immediate viewport reset/repaint so
  reflowed old border/status rows never linger above the live UI; the composer border reports state at a glance: dim gray when the
  terminal is idle/unfocused, accent when focused, amber while the agent runs, and green once a message is queued,
  using terminal focus reports (CSI ? 1004) and failing safe to focused when the terminal does not support them; the
  status bar shows model · effort, a compact dim workspace-root
  path taken from the session config (abbreviated from the front like `…/repo` when narrow and unaffected by child
  shells changing directory), plus a gradient context-usage bar with percentage and session cost),
  session/effort pickers plus a filterable model picker (refreshes the current provider's live `/models` list into the cache on open, shows every cached model without truncation, case-insensitive search over model names and cached display names, typed custom model fallback), bounded image attachments (Ctrl-V reads a clipboard image into an `[Image #N]` placeholder, path/data-URL paste or `/attach`; provider-specific image parts, up to 8 per message), `/copy` for the last reply, nth reply, code block or an image (pending attachment, latest transcript image or `/copy image PATH`) through the system clipboard or OSC 52, a filtered `/` command drop-down with
  Tab completion and an `@` file/folder completion drop-down (project scan, path ranking, folder drill-down, Tab/Enter insert),
  snapshots (`/diff`, `/undo`, Esc-Esc clear/rewind), `/new` (also `/clear`) clears the screen and starts a fresh session
  in the current folder and prints its unique ID, `/resume` opens a filterable keyboard picker (↑↓/Ctrl-P/Ctrl-N/Tab/Enter/Esc, type
  to narrow) of earlier sessions in this folder excluding the current one (title with ID, age, call count and known
  cost detail), `/resume <session_id>` (unique prefix works) switches directly without the picker, and switching or
  resuming with `-c`/`--resume` clears/replays the trailing session history (bounded to the last 40 steps) on screen;
  `/sessions` switches including the current session, `/branch` (also `/fork`), in-session `/login`/`/logout`, gated `/race`
  picker/review with explicit apply, `/context` transcript editor, `/export` HTML/Markdown, `/rename`, `/usage`, `/theme`,
  `/mcp`, `/skills`, permissions/status/session/compact/quit commands, `!`/`!!` shell commands,
  `?` shortcut help, filterable Alt-P model picker, Ctrl-O expand/collapse thinking (falling back to full tool output), Ctrl-G `$EDITOR`, Ctrl-L redraw, Ctrl-Z suspend,
  Ctrl-C double-press quit/clear, Ctrl-D delete/quit, and a live turn composer: while a turn is running, raw-mode
  typing stays in the boxed input with the `enter queues a message` footer, Enter queues text for the model's next
  step (`↳ … · at the next step`; `↑` on an empty input takes the newest unsent message back), `/thinking` and Ctrl-O
  work while busy, other slash commands run after the turn, Ctrl-C interrupts, Esc twice rewinds after the turn, and
  an unqueued draft or unsent queued text returns to the idle input. On exit (`/quit`, `/exit`, Ctrl-D or EOF) the TUI
  prints a dim `Session saved · zhand -c resumes it here (or --resume <session_id>)` line naming the active session.
  A turn lasting at least 30 seconds rings the terminal bell when it finishes (each submitted turn, including
  queued follow-up turns), unless the shared `notify` setting is `off`; settings are re-read per turn, and
  `system` still rings in the terminal while the web workbench owns OS notifications.
- MCP: stdio JSON-RPC and streamable HTTP transports, handshake, server-request refusal (`-32601`), paginated tools,
  calls, bounded/sanitized descriptors and text/image/audio/resource results, CLI add/list/remove/status/tools/call,
  per-server health/backoff and disabled/failed reporting, HTTP session-expiry reconnect, plus a 0600 Unix-socket daemon
  (0700 dir, idle expiry, on-demand startup/reconnect) for `--persistent` stdio servers.
- Local web server: loopback bind, per-process bearer token + HttpOnly SameSite=Strict cookie, Host/Origin/Content-Type
  checks, constant-time secret compare, CSP, embedded original browser UI assets (`src/web/` with licenses), a composer
  whose border reflects state (dim gray idle, accent focused, amber while the agent runs, green with queued messages), API routes
  for state/projects/sessions/history/titles/flags/delete/config/export/context/events (SSE hello + live turn events),
  trust/settings, workbench file listing/read/write/mkdir/rename/delete/search, Git status/diff/stage/unstage/discard/
  commit/push, health/state/skills, and integrated PTY terminals (openpty/fork/exec, scrollback, resize, input, cleanup).
  Turn-end notifications follow the shared `notify` setting (`bell`/`system`/`off`): with `system`, a finished
  reply raises a browser `Notification` while the page is hidden or unfocused, a toast when another session in view
  is done, and the desktop bridge when present.
- Git-backed snapshots outside the project repository: shared per-folder store with alternates, exclusions/large-file
  skipping, checkpoints, diffs, changes, undo, restore, restore-paths, rewind/restore-to; wired into web turns so changes
  are reported and undo/restore endpoints operate on real checkpoints.
- Secret redaction primitives are limited to keeping Authorization headers out of traces/requests; no credentials are
  written to logs or traces by construction.

## Experimental Phase 8-10 capabilities (opt-in)

All Phase 8-10 surfaces are disabled by default; enabling them does not alter default single-agent prompts or schemas.
Enable with trusted config keys in `$FREEHAND_HOME/config.json` or environment variables:

| Capability | Enable with | Interfaces / notes |
|---|---|---|
| Permission policy + approvals | trusted `permissions` config (global settings and/or session config; `approval_timeout_s`, default 60s) | Layered policy (`default`, `tools`, `mcp.<server>/tools`, per-agent `agents.<name>` overrides) with monotone intersection and deny > ask > allow precedence; child/racer definitions intersect allowlists and read-only restrictions. `ask` creates a short-lived, SHA-256 call-bound approval record under `$FREEHAND_HOME/approvals`; resolved via TUI prompt, `zhand approvals`, legacy `/api/approvals`, API v1 `/api/v1/approvals`, web approval dialog, or SDK notifications. No rules = legacy allow compatibility. See schema/tests in `src/permissions.zig`, `tests/extensions.zig`. |
| Typed tools (`read`, `write`, `edit`, `ls`, `glob`, `grep`, `git_status`, `git_diff`, `git_commit`) | `extended_tools` / `ZHAND_EXTENDED_TOOLS` | Normal model tool pipeline with workspace-root confinement, bounded reads/searches, SHA-256 preconditions, hardened Git. |
| Typed network tools (`webfetch`, `websearch`) | `network_tools` / `ZHAND_NETWORK_TOOLS` (`network_timeout_s`, `network_max_bytes`, `websearch_provider`, `websearch_endpoint`, `websearch_api_key_env`, `websearch_max_results`) | `webfetch` fetches one public HTTP(S) URL with SSRF-safe URL/address policy (HTTP(S) only, rejects localhost/loopback/private/link-local/metadata/CGNAT/special ranges, validates all DNS answers, pins the connection to the validated address with a timed connect, revalidates every redirect, and caps headers/body/decompression/time/content types); fetched text is sanitized and wrapped in `<<<UNTRUSTED WEB CONTENT>>>` markers. `websearch` queries a configured provider (`brave`, `tavily`, `serper`, or self-hosted `searxng`) with credentials from the auth store/environment (never model arguments or logs), bounds result count/fields/output, refuses redirects, and marks results untrusted. Disabled by default; provide/approval rules apply through the normal permission pipeline. See `src/network.zig`, `tests/extensions.zig`. |
| Skill invocation (`invoke_skill`) | `skill_tools` / `ZHAND_SKILL_TOOLS` | Explicitly load a named skill (`SKILL.md`) with declared argument templating (`$ARGUMENTS`, `$1..$N`, `{{name}}`) and activate its restrict-only `permissions`/`allowed-tools` layer for the rest of the turn; cannot loosen global/session/agent policy. Default off (discovery/listing unchanged). |
| Opt-in parallel read tools | `parallel_read` / `ZHAND_PARALLEL_READ` (`parallel_read_limit`, `max_tools_per_turn`) | Consecutive allowed pure reads (`read`, `ls`, `glob`, `grep`, `git_status`, `git_diff`) execute with bounded concurrency and call-order result commit; writes, bash/processes, MCP calls and approvals remain serialized barriers. Default off. |
| First-class MCP tools | `mcp_tools` / `ZHAND_MCP_TOOLS` | Configured MCP servers appear as `mcp__<server>__<tool>` schemas and run through the normal tool pipeline; revision-keyed cache with immediate config invalidation and request-fingerprint recording, bounded parallel discovery, schema/projection/result limits, disabled/failed/backoff reporting, and persistent-daemon sessions where configured. |
| Bounded multi-agent runtime | `agents_enabled` / `ZHAND_AGENTS` | Trusted definitions (`agent_definitions` settings), isolated workspaces/write leases, managed Git worktrees, inherited depth/tool/permission caps, hierarchical budgets, bounded mailboxes, cancellation cascade, sidecar recovery with explicit `ResumePolicy` (interrupted children never auto-run), identity-checked orphan process/worktree cleanup with audit, and evidence-preserving GC (unknown directories never deleted); bounded concurrent worker slots (`max_active`, provider/tool limits, reserved interactive capacity, root fairness); optional nested `spawn_agent` model tool with real-turn budget rollup. |
| Race engine | `race_enabled` / `ZHAND_RACE` | `zhand race start ...`, TUI `/race`, API v1; isolated Git worktrees or bounded non-Git copy-fallback workspaces (manifest/mode checks, symlink/special/oversize rejection), bounded concurrent racers/validation checks (`racer_concurrency`, `validation_concurrency`), objective checks, multi-judge agreement/tie policies/objective weighting (`POLICY_VERSION` v2), blind judge JSON/repair/abstain, journaled explicit `race apply ID --yes` with failure/crash recovery and rollback safeguards, evidence-preserving `race gc`; never auto-applies. |
| OS sandbox adapter | `sandbox_profile` (`legacy_compat`, `workspace_write`, `read_only`, `strict`, or object) | Linux Landlock filesystem rules + rlimits through `_sandbox_exec`, fail-closed; network-off denies TCP bind/connect (Landlock ABI>=4), all non-AF_UNIX `socket()` families (IPv4/IPv6 TCP/UDP/raw, packet, netlink, etc.) via seccomp, and `io_uring_setup`; AF_UNIX IPC and inherited descriptors are explicitly outside the claim. Object profiles configure a private per-invocation temp leaf under an absolute existing `temp` base (default base `/tmp`, never the shared directory), mandatory absolute existing `read_only_paths` (missing/invalid/overlap fails closed), opt-in unprivileged user/mount/ipc/uts(+net)/PID namespaces, and delegated cgroup v2 pids isolation (unavailable is reported honestly and fails closed). Process cleanup uses subreaper + `/proc` audit and reports daemonized descendants and cleanup uncertainty. Default remains explicitly unsandboxed `legacy_compat`; macOS Seatbelt is deferred. |
| HTTP API v1 + resumable SSE | `--api-v1` or `api_v1` / `ZHAND_API_V1` | Envelope `{ok,result|error}`; session CRUD/PATCH/search/pagination, messages with idempotency keys, paginated approvals/resolve/cancel, agents/race/workflows/RPC/audit routes, health/capabilities/sandbox. Durable bounded SSE journal (`$FREEHAND_HOME/web/events.jsonl`; `web_sse_retention`/`web_sse_journal_bytes`) resumes across restarts with cursor/resync. Bounded body/header limits, local v1 rate limiting (`api_rate_limit`), and structured bounded audit JSONL (`$FREEHAND_HOME/web/audit.jsonl`, `GET /api/v1/audit`) exclude tokens/headers/bodies/query. |
| A2A adapter | `--a2a` or `a2a_enabled` / `ZHAND_A2A` | Agent Card at `/.well-known/agent-card.json`; JSON-RPC `/a2a`: `message/send`, incremental `message/stream` (live status/artifact events), `tasks/get`, `tasks/cancel`, SSE `tasks/subscribe`/`tasks/resubscribe`; push notifications explicitly unsupported. Strict text + bounded file parts (`file://` confined to workspace, inline base64, MIME/size/part limits) and workspace-confined output file artifacts. Optional multi-tenant bearer mapping (`a2a_tenants` / `ZHAND_A2A_TENANTS`) with owner isolation and per-tenant task/concurrency/request/rate/file quotas; local web token remains the `local` tenant. |
| Zig SDK / stdio JSON-RPC / C ABI | `sdk` / `_jsonrpc` command; Zig module `zhand` | `src/sdk.zig`; concurrent bounded stdio request handling with backpressure, `notifications/cancelled`/`$/cancelRequest`, graceful shutdown drain/cancel; optional C static/shared libraries and header installed under `zig-out/lib/libzhand.{a,so}` / `zig-out/include/zhand.h`. |
| Workflows + signed webhooks | `workflows_enabled` / `ZHAND_WORKFLOWS`; `--webhooks` or `webhooks_enabled` / `ZHAND_WEBHOOKS` | Versioned trusted JSON workflows (agent, parallel, branch, retry, caps, journal, resume); generic team webhook adapter with HMAC-SHA256, timestamp window, replay protection, and rate limiting (`webhook_secret` / `ZHAND_WEBHOOK_SECRET`). |

See `docs/PARITY.md` for evidence and exact limitations.

## Deliberately not implemented / deferred

These items are proposed or deferred in the plan and are **not** claimed as parity:

- Per-domain network allow rules and approval integration for `webfetch`/`websearch` remain pending (T-304); the typed tools enforce URL/SSRF, size, type and time bounds in-process, while unsandboxed `bash` still has user-equivalent network access.
- macOS Seatbelt sandbox adapter is deferred; Linux Landlock/seccomp is the implemented adapter and required sandboxed
  profiles fail closed elsewhere.
- Unbounded/cross-process parallel model scheduling is not implemented. In-process agent, race, validation and SDK
  stdio execution is bounded by scheduler limits; opt-in `parallel_read` parallelizes only pure read-only typed tools
  while writes, bash/processes, MCP calls and approvals remain serialized barriers. The workflow runner stays sequential.
- Vendor-specific team/chat adapters are deferred; the generic signed webhook adapter and workflow engine are provided.
- Full-screen TUI canvas/widget parity with the reference `src/tui`: the Phase 10D inline editor, reference keyboard shortcuts and
  app key handling (multiline editing, word/line motions, filterable Ctrl-R history, boxed input, `?` help, Alt-P,
  Ctrl-O/G/L/Z, Esc clear/rewind, double Ctrl-C, `!`/`!!` shell), CJK cell layout, bracketed paste with large-paste
  placeholders, Markdown/tool
  rendering, left-gutter transcript framing and composer spacing, pickers (including filterable `/model`/Alt-P search and typed custom models), image attachments (including Ctrl-V clipboard images while idle or during a turn), `/copy` replies/code/images, snapshot/rewind/branch/auth commands, `/context`, `/export`, `/rename`, `/usage`, `/theme`, `/mcp`, `/skills`, `/fork`, `/race` review, `@` file/folder
  completion, and the full-screen in-place live region (persistent boxed input/status bar plus the pending reply
  preview above the input during turns, including a live raw-mode composer and queued-message delivery/up-take at
  model-step boundaries) are implemented; other pickers and some lesser original visual panels remain simpler.
- Workbench advanced panels now include real Git worktree/PR/merge-back helpers, trash/workspace cleanup, connection
  profile editing and model discovery, model icon lookup/SVG serving, bounded PDF/CSV previews, project/session search,
  rewind previews and orchestrated suggestion worker slots. Shell sharing/host-terminal integration and a few lesser
  original visual panels/keybindings remain reduced.
- Codex/Claude-Code log stats and FreeHand legacy fixtures are covered by golden tests; formats introduced after the
  reference are not claimed.
- Snapshot overlap ambiguity checks across sessions and the legacy per-session `snapshots.git` migration details are
  simplified; the shared store, checkpoints, diffs, undo/restore, and rewind paths are implemented and tested.
- macOS WKWebView and Android wrapper build scripts are not included or rebuilt here.
- Windows is not supported.

## Layout

```
build.zig, .zig-version
src/main.zig, src/lib.zig         entry point and module root
src/core.zig, env.zig, json.zig   time/ids/random/cancel, environment, JSON + Python-compatible formatting
src/fsutil.zig, config.zig       atomic files/locks, config schema/defaults
src/providers.zig, providers/    provider contract + named provider preset registry, HTTP transport, SSE, Responses/Anthropic/Chat/convert
src/agent.zig, transcript.zig    agent loop, bash tool, recovery, compaction integration, transcript edits
src/compaction.zig, pricing.zig  rolling summaries, model rates/costs
src/session.zig, settings.zig    session layout/context/fork, settings/trust/gateway/new_config
src/auth.zig, models.zig         credential store/OAuth/refresh, model catalog cache/sync
src/mcp.zig                      MCP client/CLI, health/backoff, bounds, persistent daemon
src/trace.zig, tracecmd.zig      call trace writer/reader/verify/CLI
src/export.zig, markdown.zig     timeline export Markdown/HTML, renderer
src/stats.zig, skills.zig        stats aggregation, skills discovery/invocation/templating
src/connections.zig              service presets and connection profiles
src/hooks.zig, shellenv.zig      lifecycle hooks, subprocess env policy
src/process.zig                  polling wait/timeout/process-group cleanup
src/cli.zig, commands.zig, tui.zig, tui_input.zig, tui_render.zig, runargs.zig, suggestions.zig, cliargs.zig
src/features.zig, scheduler.zig, permissions.zig, tools.zig, network.zig, sandbox.zig, gitutil.zig, agents.zig, race.zig, workflow.zig, sdk.zig, a2a.zig, adapters.zig, cmd_ext.zig, c_api.zig
src/web.zig, web_journal.zig, workbench.zig, terminals.zig, snapshots.zig, web_assets.zig, src/web/*
include/zhand.h                optional C ABI header
tests/integration.zig, tests/conformance.zig, tests/web.zig, tests/extensions.zig
tests/golden.zig, tests/fuzz_smoke.zig, tests/crash_recovery.zig, tests/differential.zig
src/tests.zig                    unit tests (compiled only in test builds)
docs/ARCHITECTURE.md, docs/PARITY.md
```

## Notes on security and compatibility

- Under the default `legacy_compat` profile `bash` runs with the user's full permissions. The trust flag only controls
  whether project instructions and project skills enter the prompt; it is not a sandbox and is never presented as one.
  Opt-in `sandbox_profile` values (`workspace_write`, `read_only`, `strict`, or an object with `temp`,
  `read_only_paths`, `namespaces`, `pid_namespace`, `cgroup`) use Linux Landlock/seccomp and fail closed if the adapter,
  helper, configured roots, or requested isolation are unavailable; other platforms are not claimed as sandboxed.
  Writable commands get only a private per-invocation temp leaf (not shared `/tmp`); configured read-only roots must exist
  and cannot silently overlap a writable root. `network_off` allows AF_UNIX local IPC and does not revoke inherited
  descriptors, so those remain documented residual scope gaps. Unprivileged namespaces and delegated cgroup v2 pids
  isolation are opt-in and verified; unavailable capabilities are reported honestly rather than claimed. Timeout/cancel
  still sends SIGKILL to the process group, while subreaper + `/proc` auditing additionally kills/reaps daemonized
  descendants and reports `descendants seen/killed/daemonized` and `uncertain=yes/no` when cleanup cannot be verified.
- The shell environment policy is a convenience for keeping secrets out of command output, not a security boundary.
- Opt-in `webfetch`/`websearch` (`network_tools`) are typed in-process clients: `webfetch` refuses non-HTTP(S) schemes, embedded credentials, localhost/numeric IPv4 alternates, and every non-public resolved address (loopback, private, CGNAT, link-local/metadata, multicast, documentation/reserved, IPv4-mapped/NAT64/6to4/Teredo IPv6), connects only to the validated resolved address, and revalidates redirect targets; responses are bounded in headers, decoded/compressed bytes and time, content-type checked, sanitized, and marked untrusted. `websearch` credentials come from the auth store or environment (never model arguments), are sent only in provider headers to the configured endpoint, redirects are never followed, results are bounded and marked untrusted, and returned errors/results are scrubbed of the key. Configured `websearch_endpoint` values are trusted configuration, so self-hosted loopback endpoints are allowed for `websearch` only; unsandboxed `bash` network access is not confined.
- The permission engine defaults to legacy `allow` behavior unless trusted `permissions` rules are configured. Rules
  live only in `$FREEHAND_HOME/config.json` (global) and session `config.json` (session), with optional named-agent
  layers; model messages, tool results, MCP descriptors, and approval replies cannot edit policy. Malformed configured
  policies fail closed. Approval records bind the normalized call, session, and agent and expire after
  `approval_timeout_s`; they are never reusable across tools or sessions. Diagnostic endpoints expose policy/profile
  metadata and masked key state only, never credential values. MCP descriptors are untrusted bounded input: names are
  sanitized, schemas/descriptions/results/media are capped, external refs and unsupported schemas are rejected, and
  transport errors redact URL credentials/query data. Failed/disabled MCP servers are reported and backed off without
  blocking healthy tools unless a tool call requires that server, in which case typed server/tool errors surface.
- `$FREEHAND_HOME` files follow the FreeHand v1 layout and Python-compatible JSON formatting so sessions remain readable
  by FreeHand/zhand. Append-only journals start a new line after a truncated crash tail, damaged
  `transcript.json`/`meta.json`/`agents.json` files are copied beside themselves as `.corrupt` evidence before any
  healthy replacement, and interrupted multi-agent/workflow/race work is never auto-executed or auto-applied.
- The web server binds 127.0.0.1 only and requires the per-process token (cookie or bearer) plus matching Host/Origin and
  JSON Content-Type for changing requests. API v1, A2A, and webhooks are additional opt-in flags; when off their routes
  return 404 and are not advertised. A2A may additionally accept configured tenant bearer tokens, but those never grant
  API v1 or legacy web access. The SSE journal and structured audit log live under a 0700 `$FREEHAND_HOME/web` directory
  with 0600 files; they record event payloads/request metadata only (no auth headers, tokens, query strings, request
  bodies, or credential values), are bounded by event/byte limits, and audit/tenant rate-limit checks fail closed.
  Request heads are capped at 32 KiB and bodies by `web_body_max_bytes` (default 8 MiB); duplicate Content-Length and
  chunked encoding are rejected.

## License

MIT, see `LICENSE`. Portions are derived from FreeHand, © Microsoft Corporation, under the MIT License kept in `LICENSE-FreeHand`.
