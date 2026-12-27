# qq-bot

QQ Bot written in Zig. The repository is a monorepo. Runtime applications and libraries are reserved for later work. The current tree provides workspace orchestration, repository governance, and runtime content.

## Status

Phase 1 is in place: root build orchestration, package roots, and `internal/repo-check`. `packages/trpg-core` is the deterministic TRPG rules engine. `packages/bot-content` provides DeepSeek prompts, QQ user copy, typed content keys, and placeholder formatting. `packages/scenario-pack` provides built-in worlds, rulebook templates, and scenarios. `packages/narrative-engine` is the narrative state-machine library. The QQ API client, DeepSeek client, and bot application are stubs.

## Layout

- `apps/qq-bot/`: deployable QQ Bot application
- `packages/qq-api/`, `packages/deepseek/`, `packages/bot-content/`, `packages/trpg-core/`: reusable libraries
- `packages/scenario-pack/`: built-in worlds, rulebook templates, and scenarios
- `packages/narrative-engine/`: narrative decide/apply, per-reader context, and table codec
- `internal/repo-check/`: private governance tool, never imported by apps or packages
- `internal/e2e-sim/`: recognized offline harness root that lands in a later change

## Requirements

- Zig 0.17.1, as recorded in [`.zig-version`](.zig-version)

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
