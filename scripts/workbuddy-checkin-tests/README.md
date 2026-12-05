# WorkBuddy check-in — offline tests

Run from the repository root:

```sh
python3 scripts/test_workbuddy_checkin.py
```

This performs the check-in static contracts, the OAuth safety suite, and the
cache/credits/UI structural suite. With Swift available it **compiles the real
production** `WorkBuddyRegion.swift` + `WorkBuddyCreditSummary.swift` +
`WorkBuddyCheckInEngine.swift` with `main.swift`
using `swiftc -swift-version 5 -parse-as-library` when available. Fixtures
inject time, account eligibility and deterministic HTTP envelopes: no
URLSession, Keychain, UserDefaults, live account or billing request is used.
The App adapter/UI are not part of this Foundation-only compilation.

For a machine with Swift (e.g. the reviewer's Mac), require runtime validation:

```sh
python3 scripts/test_workbuddy_checkin.py --require-swift
```

Without Swift, the default command explicitly prints a **SKIP**, whereas
`--require-swift` exits 1. Static success does **not** assert Swift compilation,
fixture execution, SwiftUI integration or a device smoke-test succeeded.
No CI workflow has been modified or triggered.

## Real Swift fixture coverage (22 cases)

- Already checked: no check-in POST; actual reward, streak and balance.
- Successful POST followed by authoritative status and refreshed balance.
- Duplicate `code=10001` followed by authoritative confirmation.
- Successful POST without status confirmation remains unconfirmed.
- HTTP 401/403/500 and malformed envelopes do not produce success.
- Manual/automatic concurrent calls share one singleflight gate.
- Explicit manual action is not swallowed by an existing status-only refresh.
- Multiple instances have independent results and opt-in (default off).
- Shanghai midnight expiry, independent of the device timezone.
- Explicit reset timestamp / HTTP Date preferred over local clock fallback.
- Network error: automatic backoff, immediate manual retry.
- Retry eligible after bounded 15-minute cooldown on a later active event.
- International manual one-time trial (0/14051), never daily/automatic.
- Off/disabled/logged-out accounts never execute.
- Opt-out during preflight cancels mutation and discards late results.
- Disable/logout during an await discards stale results and frees the gate.
- Account replacement clears prior day/reward/opt-in.
- Missing reward remains unknown; balance failure preserves independently
  confirmed check-in day and exposes a safe error; cache Codable round-trip.
- Pre-cancelled callers start no work.
- String business codes, explicit duplicate text and nonfinite numeric handling.
- Last waiter cancellation discards preflight results and prevents mutation.
- Cancelling one joined waiter preserves another waiter's shared action.

## Integration design and limits

- `WorkBuddyCheckInSection` replaces the unsupported generic quota card for
  WorkBuddy OAuth instances, rather than adding a duplicate section/watcher.
  It has stable plan/extra/remaining/action rows, a domestic-only auto switch,
  a title-right refresh slot, and reserved footer reward/status lines.
- `CreditGroups.Kind` maps `plan_base` + `plan_bonus` to plan credits and `addon`
  + `benefit` to extra credits, explicitly labelled. Each metric is optional;
  absent categories or incomplete member fields produce `—`, never zero or
  derived usage. `TotalCredits` is the direct remaining balance.
- Details: [cache/credits regression coverage](../workbuddy-cache-tests/README.md).
  UI and engine getters read only a credential-free in-memory snapshot. Keychain
  resolution and OAuth snapshot/rotation run in detached workers; record coding
  and persistence use a separate actor with revision and unchanged-state guards.
  Restored opt-in waits for identity resolution, and reset tombstones prevent
  an earlier asynchronous disk snapshot from resurrecting a deleted identity.
- Supported instances use the existing WorkBuddy OAuth Keychain accounts and
  `WorkBuddyChinaOAuthManager` refresh singleflight. API-key-mode instances are
  unchanged. No new credential store or account login flow is introduced.
- Initial foreground launch and later active transitions call `onActive` in
  nonblocking tasks. All opted-in enabled domestic instances are considered,
  not only the current chat's provider. There is no timer or background service.
- Only read-only status/balance is fetched on opening the details section.
  The international trial endpoint is never invoked by viewing/refreshing or
  by automatic scheduling, and a recorded claim never expires at midnight.
- Local UserDefaults stores only per-instance opt-in, account identity digest,
  confirmed reset/reward/streak/balance and safe error/backoff metadata. Explicit
  credential replacement/logout resets it; normal OAuth rotation preserves it.
  Cross-device credential changes are reconciled by identity on authRevision and
  foreground. Accounts without a server UID conservatively reset on token change.
- Both mutation intents and status refresh share a per-instance gate; cancellation
  is generation-checked and reference-counted across joined waiters. Disable,
  opt-out, logout and replacement cancel owned tasks and block result publication.
- Server status is queried before every domestic mutation; successful POST or
  duplicate text/code alone cannot invent a successful date or reward. Status
  must confirm `today_checked_in`; error envelopes/HTTP failures remain failures.
- No server text/body enters UI/logs/cache. Billing uses fixed official HTTPS
  hosts, existing regional UA/language, Bearer and `x-codebuddy-request: 1`;
  default TLS trust stays enabled, cookies disabled, redirects rejected.
- Cancellation cannot retract a mutation that already reached the vendor. A
  later status read reconciles this, rather than fabricating local success.
- Automatic retry is only on a later foreground event after 15 minutes, not a
  polling loop. A confirmed day suppresses automatic mutation until server reset
  (or Shanghai midnight). A clock rollback can prolong the local throttle until
  refresh; local dates are not server proof.
- The actual deployed reset field spelling and vendor envelope variants require
  review/device validation. Unknown/malformed responses fail closed. No real
  check-in/trial request, user-credit consumption, push or CI run was performed.
