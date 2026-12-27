<!-- @path[.agents/AGENTS.md] -->
<!-- reading map for qq-bot agent rules, experience, and skills -->

PURPOSE
- point maintainers at shared norms and local qq-bot deltas
- keep runtime bot copy out of this directory

SHARED
- read <https://github.com/tracer-mohist/agent-playbook> for general Issue, Pull Request, commit, documentation, and directory norms
- do not copy playbook rules into this repository

LOCAL
- keep qq-bot-specific rules in `rule/`
- keep local precedent in `experience/`
- keep task procedures in `skill/`
- let a local rule refine a playbook rule without breaking a higher constraint
- read `docs/development.md` for the workspace task entry, deployment binary, and runtime config path

LAYOUT
- `AGENTS.md` is the only file at this directory root
- `rule/` and `experience/` use two directory levels
- `skill/` uses three directory levels and a `SKILL.md` entry

RUNTIME
- keep prompts, personas, and QQ user copy in `packages/bot-content/`
- keep scenario, rulebook, and lore player text in `packages/scenario-pack/content/`
- keep credentials in the environment

---
