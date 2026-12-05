# TRAE native check-in: offline fixtures

Run from the repository root:

```sh
python3 scripts/test_trae_checkin.py
python3 scripts/test_trae_checkin.py --require-swift
```

The Python runner checks shipping-source contracts, exact Xcode registration,
and English / Simplified Chinese / Traditional Chinese localization coverage.
When `swiftc` exists, it compiles the **actual production**
`TraeCheckInProtocol.swift`, `TraeCheckInCredentialGate.swift`,
`TraeCheckInConfigurationGate.swift`, and `TraeCheckInEngine.swift` together with
`main.swift`, then executes 64 fixture groups. There is no copied Python
implementation of the protocol, configuration revocation adapter, or engine.

The fixtures use synthetic tokens and an injected transport, without network,
Keychain, accounts, live status, or live claims. Coverage includes literal JSON
Bool vs number/string/null, flat/data envelopes, HTTP/business/auth errors,
unknown schemas, conflicting envelopes, no special success for 9095, exact
reference request headers/body/host, rejected identity/region/header injection,
status-before-claim, second-status confirmation, singleflight, per-instance
isolation, credential/config revocation, cancellation, and stale-flight cleanup.

Eight additional groups exercise the production configuration adapter used by
`ProviderConfigStore.config.didSet`, not hand-written replacement Account
strings. Six suspend a real engine status transport, rapidly assign config
changes without an intervening actor turn, then return literal false: disable /
enable, CN / international / CN, deletion / restoration, OAuth / API key /
OAuth, default / custom / default endpoint, and TRAE / other provider / TRAE.
Every cycle asserts zero claims, no stale publication, synchronous preparation
and credential-flight revocation, a changed configuration epoch, and preservation
of another instance's epoch/preparation/flight. The other groups check unchanged
projections retain valid status and a stale preparation cannot register a flight.
The fixtures compile the actual Foundation adapter, while source contracts cover
ProviderInstance projection and the config.didSet / Store.clear wiring; they do
not pretend to instantiate the UIKit/Combine Store on macOS.

A missing Swift compiler is printed as **SKIP**, not a runtime pass.
`--require-swift` exits nonzero when Swift fixtures cannot run. Static checks do
not establish that Swift compiles. The SwiftUI card and app-integrated Store
still require an Apple SDK/Xcode build and device validation; neither is claimed
by this runner. The `workbuddy-oauth-check.yml` workflow runs this runner with
`--require-swift` on TRAE feature/fix pushes, uploads its logs, and also builds all
native dependencies, the complete iOS app and an IPA. CI execution and success
are separate evidence; a local static pass is not an IPA build. No push or
scheduled task is performed by the tests.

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

The card always shows Plan credits / Extra credits / Remaining credits / Daily
check-in / Automatic daily check-in, with refresh in its header. The three
credit amounts remain unknown (—): the official entitlement-pack response is
not acquired by the existing quota adapter, and its product/status/endpoint
aggregation is not established here. Check-in `credits` / `extra_credits` are
never substituted for entitlement balances.

Automatic check-in defaults off per instance. Only a visible detail page in the
active foreground creates an entry; no app-wide schedule is installed. Each new
entry queries status, true never claims, and only explicit false plus opt-in
permits one claim followed by a second true status. Repeated renders/entries
within the same visibility session are deduplicated. Failure imposes a 15-minute
in-memory claim cooldown; new entries may query status during cooldown, while
manual retry remains explicit. Opt-out, leaving, backgrounding and config/
credential changes revoke preparation/flights synchronously via existing gates.
Only instance-ID -> boolean flags persist; no day/reset/observation/identity or
credential does. Reset rules remain unverified. An already processed POST cannot
be undone client-side.

Sixteen added groups exercise the production engine's default/off/on behavior,
status failure, true short-circuit, second-status confirmation, independent flag
restoration, reentry without local-day caching, deterministic backoff, concurrent
entry, off-on ABA, leave/background/account/config revocation, all six production
configuration ABA cycles in automatic mode, fixed URLError categories and silent
URLSession cancellation, manual retry during automatic cooldown, account-scoped
cooldown isolation, and propagation of parent cancellation. No copied scheduler
is tested. Source contracts additionally cover toggle lease rotation, queued
opt-in revocation, restoration/write ordering and instance-local UI task identity;
these are not runtime Store tests. UIKit/Combine Store and SwiftUI lifecycle
integration still require Apple SDK/device execution.

Network errors expose only fixed offline/timeout/TLS/generic categories;
CancellationError and URLError.cancelled expose no failure. These improve safe
diagnostics but do not prove or fix the screenshot's real-device root cause.
Token renewal is not invoked by check-in; authentication failures ask the user
to sign in again. Run --require-swift on a Swift-equipped host/CI before accepting
runtime behavior; this change does not push or start CI.
