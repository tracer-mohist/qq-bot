<!-- @path[.agents/skill/repo/check/run-unified-gate/SKILL.md] -->
<!-- run the workspace verification gate -->

# Run the unified gate

Use this procedure before opening or updating a Pull Request.

## Steps

1. Confirm `zig version` prints `0.17.1`.
2. From the repository root, run `zig build check`.
3. If formatting fails, run `zig build fmt` and inspect the diff.
4. If lint fails, read the checker diagnostics and fix the reported paths.
5. If tests fail, fix the failing package and rerun `zig build check`.
6. Record the exact `zig build check` output in the Pull Request verification section.

## Notes

- `zig build --help` lists the workspace steps.
- `zig build hooks-install` installs optional local Git hook shims.
- Do not skip the gate with `--no-verify` as a substitute for a passing check.
- Mark live QQ or DeepSeek behavior as `UNVERIFIED` when it was not exercised.

---
