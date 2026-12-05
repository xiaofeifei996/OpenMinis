# TRAE native check-in: offline fixtures

Run from the repository root:

```sh
python3 scripts/test_trae_checkin.py
python3 scripts/test_trae_checkin.py --require-swift
```

The Python runner checks shipping-source contracts, exact Xcode registration,
and English / Simplified Chinese / Traditional Chinese localization coverage.
When `swiftc` exists, it compiles the **actual production**
`TraeCheckInProtocol.swift`, `TraeCheckInCredentialGate.swift`, and
`TraeCheckInEngine.swift` together with `main.swift`, then executes 40 fixture
groups. There is no copied Python implementation of the protocol or engine.

The fixtures use synthetic tokens and an injected transport, without network,
Keychain, accounts, live status, or live claims. Coverage includes literal JSON
Bool vs number/string/null, flat/data envelopes, HTTP/business/auth errors,
unknown schemas, conflicting envelopes, no special success for 9095, exact
reference request headers/body/host, rejected identity/region/header injection,
status-before-claim, second-status confirmation, singleflight, per-instance
isolation, credential/config revocation, cancellation, and stale-flight cleanup.

A missing Swift compiler is printed as **SKIP**, not a runtime pass.
`--require-swift` exits nonzero when Swift fixtures cannot run. Static checks do
not establish that Swift compiles. The SwiftUI card and app-integrated Store
still require an Apple SDK/Xcode build and device validation; neither is claimed
by this runner. No CI, push, or scheduled task is configured by these changes.

## Evidence boundary

The wire shape comes from the existing project reference
`/var/minis/shared/sign-backup/sign.py:137-174`, read as source only. Its comments
are not official documentation or live protocol proof. The reference script is
not run, copied into this repository, or accessed outside that code range.

Native account mapping is supported by existing `TraeSignIn.Credentials`,
`TraeAccountManager` storage of the access/device/site/gate/api-origin tuple,
and `TraeAPI.accountHeaders` using `Cloud-IDE-JWT` for the access token. This is
source-level identity compatibility, not confirmation that a real account is
eligible for the check-in service.

Only explicit native CN OAuth metadata with a saved device ID and known native
origin/gate is accepted. International, unknown-region/legacy, custom-endpoint,
non-OAuth, disabled, missing-device, and manual-token-override records do not
send check-in requests. No device ID or missing region is inferred.

Only manual claiming is implemented. The visible card may query status on
foreground entry/configuration changes; it never claims automatically. Reset
rules, actual eligibility, response-field meanings, and repeated-foreground
automatic cadence are unverified, so no daily cache, local midnight inference,
automatic opt-in, background scheduling, or claim retry loop is implemented.
The raw `credits` / `extra_credits` fields are intentionally not displayed as
balance, today's reward, or otherwise interpreted. Token renewal is not invoked
by check-in; authentication failures ask the user to sign in again.
