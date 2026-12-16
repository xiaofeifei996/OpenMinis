@main struct QuickTestStreamingRegression {
    @MainActor static func main() async throws {
        // Deterministic monotonic clock: no sleeps or real provider requests.
        let metadata = LLMUsage()
        let provider = FixtureProvider(makeStream([
            .started, .usage(metadata), .text(""), .text(" \n"),
            .text("Hello"), .text(" "), .text("Minis"),
            .finished(stopReason: nil), .text("ignored after finish"), .usage(metadata)]))
        var samples: [QuickTestTextStream.Progress] = []
        var ticks = [103.25, 108.75]
        let result = try await QuickTestTextStream.perform(
            start: 100, now: { ticks.removeFirst() }, makeProvider: { provider },
            onProgress: { samples.append($0) })
        Assert.check(result.firstTextLatency == 3.25, "first visible text, not started/usage/whitespace")
        Assert.check(result.elapsed == 8.75, "total uses same start but stream completion")
        Assert.check(samples.first?.firstTextLatency == nil, "leading whitespace retains missing TTFT")
        Assert.check(samples.count == 4, "only nonempty pre-finish text updates preview")
        Assert.check(result.text == " \nHello Minis", "spaces and newlines preserved between deltas")
        Assert.check(samples.dropFirst().allSatisfy { $0.firstTextLatency == 3.25 }, "TTFT set exactly once")
        Assert.check(result.sawFinished, "nil stop reason still means finished")
        Assert.check(provider.sendCalls == 0 && provider.streamCalls == 1, "one streaming call and no stream=false probe")
        Assert.check(provider.lastMaxTokens == 128 && provider.lastPrompt.contains("one short"), "original short prompt and token budget")
        Assert.check(ticks.isEmpty, "clock sampled only for first text and total")

        let emptyStreams: [[LLMStreamChunk]] = [
            [.finished(stopReason: "stop")],
            [.usage(metadata), .text(" \n\t"), .finished(stopReason: nil)],
            [.finished(stopReason: nil), .finished(stopReason: "stop")]
        ]
        for chunks in emptyStreams {
            let p = FixtureProvider(makeStream(chunks))
            let r = try await QuickTestTextStream.perform(start: 7, now: { 9 }, makeProvider: { p })
            Assert.check(r.firstTextLatency == nil, "completed empty/whitespace reply has no fake TTFT")
            Assert.check(r.elapsed == 2 && r.sawFinished, "empty/double-finish stream ends normally")
        }
        let incompleteStreams: [[LLMStreamChunk]] = [[], [.usage(metadata)], [.text("partial")], [.text(" ")]]
        for chunks in incompleteStreams {
            let p = FixtureProvider(makeStream(chunks))
            var partial = ""
            do {
                _ = try await QuickTestTextStream.perform(start: 0, now: { 1 }, makeProvider: { p }, onProgress: { partial = $0.text })
                fatalError("unmarked EOF passed")
            } catch QuickTestTextStream.Failure.incomplete {
                Assert.check(p.streamCalls == 1, "unmarked EOF fails without replay")
                if !chunks.isEmpty { Assert.check(partial == "partial" || partial == " " || partial.isEmpty, "EOF retains any partial preview") }
            }
        }
        let failedStreams: [[LLMStreamChunk]] = [[], [.text("partial")], [.text("partial"), .finished(stopReason: nil)]]
        for chunks in failedStreams {
            let p = FixtureProvider(makeStream(chunks, error: FixtureError.expected))
            var partial = ""
            do {
                _ = try await QuickTestTextStream.perform(start: 0, now: { 2 }, makeProvider: { p }, onProgress: { partial = $0.text })
                fatalError("provider error passed")
            } catch FixtureError.expected {
                Assert.check(p.streamCalls == 1 && p.sendCalls == 0, "stream errors propagate without retry")
                Assert.check(partial == (chunks.isEmpty ? "" : "partial"), "stream errors retain pre-error text")
            }
        }
        var factoryCalls = 0
        do {
            _ = try await QuickTestTextStream.perform(start: 0, makeProvider: {
                factoryCalls += 1
                throw FixtureError.expected
            })
            fatalError("factory failure passed")
        } catch FixtureError.expected { Assert.check(factoryCalls == 1, "factory failure is not retried") }
        let openFailure = FixtureProvider(makeStream([]))
        openFailure.onOpen = { throw FixtureError.expected }
        do {
            _ = try await QuickTestTextStream.perform(start: 0, makeProvider: { openFailure })
            fatalError("open failure passed")
        } catch FixtureError.expected { Assert.check(openFailure.streamCalls == 1, "stream setup failure propagates") }

        // Drive a pending continuation to prove text is visible BEFORE EOF.
        let flag = TerminationFlag()
        let (stream, c) = pendingStream(flag)
        let live = FixtureProvider(stream)
        var preview = ""
        let task = Task { @MainActor in
            try await QuickTestTextStream.perform(start: 0, now: { 1 }, makeProvider: { live }, onProgress: { preview = $0.text })
        }
        await Assert.wait("live stream opened", until: { live.streamCalls == 1 })
        c.yield(.text("live"))
        await Assert.wait("preview published before completion", until: { preview == "live" })
        c.yield(.finished(stopReason: nil))
        c.yield(.usage(metadata))
        c.finish()
        let liveResult = try await task.value
        Assert.check(liveResult.text == "live" && flag.count == 1, "normal drain releases stream")

        // Cancellation while waiting for content must unwind as cancellation,
        // even when AsyncThrowingStream reports cancellation as ordinary EOF.
        let cancelFlag = TerminationFlag()
        let (cancelStream, cancelC) = pendingStream(cancelFlag)
        let cancelP = FixtureProvider(cancelStream)
        let cancelTask = Task { @MainActor in
            try await QuickTestTextStream.perform(start: 0, makeProvider: { cancelP })
        }
        await Assert.wait("cancellable stream opened", until: { cancelP.streamCalls == 1 })
        cancelTask.cancel()
        do { _ = try await cancelTask.value; fatalError("cancelled stream passed") }
        catch is CancellationError { Assert.check(cancelFlag.count == 1, "consumer cancellation terminates provider stream") }
        cancelC.finish()

        // Cancellation before/during provider setup must not open a request.
        var setupEntered = false
        var setupContinuation: CheckedContinuation<Void, Never>?
        let setupP = FixtureProvider(makeStream([.finished(stopReason: nil)]))
        let setupTask = Task { @MainActor in
            try await QuickTestTextStream.perform(start: 0, makeProvider: {
                setupEntered = true
                await withCheckedContinuation { setupContinuation = $0 }
                return setupP
            })
        }
        await Assert.wait("provider setup entered", until: { setupEntered })
        setupTask.cancel()
        setupContinuation?.resume()
        do { _ = try await setupTask.value; fatalError("cancelled setup passed") }
        catch is CancellationError { Assert.check(setupP.streamCalls == 0, "cancelled setup never opens stream") }

        try await testSessionLifecycle()
        print("RUNTIME QUICKTEST: \(Assert.count) assertions passed")
    }

    @MainActor static func testSessionLifecycle() async throws {
        let flagA = TerminationFlag()
        let (streamA, cA) = pendingStream(flagA)
        let a = FixtureProvider(streamA)
        FixtureEnvironment.makeProvider = { a }
        let session = TestSession()
        session.runAll()
        Assert.check(session.isRunning && session.runs[0].state == .running, "session starts with toolbar disabled")
        await Assert.wait("session first stream opened", until: { a.streamCalls == 1 })
        cA.yield(.text("old text"))
        await Assert.wait("session publishes live text", until: { session.runs[0].streamingText == "old text" })
        Assert.check(session.runs[0].state == .running && session.isRunning, "first text does not mark test complete")
        Assert.check(session.runs[0].firstTextLatency != nil, "session publishes measured TTFT")

        let flagB = TerminationFlag()
        let (streamB, cB) = pendingStream(flagB)
        let b = FixtureProvider(streamB)
        FixtureEnvironment.makeProvider = { b }
        session.runAll()
        Assert.check(session.runs[0].streamingText.isEmpty && session.runs[0].firstTextLatency == nil && session.runs[0].elapsed == 0, "rerun resets both timings and text")
        await Assert.wait("rerun opens only new stream", until: { b.streamCalls == 1 })
        cA.yield(.text("late old text"))
        cA.finish(throwing: FixtureError.expected)
        cB.yield(.text("new text"))
        await Assert.wait("new stream text wins", until: { session.runs[0].streamingText == "new text" })
        Assert.check(session.isRunning && session.runs[0].state == .running, "old cleanup cannot clear new active task")
        cB.yield(.finished(stopReason: nil))
        cB.finish()
        await Assert.wait("last completed run enables toolbar", until: { !session.isRunning })
        Assert.check(session.runs[0].state == .text("new text"), "old failure cannot overwrite rerun success")
        Assert.check(flagA.count == 1 && flagB.count == 1, "rerun cancels old stream and releases both")

        let closeFlag = TerminationFlag()
        let (closeStream, closeC) = pendingStream(closeFlag)
        let closeP = FixtureProvider(closeStream)
        FixtureEnvironment.makeProvider = { closeP }
        session.runAll()
        await Assert.wait("dismiss fixture opened", until: { closeP.streamCalls == 1 })
        closeC.yield(.text("before close"))
        await Assert.wait("dismiss fixture preview ready", until: { session.runs[0].streamingText == "before close" })
        session.cancelAll()
        let frozen = session.runs[0].elapsed
        Assert.check(!session.isRunning && session.runs[0].state == .cancelled, "dismissal clears busy state immediately")
        closeC.yield(.text("after close"))
        closeC.yield(.finished(stopReason: nil))
        closeC.finish()
        await Assert.wait("dismissal terminates provider", until: { closeFlag.count == 1 })
        for _ in 0..<20 { await Task.yield() }
        Assert.check(session.runs[0].streamingText == "before close" && session.runs[0].state == .cancelled, "no late text or success after close")
        Assert.check(session.runs[0].elapsed == frozen, "cancelled total freezes once")

        // A factory that ignores cancellation may still return later. Its old
        // completion/progress must not corrupt a new generation.
        var oldFactoryEntered = false
        var oldFactoryContinuation: CheckedContinuation<Void, Never>?
        let lateP = FixtureProvider(makeStream([.text("late"), .finished(stopReason: nil)]))
        FixtureEnvironment.makeProvider = {
            oldFactoryEntered = true
            await withCheckedContinuation { oldFactoryContinuation = $0 }
            return lateP
        }
        session.runAll()
        await Assert.wait("old factory suspended", until: { oldFactoryEntered })
        let freshP = FixtureProvider(makeStream([.text("fresh"), .finished(stopReason: nil)]))
        FixtureEnvironment.makeProvider = { freshP }
        session.runAll()
        oldFactoryContinuation?.resume()
        await Assert.wait("fresh run finishes after stale factory", until: { !session.isRunning })
        Assert.check(lateP.streamCalls == 0 && session.runs[0].state == .text("fresh"), "late cancelled factory cannot open or overwrite")

        // All modalities still run concurrently; the published toolbar state
        // remains busy until the final (non-text) run finishes.
        var otherContinuation: CheckedContinuation<TestRun.State, Never>?
        var otherEntered = false
        FixtureEnvironment.otherTest = {
            otherEntered = true
            return await withCheckedContinuation { otherContinuation = $0 }
        }
        let mixed = TestSession(kinds: [.text, .imageGen])
        FixtureEnvironment.makeProvider = { FixtureProvider(makeStream([.text("mixed"), .finished(stopReason: nil)])) }
        mixed.runAll()
        await Assert.wait("text ends while other modality pending", until: { mixed.runs[0].state == .text("mixed") && otherEntered })
        Assert.check(mixed.isRunning && mixed.runs[1].state == .running, "toolbar stays disabled for remaining modality")
        otherContinuation?.resume(returning: .image(Data([2])))
        await Assert.wait("all modality tasks completed", until: { !mixed.isRunning })
        Assert.check(mixed.runs[1].state == .image(Data([2])), "non-text result path still completes")

        FixtureEnvironment.makeProvider = { FixtureProvider(makeStream([.finished(stopReason: nil)])) }
        session.runAll()
        await Assert.wait("completed empty reply finalizes", until: { !session.isRunning })
        Assert.check(session.runs[0].state == .text("(empty reply)") && session.runs[0].firstTextLatency == nil, "complete empty reply retains legacy placeholder")
        FixtureEnvironment.makeProvider = { FixtureProvider(makeStream([.text("partial"), .finished(stopReason: nil)], error: FixtureError.expected)) }
        session.runAll()
        await Assert.wait("partial error finalizes", until: { !session.isRunning })
        if case .failure = session.runs[0].state {} else { fatalError("error became success") }
        Assert.check(session.runs[0].streamingText == "partial" && session.runs[0].firstTextLatency != nil, "partial failure retains text and TTFT")
        let debugP = FixtureProvider(makeStream([.text("debug"), .finished(stopReason: nil)]))
        FixtureEnvironment.makeProvider = { debugP }
        let debugState = try await TestSession.performTestStatic(.text, entry: ModelEntry())
        Assert.check(debugState == .text("debug") && debugP.sendCalls == 0 && debugP.streamCalls == 1, "debug endpoint shares streaming text implementation")
        let sid = TestSession.quickTestSessionId()
        Assert.check(UUID(uuidString: sid) != nil && sid != TestSession.quickTestSessionId(), "quick test session IDs remain fresh UUIDs")
    }
}
