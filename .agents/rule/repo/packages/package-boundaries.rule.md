<!-- @path[.agents/rule/repo/packages/package-boundaries.rule.md] -->
<!-- allowed dependency edges across apps, packages, and internal -->

ROOTS
- treat each path in `config/root.list` as a present package root
- recognize every path in `config/policy.zon` `recognized_roots`
- allow a recognized root to stay absent until its package lands
- require a present recognized directory to appear in `config/root.list`

EDGES
- allow `apps/qq-bot` to depend on the runtime packages named in `config/policy.zon`
- allow `internal/e2e-sim` to depend on `apps/qq-bot` and those same runtime packages
- keep `qq-api`, `deepseek`, and `bot-content` free of cross-dependencies
- allow `packages/scenario-pack` and `packages/narrative-engine` to depend on `packages/trpg-core`
- keep `trpg-core` free of cross-package imports
- keep `packages/scenario-pack` on the standard library until it depends on `trpg-core`
- keep history-tree storage out of `packages/scenario-pack`
- keep `packages/narrative-engine` std-only until `packages/trpg-core` is present
- isolate `internal/repo-check` from runtime code in both directions
- forbid runtime code from depending on `internal/e2e-sim`
- treat `@import` of another package tree, a foreign module name, or a `build.zig` path into another root as a dependency edge

---
