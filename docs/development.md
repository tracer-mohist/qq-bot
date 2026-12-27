# Development

## Current state

The repository is a Zig 0.17.1 monorepo. Workspace orchestration lives in the root `build.zig`. Governance checks live in `internal/repo-check`. Offline end-to-end tests live in `internal/e2e-sim`. `packages/trpg-core` provides the deterministic TRPG rules engine. `packages/bot-content` holds runtime prompts and QQ user copy. `packages/scenario-pack` holds built-in scenario data, validation, and lexical lore search. `packages/narrative-engine` is present. `packages/qq-api` and `packages/deepseek` provide the QQ and DeepSeek clients. `apps/qq-bot` wires those libraries into the chat runtime.

## Task entry

`build.zig` is the only task-orchestration entry. Operators list and run workspace tasks with Zig's native steps: `zig build --help` and `zig build <step>`. The repository does not use a Makefile, `mise.toml`, or another task runner. Keeping one Zig entry means local work and Continuous Integration share the same steps, including `run`, `release-build`, and the unified `check` gate.

`build.zig` stays a thin orchestrator. Non-trivial task logic lives in Zig modules under `internal/`, not in embedded command strings.

## Layout

- `apps/` holds deployable applications
- `packages/` holds reusable libraries
- `internal/` holds private repository-only modules and incubating code
- `internal/repo-check` is never imported by `apps/` or `packages/`
- `internal/e2e-sim` may import `apps/` and `packages/` for tests and is never imported by them

Present package roots are listed in `config/root.list`. Recognized roots are declared in `config/policy.zon`. Governance policy is in `config/policy.zon`. Projection mappings are in `config/projection.zon`. Non-secret runtime defaults are in `config/runtime.zon`.

`zig build check` reads package `build.zig.zon` path dependencies and also scans `@import` paths, module names, and `build.zig` path strings so a leaf package cannot reach another package tree without a declared edge. When `packages/bot-content` publishes `src/catalog.zig`, the checker treats `Key` as the source of truth for files under `prompts/` and `copy/`.

Directory fan-out reviews above 7 and fails above 9. The repository root uses a closed allow-list. Package-root concept counts review above 7; concept hard fail stays off. History, tool, and deliberation tree levels fail above 7 children when those files exist.

## Toolchain

Install Zig 0.17.1. The exact version is recorded in `.zig-version`. The Zig toolchain is required to build, test, and run workspace steps.

## Runtime

Set `QQ_BOT_APP_ID`, `QQ_BOT_APP_SECRET`, and `DEEPSEEK_API_KEY` in the environment. Do not put those values in `config/runtime.zon`.

Set `QQ_BOT_RUNTIME_CONFIG` to the filesystem path of the runtime config file. That environment variable is the only way the compiled binary locates runtime config. The process does not search guessed relative paths.

From the repository root, `zig build run` sets `QQ_BOT_RUNTIME_CONFIG` to this checkout's `config/runtime.zon` and starts the bot.

The default transport is WebSocket. Set `.transport = .webhook` in `config/runtime.zon` to use the optional callback server.

## Deployment

A deployment host runs the compiled `qq-bot` binary. That host does not need the Zig toolchain. Produce the binary with `zig build release-build` on a build host, copy `zig-out/bin/qq-bot` and a runtime config file to the deployment host, set `QQ_BOT_RUNTIME_CONFIG` to that config file, and provide the runtime secrets in the environment.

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
