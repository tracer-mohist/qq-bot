# e2e-sim

Private offline harness for qq-bot. It is never imported by `apps/` or `packages/`.

## What it runs

- Loopback mock of the QQ Gateway WebSocket and REST surface
- Loopback mock of DeepSeek Chat Completions in JSON and SSE modes
- The real `apps/qq-bot` runtime, pointed at those loopback bases
- Full-loop tests for C2C routing, TRPG/narrative turns, DeepSeek, and QQ replies
- Crash restart, duplicate inbound after restart, journal replay, and stored `msg_seq` retry against real app persistence
- `/roll` and tool commits through the real app, which uses `trpg-core` decide and apply
- Restart checks that a completed roll is not rerolled and a completed deliberation does not call the model again

The harness binds only `127.0.0.1`. Dummy local credentials are used. Live QQ and DeepSeek behavior is `UNVERIFIED`.

## Verify

From the repository root:

```sh
zig build test
zig build check
```

From this directory:

```sh
zig build test
```

This harness must not call live endpoints.
