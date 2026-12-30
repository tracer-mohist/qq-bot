# qq-api

QQ Bot API v2 protocol layer for Zig 0.17.1. This package uses only the Zig standard library.

Primary event transport is the WebSocket gateway. Webhook callbacks remain available as an optional transport.

It covers:

- Access token acquisition and refresh against `https://api.bot.qq.com/app/getAppAccessToken`
- `GET /gateway`, Identify, Heartbeat with ACK timeout, Resume, and indefinite reconnect with capped configured backoff; close 4008 waits longer than that backoff and keeps the session; the wait before the next `GET /gateway` is the reconnect backoff or the remaining 32-second fetch interval, whichever is longer, so fetches stay within the documented 2 per minute without a second limiter
- C2C (`C2C_MESSAGE_CREATE`) and group @ (`GROUP_AT_MESSAGE_CREATE`) events and replies
- REST C2C and group message sending
- Streaming C2C messages via `POST /v2/users/{user_openid}/stream_messages`
- Optional webhook HTTP callbacks with Ed25519 signature verification

This library does not depend on `packages/deepseek`, `packages/bot-content`, `apps/qq-bot`, or `internal/repo-check`.

## Public API

Import the module as `qq_api`. The root re-exports the typed surface used by `apps/qq-bot` and `internal/e2e-sim`:

- `Credentials`, `credentialsFromMap`, `Session`
- `parseEvent`, `ParsedEvent`, `C2cMessage`, `GroupMessage`
- `ParsedEvent.msgId`, `ParsedEvent.msgIdx`, `ParsedEvent.conversation`, `ParsedEvent.ingress`, and dispatch `sequence`
- `rest.Client` send and reply helpers, plus `ReplySeq` for `(msg_id, msg_seq)`
- rejected REST sends return `http_status` and `err_code` on `SendOutcome.rejected`
- `gateway.Gateway` Identify, Heartbeat, Resume, and reconnect; an unacknowledged heartbeat closes the socket when the next one is due and reconnects, preferring Resume; dispatch handling does not block heartbeat ACK processing; a full dispatch queue closes the socket and reconnects, preferring Resume; transient disconnects retry with capped `reconnect_backoff_ms`, and a healthy session resets that budget; close 4008 waits twice the capped backoff and keeps the session; the wait before the next `GET /gateway` is max(reconnect backoff, 32 seconds minus time since the last fetch) so fetches stay within 2 per minute
- `Gateway.commitSeq` supplies the committed Resume `seq`; close codes follow the edge-contract table
- `webhook.handle` and `webhook.Server` as the optional callback transport
- `redact` for log-safe credential scrubbing

Durable dedupe, journals, and conversation actors stay in the application. This package exposes `event_id`, `msg_id`, `msg_idx`, gateway `s`, typed openids, and the shared ingress fields `t`, `chat_kind`, `route_openid`, and `speaker_openid`.

## Fixtures

`packages/qq-api/src/fixtures/` holds JSON samples with no credentials. The same bytes are embedded as `qq_api.fixtures`:

- `token_ok.json`, `token_rejected.json`
- `gateway_hello.json`, `gateway_ready.json`
- `c2c_message_create.json`, `group_at_message_create.json`
- `webhook_validation.json`
- `rest_send_ok.json`, `rest_token_expired.json`

## Credentials

Load QQ credentials from the environment:

- `QQ_BOT_APP_ID`
- `QQ_BOT_APP_SECRET`

`DEEPSEEK_API_KEY` is an application concern and is not read by this package. Do not hardcode secrets. Default logs never write secrets or QQ user message bodies.

## Build and test

From the repository root, with Zig 0.17.1:

```sh
zig build check
```

From this directory:

```sh
zig build test
```

Live QQ network calls are not part of the unit tests. See the package pull request for `UNVERIFIED` items.

## Webhook TLS

The optional webhook server speaks HTTP. Terminate TLS in a reverse proxy. QQ currently allows callback ports 80, 443, 8080, and 8443.
