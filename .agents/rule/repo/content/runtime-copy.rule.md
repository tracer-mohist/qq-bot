<!-- @path[.agents/rule/repo/content/runtime-copy.rule.md] -->
<!-- runtime copy stays outside control-logic sources -->

COPY
- keep prompts, personas, reply templates, and command help in `packages/bot-content/`
- keep scenario, rulebook, and lore player text in `packages/scenario-pack/content/`
- forbid hardcoded long copy in runtime `src/` trees listed by `config/policy.zon`
- pass typed content keys across the control-logic boundary

---
