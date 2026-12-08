import Foundation
import Testing
@testable import ConfluxCore

@Suite struct SchedulerTests {
    let any = ModelChoice(model: nil, preference: nil)

    @Test func completesAndNamesTheModel() async {
        let host = FakeHost(id: "h")
        let scheduler = await Scheduler.with([host])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard case .completed(let reply, let model) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reply.status == 200)
        #expect(model.id == "model-a")
        let snapshot = await scheduler.snapshot()
        #expect(snapshot.completed == 1)
        #expect(snapshot.hosts.first?.typicalSeconds != nil)
    }

    @Test func neverExceedsSlots() async {
        let host = FakeHost(id: "h", slots: 2, behavior: FakeHost.reply(after: 0.1))
        let scheduler = await Scheduler.with([host])
        let deadline = Date().addingTimeInterval(10)
        let outcomes = await withTaskGroup(of: Outcome.self) { group in
            for _ in 0..<6 { group.addTask { await scheduler.submit(Data(), choice: any, deadline: deadline, key: nil) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(outcomes.allSatisfy { if case .completed = $0 { true } else { false } })
        #expect(host.peakConcurrency == 2)
        #expect(host.callCount == 6)
        // Near zero: a freed slot goes straight to waiting work. Generous
        // enough for a loaded runner.
        #expect(await scheduler.snapshot().idleWithWorkSeconds < 0.3)
    }

    @Test func countsPerHostAndByKind() async {
        let good = FakeHost(id: "good", behavior: FakeHost.reply(after: 0.05))
        let broken = FakeHost(id: "broken") { call in
            if call == 1 { throw HostError.unavailable("connection refused") }
            if call == 2 { throw HostError.busy("taken") }
            throw HostError.failed(status: 500, message: "boom")
        }
        let scheduler = await Scheduler.with([broken, good])
        for _ in 0..<3 {
            await scheduler.refresh() // Back from "not answering".
            let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(5), key: nil)
            if case .completed = outcome {} else { Issue.record("\(outcome)") }
        }
        let snapshot = await scheduler.snapshot()
        let hosts = Dictionary(uniqueKeysWithValues: snapshot.hosts.map { ($0.id, $0) })
        #expect(hosts["broken"]?.failures == FailureCounts(unavailable: 1, failed: 1, busy: 1))
        #expect(hosts["broken"]?.failed == 2)
        #expect(hosts["broken"]?.completed == 0)
        #expect(hosts["good"]?.completed == 3)
        #expect(hosts["good"]?.perHour == 18)
        #expect(hosts["good"]?.failures.total == 0)
        #expect(snapshot.failures == FailureCounts(unavailable: 1, failed: 1, busy: 1))
        #expect(snapshot.completed == 3)
        #expect(snapshot.perHour == 18)
    }

    @Test func runningOutOfTimeIsntTheHostsFault() async {
        let host = FakeHost(id: "h") { _ in
            try await Task.sleep(for: .seconds(1.6))
            throw HostError.unavailable("timed out")
        }
        let scheduler = await Scheduler.with([host])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(2), key: nil)
        if case .unavailable = outcome {} else { Issue.record("\(outcome)") }
        let snapshot = await scheduler.snapshot()
        #expect(snapshot.failures == FailureCounts(deadline: 1))
        #expect(snapshot.hosts.first?.failures == FailureCounts(deadline: 1))
        #expect(snapshot.failed == 0)
    }

    /// A host that answers busy as the deadline nears, as a peer on a slow
    /// link can, had no slot: nothing ran, so it's busy, not out of time.
    @Test func busyNearTheDeadlineIsStillBusy() async {
        // Seconds ahead: the scheduler keeps a second's margin, and sends
        // nothing to a host once that's all that's left. A loaded runner
        // can take more than a second to get the request there, which then
        // ends as out of time without reaching the host.
        let deadline = Date().addingTimeInterval(5)
        // Answers in the last half second before the deadline, timed from
        // the deadline rather than from when the request reached it: on a
        // loaded runner it can reach it late, and a fixed sleep then
        // answers after the deadline.
        let host = FakeHost(id: "h") { _ in
            try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow - 0.45)))
            throw HostError.busy("no free slot")
        }
        let scheduler = await Scheduler.with([host])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: deadline, key: nil)
        if case .busy = outcome {} else { Issue.record("\(outcome)") }
        let snapshot = await scheduler.snapshot()
        #expect(snapshot.failures == FailureCounts(busy: 1))
        #expect(snapshot.hosts.first?.failures == FailureCounts(busy: 1))
        #expect(snapshot.busy == 1)
        #expect(snapshot.failed == 0)
    }

    /// A host on another device reports its own free time. The part spent
    /// while work for it waited here is idle with work.
    @Test func countsAReportedFreeTimeWhileWorkWaits() async throws {
        let host = FakeHost(id: "peer", behavior: FakeHost.reply(after: 3))
        host.report(freeSeconds: 10, at: Date())
        let scheduler = await Scheduler.with([host])
        let running = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        // Busy CI runners start tasks late: wait for each step to happen
        // rather than for a fixed time.
        while await scheduler.snapshot().hosts.first?.active == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let waiting = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        while await scheduler.snapshot().queued == 0 { try await Task.sleep(for: .milliseconds(10)) }
        // A report taken while work waits starts the span. Nothing was free
        // before it.
        host.report(freeSeconds: 10, at: Date())
        await scheduler.refresh()
        try await Task.sleep(for: .milliseconds(500))
        // Since then, the host says it had a free slot for a quarter of a
        // second, all of it while work waited here.
        host.report(freeSeconds: 10.25, at: Date())
        await scheduler.refresh()
        let idle = try #require(await scheduler.snapshot().hosts.first?.idleWithWorkSeconds)
        #expect(idle > 0.2 && idle <= 0.25, "idle with work \(idle) s")
        _ = await (running.value, waiting.value)

        // Free time with nothing waiting isn't idle with work.
        host.report(freeSeconds: 12, at: Date())
        await scheduler.refresh()
        let before = try #require(await scheduler.snapshot().hosts.first?.idleWithWorkSeconds)
        try await Task.sleep(for: .milliseconds(300))
        host.report(freeSeconds: 12.3, at: Date())
        await scheduler.refresh()
        let snapshot = await scheduler.snapshot()
        #expect(snapshot.hosts.first?.idleWithWorkSeconds == before)
        #expect(snapshot.idleWithWorkSeconds == before)
    }

    @Test func answersBusyBeforeTheDeadline() async {
        // The scheduler answers `margin` before the deadline: two seconds in.
        // A wide margin leaves room for a slow runner to wake late and still
        // be in time.
        var config = SchedulerConfig()
        config.margin = 4
        let gate = Gate()
        let host = FakeHost(id: "h", behavior: gate.reply())
        let scheduler = await Scheduler.with([host], config: config)
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        // Busy CI runners can start the first late: wait until it holds the slot.
        while await scheduler.snapshot().hosts.first?.active == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        let start = Date()
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(6), key: nil)
        let elapsed = Date().timeIntervalSince(start)
        await gate.release()
        _ = await first.value
        guard case .busy(let retryAfter) = outcome else { Issue.record("\(outcome)"); return }
        #expect(retryAfter >= 1)
        #expect(elapsed < 6, "answered in \(elapsed) s, past the deadline")
    }

    @Test func requestsWithoutADeadlineWaitTheDefault() async {
        var config = SchedulerConfig()
        config.defaultQueueWait = 0.3
        // The slot frees long after the default wait, so the two can't be
        // mistaken for each other on a slow runner.
        let host = FakeHost(id: "h", behavior: FakeHost.reply(after: 4))
        let scheduler = await Scheduler.with([host], config: config)
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        // Busy CI runners can start the first late: wait until it holds the slot.
        while await scheduler.snapshot().hosts.first?.active == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        let start = Date()
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard case .busy(let retryAfter) = outcome else { Issue.record("\(outcome)"); return }
        #expect((1...4).contains(retryAfter))
        // The default wait, not the slot's 4 s.
        #expect(Date().timeIntervalSince(start) < 3)
        _ = await first.value
    }

    @Test func waitingRequestsGetTheNextFreeSlot() async {
        let host = FakeHost(id: "h", behavior: FakeHost.reply(after: 0.2))
        let scheduler = await Scheduler.with([host])
        // Far longer than the two take, so a slow runner doesn't run out.
        let deadline = Date().addingTimeInterval(30)
        async let a = scheduler.submit(Data(), choice: any, deadline: deadline, key: nil)
        async let b = scheduler.submit(Data(), choice: any, deadline: deadline, key: nil)
        let outcomes = await [a, b]
        #expect(outcomes.allSatisfy { if case .completed = $0 { true } else { false } })
        #expect(host.peakConcurrency == 1)
    }

    @Test func ofTheFreeHostsTheQuickestTakesTheRequest() async {
        // The slower host joined first, so it would win a tie.
        let slow = FakeHost(id: "slow")
        let quick = FakeHost(id: "quick")
        let scheduler = await Scheduler.with([slow, quick])
        await scheduler.setTypical(12, for: "slow")
        await scheduler.setTypical(11, for: "quick")
        for _ in 0..<3 {
            let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
            if case .completed = outcome {} else { Issue.record("\(outcome)") }
            await scheduler.setTypical(11, for: "quick") // Not what the fake measured.
        }
        #expect(quick.callCount == 3)
        #expect(slow.callCount == 0)
    }

    @Test func aHostNotYetMeasuredGetsARequest() async {
        let measured = FakeHost(id: "measured")
        let new = FakeHost(id: "new")
        let scheduler = await Scheduler.with([measured, new])
        await scheduler.setTypical(1, for: "measured")
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        if case .completed = outcome {} else { Issue.record("\(outcome)") }
        #expect(new.callCount == 1)
        #expect(measured.callCount == 0)
    }

    @Test func doesNotSendWhatCannotFinishInTime() async {
        let host = FakeHost(id: "h", behavior: FakeHost.reply(after: 0.6))
        let scheduler = await Scheduler.with([host])
        _ = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) // learns ~0.6 s
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(1.2), key: nil)
        if case .busy = outcome {} else { Issue.record("\(outcome)") }
        #expect(host.callCount == 1)
    }

    @Test func failsOverToAnotherHost() async {
        let broken = FakeHost(id: "broken") { _ in throw HostError.unavailable("connection refused") }
        let good = FakeHost(id: "good")
        let scheduler = await Scheduler.with([broken, good])
        await scheduler.setIntent(.paused, for: "good")
        await scheduler.setIntent(.serving, for: "good")
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(5), key: nil)
        if case .completed = outcome {} else { Issue.record("\(outcome)") }
        #expect(await scheduler.snapshot().failed <= 1)
    }

    /// The only host fails it twice: once, and again on its second try.
    @Test func aFailedOnlyHostMeans503() async {
        let broken = FakeHost(id: "broken") { _ in throw HostError.failed(status: 500, message: "boom") }
        let scheduler = await Scheduler.with([broken])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard case .unavailable(let retryAfter, let message) = outcome else { Issue.record("\(outcome)"); return }
        #expect(retryAfter == 5)
        #expect(message.contains("500"))
        #expect(broken.callCount == 2)
        #expect(await scheduler.snapshot().hosts.first?.failures.failed == 2)
    }

    /// A runtime error now and then, like Apple's model on some Macs: with
    /// no other host, the one that failed it tries once more, and the
    /// client gets the answer. The failure still counts against the host.
    @Test func aFailedOnlyHostTriesOnceMore() async {
        let flaky = FakeHost(id: "flaky") { call in
            if call == 1 { throw HostError.failed(status: 500, message: "request aborted") }
            return HostReply(status: 200, body: FakeHost.okBody)
        }
        let scheduler = await Scheduler.with([flaky])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        if case .completed = outcome {} else { Issue.record("\(outcome)") }
        #expect(flaky.callCount == 2)
        let host = await scheduler.snapshot().hosts.first
        #expect(host?.failures.failed == 1)
        #expect(host?.completed == 1)
    }

    /// A host that didn't answer isn't tried again: it's not answering.
    @Test func anUnansweringOnlyHostIsNotRetried() async {
        let broken = FakeHost(id: "broken") { _ in throw HostError.unavailable("connection refused") }
        let scheduler = await Scheduler.with([broken])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        if case .unavailable = outcome {} else { Issue.record("\(outcome)") }
        #expect(broken.callCount == 1)
    }

    /// With another host free, a runtime error goes there, not back to the
    /// host that failed it.
    @Test func aFailedRequestGoesToAFreeHostFirst() async {
        let broken = FakeHost(id: "broken") { _ in throw HostError.failed(status: 500, message: "boom") }
        let good = FakeHost(id: "good")
        let scheduler = await Scheduler.with([broken, good])
        await scheduler.setTypical(0.01, for: "broken")
        await scheduler.setTypical(1, for: "good")
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        if case .completed = outcome {} else { Issue.record("\(outcome)") }
        #expect(broken.callCount == 1)
        #expect(good.callCount == 1)
    }

    @Test func runtimeRefusalsPassThrough() async {
        let host = FakeHost(id: "h", behavior: FakeHost.reply(after: 0, status: 400, body: Data("{}".utf8)))
        let scheduler = await Scheduler.with([host])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard case .rejected(let reply, let model) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reply == HostReply(status: 400, body: Data("{}".utf8)))
        #expect(model.id == "model-a")
    }

    @Test func sameKeyRunsOnce() async {
        let host = FakeHost(id: "h", slots: 4, behavior: FakeHost.reply(after: 0.2))
        let scheduler = await Scheduler.with([host])
        async let a = scheduler.submit(Data(), choice: any, deadline: nil, key: "k")
        async let b = scheduler.submit(Data(), choice: any, deadline: nil, key: "k")
        let (first, second) = await (a, b)
        #expect(first == second)
        let third = await scheduler.submit(Data(), choice: any, deadline: nil, key: "k")
        #expect(third == first)
        #expect(host.callCount == 1)
    }

    @Test func failuresAreNotRemembered() async {
        let host = FakeHost(id: "h") { call in
            if call <= 2 { throw HostError.failed(status: 500, message: "twice") }
            return HostReply(status: 200, body: FakeHost.okBody)
        }
        let scheduler = await Scheduler.with([host])
        let first = await scheduler.submit(Data(), choice: any, deadline: nil, key: "k")
        if case .unavailable = first {} else { Issue.record("\(first)") }
        let second = await scheduler.submit(Data(), choice: any, deadline: nil, key: "k")
        if case .completed = second {} else { Issue.record("\(second)") }
    }

    @Test func unknownModels() async {
        let host = FakeHost(id: "h")
        let scheduler = await Scheduler.with([host])
        let outcome = await scheduler.submit(Data(), choice: ModelChoice(model: "other", preference: nil),
                                             deadline: nil, key: nil)
        guard case .unknownModel(let message) = outcome else { Issue.record("\(outcome)"); return }
        #expect(message.contains("other"))
    }

    @Test func aKnownModelWithNoHostUpIs503() async {
        let host = FakeHost(id: "h")
        let scheduler = await Scheduler.with([host])
        await scheduler.remove(hostID: "h")
        let outcome = await scheduler.submit(Data(), choice: ModelChoice(model: "model-a", preference: nil),
                                             deadline: nil, key: nil)
        if case .unavailable(30, _) = outcome {} else { Issue.record("\(outcome)") }
    }

    @Test func startingHostsAskForAShortRetry() async {
        let host = FakeHost(id: "h", availability: .starting("loading the model"))
        let scheduler = await Scheduler.with([host])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        #expect(outcome == .unavailable(retryAfter: 5, message: "loading the model"))
        #expect(await scheduler.snapshot().hosts.first?.state == .starting("loading the model"))
    }

    @Test func pausedAndLimitedHostsTakeNothing() async {
        let host = FakeHost(id: "h")
        let scheduler = await Scheduler.with([host])
        await scheduler.setIntent(.paused, for: "h")
        #expect(await scheduler.snapshot().hosts.first?.state == .paused("paused by its owner"))
        let paused = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        if case .unavailable(30, _) = paused {} else { Issue.record("\(paused)") }

        await scheduler.setIntent(.serving, for: "h")
        await scheduler.setLimit(0, reason: "too hot", for: "h")
        #expect(await scheduler.snapshot().hosts.first?.state == .paused("too hot"))
        await scheduler.setLimit(nil, reason: nil, for: "h")
        #expect(await scheduler.snapshot().hosts.first?.state == .ready)
        #expect(host.callCount == 0)
    }

    /// A host's slots can change while it serves: one added takes work
    /// that waits, once the host says so.
    @Test func slotsAddedWhileServingTakeWaitingWork() async {
        let gate = Gate()
        let host = FakeHost(id: "h", slots: 1, behavior: gate.reply())
        let scheduler = await Scheduler.with([host])
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { await scheduler.snapshot().hosts.first?.active == 1 })
        let second = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { await scheduler.snapshot().queued == 1 })

        host.resize(2)
        await scheduler.refresh(hostID: "h")
        #expect(await eventually { host.callCount == 2 })
        #expect(await scheduler.snapshot().queued == 0)
        await gate.release()
        for task in [first, second] {
            if case .completed = await task.value {} else { Issue.record("both should complete") }
        }
    }

    /// Fewer slots than requests running: the running ones finish, and
    /// nothing new starts until a slot frees.
    @Test func slotsRemovedWhileServingLetRunningWorkFinish() async {
        let gate = Gate()
        let host = FakeHost(id: "h", slots: 2, behavior: gate.reply())
        let scheduler = await Scheduler.with([host])
        let running = (0..<2).map { _ in Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) } }
        #expect(await eventually { await scheduler.snapshot().hosts.first?.active == 2 })

        host.resize(1)
        await scheduler.refresh(hostID: "h")
        let snapshot = await scheduler.snapshot().hosts.first
        #expect(snapshot?.slots == 1 && snapshot?.active == 2 && snapshot?.state == .busy)
        let waiting = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { await scheduler.snapshot().queued == 1 })
        #expect(host.callCount == 2)
        await gate.release()
        for task in running + [waiting] {
            if case .completed = await task.value {} else { Issue.record("each should complete") }
        }
        #expect(host.callCount == 3)
    }

    /// A request whose slot was taken away goes to another host, and
    /// doesn't count against the one that took it.
    @Test func aRequestWhoseSlotWasTakenAwayGoesElsewhere() async {
        let mac = FakeHost(id: "mac") { _ in throw HostError.busy("its slot was taken away while it ran") }
        let peer = FakeHost(id: "peer")
        let scheduler = await Scheduler.with([mac, peer])
        guard case .completed = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) else {
            Issue.record("the peer should answer")
            return
        }
        #expect(mac.callCount == 1 && peer.callCount == 1)
        #expect(await scheduler.snapshot().hosts.first { $0.id == "mac" }?.failed == 0)
    }

    @Test func drainingFinishesWhatsRunning() async {
        let host = FakeHost(id: "h", behavior: FakeHost.reply(after: 0.3))
        let scheduler = await Scheduler.with([host])
        let running = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        while await scheduler.snapshot().hosts.first?.active == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        await scheduler.setIntent(.draining, for: "h")
        #expect(await scheduler.snapshot().hosts.first?.state == .draining)
        if case .completed = await running.value {} else { Issue.record("the running request should finish") }
        #expect(await scheduler.snapshot().hosts.first?.state == .paused("drained"))
    }

    /// A draining gateway finishes what clients sent it, on any host, and
    /// turns new requests away until it's opened again.
    @Test func aDrainingGatewayFinishesWhatItHasAndTakesNothingNew() async {
        let host = FakeHost(id: "peer", behavior: FakeHost.reply(after: 0.3))
        let scheduler = await Scheduler.with([host])
        let running = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        while await scheduler.snapshot().hosts.first?.active == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(await scheduler.snapshot().clientRequests == 1)
        await scheduler.setDraining(true)
        let turnedAway = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        #expect(turnedAway == .draining(retryAfter: Scheduler.drainingRetryAfter))
        if case .completed = await running.value {} else { Issue.record("the running request should finish") }
        var snapshot = await scheduler.snapshot()
        #expect(snapshot.draining && snapshot.clientRequests == 0)
        #expect(snapshot.unavailable == 1)
        // The host itself was never drained.
        #expect(snapshot.hosts.first?.state == .ready)
        #expect(host.callCount == 1)

        await scheduler.setDraining(false)
        if case .completed = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) {} else {
            Issue.record("an open gateway should take it")
        }
        snapshot = await scheduler.snapshot()
        #expect(!snapshot.draining)
    }

    /// A client retrying with the key of a request the gateway already has
    /// gets that request's answer, draining or not.
    @Test func aDrainingGatewayStillAnswersKeysItHas() async {
        let host = FakeHost(id: "h", behavior: FakeHost.reply(after: 0.3))
        let scheduler = await Scheduler.with([host])
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: "k") }
        while await scheduler.snapshot().hosts.first?.active == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        await scheduler.setDraining(true)
        let retry = await scheduler.submit(Data(), choice: any, deadline: nil, key: "k")
        if case .completed = retry {} else { Issue.record("\(retry)") }
        if case .completed = await first.value {} else { Issue.record("the first should finish") }
        if case .completed = await scheduler.submit(Data(), choice: any, deadline: nil, key: "k") {} else {
            Issue.record("an answered key should be answered again")
        }
        #expect(host.callCount == 1)
        #expect(await scheduler.submit(Data(), choice: any, deadline: nil, key: "other")
                    == .draining(retryAfter: Scheduler.drainingRetryAfter))
    }

    /// Draining the gateway leaves this device's hosts serving other
    /// devices' gateways.
    @Test func aDrainingGatewayLeavesItsHostsToPeers() async {
        let host = FakeHost(id: "local")
        let scheduler = await Scheduler.with([host])
        await scheduler.setDraining(true)
        if case .completed = await scheduler.run(Data(), onHost: "local", deadline: nil) {} else {
            Issue.record("a peer's request should run")
        }
    }

    @Test func preferenceListTakesTheFirstFreeModel() async {
        let a = FakeHost(id: "a", model: "model-a", behavior: FakeHost.reply(after: 0.5))
        let b = FakeHost(id: "b", model: "model-b")
        let scheduler = await Scheduler.with([a, b])
        let choice = ModelChoice(model: nil, preference: "model-a, model-b")
        let first = await scheduler.submit(Data(), choice: ModelChoice(model: "model-a", preference: nil),
                                           deadline: nil, key: nil)
        if case .completed(_, let model) = first { #expect(model.id == "model-a") }
        let busyA = Task { await scheduler.submit(Data(), choice: ModelChoice(model: "model-a", preference: nil),
                                                  deadline: nil, key: nil) }
        while await scheduler.snapshot().hosts.first(where: { $0.id == "a" })?.active == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let outcome = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
        if case .completed(_, let model) = outcome { #expect(model.id == "model-b") } else { Issue.record("\(outcome)") }
        _ = await busyA.value
    }

    @Test func capabilityAliases() async {
        let text = FakeHost(id: "t", model: "text-model", capabilities: [.text])
        let scheduler = await Scheduler.with([text])
        let vision = await scheduler.submit(Data(), choice: ModelChoice(model: "any-vision", preference: nil),
                                            deadline: nil, key: nil)
        if case .unknownModel = vision {} else { Issue.record("\(vision)") }
        let anything = await scheduler.submit(Data(), choice: ModelChoice(model: "any", preference: nil),
                                              deadline: nil, key: nil)
        if case .completed = anything {} else { Issue.record("\(anything)") }
    }

    @Test func unfilteredAliasSkipsModelsThatFilterContent() async {
        let filtered = FakeHost(id: "f", model: "filtered", contentFilter: true)
        let scheduler = await Scheduler.with([filtered])
        let choice = ModelChoice(model: "any-vision-unfiltered", preference: nil)
        let none = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
        if case .unknownModel(let message) = none {
            #expect(message.contains("any-vision-unfiltered"))
        } else { Issue.record("\(none)") }

        await scheduler.add(FakeHost(id: "o", model: "open"))
        for _ in 0..<3 {
            let outcome = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
            if case .completed(_, let model) = outcome { #expect(model.id == "open") } else { Issue.record("\(outcome)") }
        }
        #expect(filtered.calls == 0)
    }

    @Test func anyUnfilteredTakesTextModelsAndSkipsFilteringOnes() async {
        let filtered = FakeHost(id: "f", model: "filtered", capabilities: [.text], contentFilter: true)
        let scheduler = await Scheduler.with([filtered])
        let choice = ModelChoice(model: "any-unfiltered", preference: nil)
        let none = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
        if case .unknownModel(let message) = none {
            #expect(message.contains("any-unfiltered"))
        } else { Issue.record("\(none)") }

        await scheduler.add(FakeHost(id: "t", model: "text", capabilities: [.text]))
        for _ in 0..<3 {
            let outcome = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
            if case .completed(_, let model) = outcome { #expect(model.id == "text") } else { Issue.record("\(outcome)") }
        }
        #expect(filtered.calls == 0)
    }
}

@Suite struct ModelChoiceTests {
    let model = ModelInfo(id: "m", capabilities: [.text, .vision], fingerprint: "f")

    @Test func parsing() {
        #expect(ModelChoice(model: nil, preference: nil).options == [.any])
        #expect(ModelChoice(model: "", preference: nil).options == [.any])
        #expect(ModelChoice(model: "m", preference: nil).options == [.exact("m")])
        #expect(ModelChoice(model: "m", preference: " a, any-vision ,b ").options
            == [.exact("a"), .capability(.vision), .exact("b")])
        #expect(ModelChoice(model: "any-vision-unfiltered", preference: nil).options == [.unfiltered(.vision)])
        #expect(ModelChoice(model: "any-unfiltered", preference: nil).options == [.unfiltered(nil)])
    }

    @Test func ranking() {
        #expect(ModelChoice(model: nil, preference: "x, m").rank(model) == 1)
        #expect(ModelChoice(model: nil, preference: "any-vision").rank(model) == 0)
        #expect(ModelChoice(model: "x", preference: nil).rank(model) == nil)
        let filtered = ModelInfo(id: "f", capabilities: [.text, .vision], fingerprint: "f", contentFilter: true)
        let text = ModelInfo(id: "t", capabilities: [.text], fingerprint: "t")
        #expect(ModelChoice(model: "any-vision-unfiltered", preference: nil).rank(model) == 0)
        #expect(ModelChoice(model: "any-vision-unfiltered", preference: nil).rank(filtered) == nil)
        #expect(ModelChoice(model: "any-vision-unfiltered", preference: nil).rank(text) == nil)
        #expect(ModelChoice(model: "any-vision", preference: nil).rank(filtered) == 0)
        #expect(ModelChoice(model: "any-unfiltered", preference: nil).rank(model) == 0)
        #expect(ModelChoice(model: "any-unfiltered", preference: nil).rank(text) == 0)
        #expect(ModelChoice(model: "any-unfiltered", preference: nil).rank(filtered) == nil)
    }

    @Test func contentFilterCrossesTheMesh() throws {
        let filtered = ModelInfo(id: "f", capabilities: [.vision], fingerprint: "f", contentFilter: true)
        let encoded = try HostService.encoder.encode(filtered)
        #expect(String(decoding: encoded, as: UTF8.self).contains(#""content_filter":true"#))
        #expect(try HostService.decoder.decode(ModelInfo.self, from: encoded) == filtered)
    }

    @Test func peersThatDontReportAContentFilterHaveOneOnlyForApplesModel() throws {
        func decode(_ id: String) throws -> ModelInfo {
            let json = #"{"id":"\#(id)","capabilities":["text","vision"],"fingerprint":"x"}"#
            return try HostService.decoder.decode(ModelInfo.self, from: Data(json.utf8))
        }
        #expect(try decode(AppleModelHost.alias).contentFilter)
        #expect(try !decode("gemma").contentFilter)
    }
}

@Suite struct ResourcePolicyTests {
    @Test func limits() {
        #expect(ResourcePolicy.limit(slots: 4, reading: ResourceReading()) == (4, nil))
        #expect(ResourcePolicy.limit(slots: 4, reading: ResourceReading(thermal: .critical)).slots == 0)
        #expect(ResourcePolicy.limit(slots: 4, reading: ResourceReading(memory: .critical)).slots == 0)
        #expect(ResourcePolicy.limit(slots: 4, reading: ResourceReading(thermal: .serious)).slots == 2)
        #expect(ResourcePolicy.limit(slots: 1, reading: ResourceReading(memory: .warning)).slots == 1)
        let both = ResourcePolicy.limit(slots: 8, reading: ResourceReading(thermal: .serious, lowPowerMode: true))
        #expect(both.slots == 4)
        #expect(both.reason?.contains("Low Power Mode") == true)
    }

    /// Cooling down rests every host at serious heat, a single slot
    /// included, and changes nothing below it.
    @Test func coolDown() {
        let serious = ResourceReading(thermal: .serious)
        #expect(ResourcePolicy.limit(slots: 1, reading: serious).slots == 1)
        #expect(ResourcePolicy.limit(slots: 1, reading: serious, coolDown: true).slots == 0)
        #expect(ResourcePolicy.limit(slots: 4, reading: serious, coolDown: true).slots == 0)
        #expect(ResourcePolicy.limit(slots: 4, reading: serious, coolDown: true).reason?.contains("cooling") == true)
        #expect(ResourcePolicy.limit(slots: 4, reading: ResourceReading(thermal: .fair), coolDown: true) == (4, nil))
        let lowPower = ResourceReading(thermal: .fair, lowPowerMode: true)
        #expect(ResourcePolicy.limit(slots: 4, reading: lowPower, coolDown: true).slots == 2)
    }

    @Test func heatStatus() {
        let serious = ResourceReading(thermal: .serious)
        // Nothing held back: the box is the owner's choice.
        #expect(ResourcePolicy.heat(slots: [1], reading: ResourceReading(), coolDown: false) == HeatStatus(box: .off))
        #expect(ResourcePolicy.heat(slots: [1], reading: ResourceReading(), coolDown: true) == HeatStatus(box: .on))
        // One slot at serious heat: unchecked serves on, checked rests.
        #expect(ResourcePolicy.heat(slots: [1], reading: serious, coolDown: false) == HeatStatus(box: .off))
        #expect(ResourcePolicy.heat(slots: [1], reading: serious, coolDown: true)
                == HeatStatus(box: .on, action: "resting"))
        // Several: policy halves them, and the box can still rest them.
        #expect(ResourcePolicy.heat(slots: [4], reading: serious, coolDown: false)
                == HeatStatus(box: .off, action: "halved"))
        #expect(ResourcePolicy.heat(slots: [4, 1], reading: serious, coolDown: true)
                == HeatStatus(box: .on, action: "resting"))
        // Paused by policy itself: checked, whatever the owner chose.
        let critical = ResourceReading(thermal: .critical)
        #expect(ResourcePolicy.heat(slots: [1], reading: critical, coolDown: false)
                == HeatStatus(box: .automatic, action: "paused"))
        #expect(ResourcePolicy.heat(slots: [2], reading: ResourceReading(memory: .critical), coolDown: true)
                == HeatStatus(box: .automatic, action: "paused"))
        // Serving no slots, or nothing: nothing to hold back.
        #expect(ResourcePolicy.heat(slots: [0], reading: critical, coolDown: true) == HeatStatus(box: .on))
        #expect(ResourcePolicy.heat(slots: [], reading: critical, coolDown: false) == HeatStatus(box: .off))
    }

    /// Settings saved before cooling down existed load with it off.
    @Test func coolDownSetting() throws {
        let old = try JSONDecoder().decode(NodeSettings.self, from: Data(#"{"port": 8090}"#.utf8))
        #expect(old.coolDown == false)
        let saved = try JSONEncoder().encode(NodeSettings(coolDown: true))
        #expect(try JSONDecoder().decode(NodeSettings.self, from: saved).coolDown)
    }
}
