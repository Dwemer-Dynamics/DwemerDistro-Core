# Shared Assistant API v1

Core owns the native Codex broker workers. The Launcher attaches through
`ddistro_api bridge --task UUID` over a root-only Unix HTTP socket. Mods use
HTTP at `http://127.0.0.1:18423/v1` with a separately provisioned bearer token.
The public listener never exposes the Launcher protocol relay.

## Lifecycle and installation

Install `bin/ddistro_api` as `/usr/local/bin/ddistro_api`, root:root 0755.
The updater installs it alongside the existing broker. `ddistro_api ensure`
starts the detached supervisor if needed. The Launcher relay calls ensure;
`start_env` also calls it when an Assistant attestation exists. No provider
sign-in or dependency installation happens automatically.

The supervisor takes the existing `serve.lock` before opening either endpoint.
Legacy direct sessions and probes report busy while it owns that lock. Session
workers inherit the owner's descriptor; they cannot create a competing owner.
At most four task-scoped workers coexist, with one active model turn across
all clients and a FIFO queue of eight reservations. Detached live runs keep the
reservation until their final broker event. Idle workers expire after 15 minutes;
an idle worker can also be evicted to admit a new conversation.

An external-engine turn (`ddistro/external/turn/start`, see ASSISTANT_RUNTIME.md
"External engine") takes the same reservation and queue as a Launcher
`turn/start`, and a queued one is cancelled by `turn/interrupt` the same way.
A Claude turn ends only when the Launcher ends it, an OpenRouter turn when Core's own loop has closed its provider
connection. Either way a detach first interrupts it, and so does an
attached relay that stops polling events for 60 seconds. That releases the
reservation and stops its proposals and live jobs. No public endpoint changes.

Closing the Launcher detaches its relay, not the API. Active requests remain
supervised. Reattaching an active Launcher task refuses until it completes;
it never initializes the same running worker twice. There is no durable-job or
reboot-resume promise. Restarted API requests with unknown outcomes are marked
`outcome_unknown`, never replayed.

For an idle shutdown, root may POST `{}` to `/v1/admin/shutdown` over the control
socket. Active or queued work refuses shutdown. Do not kill or replace the lock.

## Pair a mod

Run as root on the distro:

```sh
ddistro_api register my-mod
# Returns the token once. Store it privately; do not put it in URLs, source or logs.
ddistro_api revoke my-mod
```

Registration is local administration, not an HTTP endpoint. Only SHA-256 token
digests are stored. Revocation denies subsequent authenticated requests; a stream
already authorized may finish its bounded 15-second connection. Chat clients
(the default kind) have only `chat`: no host shell, SQL, service control, file changes, Launcher
memory, account methods, approvals or game actions. Their worker has no distro
dynamic tools; native execution, apps, browser and agent spawning are disabled
in its pinned runtime configuration. The existing outer sandbox remains enforced.
Game scratch starts empty, without the Launcher's diagnostic snapshot. Its tasks
live under a separate `game-tasks/` root and never appear in maintenance task lists.

The same provider account signs in once through the trusted Launcher. Provider
credentials are not sent to mods. Each client's conversation/task/thread mapping
is separate. V1 persists game conversation history but does not enable a learned
game memory tool; Launcher memories remain inaccessible. Adding game actions or
configuration permissions requires an explicit future typed adapter and policy.

## Web operations

A local web server (CHIM 4, `chevo`) can also run Core's typed distro operations
after its own user approves each one. Register it as a `web` client:

```sh
ddistro_api register chevo --kind web \
  --token-file /etc/dwemerdistro/assistant-clients/chevo.token --group www-data
```

The token is never printed. It is written atomically, as the only content of the
file, root:GROUP 0640; the folder is root:GROUP 0750 and is created if missing.
Token files live only in `/etc/dwemerdistro/assistant-clients/`. Running register
again for a web client rotates its token. A chat client of the same name is
refused (revoke it first); `revoke` does not delete the token file. `update.sh`
registers `chevo` once when `/opt/chevo` and `www-data` exist and its token file
is missing; it never rotates an existing token, and a failure only warns.

A web client keeps `chat` and adds `operations`. Only web clients may call these;
chat clients get 403 `permission_denied`.

| Method/path | Body/result |
|---|---|
| GET `/v1/capabilities` | `{version, client, kind: "web", permissions: ["chat","operations"], operations: {revision: 1}}` |
| GET `/v1/operations/targets` | `{targets: [{id, label, kind, verbs, impact, state?, branches?, role?}], unsupported: [{id, reason}]}` |
| POST `/v1/operations/preview` | `{target, verb, branch?}` -> `{receipt, plan_sha256, summary, expires_at, impact}` |
| POST `/v1/operations/apply` | `{receipt, plan_sha256}` -> `{state, verified, summary, checks}` |

- Target kinds and verbs: `apache` `restart`; `server` (herika, lorkhan, stobe,
  dialectic, reign) `update` on a branch the target lists; `component` (shipped
  TTS/STT) `start`, `stop`, `restart`. Install, repair, uninstall, `--force`,
  PostgreSQL, shell, SQL, paths and raw commands are never reachable. ASSISTANT.md
  "Typed service operations" defines each handler and its verification.
- The API runs `/usr/local/bin/ddistro operations targets|preview|apply ... --json`
  exactly as the broker runs ddistro: the trusted root-owned file, fixed PATH, no
  stdin, a time bound, 1 MiB of output and envelope checks. No model runs.
- Receipts are bound to the client (a fixed task and thread derived from its
  name), so another client cannot apply them. A receipt expires after 120 seconds.
- Bodies are strict JSON objects with only the listed keys (no duplicate keys,
  NaN or Infinity), at most 4 KiB.
- Preview errors are `{"error": {"code", "message", "reason"?}}` with code
  `invalid_arguments` (400), `unsupported` (422), `busy` or `refused` (409), or
  `helper_unavailable` (503). `reason` is Core's short reason word, such as
  `not_running`, `already_running` or `branch_not_allowed`.
- Apply states: `verified`, `unverified`, `failed`, `busy`, `stale`, `expired`,
  `not_executed`, `executing`. `verified` is true only when Core's receipt says
  verified and every recorded check passed. An apply that is still running after
  45 seconds answers `executing`; applying the same receipt and hash again returns
  the outcome. One web apply runs at a time; another answers `busy`. An outcome
  Core could not report is `unverified` with a summary saying it is unknown.

## Public endpoints

All requests require `Authorization: Bearer TOKEN`. POST bodies are JSON.

| Method/path | Body/result |
|---|---|
| GET `/v1/capabilities` | Effective client identity and permissions |
| POST `/v1/conversations` | `{}` -> `{id}` |
| GET `/v1/conversations` | Own conversation identifiers, newest 100 |
| POST `/v1/conversations/{id}/requests` | `{message, context?, idempotency_key}` -> `{id,state}` |
| GET `/v1/requests/{id}` | Own request state and bounded answer |
| GET `/v1/requests/{id}/events` | SSE text deltas, progress, final state |
| POST `/v1/requests/{id}/cancel` | `{}` -> cancellation requested |

The idempotency key is 1–48 lowercase letters/digits/underscore/hyphen. Exact
retries return the original request; changing its content returns 409. It is
scoped to a client, including the conversation in the content digest. Only one
pending request per conversation is admitted. Polling status is appropriate after
a disconnected stream; never blindly resubmit under a new key.

SSE uses monotonically increasing `id` values and accepts `Last-Event-ID`. The
in-memory ring retains at most 512 events / 8 MiB per worker. An expired cursor
returns 409 `event_gap`; use request status instead. A finished/evicted request
may return JSON with `events_available:false` and its saved answer instead of SSE.

States: queued, running, completed, failed, cancelled, outcome_unknown. Cancel is
best effort until the broker confirms interruption. No automatic mutation retry.
Messages allow 16 Ki characters, context 32 Ki, public bodies 64 KiB. Answers are
capped at 64 Ki characters. Limits: 32 registered clients, 100 conversations per
client, 200 retained requests per client / 1,000 globally; reaching a retention
limit refuses new requests rather than forgetting idempotency records. No silent
deletion or unbounded transcript growth. Public HTTP has 32 handler slots.

## Trust boundary

Bind is IPv4 loopback only. No LAN listener, port forwarding, CORS or browser
origin access is enabled. Windows-host loopback forwarding must be checked on the
actual WSL setup; otherwise call from the mod's WSL server. Do not expose this
unencrypted bearer-token endpoint over a network. Same Windows-user or WSL-root
compromise is outside client-token isolation.

`api/` is root 0700, its database and control socket root 0600. `game-tasks/` is
root:ddagent 0710, with private per-conversation scratch. Root-local relay
access also checks Unix peer credentials. HTTP never accepts a client-supplied
role, owner, permission list, task path or raw Codex method. It returns generic
errors and does not log tokens, prompts, replies or request bodies.

The trusted Launcher relay alone accepts its existing bounded protocol messages;
the broker still enforces method policy and exact destructive-action approvals.
No public approval endpoint or approval-token transfer exists. An in-game request
cannot promote itself to maintenance; the user starts that work in the Launcher.

No game adapter is included. Game-session expiry, action validation and execution
receipts belong to that later integration; a chat response cannot prove game action.
