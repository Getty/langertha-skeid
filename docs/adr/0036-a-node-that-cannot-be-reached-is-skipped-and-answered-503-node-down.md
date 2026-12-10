# ADR 0036 — A node that cannot be reached is skipped, and its model answered 503 node_down

- Status: proposed — partly implemented (skeid k142): the chained-Skeid pass-through is unfinished, t/111 has 2 red tests
- Date: 2026-12-10
- Tags: routing, health, errors, upstream

---

## Context

When every node serving a model is down — connection refused, host unreachable, operator set
it unhealthy — Skeid answers slowly or vaguely:

- A connect to a dead host waits for the user agent's fixed 10 s connect timeout
  (`build_app`), then answers `502 upstream_error`. The next request to the same node waits
  10 s again: nothing remembers the failure.
- A model whose nodes are all set unhealthy is answered `503 model_not_found`, the same answer
  as a name nobody serves. A downstream cannot tell "this model does not exist" from "this
  model exists and is down right now", so it cannot show "unavailable" or alert on it.
- A Skeid fronting another Skeid turns the downstream's error into its own `upstream_error`,
  so the reason is lost one layer up.

The connect timeout cannot simply be lowered: `SKEID_UPSTREAM_TIMEOUT` is the request and
inactivity bound and has to stay long for slow first tokens, and some nodes (a cloud
provider across an ocean) legitimately take longer to connect than a GPU in the same rack.

Health is operator state (CONTEXT.md, ADR 0009): no error ever writes the `healthy` flag. That
rule stays.

## Decision

**A connect that fails marks the node unreachable in this process; an unreachable node is not
eligible until a connect probe reaches it again. A model whose matching nodes are all unhealthy
or unreachable is answered at once with `503`, `Retry-After` and a `node_down` body in the
client's format. A downstream Skeid's `node_down` passes through unchanged.**

### Connect timeout

- Node field `connect_timeout_ms`: a positive integer, the connect timeout of that node's
  upstream connections only. A node file may set it too.
- `routing.connect_timeout_ms`: the default for every node without one. Removed from the file,
  it goes back to none.
- Neither set: the user agent's connect timeout from `build_app`, 10 s, as before.
- It bounds the connect only. `SKEID_UPSTREAM_TIMEOUT` (request and inactivity) is untouched.
- Applied by setting the shared user agent's `connect_timeout` for the duration of the one
  `start` call and restoring it: Mojo::UserAgent reads it synchronously when it opens the
  connection, so no other request sees it. A kept-alive connection is reused without a connect.

### Unreachable is not unhealthy

- **Unreachable** is a runtime state per process, kept apart from **Health**. `healthy` is still
  only ever written by the operator; `GET /skeid/nodes` shows it unchanged.
- A connect failure is an upstream transaction that failed with no connection assigned and no
  response: refused, connect timeout, name not resolved, TLS handshake failed. Anything after a
  connection existed (a 5xx, a premature close, an inactivity timeout) is not a connect failure
  and marks nothing.
- The node becomes ineligible for routing at once (an inventory change, `_bump_inventory`).
- A probe then opens a plain TCP connection to the node's host and port every
  `reachability_probe_ms` (default 2000), bounded by the node's connect timeout. The first
  connect that succeeds makes the node eligible again. The probe runs on a `Mojo::IOLoop`
  timer, never on the request path, and stops when the node is removed.
- Under `--workers` each process marks and probes for itself, like every other runtime state.
- The registry snapshot (ADR 0017) still reports `healthy` as the operator set it; a fronting
  Skeid learns of an unreachable downstream node through the pass-through below.

### The answer

- **The request whose connect failed** is answered `503` `node_down` (not `502`), its slot given
  back by the `request.finish` that path always made, and recorded as a usage event with status
  `503`, `error_type` `node_down`. It is not retried on another node: nothing was sent, but
  retrying is failover, and failover stays what routing does for the next request.
- **Routing**: when no tier of the plan has an eligible node but some tier has a node that
  would be eligible if it were healthy and reachable, the answer is `503` `node_down` instead of
  `503 model_not_found`. Same status as before; the body says which case it is. `403` (policy)
  and `429` (saturation) are unchanged and come first as before.
- **Bodies**, message `model <m> is unavailable: no reachable node` with `<m>` the requested
  model:
  - OpenAI face: `{"error":{"type":"model_unavailable","code":"node_down","message":...}}`
  - Ollama face: `{"error":"..."}`
  - Anthropic face: the existing error envelope (`{"type":"error","error":{"type":"api_error",
    "message":...}}`), whose type comes from the status as for every Anthropic error; an
    Anthropic SDK knows no `model_unavailable`.
- **`Retry-After`**: the probe interval in whole seconds, at least 1.

### Chained Skeids

A node that answers `503` with an OpenAI error body of `type` `model_unavailable` and `code`
`node_down` is a downstream Skeid saying the same thing. It is answered `503` `node_down` with
the downstream's message and its `Retry-After` (when that is a whole number of seconds, else
ours). The node answered, so it is not marked unreachable, and the request is not retried: one
layer's outage is not multiplied into retries across layers.

## Choices made in this ADR (the implementer's, not the maintainer's)

- The request that discovers a dead node gets `503 node_down` rather than being re-routed.
- An operator-unhealthy node counts as down for the routing answer, like an unreachable one.
- No environment variable for the connect timeout (the card left `SKEID_UPSTREAM_CONNECT_TIMEOUT_MS`
  optional); `routing.connect_timeout_ms` is the one global default.
- `reachability_probe_ms` is a constructor attribute, not a config key.
- The Anthropic body keeps the status-derived type (`api_error`) instead of a new type.
- The realtime route applies the connect timeout and marks an unreachable node, but keeps its
  `502` answer (relayed route, its own error contract).

## Consequences

- A dead node costs one request its connect timeout, then nothing until it answers again.
- A client and a downstream Skeid can tell `model_not_found` (no such model) from `node_down`
  (exists, down now) by the body, and both from `429` (busy) by the status.
- Health remains operator state; "repeated errors demote a node" (CONTEXT.md, flagged
  ambiguity) is still open — reachability is about a connect, not about errors.
- A node with a wrong port stays unreachable until the config changes; the probe keeps trying
  at its interval, which costs one connect attempt per interval per process.
