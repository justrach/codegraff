# 0387. The MCP registry's lock is split: a call holds only its own server

Status: accepted 2026-12-02

## Context

`mcp.Registry` had one `Io.Mutex`. `callAt` held it for the whole round trip
of an MCP tool call, and every agent, subagents included, took it before
each model request (`mcp_pages.beforeRequest`: `settle`, `joinBeforeRequest`,
`refreshStale`), for the image handoff, for `/mcp` and for the run_task
guard. One slow tool call therefore delayed every other agent's next model
request, every call to every other server, and status reads, by up to the
length of that call. `refreshStale` also re-listed stale servers while
holding it.

Several readers (`hard_policy_gate.callDenial`, `rlm_mcp`,
`tools.companionRoute`, `mcp_status`, `codedbpro_report`, `toolCount`, ...)
read `Registry.tools` and `Registry.servers` without the lock while
writers replaced them (withdrawal, reconnect, refresh, connect merges). The
arena frees nothing, so this was not a use after free, but a slice header
could be read torn.

## Decision

The registry's state is split by what it protects, using the checked lock
types (ADR 0385):

- **Per server: `Server.conn.call`** (`checked.Locked(void)`,
  `src/mcp_conn.zig`). It serialises that server's request/response round
  trips and is held for the whole of one, as the registry lock was. Two calls
  to one server are still sent one at a time; nothing about the wire changes.
  It protects the transport and the fields a round trip writes (`next_id`,
  `initialized`, `era`, `protocol_version`, the notification sink's resume
  id). The value is not inside the lock because those fields are read across
  the MCP client; the lock owns nothing, and only `Held` from `mcp_conn.lock`
  proves it is held.
- **Per server: `Server.conn.view`** (`checked.Mutex(View)`): the transport
  kind, protocol version and launch config, published by whoever holds
  `call` as it lets go. `/mcp`, `graff mcp status`, the run_task guard and
  reconnect read the view, never the live fields, so they never wait for a
  call.
- **`Registry.catalog`** (`checked.Locked(Catalog)`): servers, tools and
  withdrawn tools. Readers take `snapshot()`, three slice headers copied
  under the lock, and use it after letting go: no writer changes a
  published slice in place, and the arena frees nothing before `deinit`.
  Every write (`mcp_registry_state.zig`: `append`, `swapIn`, `withdraw`,
  `replaceTools`) is a read-modify-write of the current catalog under the
  lock, so a withdrawal and a refresh or connect cannot undo each other.
  Sections allocate from the arena and do no I/O, so it is a parking
  `Locked`, not a spin lock.
- **`Registry.results`** (`checked.Locked(Results)`): staged images,
  `vision_capable` and the last MCP app path. The batch position of a call
  (`staging_seq`) is now a parameter of the call rather than a registry
  field.
- **`Registry.admin`** (`checked.Locked(void)`): the connect, merge and
  reconnect bookkeeping (`pending_starts`, `pending_names`,
  `first_request_join_skipped`, `connect_notices`, `task_arenas`,
  `lazy_stdio` while a reconnect overrides it). Every change to the server
  list holds it. It may be held across a new server's handshake, never
  across a call.

A call looks its tool up in a snapshot, takes that server's `call`, and
looks again: if the tool was withdrawn or a reconnect replaced the server
while it waited, it lets go and starts over, exactly as if it had queued
behind that change on the old single lock. `withdraw` and `replaceTools` act
only if the catalog still holds the server the call used.

`refreshStale` takes a stale server's `call` only if it is free
(`tryLockNow`); a server busy with a call keeps its stale mark and is
re-listed on a later request. A live reconnect swaps the new server in under
`admin`, lets `admin` go, and only then waits for a call still using the old
server, tears it down and marks it `retired`.

**Lock order.** `admin` and a server's `call` are never held together, in
either order. `call` -> `catalog`; `call` -> `results`; `admin` ->
`catalog`; `view` is taken under any of them and takes nothing. `catalog`
and `results` take nothing. A call made for an agent with its own image
inbox (`image_inbox.Sink`, #2019) stages into that sink under `call` instead
of taking `results`: `call` -> sink, and the sink's mutex is a leaf. The
registry arena needs no lock: it is thread-safe and frees nothing before
`deinit`. Against the existing chains
(`g_agent_jobs -> activity.mu -> transport`, `g_gui_mu -> ACP output_lock ->
transport`, `g_jobs.mutex -> g_gui_mu`, `steer_input_state -> steerLock`)
the only edge is the one the old lock already had: progress notices emitted
while a round trip waits go to the hosted sink under `call`, as they did under
the registry lock. Nothing under `catalog`, `results`, `view` or `admin`
reaches those locks, and none of those chains takes an MCP lock.

**No re-entry.** The checked locks panic on a same-thread re-lock, so every
nested path was mapped: `catalog` and `results` sections call no registry
function; under `call`, a round trip (wake, initialize, request, MRTR,
app snapshot, restart, withdraw, render) never calls back into `call` or
`callAt`, and a server-to-client request is only ever answered with a
decline or ping, never a model turn; `refreshStale` uses `tryLockNow`, which
cannot deadlock; under `admin`, connects run on servers not yet in the
catalog and merges await start tasks that use their own task-local registry.

## Consequences

- A slow call to server A no longer delays another agent's model request, a
  call to server B, a catalog read or a status read. Calls to A are still
  serialised.
- The pre-request path still waits for `admin` while a connect or merge
  holds it across a new server's handshake (`/mcp add`, `/mcp trust`,
  `/mcp reconnect`, a blocking boot join), as it did before. No `admin`
  holder waits for a call, so that wait is never a tool call's length.
- A stale catalog refresh can be deferred by a busy server for as long as it
  stays busy.
- `/mcp reconnect` of a server with a call in flight now returns once that
  call ends, and the new server already serves calls meanwhile; before, the
  reconnect itself waited for the call.
- Not changed: the lifecycle fields stay beside `admin` rather than inside
  its value; moving them in is mechanical and left for later. The LSP
  registry (`lsp.zig`) is a separate, read-only structure and is not part of
  this.
