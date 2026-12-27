# qq-bot

QQ Bot written in Zig. The repository is a monorepo with a deployable application and reusable libraries.

## Status

`apps/qq-bot` handles C2C and group @ messages. The default transport is the QQ WebSocket gateway. Webhook callbacks are optional and selected in `config/runtime.zon`. Runtime secrets come only from `QQ_BOT_APP_ID`, `QQ_BOT_APP_SECRET`, and `DEEPSEEK_API_KEY`. `packages/trpg-core` is the deterministic TRPG rules engine. `packages/bot-content` provides DeepSeek prompts, QQ user copy, typed content keys, and placeholder formatting. `packages/scenario-pack` provides built-in worlds, rulebook templates, and scenarios. `packages/narrative-engine` is the narrative state-machine library. `packages/qq-api` and `packages/deepseek` provide the QQ and DeepSeek clients.

## Layout

- `apps/qq-bot/`: deployable QQ Bot application
- `packages/qq-api/`, `packages/deepseek/`, `packages/bot-content/`, `packages/trpg-core/`: reusable libraries
- `packages/scenario-pack/`: built-in worlds, rulebook templates, and scenarios
- `packages/narrative-engine/`: narrative decide/apply, per-reader context, and table codec
- `internal/repo-check/`: private governance tool, never imported by apps or packages
- `internal/e2e-sim/`: private offline QQ and DeepSeek harness, never imported by apps or packages

## Requirements

- Zig 0.17.1, as recorded in [`.zig-version`](.zig-version)
- Environment variables `QQ_BOT_APP_ID`, `QQ_BOT_APP_SECRET`, and `DEEPSEEK_API_KEY`

## Run

```sh
zig build run
```

`zig build release-build` installs a ReleaseSafe binary at `zig-out/bin/qq-bot`. A deployment host runs that compiled binary and does not need the Zig toolchain. The binary reads runtime config only from the path in `QQ_BOT_RUNTIME_CONFIG`. Transport mode and other non-secret defaults live in [`config/runtime.zon`](config/runtime.zon). See [`docs/development.md`](docs/development.md).

## Verify

```sh
zig build check
```

`zig build --help` lists the workspace steps. Do not copy that list into other documents.

## Documentation

- [docs/README.md](docs/README.md) indexes the developer documents
- [docs/development.md](docs/development.md) describes the current development workflow
- [CONTRIBUTING.md](CONTRIBUTING.md) describes Issues, Pull Requests, and commits

## License

The qq-bot project is licensed under the MIT License. See [LICENSE](LICENSE).

Third-party and dependency license texts belong in [`LICENSES/`](LICENSES/) in SPDX/REUSE style. That directory currently holds no third-party texts.
