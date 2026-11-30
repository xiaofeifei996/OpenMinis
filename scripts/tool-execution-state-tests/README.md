# Tool execution lifecycle regression

## Run locally (offline)

```sh
python3 scripts/test_tool_execution_state.py
python3 scripts/test_wait_presentation.py --static-only
python3 scripts/test_trae_stream_error_safety.py
python3 scripts/ios-unit-tests/static_check.py
git diff --check
```

The first command runs source guards and assembles an isolated Swift fixture.
If `swiftc` is missing it explicitly SKIPS compilation/runtime execution, not the
source guards. A successful source-only run is **not** a Swift build or device
verification. No network, application storage, user configuration, credentials,
or running iSH kernel is used.

On a Swift-equipped worker, after review (this change does not start CI):

```sh
python3 scripts/test_tool_execution_state.py --require-swift
```

`--require-swift` fails if no compiler exists. The fixture inserts the production
`execute()`, inflight types, PID snapshot implementation, trace implementation,
status enum and waiting predicate verbatim into `main.swift.in`. Only kernel,
router, mounting, and `runCommand` are stubs. Compilation uses Foundation and
Swift concurrency; no Xcode simulator is needed for this isolated fixture.
An actual iOS app build and existing Swift/XCTest suites are still required.

Runtime cases cover pre-cancel before registration cleanup, normal/throwing
returns, cancellation after registration/during suspension, another live command
in the same session, another session completing, PID snapshot cleanup, task-local
trace correlation, and the waiting predicate for every existing terminal/active
status. They do not exercise real native spawn, kernel locks, kill or timeout.

A local historical negative control (expected nonzero exit):

```sh
python3 scripts/test_tool_execution_state.py --source-ref fd43ec5578bd3b107c71044a8dbb76db1fe924ad
```

In particular, the original cancellation check precedes its cleanup `defer`,
which fails `test_cleanup_installed_before_cancellation_mount_or_await`.

## Interpreting sparse `[ToolPhase]` events

- `toolID`: a local AssistantBlock UUID, **not** provider-controlled tool IDs.
- `execID`: per-coordinator-call UUID. `none` means the outer tool-handler scope;
  bash bootstrap/retry executions can have multiple execIDs for one toolID.
- `queued`: arguments complete; remaining SSE input, batch capacity or writer
  dependencies may still prevent dispatch.
- `dispatched`: tool handler passed its cancellation/preflight checks and entered
  execution. Shell permissions, configured delay, mount/environment preparation,
  and native spawn can still follow. It is **not** evidence of a guest PID.
- `spawn`: about to invoke the existing native executor; no PID has returned yet.
- `pid`: executor returned a number; negative numbers are creation/exec failures.
- `exit`: executor completion callback, including late/synthetic completion.
  `executorError=0` is the ordinary callback; `-3` can be timeout/sweeper
  finalization rather than a guest exit notification. Do not infer OS exit from
  this event alone.
- `timeout`: the existing post-PID timeout won the continuation claim.
- `terminal`: this scope returned (or threw); **not** proof the guest has exited.
  A background delegate job can also outlive its tool-handler return.
- `uptimeMs`: monotonic ordering/interval aid; normal logger timestamps remain.

Callbacks may race the PID-return event or arrive after terminal. Correlate by
both UUIDs rather than requiring a single universal event ordering.

New events contain only UUIDs, a fixed phase, numeric PID/exit/executor error and
uptime. They reuse AppLogger at lifecycle boundaries, not output lines, input
chunks or render frames; no new per-frame disk writes or logging backend exists.
This is not an audit/redaction of every pre-existing app log call.

## Conservative compatibility limits

The existing ToolBlockStatus enum, active/Stop handling, persistence and wire
protocols remain unchanged. An ephemeral `toolDispatchPending` bit adds accurate
waiting text to generic tool capsules/details/status-bar output and copy details.
Terminal statuses suppress stale waiting bits. Execution timing and spoken
execution announcements now start at handler dispatch, not argument completion.
Other existing consumers may still treat both waiting and dispatched tools as
active; this is deliberate, avoiding a wide enum migration.

The default timeout, its installation after native PID return, executor, locks,
spawn implementation, Trae/model protocols and user settings are not changed.
A hang before PID can still outlive that timeout. These changes establish a
cleanup fix and diagnostic distinctions, **not** the root cause of any screenshot
or proof that all sources of tool latency have been fixed.
