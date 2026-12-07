# Native balance refresh: shared WorkBuddy renewal

## Production change
- `NativeBalanceLive` now calls `WorkBuddyChinaOAuthManager.shared`; the billing-only manager and its separate `refreshTasks` map are removed. Chat and balance therefore join the same per-instance flight keyed by the gate stamp.
- Moved credential-free receipt storage into `WorkBuddyChinaOAuthManager.swift` as internal `WorkBuddyOAuthRotationReceipts`. The shared manager's default `persist` sink samples `ProviderCredentialCache.shared.cheapCredentialStamp(for:)` immediately before and after its existing raw Keychain write and records only `(instanceId, before, after)` in memory. No tokens or tuple fields are retained/logged. This records the normal write boundary; it does **not** claim every SecItem operation succeeded.
- Coordinator still takes its before/after snapshots through `WorkBuddyOAuthCredentialGate`, checks the full old tuple and native account/config identity, and requires the exactly-one epoch and receipt proof before emitting `.workBuddyRenewed`. It does not catch/accept a compare failure or infer renewal from a changed token/generic bump. Existing scheduler recovery behavior is untouched.

## Receipt interface for the parallel test agent
`WorkBuddyOAuthRotationReceipts` is internal in the manager file:
- `record(_ instanceId: String, before: UInt64, after: UInt64)`
- `contains(_ instanceId: String, before: UInt64, after: UInt64) -> Bool`
- `WorkBuddyChinaOAuthManager.rotationReceipts` is the shared `nonisolated static let` receipt store.
The production default sink records it; a test-created manager with an injected `persist` closure intentionally does not automatically represent that production sink. Update fixture/script anchors from `NativeBalanceWorkBuddyRotationReceipts` / coordinator-local `rotationReceipts` to this type/store and model both callers using one manager/flight.

## Verification / remaining risk
`git diff --check` passed for the two allowed production files. `python3 scripts/test_native_balance_live_refresh.py` now extracts successfully and passes the static contracts except `renewal.actual-rotation-receipt-required`, whose assertion still demands the removed coordinator-local manager / receipt (`WorkBuddyChinaOAuthManager(persist:)` and `rotationReceipts.contains(...)`). Update that test contract to assert the new shared-manager store and shared flight; it is a stale test expectation, not a failed renewal proof. No Swift compilation is claimed (no `swiftc`). Receipt stamps are generic epochs and remain supplementary evidence only; full tuple/gate validation remains mandatory as implemented.
