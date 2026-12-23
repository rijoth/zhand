# Skills: explicit invocation, permissions, and argument templating

Status: implemented (2026-12-23); all tasks below complete and verified by unit + extensions tests. All new model-facing behavior is gated behind the
`skill_tools` feature (`features.skill_tools`, config key `skill_tools`, env
`ZHAND_SKILL_TOOLS`). With the gate off, prompts, tool schemas, and agent behavior are
unchanged.

## Goals

1. **Explicit invocation**: let the model (and the CLI) invoke a named skill instead of
   relying on the model to read a `SKILL.md` path from the `<skills>` context block.
2. **Skill-specific permissions**: allow a skill to declare restrictions (`permissions`
   and `allowed-tools`) that apply to tool calls after invocation without ever loosening
   global/session/agent policy.
3. **Argument templating**: declare typed-ish arguments in front matter and render them
   into the skill body with positional, whole-argument, and named placeholders.

## Non-goals

- No skill marketplace, remote download, or new persistence format.
- Skills never execute code on their own; the existing `bash`/typed tools still run under
  the normal permission engine and approvals.
- No policy grant: skill metadata is untrusted input relative to policy and can only
  restrict.

## Design

### Front matter extensions (`src/skills.zig`)

Existing fields `name` and `description` keep their current parsing/behavior. New optional
fields are honored only when a skill is loaded for invocation:

```yaml
---
name: deploy
description: Roll out a service
arguments: {"target": {"required": true, "description": "Environment"}, "dry_run": {"default": "false"}}
permissions:
  tools: {bash: ask, write: deny}
allowed-tools: [read, grep, bash]
---
Deploy $1 to {{target}} (dry_run={{dry_run}}). $ARGUMENTS
```

- `arguments`: inline JSON object, JSON array, or comma/space-separated names.
  - Object values: string (optional default value) or object with allowlisted keys
    `required` (bool), `default` (string), `description` (string).
  - Names `[A-Za-z_][A-Za-z0-9_-]*`, max 32 args, unique.
  - Malformed declarations make the skill invalid; invocation fails closed.
- `permissions`: inline JSON object parsed with `permissions.parsePolicy` (base layer
  only; agent overrides are not read from a skill). Malformed -> invalid skill.
- `allowed-tools`: JSON array or comma/space-separated tool names, optionally `*`; becomes
  an additional default-deny allowlist layer.
- Body is the text after the closing `---`; files are bounded to 1,000,000 bytes.

### Invocation and templating

- `skills.load(io, a, path)` reads and parses a skill fully.
- `skills.invoke(io, a, cwd, trusted, name, args)` resolves a discovered skill (project
  skills only when the folder is trusted), validates arguments, renders the body, and
  returns `{name, path, text, policy}`.
  - Missing required arg, unknown arg, wrong arg type, unknown placeholder (when the skill
    declares arguments), oversize arg (> 8 KiB), or rendered output > 256 KiB -> error.
  - Placeholders: `$ARGUMENTS` (resolved values joined by spaces in declaration order),
    `$1..$N` (declaration order; only when arguments are declared), and `{{name}}` /
    `{{ name }}` (single-pass substitution; values are not re-expanded).
- `invoke_skill` tool (gated): `{name, args?}`. On success returns the rendered skill text
  wrapped with a short instruction header and activates the skill's policy for the rest of
  the current user turn (`runTurn`). On failure returns an error result and activates
  nothing.
- CLI: `zhand skills` stays unchanged; add `zhand skills show NAME` and
  `zhand skills render NAME [key=value ...]` (alias `invoke`). Errors exit 2.

### Permission composition

- `Agent` keeps the active skill policies for the current turn and intersects them with
  the effective global/session/agent policy for every subsequent tool call:
  `restrict(effective, active_skill_1, active_skill_2, ...)`.
- `permissions.Decision.restrict` already implements allow < ask < deny per layer, so a
  skill can escalate nothing and can add ask/deny or an allowlist.
- Parallel-read eligibility uses the same combined evaluation, so active skill restrictions
  also exclude parallel batches.
- Journal `skill_invoked` records name, path, argument names (not values), and restriction
  count. Permission denial messages remain the existing policy-denial text.

## Tasks

- [x] T-1301 Add feature gate `skill_tools` (+ env/config key) in `src/features.zig`.
- [x] T-1302 Extend `src/skills.zig`: structured metadata parse, full load, arg validation,
      templating, restrict-only policy composition, CLI `show`/`render`.
- [x] T-1303 Wire `invoke_skill` into `src/agent.zig`: schema, dispatch, per-turn active
      policy, permission gate + parallel-read composition, journal/observer event.
- [x] T-1304 Add hermetic tests: unit front matter/args/templating/policy, fake-model
      end-to-end invoke/deny/reset/global-deny-no-loosen, CLI show/render, default-off
      schema unchanged.
- [x] T-1305 Update README, docs/PARITY.md, docs/ARCHITECTURE.md, TASKS.md; run
      `zig fmt --check` and Debug + ReleaseSafe test suites.

## Test matrix

| Case | Expected |
|---|---|
| Gate off | No `invoke_skill` schema; existing `<skills>` block byte-identical |
| Invoke with args | Rendered body contains substitutions; tool result returned to model |
| Missing/unknown arg | Error result; no active policy; no skill text |
| Skill `allowed-tools: read` | Subsequent `bash` denied; `read` allowed |
| Skill `permissions.tools.bash: ask` | Subsequent `bash` asks/approval required |
| Global/session `bash: deny` + skill `bash: allow` | Still denied (monotonic) |
| Next user turn | Skill restriction cleared |
| CLI `skills render` | Rendered output; exit 2 on bad/missing args |
