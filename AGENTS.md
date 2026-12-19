# AGENTS.md

Native Zig port of TokenCode / FreeHand, implemented as `zhand` (a small terminal coding agent with one editable transcript, one `bash` tool, and one loop). `Orig/` is the Rust reference implementation (TokenCode v0.1.0 / FreeHand); it is **read-only and never modified**.

## Setup

- Requires **Zig 0.16.0** (pinned in `.zig-version`). No third-party Zig packages; only libc is linked.
- Unix-first (Linux for the opt-in Landlock/seccomp sandbox and PTY tests); `bash` and `git` are needed at runtime and by tests.
- No credentials or network access needed for any test suite: tests use loopback fake HTTP servers and temporary `$FREEHAND_HOME` directories.

## Build, lint, test

```sh
zig build                                      # build zig-out/bin/zhand (also libzhand.{a,so})
zig build run -- -p "task"                     # build and run the CLI
zig fmt --check build.zig src tests            # formatting check (the lint gate; run `zig fmt` to fix)

zig build test                                 # all hermetic suites: unit, integration, conformance, web, extensions
zig build test-unit                            # src/tests.zig + inline module tests
zig build test-integration                     # tests/integration.zig (processes/files/fake HTTP)
zig build test-conformance                     # tests/conformance.zig (CLI headless/JSON/exit codes)
zig build test-web                             # tests/web.zig (server auth/routes/workbench/PTY)
zig build test-extensions                      # tests/extensions.zig (Phase 8-10 gated features)
```

The build does not wire `--test-filter` args into the test steps; to focus, temporarily narrow the suite or add a test. TASKS.md expects both default (Debug) and `zig build test -Doptimize=ReleaseSafe` green. `zig build test-web`, `test-conformance`, and `test-extensions` run the installed binary, so the binary must build first (the build steps handle installation themselves).

## Layout

- `src/main.zig`, `src/lib.zig` — executable entry (uses `std.process.Init`) and module root/`zhand` export.
- `src/core.zig`, `env.zig`, `json.zig`, `fsutil.zig` — time/UUID/cancel, environment access, JSON (`J`/`JS` helpers + Python-compatible formatting), atomic writes/locks.
- `src/providers.zig`, `src/providers/{http,sse,responses,anthropic,chat,convert}.zig` — provider contract and HTTP/SSE codecs.
- `src/agent.zig`, `transcript.zig`, `compaction.zig`, `failures.zig`, `progress.zig`, `pricing.zig` — agent turn loop, bash tool, transcript edits/recovery, compaction, billing.
- `src/session.zig`, `config.zig`, `settings.zig`, `auth.zig`, `models.zig`, `connections.zig` — FreeHand-compatible persistence/context, config schema, credentials/OAuth, model catalog.
- `src/cli.zig`, `commands.zig`, `tui.zig`, `runargs.zig`, `cliargs.zig`, `suggestions.zig` — CLI parsing/dispatch, subcommands (sessions/trace/stats/skills/mcp), inline TUI.
- `src/mcp.zig`, `trace.zig`, `export.zig`, `markdown.zig`, `stats.zig`, `skills.zig`, `hooks.zig`, `shellenv.zig`, `process.zig`, `sandbox.zig`, `gitutil.zig` — supporting subsystems.
- `src/web.zig`, `workbench.zig`, `terminals.zig`, `snapshots.zig`, `web_assets.zig`, `src/web/*` — local browser workbench server, PTY, Git snapshots, embedded assets.
- `src/features.zig`, `tools.zig`, `agents.zig`, `race.zig`, `workflow.zig`, `sdk.zig`, `a2a.zig`, `adapters.zig`, `cmd_ext.zig`, `c_api.zig` — opt-in Phase 8-10 extensions and C ABI.
- `src/tests.zig` — unit/property tests; `tests/*.zig` — integration/conformance/web/extensions suites (import `zhand`, use `build_options.exe_path`).
- `docs/ARCHITECTURE.md`, `docs/PARITY.md` — layering/lifetime notes and the capability/limitation matrix; `DESIGN_DOC.MD` and `IMPLEMENTATION_PLAN.MD` are the specs.

## Conventions and rules

- **Zig 0.16 APIs**: `std.Io`, `std.process.Init`, explicit allocators. Pass allocators through; use per-request/per-agent arenas and `fsutil` atomic temp+rename writes for persistent state. Long-lived web-hub state uses `std.heap.c_allocator` guarded by `std.Io.Mutex`.
- **JSON compatibility**: use `zhand.json` (`J = std.json.Value`, `JS.obj/put*/get/flag`, `Style` writers) and `fsutil.writeJson` rather than ad-hoc JSON. Session/config/trace files must stay byte-compatible with FreeHand/Python formatting (insertion-ordered objects, specific dump styles); don't change wire/file shapes casually.
- **Opt-in features stay opt-in**: every Phase 8-10 surface is gated through `src/features.zig` (truthy config key or `ZHAND_*` env var). With gates off, default single-agent prompts, schemas, flags, and behavior must remain unchanged (parity with `Orig/`).
- **Security invariants**: never write Authorization headers, OAuth tokens, or API keys to logs, traces, or session files. Web routes require loopback Host, Origin/JSON Content-Type checks, and the per-process token/cookie; workbench/typed-tool/race/agent paths confine paths to canonical roots and reject traversal/symlink escapes. `bash` is unsandboxed under the default `legacy_compat` profile; sandboxed profiles must fail closed, and no confinement may be claimed without tests.
- **Tests**: every behavior change needs a hermetic test (no live providers/credentials; fake servers on loopback; temp `FREEHAND_HOME`). Keep default `zig build test` fast and passing; platform-specific (Linux sandbox/PTY) tests must skip or degrade cleanly where the kernel feature is unavailable.
- **Formatting/style**: match surrounding code (`zig fmt` clean, `//!` module doc comments, lowercase snake_case, `errdefer`/`defer` cleanup, no unused imports). Keep `src/lib.zig` exports and `build.zig` roots in sync when adding top-level modules.
- **Docs/bookkeeping**: update `README.md` for user-facing commands/behavior, `docs/PARITY.md` for capability/limitation evidence, and `TASKS.md` checkboxes/status/notes when tasks land. Record unresolved work there rather than silently expanding scope.
