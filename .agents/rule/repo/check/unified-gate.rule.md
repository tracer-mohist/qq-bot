<!-- @path[.agents/rule/repo/check/unified-gate.rule.md] -->
<!-- one verification entry for local work and CI -->

GATE
- run `zig build check` as the local and Continuous Integration gate
- keep check logic in `internal/repo-check` and `build.zig`, not in workflow YAML
- treat hook shims as optional local helpers that call the same checker

---
