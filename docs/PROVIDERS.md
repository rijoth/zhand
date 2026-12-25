# Provider support plan

The Rust reference implementation names one wire protocol set and a wider set of API services. The three protocol
kinds remain `openai-responses`, `anthropic`, and `openai-chat` (the value stored in session/connection configs so
FreeHand parity is unchanged). Every API provider mentioned by the reference is also accepted by name anywhere a
provider is configured — `--provider`, `config.json`, `zhand models --provider`, `login`/`logout`, and the
workbench connection APIs — and resolves to its protocol plus default endpoint, key variable, model, and auth mode.

## Provider matrix

| Name | Label | Protocol | Default api_base | api_key_env | Default model | Auth |
|---|---|---|---|---|---|---|
| `openai-responses` | OpenAI Responses | openai-responses | https://api.openai.com/v1 | OPENAI_API_KEY | session default | auto |
| `openai` | OpenAI | openai-responses | https://api.openai.com/v1 | OPENAI_API_KEY | session default | auto |
| `anthropic` | Anthropic | anthropic | https://api.anthropic.com | ANTHROPIC_API_KEY | claude-opus-5-5 | auto |
| `openai-chat` | OpenAI-compatible Chat | openai-chat | (required) | OPENAI_API_KEY | (required) | auto |
| `openrouter` | OpenRouter | openai-chat | https://openrouter.ai/api/v1 | OPENROUTER_API_KEY | anthropic/claude-opus-5.5 | auto |
| `gemini` | Google Gemini | openai-chat | https://generativelanguage.googleapis.com/v1beta/openai | GEMINI_API_KEY | gemini-4-neon | auto |
| `deepseek` | DeepSeek | openai-chat | https://api.deepseek.com/v1 | DEEPSEEK_API_KEY | deepseek-v4-pro | auto |
| `kimi` | Moonshot Kimi | openai-chat | https://api.moonshot.ai/v1 | MOONSHOT_API_KEY | kimi-k3.1-pro | auto |
| `kimi-cn` | Moonshot Kimi (CN) | openai-chat | https://api.moonshot.cn/v1 | MOONSHOT_API_KEY | kimi-k3.1-pro | auto |
| `qwen` | Alibaba Qwen | openai-chat | https://dashscope-intl.aliyuncs.com/compatible-mode/v1 | DASHSCOPE_API_KEY | qwen3.8-max | auto |
| `qwen-cn` | Alibaba Qwen (CN) | openai-chat | https://dashscope.aliyuncs.com/compatible-mode/v1 | DASHSCOPE_API_KEY | qwen3.8-max | auto |
| `zai` | Z.ai GLM | openai-chat | https://api.z.ai/api/paas/v4 | ZAI_API_KEY | glm-5.3 | auto |
| `zhipu` | Zhipu GLM (CN) | openai-chat | https://open.bigmodel.cn/api/paas/v4 | ZHIPU_API_KEY | glm-5.3 | auto |
| `minimax` | MiniMax | openai-chat | https://api.minimax.io/v1 | MINIMAX_API_KEY | MiniMax-M3 | auto |
| `minimax-cn` | MiniMax (CN) | openai-chat | https://api.minimax.cn/v1 | MINIMAX_API_KEY | MiniMax-M3 | auto |
| `xai` | xAI | openai-chat | https://api.x.ai/v1 | XAI_API_KEY | grok-4.7 | auto |
| `groq` | Groq | openai-chat | https://api.groq.com/openai/v1 | GROQ_API_KEY | openai/gpt-oss-120b | auto |
| `mistral` | Mistral | openai-chat | https://api.mistral.ai/v1 | MISTRAL_API_KEY | mistral-large-4 | auto |
| `opencode` | OpenCode | openai-chat | https://opencode.ai/inference/openai/v1 | OPENCODE_API_KEY | deepseek-v4-pro | auto |
| `opencode-go` | OpenCode Go | openai-chat | https://opencode.ai/zen/go/v1 | OPENCODE_API_KEY (or `OPENCODE_GO_API_KEY`) | deepseek-v4.1-flash | auto |
| `chatgpt` | ChatGPT sign-in | openai-responses | https://api.openai.com/v1 | OPENAI_API_KEY | session default | chatgpt |
| `ollama` | Ollama (local) | openai-chat | http://localhost:11434/v1 | — | (required) | none |
| `lmstudio` | LM Studio (local) | openai-chat | http://localhost:1234/v1 | — | (required) | none |
| `vllm` | vLLM (local) | openai-chat | http://localhost:8000/v1 | — | (required) | none |
| `custom` | Custom compatible service | openai-chat | (required) | OPENAI_API_KEY | (required) | api_key |

The original service rows come from the reference `src/services_table.rs`; local/custom rows come from
the reference `src/workbench.rs` presets and the Chat Completions module note (vLLM/Ollama). `opencode` and `opencode-go`
are OpenAI-compatible Chat providers added for their inference endpoints, using `OPENCODE_API_KEY`, the default
models above, and OpenCode's `x-opencode-session` header (plus an identifying `User-Agent`) on `opencode.ai` hosts.
Unknown names still fail with an actionable error.

## Resolution rules

1. Explicit config values win: `api_base`, `api_key_env`, `model`, `auth`, `request_extra`.
2. Otherwise a named provider supplies its preset defaults above; protocol kinds fall back to their existing
   built-in defaults (`Kind.apiBase()`, `Kind.apiKeyEnv()`, session default models).
3. Session configs are materialized with the canonical protocol kind and explicit endpoint/key-env/model/auth
   fields, preserving FreeHand file compatibility and keeping the existing three-value `provider` contract.
4. Hand-written sessions/configs using a preset name are canonicalized at load time.
5. `login <service>` / `logout <service>` and connection presets keep their original order and output shape; bare
   TUI `/login` opens a picker with ChatGPT plus every login service (and an exact slash command submits on Enter).
6. `models --provider <name>` accepts every name and uses the preset endpoint/key variable.
7. Workbench connection create/update validates every preset name, materializes preset defaults, and keeps
   custom/local connections working.

## Implementation checklist

- [x] Add the single-source preset registry (`providers.PRESETS`, `preset`, `defaultApiBase`, `defaultApiKeyEnv`,
      `defaultAuth`, `canonicalizeConfig`, `identityName`) and derive `connections.SERVICES` from it.
- [x] Accept preset names in `Kind.parse`, CLI `--provider`, `models --provider`, config canonicalization, and
      agent/runtime base/key-env/auth resolution.
- [x] Canonicalize `settings.newConfig` (materialize preset defaults while honoring settings and CLI overrides).
- [x] Resolve aliases in connections identity/label, `status`/`models`/`login`, workbench validation and model
      discovery, and session loading.
- [x] Update CLI usage/README/`docs/PARITY.md`/`TASKS.md`.
- [x] Add unit tests for the full matrix/resolution/canonicalization and CLI fake-server coverage for named
      providers, plus regression coverage for existing protocol behavior.

## OpenCode endpoint support (2026-12-19)

`opencode` posts Chat Completions to `https://opencode.ai/inference/openai/v1/chat/completions`;
`opencode-go` posts to `https://opencode.ai/zen/go/v1/chat/completions`. Both accept `OPENCODE_API_KEY` (environment
or saved through `zhand login opencode` / `zhand login opencode-go`); `opencode-go` also accepts the
`OPENCODE_GO_API_KEY` alias, and `$FREEHAND_HOME/env` is loaded at startup so `export OPENCODE_GO_API_KEY=...` in
`~/.config/zhand/env` works without shell startup sourcing. Both expose their default model in
`--provider`/`login`/workbench preset lists, and send `x-opencode-session` (stable per-session dashed UUID, matching
`x-session-id` for OpenRouter) and `User-Agent: zhand` on OpenCode hosts. Unit tests assert the preset names,
endpoint bases, key variable, default models and service-list entries; the conformance fake Chat server runs both
providers with `--api-base` overrides and verifies `/chat/completions`, bearer key, default model and session header.

## Implementation status (2026-12-19)

Implemented in `src/providers.zig` (registry + resolution/canonicalization), `src/config.zig` (`Config.fromJson`
canonicalization + schema doc), `src/agent.zig` (load-time canonicalization/effective base/key/auth), `src/settings.zig`
(`newConfig` materialization, `credentialsProblem`), `src/connections.zig` (derived `SERVICES`, preset-aware identity
and default-provider switching), `src/cli.zig`, `src/commands.zig`, and `src/workbench.zig` (no wire-format change). Tests: `src/tests.zig` provider matrix/canonicalization/settings/connection tests and
`tests/conformance.zig` named-provider fake-server test (gemini/openrouter/opencode/opencode-go) + validation checks and the TUI `/login` provider-picker PTY test. Full Debug suite: 148/148 tests pass; ReleaseSafe suite: 148/148 tests pass; formatting clean.
