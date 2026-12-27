# Development

## Current state

The repository is a Zig 0.17.1 monorepo. Workspace orchestration lives in the root `build.zig`. Governance checks live in `internal/repo-check`. Offline end-to-end tests live in `internal/e2e-sim`. `packages/trpg-core` provides the deterministic TRPG rules engine. `packages/bot-content` holds runtime prompts and QQ user copy. `packages/scenario-pack` holds built-in scenario data, validation, and lexical lore search. `packages/narrative-engine` is present. `packages/qq-api` and `packages/deepseek` provide the QQ and DeepSeek clients. `apps/qq-bot` wires those libraries into the chat runtime.

## Layout

- `apps/` holds deployable applications
- `packages/` holds reusable libraries
- `internal/` holds private repository-only modules and incubating code
- `internal/repo-check` is never imported by `apps/` or `packages/`
- `internal/e2e-sim` may import `apps/` and `packages/` for tests and is never imported by them

Present package roots are listed in `config/root.list`. Recognized roots, including roots that have not landed yet, are declared in `config/policy.zon`. Governance policy is in `config/policy.zon`. Projection mappings are in `config/projection.zon`. Non-secret runtime defaults are in `config/runtime.zon`.

`zig build check` reads package `build.zig.zon` path dependencies and also scans `@import` paths, module names, and `build.zig` path strings so a leaf package cannot reach another package tree without a declared edge. When `packages/bot-content` publishes `src/catalog.zig`, the checker treats `Key` as the source of truth for files under `prompts/` and `copy/`.

Directory fan-out reviews above 7 and fails above 9. The repository root uses a closed allow-list. Package-root concept counts review above 7; concept hard fail stays off. History, tool, and deliberation tree levels fail above 7 children when those files exist.

## Toolchain

Install Zig 0.17.1. The exact version is recorded in `.zig-version`.

## Runtime

Set `QQ_BOT_APP_ID`, `QQ_BOT_APP_SECRET`, and `DEEPSEEK_API_KEY` in the environment. Do not put those values in `config/runtime.zon`.

The default transport is WebSocket. Set `.transport = .webhook` in `config/runtime.zon` to use the optional callback server.

## Verification

Run the unified gate from the repository root:

```sh
zig build check
```

`zig build --help` lists the workspace steps. Local and CI verification use the same gate.

Optional local hooks:

```sh
zig build hooks-install
```

Hooks are thin shims. Continuous Integration still runs `zig build check`.

## Secrets

Provide credentials through the environment. Do not commit `.env` files, private keys, or API keys. Default logs omit secrets and QQ user message bodies.

## License

`LICENSE` is the MIT license for qq-bot itself. `LICENSES/` stores third-party and dependency license texts in SPDX/REUSE style. Add a file there when a dependency license must be retained.
