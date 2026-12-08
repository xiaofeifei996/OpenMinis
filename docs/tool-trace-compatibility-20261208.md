# Tool trace compatibility workaround (2026-12-08)

## Scope and evidence

The iOS 16.4.1 crash incident `410B49A0-9FA6-45C2-AB69-E6846DA3A1E7`
was matched to the Release `2a5e560` executable UUID
`A361024E-B26A-3141-B526-21DA8B85B89B`.
The failed call is at preferred address `0x100572f7c`; its return address
`0x100572f80` matches the IPS's AgentLoop child frame (+1072).
The executable's below-iOS-18 path performs a task allocation, a value copy,
`swift_task_localValuePush`, then `swift_task_dealloc` before entering
`executeSingleToolUse`.

The leading mechanism hypothesis is that the temporary task allocation is
released while a later, hidden TaskLocal allocation remains on the task's
LIFO allocator. This is supported by the instruction sequence and Swift
runtime source, but the IPS does not contain the full runtime fatal message.
No exact optimizer pass, known issue/fix version, or exclusive iOS-16 impact
has been established. This is a targeted workaround, not a proof that the
underlying compiler/runtime defect has been fixed.

## Change

Inside the existing structured TaskGroup child only:

- iOS 18 and later retain the existing async `TaskLocal.withValue` scope.
- iOS 16/17 call the same `executeSingleToolUse` directly with the same
  arguments and return the same indexed result, without binding this
  diagnostic TaskLocal.

The deployment target, Release optimizations, maximum concurrency,
reader-after-writer barriers, group draining/result ordering, weak-self
teardown result, and cancellation logic are unchanged. No detached tasks,
shared mutable trace IDs, thread-local substitutes, or new network requests
are introduced. The existing nested-framework signing and page-hash gate
remain intact.

## Explicit diagnostic trade-off

On the compatibility path, lifecycle events relying on the implicit
`ToolExecutionTrace.toolID` no longer acquire the per-tool local block UUID
from this scope. They normally log `toolID=none`. An already inherited
TaskLocal value is not forcibly cleared. Events supplied an explicit ID
(such as the queued event) retain it. `executionID`/PID/outcome tracking is
not removed. This reduces cross-phase diagnostic correlation on iOS 16/17;
it does not intentionally disable tool execution or shell cancellation.

## Validation and limits

The regression runner is
`scripts/test_tool_execution_trace_compatibility.py`:

```sh
python3 scripts/test_tool_execution_trace_compatibility.py --emit-dir build/tool-trace-compatibility
python3 scripts/test_tool_execution_trace_compatibility.py --require-swift --emit-dir build/tool-trace-compatibility
```

CI runs the strict command, parses both relevant production Swift files,
and uploads evidence with the exact commit SHA. A missing Swift compiler
must not be reported as a runtime pass. The portable fixture can select
both routes by an explicitly recorded test-only transformation of the
production availability condition. This checks the extracted code's
semantics; it is not execution on the actual iOS 16 runtime, nor proof of
the resulting device binary's platform-version branch.

Before claiming a usable release:

1. Inspect the final commit's regression evidence and full iOS build.
2. Match the delivered executable UUID and metadata to that build.
3. Recheck embedded code signatures and the corrupted-page negative control.
4. Inspect optimized arm64 code to ensure the old-system path cannot enter
   this TaskLocal push scope (and the modern path retains the trace scope).
5. Repeat the affected tool workflow, concurrent tools and stop/teardown on
   the user's iOS 16.4.1 device. Keep the original IPS for comparison.

No local static test or macOS fixture establishes a true-device crash fix,
frame-time improvement, or stable behavior on every OS version.
