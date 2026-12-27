<!-- @path[.agents/experience/repo/phase/phase-one-stubs.exp.md] -->
<!-- phase 1 kept runtime roots as stubs so governance could land first -->

STEP.
- the public repository started with a short README and no Zig sources
- phase 1 needed five package roots for `config/root.list` and the dependency graph
- runtime roots were created as minimal stubs with `build.zig`, `build.zig.zon`, and `src/`
- `internal/repo-check` was implemented as the governance checker invoked by `zig build check`

NOTE.
- later phases can replace the stubs without changing the present package-root list
- later package roots stay recognized in policy until those directories land
- docs 3+1 remains unconfirmed; this tree keeps `docs/README.md` and `docs/development.md` only

---
