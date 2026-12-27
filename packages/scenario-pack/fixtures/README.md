# scenario-pack fixtures

These files are test and consumer fixtures. They are not playable scenarios.

- `invalid-dangling-exit.zon` exits to a missing scene. Validation must fail with `MissingScene`.
- `invalid-unreachable-ending.zon` declares an ending that no reachable scene uses. Validation must fail with `UnreachableEnding`.
- `lore-queries.zon` lists lexical lore queries and the expected top hit id.

Load a fixture with `parseScenario`, then call the same validator used by the built-in pack.
