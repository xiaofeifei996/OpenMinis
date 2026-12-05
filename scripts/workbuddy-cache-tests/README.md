# WorkBuddy account cache / credits / fixed card regression

Run offline from repo root:

```sh
python3 scripts/test_workbuddy_cache.py
python3 scripts/test_workbuddy_cache.py --require-swift
# Full integration entry point (includes this suite and OAuth suite):
python3 scripts/test_workbuddy_checkin.py
```

The default command validates **47 structural contracts**. With `swiftc`, it
also compiles the real production cache, credential gate, engine, region and
credit summary model against `main.swift` (23 deterministic runtime cases).
No copied Python model is substituted for the Swift runtime. No credentials,
Keychain, real URLSession, billing POST or API request is used by these fixtures.
A missing compiler is an explicit SKIP; `--require-swift` exits nonzero.
The source-level UI contracts are not a SwiftUI render or device performance test.

## Runtime fixture coverage

- Cold/hot synchronous body snapshots invoke the loader zero times.
- Coalesced async waiters observe a published snapshot, with one resolver.
- TTL read deduplication, while safe prior snapshots remain readable.
- Pre-send forced background identity resolution bypasses TTL and snapshots
  started before token retrieval, covering external Keychain sync without gate mutation.
- Off-actor replacement revokes cached authentication immediately.
- Old uncancellable resolver cannot resurrect data or remove a newer flight.
- Delete/retype/disable during resolution rejects the old descriptor.
- Explicit discard rejects an uncancellable late completion.
- Separate account IDs/regions resolve and invalidate independently.
- Same-UID replacement changes account epoch, so old requests are unequal.
- Same-UID replacement blocks pending engine response publication and further POSTs.
- UI epoch check does not wait for the gate's slow persistence lock.
- Async restore keeps opt-in while identity is unresolved, but hides old records.
- Reset/delete tombstones beat older disk snapshots and preserve newer state.
- Resolved new identity cannot inherit auto flag or prior confirmed day.
- Old Codable record without a credits field remains readable.
- Four official category kinds, numeric strings, direct remaining balance.
- Missing used is unknown, never computed by subtracting remaining.
- Missing any member metric poisons that metric only, not all other metrics.
- Missing/unknown kinds and Packages-only data do not invent a category/zero.
- Boolean/negative/nonfinite/null/malformed values rejected; real zero preserved.
- Overflow is unknown rather than infinity.
- Optional credit metrics survive Codable round trip.

## Verified field mapping and conservative display

Reference evidence was supplied from downloaded public WorkBuddy usercenter JS
in `/var/minis/workspace/wb-credit-research/` (`card.pretty.js`,
`excerpt-4-0.pretty.js`, `parse-resource-summary.mjs`), not from user credentials
or a real account request. Input is the billing HTTP JSON **body.data**, not an
Axios response wrapper:

| Field | Meaning / treatment |
| --- | --- |
| `TotalCredits` | Direct remaining balance; never sum usage groups to invent it |
| `CreditGroups[].Kind=plan_base` | Plan base allocation |
| `plan_bonus` | Plan bonus, not purchased extra |
| `addon` | Purchased extra allocation |
| `benefit` | Platform rewards |
| `CycleTotalCapacity` / `CycleUsedCapacity` / `CycleRemainCapacity` | Independent optional nonnegative finite metrics, numeric strings accepted |

The two-row card labels plan as **Base + plan bonus**, extra as **Purchased +
platform rewards**. Both categories must exist to display a combined metric;
all present members of each category must supply that metric. Any missing
contribution yields `—`, not an assumed zero. Unknown kinds are ignored. No
`used = total - remaining` fallback: the vendor also has frozen package credits.
`Packages[]` is deliberately not mixed into `CreditGroups`, avoiding double
counting or guessing category membership. Old balance-only cached records still
show their actual balance, with unknown plan/extra rows until a refresh.

## Remaining validation

An Xcode/iOS build and rendered accessibility/large-type checks are required on a
Mac/device. Neither Python static success nor a missing-compiler SKIP establishes
Swift compilation, actor correctness under a real app build, visual fit, actual
Keychain latency or a real vendor response/credit claim. Keep real-account tests
explicit and controlled: viewing/status must never claim the international trial.
