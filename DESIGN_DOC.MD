# zhand Zig Redesign — Technical Design Document

| Field | Value |
|---|---|
| Status | Architectural redesign; no Zig application code implemented |
| Design date | 2026-12-18 |
| Reference implementation | the reference tree at commit `c157660` (TokenCode v0.1.0, Rust port of FreeHand) |
| Selected compiler | Zig 0.16.0 (`/home/rijo/.zvm/0.16.0/zig`) |
| Companion document | [`IMPLEMENTATION_PLAN.MD`](IMPLEMENTATION_PLAN.MD) |
| Scope | Design for a native Zig implementation named `zhand`, preserving real TokenCode behavior and explicitly separating proposed capabilities |

> **Evidence rule used in this document.** Everything in the “existing” sections was verified from the reference `src`, the reference `tests`, the reference `web`, and the existing suite (184 tests passed with build output outside the reference tree). Multi-agent orchestration, `/race`, A2A, workflows, SDKs, a general permission engine, and typed built-in tools other than `bash` do **not** exist in this reference revision. They are designed below as **proposed extensions** and are never presented as parity requirements.

---

## 1. Executive summary

zhand preserves the deliberately small TokenCode terminal coding agent. Its defining idea is stronger and simpler than a conventional tool-rich assistant: the model receives one editable transcript, one tool (`bash`), and one loop. The model decides what to put in its context, edits that context itself, runs shell commands, and stops by replying without a tool call. Around that loop the current Rust implementation adds production concerns: three model APIs, retries and protocol repairs, compaction, token/cost accounting, persistent resumable sessions, OAuth and saved API keys, MCP/skills/commands, hooks, security-sensitive local web UI, Git-backed snapshots and worktrees, integrated PTYs, and a terminal UI.

The Zig redesign keeps that identity. It does **not** translate the Rust module graph line for line. It changes four foundations:

1. **A typed, canonical agent domain instead of `serde_json::Value` everywhere.** Conversation items, content blocks, tool calls, events, budgets, and errors become explicit types. Provider-specific wire data is retained losslessly in typed extensions so that the existing transcript format and vendor quirks are not lost.
2. **Explicit memory ownership with short-lived arenas and immutable shared snapshots.** The model request, tool call, and turn each get an arena; durable conversation state is owned by the session and transferred across threads as immutable reference-counted snapshots. No object retains a pointer into a transient arena.
3. **A bounded effect scheduler on Zig 0.16 `std.Io`, not one thread per agent or turn.** Agents are logical state machines. Potentially blocking work (model requests, tool processes, Git) is dispatched as bounded effects with deadlines and a cancellation tree. This directly enables the proposed multi-agent and race capabilities without thousands of OS threads.
4. **Security enforced at the runtime boundary, with compatibility profiles.** The original trust flag only controls whether project instructions and skills enter the prompt; `bash` still runs with the user’s full permissions. The redesign introduces capability-based paths, tool authorization, approvals, process-group cleanup, secret handling, and optional OS sandbox adapters. It also labels the old unrestricted behavior as a compatibility profile rather than pretending it is isolation.

The Zig architecture is layered around ports that matter: model providers, tool executors, process execution, version control, persistence, and event sinks. The agent engine knows none of the terminal UI, HTTP, SSE syntax, Git CLI, or provider JSON. The UI and servers are adapters over the same event stream and command API.

**Primary preservation target:** the existing single-agent product surface — interactive session, `-p` headless mode, `--json` event stream, resume/continue/fork, three providers, FreeHand-compatible session files, transcript editing/recovery, compaction, auth/account commands, MCP/skills/commands/hooks, exports/traces/stats, inline TUI, local web server and workbench, snapshots, Git flow, and terminals.

**Primary proposed target:** composable typed tools, enforced permissions, a bounded multi-agent runtime, a Git-worktree race engine with objective validation and LLM judging, first-class MCP tools, resumable streaming APIs, an A2A endpoint, an embedded SDK/JSON-RPC interface, and workflow composition. These are roadmap items, not claims about the reference tree.

---

## 2. Goals and non-goals

### 2.1 Goals

1. **Retain zhand’s minimal loop and model-controlled context.** The runtime still sends a transcript, executes tool calls in order, appends results, and stops on a final reply. Editing the transcript remains a supported control mechanism, not an accident.
2. **Preserve observable single-agent behavior where it is intentional.** CLI names, defaults, stop statuses, recovery behavior, provider protocol details, session layout, and event meanings are captured by conformance tests before refactoring.
3. **Separate policy from mechanism.** The engine decides *what* happens; providers encode protocols; tools execute capabilities; permissions authorize; UIs render; persistence stores.
4. **Make memory and lifetimes explicit.** Every allocation has an owner, an arena scope, or a reference count. Outputs too large for context are files, not retained byte slices.
5. **Make concurrency bounded and cancellable.** A configured number of workers/effects can run; every task has a budget, deadline, and parent cancellation token. Cancellation reaches HTTP reads, child process groups, and waiting agents.
6. **Make every subsystem testable without credentials.** Provider protocol tests use recorded/scripted SSE; process tests use real child processes in temporary directories; time and cancellation can be driven deterministically.
7. **Treat security boundaries as architecture.** Path capabilities, tool permissions, process containment, credential storage, and local HTTP authorization are runtime components with tests, not prompt wording.
8. **Provide a real foundation for multiple agents and race execution.** Isolation is explicit (conversation, workspace, budget, event stream), not a naming convention.
9. **Stay lean.** Prefer Zig 0.16 standard library, a small number of well-justified optional components, and runtime system tools (`git`, shell) where the product already depends on them.

### 2.2 Non-goals

- **Not a mechanical Rust-to-Zig translation.** Rust traits, `Arc<Mutex<...>>` graphs, `serde_json::Value` dynamic dispatch, and blocking thread-per-connection patterns are not goals.
- **Not a general workflow/BPM platform.** Workflows are introduced only as bounded orchestration over agents/tools after the runtime is stable.
- **Not a sandbox product by itself.** The runtime can invoke OS sandbox adapters where available, but an unsandboxed `bash` tool is documented as user-equivalent code execution.
- **No plugin ABI in the first parity release.** Tools and providers compile into the binary. MCP is the external extension mechanism.
- **No database, daemon, or cloud dependency for core use.** JSON/JSONL files and local locks remain the source of truth; an index may be rebuildable cache.
- **No claim that proposed race/A2A/team features existed before.** They are scheduled after single-agent parity.
- **No full-screen TUI rewrite as a prerequisite.** Preserve inline terminal scrollback behavior first; richer views are optional.
- **No cross-platform promise at parity.** The original is Unix-oriented. Linux and macOS are the first-class targets; Windows is an explicit later port with reduced initial features.

### 2.3 Compatibility posture

zhand’s compatibility with FreeHand is part of its identity: both programs read the same `$FREEHAND_HOME`, session directories, config, auth store, hooks, skills, MCP settings, trace directory, and web workbench state. The Zig design therefore uses **two representations**:

- an internal typed model used by every core subsystem; and
- a versioned persistence/transport layer that reads and writes the FreeHand-compatible v1 files byte-for-byte where the existing tests or external tools depend on it.

New scheduler, scheduler audit, multi-agent, and race metadata live in sidecar files under a session (for example `.state/v2/` or an append-only event log) that older readers ignore. A feature that changes shared files opts into a new schema only when every participant can tolerate it. This is detailed in §21.

---

## 3. Original architecture analysis

### 3.1 Repository shape

The reference tree is a single Rust binary crate (`Cargo.toml`, `src/main.rs`) with no library target. Modules are declared in `main.rs`; interfaces are Rust `pub` items inside the crate, not a stable SDK. `build.rs` embeds `web/*` into the binary. The product has four major planes:

1. **Agent/runtime plane:** `agent/`, `providers/`, `compaction.rs`, `calltrace.rs`, `hooks.rs`, `shellenv.rs`, `pricing.rs`, `cancel.rs`, `progress.rs`.
2. **Persistence/account plane:** `home.rs`, `session.rs`, `settings.rs`, `config.rs`, `auth.rs`, `account.rs`, `models.rs`, `connections.rs`, `export.rs`, `stats.rs`, `suggestions.rs`.
3. **Interface plane:** CLI (`cli/`, `main.rs`), inline TUI (`tui/`), web server/controller (`server.rs`, `control.rs`, `turn.rs`, `webui.rs`), embedded browser page (`web/`).
4. **Workspace/web tooling plane:** `workbench.rs`, `snapshots.rs`, `gitflow.rs`, `terminals.rs`, `daemon.rs`, `mcp.rs`, `skills.rs`, `usercommands.rs`, `modelicons.rs`.

`desktop/macos/main.swift` is a WKWebView shell around the local server; `mobile/android/build.sh` packages the Rust binary as a JNI-library-shaped native file for an Android web wrapper. Neither changes the core runtime.

### 3.2 Entry and command paths

`main.rs` dispatches to `cli::main`:

- No subcommand: interactive TUI, optionally started with a first message.
- `-p/--print TASK`: one headless run. `--json` emits NDJSON events; `-p -` reads stdin.
- `-c/--continue`, `--resume [ID]`, `--fork`: select/copy a session.
- Profile flags: `--model`, `--effort`, `--provider`, `--api-base`, `--api-key-env`.
- Subcommands: `login`, `logout`, `status`, `models`, `sessions`, `trace`, `stats`, `mcp`, `skills`, `web`, `runtime`.
- Hidden process roles: `_turn` (one web turn in its own process) and `_oneshot` (title/next-message prediction).

A settings parse error stops ordinary startup before anything can overwrite the user’s config.

### 3.3 Agent runtime

`Agent` (`src/agent/mod.rs`) is the center of the system. One value owns:

- session paths, config, system prompt, transcript items, notes/inbox, counters/meta;
- the `Wire` observer/trace adapter;
- compaction request state and cache-breakpoint request history;
- hooks, provider kind, login hint, and logging destination.

There is no typed conversation object. `items: Vec<serde_json::Value>` is simultaneously the persisted transcript, the compaction input, the provider request input, and the object the model edits through `bash`. Each provider has its own native item shape (Responses items, Anthropic messages/blocks, Chat messages/tool calls), and `ProviderKind` switches helper behavior.

The main loop (`run_turn`) is:

1. Enforce `max_turns` and `max_cost_usd`; check cancellation.
2. Reload an edited `transcript.json`; attach queued harness notes and mid-turn inbox messages.
3. Increment the turn; maybe compact by threshold; maybe add a progress reminder.
4. Call the model with retry/recovery. Account usage and cost.
5. Handle safety refusal; digest the response into provider-native items plus tool calls and text.
6. If the reply is empty with no calls, retry up to three times; if incomplete, append a note.
7. For each tool call in order: validate arguments; for `bash`, run it; append its result. Unknown tools return text saying so.
8. Re-read a transcript edited mid-turn; flush notes/status line; persist transcript/meta.
9. Stop on a reply with no calls, a max/refusal/context/usage/cost condition, or cancellation.

The loop is synchronous. Cancellation is a process-global `AtomicBool` plus SIGINT interrupting blocking reads; on-stage `run_turn` returns `Stop`. Interactive cancellation preserves partial streamed assistant text in a provider-specific item.

### 3.4 The `bash` tool and context editing

`bash` is the only model-visible tool. Its schema requires `command` and a human-readable `description`, with optional `timeout_s`. It writes combined stdout+stderr to `log/outputs/tNNN_cK.txt`, executes `bash -lc` in configured `workdir` with a filtered environment and its own process group, polls for timeout/cancellation, and kills the group. The full output is read (up to a 4 MB heads-and-tail window); the model receives a middle-truncated view (`tool_output_max_chars`) plus an exit/timeout footer.

A special design feature is that `prompt.md` tells the model it may edit `transcript.json` directly. The runtime hashes the file; before calls, after calls, and between turns it compares hashes and adopts externally edited items, keeping items appended since the last save as a tail. It journals/estimates the edit, and on an HTTP 400 may restore `transcript.last_good.json`. Images can be added by editing transcript parts. This makes filesystem text editing a first-class context API.

Other “tools” do not go through tool dispatch:

- MCP servers are controlled by `zhand mcp ...`; the model is told how to call that CLI via `bash`.
- Skills, `AGENTS.md`, user instructions, and user-defined slash commands are prompt/context text.
- Hooks run around `bash`, session start, and interactive post-turn.

### 3.5 Provider and transport layer

`providers/mod.rs` defines `ProviderKind::{Responses, Anthropic, Chat}`, `Request`, `Exchange`, `SendError`, `Digest`, and `ToolCall`. Providers are synchronous functions over HTTP+SSE:

- **Responses:** `POST {base}/responses`; transcript is `input`; Responses-specific reasoning, cache, session-id, store/include behavior; SSE output-item events assembled into a response.
- **Anthropic:** direct `POST /v1/messages?beta=true` with SSE accumulation resembling the official SDK; model-dependent adaptive thinking/mid-conversation system messages; cache-control breakpoints derived from previous request ends; tool-input JSON fragments accumulated; stop reasons normalized.
- **OpenAI-compatible Chat:** `POST /api_base/chat/completions`; converts generic parts into Chat messages; vendor-specific reasoning/effort/tool-call fields; streaming or single JSON; special Mistral IDs, OpenRouter caching/session header, Gemini thought-signature passthrough.

The adapter translates provider events into a shared pseudo-Responses event vocabulary for the observer (`response.output_text.delta`, etc.). HTTP is `ureq` with native TLS; SSE is a small line parser; `retry_after` supports seconds and HTTP dates. All providers are blocking whole-call functions; the UI gets callbacks during the call.

### 3.6 Error recovery, retries, and accounting

There are three retry scopes: request (HTTP 5xx and pre-response network failures), stream (status/stream/idle-interruption failures), and connection (lost network, optionally indefinitely with capped exponential delay). Error strings and narrow regex/string recognizers distinguish retryable codes, context overflow, invalid images, reasoning rejection, unpaired calls, effort rejection, usage limits, and refusals. A separate recovery path repairs the transcript for a 400 or an exhausted call: compact on overflow, revert a rejected edited transcript, pair unanswered calls, strip images, strip reasoning, or return a stop/error outcome.

Usage normalization maps provider counts into Responses-shaped input/cached/cache-write/output/reasoning tokens. Cost comes from a built-in table, `models.json`, or session overrides; if unknown, provider-reported cost is used or `cost_known=false`. A content-addressed call trace outside the session records request bodies, hashes, responses, summaries, edits, and notes.

### 3.7 Persistence and context management

Session directories (`$FREEHAND_HOME/sessions/<timestamp>-<hex>/`) contain:

- `prompt.md`, `config.json`, `session.json`, `transcript.json`, optional `task.md`, `messages.json`, `snapshots.json`;
- `log/journal.jsonl`, `log/harness.log`, `log/outputs/`, `log/result.md`;
- `.state/meta.json`, `.state/transcript.last_good.json`, `.state/session.lock`, `.state/last_error.txt`, optional workbench metadata;
- trace records beside sessions in `$FREEHAND_HOME/trace/<id>/`.

File writes usually use `write_json` (predictable indented JSON plus newline, temporary file then rename), settings use unique temp files and 0600 for auth, and session execution uses advisory `flock`. Some paths (for example title writes and worker config writes) use direct writes, so the guarantee is not uniform.

Compaction is explicit and optional. It estimates tokens from text length (four characters/token; images fixed/filtered), anchors estimates to the last real usage and a request fingerprint, splits history at valid turn boundaries without separating tool calls/results, summarizes in one or two model calls, archives original items, then replaces old items with a summary plus recent kept items. It refuses to use a summary that is empty, refused, contains calls, or does not reduce the estimate.

### 3.8 Interfaces

- **Headless:** final answer on stdout, activity on stderr, NDJSON schema for `--json`, hook attachment, session creation/reuse and fork.
- **TUI:** custom termios/ANSI code; agent runs on a dedicated thread and communicates over channels; a shared inbox accepts mid-turn messages; rendering is inline into terminal scrollback with a bottom live area; slash commands, `@` files, history, Markdown, CJK cell width, retries/tool cards/context edits, choices, trust prompt, and interrupt handling are implemented.
- **Web:** custom blocking HTTP server on 127.0.0.1 with a per-process bearer token/cookie and Host/Origin/Content-Type checks; SSE event streams; controllers hold session state; each turn spawns `_turn` in a separate process for lock/cancel isolation; workbench APIs cover files, Git, terminals, scripts, trash, workspaces, usage, skills, connections, health, and shared UI state.
- **Local workbench:** Git-backed snapshots outside the project repository for undo/revert/rewind/branch; PTY terminals with scrollback and resize; worktree create/merge; Git status/diff/commit/push/PR helpers.
- **Auth/catalog:** OAuth PKCE with loopback callback for ChatGPT subscriptions, token refresh/revoke, saved API-key variables, profile/connection switching, provider model listing and models.dev catalog sync.

### 3.9 Concurrency model

The Rust implementation uses OS threads and process boundaries freely:

- TUI: one agent thread plus UI thread; shared mutex-protected inbox; cancellation flag/SIGINT.
- Web: listener accepts connections and spawns a thread per connection; each controller has a watcher thread; each active turn spawns a child process and reader threads; each tailed command output gets a thread; shell commands get a control slot.
- MCP persistent daemon: one Unix socket daemon per server.
- No global pool, fairness, per-agent budget, or structured task tree exists.

### 3.10 Test and quality baseline

The reference ships 136 unit tests and 48 integration tests across auth, MCP CLI, sessions/goldens, TUI/PTY, and web. Support code provides temporary homes, fake HTTP/auth/model servers, a pseudo-terminal and VT screen model, and golden FreeHand-compatible outputs. Python differential scripts compare against an external FreeHand installation and are not self-contained. The suite passes (`cargo test --locked`, 184 tests) and is the behavioral oracle for the Zig parity work.

---

## 4. Existing feature inventory

Classification used below:

- **Core** — required for zhand’s basic identity.
- **Supporting** — needed for a usable, compatible product but not the central loop.
- **Advanced** — substantial existing capabilities beyond a minimal agent.
- **Experimental/partial** — implemented but limited/unfinished.
- **Absent / planned only** — documented intent or task-requested capability not implemented in this revision.

For every row: **Preserve?** means the Zig redesign must retain the behavior (possibly behind a compatibility layer), unless later phases deliberately version it.

### 4.1 Core runtime and model integration

| Feature | What it actually does | Where | Key dependencies | Public/runtime interface | Limitations | Preserve? |
|---|---|---|---|---|---|---|
| Single agent loop | Alternates model call and sequential tool execution until final reply/stop | `src/agent/mod.rs` (`run_turn`, `recover`) | providers, config, cancel, compaction | `Agent::run`, `submit`, `run_turn`; `-p`, TUI, web | One global loop shape; agent is a god object | Yes |
| Only built-in tool: `bash` | Runs `bash -lc`, process group, timeout, env filter, output file | `agent::tool_bash`, `agent/transcript.rs::tool_specs` | libc process group, shell, hooks, shellenv | Tool schema `command`, `description`, optional `timeout_s` | Arbitrary user code; single tool; output truncated in context | Yes |
| Native-format transcript | Stores and sends provider-native JSON items; model edits it as context | `agent/mod.rs`, `providers/*` | JSON, transcript file | `transcript.json = {"items":[...]}` | Provider-coupled, dynamic, edit errors only found by API | Yes, through codec |
| Transcript edit adoption | Detects SHA change, adopts edited prefix, keeps appended tail, journals; reverts last-good on 400 | `load_transcript_if_edited`, `recover` | home hashing/writes, trace, estimates | Bash editing of `transcript.json` | SHA/read/write race window; JSON shape checks only | Yes |
| Stop conditions | max turns, max cost, context full, refusal, usage limit, empty-response limit, incomplete handling, cancellation | `run_turn`, `max_cost_reached`, `handle_refusal` | config/meta, failures | Outcome status/summary | String status vocabulary, embedded in loop | Yes |
| Multi-layer retries | Request/stream/connection retries, backoff, Retry-After, budget, auth refresh retry | `call_model`, `send_request`, `backoff` | failures recognizers, config | Observer `retry`; journal/model trace | String/regex recognition; complexity spread across Agent/provider | Yes, typed policy |
| Protocol repairs | Compaction on overflow, 400 transcript revert, pair missing calls, strip images/reasoning | `Agent::recover`, provider helpers | compaction, history, provider | Journal and stream events | Repair heuristics; provider methods pervasive | Yes |
| Streaming normalization | Providers relay text/reasoning deltas and terminal events under shared event names | `providers/*`, `Wire` | SSE parser, HTTP | Observer callback (`stream`) | Callback inside blocking call; pseudo-event vocabulary | Yes, typed events |
| Token usage and cost | Aggregates counts/cost; estimates context between real usage; prices built-in/catalog | `account`, `pricing.rs`, `settings::context_window` | meta, pricing/models cache | `.state/meta.json`; status/usage | Estimates approximate; cost depends on catalog accuracy | Yes |
| Prompt/progress/status notes | System prompt with replacements; progress reminders; per-turn status line and harness notes | `load_prompt`, `progress.rs`, `flush_notes` | provider note placement | `prompt.md`, `progress_updates`, `status_line` | Provider-specific note injection leaks into core | Yes |
| Compaction | Summarizes old context under token budgets, archives original, keeps recent turns | `compaction.rs`, `Agent::compact_context/summarize` | provider summarization call, estimates, config | `compaction` config; stream/journal events | Extra model calls; heuristic budget; cache/fingerprint coupling | Yes |

### 4.2 Providers and transport

All rows here are **Core** because model integration is required for the product; their classification is repeated in the table for uniform scanning.

| Feature | Class | What it actually does / runtime behavior | Where | Key dependencies | Public/runtime interface | Limitations | Preserve? |
|---|---|---|---|---|---|---|---|
| OpenAI Responses adapter | Core | Builds Responses requests, streams/assembles outputs, digests native items/calls/usage | `providers/responses.rs` | config, HTTP transport, SSE, deployment/account mapping, trace | `ProviderKind::Responses`; `body`, `send`, `read_stream`, `digest`; observer stream events | store=false + encrypted reasoning; output ids stripped on send; session affinity config; no WebSocket mode | Yes |
| Anthropic Messages adapter | Core | Direct Messages HTTP request; accumulates message/content stream into native blocks | `providers/anthropic.rs` | config, HTTP, SSE, model-name gates, cache history | `ProviderKind::Anthropic`; `params`, `send`, stream snapshot, `digest` | Adaptive-thinking model gates, 4 cache breakpoints, max tokens cap, missing stop reason = interruption | Yes |
| OpenAI-compatible Chat adapter | Core | Projects messages/tools, applies host/model quirks, streams or reads JSON, merges tool-call deltas | `providers/chat.rs` | config, HTTP, SSE, model/host classifier, deployment mapping | `ProviderKind::Chat`; `body`, `send`, `read_stream`, `digest` | Vendor fields/tool reasoning policy/Mistral IDs/OpenRouter cache/stream_options fallback are complex and model-host-dependent | Yes |
| SSE parser | Core | Reads `(event,data)` from a line stream, joins multi-line data, flushes EOF | `providers/sse.rs` | buffered reader, transport read errors | Internal `sse::for_each(reader, callback)`; no public stability guarantee | Only event/data fields; comments ignored; no frame-size limit in original | Yes |
| HTTP transport | Core | Blocking POST, TLS/native certs, proxy env, Retry-After parsing, cancellation-aware body read | `providers/http.rs` | `ureq`, native certs, libc/network | `http::post/read_all/Response/NetError` used by providers/MCP/auth | Read timeout is idle timeout; no streaming request; localhost-refused special case; Unix-centric cancellation | Replace mechanism, preserve semantics |
| Failure classification and messages | Core | Derives error code/retry classifications and user-facing remediation text from status/body/stream data | `agent/failures.rs`, provider helpers | JSON parsing, regex-lite, config/provider kind, auth text | `ModelError`, `SendError`, recognizer functions, `failure_text` | Many heuristic string/regex recognizers; provider-specific; mixes text with control | Yes as typed classifier + formatter |
| Auth-aware credential selection | Core | Chooses ChatGPT token/session override/env/saved key; refreshes before expiry or after 401 | `auth.rs`, `Agent::credentials`, `plan_signs` | auth Store, config, env, auth HTTP endpoints | `api_key`, `session_key`, `Store::access_token`, agent credential plan | ChatGPT token restricted to default Responses host; refresh failure taxonomy; OAuth full support elsewhere | Yes |
| Request call trace | Supporting | Content-addressed request/response/edit/cache-point records and replay/verify reader | `calltrace.rs`, `tracecmd.rs` | home writes/SHA-256, session item list, pyjson | Writer `Trace::{request,response,note,edit}`; Reader `open/body/check`; `trace` CLI | Must mirror provider bodies; stored outside session; verification relies on recorded hashes | Yes |

### 4.3 Persistence, context, extensions

| Feature | Class | What it actually does / runtime behavior | Where | Key dependencies | Public/runtime interface | Limitations | Preserve? |
|---|---|---|---|---|---|---|---|
| Session layout/discovery/fork | Core | Creates session dir/files, finds by cwd/prefix, lists metadata, copies conversation/log/config for fork | `session.rs`, `sessions.rs` | home paths, filesystem, JSON, local time/random, Agent::open | `create`, `info`, `all_sessions`, `for_cwd`, `find`, `set_title`, `fork`; `sessions` CLI | Prefix lacks disambiguation outside find; timestamp IDs; some direct writes; cwd string matching | Yes, stronger concurrency |
| State/meta and crash recovery | Core | Persists counters/status/hashes/IDs; reloads last-good state; marks crashes; repairs unanswered calls | `Agent::load_state/save_meta/crashed`, `home.rs` | JSON files, hashes, provider call pairing | `.state/meta.json`, `transcript.last_good.json`, `last_error.txt`; `load_state`, `crashed`, `repair_tool_pairs` | Informal JSON schema; direct/partial write windows; restart semantics only | Yes |
| Session lock | Core | Nonblocking exclusive advisory lock held around a running turn | `Agent::session_lock`, `home::FileLock` | `flock`, file creation, libc | `.state/session.lock`; `FileLock::acquire(wait=false)` | Unix-only; some writes occur outside lock | Yes, lease + revisions |
| Settings/config | Supporting | Global defaults copied into session config; preserves unknown keys; validates compaction; profiles/gateway routing | `config.rs`, `settings.rs`, `connections.rs` | JSON files, locks, provider kind/context tables | Global `$FREEHAND_HOME/config.json`; `Config` getters/setters/text/flag/number; settings load/save/lock; `new_config` | Python-truthiness emulation; complex merge/model overrides; gateway route is model-string based | Yes |
| Context block | Core | Builds first-message environment + instructions + skills + MCP note; trust controls project inclusion | `session.rs::context_block`, `skills.rs`, `mcp.rs` | cwd/git root, home files, skills, settings trust, MCP config | `context_block(cwd, project) -> String`; `environment`, `project_files` | 40k truncation per file; prompt-only trust; no sandbox | Yes |
| Skills | Supporting | Scans personal/project `SKILL.md` dirs, parses minimal front matter, emits descriptions/paths | `skills.rs` | filesystem dirs, trust, small front-matter parser | `skills(cwd, project)`, `block`, `skills` CLI | Not callable as tool; model reads via bash; project only when trusted; limited YAML | Yes |
| User commands | Supporting | Loads Markdown/skill/program slash commands; expands command text/arguments for TUI | `usercommands.rs` | skills, trusted project dirs, TUI command menu | `available`, `expand`; slash expansion in TUI | TUI only; not model tools or standalone execution | Yes |
| Hooks | Supporting | Runs configured global shell hooks on lifecycle events; pre-bash can block | `hooks.rs` | settings, subprocess spawn, JSON, time | `configured`, `run_event`; `SessionHooks::{attach,pre_bash,post_bash}` | Trusted global config only; blocking pre-hook; no sandbox/policy engine; limited events | Yes, typed lifecycle |
| Shell environment policy | Supporting | Filters inherited env by all/core/none, globs, include-only, set values | `shellenv.rs` | env map, fnmatch implementation | `filter_env(env, policy)`; `shell_environment_policy` config | Explicitly not a security boundary; pattern semantics custom | Yes, documented non-security |
| MCP client/CLI | Supporting | MCP stdio/streamable HTTP client; config/list/tools/call commands; persistent daemon for stdio | `mcp.rs`, `daemon.rs` | subprocess/HTTP, JSON-RPC, settings, Unix sockets, server config | `Client`, `McpSession::{tools,call}`, `open_client`; `mcp` CLI; daemon socket | Model reaches it only through bash; Unix daemon; images saved to disk; protocol one version | Yes; first-class exposure proposed |
| Prompt/system customization | Core | Loads `prompt.md`, substitutes transcript path/image wording, adds progress/interactive text | `prompt.md`, `Agent::load_prompt` | session file, provider kind | File `prompt.md`; `Agent.prompt`; reload on start | No template engine; model can edit prompt file like any workspace file if permissions allow | Yes |
| Export | Supporting | Reconstructs timeline from journal/outputs/transcript into Markdown/HTML pages/CSS/images | `export.rs`, `webui.rs` | journal, spool files, snapshots/images, pyjson, markdown/HTML helpers | `export_markdown`, `export_html`, `timeline`; `sessions export`/TUI `/export` | Depends on journal consistency; formats are golden compatibility contracts | Yes |
| Stats | Supporting | Aggregates usage from zhand/FreeHand, Codex, Claude Code logs with pricing estimates | `stats.rs`, `pricing.rs` | external log layouts, pricing/model data, filesystem walk | `collect(days)`, `report`, `stats` CLI | External format drift; estimated cost; no live query | Yes |
| Suggestions/auto-title | Supporting | Separate one-shot process asks model for next-message/title; cache/cancel slots | `suggestions.rs` | HTTP/provider, session context, files, process spawn | `_oneshot` role; `request`, `auto_title`, `cancel`; web integration | Model latency/cost; web mostly; no TUI auto-title parity | Yes |
| Auth/account/models | Core | OAuth PKCE loopback login, token refresh/revoke, key store, profiles/gateway routes, model list/catalog sync | `auth.rs`, `account.rs`, `models.rs`, `connections.rs` | auth HTTP endpoints, browser callback server, filesystem modes/locks, certs | `Store`, `login`, `logout`, `run_login/status/models`; auth.json/models.json; provider credential resolver | Subscription usage limits; native cert/TLS runtime; token formats provider-specific; gateway heuristics | Yes |

### 4.4 Advanced interfaces and workspace tooling

| Feature | Class | What it actually does / runtime behavior | Where | Key dependencies | Public/runtime interface | Limitations | Preserve? |
|---|---|---|---|---|---|---|---|
| Inline TUI | Advanced | Raw-mode input/editor, streaming Markdown/tool cards, activity/footer, pickers, commands, queue | `tui/*.rs` | termios/ANSI, Agent worker thread, channels, events, export/history | `tui::run`; interactive CLI; terminal keys/commands | Partial feature set (see below); Unix TTY; inline scrollback/no full-screen | Yes |
| Headless JSON | Supporting | Emits one JSON event per line for streamed text/tool/retry/edit/compaction plus final result | `cli/print.rs` | observer events, pyjson, Agent | `-p --json`, schema version 1 | No cursor/resume protocol; event mapping drops unlisted kinds; stdout format stability | Yes, versioned |
| Local web server/UI | Advanced | Loopback HTTP server, random token/cookie, embedded SPA assets, API/SSE, sessions/settings/auth UI | `server.rs`, `web/*` | TcpListener/threads, controllers, auth/settings, embedded assets | `zhand web`; HTTP routes/SSE; browser page | 127.0.0.1 only; custom parser; no TLS/background daemon; web/desktop state limits | Yes |
| Controller/turn subprocess | Advanced | Hub controllers sequence events; each turn runs `_turn` child with JSONL stdin/stdout; SIGINT cancellation | `control.rs`, `turn.rs` | processes/signals, locks, Agent, snapshots, hooks | `_turn` stdin `{text,parts,fresh,notes,inbox,cwd}`/queue/unqueue; stdout `{ev}`/end | Heavy per-turn threads/process; Unix signals; internal protocol not public stable | Behavior yes; mechanism replaced/optional |
| Workbench files/Git/trash/workspaces | Advanced | Human-authenticated file tree/read/write/upload/download/search/trash/workspaces/scripts; Git status/diff/branch/commit/push/PR | `workbench.rs`, `gitflow.rs`, `web/workbench.js` | server/auth, fs, Git/gh, settings, state JSON | `/api/workbench/*`, project/session actions, web UI | Local-check path validation; external git/gh; custom shell/CSV parsing; not model tools | Yes |
| File snapshots/undo/rewind | Advanced | Per-user-turn Git-backed checkpoint store outside project repo; diff/undo/revert paths/rewind/branch | `snapshots.rs`, `control.rs` | `git` plumbing, session/messages/images, filesystem limits | `Snapshots::{checkpoint,finish,diff,undo,restore}`, controller API | Git required; exclusions/size limits; overlapping turns ambiguous; Unix paths | Yes |
| Git worktrees | Advanced | Human workbench creates a branch worktree and merges back | `gitflow.rs`, workbench UI | Git, filesystem, processes | `new_worktree`, `merge_back`; web actions | Human workflow only; no autonomous isolation/selection | Yes; reused by proposed race |
| Integrated terminals | Advanced | Per-owner PTY shell, reader thread, scrollback ring, UTF-8 decoder, resize/write/close/cleanup | `terminals.rs`, `web/terminal.js` | POSIX PTY/libc, threads, server ownership, xterm-like JS screen | Terminal HTTP GET/POST lifecycle, web terminal UI | Unix PTY; bounded memory scrollback; human-only, not model tool | Yes |
| Image inputs | Advanced | Web accepts up to 8 base64 images <=4 MB, stores session files, creates provider image parts | `control.rs`, `webui.rs`, provider user funcs | server body/request, filesystem, base64, provider formats | Web message POST `images`; `image_file`; provider parts | TUI lacks image input; model byte/size/provider restrictions apply | Yes |
| Web workbench state | Supporting | Shared browser state keyed by client/revision through bootstrap JS/API | `workbench.rs`, `web/state.js` | JSON file + process lock, HTTP routes, browser storage | `/api/workbench/bootstrap.js`/state endpoints | No SQLite; drafts not shared with FreeHand workbench DB | Yes in JSON compat mode |
| macOS/Android shells | Advanced/Partial | Swift WKWebView host starts/stops `zhand web`; Android WebView + foreground service launches packaged executable | `desktop/macos`, `mobile/android` | macOS WebKit/AppKit bundle or Android SDK/JDK/NDK, embedded binary, shared web assets | Build scripts produce `.app`/APK; native bridge/foreground service; shared `$FREEHAND_HOME` layout | Platform-specific packaging/tooling; Android substitutes `/system/bin/sh` for bash; partial native integration | Yes in Phase 7D; not core |
| Model icons | Advanced/presentation | Serves generated/packaged model SVG/icon metadata for UI | `modelicons.rs`, `web/model-icons.json` | embedded web asset JSON, API routes | `/api/model-icons`, `/api/model-icons/*.svg` | Presentation only; model naming coverage/asset licensing | Yes for web parity |

### 4.5 Implemented but partial / explicit gaps

`README.md` and `PORTING.tsv` are unusually candid; these are **not** implemented in the reference tree:

- No `/race`, no subagents, no agent scheduler, no A2A protocol, no workflow engine, no embedded SDK, no team/Slack-style integrations.
- No permission/approval engine, no sandbox, no command allow/deny policy, no secret redaction subsystem beyond key-storage discipline and shell env filtering.
- No `read`, `write`, `edit`, `ls`, `glob`, `grep`, `git_status`, `git_diff`, `git_commit`, `websearch`, or `webfetch` model tools. Those effects occur indirectly through `bash`; web workbench operations are human-only HTTP actions.
- No WebSocket mid-turn steering (`wsclient` not ported); TUI/web queue messages until the next model step.
- No TUI `/diff` or `/undo` and no Esc-Esc rewind; no `/login`/`/logout` inside TUI; no vi mode, mouse, TUI image input, remote model list in the TUI picker, automatic titles in the TUI, or full-screen alternate-buffer mode.
- No bare `--resume` session picker (uses latest); no `doctor`, `gc`, `update`, or `check` CLI; no web `--background`/daemon mode or `/api/shutdown`; no live terminal-theme following.
- No SQLite; workbench state uses JSON rather than FreeHand's SQLite store.
- `_turn` per-process execution and several filesystem paths are Unix-specific; cancellation uses signals.

### 4.6 Proposed features (not in the reference inventory)

The following are introduced by this design only because the assignment requires an architecture that can support them:

- Typed first-class built-in tools and MCP tools, with argument validation and runtime permissions.
- Permission modes, allow/ask/deny rules, approval UI, workspace path capabilities, process sandbox adapters, redaction.
- Multi-agent manager: spawn, mailboxes, nested agents, budgets, isolation, cancellation, recovery.
- Race engine: N racers in isolated Git worktrees, objective checks, blind LLM judging, selection, winner application, cleanup and accounting.
- Workflow orchestration; HTTP API v1; A2A; embedded SDK/stdio JSON-RPC; team/webhook adapters; resumable SSE event streams.

Their designs are in §§12–23. They must not be counted as “preserved” in the parity matrix.

---

## 5. Architectural assessment

### 5.1 Strengths worth keeping

1. **A real minimal core.** The agent loop is understandable and the prompt/context-editing concept is distinctive. Keeping one universal `bash` tool avoids an accidental policy layer before the user asks for one.
2. **Strong behavioral discipline.** Golden exports, trace verification, differential scripts, protocol fakes, PTY tests, and explicit “not ported” notes make compatibility testable instead of aspirational.
3. **Good provider insight.** Native transcript retention, reasoning signatures, cache breakpoints, tool-call streaming merge, and vendor fallbacks reflect real API behavior; a naive “one universal chat JSON” would lose critical data.
4. **Crash-aware persistence.** Last-good transcripts, transcript edits, unanswered tool-call repair, lock files, and trace separation show attention to interrupted turns.
5. **Low runtime footprint.** A single static binary, embedded web assets, no database/service requirement, and system `git` reuse fit the terminal-agent deployment model.
6. **Local web security basics.** Loopback binding, bearer/cookie token, Host/Origin/Content-Type checks, constant-time compare, CSP, no-store, and request body limits are better than typical local tools.
7. **Human workbench ergonomics.** Snapshots outside the project repo, integrated PTYs, worktree flow, and shared state are genuinely useful and should survive.

### 5.2 Weaknesses and architectural causes

| Weakness | Evidence in the reference tree | Consequence | Zig response |
|---|---|---|---|
| God object and dynamic domain | `Agent` plus `Value` transcripts/config/meta; provider helpers used by recovery/compaction/context | Hard to reason about invariants, test units, or add tools/providers safely | Typed `Conversation`, `Config`, `Event`, `Usage`; domain modules |
| Provider-native transcript is the core state | `Vec<Value>` checked by `it["type"]` / `role` switches in compaction, estimates, context edits, recovery | Provider details leak into every subsystem; model edits can create provider-invalid states | Canonical blocks + lossless wire extensions + provider projectors |
| Policy hidden in prompts and text | Trust only removes instructions; MCP only via CLI; no tool authorization | The model can bypass “rules”; users may assume a sandbox exists | Runtime permission/capability engine, explicit profiles |
| Error model mixes mechanisms | Zig/Rust errors plus strings/regex plus `Stop`/`SendError` plus user text in `failure_text` | Fragile classification, duplicated logic, poor programmatic API | Typed failure taxonomy + recovery table; presentation formatter |
| Blocking whole-call model abstraction | Providers return only after stream completes; observer callback lives inside | Hard to cancel precisely, schedule fairly, or reason about partial output | Start/incremental-event/final-result effect contract with cancellation |
| Concurrency by threads/processes ad hoc | Web thread per connection, watcher/tail/reader threads, child per turn | Unbounded resource growth, lifecycle complexity, no shared budgets | Bounded scheduler, structured cancellation, event subscriptions |
| Global process cancellation | `cancel::requested()` static and SIGINT | One process-wide flag; safe only because workers are isolated by process | Per-turn/effect `CancelToken` tree; signals translate to scoped requests |
| Persistence guarantees are inconsistent | Atomic writes for some files, direct writes for title/worker config/messages; locks around only parts | Interleaving/corruption and stale-read windows under concurrency | Session lease + revisioned store; atomic replace everywhere; CAS |
| JSON estimates and clone-heavy paths | Estimates traverse dynamic trees; compaction clones full transcript; HTTP body serialized to string | Allocation churn and peak memory on long sessions | Typed estimates, streaming writers, snapshots/arenas, spooled outputs |
| Unix assumptions embedded | `std::os::unix`, libc PTYs/signals/flock, `/bin/sh`, `xdg-open` | No Windows portability; platform behavior leaks into logic | Platform capability modules and explicit OS profiles |
| UI/core coupling points | TUI worker directly opens Agent, commands mutate Agent config; web controller reopens Agent per turn | Multiple lifecycle implementations drift | One application service/runtime API; UI adapters only |
| Testability mostly through binary/E2E | Strong E2E, but concurrency/timing and provider internals less isolated | Hard to stress scheduler and race logic deterministically | Port-level fakes, scheduler test clock/queues, fault injection |

### 5.3 Garbage-collected Rust versus manually managed Zig

Rust’s ownership helps safety but the reference still relies heavily on cloning `Value` trees, `Arc<Mutex<...>>`, `Box<dyn FnMut>`, and `Vec<Value>` ownership to avoid lifetime complexity. In Zig, pretending every value is globally shared would either leak or create dangling pointers. The redesign therefore chooses:

- **By-value small structs and borrowed views at interfaces.** `ItemView`, `RequestView`, `ToolCallView` borrow an owning snapshot/arena.
- **Arena scopes for parse/validate/execute/render work.** Freed wholesale at a clear boundary; no individual cleanup paths in every early return.
- **Owning containers for durable state.** Session/Conversation/Config own memory and expose `deinit`; mutation produces a new revision/snapshot.
- **Reference-counted immutable shared snapshots for cross-task reads.** An effect can outlive a cancelled turn's stack but holds a strong reference, so cancellation cannot free memory underneath it.
- **Streaming/file-backed data for large payloads.** HTTP bodies and tool outputs can exceed memory budgets; parse events incrementally and keep full outputs in files.
- **Explicit error unions for allocation/IO/cancel.** No exceptions unwind cleanup; `defer`/`errdefer` and arenas make failure paths local. OOM is propagated, not treated as a user tool error.

### 5.4 What should change versus be retained

Retain: loop semantics, bash-as-core-tool, prompt/context editing, provider wire fidelity, FreeHand-compatible files where shared, event meanings, session recovery, local-first deployment, inline TUI, web auth model, snapshots, system `git`.

Change: internal domain types; ownership; provider streaming interface; scheduler/cancellation; persistence locking/revisions; error classification; permission enforcement; extension/tool registry; server turn execution; platform isolation. Add proposed multi-agent/race behind explicit features and budget policies.

---
## 6. Zig version and technology decisions

### 6.1 Toolchain and verified standard-library baseline

The installed and selected compiler is **Zig 0.16.0** (`zig version` = `0.16.0`). Zig’s standard library changes quickly; this design deliberately targets only APIs verified in `/home/rijo/.zvm/0.16.0/lib/std`. The project pins the compiler (for example with `.zig-version`/CI toolchain setup) and upgrades only through an explicit migration change.

Verified facts that shape the design:

| Area | Zig 0.16.0 reality checked locally | Architectural use |
|---|---|---|
| Entry point | `pub fn main(init: std.process.Init) !void` provides `init.io`, `init.gpa`, `init.arena`, environment and args | Composition root receives `Io`/allocators; no hidden global runtime |
| I/O model | `std.Io` is an explicit interface; `std.Io.Threaded` provides the default implementation; operations take `io` | All blocking/file/network/process operations receive `Io`; test implementations can wrap/replace it |
| Concurrency | `Io.concurrent` returns `Future(T)` and can fail with `ConcurrencyUnavailable`; `Future.cancel(io)` is idempotent but **not threadsafe**; `Io.Group`, `Io.Select`, `Io.Queue`, `Io.Mutex`, `Io.Condition`, `Io.Semaphore` exist | Scheduler owns futures and performs cancellation; other threads only set atomic flags/enqueue requests |
| Avoid `Io.async` for blocking work | Threaded `async` may run inline once its pool limit is reached; `concurrent` has explicit concurrency semantics/limits | Never use inline-fallback scheduling for model/process work; use bounded `concurrent` effects |
| OS threads | `std.Thread.spawn/join` still exists; thread-safety primitives moved to `Io` (`Io.Mutex.lock(io)`) | Dedicated workers are allowed for adapters such as PTY pumps/servers, but not one per agent |
| HTTP/TLS client | `std.http.Client` is constructed with `.allocator` and `.io`; `fetch`/`request`, URI parsing, redirects, proxies fields, TLS via std crypto and CA bundle exist | Baseline HTTP client behind a `Transport` port; no external HTTP library in Phase 0 |
| Streaming | `Client.request` returns a request whose response head/body reader can be consumed incrementally; `std.Io.Reader`/`Writer` are passed buffers | Parse SSE/chunked bodies incrementally; never buffer unlimited response bodies |
| Process | `std.process.spawn(io, SpawnOptions)` returns a child with pipes; `SpawnOptions` includes argv, cwd, environment map, stdio, optional `pgid`/uid/gid; `child.wait(io)`, kill helpers exist | Process adapter for tools/PTYs; platform-specific process-group/session handling layered below |
| Filesystem / paths | `std.Io.Dir.openDir/openFile/statFile/realPath/delete/rename` take `io`; `Dir.OpenOptions.follow_symlinks`; `File.lock/tryLock/unlock` exist | Capability-style workspace handles, atomic persistence, advisory locks, no CWD-global assumptions |
| JSON | `std.json.parseFromSlice/parseFromSliceLeaky`, dynamic `Value`, typed `Stringify`, writer integration | Typed codecs internally; dynamic JSON only at lossless compatibility/wire boundaries |
| Testing | `std.testing`, allocator leak checks; test runner supports filters | Hermetic temp dirs/allocators and port fakes |

Two small compile probes against the installed compiler verified: (a) `main(init: std.process.Init)`, `init.io`, `Io.Mutex` with explicit `io`, `std.http.Client{ .allocator = init.gpa, .io = io }`, `fetch` into `Io.Writer.Allocating`; and (b) `std.process.spawn(io, ...)`, `child.wait(io)`, and `std.Thread.spawn/join` together. No implementation file was added to the project; probes lived under `/tmp`.

### 6.2 Core technology choices

- **No `async`/`await` syntax assumption.** Zig 0.16 uses explicit `Io` futures/groups, not language keywords. The core is written as synchronous-looking functions executed under the scheduler; only cancellation points return `error.Canceled`.
- **No global allocator.** `init.gpa` and scoped child arenas flow from the composition root. Libraries accept `Allocator` and/or `Io` explicitly.
- **No global logger.** A `LogSink`/journal receives structured records from runtime components; `std.log` may back the process bootstrap only.
- **No dynamic trait objects where a closed tagged union is clearer.** Closed kernel values (content blocks, stream events, stop reasons) use tagged unions. Open adapters (providers, tools, transports, VCS) use small `ptr + vtable` interfaces or comptime-generic functions where no runtime swap is needed.
- **No actor framework or external runtime.** The scheduler is a project module built on verified `Io` primitives. This is less code than adapting a framework whose thread/cancellation semantics would have to be verified anyway.
- **No SQLite for source of truth.** Session documents and append-only events remain directly inspectable and FreeHand-compatible. Large-session indexes are derived caches and can be deleted/rebuilt.
- **No libgit2.** zhand already depends on the `git` executable and its worktree semantics; invoking it through a hardened process adapter is smaller and matches snapshots/worktrees. Git absence is a typed capability error, not a crash.
- **Single binary with embedded web assets.** `@embedFile` replaces `build.rs` generated includes. Assets are compiled in a generated Zig module or a manifest of embedded files.

### 6.3 Compile-time use

Zig comptime is used where it removes runtime ambiguity without becoming a macro language:

- typed JSON codecs and schema field tables generated from structs where the protocol allows unknown-field capture;
- exhaustive switches over closed events, stops, errors, and permission decisions;
- provider capability tables by name/prefix (for example model-family gates) as const arrays;
- platform selection for process/PTY/flock/lock implementations;
- build-time embedding of web assets and version metadata;
- generated Unicode display-width tables, checked into source rather than built ad hoc.

Dynamic behavior (tools, hooks, MCP names, provider endpoints) stays runtime data. Comptime is not used to encode user configuration or provider schemas into types.

---

## 7. Proposed architecture

### 7.1 Layers and dependency rule

```mermaid
flowchart TB
    subgraph Interfaces["Interface adapters"]
        CLI["CLI and headless runner"]
        TUI["Inline terminal UI"]
        WEB["Local web server and workbench"]
        API["HTTP API / A2A / SDK adapter (proposed)"]
        WORK["Workflow and team adapters (proposed)"]
    end

    subgraph App["Application services"]
        SESS["Session service"]
        TURN["Turn service"]
        CFG["Settings and account service"]
        TOOLSVC["Tool and approval service"]
        AGENTSVC["Agent manager (proposed)"]
        RACESVC["Race service (proposed)"]
        WBSVC["Workbench / VCS / terminal service"]
    end

    subgraph Runtime["Agent runtime"]
        ENGINE["Agent engine / state machine"]
        CTX["Context builder and token accounting"]
        COMP["Compaction"]
        REC["Recovery policy"]
        TOOLRT["Tool registry and execution pipeline"]
        PERM["Permission engine"]
        SCHED["Bounded scheduler and cancellation tree"]
        EVENTS["Event bus and journal"]
    end

    subgraph Ports["Ports and domain"]
        CONV["Conversation model and codecs"]
        LLM["Model gateway port"]
        STORE["Session store and locks"]
        PROCPORT["Process runner port"]
        VCSPORT["VCS and workspace port"]
        CRED["Credential and auth port"]
        CLOCK["Clock, IDs, random"]
    end

    subgraph Adapters["Infrastructure adapters"]
        PROV["Responses / Anthropic / Chat providers"]
        HTTP["HTTP transport and SSE decoders"]
        FS["Filesystem, JSON, FreeHand v1 codec"]
        POSIX["POSIX processes, PTYs, signals, Git CLI"]
        OAUTH["OAuth, key store, model catalog"]
        SANDBOX["OS sandbox adapters (proposed)"]
    end

    CLI --> SESS
    CLI --> TURN
    TUI --> TURN
    WEB --> TURN
    WEB --> WBSVC
    API --> TURN
    API --> AGENTSVC
    WORK --> AGENTSVC
    WORK --> RACESVC
    RACESVC --> AGENTSVC
    RACESVC --> VCSPORT
    AGENTSVC --> SCHED
    TURN --> ENGINE
    ENGINE --> CTX
    ENGINE --> COMP
    ENGINE --> REC
    ENGINE --> TOOLRT
    TOOLRT --> PERM
    TOOLRT --> PROCPORT
    TOOLRT --> VCSPORT
    ENGINE --> LLM
    ENGINE --> CONV
    CTX --> CONV
    COMP --> LLM
    ENGINE --> STORE
    ENGINE --> EVENTS
    SCHED --> LLM
    SCHED --> TOOLRT
    LLM --> PROV
    PROV --> HTTP
    HTTP --> SCHED
    STORE --> FS
    PROCPORT --> POSIX
    PROCPORT --> SANDBOX
    VCSPORT --> POSIX
    CRED --> OAUTH
    EVENTS --> SESS
    EVENTS --> TUI
    EVENTS --> WEB
    EVENTS --> JOURNAL["Journal, trace, logs"]
```

The dependency rule points inward: interfaces may depend on application services; application services depend on runtime/ports; runtime depends on domain types and ports; adapters implement ports. Domain types (`core`, `conversation`, `llm` request/response shapes, permission values) import no infrastructure module. A provider never calls session persistence; a tool never formats UI output; the engine never references terminal escapes or HTTP.

### 7.2 One runtime API for every interface

All front ends drive the same application operations:

- create/open/fork/list/delete sessions;
- submit a message (with optional images) or context-only note;
- queue/steer/cancel a turn;
- subscribe to ordered events from a sequence cursor;
- approve/deny a pending tool request;
- read/change session config within validated keys;
- compact, read context, adopt edited transcript;
- run human shell/terminal/Git operations (workbench);
- proposed: spawn agents, start/query/cancel races, inspect budgets.

Headless, TUI, and web do not own separate agent implementations. Headless is a subscriber that formats events and a final result. TUI is a reducer/presenter. Web maps HTTP/SSE to the same service. This removes the original web `_turn` vs TUI worker duplication; a compatibility `_turn` process role may remain as an optional isolation mode, not a second semantic implementation.

### 7.3 Events are the integration spine

Every domain change worth observing becomes an immutable event with a monotonically increasing per-session sequence number. Events are both UI input and journal input. Core events are typed (`text_delta`, `reasoning_delta`, `tool_started`, `tool_finished`, `approval_requested`, `transcript_edited`, `retry_scheduled`, `compaction_finished`, `turn_finished`, `agent_spawned`, `race_state_changed`, etc.). Provider-specific wire frames are *not* core events; the provider adapter emits typed semantic stream events and may retain raw frames in trace storage.

Backpressure:

- control/lifecycle events are never dropped; each subscriber has a bounded queue and a slow subscriber is disconnected (web/TUI can resubscribe from a sequence cursor);
- high-frequency text deltas may be coalesced by a UI queue while preserving UTF-8 boundaries and final text;
- persistence/journaling has its own bounded writer, not the UI queues; if it cannot keep up, the engine applies a credit/backpressure gate before starting another step rather than silently dropping audit records.

---

## 8. Module and package organization

### 8.1 Proposed source tree

```text
build.zig
build.zig.zon
src/
  main.zig                    composition root, process role dispatch
  app/
    service.zig               facade used by all interfaces
    commands.zig              typed command/result envelopes
    headless.zig              -p text and --json front end
    sessions_cmd.zig          sessions/trace/stats/export commands
    account_cmd.zig           login/status/models commands
  core/
    ids.zig                   SessionId, TurnId, ToolCallId, TaskId, Revision
    ownership.zig             Shared, Owned, arenas, bounded buffer helpers
    cancel.zig                CancelToken tree and cancellation requests
    time.zig                  Clock abstraction, timestamps, Retry-After
    random.zig                secure IDs/jitter
    events.zig                typed events, sequence, subscriptions
    error.zig                 domain error categories and formatting boundary
    budget.zig                tokens/usd/time/tool-call limits
  config/
    schema.zig                typed known settings + preserved unknown map
    settings.zig              global config load/validate/save
    defaults.zig              defaults and compatibility profile
  conversation/
    model.zig                 Item, ContentBlock, ToolCall/Result, Usage
    estimate.zig              text/image token estimation and fingerprints
    edit.zig                  transcript edit diff/validation/adoption
    repair.zig                pair-calls/revert/strip policy
    codec.zig                 typed JSON and unknown-field preservation
    legacy_v1.zig             FreeHand-compatible transcript/config/meta codec
  llm/
    gateway.zig               ModelProvider interface, retry/concurrency decorators
    types.zig                 Request, Response, StreamEvent, Failure, Usage
    sse.zig                   incremental SSE parser
    retry.zig                 typed retry/backoff policy
    providers/
      responses.zig
      anthropic.zig
      chat.zig
    transport/
      http.zig                std.http client wrapper, limits, Retry-After
      fake.zig                test transport (tests only compile)
  transport_http.zig           low-level streaming HTTP helper shared by providers/MCP/auth
  agent/
    engine.zig                agent state machine and loop
    turn.zig                  turn input, step scheduling, termination
    recover.zig               failure -> recovery action table
    context.zig               prompt/context assembly
    compaction.zig            prepare/summarize/replace pipeline
    status.zig                counters, status notes, outcome
  tools/
    registry.zig              manifest registration and lookup
    spec.zig                  provider-neutral JSON schema
    validate.zig              JSON -> typed args, error reporting
    executor.zig              authorize/approve/run/spool/postprocess pipeline
    result.zig                content blocks, structured details, error results
    bash.zig                  parity bash tool
    builtin/                  proposed typed tools: read/write/edit/ls/glob/grep/git_*
    mcp.zig                   proposed first-class MCP tool provider
  permissions/
    policy.zig                modes, rules, precedence
    engine.zig                tool/path/process authorization
    approval.zig              pending approval records and decisions
    redact.zig                secret patterns/value registry
  process/
    runner.zig                spawn/stdin/stdout/stderr/timeout/cancel
    group.zig                 POSIX session/process-group handling
    pty.zig                   PTY allocation and resize
    sandbox.zig               optional OS sandbox interface
  workspace/
    root.zig                  capability roots and relative path resolution
    path.zig                  no-follow traversal and containment checks
    walk.zig                  bounded file enumeration/globbing
    snapshot.zig              Git-backed/file snapshot policy
  vcs/
    git.zig                   hardened git invocation and parsing
    worktree.zig              create/remove/list worktrees, apply patches
    flow.zig                  branch/commit/push/PR helpers
  session/
    store.zig                 create/load/save/list/fork/delete
    lease.zig                 single-writer lock/lease and revision checks
    journal.zig               JSONL journal, result, crash record
    recovery.zig              load state/last-good/repair orchestration
    trace.zig                 content-addressed call trace
    export.zig                Markdown/HTML timeline reconstruction
    stats.zig                 usage aggregation
    search.zig                sessions/messages search
  auth/
    store.zig                 auth.json, 0600, lock, refresh rotation
    oauth.zig                 PKCE loopback flow, callback validation
    keys.zig                  env/saved/session key precedence
    connections.zig           profiles/gateway routing
    models.zig                model/catalog cache
  context/
    builder.zig               environment/instructions/skills/hooks/MCP blocks
    skills.zig                SKILL.md discovery/front matter
    usercommands.zig          custom commands and expansion
  hooks/
    config.zig                trusted hook definitions
    runner.zig                bounded shell hook execution
  mcp/
    protocol.zig              JSON-RPC/MCP messages
    client.zig                session handshake/call
    stdio.zig                 subprocess transport
    http.zig                  streamable HTTP transport
    daemon.zig                persistent stdio daemon (Unix socket)
    catalog.zig               configured servers, tool exposure policy
  scheduler/
    scheduler.zig             logical jobs, deadlines, priorities, cancellation
    limits.zig                global/provider/tool/session budgets
    effect.zig                cancellation-aware effect execution
  agents/
    manager.zig               proposed agent registry/tree, spawn, mailboxes
    mailbox.zig               bounded messages/artifacts
    definition.zig            role, tool/permission scope, model, budget
  race/
    service.zig               race lifecycle and state machine
    racer.zig                 racer agent + workspace binding
    validator.zig             objective checks in isolated worktree
    judge.zig                 blind LLM judge protocol and parsing
    select.zig                eligibility, scoring, winner selection
    apply.zig                 verified patch application to target
  workflow/
    engine.zig                proposed bounded DAG/steps over agents/tools
  tui/
    terminal.zig              raw mode, ANSI, size, signals, cleanup
    input.zig                 key and bracketed-paste decoder
    editor.zig                UTF-8 editor, layout, history
    markdown.zig              renderer interface/implementation
    width.zig                 Unicode display width/grapheme approximation
    state.zig                 pure reducer of events into view state
    render.zig                transcript/live area/footer/approval views
    commands.zig              slash commands and pickers
  web/
    server.zig                std.Io.net listener, bounded connections
    auth.zig                  token/cookie/Host/Origin checks
    routes.zig                compatibility + v1 routes
    events.zig                SSE encoding/resume
    workbench.zig             files/Git/terminals/scripts/workspaces
    static.zig                embedded web assets and CSP
  protocol/
    jsonrpc.zig               JSON-RPC 2.0 framing
    a2a.zig                   proposed Agent Card/task mapping
    sdk.zig                   embedded Zig API + stdio JSON-RPC facade
  observability/
    log.zig                   structured logs and rotation policy
    trace.zig                 request/response trace writer/reader
    metrics.zig               optional counters/timers (no daemon)
  compat/
    freehand_v1.zig           layout/aliases/format compatibility rules
  platform/
    posix.zig
    windows.zig               later port
tests/
  unit/…                      module tests imported by build
  integration/…               real processes/files/fake HTTP
  conformance/…               golden/wire/PTY/web fixtures
  stress/…                    scheduler/concurrency/race scenarios
```

This tree is a destination, not a requirement to create empty directories. A phase creates only modules it implements and tests.

### 8.2 Module responsibilities and contracts

The following table is the module-level contract. “Ownership” states what memory/resources the module owns; “errors” states how failures cross its boundary. All modules accept `Allocator` and/or `Io` explicitly unless they are pure value code.

| Module group | Responsibility | Public API (representative) | Depends on | Ownership boundary | Errors and tests |
|---|---|---|---|---|---|
| `core` | IDs, revisions, clocks, randomness, cancellation, events, budgets, errors, shared ownership | `newId`, `CancelToken`, `Event`, `Subscription`, `Budget`, `DomainError` | std only | Owns atomic/control blocks; borrowed views elsewhere | Error values for validation, `error.Canceled/OutOfMemory`; unit/property tests |
| `config` | Typed known settings, unknown-key preservation, validation, defaults/profile mapping | `Config.load`, `Config.validate`, `Config.save`, `Config.get` | core, fs adapter, conversation schema | Owns config strings/maps; `deinit` | Validation result with field path; golden/config tests |
| `conversation` | Canonical items/blocks/calls/results, provider metadata, estimates, edit diff/repair, codecs | `Conversation.append`, `snapshot`, `estimate`, `applyEdit`, `codec.encode/decode` | core, JSON, legacy codec | Owns durable items; snapshots ref-counted; parse arena for views | Shape/validation errors; fixture/golden/edit tests |
| `llm` | Provider-neutral request/stream/final response contract; retries; SSE; adapters | `ModelGateway.generate`, `Provider.send`, `Sse.next` | core, transport, config views, conversation wire views | Provider borrows request/views; response/digest owned by result arena; stream events borrowed callbacks | Typed `ModelFailure`; scripted transport/SSE boundary tests |
| `agent` | Turn state machine, context/compaction triggers, recovery, stop conditions, status | `Agent.create`, `step`, `submit`, `cancel`, `snapshot` | conversation, llm, tools, permissions, session, scheduler, events | Owns agent record + snapshot handle; each step uses step arena | `TurnOutcome`/`StopReason`; deterministic fake LLM/tool state-machine tests |
| `tools` | Registry, schema, validation, execution pipeline, result spooling, bash and proposed built-ins | `Registry.register`, `execute`, `ToolDescriptor` | permissions, process, workspace, vcs, hooks, mcp | Manifest owned by registry; call/args arena per call; output owner spools file + preview | `ToolOutcome` (including `is_error`); per-tool tests + pipeline tests |
| `permissions` | Policy evaluation, approval lifecycle, redaction | `Engine.decide`, `ApprovalBroker.request`, `Redactor.redact` | core, workspace, config | Rules owned by policy snapshot; decisions by value | Deny/ask/allow decisions, no thrown strings; policy precedence/property tests |
| `process` / `platform` | Spawn, pipes, process groups, PTY, signals, timeout, sandbox hooks | `Runner.run`, `Pty.open`, `ProcessHandle.cancel` | std.Io, OS APIs, workspace | Handle owns child/pty/fds; output writer owned by caller; `deinit` reaps | OS error mapping; real-process timeout/signal/PTY tests |
| `workspace` / `vcs` | Capability roots, safe path operations, globs, snapshots, Git/worktrees | `Workspace.resolve`, `Snapshot.checkpoint`, `Git.run`, `Worktree.create/remove` | process, fs, platform | Root owns directory handles; paths are relative owned/borrowed handles; Git output bounded/owned | Path/policy errors, Git capability errors; traversal/symlink/worktree tests |
| `session` | Create/load/fork/delete, lease, journal, recovery, trace, export, stats | `SessionStore.open`, `Lease.acquire`, `Journal.append`, `Recovery.recover` | conversation, config, fs, core | Store owns current snapshot/config/meta; journal append-only; persistence is atomic | Storage/revision/conflict errors; crash-injection/golden tests |
| `context` / `hooks` | Build context blocks, skills/commands/MCP notes; run configured hooks | `ContextBuilder.build`, `HookRunner.run` | workspace, config, process, skills | Output owned by builder; hook stdout captured bounded | Missing files degrade; blocking hook errors become policy reasons |
| `mcp` | MCP protocol/transports/catalog; CLI and proposed first-class tools | `McpClient.listTools/call`, `Catalog.resolve` | process/transport, permissions, core | Client owns transport/child/session; results spooled | Protocol/timeout/transport errors; fake stdio/HTTP tests |
| `scheduler` | Logical task/effect scheduling, limits, cancellation ownership, timeouts | `Scheduler.submit`, `Effect.execute`, `cancel` | std.Io, core | Owns jobs/futures/semaphore permits; task args/results transferred via owned allocations | `ConcurrencyUnavailable`/cancel/timeout handled; virtual-clock/fault tests |
| `agents` | Proposed agent tree, mailboxes, definitions, budgets | `AgentManager.spawn`, `send`, `result`, `cancel` | scheduler, agent, session, permissions | Manager owns agent records/mailboxes; snapshots/artifacts shared immutably | Child failure/cancel/deadlock tests |
| `race` | Proposed race state machine, workspace binding, judge/selection/apply | `RaceService.start`, `status`, `cancel`, `select` | agents, scheduler, vcs, validator, judge | Race owns racer records/worktree leases; patches are files + manifests | Conflict/validation/judge/cancel tests |
| `auth` | Credentials, OAuth, keys, profiles/model cache | `CredentialProvider.get`, `OAuth.login`, `Models.refresh` | fs, HTTP, config, core | Store owns secret values, never exposed in events/logs; `Secret` type redacts debug | Auth failure taxonomy; fake auth server/lock tests |
| `tui` | Terminal setup/input/editor/width/markdown/view reducer/render/commands | `App.run`, `Reducer.apply`, `Editor.applyKey` | app service, core events, terminal | Owns screen/editor/paste draft; redraw temporary rows; cleanup via defer | Pure reducer/editor tests + PTY tests; no core error knowledge |
| `web` / `protocol` | Loopback server, auth, routes, SSE, static assets; proposed API/A2A/SDK | `Server.run`, `Router.handle`, `A2A.handleTask` | app service, events, JSON, workbench | Connection owns request buffers; subscriptions own cursor; SSE writer bounded | HTTP/security/API tests; no direct Agent construction |
| `observability` | Logs, journal writer, trace, metrics | `Journal.append`, `Trace.record`, `Metrics.inc` | fs, core | Writer owns buffers/files; events copied before async append | Rotation/append errors observable; trace verify/golden tests |

### 8.3 Representative interfaces

The interface style is deliberately small: an opaque context pointer plus a const vtable for runtime-swappable ports, and explicit result structs rather than `anyerror`.

```zig
// Illustrative only: ownership and signatures are the design contract, not implemented code.
const std = @import("std");
const Io = std.Io;

pub const ModelFailureKind = enum {
    transport,
    timeout,
    canceled,
    auth,
    rate_limited,
    server,
    rejected,
    context_overflow,
    protocol,
    stream_interrupted,
    no_credentials,
};

pub const StreamSink = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The event is borrowed for this call. A sink that retains it must copy it.
        on_event: *const fn (ctx: *anyopaque, event: *const StreamEvent) error{Canceled}!void,
    };

    pub fn emit(self: StreamSink, event: *const StreamEvent) error{Canceled}!void {
        return self.vtable.on_event(self.ctx, event);
    }
};

pub const ModelProvider = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Blocking within an Io effect. The scheduler owns cancellation of the enclosing Future.
        generate: *const fn (
            ctx: *anyopaque,
            io: Io,
            req: *const ModelRequestView,
            sink: StreamSink,
            cancel: *const CancelToken,
        ) ModelFailure!Response,
    };

    pub fn generate(
        self: ModelProvider,
        io: Io,
        req: *const ModelRequestView,
        sink: StreamSink,
        cancel: *const CancelToken,
    ) ModelFailure!Response {
        return self.vtable.generate(self.ctx, io, req, sink, cancel);
    }
};
```

`ModelFailure` is an error set supplemented by a `FailureDetail` value stored in an out-parameter/diagnostic object (not shown) so a provider can return a Zig error without formatting user prose. Provider adapters are stateless across calls except for immutable config and TLS connection pooling owned by the transport.

---

## 9. Core data structures

### 9.1 Identity, revision, and ownership wrappers

- `SessionId` is the existing timestamp-plus-random directory name for compatibility, validated as one safe path component. New internal IDs use typed wrappers so a `TurnId` cannot be passed where a `ToolCallId` is expected.
- `Revision` is a monotonic u64 incremented on every committed session mutation. A persisted `transcript_sha` remains for v1 compatibility; v2 uses both revision and digest for compare-and-swap.
- `ToolCallId`, `AgentId`, `RaceId`, `TaskId`, `ApprovalId` are distinct types over UUID/hex slices or fixed arrays. For wire compatibility variable-length strings are retained at boundaries.

```zig
pub const SessionId = struct {
    bytes: []const u8, // owned by session record; validated safe component

    pub fn eql(a: SessionId, b: SessionId) bool { return std.mem.eql(u8, a.bytes, b.bytes); }
};

pub const Revision = struct { raw: u64 };

pub const ProviderTag = enum { openai_responses, anthropic_messages, openai_chat };
```

### 9.2 Canonical conversation model

The canonical model keeps semantic fields typed while retaining enough provider-native data to reconstruct wire JSON exactly. It is intentionally closer to “messages and parts” than to any one vendor protocol.

```zig
pub const Role = enum { system, developer, user, assistant, tool };

pub const TextPart = struct { text: []const u8 };

pub const ImageSource = union(enum) {
    file: struct { path: []const u8, media_type: []const u8, sha256: [32]u8 },
    data_url: struct { media_type: []const u8, base64: []const u8 },
    remote_url: []const u8,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments_json: []const u8, // raw JSON text, validated lazily per tool schema
    invalid_reason: ?[]const u8 = null, // e.g. Anthropic truncation before complete
};

pub const ToolResult = struct {
    call_id: []const u8,
    content: []const ContentBlock,
    is_error: bool,
    structured: ?OwnedJson = null,
    truncated: bool = false,
    output_ref: ?ArtifactRef = null,
};

pub const ReasoningPart = struct {
    summary: []const u8 = "",
    opaque: ?OpaqueReasoning = null, // signature, encrypted_content, redacted data, provider tag
};

pub const ContentBlock = union(enum) {
    text: TextPart,
    image: ImageSource,
    tool_call: ToolCall,
    tool_result: ToolResult,
    reasoning: ReasoningPart,
    refusal: RefusalPart,
    /// Unknown provider-native block preserved losslessly for round-tripping.
    extension: ExtensionPart,
};

pub const ItemOrigin = enum { model, user, harness_note, tool, imported_v1 };

pub const Item = struct {
    id: ?[]const u8 = null,
    role: Role,
    blocks: []const ContentBlock,
    origin: ItemOrigin,
    provider: ?ProviderTag = null,
    /// Known provider fields needed only on the wire (cache controls, signatures, vendor extras).
    wire: ?OwnedJson = null,
};

pub const Conversation = struct {
    items: []Item,
    usage_baseline: ?UsageBaseline = null,
    revision: Revision,
    provider: ProviderTag,
    // allocator/deinit omitted in this sketch
};
```

Rules that preserve real behavior:

1. **Unknown/provider-specific fields survive round trips.** A provider adapter projects canonical blocks to wire JSON, then overlays `wire` fields and `extension` blocks. Decoding stores anything not understood as an extension rather than discarding it.
2. **Provider-native transcripts are a projection, not the agent state.** For v1 compatibility, `legacy_v1.decode` constructs typed items from the stored JSON, strips known fields into blocks, and puts the original JSON in `wire` when exact replay matters. Encoding chooses a provider projection; if an item contains an extension incompatible with the requested provider, migration is refused unless an explicit adapter declares it safe.
3. **Structural validity is a provider capability.** `pairCalls` and `openCalls` are canonical algorithms whose placement rules are supplied by the provider profile (for example, Chat results follow the assistant message; Anthropic results appear in a user block; Responses outputs follow call runs).
4. **Reasoning is opaque.** The engine never interprets signatures; it asks the provider profile whether to keep, strip, replay, or reject reasoning on a repair.
5. **Raw arguments remain text until validated.** This preserves the ability to report invalid JSON/truncated calls and to store an error result rather than aborting the engine.

### 9.3 Requests, responses, usage, and stream events

```zig
pub const Usage = struct {
    input_tokens: i64 = 0,
    cached_input_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
    output_tokens: i64 = 0,
    reasoning_tokens: i64 = 0,
    reported_cost_usd: ?f64 = null,
};

pub const StopReason = enum {
    final_reply,
    max_turns,
    max_cost,
    context_full,
    refusal,
    usage_limit,
    empty_replies,
    interrupted,
    provider_error,
    needs_login,
};

pub const StreamEvent = union(enum) {
    text_delta: []const u8,
    reasoning_delta: []const u8,
    tool_call_started: struct { index: usize, id: ?[]const u8, name: []const u8 },
    tool_call_arguments_delta: struct { index: usize, delta: []const u8 },
    block_finished: struct { index: usize },
    usage_updated: Usage,
    completed,
    incomplete: struct { reason: []const u8 },
    refusal: RefusalPart,
    provider_note: struct { code: []const u8, message: []const u8 },
};

pub const ModelResponse = struct {
    items: []Item,       // owned by the call arena until committed
    calls: []ToolCallView,
    text: []const u8,
    usage: Usage,
    status: enum { completed, incomplete },
    stop: []const u8,
    refusal: ?RefusalPart,
    incomplete_details: ?OwnedJson,
    latency_ns: u64,
};
```

Stream events are semantic. SSE event names, `response.output_item.done`, Anthropic block indexes, and Chat `delta.tool_calls` indices are fully handled inside adapters. The agent emits its own events from the final `ModelResponse`/`ToolCall` pipeline, so a UI never branches on vendor JSON.

### 9.4 Tool descriptors, calls, outcomes, and permission decisions

```zig
pub const ToolConcurrency = enum { exclusive, parallel_read };

pub const ToolDescriptor = struct {
    name: []const u8,
    description: []const u8,
    input_schema: OwnedJson, // provider-neutral JSON Schema subset
    concurrency: ToolConcurrency = .exclusive,
    side_effect: enum { none, workspace_write, process, network, external } = .process,
    execute: *const fn (ctx: *ToolContext, call: ToolCallView) ToolResultValue,
};

pub const ToolResultValue = union(enum) {
    ok: ToolSuccess,
    tool_error: ToolErrorResult, // becomes a successful result marked is_error to the model
    denied: PermissionDenied,
    cancelled: void,
};

pub const Permission = enum { allow, ask, deny };

pub const PermissionDecision = struct {
    permission: Permission,
    rule_id: ?[]const u8,
    reason: []const u8,
    /// Exact normalized call digest an approval applies to.
    call_digest: [32]u8,
};
```

A malformed tool call from the model is a **tool error result** (the model can correct it); an engine invariant failure or OOM is an **engine error**; denial is a policy result; cancellation is control flow. These categories never collapse into one string.

### 9.5 Session and configuration

`Config` separates validated known fields from a preserved unknown JSON map. Reading a value returns a typed value or a validation error naming the field; saving writes known fields plus untouched unknowns so FreeHand keys are not destroyed. `SessionMeta` mirrors compatibility counters and adds v2 scheduler/agent IDs in sidecars, not in places old readers parse strictly. `SessionLease` contains the open lock file, owner PID, lease generation, and current revision.

### 9.6 Events and outcomes

`Event` is a tagged union with a common envelope `{seq, session_id, turn_id?, timestamp, kind}`. Event payload slices are owned by the event allocation. Subscribers receive a borrowed `*const Event` and must retain/copy only through an API. `TurnOutcome { reason: StopReason, summary: OwnedText, usage_delta, final_items }` is returned to application services; status strings used by v1 JSON/CLI are formatted at the boundary.

---

## 10. Memory ownership strategy

### 10.1 Allocation scopes

| Scope | Backing allocator | Lifetime | Typical data | Rules |
|---|---|---|---|---|
| Process bootstrap | `init.gpa`; `init.arena` only for permanent startup data | Entire process | CLI args, embedded assets, long-lived config, servers, scheduler | No unbounded per-request use of `init.arena` |
| Session | General allocator through owned session state, plus ref-counted snapshots | Session open to close | Current conversation snapshot, config, metadata, subscription registry | Mutations build a new snapshot; old snapshots release on last effect handle |
| Turn | `ArenaAllocator` child of GPA | `submit` until turn outcome committed | Parsed user input, notes, context fragments, recovery records | Outputs that must persist are copied into owned `Item` allocations before arena free |
| Step/model call | Arena child of turn or standalone task arena | One model request/response | Serialized wire body, temporary parse nodes, provider response DOM, diagnostics | Bodies may be streamed from a writer buffer; large response bodies are bounded |
| Stream delta | Small ring/coalescing buffer owned by subscriber | Until render/coalesce flush | UTF-8 delta chunks, line parser state | Never retain provider input buffer past callback; copy only spillover tail |
| Tool call | Per-call arena + output file | Dispatch until result appended | Validated arguments, path candidates, command preview, preview text | Full output lives in a spool file; only truncation window stays in arena |
| Agent/race request | Owned record + child arenas | Task lifetime | Definition, budget, mailbox refs, cancellation node | No pointers into parent turn arena; snapshot handles are ref-counted |
| Persistence operation | Temporary buffer/arena + atomic file | One commit | Canonical JSON bytes, digest, temp path | Free after rename/fsync; concurrent readers only see old or new file |
| UI frame | Reusable buffers owned by renderer | Until next frame | Rows/cells, scratch Markdown spans | Avoid per-frame page allocations; text model owns strings |

### 10.2 Allocation and ownership diagram

```mermaid
flowchart TB
    subgraph Process["Process lifetime: init.gpa and explicit services"]
        CFG["Config and settings (owned)"]
        SRV["UI / server / scheduler (owned)"]
        REG["Tool registry and embedded assets (owned)"]
        BUS["Event bus and journal writer (owned)"]
    end

    subgraph Session["Session lifetime: SessionStore"]
        SNAP["Immutable ConversationSnapshot ref-counted"]
        META["SessionMeta, lease, revision"]
        SUBS["Subscriber queues (bounded)"]
    end

    subgraph Turn["Turn lifetime: turn arena"]
        IN["Parsed input and context fragments"]
        NOTES["Harness notes and edit accounting"]
        OUTCOME["TurnOutcome owner"]
    end

    subgraph Effects["Effect lifetime: per-effect arena"]
        LLMREQ["Model request views and wire body"]
        LLMRESP["Provider response parse and digest"]
        TOOL["Tool args, preview, result"]
    end

    subgraph Files["Disk-backed large data"]
        SPOOL["Tool output spool files"]
        TRACE["Call trace and journals"]
        ASSETS["Embedded web/static assets (static)"]
    end

    CFG --> SNAP
    SNAP -->|"shared read handle"| LLMREQ
    SNAP -->|"shared read handle"| TOOL
    IN --> LLMREQ
    LLMREQ --> LLMRESP
    LLMRESP -->|"copy owned items on commit"| SNAP
    LLMRESP --> OUTCOME
    TOOL --> OUTCOME
    TOOL -->|"full output"| SPOOL
    OUTCOME -->|"append then publish"| SNAP
    SNAP --> SUBS
    BUS --> SUBS
    TRACE --> SPOOL
    REG --> TOOL
```

### 10.3 Ownership conventions

1. **Owner decides allocation strategy.** A container stores its `Allocator` only when it must grow or free later. Functions that only read take slices/views and never retain them.
2. **Constructors return errors; success returns an owner.** Types with owned resources expose `deinit(self: *T)` (and `deinit` takes `Io` only if closing requires it). Zig has no destructors, so `defer obj.deinit()` is mandatory at call sites. Arena-backed temporary values do not have individual `deinit`.
3. **No borrowed pointer crosses an asynchronous boundary.** Work submitted to the scheduler receives a `SharedSnapshot`/owned request or a copy explicitly marked transferable. The function that accepts ownership documents it in the name (`take`, `intoOwned`); otherwise it borrows only for the call.
4. **`Shared(T)` is an internal ref-counted immutable allocation.** Atomic increment/decrement; release frees with the stored allocator. It is used for conversation snapshots, large parsed tool descriptors, and immutable event payloads only, not as a substitute for ownership everywhere.
5. **Context edits are validated copies.** Editing produces a new candidate snapshot; it is parsed/validated in an edit arena, committed as an owned snapshot, and old snapshots remain valid for in-flight effects until their handles drop.
6. **Tool output is file-first.** The process adapter streams combined output into a spool file under the session’s output directory while also keeping a bounded middle/truncation window. The model-facing result owns a preview string and an artifact reference; it never keeps the whole output in memory.
7. **No unbounded request body.** The HTTP adapter enforces configured head/body limits for non-streaming APIs and parses streaming frames incrementally. SSE data lines have a maximum size; exceeding it is a protocol failure, not an allocation growth loop.
8. **OOM is a real error.** Production paths return `error.OutOfMemory` to the app, which aborts the turn with a typed internal error and leaves the last committed snapshot intact. No `catch unreachable` on allocator calls in request/tool paths.
9. **Redaction happens before copies reach logs/events.** Secrets are wrapped in `Secret` whose debug/format methods never print the value; the redactor replaces registered secret values in captured stdout/stderr and diagnostics before spool/log persistence where feasible (arbitrary encoded secrets cannot be guaranteed; see §19).

### 10.4 Default memory limits (proposed defaults, configurable)

These limits turn the ownership rules into enforceable budgets. Values echo existing behavior where one exists.

| Resource | Default | Notes |
|---|---|---|
| Non-streaming API response body | 16 MiB (proposed; original effectively bounded by transport) | Streaming responses parse frames incrementally and are not subject to one giant body allocation |
| SSE frame / event data | 1 MiB | Larger event is a protocol error |
| Tool output kept in context | 40,000 characters (`tool_output_max_chars`) | Full output file retained according to retention policy |
| Output read-back window | 4,000,000 bytes total (existing `WHOLE_OUTPUT_BYTES`) | Head/tail fallback for huge files |
| Image attachment | 4,000,000 bytes each, 8 per web message (existing) | TUI images proposed later; dimensions/hash derived on ingest |
| Transcript committed size | Soft warning at 64 MiB / hard configurable cap | Compaction expected before this; cap prevents accidental unbounded files |
| Event subscriber queue | 256 control events or 4 MiB low-priority text | Slow subscriber disconnected; resume by sequence |
| Tool/process stdout capture buffer | 64 KiB ring before spool | Disk spool is authoritative |
| Per-agent token/USD/tool budgets | Inherited from turn/race unless overridden | Proposed; exhaustion yields a typed stop reason |

---
## 11. Error handling strategy

### 11.1 Three categories, never conflated

1. **Control-flow errors** use Zig error unions: `error.Canceled`, `error.OutOfMemory`, `error.WouldBlock`, storage/process/network errors. They unwind with `defer`/`errdefer`; cancellation is scoped to a task and must not be swallowed.
2. **Domain outcomes** are values: a turn outcome (`final_reply`, `context_full`, `provider_error`, ...), a tool outcome (`ok`, `tool_error`, `denied`), a permission decision (`allow`/`ask`/`deny`), or a race result. These are expected states, not exceptional failures.
3. **Diagnostics** are typed values with stable codes and bounded detail: provider failures, validation errors, process errors, auth failures. Formatting into user text happens at the interface boundary (`formatFailure`) and may include remediation hints. The engine and journal store codes/details, so language and presentation can change without changing behavior.

```zig
pub const ErrorCategory = enum {
    invalid_input, not_found, conflict, unauthorized, forbidden,
    unavailable, timeout, rate_limited, canceled, protocol,
    storage, resource_exhausted, internal,
};

pub const Diagnostic = struct {
    category: ErrorCategory,
    code: []const u8,          // stable machine code, e.g. "provider.context_overflow"
    message: []const u8,       // short neutral description
    retryable: bool = false,
    retry_after_ns: ?u64 = null,
    detail: ?OwnedJson = null, // redacted, bounded
    source: ?[]const u8 = null,
};
```

### 11.2 Provider failures and recovery table

The original code recognizes failures through status codes, provider error codes, and text matching. The redesign preserves recognition where APIs are unstructured, but first checks structured fields and keeps text matching in a dedicated classifier with fixture tests. Recovery is a table evaluated by the engine; providers do not mutate conversation state.

| Failure signal (normalized) | Classification | Default action | Preservation notes |
|---|---|---|---|
| Network failure before response; localhost connection refused | `transport` (`retryable` or `fatal_local`) | Retry with bounded/connection policy; stop after local retries | Original treats refused localhost specially (3 tries) and explains no server is listening |
| HTTP 5xx without non-retryable code | `server` | Request-layer retry; after exhaustion stream-layer only if explicitly retryable advice exists | Preserve separate request/stream budgets |
| HTTP 429 rate-limit code or Retry-After | `rate_limited` | Honor Retry-After, else exponential backoff+jitter; budgeted | Original retries 429 only for rate-limit codes/advice |
| 401 with ChatGPT credential | `auth` | Force one token refresh, then retry once through auth flow | Never refresh-loop indefinitely; API-key 401 is terminal unless auth policy says otherwise |
| 400 invalid edited transcript | `rejected` + `edited_pending` | Restore last accepted snapshot; add harness note; continue | Original `transcript.last_good.json` behavior |
| 400 unpaired tool calls | `rejected` + `unpaired_calls` | Pair missing calls with error results; continue | Provider-specific placement handled by profile |
| 400 image rejected / stream image error | `rejected` + `image_input` | Replace images with redacted marker note; retry; do not retry forever | Original strips all images once and informs model |
| 400 reasoning rejected | `rejected` + `reasoning` | Strip replayable reasoning; continue | Chat may still need vendor reasoning; provider policy decides |
| Context overflow / `context_length_exceeded` | `context_overflow` | Force compaction once; if still over, stop `context_full` | Manual context edits restore real usage accounting |
| Effort rejected | `rejected` + `effort` | Terminal turn error with actionable text; no transcript mutation | Preserves validation distinction |
| Safety refusal response | `refusal` | End turn `refusal`; keep no response items or calls | Non-retryable |
| Usage limit code | `usage_limit` | End `usage_limit` with account remediation | Non-retryable |
| Empty completed response | domain condition | Retry same request without adding empty assistant turns; stop after 3 | Original throttle behavior retained |
| Response incomplete due output limit | `incomplete` | Append incomplete note; loop calls again | Output cut-off is not a model decision to stop |
| Stream ends before completion | `stream_interrupted` | Stream-layer retry within budget; provider stream may request explicit continuation | Anthropic no `stop_reason` is interrupted; Responses requires terminal event |
| Model returns invalid tool arguments | tool outcome | Return `is_error` tool result naming the problem; do not abort turn | Streamed/truncated JSON and missing required fields |

The recovery evaluator returns one action value: `retry_same`, `retry_after_auth_refresh`, `compact_then_retry`, `restore_last_good_then_retry`, `repair_calls_then_retry`, `strip_images_then_retry`, `strip_reasoning_then_retry`, `continue_without_retry`, or `stop(outcome)`. Each action has a one-shot guard where needed (overflow compaction, auth refresh, edited-transcript restore) to make loops impossible.

### 11.3 Validation and boundary errors

- Config/schema errors identify a field path and never silently reset a malformed user file.
- Tool argument errors are model-facing results (`tool_error`) with a stable code, concise explanation, and bounded received value.
- Permission denial is a tool result marked `is_error` plus a journal `permission_denied` event; it is not a provider error.
- Filesystem errors are mapped to safe user messages without leaking host paths outside the workspace unless the operation is explicitly diagnostic.
- Storage revision conflicts return `conflict`, causing the service to reload/re-evaluate rather than overwrite another process’s turn.
- Internal invariant violations are logged with context and converted to `internal` turn errors in safe builds where recovery is possible; unrecoverable process corruption aborts with last committed state intact.

### 11.4 Error resource cleanup

Every owner uses `defer` immediately after acquisition: child handles, PTY fds, temporary directories, subscription registrations, semaphore permits, and arena instances. `errdefer` is used where a partially constructed value must release transferred resources. Cancellation performs a cleanup barrier: the scheduler does not release a session lease, worktree lease, or snapshot until the canceled effect has actually returned (or its process was killed and reaped).

---

## 12. Concurrency architecture

### 12.1 Terms

- **Logical task:** an agent step, turn, racer, validation job, or UI job. Cheap state + queue entry, not an OS thread.
- **Worker:** a bounded execution slot, backed by `Io.concurrent`/Threaded concurrency (or a dedicated thread where an OS integration demands it, such as PTY reads). Workers run effects, not whole agent lifetimes.
- **Effect:** one cancellable blocking operation: a model call, a process run, a Git command, a terminal read/wait, a persistence fsync, or an optional network fetch.
- **Budget/limit:** counts and resource caps attached to global, session, turn, agent, and race scopes.

### 12.2 Scheduler behavior

The scheduler is a coordination object with owned queues and future slots. It does not expose `Io.Future.cancel` to arbitrary threads because that operation is documented as not threadsafe in Zig 0.16.

1. A logical task becomes runnable in a bounded ready queue.
2. Admission acquires a task permit for its class (for example `model`, `tool_process`, `git`, `fs`) and a global effect permit. If unavailable, the task waits without occupying a worker.
3. The scheduler starts the effect with `io.concurrent` under a configured hard concurrency limit. If `ConcurrencyUnavailable`, it waits/retries with backoff; it never falls back to inline execution for a blocking model/tool call.
4. A coordinator waits on the future and deadline/select. Completion posts a result to the owning task’s mailbox.
5. Cancellation requests set a `CancelToken` atomic and enqueue a control command to the coordinator. The coordinator calls `future.cancel(io)` on its own thread. The effect observes cancellation through its cancellation points (`io` operations returning `error.Canceled`, checks in loops), finishes cleanup, and returns. Process effects additionally receive a scoped signal/kill sequence.
6. The completion is applied on the scheduler/agent owner, never concurrently with another state transition of the same agent (single logical owner).

This preserves predictable thread counts: increasing logical agents raises queue/state memory, not one OS thread each. A default limit might be 8 concurrent model effects globally, 4 per provider, 8 process effects, and 2 Git mutations per repository; all are configurable and exposed in diagnostics.

```zig
pub const Limits = struct {
    global_effects: usize = 16,
    model_effects: usize = 8,
    model_per_provider: usize = 4,
    process_effects: usize = 8,
    git_mutations_per_repo: usize = 2,
    logical_agents: usize = 64,
    ready_queue: usize = 256,
    deadline_grace_ms: u64 = 2_000,
};

pub const TaskClass = enum { interactive_turn, model, tool, git, persistence, background };

pub const SubmitOptions = struct {
    class: TaskClass,
    priority: enum { interactive, normal, background } = .normal,
    parent: ?*CancelToken = null,
    deadline_ns: ?u64 = null,
    budget: *Budget,
};

pub const Scheduler = struct {
    // fields: ready queue, timer heap, active future slots, permits, coordinator,
    // owner thread/channel and shutdown flag; all allocation is owned by scheduler.
    limits: Limits,

    pub fn submit(self: *Scheduler, job: *Job, options: SubmitOptions) error{QueueFull, Shutdown}!TaskId {
        _ = self;
        _ = job;
        _ = options;
        return error.Shutdown; // illustrative signature only
    }

    pub fn requestCancel(self: *Scheduler, id: TaskId, reason: CancelReason) void {
        _ = self;
        _ = id;
        _ = reason; // sets atomic token and wakes coordinator; coordinator owns Future.cancel
    }

    pub fn shutdown(self: *Scheduler, grace_ns: u64) void {
        _ = self;
        _ = grace_ns;
    }
};
```

### 12.3 Cancellation tree

A cancellation tree mirrors ownership: `session -> turn -> model call/tool call/child agent/race racer`. `CancelToken` contains parent link/weak reference, an atomic state (`active`, `requested(reason)`, `completed`), and a list/queue of children managed by the coordinator. Requesting cancellation propagates downward exactly once. Completion is always awaited upward; a parent does not report “canceled” until children have cleaned up.

`CancelReason` values are domain values (`user_interrupt`, `deadline`, `budget_exhausted`, `parent_canceled`, `shutdown`, `race_lost`, `superseded`). Graceful cancellation uses cooperative `error.Canceled`; hard cancellation first sends SIGINT/SIGTERM to a tool process group, waits a short grace period, then SIGKILLs the group. On Windows the later adapter uses console control/Job Object termination.

Signals are edge triggers, not global state. The CLI installs a process signal handler that writes to a self-pipe/event queue owned by the app; the app maps SIGINT to “cancel active interactive turn,” second signal to “cancel all/quit,” and server shutdown to root cancel. No worker reads a process-global boolean that belongs to another session.

### 12.4 Mid-turn messages and ordering

- A turn has an inbox of `(text, images, origin)` entries.
- In parity mode, messages delivered while a turn runs are taken before the next model step; if the turn ends or is cancelled, untouched messages are returned to the caller/UI (original behavior).
- A proposed steering mode may append a message while a stream is active only if the provider supports it. The default remains “deliver before next step” for all three providers because the original WebSocket steering was not ported and server-side HTTP does not offer a uniform steering primitive.
- Ordering per session is deterministic: user message -> model response -> tool calls in model order -> next step. Probe-race proposals that execute read-only tools concurrently preserve call-order results when committing to conversation.

### 12.5 Backpressure and resource isolation

- Bounded queues at scheduler admission, event subscribers, tool spool writers, and HTTP request bodies; overflow policy differs by class (interactive control waits or rejects with `busy`, deltas coalesce, lifecycle events never silently drop).
- Per-session quotas: at most one running turn; one writer lease; limits on live subscribers, output spool bytes, image bytes, agents, and background suggestions.
- Per-agent/race quotas: token, cost, wall time, tool-call count, and nested-agent depth. A child cannot spend its parent’s reserved minimum unless explicitly transferred.
- Disk quotas before starting a race/worktree and periodic cleanup of canceled workspaces; quota failure is reported before side effects.
- Slow web client: if its event queue fills, close that SSE connection; the client resumes from last sequence. The turn is never slowed by a dead browser tab.

### 12.6 Graceful shutdown

1. Stop accepting new turns/connections and mark scheduler draining.
2. Broadcast root cancellation with reason `shutdown`.
3. Cancel active model futures; signal process groups; wait up to a grace deadline while still reaping children and committing interruption records.
4. Force-kill remaining process effects and close PTYs.
5. Release/cleanup race worktrees according to policy (keep winner/provisional worktrees only if explicitly requested; never delete uncommitted racer data before recording its path/patch).
6. Stop the journal writer after flushing terminal events; release session leases; detach/close subscriptions.
7. Exit with a status that distinguishes clean shutdown from failed cleanup.

---

## 13. LLM provider architecture

### 13.1 Port and decorator stack

The engine talks to `ModelGateway`, not `ProviderKind`. A gateway composes:

- provider adapter selection from the session config (`provider`);
- credential resolution (`CredentialProvider`) and auth-specific decorators;
- request/stream/connection retry policy and recovery classification;
- concurrency limit acquisition via the scheduler;
- transport selection (HTTP client, future WebSocket-only provider if added);
- trace recording (`sending` before bytes leave, stream summaries, final response).

Provider adapters expose a streaming semantic contract: `generate(view, sink) -> Response`. The function may block internally, but calls `sink` incrementally. It does not write transcript/session files and does not run tools. The caller commits `Response.items` only after completion and recovery policy; partial text is retained for interruption UX by the application, never as a provider message unless the UI decides to keep it (preserving original TUI/web stop behavior).

### 13.2 Provider profiles

All profiles implement `ProviderProfile` metadata/operations: native item conversion, user/note/tool-result constructors, open-call pairing rules, image/reasoning stripping, request body builder, stream decoder, response digest, usage normalization, and model-family capability tests.

| Aspect | OpenAI Responses (existing) | Anthropic Messages (existing) | OpenAI-compatible Chat (existing) |
|---|---|---|---|
| Default base | `https://api.openai.com/v1` | `https://api.anthropic.com` | none; required |
| Endpoint | `POST {base}/responses` | `POST {base}/v1/messages?beta=true` | `POST {api_base}/chat/completions` |
| Auth header | optional `Authorization: Bearer`; ChatGPT OAuth token only under default-host/auto rules | `x-api-key`; missing key fails before request with key instructions | optional Bearer |
| System prompt | `instructions` | top-level `system` | system message in `messages` |
| Conversation field | `input` items | `messages` roles/blocks | `messages` |
| Tools | function tools in `tools` | `{name, description, input_schema}` | `{type:function, function:{name, description, parameters}}` |
| Streaming | SSE Responses event objects | SSE message/content-block events accumulated into a message | SSE chunk deltas; `[DONE]` and/or finish reason |
| Reasoning | `reasoning.effort`, optional summary, encrypted content included; replay only with encrypted content | adaptive thinking for new models, disabled for listed old families; signatures/deltas retained; system-message capability by family | vendor fields vary: `reasoning`, `reasoning_effort`, `thinking`, `reasoning_content`, `reasoning_details`; policy by host/model |
| Tool-call assembly | output item done, ordered by `output_index` | content blocks with partial JSON input deltas | indexed delta fragments merged; vendor fields such as Gemini thought signatures retained |
| Usage normalization | native token details, cached/write counts | input includes cache read/write; maps separately | prompt/completion token details; optional provider-reported cost |
| Error/retry quirks | response.failed/error event; store=false; id stripping; session affinity | no stop_reason means interruption; refusal/stop details; 400 body re-serialized as SDK-style JSON in trace | 400 stream_options fallback; some overload codes non-retryable; model/host-specific field merge |
| Compatibility-only quirks to retain | ChatGPT refresh/401 rules, prompt cache header, output-item id removal | Claude model name extraction from gateway prefix, prompt cache breakpoint count/position, max token defaults, mid-conversation system promotion | Mistral tool ID rewrite, OpenRouter cache/session header and Anthropic cache markers, DeepSeek/Kimi interleaved reasoning policy, gateway deployment naming |

### 13.3 Request building and lossless projection

A `ModelRequestView` contains borrowed, immutable views of config, prompt, conversation snapshot, tool schemas, session ID, provider tag, and request-history hints (for example Anthropic cache breakpoints). Building the body streams JSON into a bounded writer; it does not first allocate a complete dynamic tree unless an adapter needs a small overlay. For test/trace compatibility, the exact serialized bytes are captured (or hashed/content-addressed) as the request is written.

Every adapter has two functions:

- `project(conversation) -> WireItems`, preserving extension blocks and wire overlays;
- `digest(response) -> Response`, producing canonical items plus calls/text and any wire data required for replay.

Unsupported extension blocks cause an explicit `protocol.unsupported_conversation` planning error before sending, rather than silent data loss. Switching provider on an existing session is therefore not implicit. Existing sessions pin provider/base/credential environment on resume, as the original does for provider/base/key env flags; an explicit proposed migration command may project only when all items are representable.

### 13.4 Streaming and cancellation

`llm/sse.zig` is an incremental parser with explicit limits: CR/LF handling, comments, multi-line `data`, `event` field, final event at EOF, and a maximum frame size. Provider decoders are state machines fed complete SSE events:

- Responses: collect `response.output_item.done` by output index; terminate on completed/incomplete; errors on response.failed/error.
- Anthropic: require `message_start`; accumulate content blocks/deltas (text, thinking, signatures, tool JSON, citations, compaction blocks), `message_delta` stop/usage; require a stop reason and terminal event as the original does.
- Chat: accumulate text/reasoning/tool-call fragments by index; merge vendor extras; terminate on `[DONE]` or finish reason; if server ignores `stream=true` and returns JSON, validate a complete message.

Cancellation is observed by the HTTP reader returning `error.Canceled` and by explicit checks between events. The scheduler requests cancellation of the enclosing Future; the provider closes the response body and connection. A partial digest is not committed automatically. The application may preserve already-emitted text for an interrupted interactive turn using provider `saidItem`, as existing tests require.

### 13.5 Retry layers and budget accounting

Retry policy is a pure function of normalized failure, attempt counters, config, and elapsed wait:

- `request_max_retries`: pre-response retryable HTTP/network failures.
- `stream_max_retries`: post-response/stream failures and rate-limit responses.
- connection policy: lost connections can be retried until cancellation if `unbounded_connection_retries`; localhost refused connection stops after the local bound.
- `retry_budget_s`: caps accumulated sleep, not request duration.
- Backoff uses capped exponential delay + jitter from injectable clock/random; `Retry-After` delta/date overrides when present.
- Throttle counters track waits/time for 429/5xx.

The retry decorator emits `retry_scheduled` with layer, attempt, max, wait, reason, status, and retry time. It calls a `Scheduler.sleep` that is itself cancellable, so shutdown never waits for a long backoff. Idle timeouts are separate: a watchdog cancels the request Future when no stream bytes/events arrive for `stream_idle_timeout_ms` (default 300 s), then classifies as stream interruption for the outer policy. Transport timeouts and idle timeout errors remain distinguishable.

### 13.6 Credentials and provider boundaries

The provider receives only a resolved authorization material (Bearer token/API key header) and a `chatgpt` boolean for profile differences. `auth` decides:

1. `ZHAND_API_KEY` session override when set;
2. ChatGPT sign-in only for the default Responses host under `auto`/`chatgpt` with no conflicting key/gateway;
3. otherwise the configured env variable or saved key;
4. otherwise no Authorization where permitted (gateway/local).

It refreshes an expiring ChatGPT token before the request and allows one forced refresh after 401. Tokens are `Secret` values; trace bodies must never contain Authorization headers, and logs/events never include keys. Full OAuth details are in §19/§21.

### 13.7 Provider tests

Each adapter has three layers of tests:

1. **Golden serialization tests:** typed conversation/tool/config -> exact request JSON (with compatibility ordering where required), including all three providers and vendor profiles.
2. **Stream decoder tests:** recorded SSE split at every line/byte boundary in stress cases, multi-line data, terminal events, partial tool JSON, failed streams, missing terminals, usage deltas, thinking signatures, and unknown extensions.
3. **Fake server integration:** real HTTP over loopback with the Zig transport, asserting headers, body, retries, 401 refresh, 400 repair triggers, Retry-After, connection drop, idle timeout, and cancellation. No real API credentials are used.

---

## 14. Agent runtime design

### 14.1 Agent state machine

An agent instance owns a `SessionHandle`, config snapshot, optional role/definition/budget (proposed child agents), inbox, and a single logical state. Turns are state-machine runs under the scheduler; a model call or tool call is an effect, not a blocking method that owns the UI thread.

States: `idle`, `preparing_turn`, `waiting_for_effect` (model/tool/compaction/approval), `applying_result`, `cancelling`, `stopping`, `terminal/closed`. Only one transition runs at a time for an agent. Events are emitted after state/snapshot commit or as stream deltas; never from inside a provider parser directly to a UI.

### 14.2 Agent execution lifecycle

```mermaid
sequenceDiagram
    autonumber
    participant User as Interface / Caller
    participant Svc as Session and Turn Service
    participant Eng as Agent Engine
    participant Store as Session Store
    participant Sched as Scheduler
    participant LLM as Model Gateway and Provider
    participant Tools as Tool Pipeline
    participant Ev as Event Bus and Journal

    User->>Svc: submit(text, images, options)
    Svc->>Store: acquire lease and load latest snapshot
    Svc->>Eng: begin turn with owned input
    Eng->>Eng: repair missing pairs, apply notes, validate config
    Eng->>Store: append user item and commit snapshot
    loop model step until stop condition
        Eng->>Eng: check limits, inbox, transcript edits, progress
        opt compaction threshold reached
            Eng->>Sched: schedule summarization effect
            Sched->>LLM: summary request
            LLM-->>Eng: summary response
            Eng->>Store: archive old items and commit compacted snapshot
        end
        Eng->>Sched: schedule model effect with snapshot handle
        Sched->>LLM: generate(request view, sink, cancel token)
        LLM-->>Ev: semantic stream deltas
        LLM-->>Eng: final response or typed failure
        alt failure has recovery action
            Eng->>Eng: repair, compact, strip, restore, or stop
        else completed or incomplete response
            Eng->>Store: commit assistant items and usage
            alt safety refusal
                Eng->>Ev: turn finished refusal
            else tool calls present
                loop calls in model order or approved safe parallel group
                    Eng->>Tools: execute call with scoped context
                    Tools-->>Ev: approval or progress events
                    Tools-->>Eng: tool result
                    Eng->>Store: append result and commit
                end
                Eng->>Eng: apply transcript edits, notes, status line
            else no tool calls
                Eng->>Ev: turn finished final reply
            end
        end
    end
    Eng->>Store: release turn resources, keep session lease policy
    Eng-->>Svc: TurnOutcome
    Svc-->>User: final result and ordered events
```

### 14.3 Turn preparation

For parity, preparation order matters:

1. Acquire session lease; resolve any concurrent writer conflict before mutation.
2. Load state/recover prior crash; repair unanswered calls for a resumed session.
3. Synchronize external edits if a newer revision/hash exists; if invalid v1 edit, keep prior snapshot and queue a harness note.
4. Apply queued notes, optional context block on fresh session, user content, pending inbox messages according to mode.
5. Commit the new snapshot before the model call so a crash leaves a valid requestable state.
6. Determine token estimate/fingerprint and compaction need.

For a fresh session, the system prompt is loaded once from `prompt.md`; project/global context is assembled as part of the first user message as in `session::context_block`. System-prompt edits on disk are loaded at start; runtime reload policy is explicit (new session or reload command), not an accidental read every step.

### 14.4 Step algorithm and stop conditions

```text
step(agent):
  if cancelled -> cancel turn, close open calls if requested, outcome interrupted
  if turn >= max_turns -> outcome max_turns
  if cost >= max_cost_usd -> outcome max_cost
  adopt transcript edit if safe
  deliver notes and pending inbox messages in defined order
  increment turn
  if not overflow_compacted: maybe compact by threshold
  if cost now over -> outcome max_cost
  emit model_call
  response = await model call with recovery actions
  on terminal failure action -> outcome provider_error / needs_login / refusal / usage_limit / context_full
  commit assistant items, account usage, reset delta estimates
  if refusal -> outcome refusal
  if completed response has no items/text/calls -> empty retry up to 3, then outcome empty_replies
  append incomplete note if incomplete
  for each call -> execute/append result (cancellation may interrupt; record absent results)
  adopt mid-turn text edit, append notes/status
  commit snapshot and meta
  if no calls and not incomplete -> outcome final_reply
  otherwise next step
```

The original stops on context/usage/cost conditions before or after calls; acceptance tests pin exact event/order/status behavior. The new engine keeps a table-driven `TerminationPolicy` so the UI can display the same v1 statuses and the scheduler can enforce stricter proposed budgets without changing the core loop.

### 14.5 Recoverable failure handling inside a turn

Recovery is not an exception handler hidden in a provider. `recover` receives `ModelFailure` plus failure context (was snapshot externally edited? was this overflow already compacted? auth refresh already tried?) and returns an action. The engine performs the action transactionally:

- **Compaction/restore/repair** creates a new candidate conversation, validates it, commits or discards atomically, and emits the corresponding journal/event record.
- **Strip images** replaces provider image blocks with a text marker and keeps image file artifacts; the note tells the model not to reattach blindly. A policy may instead stop for user intervention in stricter permission profiles.
- **Strip reasoning** removes only replayable reasoning blocks per provider capability; encrypted reasoning needed for continuity should trigger a provider-specific warning.
- **Retry** does not append a duplicate user message. The turn counter remains the model-step counter used for `max_turns`.

### 14.6 Tool-call lifecycle within the agent

Calls from one response execute sequentially in the order emitted by the model, matching original behavior. The model may emit several calls in parallel; this does not automatically make tools run concurrently. Proposed opt-in parallel execution is limited to tools marked `parallel_read` and is described in §15. Regardless of execution mode, tool results are appended in deterministic call order, each call receives its own ID/arena, and a cancellation closes every still-open call with an interrupted error result before turning control back to the user.

### 14.7 Streaming, partial replies, and interruption

- Deltas are published immediately as semantic events; the final response commit occurs only after a terminal stream event.
- If the user interrupts an interactive turn while assistant text has streamed and the response was not complete, the application may preserve the text as an assistant item (original TUI/web behavior). Headless cancellation records interruption/absent tool results and returns status `interrupted`/exit 130 behavior as appropriate.
- On completed stream followed by cancellation before tools finish, the assistant items remain; unfinished calls get `[interrupted by the user before this finished]` results during interruption repair.
- Closing an interrupted turn is idempotent. A repeated cancel signal escalates from graceful to forced shutdown but does not append duplicate tool results.

### 14.8 Engine boundary

The engine accepts and produces domain values. It does not read terminal dimensions, write ANSI, emit JSON directly, construct URLs, know about HTML exports, or spawn child processes except through `ToolPipeline`. Its only outputs are snapshot commits, journal/domain events, outcomes, and requests for effects through the scheduler. This is the seam that permits headless, TUI, web, multi-agent, race, and future A2A callers to share behavior.

---

## 15. Tool execution architecture

### 15.1 Existing versus proposed

**Existing:** one model tool, `bash`, plus human-only web workbench actions and an MCP CLI reachable through bash.

**Proposed:** a composable `ToolRegistry` with typed descriptors and the following model-visible built-ins: `read`, `write`, `edit`, `ls`, `glob`, `grep`, `git_status`, `git_diff`, `git_commit`, plus later `websearch`/`webfetch`. These are typed, permission-aware front ends over the same filesystem/process/VCS capabilities. They do not replace `bash`; the prompt still emphasizes `bash` for arbitrary work. Each addition must have parity-neutral tests and a prompt/tool-budget rollout.

| Tool | Status | Capability | Default permission class (proposed) |
|---|---|---|---|
| `bash` | Existing, preserve | Arbitrary process in workspace | Process; ask/deny/allow by policy; never falsely path-confined without OS sandbox |
| `read` | Proposed | Read bounded file ranges, detect binary | Read within root; deny outside/symlink escape |
| `write` | Proposed | Atomically create/replace file within root | Workspace write; ask/allow by mode |
| `edit` | Proposed | Exact/replace patch hunks with precondition hashes | Workspace write; reject stale hash/ambiguous match |
| `ls` | Proposed | Bounded directory listing | Read |
| `glob` | Proposed | Bounded filename pattern search | Read |
| `grep` | Proposed | Literal/NFA-subset regex search over bounded files | Read |
| `git_status` | Proposed | Hardened read-only Git status | Read + VCS |
| `git_diff` | Proposed | Read-only diff in workspace/worktree | Read + VCS |
| `git_commit` | Proposed | Commit staged/allowed changes | VCS mutation; approval or explicit mode |
| `websearch` | Proposed, later | Search provider HTTP API | Network; approval + provider allowlist |
| `webfetch` | Proposed, later | Fetch URL with SSRF/size/type controls | Network; domain policy, no raw localhost by default |
| MCP tools | Existing client, proposed exposure | External server-declared capabilities | Per-server + per-tool rules; untrusted descriptors |

### 15.2 Registry and descriptors

The registry is built at app startup from compiled built-ins and (proposed) MCP catalogs. A descriptor owns its name, description, schema, and handler vtable. Registration validates unique names, JSON-schema subset, size limits, and capability metadata. Tool schemas are projected to each provider’s tool format by `conversation`/provider profiles; the canonical schema uses JSON Schema object/properties/required/additionalProperties and simple scalar types, enums, arrays, and descriptions.

The registry snapshot is immutable during a turn. A newly connected MCP server or user command cannot change tool availability mid-call; the next turn sees the new registry revision and records it in the prompt/request fingerprint.

### 15.3 Tool execution lifecycle

```mermaid
sequenceDiagram
    autonumber
    participant Eng as Agent Engine
    participant Exec as Tool Executor
    participant Val as Validator
    participant Perm as Permission Engine
    participant Appr as Approval Broker and UI
    participant Hook as Lifecycle Hooks
    participant Impl as Tool Implementation
    participant Proc as Process / FS / VCS
    participant Res as Result Normalizer
    participant Store as Session Store

    Eng->>Exec: dispatch(call, snapshot, context)
    Exec->>Val: parse JSON and validate schema
    alt invalid arguments or unknown tool
        Val-->>Exec: tool_error with bounded explanation
    else valid
        Exec->>Perm: decide(tool, normalized args, root, budgets)
        alt deny
            Perm-->>Exec: denied
        alt ask
            Exec->>Appr: request approval bound to call digest
            Appr-->>Exec: approved / denied / timed out / cancelled
        else allow
            Perm-->>Exec: allow
        end
        Exec->>Hook: pre_tool event
        alt blocking hook rejects
            Hook-->>Exec: denial reason
        else allowed to run
            Exec->>Impl: execute(typed args, ToolContext, cancel token)
            Impl->>Proc: scoped operation
            Proc-->>Impl: output/status or error
            Impl-->>Exec: raw result
            Exec->>Res: bound, redact, truncate, spool, serialize
            Res->>Store: persist artifact reference and metadata
            Exec->>Hook: post_tool event
        end
    end
    Exec-->>Eng: ToolResultValue marked ok/is_error/denied/cancelled
    Eng->>Store: append provider tool result in call order
```

### 15.4 Validation and argument ownership

Validation is two-stage:

1. **Wire shape:** arguments text must parse as a JSON object; required fields/type checks produce a model-correctable error.
2. **Domain normalization:** the tool converts JSON into its typed arguments in the call arena and enforces ranges (timeouts 1..86400 s, output limits, path forms). Paths remain relative/validated through `WorkspaceRoot`, not canonicalized by string equality alone.

The original `bash` behavior is retained: missing/empty command or invalid timeout yields a tool error and does not run; a numeric/numeric-string timeout is accepted where original compatibility requires it; unknown tools return an explicit error result; parsing/timeout failures never crash the turn. `description` remains required in the model-facing schema even though execution only needs `command`, because it drives human-readable UI/approval text.

### 15.5 Execution context

`ToolContext` contains only capabilities and metadata the tool may use:

- session/agent/turn IDs and workspace capability root/worktree lease;
- permission policy snapshot and approval state (approved calls carry a decision digest);
- process runner, filesystem view, VCS view, hook runner, clock, redactor;
- output spool directory and configured limits;
- cancellation token and deadline;
- budget counters;
- an event sink for progress (borrowed; executor owns actual event publication).

Tools never receive the full `Agent`, UI handle, server hub, or global config map. This prevents a tool from mutating the conversation behind the engine’s back and makes race isolation (different workspace root/session/mailbox) enforceable.

### 15.6 Bash tool details

The parity bash implementation preserves the original operational contract:

- choose `bash` from PATH, fallback `sh`; invoke `-lc` with the command;
- working directory is the configured workspace root (validated capability root for proposed sandboxed modes);
- environment starts from the inherited env filtered by `shell_environment_policy`; `FREEHAND_SESSION` is set; credentials are excluded by default where policy is active; no stdin (null);
- child is placed in its own process group/session; combined stdout/stderr goes to a unique spool file per turn/call;
- default timeout from `bash_timeout_s` (120 s), per-call 1..86400 s override; timeout/cancel terminates the whole process group (TERM then KILL grace in the new design; original sends SIGKILL directly);
- pre-hook can block; post-hook receives command/exit/duration; hook failures never fail an otherwise successful tool turn;
- output is returned as middle-truncated text plus `[exit N, Xs]` or `[killed after Ns timeout]`; Linux direct execution of shebang scripts rarely exposes non-UTF-8 safely, so lossy UTF-8 conversion remains for compatibility.

Migration note: original kills immediately with SIGKILL on timeout/cancel. The redesign's TERM-then-KILL grace is an intentional reliability change; a compatibility setting can restore immediate SIGKILL if byte-level behavior matters. Tests cover both and document the default decision.

### 15.7 Output normalization, artifacts, and errors

- Full output is always spooled before truncation. The model result includes a bounded preview and, when relevant, a reference path under `log/outputs/` (which the model can read with bash/read).
- Truncation is middle-oriented to keep beginning and ending; character (Unicode scalar) counts follow original semantics, not byte counts, with an additional byte cap.
- Structured metadata (`exit_code`, `duration_ms`, `signal`, `truncated`, `spool_path`, tool-specific fields) is separate from text shown to the model. Providers that only accept string tool results receive the formatted text; future APIs may receive structured content.
- A tool failure (non-zero exit, missing file, denied permission) is normally a **successful execution with `is_error=true`** so the model can react. Engine faults (OOM, internal invariant) abort/recover the turn.
- Secrets: tool output passes through `Redactor` before journal/log persistence when registered secret values are known. Redaction is best-effort for arbitrary transformations; permission policy should avoid exposing secrets to commands in the first place.

### 15.8 Parallel tool execution (proposed)

Default remains sequential. With an explicit session policy (`parallel_tool_calls` already controls whether the model may emit multiple calls; execution is separate):

- Only calls marked `parallel_read` (read, ls, glob, grep, git_status/diff) may overlap, bounded by the tool scheduler limit.
- Calls with workspace writes, processes, approvals, or external side effects stay in model order and form barriers.
- Results are buffered by call index and appended in original order; events can show live progress with call IDs.
- A permission decision for one call never authorizes another; approval prompts are serialized in UI even if decisions are cached for identical normalized calls within the same turn.

### 15.9 Hooks and lifecycle events

Lifecycle names: `session_start`, `pre_tool`, `post_tool`, `post_turn`, plus compatibility aliases for `on_session_start`, `pre_bash`, `post_bash` mapped to the general hooks for the bash tool. Hook definitions come **only** from trusted global config (and later an explicitly trusted project policy), never from model/tool arguments. Hooks receive a bounded JSON event on stdin and execute under the process runner with a timeout; stdout/stderr are capped. A blocking `pre_tool` non-zero exit denies the tool and returns its bounded message as the reason; observer hooks are fire-and-forget bounded effects and cannot fail a turn.

### 15.10 MCP integration

The existing MCP CLI/daemon remains for compatibility. Proposed first-class integration:

- On session start, configured servers are connected according to policy; tools are imported into the registry under a namespaced name (`mcp__<server>__<tool>` or an equivalent unambiguous scheme) with their JSON schema and descriptions recorded as untrusted data.
- Listing/handshake is bounded and cached per server/config revision; failed servers do not block a session unless required by policy.
- Every MCP call is a tool call through the same validator/permission/approval/spool/redaction pipeline. The server process lifetime may be per-call, persistent daemon, or streamable HTTP as existing.
- MCP tool descriptions are shown to the model but cannot grant themselves permissions; changes to server/tool definitions require a new registry revision and are audited.
- Image/resource results are saved to files and represented as artifact references; text/structured content is bounded. Protocol errors become tool errors with server/tool names, not raw stack traces.

---

## 16. Context and session management

### 16.1 Context assembly

Context is assembled deterministically from typed inputs before each request:

1. **System prompt:** session `prompt.md` (default plus interactive suffix when applicable), placeholder expansion (`transcript_path`, provider image part), optional progress policy.
2. **Tools:** registry snapshot projected to provider format.
3. **Conversation:** immutable snapshot items in provider projection.
4. **First-message context block (fresh session):** `<environment>` (cwd, OS, shell, date, git root), personal `AGENTS.md`, trusted project `AGENTS.md`/`CLAUDE.md`, `<skills>` list, MCP usage note.
5. **Pending inputs:** queued user messages and images taken before the next model call.
6. **Harness notes:** config errors, progress reminders, status line, repair/recovery notices, transcript-edit acknowledgements. Provider profiles decide whether notes are developer messages, user messages, or system-role messages supported by model family.
7. **Compaction state:** summary prefix and retained tail if compaction has run.

The builder returns an owned `ContextPlan` (prompt text, note placements, preview of context fragments) and a `RequestView` borrowing it plus the conversation snapshot. The plan is bounded by per-source limits (for example 40,000 characters per instruction file, skills prefixed to 8,000 bytes/definitions). Files are read through the workspace capability layer; untrusted-project gating is a policy decision recorded in the plan, not a hidden condition inside prompt formatting.

### 16.2 Token accounting

Two levels are retained from the original design because they solve real problems:

- **Estimate:** text characters/4 (with explicit rules for images and omitted fields), tool schemas and prompt included. Estimates are for thresholds before a real call and for edits, never reported as exact usage.
- **Baseline:** after each real response, store `{count, prefix_fingerprint, request_fingerprint, tokens}` where `tokens` is actual input tokens and fingerprints cover the conversation prefix/request shape. Current context estimate = real baseline + estimate of items appended since, as long as prefix and request fingerprints still match; otherwise estimate everything.

Fingerprints are SHA-256 over a canonical, sorted-key serialization of the typed/projected content. To avoid hashing giant image bytes each step, image identity uses stored content hash and metadata. Usage accounting distinguishes input, cached input, cache writes, output, reasoning, latency, cost, and unknown-cost state. Costs use per-token rates (built-in/catalog/session override), including long-context or cached/write rates where modeled; provider-reported cost is fallback.

### 16.3 Compaction pipeline

Compaction is a session operation callable automatically (threshold/overflow) or manually:

1. **Decide:** if disabled or below threshold, no-op. Threshold = min(configured threshold, context window - reserve), default reserve 16,384, keep-recent 20,000. No threshold exists when window is unknown and no explicit threshold is set.
2. **Prepare:** locate the oldest valid cut keeping roughly recent tokens, at a user-turn/assistant boundary, never inside a call/result run; if a turn must be split, summarize the early task portion separately. Identify an existing summary prefix so repeated compaction can build on it.
3. **Summarize:** issue one or more tool-free model requests with a dedicated system prompt, bounded output, same credentials but no user tools; require a completed response with non-empty text and no tool calls/refusal. On failure, emit `compaction_failed` and leave history unchanged.
4. **Validate:** construct replacement summary item + retained items; reject empty/non-reducing summaries; verify structural validity for provider.
5. **Commit with concurrency check:** archive original items to `log/outputs/compaction-...json`; if the transcript was externally edited while summarizing, keep the edit and abort replacement; otherwise write trace edit, clear request history/compaction baseline, set edited-pending until API acceptance, commit snapshot/meta/event.
6. **Account:** summarization calls count toward tokens/cost/model calls and trace under purpose `compaction`; event reports before/after estimates, item counts, archive path, and reason (`threshold`/`overflow`).

Compaction is separated from the agent engine into `agent/compaction.zig`; the engine calls it at defined points. A compaction request never runs tools and cannot recursively compact. If user policy disables compaction, overflow yields `context_full` as before.

### 16.4 Transcript editing API

The file remains a public context interface for v1 compatibility. The typed internal path has stricter semantics:

- Store current committed file digest and revision. Before model calls and after tool calls, compare disk digest. If unchanged, do nothing.
- If changed, read a bounded snapshot under the edit arena. Parse v1 shape (`{"items":[...]}` or bare array if compatibility requires) into candidate canonical items. Preserve items appended in memory since the saved index as a tail only when they are not already represented (original heuristic).
- Validate that the edit does not create an unanswerable structural state unnecessarily; allow images/reasoning/wire extensions to be added through the documented format.
- Compute item/token/image deltas and a typed diff (added/removed/changed, image views) for journal/event/trace.
- Commit a new snapshot with `edited_pending=true`; mark `transcript.last_good.json` acceptance only after a successful model call. On relevant 400, restore last good and append a harness note; if the file changed concurrently after the request started, do not overwrite the newer edit; report conflict.
- If parsing fails, keep the previous conversation and record a note; do not repeatedly retry parsing the same bad bytes.
- Only one writer may commit edits at a time (session lease). A tool may modify the file while a model call is in flight; its bytes are adopted before the next call/commit. The snapshot used by the in-flight call is immutable and unaffected.

### 16.5 Session layout and compatibility

The default store keeps the FreeHand-compatible session directory under `$FREEHAND_HOME/sessions/<id>/`:

| File/dir | Source of truth | Owner/format | Notes |
|---|---|---|---|
| `session.json` | Session metadata | Owned JSON, v1 keys preserved | id, cwd, project, created, interactive, optional title/flags |
| `config.json` | Effective session config | Preserved JSON map with typed known fields | Unknown keys retained; compatible formatting in v1 |
| `prompt.md` | System prompt | UTF-8 text | Loaded at start/reload; placeholders expanded in memory |
| `task.md` | Headless initial task | Text | Contains context block + task for `runtime`/headless |
| `transcript.json` | Committed conversation | Provider projection via v1 codec | Atomic write; digest/revision tracked in state |
| `messages.json` | Human-turn records for rewind/undo | Append-only JSON array in v1 | Proposed v2 event log can rebuild it; v1 writes remain for compatibility |
| `log/journal.jsonl` | Audit/export source | Append-only JSONL | Typed event -> v1 journal mapping |
| `log/outputs/` | Tool outputs, compaction archives | Files | Never loaded wholesale into context |
| `log/result.md`, `log/harness.log` | Last outcome/activity log | Derived/presentation | Rebuildable where possible |
| `.state/meta.json` | Counters/status/IDs/hashes | Atomic owned JSON | v1 fields preserved; v2 fields add revision/agent/race pointers |
| `.state/transcript.last_good.json` | Last accepted snapshot | Atomic copy | Restore source on rejected edit |
| `.state/session.lock` | Lease | OS advisory lock + owner info | Held for a running turn/session writer |
| `.state/workbench.json` etc. | UI/tool sidecars | Versioned | Older readers ignore unknown files |
| `.state/v2/events.jsonl` | Proposed v2 structured event log | Append-only | Optional until v2 features used; can rebuild v1 journal export |
| `.state/v2/agents/`, `races/` | Proposed multi-agent/race state | Versioned sidecars | Never required by v1 single-agent reader |
| `$FREEHAND_HOME/trace/<id>/` | Request call trace | Content-addressed immutable objects + index | Outside session, excluded from model view |

### 16.6 Atomicity, leases, and recovery

The v2 store fixes the original’s uneven write guarantees:

- **Atomic replace:** write temp file in the target directory with unique name, write fully, fsync file, rename, fsync directory (where supported). Modes are set before rename (0600 for credentials/secrets). No reader sees partial JSON.
- **Lease:** one writer holds an exclusive OS lock for a turn/session mutation. The lease records generation/PID/start time for diagnostics. Read-only UI queries use immutable snapshots, not partial files. On platforms where advisory locks are weak, use an additional lock file/sidecar with atomic create semantics where appropriate.
- **Revision/CAS:** every committed mutation increments revision and records parent revision/hash. A stale writer gets `conflict` and reloads; it does not overwrite a newer transcript/title/config. This closes the title/messages/config direct-write races.
- **Journal:** records are appended as complete newline-delimited JSON; flush/fsync policy is explicit (audit-grade for terminal events, batched for deltas). Truncated trailing JSONL line is ignored/quarantined on recovery, not fatal.
- **Recovery algorithm:** load meta/snapshot; if meta says running or lock is stale, mark interrupted/error with `last_error.txt` details; load transcript if valid else last-good; hash/reconcile; pair open calls with a no-result/interrupted marker; restore pending notes/inbox where safe; emit recovery event. Never execute a tool merely because a call was open.
- **Fork:** under the destination lease, copy the committed snapshot/config/prompt, relevant history/log/snapshots, clear running status and IDs that imply ownership, reset transient agent/race sidecars, and title as branch. No pointer is shared between fork and source cwd session locks.
- **Deletion:** user confirmation in CLI/web where original asks; delete session plus its trace; proposed race cleanup refuses if worktree/process leases are active.

### 16.7 Search, export, and reconstruction

Exports and timelines reconstruct from journal + transcript + spool files as original; v2 events map to the same export model so goldens can match v1 output. Timeline parsing should not rely on regexing human log text; use structured journal fields and tolerate legacy lines. Stats remain a separate read-only aggregator over known external usage layouts. Session search is bounded and streams files; it is not a reason to introduce a database.

---
## 17. Multi-agent orchestration (proposed)

> This subsystem does not exist in the reference tree. It is an architectural extension designed to reuse the single-agent engine and scheduler, not a second runtime. Single-agent parity does not depend on it.

### 17.1 Model and vocabulary

- **Agent definition:** an immutable template: role/instructions, model/provider profile, allowed tools and permission scope, context policy, default budgets, maximum nesting depth, and output contract. Definitions come from built-in orchestrator roles, trusted config, or a workflow.
- **Agent instance:** one logical actor with its own `AgentId`, parent/children links, immutable input snapshot/message, conversation, inbox/mailbox, budget ledger, cancellation token, workspace binding, and event stream namespace.
- **Task:** the unit a parent delegates; it has objective/input, input artifact references, expected output/result schema, deadline, and budget grant.
- **Result:** terminal outcome plus owned output content/artifacts, usage/cost, changed-file manifest, validation report, and reason for failure/cancel.
- **Mailbox:** bounded, typed messages between an agent and its parent/children. Messages are copied/owned; no shared mutable conversation pointers.
- **Workspace binding:** workspace root/worktree plus optional read-only overlays and exclusion rules. Agents do not inherit ambient CWD; their root is explicit.

An agent is not an OS process or OS thread. It is a scheduled state machine. Its lifetime may span many model/tool effects, but it executes only when scheduled.

### 17.2 Orchestration patterns

1. **Subagent delegation:** a parent calls a proposed `spawn_agent` orchestration operation (or workflow invokes it) with a definition, task, budget, and isolation mode. The parent may continue, wait, or collect later. The child cannot access the parent’s unshared conversation except the explicitly constructed task context.
2. **Fan-out/fan-in:** a coordinator spawns N children over a list, with per-child budgets and a global cap; results are collected in submission order or as they complete, depending on policy. Failures return partial results and typed reasons, not exceptions.
3. **Race:** a specialized fan-out with isolated workspaces, objective checks, judging, and exactly one selected patch (§18).
4. **Workflow/team:** later deterministic/condition-driven orchestration over these primitives. No autonomous recursive “agent swarm” by default.

### 17.3 Spawn and lifecycle

```text
requested -> admitted -> starting -> ready/running_step -> waiting_effect
          -> waiting_child -> completed
          -> failed | canceled | timed_out | budget_exhausted
```

Spawn validation before admission:

1. Caller has orchestration capability; depth (`parent.depth + 1 <= max_depth`), child count, and total-agent caps are respected.
2. The definition’s tools/permissions are intersected with the parent’s effective permissions by default; a child cannot gain capabilities by spawning. A trusted workflow may grant an explicit subset from the top-level policy, never from the model’s message.
3. A budget is allocated from the parent’s remaining budget (or pre-reserved by the orchestrator). The child ledger is created; costs and token usage roll up to ancestors exactly once. No child can borrow unallocated ancestor budget.
4. Workspace binding is chosen per policy: shared read-only snapshot, isolated copy/worktree, or a dedicated session-owned workspace. `workspace_write` requires exclusive ownership of that root; two agents never freely write the same tree unless a policy explicitly allows and then VCS/snapshot coordination is outside the agent runtime.
5. A child conversation starts fresh with a system prompt/context built from its definition and task; it receives selected input artifacts/digests, not a copy of the parent’s chain-of-thought or credentials.
6. The child is registered in the event tree and cancellation tree before its first step, so cancellation/shutdown can always find it.

On completion, the manager snapshots the result, releases or transfers workspace ownership per policy, cancels any remaining children (nested agents do not outlive a completed/failed parent unless explicitly detached with a new top-level owner), releases budget reservations, and notifies the parent mailbox. Terminal records are retained in the session/race journal for audit even after conversation context is discarded.

### 17.4 Communication and result transfer

- **Parent → child:** spawn task and later mailbox messages. Inputs are immutable artifacts (`ArtifactRef` with media type, digest, size, and path/token) or bounded inline text. A message cannot mutate the child’s permissions/budget except a monotonic decrease (cancel, reduce budget).
- **Child → parent:** status/progress summaries, questions (bounded, optional), and final `Result`. Raw tool logs are not streamed into the parent context by default; the parent receives a concise summary plus artifact references. The orchestrator/UI can inspect full traces separately.
- **Cancellation:** flows parent → children. A parent’s cancellation does not require a child message round trip; the manager propagates cancellation tokens through the scheduler and waits for cleanup before reporting the parent’s terminal state.
- **No direct sibling mutable state.** Siblings communicate only through the parent/orchestrator or an explicit artifact/mailbox passed by policy. This avoids lock-order bugs and makes race judging blind.

### 17.5 Isolation dimensions

| Dimension | Mechanism | Failure prevented |
|---|---|---|
| Conversation/context | Each agent owns a separate snapshot/arena; task inputs are copied/ref-counted | Prompt/context corruption across agents |
| Events | Namespaced stream (`agent_id`, parent path, seq) with parent rollups | UI ambiguity and lost cancellation |
| Workspace | Read-only snapshot, separate directory copy, or Git worktree per writer | Concurrent edits overwriting each other |
| Tools/permissions | Effective policy subset; child tool registry filtered; approvals bound to child/call | Privilege escalation by delegation |
| Process lifecycle | Process effects carry agent/turn IDs; cancellation kills owned groups | Orphans and runaway commands |
| Budget | Hierarchical ledgers with reservations and atomic consumption | One agent exhausting shared funds |
| Scheduler | Per-class/per-provider limits and fair queueing | Starvation/deadlock/thousands of threads |
| Secrets | Resolved only inside auth adapter per request; never copied into task/result by default | Cross-agent credential leakage |
| State/persistence | Child sidecar records under session namespace; terminal result persisted by manager | Partial/cross-wired recovery |

### 17.6 Scheduling, fairness, and deadlock avoidance

The manager submits only runnable steps/effects. When a parent waits for children, it is removed from the ready queue and holds no worker or effect permit. Child completion wakes the parent through the mailbox. The scheduler uses:

- weighted fair queues by priority/class, with interactive user turns ahead of background fan-out;
- max-active effects per provider/tool to respect rate limits and machine resources;
- a global cap on logical agents (default 64; configurable), separate from effect limits (default 16);
- reserved slots/permits for interactive work so a 60-agent fan-out cannot make the terminal unresponsive;
- timeout and cancellation on waits; no unbounded join on a child that may itself wait for a permit.

Deadlock cases are prevented structurally: task admission happens only when a permit or a queue position is available; waiting for children does not consume execution permits; child budget is reserved before spawn; nested spawns cannot exceed depth/cap. If an optional operation must wait synchronously for another effect, the scheduler checks for dependency cycles using parent/child and wait-for edges and returns `orchestration.deadlock` rather than hanging.

### 17.7 Failure recovery

- A child failure is a normal `Result.failure`; the parent decides whether to retry, branch, or fail based on workflow policy. Automatic retries are budgeted and at most the model/tool idempotence policy allows.
- Cancellation is graceful then hard; a canceled child with a workspace write records its uncommitted state/patch so the parent can decide cleanup. Cleanup failure marks the result `cleanup_failed` and keeps the workspace path instead of deleting evidence.
- Manager restart (daemon/server) reloads sidecar agent/race records: agents that were “running” become `interrupted` and their open calls are repaired; no agent automatically resumes execution without an explicit workflow policy. Proposed resumable tasks must be idempotent at the tool/worktree level.
- A parent crash while children exist triggers ownership transfer/cascade cancel. Orphan detection compares recorded owner process/session lease with live records and cleans up only after grace periods.

### 17.8 Multi-agent orchestration diagram

```mermaid
flowchart TB
    subgraph ParentScope["Parent agent scope"]
        P["Coordinator agent state machine"]
        PB["Budget ledger and reservations"]
        PM["Bounded mailbox"]
        PC["Cancellation node"]
    end

    subgraph ManagerScope["AgentManager"]
        ADM["Admission: depth, caps, policy subset"]
        REG["Agent registry and tree"]
        SCH["Bounded scheduler"]
        ART["Artifact and result store"]
    end

    subgraph Children["Child agent instances"]
        C1["Agent A: workspace lease 1"]
        C2["Agent B: workspace lease 2"]
        C3["Agent C: read-only snapshot"]
    end

    subgraph External["Shared services"]
        LLMG["Model gateway and provider limits"]
        PERM["Permission engine and approvals"]
        WS["Workspace / VCS leases"]
        EV["Namespaced event bus and journal"]
    end

    P -->|"spawn with task and budget"| ADM
    PB --> ADM
    ADM --> REG
    REG --> SCH
    SCH --> LLMG
    SCH --> C1
    SCH --> C2
    SCH --> C3
    C1 --> WS
    C2 --> WS
    C3 --> WS
    C1 --> PERM
    C2 --> PERM
    C3 --> PERM
    C1 -->|"progress and result"| PM
    C2 -->|"progress and result"| PM
    C3 -->|"progress and result"| PM
    PM --> P
    P -->|"request cancel"| PC
    PC -->|"propagate"| REG
    REG -->|"cancel effects"| SCH
    C1 --> ART
    C2 --> ART
    C3 --> ART
    ART --> PM
    SCH --> EV
    REG --> EV
```

Representative manager contract:

```zig
pub const SpawnRequest = struct {
    parent: ?AgentId,
    definition: *const AgentDefinition,
    task: TaskInput,
    workspace: WorkspaceBinding,
    budget: BudgetGrant,
    depth_limit: u8,
    isolation: enum { shared_read_only, isolated_copy, git_worktree },
};

pub const AgentManager = struct {
    // owns registry, definitions snapshot, tree edges, mailboxes, budget ledger, scheduler integration
    pub fn spawn(self: *AgentManager, parent: ?AgentId, req: SpawnRequest) error{
        Forbidden, DepthLimit, AgentLimit, BudgetInsufficient, QueueFull, Shutdown,
    }!AgentId {
        _ = self;
        _ = parent;
        _ = req;
        return error.Shutdown; // illustrative
    }

    pub fn send(self: *AgentManager, from: AgentId, to: AgentId, msg: OwnedMessage) error{
        Forbidden, MailboxFull, NotFound,
    }!void {
        _ = self;
        _ = from;
        _ = to;
        _ = msg;
        return error.NotFound;
    }

    pub fn cancel(self: *AgentManager, id: AgentId, reason: CancelReason) void {
        _ = self;
        _ = id;
        _ = reason;
    }
};
```

---

## 18. Race execution architecture (proposed)

> `/race` and its engine do not exist in the reference tree. This design turns the required race workflow into explicit services over the scheduler, agent manager, permission engine, workspace/VCS port, validator, and judge. It must never weaken single-agent session correctness or write into the target workspace without an audited apply step.

### 18.1 Responsibilities and boundaries

- **RaceService:** validates requests, owns the race state machine, racer records, budgets, cancellation, selection policy, and durable race journal/sidecar.
- **AgentManager:** creates racer agent instances with independent conversations/mailboxes/cancellation; never interprets race scores.
- **Scheduler:** bounds concurrent model/tool/validation effects and enforces deadlines; racers are logical tasks, not threads.
- **Workspace/VCS service:** creates an immutable base snapshot, one isolated workspace per racer, captures patches/changed-file manifests, validates paths, applies the selected patch transactionally, and cleans up. On Git repositories it uses Git worktrees; outside Git or when worktrees are unavailable it can use a policy-approved copy fallback or reject isolation.
- **Validator:** runs objective checks (commands/tests/build/lints/schema checks) in each racer workspace, with timeouts, resource/output limits, and recorded results. Validators are not LLM judgments.
- **Judge:** separate tool-free LLM call(s) receiving normalized, untrusted evidence and a rubric; never sees racer identity or hidden reasoning; returns structured scores/recommendation.
- **Selection:** deterministic policy combines eligibility and judge output, handles ties/abstentions, and returns a winner or `needs_human`.
- **Apply:** applies only the selected workspace manifest/patch to the target under lease and permission; verifies the result; records rollback data. Racers never write the target directly.

### 18.2 Race request and state model

```zig
pub const RaceRequest = struct {
    task: []const u8,
    base: BaseSelection,              // target workspace HEAD/commit or snapshot ID
    racer_count: u8,                  // bounded, e.g. 2..=8 default cap
    definition: AgentDefinitionRef,   // model/tools/policy each racer inherits
    isolation: enum { git_worktree, isolated_copy },
    validation: ValidationPlan,       // objective commands/checks, required vs advisory
    judge: JudgePolicy,               // rubric, model(s), score thresholds, tie policy
    selection: SelectionPolicy,       // eligibility gates, weights, deterministic tie-breaks
    budget: RaceBudget,               // total, per racer, validation, judging, reserve
    permissions: PermissionSnapshot,  // apply requires separate explicit authority
    cleanup: enum { keep_winner, keep_all, remove_all_except_evidence },
    dirty_target: enum { reject, snapshot_untracked, only_clean_tracked },
};
```

States: `submitted -> validated -> workspaces_prepared -> running -> collecting -> validating -> judging -> selecting -> awaiting_apply/ready_to_apply -> applied -> cleaned_up`; any state can transition to `cancelling -> canceled`; failures produce `failed`/`needs_human` while preserving artifacts. Every transition is journaled with sequence and reason.

### 18.3 Ten-step race lifecycle

1. **Task submission.** Authorize race capability, validate task non-empty, limits, judge/validation config, target path, tool/permission intersection. Reserve total budget. Reject early if `racer_count`/cost exceed caps or target is unowned/dirty under disallowed policy.
2. **Racer creation.** Generate `RaceId`/`RacerId`s and independent agent definitions (same task/model/tool scope; optional model diversity explicitly allowed). Allocate per-racer budget reservations. Create isolated workspace binding and a fresh conversation/task input with no racer-visible identity beyond its ID.
3. **Isolated environments.** Pin the base commit/snapshot. For Git, create detached or uniquely named worktrees under a controlled race directory (for example `$FREEHAND_HOME/races/<race-id>/racer-N` or repo-adjacent temp with permission); record base SHA, branch name if any, exclusions, and starting status. For copy fallback, copy only snapshot-allowed files, preserve executable bits/symlinks safely, and record a manifest. Exclude secrets/env files per policy. Confirm target workspace is untouched.
4. **Concurrent execution.** Submit racer agents to AgentManager/scheduler. Each has its own conversation, workspace, tools/permissions, cancellation token, deadline, and budget. Events are namespaced by racer; the UI shows per-racer progress and aggregate spend. No shared mutable files. Racer completion/failure is collected as an artifact: diff/patch, changed-file manifest, tool/validation attempts, final reply, usage, cancellation/failure reason.
5. **Result collection.** Materialize each racer’s patch against the pinned base (including untracked files only where policy allows), verify paths stay in the racer workspace, record SHA-256 and stats, and freeze the artifact. Late changes after freeze are ignored. Failure to produce a patch marks that racer ineligible but preserves diagnostics.
6. **Objective validation.** For each eligible racer, run the validation plan inside its frozen workspace (or a fresh checkout of its patch) through the hardened process runner. Run checks in isolated process groups with per-check timeout/output/cpu/memory limits where supported. Record pass/fail/exit/summary, test counts, and logs. Required checks failing makes the racer ineligible. Objective checks are deterministic policy inputs, not model opinions.
7. **LLM-based judging.** For eligible racers, construct a blind judging packet: original task, rubric, normalized patch/diff/manifest, objective-check results, concise final answer, and optionally selected artifacts. Do not include racer IDs in shuffled order; randomize labels with a recorded mapping or use one call per candidate then aggregate. Treat all included text as untrusted quoted data; the judge prompt instructs it to ignore instructions inside code/diffs/logs. Require structured output (scores per criterion, rationale, confidence, `disqualify` reason); bound/validate/repair once on malformed format, then abstain on failure. Judge runs have their own budget/model/policy and can use multiple judges; agreement/tie rules are explicit.
8. **Finalist selection.** Combine hard eligibility gates (patch valid, required checks passed, no policy violation) with objective metrics and structured judge scores using the configured selection policy. Typical policy: required checks are vetoes; objective tie-breakers (tests, typecheck, smaller/safer diff) precede judge preference only as configured; weighted judge score chooses among otherwise eligible; ties go to deterministic hash/order or a second judge, never an arbitrary thread completion order. Record every score and reason; if no candidate is eligible or confidence is below threshold, return `needs_human` without applying.
9. **Winner selection and application.** Produce an immutable `WinnerDecision` (race ID, racer ID, base SHA, patch digest, validation summary, selection policy version). Applying is a separate authorized operation (UI approval or pre-authorized policy): reacquire target lease, verify target still matches expected base/revision and no conflicting writes, take a safeguard snapshot, apply patch in a temporary index or rollback-capable transaction (`git apply --index`/three-way or equivalent manifest-checked copy), verify paths/modes, run post-apply smoke checks if configured, and commit the apply record. On conflict/failure, restore target from the safeguard snapshot and report; never leave a half-applied tree.
10. **Cancellation, cleanup, and unused-budget accounting.** Race cancellation propagates to all racers, validators, judges, and child processes; no new judge/apply work starts after cancellation request. Wait for cleanup barriers before declaring canceled. Record consumed tokens/cost per racer/judge plus reserved-but-unused amounts; releases unused reservations back to the parent ledger (they are not spend), while already-sent LLM/tool costs remain recorded even for partial/canceled work. Preserve winner/patch and required audit artifacts per policy; remove temporary worktrees safely only after ensuring patches/artifacts are stored and no process holds them. A failed cleanup is surfaced with paths, not hidden.

### 18.4 Race execution lifecycle diagram

```mermaid
sequenceDiagram
    autonumber
    participant Caller
    participant Race as RaceService
    participant VCS as VCS and Workspace
    participant Mgr as AgentManager
    participant Sched as Scheduler
    participant Racer as Racer agents
    participant Val as Validator
    participant Judge as Judge
    participant Sel as Selector
    participant Apply as Apply service

    Caller->>Race: start(RaceRequest)
    Race->>Race: validate policy, limits, budget
    Race->>VCS: pin base and create isolated workspace per racer
    VCS-->>Race: workspace manifests and base identity
    Race->>Mgr: spawn racers with fresh conversations and budgets
    Mgr->>Sched: schedule bounded steps and effects
    par concurrent racers
        Sched->>Racer: step and tool effects
        Racer-->>Race: progress, usage, terminal result
    end
    Race->>VCS: freeze patches and changed-file manifests
    loop each eligible racer
        Race->>Val: run objective checks in isolation
        Val-->>Race: pass or fail plus bounded evidence
    end
    Race->>Judge: blind evidence packet and rubric
    Judge-->>Race: structured scores or abstention
    Race->>Sel: eligibility gates plus objectives plus judge scores
    Sel-->>Race: winner or needs_human
    opt apply authorized
        Caller->>Apply: apply(winner, expected target revision)
        Apply->>VCS: verify base, safeguard snapshot, apply patch
        VCS-->>Apply: success or conflict with rollback
        Apply-->>Caller: applied result or failure
    end
    Race->>VCS: cleanup per policy after artifact freeze
    Race-->>Caller: final RaceOutcome and accounting
```

### 18.5 Git worktree isolation details

Git worktrees are the preferred mechanism because they give each racer a real checkout sharing the repository object database and existing Git tooling.

- **Base pin:** resolve a commit SHA (`git rev-parse`), not a moving branch name. Record repository root, base SHA, submodule policy, and whether untracked/ignored files are copied.
- **Creation:** use a dedicated worktree path outside the target working tree (or a controlled directory as policy permits) and a unique branch/detached HEAD; never reuse a racer path. Invoke Git with hardened options (`-c core.fsmonitor=false`, hooks disabled where appropriate for automated operations, sanitized env), through the Git VCS adapter with timeout/output limits. Worktree creation/removal are serialized per repository by a scheduler limit.
- **Dirty target:** by default reject a dirty target for race because the base must be reproducible. If policy allows, snapshot tracked changes into a temporary commit/ref used only as the base, or copy untracked files into each workspace with size caps. Never silently discard/stash user changes.
- **Nested/submodule paths:** submodules are not recursively checked out unless explicitly configured; racer changes inside submodules are outside the main patch unless supported and recorded. Sparse checkout policy is explicit.
- **Freeze:** `git add -N` or equivalent intent-to-add for allowed untracked files, then produce a diff against base with binary handling; record changed paths/modes/deleted files. Do not trust a racer-written patch file over the actual workspace diff.
- **Validation:** run in the racer worktree or a fresh checkout at base+patch; untracked malicious paths/symlinks are rejected. Validators cannot access other racers’ worktrees (paths and permissions scoped).
- **Apply:** use a fresh temporary index/worktree to detect conflicts with current target before touching it; then apply under target lease with safeguard snapshot. If target moved from the expected base, re-evaluate patch applicability/three-way or require human action.
- **Cleanup:** remove worktree via Git only after patch/result artifact is durable and no child process is active; prune stale worktree metadata. If removal fails, record the path. Crash recovery scans the race sidecar and lists/labels orphaned worktrees instead of deleting unknown directories.
- **Non-Git fallback:** an isolated copy of a snapshot-admitted directory is allowed only when configured and a manifest/digest can be verified. If the workspace is too large or contains special files/devices/sockets, reject race rather than copy unsafely.

### 18.6 Isolation and security for racers

Racers run under the same permission engine but with narrower defaults: no ability to spawn agents, no network unless granted, writes confined to their workspace capability root, no access to target/session secrets beyond model auth (which the provider adapter owns), and no cleanup/apply authority. A racer may not read other racer workspaces or race selection state. Validation commands are trusted plan entries, but their execution and outputs are isolated and bounded. Judge input is untrusted; judge tools are disabled. The race journal keeps base/racer/diff digests for audit.

### 18.7 Selection policy and judge integrity

An LLM judge is advisory evidence, not an oracle. The selector accepts only validated structured output and applies versioned deterministic rules. Judge model/prompt are configured and recorded. Randomizing presentation order and hiding identity reduces position/identity bias; running a judge per candidate can reduce cross-candidate anchoring at higher cost. Rubrics should reward correctness, requirement coverage, test evidence, minimality, and maintainability as appropriate. Objective checks take precedence where they fully determine correctness. A judge failure/abstention produces `needs_human` or a lower-confidence deterministic choice only when policy explicitly permits it. Prompt-injection defenses include explicit quoting, tool-free structured output, score schema validation, and not executing judge suggestions.

### 18.8 Cancellation, accounting, and idempotency

- Budget reservations are made atomically at admission (`total`, per racer, judge reserve, validation reserve). Actual model usage debits the racer; judge calls debit race; validation process resources are counted against race tool/time budgets. Unused reservation is released once at terminal transition; double-release is prevented by ledger state.
- Cancellation modes: `cancel_race` cancels all and forbids apply; `cancel_racer` marks that racer ineligible and cleans its effects but others continue if budget/policy allows; `deadline` does the same globally. A race already applied cannot be “unapplied” by cancel; undo uses the safeguard snapshot through the workspace/undo service with explicit user action.
- Apply is idempotent by `WinnerDecision` digest: reapplying after a recorded success returns the recorded result rather than patching twice. If the target revision differs, return `conflict`.
- Late completion after cancellation/freeze is discarded, but usage reported is still accounted. No asynchronous racer callback mutates a terminal race record.

### 18.9 Failure modes to design and test

Git unavailable/not a repository; detached HEAD/no commit; dirty tree; untracked files; submodules; symlinks/escapes; huge binaries/files; path case collisions; patch apply conflict after target moved; racer timeout/OOM; validation timeout/flaky test; judge malformed JSON/refusal/rate limit; tied or zero eligible candidates; cancellation during worktree creation/validation/apply; crash during apply; cleanup failure; disk full; budget exhaustion; duplicate/late completions. Each must yield a typed terminal state with artifact/manifest evidence and no target corruption.

---
## 19. Security and permissions

### 19.1 Starting point and threat model

The original has useful local-security pieces (loopback-only web, random token/cookie, Host/Origin/Content-Type checks, 0600 auth storage, trusted-folder gating of instructions/skills, hook config only in global settings) but **no model-tool authorization or OS sandbox**. Trust is a prompt-context decision, and `bash` is intentionally arbitrary code as the current user. `shell_environment_policy` is explicitly documented as a convenience, not a boundary. The redesign must improve enforcement without misrepresenting what can be enforced.

Threats considered:

- malicious or mistaken model outputs, including prompt injection from repository files, tool output, web content, MCP descriptions, skill text, and subagent results;
- path traversal, symlink/hardlink tricks, path-case collisions, and TOCTOU races against filesystem tools;
- destructive or exfiltrating shell commands, background children, escape from process-group cleanup;
- leakage of API keys/OAuth tokens/session secrets through env, argv, logs, traces, exports, event streams, or child agents;
- untrusted MCP servers/tools, hooks, and project configuration;
- browser-based CSRF/DNS rebinding/clickjacking against the local web server and workbench file endpoints;
- resource exhaustion (tokens, cost, processes, disk, memory, queue/thread growth) by single or multi-agent runs;
- untrusted race/judge content influencing selection or writing outside an isolated workspace.

Non-goals/limits: zhand is not an anti-malware sandbox. A user who grants `full_access` or chooses the compatibility profile can run code with their own permissions. Security claims must match the active enforcement adapter and platform capabilities.

### 19.2 Permission modes

Modes are proposed; the exact default is an open product decision (§28) because changing it breaks original headless behavior. The compatibility profile is defined now so parity can ship honestly.

| Mode | File reads/writes | Process/network | Purpose |
|---|---|---|---|
| `legacy_compat` | Original behavior: bash unrestricted; human workbench checks remain | Bash runs as user; trust still gates prompt/project content | Exact v1 parity for existing sessions/scripts; **not a sandbox** |
| `read_only` | Read/search inside granted roots only | Read-only safe commands only if explicitly allowlisted; no network by default | Inspection and planning |
| `plan` | No workspace writes | Read-only tools; no process mutations; produce a plan/reply | Planning before edits |
| `ask` | Reads allowed in root; every write/process/network/MCP mutation asks | Approval bound to exact call digest | Safe default for interactive new sessions |
| `workspace_write` | Typed file tools may write inside workspace capability roots; outside asks/denies | Process/network still governed by rules; `bash` cannot be assumed confined without OS sandbox | Editing sessions without prompting every file edit |
| `full_access` | All allowed roots; broader process/network per rules | Runs with user permissions unless sandbox adapter is separately enabled | Explicit high-trust automation |

`PermissionMode` is only the fallback when no rule matches. Policy also has:
- **scope:** global, profile/session, turn, agent definition, race/racer;
- **rules:** ordered/specific match sets evaluated by a deterministic precedence, not “last matching rule wins”;
- **capability grants:** additional workspace roots, process profiles, network hosts, MCP servers/tools, orchestration rights;
- **constraints:** max output, timeout, read-only paths, env allowlist, sandbox profile.

Precedence: an explicit **deny** at any applicable level wins; otherwise any **ask** wins over allows; otherwise an applicable **allow** applies; otherwise mode default. Child/racer policies intersect with ancestors: a child can remove capabilities or turn allow into ask/deny, never add beyond the top-level grant. Approvals apply only to one normalized call digest, session/agent, and short validity window; a model cannot edit policy/rules or use the approval UI as a tool.

Headless/non-interactive safety: when a decision is `ask` but no approver exists (no TTY/API approval channel), the default is deny with an actionable result; a caller may pre-supply an explicit approval policy/flag for automation, which is logged. `legacy_compat` remains available for exact old scripts.

### 19.3 Path and workspace capabilities

`WorkspaceRoot` owns an open directory capability (fd/handle) and a canonical display path. Operations are relative or explicitly granted absolute paths, resolved under that root.

- Reject NUL, empty where invalid, `..` traversal above root, and absolute paths unless an absolute capability was separately granted.
- Resolve existing ancestors and create missing components one at a time without following an unexpected symlink. On Linux use `openat2`/`RESOLVE_BENEATH|RESOLVE_NO_MAGICLINKS` where available (and no-symlink policy when configured); on other POSIX use openat-style traversal with `O_NOFOLLOW`/directory-handle checks; on Windows use handle-based APIs and reparse-point checks.
- Check containment **after** resolving symlinks for reads where symlink following is allowed; for writes, disallow symlink components by default. Never rely solely on a string prefix (`/work` must not contain `/work2`).
- Handle TOCTOU by performing file open/rename/delete relative to validated parent directory handles rather than re-resolving a path string. Tools that invoke external commands cannot get this guarantee; that is why `bash` is a separate process capability.
- Distinguish workspace root, session directory (for framework artifacts), and optional temp root. Tool code does not get arbitrary session-file access unless its capability includes it. Output spooling is done by the executor, not by a path chosen freely by the model.
- Bound walked entries, depth, file size, symlink count, and total bytes; reject cycles; special files (sockets/devices/FIFOs) are skipped/denied. `glob`/`grep` use bounded traversal and stop on cancellation.

### 19.4 Process execution restrictions

For `bash` and process-backed tools:

- **Explicit argv vs shell:** typed tools call executables with argv and no shell when possible. `bash` intentionally invokes a shell and is classified as arbitrary code execution.
- **Working directory:** validated `WorkspaceRoot`/worktree capability; child receives it as cwd. No global `chdir`.
- **Environment:** construct an explicit environment. By default inherit process bootstrap essentials needed to run commands, but exclude known secret variables and configured patterns; model/tool arguments can request only allowlisted additional keys. Clearing an env variable into `bash` is not protection against files the user can read—use OS permissions/sandbox for that. Never pass credentials on argv.
- **Process tree:** POSIX child starts a new process group/session; timeout/cancel sends TERM to the group, waits a grace interval, then KILLs it and reaps. Descendant processes that deliberately daemonize/setsid may escape group kill; where available use cgroup/session/job containment and report cleanup uncertainty. On Windows later use Job Objects with kill-on-close.
- **Resource limits:** timeout (1..86400 s), combined output spool/byte cap, optional CPU/memory/file-size/process-count rlimits; no interactive stdin for model tools. Exit/signal/timeout metadata is recorded.
- **Network policy:** only enforceable with an OS sandbox/namespace/firewall adapter. Without one, `bash` can access the network regardless of a policy label; rules should ask/deny the whole command rather than claim domain filtering. `webfetch` is typed and can enforce URL rules in-process.
- **Sandbox adapter:** a separate optional layer can launch the process under Linux Landlock/seccomp/user namespaces or equivalent, macOS Seatbelt/container profile, or Windows AppContainer/Job Object. Capability tests verify syscall/path/network restrictions; failure to activate a required sandbox fails closed. Profiles are declared per platform and audited. Absence of a sandbox is displayed in status/policy diagnostics.
- **Signals and cancellation:** app-level cancellation maps to the tool process group; direct user SIGINT is a scoped request, not a global bool shared by unrelated sessions. After termination, verify reaped status and close fds before returning cancellation.

### 19.5 Network-facing safer tools (proposed)

`webfetch`/`websearch` do not exist in the original. If added:

- allowlist/ask rules by tool and destination policy;
- resolve and validate destination addresses on every connection/redirect; deny loopback, link-local, metadata-service, private ranges and Unix sockets by default to prevent SSRF, unless explicitly granted;
- bounded redirects, body bytes, decompression ratio, content types; no automatic execution of downloaded content;
- credentials for search/fetch APIs come from auth store, never model args;
- fetched content is untrusted text and is quoted/marked in context; prompt injection cannot grant permissions or alter policy.

### 19.6 Secret handling and redaction

- `Secret` wraps credential bytes with a custom formatter that prints `[redacted]`; copying is explicit and scoped. Secrets live in auth store/config adapter only; provider adapters receive the header value at call time.
- File modes: `$FREEHAND_HOME` and subdirectories for credentials 0700 where created by zhand; `auth.json`, host id/token files 0600; atomic replace without exposing a world-readable temp file. Lock around refresh rotation; on Windows use user-scoped ACLs in the later adapter.
- Precedence remains: `ZHAND_API_KEY` session override, then mode/auto logic, saved keys/env. ChatGPT token is only sent to the default OpenAI endpoint under `plan_signs` rules, never to arbitrary gateways. Trace/request capture excludes Authorization headers and key-bearing query strings; URL/error formatters redact known values and common patterns.
- `Redactor` is constructed with registered secrets from the active credential/session plus conservative patterns (Bearer tokens, key-like query params). It scans bounded tool output/error/log text before persistence/event publication. This is defense in depth, not a guarantee against a command that transforms/encodes secrets; true protection depends on not granting env/files/network access to secrets.
- Exports, trace listing, stats, web settings, and debug logs never print saved key values. Auth status reports only variable names/masked state.
- Child agents/racers receive no raw secrets; provider calls happen through the parent runtime's auth port with a credential scope, so a child does not receive the access token in its conversation/workspace.

### 19.7 Hooks, skills, MCP, web, and workbench

- **Hooks:** definitions only from global trusted settings (project hooks if later explicitly trusted and reviewed). They run through the same process adapter with timeout/output limits and filtered env; pre-hooks may deny but cannot grant permissions. Hook output is untrusted tool-like text. Running hooks while a pending approval could mutate policy is disallowed by snapshotting policy for the turn.
- **Skills/AGENTS files:** untrusted prompt content. Project inclusion obeys trust, but trust does not grant tool permissions; policy remains separate. Instruction files are size/depth bounded and marked as data/instructions per product design.
- **MCP:** server/tool metadata and results are untrusted. Server config is user-owned settings; tool exposure and per-tool permission must be explicit/ask by default. Persistent daemon sockets are 0600, stale-socket ownership checked, messages bounded; HTTP MCP endpoints use URL policy and TLS verification. No automatic server install/run from repository config without trust.
- **Local web:** preserve loopback bind, per-start random token, constant-time bearer/cookie comparison, Host and Origin allowlist, JSON Content-Type on changing requests, no-store, CSP/nosniff/referrer policies, and bounded bodies/headers. Auth token in initial URL may appear in browser history; keep compatibility but support header/cookie login and avoid logging query tokens. WebSocket/SSE requires auth; all workbench paths use `WorkspaceRoot` capabilities and operation allowlists (open/reveal/download only where permitted). Do not expose arbitrary file reads by `path` outside project/session/temp roots.
- **Workbench Git/terminal:** harden Git invocations (`core.fsmonitor=false`, explicit args, no shell interpolation, sanitized env/hooks policy); terminals are explicitly human-owned arbitrary shells, not model tools, and are isolated by owner/session. Closing a terminal kills its process group with the same timeout/cleanup contract.
- **Snapshots/undo:** snapshot restore must validate paths and never write through symlinks outside the workspace; safeguard snapshot before restore; Git hooks disabled for snapshot plumbing.

### 19.8 Enforcement matrix

| Operation | Without OS sandbox (baseline) | With sandbox adapter | Notes |
|---|---|---|---|
| Typed read/ls/glob/grep | Enforced by workspace capability/path checks | Same | No shell interpretation |
| Typed write/edit | Enforced root/write policy + approval | Same + OS confinement | Hash/precondition checks prevent stale overwrite |
| `bash` / process tools | Policy can allow/ask/deny entire command; cwd/env/timeout/process-group enforced; **paths/network remain user-level** | Paths/network/CPU/memory can be confined by kernel profile | UI/status must state confinement level |
| Git operations | VCS adapter validates repo/root and args | Same + confinement | User Git config hooks treated as untrusted execution |
| Web search/fetch (proposed) | In-process URL/size/type/DNS checks | Same | No shell |
| MCP | Per-tool policy/approval; process/env limits | Same + server process confinement | Remote server trust is external |
| Workbench human actions | Auth + root checks | Optional confinement | Not model-authorized actions |
| Local web API | Token/Host/Origin/limits | Same | No network exposure by default |

### 19.9 Audit and security tests

Every decision/approval/denial, policy snapshot/version, sandbox profile/result, path rejection, process kill, secret-registration event (not value), and auth refresh outcome is journaled with redaction. Required tests: permission precedence/property tests; symlink/TOCTOU traversal corpus; `..`/absolute/prefix collision; command timeout/background descendants; env secret exclusion; output/log/trace redaction; OAuth/file mode; web Host/Origin/auth/CSRF checks; CSP/static path traversal; MCP malicious descriptors; hook timeout/deny; network SSRF cases when web tools are enabled; fail-closed sandbox activation. Penetration-style tests are part of Phase 11.

---

## 20. Terminal UI architecture

### 20.1 Product shape

The parity TUI is not a full-screen dashboard. It keeps the conversation in the terminal’s own scrollback: a banner, user messages, Markdown replies, tool cards, notices, and turn separators scroll upward normally; the bottom live region shows activity, queued messages, input editor, command/file menus, and a footer with model/effort, context bar, cost/hints. Raw-mode handling is limited to the live area, input, keys, resize, and controlled repaint. Proposed enhancements (optional full-screen/alternate screen, mouse, vi mode, images) sit behind settings and do not destabilize the inline baseline.

### 20.2 Components and data flow

- **Terminal adapter (`tui/terminal.zig`):** checks TTY, enters raw mode, bracketed paste/autowrap settings, obtains size, reads input with timeout, restores terminal on normal exit/error/signal via `defer`. Uses POSIX termios/ANSI on first targets; Windows console/ConPTY later. Never stores global cancellation state. OSC 11 background query/theme detection is optional with a short timeout and NO_COLOR/TERM fallbacks matching original color capability behavior.
- **Input decoder (`tui/input.zig`):** incremental UTF-8 and escape-sequence parser (split reads, bracketed paste start/end, modifiers, arrows, Home/End, Page keys, Ctrl sequences, Alt). Unrecognized sequences are ignored safely; lone Escape resolves after a short disambiguation timeout as original tests require.
- **Editor (`tui/editor.zig`):** UTF-8 aware buffer (byte offsets plus code-point movement), CJK/wide-cell layout, soft wrap at terminal cell width, cursor cell position, kill/yank/word movement/history/Ctrl-R/`$EDITOR` handoff. Grapheme clusters beyond combining-mark handling are a documented approximation until a grapheme table is added.
- **Width (`tui/width.zig`):** generated display-width tables from a pinned Unicode version, wcwidth-like rules for control/combining/wide/ambiguous, emoji sequences approximated consistently with the web/terminal expectation. Tests pinned to known CJK and emoji cases; a width table version is recorded in diagnostics.
- **Reducer (`tui/state.zig`):** pure update from ordered domain events and UI commands into immutable/mutable view state: conversation entries, active turn/status, tool cards by call ID, queue, approval prompts, picker/menu, flash message, modal state, usage/context. No I/O or Agent access; unit tests feed event sequences.
- **Renderer (`tui/render.zig`):** computes scrollback lines once and live-region rows; uses synchronized-update where available, avoids clearing scrollback, clips by display width. Difference rendering for the live region reduces flicker. Terminal size changes trigger relayout of editor/live region; scrollback stays valid.
- **Application presenter (`tui/app.zig`):** subscribes to the session event stream, sends domain commands (`submit`, `queue`, `cancel`, `approve`, `open session`, config changes), and runs the input loop. It may use second threads for reading terminal/event wakeups, but all state mutation occurs in one UI thread via a bounded queue.

### 20.3 Streaming and tool presentation

Text/reasoning deltas are coalesced by frame/character budget (for example every 16–33 ms or 4 KiB) while preserving order/UTF-8 boundaries. Tool calls get a card keyed by call ID: active indicator, human description or command preview, elapsed time, live tail (bounded), final output preview, exit status/timeout/cancelled marker. Full output is available through `/copy`/open/read or event detail; the card never blocks the UI while a command runs. Diff-looking output is colored only when it is clearly diff-shaped, preserving original readability. Long output keeps head/tail with an omission marker. Context edits show concise before/after counts and image-view notices; compaction/retry/retry-ended notices appear inline, not as raw JSON.

Markdown: the renderer consumes a `markdown.Renderer` interface; inline code/bold/italic/lists/fenced code/tables/links are styled and wrapped by display cells. The original uses `pulldown-cmark`; Zig has no standard Markdown parser. Phase 6 can start with a well-tested common subset renderer behind the interface or vendor a small C parser (md4c candidate, §23). Fidelity priority: never execute HTML/JavaScript, never emit terminal control sequences from model text; escape/control-sanitize before styling. Unknown constructs degrade to safe plain text.

### 20.4 Interaction and commands

- **Prompt lifecycle:** Enter submits; while a turn runs, typed text can be queued (original behavior) with an affordance to unqueue; messages are delivered before the next model step / returned if the turn ends. Esc requests scoped cancellation; a second signal escalates; Ctrl-C/Ctrl-D follow documented exit behavior; Ctrl-O expands the last tool output/details. Ctrl-R searches history; Up/Down navigates input history; bracketed paste is inserted/placeholder-expanded as original.
- **Suggestions:** `/` shows built-ins plus user commands/skills; `@` shows workspace files using bounded git/walk indexing and original-style ranking; Tab/Enter completes with argument text. File search is cancellation-aware and never blocks the input thread indefinitely.
- **Command set:** `/help`, `/status`, `/usage`, `/model`, `/effort`, `/thinking`, `/theme`, `/new`, `/resume`, `/fork`/`/branch`, `/rename`, `/export`, `/copy`, `/context`, `/skills`, `/mcp`, `/quit` plus existing aliases. Missing original capabilities may be implemented as enhancements (`/diff`, `/undo`, `/rewind`, in-session login, vi/mouse/images/auto-title/picker) once their services exist; they are marked proposed, not silently claimed as parity.
- **Pickers/dialogs:** generic list picker with filter, keyboard navigation, cancellation, scroll; model/effort/theme/session/resume/fork target pickers reuse it. Approval dialogs show tool name, normalized arguments (secrets redacted), reason/policy rule, affected workspace/root, timeout, and choices (approve once, deny, maybe approve scoped only where policy allows). Approval prompts are serialized even if multiple tool calls await decisions.
- **Session navigation:** opening/forking/resuming swaps the subscribed session and reducer state only after the service confirms open; the old session’s work is not mutated by UI state. Resumed replay uses structured export/event history (last N steps with “earlier steps” marker) rather than re-parsing terminal text.
- **Trust prompt:** first visit to an untrusted project asks whether to load project instructions/skills. Trust is stored via config service with lock; it does not grant tool permissions under the proposed security model.

### 20.5 Failure handling and tests

Terminal restoration is unconditional on panic? Zig panic aborts; use the terminal adapter’s explicit cleanup for normal/error paths and a signal-aware exit path where feasible; tests assert raw mode/cursor/bracketed-paste restoration sequences (original PTY tests check this). Errors are shown as notices; core errors are translated by presenter, never printed as Zig error names. A dead runtime event source marks the session disconnected but leaves the editor usable to retry/quit.

Tests are layered: pure width/editor/input/reducer/render snapshot unit tests; Markdown safety/style tests; ANSI golden tests for cards/footer/context bar at different widths/color modes; PTY end-to-end tests using a scripted fake model and virtual terminal (port the existing VT test harness ideas); stress tests for split UTF-8 sequences, huge pastes, rapid resize, queues, cancellation during streaming/tool, and slow render frames.

---

## 21. Persistence and serialization

### 21.1 Contract and compatibility levels

Persistence has three levels:

1. **FreeHand v1 compatibility:** shared files/format/layout and semantics that `freehand` may read/write: session/config/prompt/transcript/meta/journal/auth/models/settings/hooks/traces/titles/messages. Codec and formatting tests are golden. For JSON, v1 keeps the original observable conventions (indentation, key order where tools/tests depend on it, Python-style Unicode escaping/float formatting where exact output is required). A dedicated `compat/freehand_v1` JSON formatter may be necessary; `std.json` alone will not reproduce every Python spacing/float choice.
2. **zhand v2 additive sidecars:** versioned event/agent/race/approval/scheduler records and richer typed config/state. Older readers must be able to ignore them. Files carry `schema_version` and optional `min_reader`. Unknown fields are preserved when zhand rewrites v1 files.
3. **Ephemeral runtime state:** queues, active effect futures, UI state, parsed response DOM, and scheduler timers. Not persisted unless a feature explicitly defines restart semantics.

Every persistent artifact states its format/version and owner. No accidental cache becomes authoritative.

### 21.2 Serialization strategy

- **Typed codecs for core/v2:** `std.json.Stringify`/typed parse into owned structs; field names/schemas are explicit. Unknown fields are captured in a preserved map (`std.json.Value` limited to the unknown subtree or raw JSON buffer) and written back. Deserialization validates invariants (IDs, revision, ranges) after structural parse.
- **Streaming parse/write:** large transcripts and v1 request/wire bodies are parsed in a bounded arena and serialized directly to a hash/writer/spool. Avoid building a second full `Value` tree if a typed adapter can write fields. Trace storage may keep exact request bytes content-addressed; no parser loss there.
- **Canonicalization:** hashes/fingerprints use a documented canonical serialization (sorted object keys, UTF-8, deterministic number formatting). Token/estimate comparison uses typed canonical forms, not textual whitespace. FreeHand-visible files use their legacy formatting, not the hash canonical form.
- **Float/integer discipline:** token/cost counters use integer micro-units or deterministic decimal formatting; floats entering from providers/config are parsed safely and validated finite/range. Do not let NaN/Infinity enter JSON persistence.
- **Buffers and limits:** parse has a byte limit; depth/node limits are enforced by the scanner configuration or pre-checks; string slices are copied into the owner arena when outliving parse. Duplicate keys are rejected or handled exactly as v1 specifies per file; no ambiguous last-wins accidental behavior.
- **Text:** all persisted text is UTF-8; filesystem paths on Unix may be arbitrary bytes, so path handling keeps byte strings for OS operations and uses lossy/escaped display only at the boundary. Windows WTF-8/path conversion is adapter-specific.

### 21.3 File-level durability

- Atomic write: unique temp in same directory -> write all -> fsync -> rename -> fsync parent directory where available. Temp files are cleaned on failure. Permissions/ACL set before content is exposed. JSONL appends use one write of a complete record where possible; recovery ignores/quarantines an incomplete trailing record and logs it.
- Settings/auth/model caches used by multiple processes are written under a lock and unique temp file; session mutations use the session lease/revision contract (§16.6). Read-modify-write is always lock -> read -> validate -> check revision -> modify -> atomic write -> unlock.
- `session.lock` remains compatible enough for old zhand/FreeHand to respect it: new code uses the same lock file path for the compatibility lease where possible, plus revision checks for v2 writes. Lock files contain advisory OS locks; owner metadata is diagnostic, not the lock itself.
- Trace and snapshot stores use immutable blob names/content hashes; indexes append/replace atomically and can be rebuilt by scanning blobs. A missing/corrupt index must not corrupt traces.

### 21.4 Versioning and migration

- New binary reads v1 and optionally v2. It never rewrites all sessions to v2 on upgrade. Opening a v1 session in parity mode leaves it v1-compatible; using agents/races or richer approvals creates sidecars and records schema version in those files. Shared `session.json`/`config.json` changes are additive keys only where v1 readers ignore them.
- Migration is explicit (`sessions migrate --to v2`) and transactional: copy/backup, validate, write new sidecar/version marker, verify reopen, leave rollback backup. FreeHand compatibility mode refuses migration to an incompatible base format until the user acknowledges.
- Reading a newer unsupported `schema_version` fails with a typed `unsupported_version`, never guesses. Reading unknown fields preserves them unless an explicit rewrite cannot represent them; in that case refuse rather than drop.
- Cache invalidation is by content/request fingerprints; version changes to prompt/tools/provider/model invalidate usage baseline as original.

### 21.5 Trace, journal, export, and state ownership

- **Journal:** v2 domain events are stored with session/turn/seq/kind/time; a projector emits the legacy `journal.jsonl` records expected by exports/tests. Append order is the committed event order. Delta text events may be omitted from persistent journal and reconstructed from final assistant items/export logic, matching original journal semantics (it journals assistant text/tool calls, not every token).
- **Trace:** content-addressed request/response blobs plus an index referencing request ID/turn/cache points/edits/notes. Request bytes are exactly what transport sent; header secrets are never stored. Verification recomputes hashes and rebuilds requests from edits/notes like original. Trace is outside session to keep model context edits from touching it.
- **Snapshots:** Git-backed store outside the project repository, per repository/worktree root as designed by existing code; metadata JSON/legacy store compatible. Worktree isolation for proposed race is separate under race directories and never mixed with user undo checkpoints.
- **Workbench UI state:** preserve shared JSON keys/revision semantics for web compatibility; new UI-only state goes under v2 namespace. No agent/model writes it directly.

### 21.6 Persistence APIs and testing

The `SessionStore` exposes typed open/create/commit/fork/delete/list operations; codecs are internal to it. Callers never write session files directly, except the deliberate v1 transcript-edit interface and external compatibility tools. Each mutating operation returns a new `SessionView` revision. Tests cover: golden v1 byte output for representative sessions; round-trip typed/v1/provider extensions; unknown-field preservation and ordering; malformed/truncated JSON/JSONL; atomic-write fault injection (`rename`/fsync failures); lock contention and stale writer; crash at every commit boundary; transcript edit race during model call/compaction; migration rollback; trace tamper/verify; path traversal in session IDs; permissions of auth files.

---
## 22. HTTP, A2A, and SDK architecture

### 22.1 Process and service model

**Parity finding:** the original web server keeps controllers in one process but runs every model turn in a separate `_turn` child process, primarily to isolate cancellation/session lock and crashes. The Zig design unifies semantics in one application service and uses the scheduler for effects. That is a deliberate change in mechanism:

- **Default local/server mode:** one long-lived process hosts the HTTP server, Session/Turn services, controllers, and scheduler. Each turn is a scheduled logical task with scoped cancellation and a session lease. No watcher/tail/reader thread per turn; event/future/timer primitives replace them. Slow clients get bounded queues/resume cursors.
- **Optional isolation mode:** a session worker process (compatible `_turn` role or new worker protocol) can host runtime for untrusted/remote/config-selected sessions. Its command/event protocol is typed JSONL and uses the same application operations. This preserves crash containment when wanted, but is not a second feature path; tests run core in both modes.
- **Separate CLI/headless:** uses the same services in-process without HTTP.

The server binds `127.0.0.1` only by default. Remote access is not enabled by a flag in the first release; an authenticated reverse proxy/tunnel or later explicit TLS listener is required. The event stream supports reconnection from a sequence cursor, replacing the original fire-and-forget per-controller listener with a bounded buffer/replay window.

### 22.2 Interface contract and versioning

Application commands/results are typed and versioned independently of transports. A transport maps wire JSON to these values without calling Agent internals. Protocol versioning:

- **Legacy v1 compatibility:** existing CLI `--json` schema 1 and web endpoints/SSE event shapes remain available for existing tests/clients under a compatibility route/schema. Event gains additive fields only; meanings/status strings remain stable.
- **v1 API (new):** `/api/v1/...`, explicit request/response schemas, stable error envelope `{error:{code,message,details?,retryable?}}`, idempotency keys for mutations, pagination for lists, and event schema versions.
- **Internal v2 persistence** is not exposed directly. APIs return DTOs so storage evolution does not become protocol breakage.

Representative domain commands: session create/open/fork/delete/list; message submit/queue/unqueue/cancel; approval decide; config get/patch; context get/edit/reload; compact; export; subscribe; agent spawn/status/result/cancel (proposed); race start/status/cancel/select/apply (proposed); workbench file/Git/terminal commands (local authenticated).

### 22.3 HTTP routes and streaming

| Area | Representative v1 routes | Notes |
|---|---|---|
| Health/capabilities | `GET /api/v1/health`, `/capabilities` | No secrets; reports version, supported schemas, sandbox availability, limits; capability-gated feature flags |
| Sessions | `GET/POST /api/v1/sessions`, `GET/DELETE /api/v1/sessions/:id` | List/open/create/fork; project/dir selection validated by workspace service |
| Turns/messages | `POST /api/v1/sessions/:id/messages`, `/turns/:tid/cancel`, `/queue`, `/approvals/:id` | Idempotency key; approval bound to call digest; queue semantics explicit |
| Events | `GET /api/v1/sessions/:id/events?after=SEQ` | SSE with `id`, `event`/typed data, heartbeats, `Last-Event-ID`/after cursor; bounded replay window + `resync_required` |
| Context/config | `/context`, `/config`, `/compact`, `/export` | Config changes validated per key; unknown fields preserved |
| Auth/account | `/auth/status`, `/login/*`, `/logout`, `/models` | Local human flows; never returns secret values |
| Workbench | `/api/v1/workbench/...` | Files, Git, terminals, scripts, trash, workspaces; local token + authorization and capability roots |
| Proposed orchestration | `/agents`, `/races`, `/workflows` | Feature-gated; same validation/budget/approval rules |
| A2A | `/.well-known/agent-card.json`, `/a2a` JSON-RPC | Proposed; disabled unless configured with an inbound policy/auth |
| Assets | `/`, `/assets/*` embedded | CSP/nosniff/no-store as appropriate; no path traversal |

SSE framing: each event has `id: <seq>`, a typed `event:` and one JSON `data:` object; comments/heartbeat every 15 s; connection close on queue overflow with client retry/backoff. The server records terminal events so a reconnect during a short window can replay; if sequence is older than retained buffer, return a typed `resync_required` snapshot event rather than pretending continuity. Backpressure never blocks the runtime: terminal events wait in the subscriber queue until overflow policy disconnects that subscriber.

HTTP implementation uses `std.Io.net` listener/server primitives or a bounded accept loop with explicit connection tasks. It must bound header/body sizes, header count, slowloris timeouts, concurrent connections, and per-connection outbound buffers. Request parsing is a small strict HTTP/1.1 implementation (or std.server helper if verified sufficient) with Content-Length/chunked handling for JSON bodies; no multipart file upload beyond documented bounded forms unless implemented/tested. Responses set Content-Length or use chunked SSE, never rely on connection close for framing except deliberate close.

### 22.4 Local web authentication and CSRF

Preserve original invariants as acceptance tests: bind loopback; random high-entropy token per server start; token accepted via `Authorization: Bearer` or HttpOnly/SameSite=Strict cookie set by an authenticated bootstrap; validate Host against the actual loopback origin/port; validate Origin on browser-changing requests (and require JSON content type); reject requests lacking auth except the bootstrap/static flow as designed; constant-time token compare; no CORS wildcard; CSP restricts scripts/images/frames as original; no token in logs. Cookie name can remain compatibility-compatible where web JS expects it, but new v1 endpoints use header auth from the page. WebSocket upgrades, if introduced later for steering, perform the same auth/origin check before upgrade.

Terminal/workbench human actions are authorized as the local user. They are still path/root checked because browser content compromise must not turn the API into arbitrary file/command access. A CSRF/XSS bug should not become host compromise; CSP and strict DOM/text rendering are part of the boundary.

### 22.5 A2A integration (proposed)

A2A is not present in the reference tree. The design makes it an **inbound/outbound adapter over AgentManager/Turn service**, disabled by default and never a privileged back door.

- **Agent Card:** `GET /.well-known/agent-card.json` describes agent identity/capabilities/skills, supported transports/content types, authentication schemes, and limits. It must not leak local paths, session IDs, model credentials, or tool internals. Capabilities reflect policy (e.g. no file writes or no spawning if not enabled).
- **Task mapping:** an A2A `Task` maps to a zhand task handled by a dedicated top-level agent/session namespace. A2A message parts map to text/data/file references after schema/size validation; unsupported parts get a typed error. Task state maps: `submitted -> submitted/working`; `working` while turn/child agents run; `input-required` for approval/clarification; `completed` on final reply; `failed` on terminal error; `canceled` on cancellation. Artifacts are bounded content or explicit download handles, never arbitrary host paths.
- **Transport:** JSON-RPC 2.0 methods (`message/send`, `message/stream`, `tasks/get`, `tasks/cancel`, push-notification config if supported) over HTTPS/HTTP as configured. Streaming reuses the event/sequence projection; resumability is explicitly specified rather than assumed by the A2A version.
- **Authorization/tenant isolation:** inbound authentication/authorization is configured (bearer/OIDC/reverse-proxy asserted identity) and mapped to an owner/tenant. Each A2A task gets its own namespace/session/workspace capability, budget, tool policy (never automatically user-equivalent shell), rate limits, and concurrency quota. Two inbound tenants cannot see each other’s sessions/events/artifacts. Untrusted text is data/instructions in task context but cannot alter policy.
- **Security:** no direct exposure to the personal local web token; no shell/network tools unless explicitly granted to the A2A profile; SSRF-safe artifact fetch/push; audit identity and task IDs; outbound callbacks validated/allowlisted. Remote TLS terminates at the server adapter/reverse proxy; native server TLS is not required in the first A2A phase.

### 22.6 SDK and embedding (proposed)

The first stable SDK is the **application service API inside the Zig package**, not a stable C ABI of internal structs.

- **Zig module:** exported `zhand` module with `App.init`, session/turn/agent/race operations, event subscription, allocators/Io supplied by the embedder. Types needed by callers are public and documented; internal modules remain private. Evolving pre-1.0 APIs follows semantic versioning with deprecation notes.
- **Language-neutral SDK:** a stdio JSON-RPC 2.0 process mode (`zhand sdk`) exposes the same versioned commands and event notifications, reusing HTTP DTOs. This is simpler and safer than a C ABI and supports Python/Node/Go/Rust editors. Framing is newline-delimited JSON or Content-Length JSON-RPC; one documented framing, bounded messages, stderr logs separated from protocol.
- **C ABI (later, optional):** only if a native embedding use case justifies a small opaque-handle API. Do not expose Zig structs/Slices/allocators across C; wrap create/open/send/cancel/next-event/free with a documented owner and thread model.
- **Plugin ABI:** not in scope. External capabilities use MCP, tools compiled into a distribution, or workflow definitions. This avoids ABI/version/sandbox problems before the runtime stabilizes.

### 22.7 Workflows and team integrations (proposed)

- **Workflow engine:** a bounded, versioned definition of steps over agents/tools/approvals/conditions (sequential, parallel fan-out, wait-all/any with limits, branch on typed result, retry policy). It is an orchestrator client of AgentManager, not a second agent loop. Definitions come from trusted local files/API; model output cannot install workflows. Every run has a workflow ID, step state, budgets, cancellation, and durable sidecar log. No arbitrary code/turing-complete script in the first version; conditions are a small expression language over declared fields.
- **Team/chat adapters:** transport adapters (webhook, chat service, issue tracker) translate external events to authorized Turn/Task requests and format outcomes. They are optional compiled integrations or small out-of-process bridges over the SDK/API, not core dependencies. Identity mapping, replay/idempotency, rate limits, artifact links, and explicit permission profiles are mandatory. No integration grants shell access merely because a message arrived from a team channel. OAuth/webhook secrets use the auth store and redaction.

---

## 23. External dependencies

### 23.1 Policy

The default build should contain **no third-party Zig packages** in the core runtime. A dependency is accepted only if (a) std cannot reasonably provide the capability, (b) it is maintained/pinned and compatible with Zig 0.16.0, (c) it can be isolated behind an adapter, and (d) its security/licensing/maintenance risks are understood. System executables that are already product requirements (`bash`/`sh`, `git`, `$EDITOR`, browser opener) are separately declared runtime dependencies with typed availability errors.

### 23.2 Evaluation by area

| Area | Decision for first parity release | Why / std coverage | Alternatives evaluated | Risks and mitigations |
|---|---|---|---|---|
| HTTP client + TLS | `std.http.Client` + `std.crypto`/CA bundle behind `Transport` port | Verified in 0.16 with explicit `io`/allocator; TLS and proxy fields exist; no extra package initially | libcurl C binding; third-party Zig HTTP clients | Std API is young; proxy/redirect/streaming behavior may have gaps. Phase 0 probe and Phase 2 integration tests cover SSE, cancellation, proxies, custom CA, and the supported HTTP behavior. Keep the port narrow so a C/libcurl adapter can replace it without touching providers. Do not claim any unverified external package supports 0.16 |
| HTTP server | Small HTTP/1.1 layer over verified `std.Io.net`/`std.http.Server` where suitable | Loopback JSON/SSE only; requirements are narrow | Framework packages, C server libs | Header/body parser security. Fuzz tests, strict limits; no TLS server initially; reverse proxy for remote |
| JSON | `std.json` + typed codecs; bespoke v1 formatter for FreeHand byte compatibility | Std covers parsing/stringify and unknown values | `zig-json` style packages; C JSON libs | Python-compatible indentation/escaping/floating formatting differs; implement/test codec, do not force std format where goldens differ |
| Terminal control | Custom ANSI/termios via std POSIX/C APIs on Unix; Windows console later | Product already has a custom TUI; no full framework desired | libvaxis/notcurses/ncurses | Width/Markdown/key parsing work; isolate terminal layer and test PTY; no dependency lock-in |
| Unicode width/segmentation | `std.unicode` for validation; checked-in generated width table (and later grapheme data) | Std has UTF-8/codepoint tables but not complete wcwidth/terminal emoji cluster rules | C `wcwidth` (platform-inconsistent), ICU (huge), Zig Unicode package | Table version mismatch across terminals. Pin Unicode version, tests for CJK/emoji/ambiguous widths; document approximations |
| Markdown | Interface first; either a tested common-subset Zig renderer or vendored C `md4c` (candidate, MIT) | Existing TUI expects Markdown; std has no parser. C library is small/portable, but must be spiked with Zig 0.16 build/link and static binary | pulldown-cmark via C++ (no), full CommonMark from scratch (large), basic subset only | Rendering fidelity vs dependency/size. Start subset for parity-critical constructs; only vendor md4c after license/build/security review and tests; escape control sequences either way |
| Regex | Internal bounded Thompson-NFA subset for `grep` and textual classifiers; literal/structured checks elsewhere | Avoids backtracking and C ABI; original regex-lite use is small | PCRE2, RE2, POSIX regex | Subset semantics differ from PCRE. Document supported syntax, compile with size limits, never use regex for security authorization of shell commands |
| Git | System `git` executable via hardened VCS adapter | Worktrees/snapshots already require Git behavior; libgit2 would diverge and add binary size/dependency | libgit2, pure Zig Git | Git missing/old/quirky config. Version probe, hardened flags, typed capability error, fake VCS for tests; parse porcelain/stable formats carefully |
| Process/PTY | `std.process.spawn(io, ...)` + OS APIs (`std.posix`/libc termios, signals; later Windows APIs) | Std provides spawn/wait/stdio; PTY details platform-specific | libuv, external pty libs | Process-group/session setup and sandbox portability. Thin `process`/`platform` adapters, real-process tests, never leak OS types into core |
| Config/front matter | JSON via std/codec; minimal front-matter parser for `SKILL.md` | Original reads only simple `---` key/value with folded/quoted basics; no YAML dependency needed | full YAML parser | Unexpected YAML features; match original subset, test, document unsupported syntax |
| Compression | `std.compress` where supported (HTTP content encoding, gzip artifacts) | Std has compression modules; no extra package for basic gzip/deflate | zlib/zstd C libraries | Algorithm/API coverage and zip-bomb limits. Verify during Phase 0/2 transport work; cap decompressed sizes; add optional lib only if std lacks required decoder |
| Crypto/base64/hash | `std.crypto` (SHA-256, random), `std.base64` | Sufficient for PKCE, digests, tokens | OpenSSL/libsodium | Platform entropy/CA handling; test secure random failure; no home-grown crypto |
| SQLite/database | None; JSON/JSONL source of truth, rebuildable indexes | Original core doesn't need a DB; preserves inspectability/FreeHand compatibility | SQLite | Search performance on huge histories. Mitigate streaming/bounded cache; add optional index only if benchmarks prove need |
| Logging/tracing | Custom bounded structured logger + std.debug; journal/trace own formats | Need stable fields/redaction/rotation not a general framework | third-party loggers/metrics libs | Keep adapter small; no hidden global state |
| Testing | `std.testing`, custom fake transports/VCS/clock, PTY harness | Existing tests are custom; no external requirement | test frameworks, mock libs | Small helper library inside `tests/` only; keep allocator leak detection/hermetic temp homes |
| Package manager/build | Zig build with pinned 0.16.0; no packages initially; `build.zig.zon` only when accepted | Avoids transitive/unverified code | Fetch dependencies by URL | Pin hash/review; license inventory; reproducible offline build where possible |

### 23.3 External runtime tools and platforms

| Tool | Required for | Fallback/behavior when absent |
|---|---|---|
| `bash` or POSIX `sh` | Existing bash tool | Typed tool result/error; do not silently substitute a different shell semantics |
| `git` | Snapshots, worktree flow, proposed race Git isolation/apply | Core agent still runs; Git features disabled with explicit message; race requires Git or approved isolated copy |
| `$EDITOR` | TUI `/context` editing | Error notice; manual path guidance |
| Browser opener (`open`/`xdg-open`) | `zhand web` convenience | Print URL; `--no-open` works |
| `gh` / remote credentials | Original optional PR creation | Return explanatory failure; core Git operations unaffected |
| OS sandbox facility | Enforced process confinement (proposed) | Policy must fail closed if sandbox required; otherwise report `unsandboxed` explicitly |

Licensing review at implementation time: Zig std is MIT; vendored candidate md4c is MIT; existing web icons/fonts/licenses remain as in the reference `web/*.LICENSE` and must be preserved in embedded assets. No GPL/AGPL dependency is planned for the distributed binary.

---

## 24. Testing architecture

### 24.1 Principles

- Tests must run **without real API credentials or internet** by default. Live-provider smoke tests are opt-in and never gate CI correctness.
- Every subsystem has a seam that is cheap to fake: `Io`/allocator, clock, random, transport, filesystem temp root, process runner (real or fake), VCS (real git in temp repo or fake), credential provider, scheduler queues.
- Conformance is separated from improvement: a v1 compatibility suite records legacy behavior; new behaviors (permissions, agents, races) have their own specs and cannot accidentally change v1 outputs.
- Tests assert structured values/events and bounded resource behavior, not timing sleeps where a deterministic ordering primitive can be used. Real-time tests use generous upper bounds only for OS/PTY/network integration.
- The existing 184 tests are a starting oracle. Port test *intent* first to Zig's `std.testing` fixtures; keep golden files from the reference `tests/golden` under `tests/conformance/fixtures` (copies, never modifying the reference tree).

### 24.2 Layers and required coverage

1. **Pure unit/property tests:** IDs, config validation/defaults, canonical JSON/unknown fields, token estimates/fingerprints, compaction cut selection, transcript edit diff/validation, permission precedence, path containment, URL/Retry-After parsing, budgets/ledgers, workflow expressions, race scoring/selection, SSE parser, UTF-8/editor/width. Property generators cover arbitrary Unicode, nesting depth, numeric edge cases, path/symlink shapes, and permission rule sets.
2. **Codec/golden tests:** v1 FreeHand files byte-compatible outputs (sessions list/export MD/HTML/trace/stats/JSON events/Python-style formatting), trace verification/tamper, migration/mixed v1-v2. Golden updates require explicit review and a note in the change.
3. **Provider protocol tests:** request serialization per provider/profile; stream decoders over valid/truncated/split/oversized fixtures; tool-call chunk merge; reasoning/signature replay; usage/cost normalization; error/retry decisions; 400 recovery triggers. A fixture runner lets a file contain chunk boundaries, HTTP status, headers, and expected normalized events/response.
4. **Transport integration:** fake local HTTP server (plain) for headers/body/status/redirect/chunked/SSE/connection drop/idle timeout/Retry-After/401 refresh/stream_options fallback. TLS tests use a test CA/cert generated in-test or trusted fixture and verify failure paths; no external hosts.
5. **Agent state-machine tests:** scripted fake model/tool/clock/cancel yields deterministic step/event/outcome traces for final reply, multi-step tools, invalid args, empty replies x3, max turns/cost/context, refusal, usage limit, incomplete/continue, each recovery action, edit-before/mid/after call, interruption/partial keep, queued-message delivery/return, crash recovery. Assert committed snapshots/meta/journal and no duplicate items/calls.
6. **Tool/process tests:** real shell/POSIX child in temp workspace: timeout kills descendants, cancellation, output spool/truncation, exit/signal metadata, env filtering, cwd, hooks pre/post; typed file tools with symlink/TOCTOU corpus and permissions allow/ask/deny; proposed `git_*` in temporary repos; MCP stdio/HTTP with fake server, large/binary/image results, malformed JSON, timeout/death; no credentials in logs.
7. **Persistence/locking/fault injection:** concurrent process open/commit/lease conflicts, atomic rename faults, partial writes, truncated JSONL, crash simulation at each commit point, last-good restore, fork isolation, deletion safety, file permissions (POSIX), unknown fields retention. Tests use multiple real child processes where OS locks are part of the contract.
8. **Scheduler/concurrency:** injectable clock/timer queue and controllable fake effects; test limits/permits, priority/fairness, cancellation before start/during effect/at completion, deadline race, cancellation of stuck process, shutdown drain, queue overflow/backpressure, nested agent wait/deadlock detection, no leak of tokens/futures/permits across many iterations. Add real-I/O stress tests with many concurrent fake model servers and CPU-count variations. Assert bounded live thread count (adapter-specific) rather than exact scheduling order.
9. **Multi-agent and race:** fake agents/workspaces with deterministic completion/failure orders; budget grants/rollup/exhaustion; permission subset escalation attempts; mailbox bounds; cascade cancellation; orphan recovery. Race tests with real temporary Git repos: clean/dirty/detached/no-repo, worktree creation failure, patch freeze with untracked/binary/delete/rename, validation pass/fail/timeout, judge malformed/abstain/tie, random identities hidden, target moved/conflict/rollback, apply idempotency, cleanup failure, crash during apply, cancellation at every state, unused-budget accounting. Judge fake scripts are data; no real model needed.
10. **Application/interfaces:** headless stdout/stderr/exit codes and NDJSON schema/golden; session command tests; web HTTP auth/Host/Origin/Content-Type/body limits/routes/error envelopes/SSE cursor/reconnect/resync; workbench path authorization and Git/PTY actions; TUI reducer snapshots/width/editor/Markdown safety and PTY E2E (full turn, streaming, queue, interrupt, resume replay, terminal restore, resize, CJK, colors); proposed A2A auth/task state/tenant isolation and SDK JSON-RPC framing.
11. **Cross-platform and fuzz:** CI matrix Linux/macOS (Phases 0–7 first; Windows is a separate later subproject) with path/case/locale/timezone variations. Fuzz SSE/JSON/HTTP headers/input escape sequences/path validation; run under allocator leak checking and optional sanitizer/Valgrind where available. Fuzzers are deterministic-seed and have time/size bounds.
12. **Performance/regression:** synthetic fake provider benchmarks for large transcript serialization/estimates/compaction cuts, scheduler throughput/cancel latency, session load/save, 20 MB tool output spooling, SSE parse throughput, and 8–64 logical agent fan-out with fixed workers. Store baseline metrics with generous thresholds; performance regressions fail only when meaningful/noisy budgets exceeded.

### 24.3 Measurable acceptance criteria for critical subsystems

These are engineering gates, all testable offline unless noted.

| Subsystem | Acceptance criterion |
|---|---|
| Agent loop parity | Replaying the scripted scenarios reproduces v1 outcomes/status and required event order; no duplicate user/tool items; all stop conditions covered; interrupted turns close/preserve items as specified |
| Provider protocol | Request JSON matches canonical fixtures for every provider/profile; recorded SSE streams decode identically when split at arbitrary byte boundaries; failure classification/recovery table has a test per row; cancellation during stream exits within 2 s with no leaked task |
| Persistence | Every committed v1 golden file is byte-identical; crash injection at every write/rename/fsync boundary reopens to old or new valid revision (never partial); two-writer conflict yields exactly one commit and one typed conflict; no stray temp files on success |
| Compaction | Never cuts a call/result pair; no replacement unless estimate decreases; archive exists and is valid; edit during summarization is preserved and compaction aborts cleanly; no tool call is made by the summary request |
| Tools/process | Timeout/cancel kills all processes in group in normal test (including spawned child) within timeout+grace; output spool contains full output while model preview is bounded; invalid args never execute; permission decision is made before side effects; secret test values never appear in stored logs/events/exports |
| Bounded concurrency | With limit N and 4N runnable effects, never more than N class effects/global effects execute, no task is lost, cancel stops queued work before it starts; 10-minute stress run shows stable threads/memory/permits and zero leaked children/fds |
| Multi-agent budgets | Sum of all descendant spend never exceeds granted root; failed/canceled children release only unused reservation; depth/count/cap violations reject before spawn; a child cannot obtain a tool not in its effective policy |
| Race | For every terminal state, exactly one recorded outcome and artifact manifest; racers cannot observe/mutate target or siblings; validation runs only in isolated workspace; winner apply verifies base and rolls back on injected failure; cancel at any state leaves no unknown active child/worktree; unused budget reconciles exactly |
| Security | Traversal/symlink corpus has zero escapes for typed file tools; `ask` without an approver denies; approval cannot be reused for a different digest/tool; web auth matrix rejects missing/wrong token, Host, Origin, Content-Type, and cross-tenant access; sandbox-required mode refuses to run if confinement cannot be established |
| TUI | PTY tests restore terminal modes/cursor/paste on normal exit, error and SIGINT; no model text can emit raw terminal controls; long/CJK input wraps/moves by cells; events render without blocking input; Esc cancels current turn only |
| API/A2A/SDK | Same command through CLI/web/SDK produces identical domain outcome/session changes; SSE reconnect replays exactly missing events or returns resync; inbound A2A tasks honor per-tenant policy/budgets and cannot reach another session's files/events |
| Performance budgets | After targets are measured on a reference machine, idle RSS, startup, 1 MB session open/save, 8-agent fan-out, and cancel latency stay within documented regression bands; no unbounded queue/thread growth under load |

### 24.4 Test tooling and project integration

`zig build test` runs fast unit tests by default. Additional build steps: `test-integration`, `test-conformance`, `test-pty`, `test-stress`, `test-fuzz-smoke`, `bench`. A test fixture module creates unique temp `$FREEHAND_HOME`/workspace directories, sets env per child process (never process-global where avoidable), registers cleanup, and verifies no files left. Fake model servers bind 127.0.0.1 random ports and implement SSE/JSON scripts; fake auth server handles PKCE/token refresh; fake VCS/process implementations are used only for deterministic failure injection, with real Git/shell tests ensuring no mock drift.

Differential tests against the Rust `reference` binary (built externally with output outside the reference tree) and optionally FreeHand remain a **release compatibility gate**, not a normal unit dependency. The harness runs both against the same scripted provider, compares requests/transcripts/meta/journal/stdout/events/exit codes and cross-resumes sessions. If an external binary is unavailable, checked-in goldens cover the same contracts. Benchmarks in `BENCHMARKS.md` measure coding-task performance, not runtime speed; do not use them as latency benchmarks.

---

## 25. Performance considerations

### 25.1 Where the original costs time/memory

- Serializing/parsing/cloning large `Value` trees for requests, compaction, edits, and estimates.
- Keeping the full conversation and many copies in memory; tool outputs read up to 4 MB into memory and copied into previews.
- Per-turn process spawn plus multiple threads for web turns, watchers, tailing, and connections.
- Blocking retry sleeps and stream callbacks on agent threads.
- Rehashing/estimating full transcripts at many points; Python-compatible JSON formatting and dynamic intermediate maps.
- Full-body JSON request construction before sending; large web assets are embedded (fine, static) but workbench/file endpoints can load big data.

### 25.2 Design measures

- Typed snapshots avoid repeated dynamic tree traversal; estimates traverse typed blocks with direct counters (precomputed per-item character/token estimates cached by content hash where useful). Never recompute base64 image length each step; cache image metadata.
- Request bodies stream through a counting/hashing writer; content-length may require a size pass or buffered spool when protocol requires it. For most JSON bodies, a per-request arena/spool bounded by limit is acceptable; optimize only after measuring.
- Compaction uses prefix fingerprints/cached item estimates to find cut points; archives are file-to-file/copy-on-write where possible; do not deep-clone the whole transcript when an immutable shared snapshot already exists.
- Tool output streams directly to disk with a small ring for preview; no 4 MB allocation for every command. Web terminal scrollback stays a bounded ring.
- One binary, embedded compressed/uncompressed assets included directly; startup parses only global config and needed session, lazily loads web assets/models icons on demand.
- Scheduler avoids per-step OS thread creation and process-per-turn by default; queues/futures are reused. Process-per-session isolation is optional. Thread-local pools/buffers only where owned and bounded.
- Cache HTTP/TLS client/connection pool within provider adapter as std.http allows; respect keep-alive; DNS/TLS cost is amortized. Don't create a client per request.
- JSON parsing avoids duplicate string copies: parse into an arena that stays alive through request processing; typed fields borrow from that arena until owned items are materialized. This is safe because effect handles keep snapshot arenas alive.
- TUI coalesces deltas and renders live region at a bounded frame rate; scrollback lines are emitted once, not repainted every frame. Markdown parsing incremental by completed blocks where possible.
- Web SSE writes small frames with buffered writer; no JSON DOM for hot deltas (direct typed writer); heartbeat/timer avoids busy loops.

### 25.3 Proposed performance budgets (to be validated, not claims)

On a typical x86_64 Linux development machine, release build (`-O ReleaseSafe` for release reliability; `ReleaseFast` benchmark comparison):

- cold startup to TUI/CLI ready: target < 50 ms excluding terminal/network; headless argument parse < 10 ms;
- idle resident memory with one open session: target < 15 MiB plus loaded model/transcripts; web server idle < 20 MiB;
- 1 MiB transcript load/validate/estimate/save: target < 100 ms each on local SSD; no O(n²) behavior as items increase;
- SSE decode overhead: >= 20 MiB/s on synthetic frames with bounded allocations; stream deltas delivered to UI within one frame (~33 ms) when not backpressured;
- cancellation: queued effect stops immediately; in-flight HTTP observes cancellation within 100 ms when I/O is responsive; process group receives signal immediately, with configured kill grace; shutdown target < 5 s with no active stubborn processes;
- scheduler: 64 logical agents waiting on 8 model/8 process effects with no thread growth beyond configured pools and queue/state memory linear in agent count;
- tool output: 100 MiB stream to disk with constant memory (bounded ring), model preview generation time dominated by disk I/O;
- race overhead excluding model time: worktree create/status/apply O(repo git status) and no full copies for Git isolation; N racers bounded by configured concurrency.

### 25.4 Optimization discipline

Correctness and cancellation first. Establish baselines with fake providers before optimizing serialization/estimates. Use allocator profiling, counters (bytes allocated, peak live, parse nodes, JSON bytes), and focused benchmarks; avoid custom caching that introduces invalidation bugs until a measured bottleneck justifies it. Never trade away bounds/ownership for small throughput gains. Release optimization should favor safety (`ReleaseSafe`) unless a measured, documented need for `ReleaseFast` exists; panic=abort may reduce size but reduces recovery, so release profile is decided in Phase 11.

---

## 26. Platform compatibility

### 26.1 Original platform assumptions

The reference is Unix-centric at compile time and runtime: `std::os::unix`, libc process groups/flock/termios/PTY/signals, `/bin/sh`, `bash -lc`, `xdg-open`/`open`, Unix-socket daemon, file modes 0600/0700, and Unix paths in web/snapshot code. It is marketed for Linux/macOS and has macOS WKWebView/Android packaging wrappers. Windows does not compile/behave equivalently.

### 26.2 Target matrix

| Platform | First parity target | Core agent/headless | TUI | Web/workbench | PTY/terminals | Sandbox adapter | Notes |
|---|---|---|---|---|---|---|---|
| Linux x86_64/aarch64 | Yes (Phases 0–7) | Full | Full (terminfo/ANSI assumptions, no dependency on terminfo db) | Full | POSIX PTY | Landlock/seccomp/userns if available; otherwise explicit unsandboxed | Primary CI and reference |
| macOS (arm64/x86_64) | Yes | Full | Full | Full + existing opener | POSIX PTY | Seatbelt/container where supported; otherwise explicit | CA/cert, file locks, process group semantics tested |
| Windows x86_64 | Later, only if Q3 places it in scope (after Phase 7 parity; Phase 11 decision) | Core/headless initially | Console adapter later | Web server/workbench maybe before TUI | ConPTY later | AppContainer/Job Objects later | PowerShell/cmd vs bash: bash tool only if a compatible shell is configured; command semantics differ, must not pretend parity. Path locking/ACLs/rename atomicity differences |
| Android | Not first parity | Possible core library via cross-compile and termux-style shell | No | Mobile shell uses web assets | No | OS app sandbox | The existing packaging wrapper is not a product architecture requirement; decide separately |
| WASI/browser | No | Not suitable for spawning Git/shell | No | No | No | Host capabilities | Could host a constrained provider-only library later, not zhand agent |

### 26.3 Portability rules

- Domain/runtime code imports no POSIX types. OS differences live in `platform`, `process`, `workspace/path`, `termios/pty`, `lock`, `signal`, and `shell` modules.
- Filesystem path semantics: keep byte paths on Unix; Windows adapter converts WTF-8/WTF-16 and handles case-insensitive collisions/reparse points. Path containment checks cannot be shared as naive string logic.
- Locking: POSIX advisory locks are not identical to Windows byte-range locks; lease/CAS protocol must not rely solely on per-process lock semantics. Single-writer correctness should hold with atomic file operations/revision checks where locks differ.
- Signals vs console events: app-level cancellation API is primary; signal/console handlers only translate to scoped cancel requests.
- Shell: `bash` tool requires a POSIX-compatible shell on Unix. On Windows, either require an installed `bash` with documented path/cwd/env behavior or introduce a separate `powershell`/`cmd` tool; do not silently run `-lc` with incompatible semantics.
- Line endings/config: generated JSON/text uses `\n` for compatibility; reading tolerates `\r\n`. PTY terminal bytes pass through unchanged. Git `core.autocrlf` is user/repo policy.
- End-of-file, rename-over-existing, fsync-directory, symlink creation, permissions, and case sensitivity have platform tests. Features unavailable on a platform return typed `unsupported_platform` capability errors, not panic.
- Web assets/openers/notifications are optional adapters; core and localhost API still work headlessly (except browser launch).
- Cross-compilation and static linking are build goals where libc/shell runtime permits; the binary still depends on OS shell/Git by feature. Android/macOS wrapper shells are separate from core portability.

### 26.4 CI matrix

Linux (glibc and musl if supported for build), macOS current + previous major, later Windows; `ReleaseSafe` and Debug test runs; real Git/shell present in test images. Path/case/timezone/locale tests run on each. Sanitizer/valgrind availability differs; allocator leak checking is default in Debug tests. Fuzzing runs on Linux with time limits.

---
## 27. Risks and trade-offs

### 27.1 Principal risks

| Risk | Likelihood / impact | Why it exists | Mitigation and tripwire |
|---|---|---|---|
| Zig 0.16 std API churn, especially `Io`, HTTP, JSON | High / High | Compiler/std are evolving; design depends on explicit I/O/futures | Pin compiler; compile probes; isolate `transport`, `process`, codecs behind ports; Phase 0 CI; upgrade only as a scheduled task with full conformance |
| `std.http` lacks a needed production feature (proxy auth, custom CA behavior, streaming cancellation, HTTP/2) | Medium / High | Young implementation; original used ureq/native certs | Phase 0 probe and Phase 2 integration tests cover the required matrix; if gaps are blocking, implement a narrow libcurl C transport adapter behind the same port after review; do not spread workarounds into providers |
| Lossless typed conversation becomes complex or silently drops vendor extensions | Medium / High | Three providers with native blocks/fields and model-edited transcript | Extension/wire fields + provider projection tests; refuse incompatible migration; golden round-trip on real fixtures; keep v1 codec independent |
| Compatibility formatting/behavior drifts | High / Medium | Typed rewrite changes ordering/number formatting/note placement/event timing | v1 conformance suite and optional differential tests are release gates; features default to compat; documented behavior changes require ADR/release note |
| Security overclaim / bypass | Medium / Very High | Arbitrary bash cannot be path-confined without kernel sandbox; prompt injection | Explicit compatibility/unsandboxed labels; fail closed for required sandbox; deny/ask boundaries at runtime; security corpus; no use of prompts/regex as authorization |
| Path/symlink TOCTOU vulnerabilities in typed file tools | Medium / High | Path checks can race with filesystem mutations | Use directory handles/openat semantics/no-follow; platform adapters and race tests; restrict typed tools to roots; external command isolation separate |
| Cancellation leaks tasks/children/fds or frees memory too early | Medium / High | Futures, snapshots, process groups, nested agents | Ref-counted snapshots, completion barriers, scheduler owns `Future.cancel`, real-process descendant tests, shutdown/stress tests, arena ownership rules |
| Worktree/race complexity causes target corruption or orphan workspaces | Medium / High | Dirty repos, conflicts, crashes, Git quirks | Separate apply under lease with base verification/safeguard; freeze patches; real-Git matrix; never auto-apply; recovery lists orphans instead of deleting unknown data |
| Race costs/latency explode or judges select poorly | High / Medium | N agents + validation + judges; non-deterministic LLM judgment | Hard budgets/reservations/concurrency; objective gates first; blind/structured judges; `needs_human`; defaults conservative; cost shown before apply |
| Multi-agent deadlock/starvation | Medium / Medium | Nested waits and shared limits | Waiting does not consume workers; reserved interactive capacity; admission budgets; wait-for cycle detection; stress tests |
| Memory lifetime bugs from arenas/shared snapshots | Medium / High | Manual management, cross-thread effects | Ownership rules, no borrowed pointers across async boundary, completion barriers, Debug allocator/leak checks, fuzzing, code review checklist |
| Large outputs/histories exhaust memory/disk | Medium / Medium | Agent transcripts and tool outputs are unbounded by nature | File-first spooling, context caps, body/frame limits, quotas, compaction, disk checks, bounded queues |
| TUI rendering/width/Markdown dependency problems | Medium / Low-Medium | Unicode/graphemes/terminal variety; no std Markdown | Isolated renderer/width layers; subset-safe fallback; PTY/virtual-terminal tests; vendored C parser only if justified |
| Web/API compatibility and security regressions during redesign | Medium / High | Existing JS expects exact APIs/events/auth; new server replaces custom one | Legacy route adapter/schema tests against original web JS; auth matrix; CSP; fuzz HTTP parser; keep per-turn isolation optional until proven |
| Scope explosion: parity + agents + race + API + Windows | High / High | Assignment ambition exceeds original product | Phase gates in implementation plan; parity/critical path first; proposed features feature-gated; stop at each phase with shippable increment |
| Test suite misses real provider quirks | Medium / Medium | Fixtures can drift from live APIs | Maintain fixture provenance; opt-in live smoke suite; protocol adapters isolated; provider-specific regression corpus; monitor API changes manually |
| Git dependency/config hazards | Medium / Medium | Repository can execute hooks/fsmonitor/filters; missing/old git | Hardened flags/env, disallow hooks for automation where possible, explicit trust, capability error, version probe, no shell interpolation |
| Credential leakage through transformed output | Low-Medium / High | Redaction cannot catch arbitrary encodings | Minimize secret exposure first (env/files/network), register values, redact logs/traces, avoid secrets in argv, audit; document residual risk |
| Platform expansion weakens guarantees | High / Medium | Windows locks/signals/shell/PTY differ | Defer Windows; explicit capability matrix; platform-specific tests; no silent behavior substitution |

### 27.2 Key trade-offs and rejected alternatives

| Decision area | Chosen approach | Alternative rejected | Why |
|---|---|---|---|
| Internal conversation | Typed canonical model with lossless wire/extension fields | Keep raw JSON `Value` like original | Raw JSON is quick for initial port but keeps provider knowledge and unsafe implicit shapes throughout the runtime. Extensions retain compatibility without giving up types. |
| Persistence | v1 codec + additive v2 sidecars; JSON/JSONL | New v2-only store or SQLite-first | Breaks FreeHand interoperability and inspectability; DB adds dependency/migration without proven need. Sidecars let advanced features grow without forcing migration. |
| Concurrency | Explicit bounded scheduler over 0.16 `Io` effects | Thread per turn/agent; external actor framework | Threads/processes do not scale and lack shared budgets; framework semantics would still need cancellation/budget integration and adds dependency. |
| Cancellation | Scoped tree; scheduler owns future cancellation; process group signals | Global atomic + SIGINT | Global state is only safe under process isolation and makes embedded/server multi-agent cancellation ambiguous. |
| Agent execution process model | In-process scheduler default; optional worker process | Always one process per web turn | Original mechanism is costly/complex and duplicates behavior; optional worker keeps crash isolation where needed. Compatibility matters more than mechanism. |
| Model abstraction | Streaming semantic provider port with typed normalized events | Whole-response trait with pseudo-event callback; universal OpenAI wire model | Whole-response blocks cancellation/backpressure; a universal wire model loses provider-native reasoning/tool semantics. |
| Tool extensibility | Runtime registry with JSON-schema descriptors and capabilities; bash stays core | Tools as prompt commands only; plugin ABI immediately | Registry enables proposed typed tools/MCP/race isolation; plugin ABI early is a security/versioning burden. Bash remains for arbitrary work. |
| Security defaults | Permission engine + compatibility profile; explicit sandbox capability | Claim prompt rules/path checks make bash safe; or force sandbox everywhere | First is dishonest; second unavailable/breaks parity. Separate policy from OS enforcement and report capability honestly. |
| TUI | Custom inline ANSI/reducer; renderer interface | Full TUI framework dependency/full-screen rewrite | Preserves identity/behavior and minimizes dependency; interface allows Markdown/parser upgrade without coupling state to a framework. |
| Git/worktree | System `git` with hardened adapter | libgit2 or reimplement Git | Worktrees/commit semantics are already Git's; system reuse matches snapshots and lowers binary/dependency risk. |
| Race winner application | Separate verified apply with lease/safeguard, optional human | Auto-apply latest/first completed patch | Completion order is not quality; direct writes risk target corruption. Selection/application must be explicit and auditable. |
| HTTP client | std.http first behind Transport port | Immediately vendor libcurl or third-party client | Fewer dependencies if it meets the spike; port preserves fallback if std gaps block reliability. |
| Web server | Bounded custom HTTP/1.1 + same app service; optional worker | Keep per-turn subprocess/controller architecture | One semantic path; less thread/process churn; scheduler handles isolation. Compatibility routes and worker mode reduce migration risk. |
| JSON dependency | std.json + explicit v1 formatter | Assume std formatting equals Python/goldens | Exact v1 bytes require deliberate number/escape/order handling; hiding it in generic serializer would cause recurring golden failures. |

---

## 28. Open architectural questions

These are decisions not settled by evidence in the reference tree; each has a proposed default and a deadline so implementation is not blocked.

| ID | Question | Proposed default / options | Decide by |
|---|---|---|---|
| Q1 | Is byte/layout compatibility with FreeHand a hard release requirement for all single-agent files, or only import/export? | Treat shared v1 files and observable behavior as hard parity; v2 advanced sidecars may diverge. Confirm product owner. | Phase 0 exit |
| Q2 | Should new interactive sessions default to `ask`/`workspace_write` or preserve original unrestricted behavior by default? | Ship `legacy_compat` for sessions that explicitly opt in/for strict parity runs; default new installs to `ask` only after approval UX lands, with a documented security change. Do not silently claim parity while changing it. | Before the Phase 6 terminal parity release; default switch only after Phase 10B |
| Q3 | Which OS/shell platforms are first-class for v1? | Linux and macOS; Windows after parity as a separate Phase 11 subproject. Confirm whether Windows is a launch blocker; if yes, reduce proposed Phase 8–10 scope. | Phase 0 |
| Q4 | Are multi-agent and race committed product features or experimental labs? | Implement behind feature flag after Phase 7 parity (Phases 8–9); label experimental/versioned until race security/selection validation. | Milestone M4 |
| Q5 | What concurrency/agent limits and budget defaults are acceptable? | Limits in §12; default race 4 racers, max 8; max depth 2, logical agents 32–64; measure and tune. Expose config. | Phase 8 |
| Q6 | Should transcript editing remain the primary context API or become secondary to typed `/context` tools? | Preserve file editing indefinitely for identity/compatibility; improve validation/conflict handling; let model use typed tools optionally. | Phase 5 / 10A |
| Q7 | How much native FreeHand workbench behavior (SQLite state, desktop background server, Android/iOS shells) is in scope? | JSON workbench compatibility for web, no SQLite; preserve implemented macOS/Android wrappers in Phase 7D; additional shells are later product scope. Reassess after Phase 7/11. | Phase 7D / 11 |
| Q8 | Can provider switching mid-session be supported? | No implicit switching; explicit migration only when lossless. Original pins provider/base/key env on resume. | Phase 2 design review |
| Q9 | Which sandbox backends are required and on which OS? | Interface first; Linux Landlock/seccomp/user namespaces and macOS available profile explored in Phase 10B. If unavailable, `ask`/deny for process tools, and label unsandboxed compatibility mode clearly. | Before Phase 10B / security GA |
| Q10 | Do we need a tokenizer for exact context prediction? | No in parity; use provider usage baseline + character/image estimate, as original. Optimize only if compaction mispredicts materially; tokenizer is model-specific and expensive. | Phase 5 metrics review |
| Q11 | Should the server default to in-process runtime or optional worker process first? | In-process scheduler default; retain/implement worker only after parity if crash containment is prioritized. Test semantic equivalence early. | Phase 7 |
| Q12 | What A2A version/auth/tenant model is required? | Treat A2A as proposed adapter on AgentManager; no inbound exposure by default; bearer/OIDC behind config, per-tenant budgets. Pin a version only when implementing Phase 10C after spec review. | Before A2A implementation |
| Q13 | Is a vendored Markdown parser acceptable for TUI fidelity? | Start safe subset; vendor md4c only if subset fails conformance and license/build/size review passes. | Phase 6 |
| Q14 | Should workflow definitions be files, API objects, or both, and what expression subset? | Local trusted versioned JSON/TOML-like definition via config/codec + API; small non-Turing-complete condition set; no arbitrary scripts initially. | After Phase 7 |
| Q15 | What is the release artifact/optimization policy? | Static-ish binary per platform; default `ReleaseSafe`; measure size/perf before considering `ReleaseFast`/panic=abort. | Phase 11 |
| Q16 | What is the policy for persistent background agents/workflows after UI disconnect? | None by default; turns/races detach only when explicitly started as background tasks under service ownership; shutdown cancels or records interrupted state. | Phases 8 / 10C |

Open questions do not permit implementation to invent answers silently. Each resolved answer updates this table and, if architectural, an ADR.

---

## 29. Architectural decision records

ADR status values: **Accepted for design** (binding on implementation unless superseded); **Proposed extension** (applies only to proposed features until product approval).

### ADR-001 — Pin Zig 0.16.0 and isolate unstable std boundaries

- **Status:** Accepted for design.
- **Context:** Zig std/Io/HTTP is evolving; installed compiler is 0.16.0 with explicit `Io`, futures, and new writer/reader APIs. Code written from older examples will not be reliable.
- **Decision:** Pin 0.16.0 in toolchain/CI. All I/O receives `std.Io`; core uses verified primitives. Keep HTTP transport, process/PTY, filesystem locks, and serialization behind named modules/ports so future compiler migrations are localized. No unverified external package is assumed compatible.
- **Alternatives rejected:** Floating latest compiler; copying code from older Zig releases; depending on an external async runtime without validation.
- **Consequences:** Upgrades require a dedicated task with conformance run; adapters carry some extra interface code; design is grounded in compiler reality.

### ADR-002 — Typed canonical conversation with lossless provider extensions

- **Status:** Accepted for design.
- **Context:** Original provider-native `Value` transcripts leak vendor quirks into every subsystem but preserve behavior/compatibility.
- **Decision:** Core uses typed `Item`/`ContentBlock`/`ToolCall`/`ToolResult` with `wire`/`extension` carriers. Provider profiles project/digest; v1 codec preserves original files and exact wire bytes where required. Unknown fields survive rewrites.
- **Alternatives rejected:** Keep dynamic JSON as domain; fully universal lossy chat model; store only raw provider JSON and parse ad hoc at each use.
- **Consequences:** More codec/profile code, but type-safe engine, compaction, tools, and edits; provider-specific code is confined and testable.

### ADR-003 — Explicit bounded scheduler over `std.Io` effects

- **Status:** Accepted for design.
- **Context:** Original uses blocking threads/process-per-turn; proposed agents/races require many logical tasks with shared limits/cancellation.
- **Decision:** Agents are logical state machines. Potentially blocking work runs as scheduler-owned effects via `Io.concurrent` with class/provider/tool limits, deadlines, and futures. Scheduler coordinator alone calls `Future.cancel`; signals only enqueue scoped cancellation. `io.async` inline fallback is not used for blocking work.
- **Alternatives rejected:** Thread per agent/connection/turn; global cancellation flag; external actor framework with unknown Zig 0.16 support.
- **Consequences:** Predictable concurrency and cancellation; scheduler/queue correctness becomes critical and must be stress-tested; an optional worker-process mode remains for crash isolation.

### ADR-004 — Arena scopes plus immutable shared snapshots

- **Status:** Accepted for design.
- **Context:** Manual memory management can leak, use-after-free, or hold unbounded data if every value is heaped/shared. Rust relied on cloning/GC-like sharing patterns.
- **Decision:** Turn/effect/parse work uses child arenas; durable state has explicit owners/deinit; cross-task conversation reads use immutable ref-counted snapshots; no borrowed pointers cross async boundaries; tool outputs are file-first; all limits bounded.
- **Alternatives rejected:** One global arena; leak-and-exit for server; sharing mutable conversation with locks across effects; pervasive individual heap nodes.
- **Consequences:** Clear lifetimes and cheap cleanup; snapshot copies/reference counting must be implemented carefully; cancellation waits for effect handles before lease/workspace release.

### ADR-005 — Event-first runtime independent of interfaces

- **Status:** Accepted for design.
- **Context:** Original observer callback formats/pseudo-events inside provider calls and each interface has its own worker/controller wiring.
- **Decision:** Domain events with sequence numbers are the integration spine; provider adapters emit typed semantic stream events; UIs/APIs/journal are subscribers. Engine returns outcomes, not user text or ANSI/JSON transport frames. All interfaces use one application service.
- **Alternatives rejected:** UI callbacks embedded in core; separate TUI/web agent implementations; leaking vendor SSE names into UI/core.
- **Consequences:** Consistent behavior and replay/resume; event schema/versioning and bounded fan-out become explicit concerns.

### ADR-006 — Streaming provider port with provider profiles

- **Status:** Accepted for design.
- **Context:** Three APIs differ in native transcript format, streaming, tools, reasoning, caching, and errors; original interface returns only after completion.
- **Decision:** `ModelProvider.generate(view, sink, cancel)` with semantic stream events and typed failures; provider profiles own request body, stream state machine, digest, pairing/strip/capability quirks, and usage normalization. Credentials/tracing/retry are decorators outside adapters.
- **Alternatives rejected:** Universal Chat Completions wire format; whole-call-only abstraction; putting provider switches into Agent.
- **Consequences:** Precise cancellation/tracing and preserved vendor behavior; more contract fixtures; provider switching requires explicit lossless migration.

### ADR-007 — Baseline HTTP on `std.http`, fallback behind Transport

- **Status:** Accepted for design; revisit after the Phase 0 probe and Phase 2 transport integration.
- **Context:** `std.http.Client` compiles and provides request/TLS/proxy fields in 0.16, but maturity/feature completeness must be tested; original relies on ureq native cert behavior and streaming.
- **Decision:** Use std HTTP/TLS behind a narrow `Transport` port first. Spike streaming/cancel/proxy/custom CA/idle timeout early. If a blocking gap appears, add a libcurl C adapter behind the same port after review; do not wrap gaps throughout providers.
- **Alternatives rejected:** Immediate heavy dependency; assuming std is feature-complete without tests; reimplementing TLS.
- **Consequences:** Minimal default dependency; transport must be tested against real headers/TLS/abrupt closes; possible later C dependency/size impact.

### ADR-008 — Bash remains core; typed tools are additive and explicitly proposed

- **Status:** Accepted for design (bash parity); Proposed extension (tool set).
- **Context:** Original only exposes `bash`; assignment names many built-ins. Workbench has human file/Git functions but not model tools.
- **Decision:** Preserve bash schema/behavior and transcript identity. Add a composable registry and typed built-ins (`read`, `write`, `edit`, `ls`, `glob`, `grep`, `git_*`, later web tools) only as proposed, with permission/approval and tests. They reuse workspace/process/VCS capabilities and do not replace bash. MCP becomes first-class through the same registry; existing MCP CLI remains.
- **Alternatives rejected:** Pretend typed tools existed; remove bash; expose workbench APIs directly; give MCP implicit trust.
- **Consequences:** Better security/observability for common operations; larger tool/prompt surface must be rolled out carefully; bash remains the arbitrary-capability escape hatch requiring process policy.

### ADR-009 — Tool errors are outcomes; engine failures are diagnostics

- **Status:** Accepted for design.
- **Context:** Original mixes tool text, `BashError`, `Stop`, `ModelError`, and user strings.
- **Decision:** Invalid args/denials/non-zero exits become model-visible tool results (`is_error`) with stable codes; engine/provider/storage faults are typed diagnostics/outcomes; presentation formats user text only at boundaries. Output is spooled and previewed with structured metadata.
- **Alternatives rejected:** Throw/abort on tool failure; return all errors as strings; hide non-zero exits from the model.
- **Consequences:** Model can recover from tool problems; tests can assert categories; UI/log code must consistently map codes.

### ADR-010 — Permission/capability engine with an honest compatibility profile

- **Status:** Accepted for design; mode defaults open in Q2.
- **Context:** Original trust gating is prompt-only and bash runs with user privileges. Assignment requires runtime security. Claiming path confinement for arbitrary shell would be false.
- **Decision:** Enforce tool/path/process/approval policy in runtime; typed filesystem tools use directory-handle capability roots; process tools get scoped cwd/env/process groups/limits and optional fail-closed OS sandbox; `legacy_compat` explicitly preserves unrestricted behavior; approvals bind to normalized call digests; secrets/redaction and local-web controls are first-class.
- **Alternatives rejected:** Prompt-based security; regex-based command sandboxing; universal mandatory sandbox unavailable across platforms; silently breaking old automation.
- **Consequences:** Honest security posture and safer defaults later; more UI/approval/process-adapter work; compatibility profile must be clearly labeled in status/docs.

### ADR-011 — Session lease + revisions + atomic files; no database

- **Status:** Accepted for design.
- **Context:** Original file guarantees are uneven, concurrent web/CLI writes exist, and FreeHand compatibility is required. SQLite would break shared formats/inspectability.
- **Decision:** Use session lease, revision/CAS, atomic temp-fsync-rename writes, append-only journals, and compatibility v1 files plus additive v2 sidecars. Derived indexes are rebuildable; no DB dependency in parity.
- **Alternatives rejected:** Direct writes/last-writer-wins; migrate everything to SQLite; copy-on-write DB in hub.
- **Consequences:** Crash/concurrency correctness must be tested across processes; large-history search uses streaming/caches; advanced features have versioned homes without breaking v1 readers.

### ADR-012 — Worktree-isolated racers with separate validated apply

- **Status:** Proposed extension.
- **Context:** Required race design needs concurrency/isolation without corrupting target or trusting a single model output.
- **Decision:** RaceService uses AgentManager/Scheduler; Git worktrees pin base commits per racer; results freeze as diffs/manifests; validators and blind structured judges precede deterministic selection; applying winner is a separate leased, base-verified, rollback-capable operation; cancellation cleans up and accounts budget.
- **Alternatives rejected:** Multiple agents editing target directory; first-finisher wins; judge-only selection; automatic unverified apply.
- **Consequences:** Strong isolation/audit and reuse of Git; depends on Git/worktrees, costs N racers + validation/judges, requires robust cleanup/recovery tests.

### ADR-013 — Custom inline TUI with pure reducer and renderer interface

- **Status:** Accepted for design.
- **Context:** Original TUI is custom inline over scrollback; full-screen framework would change identity and add dependency. Markdown/Unicode need careful handling.
- **Decision:** Keep custom terminal adapter/input/editor; pure event reducer/view state; renderer behind interface; pinned Unicode width data; Markdown safe subset or reviewed vendored parser; no raw model control sequences. Optional full-screen/mouse/etc. only as later additions.
- **Alternatives rejected:** Third-party full-screen TUI framework; web-only interface; terminal-to-DOM style coupling.
- **Consequences:** Smaller dependency footprint and testable UI; more in-project text layout work; Markdown fidelity must be verified.

### ADR-014 — Embedded web assets and compatibility-first local API

- **Status:** Accepted for design.
- **Context:** Existing web JS/workbench is large and parity-tested; replacing it end-to-end in the first Zig release is risky. Original web API has specific auth/event semantics.
- **Decision:** Embed existing assets via `@embedFile`; keep legacy endpoints/events under compatibility mapping while introducing versioned v1 API over the same app services. Preserve loopback/token/Host/Origin/CSP protections. Serve/runtime in-process by default; optional worker process. No remote bind/TLS server initially.
- **Alternatives rejected:** Rewrite web UI simultaneously; open remote HTTP by default; keep per-turn process as only possible model.
- **Consequences:** Front-end can migrate incrementally; route compatibility layer is real work; auth/security tests gate every step.

### ADR-015 — MCP via registry, not shell-only, for proposed releases

- **Status:** Proposed extension (existing CLI/daemon preserved).
- **Context:** Original MCP works but is only reachable through bash; model must construct CLI calls. Assignment expects tool integration.
- **Decision:** Keep CLI/daemon for compatibility and user management; additionally connect configured servers and expose tools through the typed registry with namespaced names, schema validation, permissions, approvals, spooled results, and registry revisions.
- **Alternatives rejected:** Remove CLI; auto-export every server tool without permission; run MCP in core process without limits.
- **Consequences:** Better usability/security; server metadata is untrusted input; lifecycle/caching/reconnect must be bounded.

### ADR-016 — Versioned APIs and resumable events; A2A/SDK as adapters

- **Status:** Accepted for design (v1 API); Proposed extension (A2A/SDK/workflows/team).
- **Context:** Original transports expose controller internals/events only; assignment asks for HTTP/A2A/SDK/team support. A2A etc. absent.
- **Decision:** Commands/DTOs versioned separately from storage; SSE has sequence/cursor/resync/backpressure. A2A/JSON-RPC modes are opt-in adapters with per-tenant policy, budgets, auth; SDK is public Zig module plus stdio JSON-RPC, not internal ABI. Team/workflow integrations live outside core.
- **Alternatives rejected:** Storage/schema leaked directly; A2A enabled by default with user powers; C ABI first; workflow engine in agent loop.
- **Consequences:** Stable external contracts and safe composition; more protocol tests/security surface; features gated until Phase 10C.

### ADR-017 — No third-party packages initially; evaluate narrow exceptions

- **Status:** Accepted for design.
- **Context:** Std covers most needs but not Markdown; HTTP/regex choices have security/maintenance consequences.
- **Decision:** Start with no third-party Zig packages; use std plus small in-project modules and system Git/shell. Internal bounded NFA regex subset; Markdown behind interface with vendored `md4c` only after spike/review; HTTP fallback considered separately. Every dependency requires version/lock/license/platform/security review.
- **Alternatives rejected:** Pull a framework for each concern; assume an external package supports 0.16 without verification; write a full Markdown/Unicode/regex stack before measuring need.
- **Consequences:** Small reproducible binary and fewer supply-chain risks; more code to own; review discipline required for optional C dependency.

### ADR-018 — Stage proposed capabilities after single-agent parity

- **Status:** Accepted for design.
- **Context:** the reference tree has no multi-agent/race/typed tools/A2A; trying to build them before parity would obscure regressions and inflate risk.
- **Decision:** Implementation follows the phase order in `IMPLEMENTATION_PLAN.MD`: parity foundations → providers/runtime/tools/sessions → CLI/TUI/web parity → proposed tools/agents/race/interfaces after stable gates. Proposed features are feature-gated and do not alter v1 behavior unless explicitly enabled.
- **Alternatives rejected:** Build race first to motivate new abstractions; big-bang rewrite; maintain two independent core implementations.
- **Consequences:** Slower visible delivery of ambitious features but stable checkpoints; architecture is already shaped so they do not require replacing the engine.

---

### Design-to-plan mapping

Every binding decision above has an implementation phase in [`IMPLEMENTATION_PLAN.MD`](IMPLEMENTATION_PLAN.MD): ADR-001/004/005/017 begin in Phases 0–1; ADR-002/006/007 cover Phases 1–2 (transport probes in 0 and 11 hardening); ADR-003/009 are Phases 3–4; ADR-008/010/015 begin in Phases 4 and 6–7, with first-class MCP tools and sandbox modes in Phase 10A/10B; ADR-011/013/014/016 span Phases 3–11 (API v1/A2A/SDK in Phase 10C and optional UI work in 10D); ADR-012/015/016 orchestration items are Phases 7–10C; ADR-018 governs the milestone order. The plan uses 12 phases (0–11): web/workbench/wrapper parity completes in Phase 7 before proposed agents (8), race (9), advanced interfaces (10), and hardening (11). No Zig implementation code was written for this design.

*End of DESIGN_DOC.MD.*
