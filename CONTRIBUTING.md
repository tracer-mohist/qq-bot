# Contributing

Humans and agents follow the same collaboration model.

Shared engineering norms live in [tracer-mohist/agent-playbook](https://github.com/tracer-mohist/agent-playbook). Repository-specific agent rules live in [`.agents/AGENTS.md`](.agents/AGENTS.md).

## Collaboration model

| Level | Responsibility |
| --- | --- |
| Issue | Engineering proposition: problem or condition, expected state, and verifiable acceptance criteria. Keep the solution space open. |
| Pull Request | Independently reviewable change unit: objective, scope, implementation, modifications, and verification. |
| Commit | Atomic logical step. Use Conventional Commits 1.0.0. |

One Issue does not require exactly one Pull Request. One Pull Request does not require exactly one commit.

Issue type (Feature, Bug, Maintenance) classifies the proposition. It is not a Semantic Versioning signal.

## Issues

Use the templates under [`.github/ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE/):

- Feature: expected capability or behavior
- Bug: observable deviation between actual and expected behavior
- Maintenance: project-level maintenance condition

Blank Issues are disabled. Report security issues privately as described in [`.github/SECURITY.md`](.github/SECURITY.md).

## Pull Requests

1. Branch from up-to-date `main`.
2. Keep a coherent, independently reviewable scope.
3. Run `zig build check` before opening the Pull Request.
4. Fill out [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md).
5. Use a Conventional Commits title.

Do not merge your own Pull Request. Use `Closes` or `Fixes` only when the Pull Request meets every acceptance criterion of the linked Issue.

Mark live QQ or DeepSeek behavior that was not exercised as `UNVERIFIED`.

## Commits

Follow [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/):

```text
<type>[optional scope]: <description>

[optional body]

[optional footer(s)]
```

Allowed types are declared in [`config/policy.zon`](config/policy.zon).

## Development

See [docs/development.md](docs/development.md). The verification entry point is `zig build check`. `zig build --help` lists the available steps.

## License

Contributions are licensed under the [MIT License](LICENSE).
