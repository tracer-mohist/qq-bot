# Security Policy

## Supported versions

This project is under active development. Security fixes land on `main`.

## Reporting a vulnerability

Do not open a public Issue for security reports.

Prefer one of these private channels:

1. GitHub Security Advisories on [tracer-mohist/qq-bot](https://github.com/tracer-mohist/qq-bot/security/advisories/new)
2. A private GitHub message to the repository owner ([@tracer-mohist](https://github.com/tracer-mohist))

Include:

- Affected commit SHA when known
- Impact and attack scenario
- Steps to reproduce, or a minimal proof of concept when safe

Never include live credentials, tokens, or QQ message bodies in a report attachment that will be copied into logs.

## Secrets

Do not commit `DEEPSEEK_API_KEY`, QQ credentials, private keys, or `.env` files. Runtime secrets belong in the environment only.

## Response

Maintainers will acknowledge reports when they can. There is no SLA yet. Please give maintainers time to ship a fix before public disclosure.
