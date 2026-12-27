# Development

## Current state

The repository is a Zig 0.17.1 monorepo. Workspace orchestration lives in the root `build.zig`. Governance checks live in `internal/repo-check`. The roots `apps/qq-bot`, `packages/qq-api`, `packages/deepseek`, and `packages/bot-content` exist as stubs. Governance also recognizes `packages/trpg-core`, `packages/narrative-engine`, `packages/scenario-pack`, and `internal/e2e-sim` before those directories land.

## Layout

- `apps/` holds deployable applications
- `packages/` holds reusable libraries
- `internal/` holds private repository-only modules and incubating code
- `internal/repo-check` is never imported by `apps/` or `packages/`

Present package roots are listed in `config/root.list`. Recognized roots, including roots that have not landed yet, are declared in `config/policy.zon`. Governance policy is in `config/policy.zon`. Projection mappings are in `config/projection.zon`.

`zig build check` reads package `build.zig.zon` path dependencies and also scans `@import` paths, module names, and `build.zig` path strings so a leaf package cannot reach another package tree without a declared edge. When `packages/bot-content` publishes `src/catalog.zig`, the checker treats `Key` as the source of truth for files under `prompts/` and `copy/`.

## Toolchain

Install Zig 0.17.1. The exact version is recorded in `.zig-version`.

## Verification

Run the unified gate from the repository root:

```sh
zig build check
```

`zig build --help` lists every workspace step. Local and CI verification use the same gate.

Optional local hooks:

```sh
zig build hooks-install
```

Hooks are thin shims. Continuous Integration still runs `zig build check`.

## Secrets

Provide credentials through the environment. Do not commit `.env` files, private keys, or API keys.

## License

`LICENSE` is the MIT license for qq-bot itself. `LICENSES/` stores third-party and dependency license texts in SPDX/REUSE style. Add a file there when a dependency license must be retained.
