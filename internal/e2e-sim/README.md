# e2e-sim

Private offline harness for qq-bot. It is never imported by `apps/` or `packages/`.

## What it runs

- Loopback mock of the QQ Gateway WebSocket and REST surface
- Loopback mock of DeepSeek Chat Completions in JSON and SSE modes
- Virtual clock, scripted model responses, and mock QQ events
- Full-loop tests for C2C routing, TRPG/narrative turns, DeepSeek, and QQ replies
- Reconnects, duplicate events, action versus timeout races, model failures, corrupt saves, and leak checks
- Interaction-tree history view, checkpoint fork, host-only group fork confirmation, and visibility filtering
- Durable replay, intent recovery, `msg_seq` reuse, stale timers, webhook signature fixtures, and C2C/group isolation
- Crash restart from persisted snapshot and journal, dedup after restart, journal replay with zero rerolls, and interaction-tree replay

Runtime packages on this branch may still be stubs. The harness then uses local fixture adapters. Reconcile those adapters with the published package APIs after the owning packages land.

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

Live QQ and DeepSeek behavior is `UNVERIFIED`. This harness must not call live endpoints.
