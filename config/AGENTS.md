<!-- @path[config/AGENTS.md] -->
<!-- map of repository configuration files outside source, tests, and agent knowledge -->

PURPOSE
- describe each file in `config/`
- keep one concern per file
- treat these files as configuration, not as runtime bot content

FILES
- `root.list` names package roots for repository checks
- `policy.zon` is the authoritative governance policy
- `projection.zon` declares source-to-view mappings

ROOTS
- a root is a distributable package or module, not any directory
- directory fan-out, depth, and duplicate-extraction costs use these roots

AUTHORITY
- checkers read `policy.zon` for commit, branch, tag, and layout limits
- derived views listed in `projection.zon` must stay consistent with their source

---
