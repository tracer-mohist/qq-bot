<!-- @path[.agents/rule/repo/zig/toolchain-version.rule.md] -->
<!-- exact Zig toolchain for this repository -->

VERSION
- use Zig 0.17.1 as recorded in `.zig-version`
- keep `minimum_zig_version` in every `build.zig.zon` equal to `.zig-version`
- verify `std.Io` signatures against the installed 0.17.1 standard library before writing I/O code

---
