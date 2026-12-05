# WorkBuddy OAuth — production offline regression fixtures

Run `python3 scripts/test_workbuddy_oauth.py`, or the existing aggregate entry
`python3 scripts/test_workbuddy_checkin.py`. Both are offline. Existing CI's
`--require-swift` invocation automatically includes the OAuth fixtures; no remote
workflow needs to be dispatched. `--require-swift` fails when swiftc is missing.

The OAuth binary directly compiles these **unmodified production source files**:

- WorkBuddyRegion.swift
- WorkBuddyCheckInEngine.swift (safe Failure enum)
- WorkBuddyOAuthCredentialGate.swift
- WorkBuddyChinaOAuthManager.swift
- WorkBuddyChinaOAuthFlow.swift (only the UIKit browser presenter is platform-gated)
- WorkBuddyCheckInOAuthError.swift

`main.swift` supplies app configuration/LLMModel type stubs and Keychain defaults
that trap if accessed. Manager credentials, clock, eligibility and refresh
transport are injected. The separate real-Flow tests use an ephemeral URLSession
whose URLProtocol intercepts **every** request; no real DNS, socket, server,
account, Keychain, UserDefaults or credit mutation is used.

## 18 runtime fixture cases (not executed unless swiftc is present)

1. Remove from a detached/non-MainActor writer revokes a suspended refresh;
   deliberately cancellation-ignoring transport cannot write any field.
2. Manual replacement survives an old success; new static bearer remains usable.
3. UID/domain/enterprise/refresh-token mutation independently revokes old refresh.
4. Instance deletion prevents writes even if credentials remain in storage.
5. Post-await eligibility/region checks fail closed without a reset callback.
6. Normal concurrent callers share one flight and one rotation; generation and
   explicit preserve-check-in flag remain unchanged.
7. Old deferred cleanup cannot remove a replacement flight or cancellation hook.
8. Snapshot mismatch rejects an externally changed credential set.
9. Access-only imports return existing bearer without refresh/write.
10. Access with known future expiry remains usable without a refresh token,
    including inside the ordinary five-minute proactive refresh window.
11. Expired/invalid access expiry, NaN and refresh-only expiry metadata fail closed.
12. Expired refresh + expired access fails; unexpired access can finish its lifetime.
13. Network refresh errors keep credentials, classify as network and free flight.
14. Gate cleanup is identity-scoped; cancellation handlers may reenter the gate.
15. 200 detached commit/replacement races prove no check/write gap restores an
    old field after a new manual token wins.
16. Typed auth/network/server/malformed/cancellation classification never exposes
    original response text; unknown errors do not become login expiry.
17. Real Flow.refreshToken request headers, endpoint and rotation payload parsing
    via injected URLProtocol, not a duplicate Flow/Token/Error implementation.
18. Real Flow HTTP 401/403/503, business rejection, malformed JSON/missing access,
    and offline transport stay distinct through the production safe classifier.

## Integration audit and boundaries

- ProviderKeychainHelper synchronously fences all explicit manual-token and
  `workbuddy-*` writes/deletes. It schedules UI resets only **after** invalidation
  and raw persistence; this asynchronous UI task is not the revocation mechanism.
- Manual replacement/removal clears old WorkBuddy UID/domain/refresh/expiry
  metadata under the same fence, preventing a subsequent refresh from switching
  back to the old account. Cleanup scans Keychain **attributes only**, not token
  values, and does not delete other providers' OAuth data.
- Implicit OAuth rotation uses a dedicated raw sink inside gate.commit, without
  recursively entering saveOAuthString, advancing generation or resetting opt-in.
- Config's central didSet invalidates removed/disabled/retyped WorkBuddy instances,
  including bulk applyConfig, backup restore and sync removal. removeInstance's
  manual-token deletion also clears WorkBuddy metadata. There is no standalone
  ProviderKeychainHelper.deleteAll API in this tree; delete-all via bulk config
  replacement is covered by this observer, and per-field cleanup by the helpers.
- No Task.cancel callback is invoked under the gate lock; no async actor hop,
  MainActor dispatch-and-wait, or await occurs inside the gate. Keychain remains
  synchronous as before; fixture concurrency does not require main-thread waits.
- The complete iOS ProviderConfigStore/Security/Combine adapter and SwiftUI app are
  **not** compiled into this Foundation fixture. Their hooks have static contracts;
  real Keychain status failures, iCloud writes during the tiny comparison/write
  window, system-level deletion outside these helpers, app signing/build/device
  integration and live vendor behavior require separate validation. Gate protects
  cooperating in-process writes, not an OS-wide Keychain transaction. Multiple
  SecItem writes are atomic relative to helper mutations, not durable transactional
  writes if the app dies or Security rejects an operation midway.
- A known finite unexpired access is usable; an already expired access is never
  blindly returned. Refresh-expiry rejection is not fabricated from network/5xx.
- This change does not add polling, automatic UI mutations, change billing intent
  rules or touch previous probe/speed-test fixes. Cross-day display has separate
  static contracts in the aggregate test entry point.

If the command prints `SKIP ... swiftc unavailable`, **neither Swift compilation
nor any runtime fixture has passed**. Static checks are not a substitute for
`python3 scripts/test_workbuddy_checkin.py --require-swift` on a Swift-capable Mac.
