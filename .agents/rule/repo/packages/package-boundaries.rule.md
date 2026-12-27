<!-- @path[.agents/rule/repo/packages/package-boundaries.rule.md] -->
<!-- allowed dependency edges across apps, packages, and internal -->

ROOTS
- treat each path in `config/root.list` as a package root

EDGES
- allow `apps/qq-bot` to depend on `packages/qq-api`, `packages/deepseek`, and `packages/bot-content`
- keep leaf packages free of cross-dependencies
- isolate `internal/repo-check` from runtime code in both directions

---
