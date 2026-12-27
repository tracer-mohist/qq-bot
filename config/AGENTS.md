<!-- @path[config/AGENTS.md] -->
<!-- map of repository configuration files outside source, tests, and agent knowledge -->

PURPOSE
- describe each file in `config/`
- keep one concern per file
- treat these files as configuration, not as runtime bot content

FILES
- `root.list` names package roots that currently exist
- `policy.zon` is the authoritative governance policy
- `projection.zon` declares source-to-view mappings, including bot-content `Key` to `prompts/` and `copy/`
- `runtime.zon` holds non-secret bot defaults, including transport mode
- the compiled binary reads that file from the path in `QQ_BOT_RUNTIME_CONFIG`

ROOTS
- a root is a distributable package or module, not any directory
- `policy.zon` `recognized_roots` names every root the checker will accept
- every recognized root is present and listed in `root.list`
- directory fan-out, depth, and duplicate-extraction costs use the present roots
- `policy.zon` records fan-out review and limit, concept review, tree child cap, root allow-list, and dumping-ground names

AUTHORITY
- checkers read `policy.zon` for commit, branch, tag, and layout limits
- derived views listed in `projection.zon` must stay consistent with their source

---
