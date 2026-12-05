import Foundation

struct FixtureError: Error { let message: String }
func expect(_ value: Bool, _ message: String) throws {
    if !value { throw FixtureError(message: message) }
}
@MainActor func eventually(_ predicate: () -> Bool) async throws {
    for _ in 0..<10_000 {
        if predicate() { return }
        await Task.yield()
    }
    throw FixtureError(message: "continuation not reached")
}
@MainActor final class CacheHarness {
    let gate = WorkBuddyOAuthCredentialGate()
    var descriptors: [String: WorkBuddyCheckInAccountCache.Descriptor] = [
        "a": .init(id: "a", region: .china, enabled: true),
        "b": .init(id: "b", region: .international, enabled: true)
    ]
    var clock = Date(timeIntervalSince1970: 1000)
    var loads = 0
    var pending: [Int: CheckedContinuation<WorkBuddyCheckInAccountCache.Resolution?, Never>] = [:]
    var stamps: [Int: WorkBuddyOAuthCredentialGate.Stamp] = [:]
    lazy var cache = WorkBuddyCheckInAccountCache(gate: gate, now: { self.clock },
        descriptor: { self.descriptors[$0] }, load: { descriptor in
            self.loads += 1
            let call = self.loads
            self.stamps[call] = self.gate.stamp(instanceId: descriptor.id)
            // Deliberately ignores cancellation, like a slow Keychain read.
            return await withCheckedContinuation { self.pending[call] = $0 }
        })
    func begin(_ id: String = "a", force: Bool = false) -> Task<Void, Never> {
        Task { await cache.resolve(id, force: force) }
    }
    func finish(_ call: Int, identity: String = "uid", authenticated: Bool = true) {
        pending.removeValue(forKey: call)!.resume(returning: .init(
            stamp: stamps[call]!, identity: identity, authenticated: authenticated))
    }
}

@main struct CacheFixtures {
    @MainActor static func main() async throws {
        var passed = 0
        func test(_ name: String, _ run: @MainActor () async throws -> Void) async throws {
            try await run(); passed += 1; print("PASS cache runtime:", name)
        }
        try await test("cold/hot body snapshots never invoke loader") {
            let h = CacheHarness()
            for _ in 0..<10_000 { _ = h.cache.account("a") }
            try expect(h.loads == 0, "body loaded credentials")
            let task = h.begin()
            try await eventually { h.loads == 1 }; h.finish(1); await task.value
            for _ in 0..<10_000 { try expect(h.cache.account("a") != nil, "lost hot snapshot") }
            try expect(h.loads == 1, "hot body loaded credentials")
        }
        try await test("coalesced waiters all observe completed publication") {
            let h = CacheHarness(), first = h.begin(), second = h.begin()
            try await eventually { h.loads == 1 }
            for _ in 0..<50 { await Task.yield() }
            try expect(h.loads == 1, "duplicate load")
            h.finish(1); await second.value; await first.value
            try expect(h.cache.account("a")?.identity == "uid", "waiter resumed before publish")
        }
        try await test("cache TTL deduplicates then reloads without blocking snapshots") {
            let h = CacheHarness(), first = h.begin()
            try await eventually { h.loads == 1 }; h.finish(1); await first.value
            await h.cache.resolve("a"); try expect(h.loads == 1, "TTL ignored")
            h.clock = h.clock.addingTimeInterval(16)
            let next = h.begin(); try await eventually { h.loads == 2 }
            try expect(h.cache.account("a") != nil, "stale-while-resolve removed safe snapshot")
            h.finish(2); await next.value
        }
        try await test("pre-send forced identity check bypasses TTL and older same-epoch flight") {
            let h = CacheHarness(), initial = h.begin()
            try await eventually { h.loads == 1 }; h.finish(1, identity: "initial"); await initial.value
            // No gate mutation: model external Keychain sync, within UI TTL.
            let fresh = h.begin(force: true); try await eventually { h.loads == 2 }
            let afterToken = h.begin(force: true); try await eventually { h.loads == 3 }
            h.finish(2, identity: "stale-before-token"); await fresh.value
            try expect(h.cache.account("a")?.identity == "initial", "older forced flight published")
            h.finish(3, identity: "synced-after-token"); await afterToken.value
            try expect(h.cache.account("a")?.identity == "synced-after-token", "forced check used UI TTL/old flight")
        }
        try await test("off-actor replacement hides snapshot immediately without UI reset") {
            let h = CacheHarness(), task = h.begin()
            try await eventually { h.loads == 1 }; h.finish(1); await task.value
            let gate = h.gate
            await Task.detached { gate.invalidate(instanceId: "a") }.value
            try expect(h.cache.account("a") == nil, "old account visible after revoke")
        }
        try await test("late old resolver cannot resurrect replacement or remove newer flight") {
            let h = CacheHarness(), old = h.begin()
            try await eventually { h.loads == 1 }
            h.gate.invalidate(instanceId: "a")
            let newer = h.begin(); try await eventually { h.loads == 2 }
            h.finish(1, identity: "old"); await old.value
            try expect(h.cache.account("a") == nil, "old result restored")
            let joined = h.begin()
            for _ in 0..<50 { await Task.yield() }
            try expect(h.loads == 2, "old cleanup removed new flight")
            h.finish(2, identity: "new"); await newer.value; await joined.value
            try expect(h.cache.account("a")?.identity == "new", "new result discarded")
        }
        try await test("deletion/retyping/disable during resolve cannot publish old descriptor") {
            for mode in 0..<3 {
                let h = CacheHarness(), task = h.begin()
                try await eventually { h.loads == 1 }
                if mode == 0 { h.descriptors["a"] = nil }
                if mode == 1 { h.descriptors["a"] = .init(id: "a", region: .international, enabled: true) }
                if mode == 2 { h.descriptors["a"] = .init(id: "a", region: .china, enabled: false) }
                h.finish(1); await task.value
                try expect(h.cache.account("a") == nil, "old descriptor published")
            }
        }
        try await test("explicit discard rejects uncancellable completion") {
            let h = CacheHarness(), task = h.begin()
            try await eventually { h.loads == 1 }; h.cache.discard("a")
            h.finish(1); await task.value
            try expect(h.cache.account("a") == nil, "discarded result resurrected")
        }
        try await test("accounts remain isolated and resolution independent") {
            let h = CacheHarness(), a = h.begin()
            try await eventually { h.loads == 1 }
            let b = h.begin("b"); try await eventually { h.loads == 2 }
            h.finish(2, identity: "b-uid"); await b.value
            try expect(h.cache.account("b")?.region == .international && h.cache.account("a") == nil, "cross-account state")
            h.finish(1, identity: "a-uid"); await a.value
            h.gate.invalidate(instanceId: "a")
            try expect(h.cache.account("b")?.identity == "b-uid", "unrelated revoke")
        }
        try await test("same UID replacement still changes request account epoch") {
            let h = CacheHarness(), first = h.begin()
            try await eventually { h.loads == 1 }; h.finish(1); await first.value
            let old = h.cache.account("a")
            h.gate.invalidate(instanceId: "a")
            let next = h.begin(); try await eventually { h.loads == 2 }
            h.finish(2); await next.value
            let new = h.cache.account("a")
            try expect(old?.identity == new?.identity && old != new, "same UID bypassed request revocation")
        }
        try await test("same-UID cache replacement prevents pending engine result publication") {
            let h = CacheHarness(), first = h.begin()
            try await eventually { h.loads == 1 }; h.finish(1); await first.value
            var pending: CheckedContinuation<WorkBuddyCheckInEngine.Reply, Never>?
            var paths: [String] = []
            let engine = WorkBuddyCheckInEngine(account: { h.cache.account($0) }, transport: { _, path in
                paths.append(path)
                return await withCheckedContinuation { pending = $0 }
            })
            let action = Task { await engine.run("a", intent: .manual) }
            try await eventually { pending != nil }
            h.gate.invalidate(instanceId: "a")
            let next = h.begin(); try await eventually { h.loads == 2 }
            h.finish(2); await next.value
            pending!.resume(returning: .init(status: 200, data: Data(#"{"code":0,"data":{"today_checked_in":true,"today_credit":100}}"#.utf8)))
            await action.value
            try expect(paths.count == 1 && engine.record("a")?.confirmedUntil == nil && engine.record("a")?.credit == nil,
                       "old same-UID response published or sent subsequent mutation")
        }
        try await test("UI stamp checks do not wait behind slow persistence lock") {
            let gate = WorkBuddyOAuthCredentialGate(), stamp = gate.stamp(instanceId: "a")
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let task = Task.detached {
                gate.snapshot(instanceId: "a") {
                    entered.signal()
                    _ = release.wait(timeout: .now() + 2)
                }
            }
            let started = await Task.detached { entered.wait(timeout: .now() + 2) }.value
            try expect(started == .success, "snapshot not entered")
            let before = Date()
            let current = gate.isCurrent(stamp)
            let elapsed = Date().timeIntervalSince(before)
            release.signal(); _ = await task.value
            try expect(current && elapsed < 0.5, "UI queued behind credential I/O")
        }
        try await test("async restore preserves opt-in while identity still resolving") {
            var account: WorkBuddyCheckInEngine.Account?
            let engine = WorkBuddyCheckInEngine(account: { _ in account }, transport: { _, _ in throw CancellationError() })
            let saved = WorkBuddyCheckInEngine.Record(identity: "uid", automatic: true)
            engine.restore(["a": saved]); engine.reconcile(["a"])
            try expect(engine.records["a"]?.automatic == true && engine.record("a") == nil, "unresolved restore erased/exposed state")
            account = .init(id: "a", region: .china, identity: "uid", enabled: true, authenticated: true)
            engine.reconcile(["a"])
            try expect(engine.record("a")?.automatic == true, "restored automatic not available")
        }
        try await test("reset/delete before disk load leaves tombstone; newer state wins") {
            let account = WorkBuddyCheckInEngine.Account(id: "a", region: .china, identity: "new", enabled: true, authenticated: true)
            let engine = WorkBuddyCheckInEngine(account: { _ in account }, transport: { _, _ in throw CancellationError() })
            let old = WorkBuddyCheckInEngine.Record(identity: "old", automatic: true)
            engine.reset("a"); engine.restore(["a": old])
            try expect(engine.records["a"] == nil, "deleted identity revived by restore")
            engine.setAutomatic(false, id: "a"); engine.restore(["a": old])
            try expect(engine.record("a")?.identity == "new" && engine.record("a")?.automatic == false, "new state overwritten")
        }
        try await test("resolved replacement cannot inherit opt-in or previous day") {
            let account = WorkBuddyCheckInEngine.Account(id: "a", region: .china, identity: "other", enabled: true, authenticated: true)
            let engine = WorkBuddyCheckInEngine(account: { _ in account }, transport: { _, _ in throw CancellationError() })
            engine.restore(["a": .init(identity: "old", automatic: true)])
            engine.reconcile(["a"])
            try expect(engine.record("a") == nil && engine.records["a"] == nil, "replacement inherited automatic")
        }
        try await test("legacy Codable record without credits field remains readable") {
            let bytes = Data(#"{"a":{"identity":"uid","automatic":true,"balance":21.5,"trialClaimed":false}}"#.utf8)
            let records = try JSONDecoder().decode([String: WorkBuddyCheckInEngine.Record].self, from: bytes)
            try expect(records["a"]?.credits == nil && records["a"]?.automatic == true && records["a"]?.balance == 21.5, "legacy cache lost")
        }
        func row(_ kind: String, _ total: Any = "10", _ used: Any = "2", _ remaining: Any = "8") -> [String: Any] {
            ["Kind": kind, "CycleTotalCapacity": total, "CycleUsedCapacity": used, "CycleRemainCapacity": remaining]
        }
        try await test("official 4 categories numeric strings aggregate without mixing plan bonus into extra") {
            let summary = WorkBuddyCreditSummary.parse(["TotalCredits": "250.5", "CreditGroups": [
                row("plan_base", "100", "10", "90"), row("plan_bonus", "20", "5", "15"),
                row("addon", "60", "11", "49"), row("benefit", "40", "4", "36")
            ]])
            try expect(summary.remainingCredits == 250.5 && summary.plan?.total == 120 && summary.plan?.used == 15,
                       "plan/total mapping")
            try expect(summary.extra?.total == 100 && summary.extra?.used == 15 && summary.extra?.remaining == 85,
                       "extra includes plan bonus or wrong group")
        }
        try await test("missing used never derives total minus remaining") {
            var missing = row("addon", 50, 12, 38); missing["CycleUsedCapacity"] = nil
            let summary = WorkBuddyCreditSummary.parse(["CreditGroups": [missing, row("benefit")]])
            try expect(summary.addon?.used == nil && summary.extra?.used == nil && summary.extra?.total == 60, "missing used fabricated")
        }
        try await test("one incomplete member poisons only corresponding aggregated metric") {
            var missing = row("plan_base"); missing["CycleTotalCapacity"] = nil
            let summary = WorkBuddyCreditSummary.parse(["CreditGroups": [row("plan_base"), missing, row("plan_bonus")]])
            try expect(summary.planBase?.total == nil && summary.plan?.total == nil && summary.plan?.used == 6,
                       "partial member counted as zero")
        }
        try await test("unknown/absent kinds stay unknown; Packages do not invent CreditGroups") {
            let summary = WorkBuddyCreditSummary.parse(["CreditGroups": [row("future_kind"), row("plan_base")],
                                                        "Packages": [row("addon")]])
            try expect(summary.planBonus == nil && summary.extra == nil && summary.plan == nil && summary.remainingCredits == nil,
                       "missing groups converted to zero/fallback packages guessed")
        }
        try await test("boolean negative nonfinite null malformed metrics rejected; real zero retained") {
            let invalid: [Any] = [true, -1, "-2", "NaN", "Infinity", Double.infinity, NSNull(), "not-a-number"]
            for value in invalid {
                let summary = WorkBuddyCreditSummary.parse(["TotalCredits": value, "CreditGroups": [row("addon", value, value, value)]])
                try expect(summary.remainingCredits == nil && summary.addon?.total == nil && summary.addon?.used == nil,
                           "invalid metric accepted")
            }
            try expect(WorkBuddyCreditSummary.number(0) == 0 && WorkBuddyCreditSummary.number("0") == 0,
                       "server-confirmed zero lost")
        }
        try await test("aggregation overflow is unknown, not infinity") {
            let summary = WorkBuddyCreditSummary.parse(["CreditGroups": [row("addon", Double.greatestFiniteMagnitude),
                                                                         row("addon", Double.greatestFiniteMagnitude)]])
            try expect(summary.addon?.total == nil, "infinite sum leaked")
        }
        try await test("optional metrics survive Codable roundtrip") {
            let summary = WorkBuddyCreditSummary.parse(["TotalCredits": 23, "CreditGroups": [row("benefit")]])
            let bytes = try JSONEncoder().encode(summary)
            let restored = try JSONDecoder().decode(WorkBuddyCreditSummary.self, from: bytes)
            try expect(restored == summary && restored.plan == nil, "summary roundtrip")
        }
        print("PASS \(passed) cache/credits runtime fixtures")
    }
}
