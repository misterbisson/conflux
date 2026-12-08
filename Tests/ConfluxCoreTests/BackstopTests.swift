import Foundation
import Testing
@testable import ConfluxCore

/// Answers as three settings, and backstops: a model that answers what it
/// meets only when no other host the request accepts can take it
/// (docs/design.md, What `any` promises).
@Suite struct BackstopTests {
    let any = ModelChoice(model: "any", preference: nil)

    /// A host whose model answers as a backstop.
    func backstop(_ id: String = "backstop", model: String = "big", tags: [String] = [],
                  behavior: @escaping @Sendable (Int) async throws -> HostReply = FakeHost.reply(after: 0))
        -> FakeHost {
        let host = FakeHost(id: id, model: model, behavior: behavior)
        host.label(tags: tags, answers: .backstop)
        return host
    }

    static let declines: @Sendable (Int) async throws -> HostReply = { _ in
        HostReply(status: 400, body: ChatCompletionResult.error("too long", code: "context_length_exceeded"),
                  retryElsewhere: true)
    }

    func completed(_ outcome: Outcome) -> (reply: HostReply, model: ModelInfo)? {
        guard case .completed(let reply, let model) = outcome else {
            Issue.record("not completed: \(outcome)")
            return nil
        }
        return (reply, model)
    }

    // MARK: Each reason, and none other

    @Test func aDeclineGoesToAnotherFreeHostBeforeAnyBackstop() async {
        let declining = FakeHost(id: "declining", model: "small", behavior: Self.declines)
        let other = FakeHost(id: "other", model: "medium")
        let big = backstop()
        let scheduler = await Scheduler.with([big, declining, other])
        // The declining host is quicker, so it's tried first.
        await scheduler.setTypical(0.1, for: "declining")
        await scheduler.setTypical(1, for: "other")
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "medium")
        #expect(reply.declinedBy == ["small"])
        #expect(reply.backstop == nil)
        #expect(declining.callCount == 1)
        #expect(big.callCount == 0)
    }

    @Test func whenEveryOtherHostDeclinesTheBackstopTakesIt() async {
        let declining = FakeHost(id: "declining", model: "small", behavior: Self.declines)
        let big = backstop()
        let scheduler = await Scheduler.with([big, declining])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "big")
        #expect(reply.backstop == .declined)
        #expect(reply.declinedBy == ["small"])
        #expect(big.marks == [.declined])
        let snapshot = await scheduler.snapshot()
        #expect(snapshot.backstop == BackstopCounts(declined: 1))
        #expect(snapshot.hosts.first { $0.id == "backstop" }?.backstop == BackstopCounts(declined: 1))
    }

    @Test func withADeadlineAFullMeshOverflowsToTheBackstop() async {
        let gate = Gate()
        let small = FakeHost(id: "small", model: "small", behavior: gate.reply())
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        // A slot frees in about ten seconds: too late for a five-second
        // deadline.
        await scheduler.setTypical(10, for: "small")
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { small.callCount == 1 })
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(5), key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "big")
        #expect(reply.backstop == .deadline)
        #expect(big.marks == [.deadline])
        await gate.release()
        guard let (firstReply, firstModel) = completed(await first.value) else { return }
        #expect(firstModel.id == "small")
        #expect(firstReply.backstop == nil)
        #expect(await scheduler.snapshot().backstop == BackstopCounts(deadline: 1))
    }

    /// The wait looked short enough, but the slot didn't free: it stops
    /// waiting while the backstop can still finish, and goes there.
    @Test func aWaitThatRunsLongOverflowsWhileTheBackstopCanFinish() async {
        let gate = Gate()
        let small = FakeHost(id: "small", model: "small", behavior: gate.reply())
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        await scheduler.setTypical(0.5, for: "small")
        // It stops waiting twice the backstop's time before the deadline,
        // less the margin: a second in. The six seconds after that are for a
        // slow runner to wake late and still have the backstop finish it.
        await scheduler.setTypical(3, for: "backstop")
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { small.callCount == 1 })
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(8), key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "big")
        #expect(reply.backstop == .deadline)
        await gate.release()
        _ = await first.value
    }

    @Test func withNoDeadlineItWaitsForTheMeshAndNeverReachesTheBackstop() async {
        let gate = Gate()
        let small = FakeHost(id: "small", model: "small", behavior: gate.reply())
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        await scheduler.setTypical(10, for: "small")
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { small.callCount == 1 })
        let second = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { await scheduler.snapshot().queued == 1 })
        #expect(big.callCount == 0)
        await gate.release()
        for task in [first, second] {
            guard let (reply, model) = completed(await task.value) else { return }
            #expect(model.id == "small")
            #expect(reply.backstop == nil)
        }
        #expect(small.callCount == 2)
        #expect(big.callCount == 0)
    }

    @Test func withNoOtherHostServingTheReasonIsUnavailable() async {
        let small = FakeHost(id: "small", model: "small", availability: .starting("loading"))
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "big")
        #expect(reply.backstop == .unavailable)
        #expect(small.callCount == 0)

        // With no other host at all, the same.
        let alone = await Scheduler.with([backstop("alone")])
        guard let (aloneReply, _) = completed(await alone.submit(Data(), choice: any, deadline: nil, key: nil))
        else { return }
        #expect(aloneReply.backstop == .unavailable)
    }

    // MARK: Failures, and the waits it reckons with

    /// A runtime error gets one more try on the host that failed it before a
    /// backstop could take it: it needn't come again.
    @Test func aRuntimeErrorIsTriedAgainBeforeTheBackstop() async {
        let small = FakeHost(id: "small", model: "small") { call in
            if call == 1 { throw HostError.failed(status: 500, message: "boom") }
            return HostReply(status: 200, body: FakeHost.okBody)
        }
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        guard let (reply, model) = completed(await scheduler.submit(Data(), choice: any, deadline: nil, key: nil))
        else { return }
        #expect(model.id == "small")
        #expect(reply.backstop == nil)
        #expect(small.callCount == 2)
        #expect(big.callCount == 0)
    }

    /// Failed twice, or not reached at all: the hosts it accepts first
    /// can't take it, so the backstop does.
    @Test func whenTheOtherHostsFailItTheBackstopTakesItAsUnavailable() async {
        let failing = FakeHost(id: "failing", model: "small") { _ in
            throw HostError.failed(status: 500, message: "boom")
        }
        let big = backstop()
        let scheduler = await Scheduler.with([big, failing])
        guard let (reply, model) = completed(await scheduler.submit(Data(), choice: any, deadline: nil, key: nil))
        else { return }
        #expect(model.id == "big")
        #expect(reply.backstop == .unavailable)
        #expect(failing.callCount == 2)
        #expect(big.marks == [.unavailable])

        let unreachable = FakeHost(id: "unreachable", model: "small") { _ in
            throw HostError.unavailable("no route to host")
        }
        let other = backstop("other")
        let next = await Scheduler.with([other, unreachable])
        guard let (nextReply, _) = completed(await next.submit(Data(), choice: any, deadline: nil, key: nil))
        else { return }
        #expect(nextReply.backstop == .unavailable)
        #expect(unreachable.callCount == 1)
    }

    /// The wait a client is told to come back after is for the hosts it
    /// would wait for, not a backstop's slots it may never be given.
    @Test func theWaitItEstimatesLeavesBackstopsOut() async {
        let gate = Gate()
        let small = FakeHost(id: "small", model: "small", behavior: gate.reply())
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        await scheduler.setTypical(20, for: "small")
        await scheduler.setTypical(1, for: "backstop")
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { small.callCount == 1 })
        let second = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { await scheduler.snapshot().queued == 1 })
        // About twenty seconds for the running request, and twenty more for
        // the one ahead, on small's one slot. Counting the backstop's slot
        // would halve the second part. Both count down from when the first
        // started, however late a slow runner gets here, so they're
        // compared with each other.
        let without = await scheduler.estimateWait(any)
        let with = await scheduler.estimateWait(any, backstops: true)
        #expect(without <= 40)
        #expect(without - with >= 9, "\(without) s without backstops, \(with) s with")
        await gate.release()
        _ = await (first.value, second.value)
        #expect(big.callCount == 0)
    }

    /// With no backstop serving, a request with a deadline waits only as
    /// long as the hosts it may go to could still finish it, not as long as
    /// a quicker backstop could.
    @Test func aBackstopNotServingDoesntStretchTheWait() async {
        let gate = Gate()
        let small = FakeHost(id: "small", model: "small", behavior: gate.reply())
        let big = backstop()
        big.set(.paused("paused by its owner"))
        let scheduler = await Scheduler.with([big, small])
        await scheduler.setTypical(6, for: "small")
        await scheduler.setTypical(0.1, for: "backstop")
        let first = Task { await scheduler.submit(Data(), choice: any, deadline: nil, key: nil) }
        #expect(await eventually { small.callCount == 1 })
        // Eight seconds, less the margin and small's six: it stops waiting
        // after about one, where the backstop's time would have kept it
        // nearly seven.
        let started = ContinuousClock.now
        let outcome = await scheduler.submit(Data(), choice: any, deadline: Date().addingTimeInterval(8), key: nil)
        #expect(ContinuousClock.now - started < .seconds(5))
        if case .busy = outcome {} else { Issue.record("not busy: \(outcome)") }
        #expect(big.callCount == 0)
        await gate.release()
        _ = await first.value
    }

    @Test func aFreeHostThatIsntABackstopAlwaysComesFirst() async {
        let small = FakeHost(id: "small", model: "small")
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        // The backstop is quicker, and that changes nothing.
        await scheduler.setTypical(5, for: "small")
        await scheduler.setTypical(0.1, for: "backstop")
        for deadline in [nil, Date().addingTimeInterval(10)] {
            let outcome = await scheduler.submit(Data(), choice: any, deadline: deadline, key: nil)
            guard let (reply, model) = completed(outcome) else { return }
            #expect(model.id == "small")
            #expect(reply.backstop == nil)
        }
        #expect(big.callCount == 0)
    }

    // MARK: Order and exact ID

    @Test func theExactIDReachesTheBackstopDirectly() async {
        let small = FakeHost(id: "small", model: "small")
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        let outcome = await scheduler.submit(Data(), choice: ModelChoice(model: "big", preference: nil),
                                             deadline: nil, key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "big")
        // Named, not sent there as a backstop: no reason for the client.
        #expect(reply.backstop == nil)
        #expect(big.marks == [.named])
        #expect(small.callCount == 0)
        #expect(await scheduler.snapshot().backstop.total == 0)
    }

    @Test func namingTheBackstopInConfluxModelsKeepsTheClientsOrder() async {
        let small = FakeHost(id: "small", model: "small")
        let big = backstop()
        let scheduler = await Scheduler.with([big, small])
        // Named first: it goes there.
        let named = await scheduler.submit(Data(), choice: ModelChoice(model: "any", preference: "big, any"),
                                           deadline: nil, key: nil)
        #expect(completed(named)?.model.id == "big")
        // Named after `any`: a model that isn't a backstop comes first.
        let after = await scheduler.submit(Data(), choice: ModelChoice(model: "any", preference: "any, big"),
                                           deadline: nil, key: nil)
        #expect(completed(after)?.model.id == "small")
    }

    @Test func acceptingAModelThatIsntABackstopPutsItAheadOfEveryBackstop() async {
        let small = FakeHost(id: "small", model: "small")
        let big = backstop(tags: ["writing"])
        let scheduler = await Scheduler.with([big, small])
        // The backstop meets the first choice, the small model only the
        // second, and the small model still comes first.
        let choice = ModelChoice(model: "any", preference: "any+writing, any")
        let outcome = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
        #expect(completed(outcome)?.model.id == "small")
        #expect(big.callCount == 0)

        small.set(.offline)
        await scheduler.refresh()
        let then = await scheduler.submit(Data(), choice: choice, deadline: nil, key: nil)
        guard let (reply, model) = completed(then) else { return }
        #expect(model.id == "big")
        #expect(reply.backstop == .unavailable)
    }

    @Test func betweenBackstopsTheClientsOrderHoldsThenTheQuickest() async {
        let writer = backstop("writer", model: "writer", tags: ["writing"])
        let quick = backstop("quick", model: "quick")
        let slow = backstop("slow", model: "slow")
        let scheduler = await Scheduler.with([writer, slow, quick])
        await scheduler.setTypical(5, for: "writer")
        await scheduler.setTypical(3, for: "slow")
        await scheduler.setTypical(1, for: "quick")
        let ordered = await scheduler.submit(Data(), choice: ModelChoice(model: "any", preference: "any+writing, any"),
                                             deadline: nil, key: nil)
        #expect(completed(ordered)?.model.id == "writer")
        let anyOne = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        #expect(completed(anyOne)?.model.id == "quick")
    }

    @Test func aBackstopMeetsTermsAsAnyModelDoes() {
        let model = ModelInfo(id: "big", capabilities: [.text, .vision], fingerprint: "f", contextTokens: 32768,
                              tags: ["writing"], answers: .backstop)
        for name in ["any", "any-vision", "any+writing", "any+context-32k"] {
            #expect(ModelChoice.Needs(name)?.accepts(model) == true, "\(name)")
        }
        #expect(ModelChoice.Needs("any+editorial")?.accepts(model) == false)
        let choice = ModelChoice(model: "any", preference: nil)
        #expect(choice.rank(model) == 0)
        #expect(choice.place(model, backstops: false) == nil)
        #expect(choice.place(model, backstops: true) == 1)
        #expect(ModelChoice(model: "big", preference: nil).place(model, backstops: false) == 0)
    }

    // MARK: The host enforces it

    func service(_ host: FakeHost) async -> (HostService, Scheduler) {
        let scheduler = await Scheduler.with([host])
        return (HostService(scheduler: scheduler, hostID: host.id), scheduler)
    }

    func complete(_ service: HostService, model: String, mark: String? = nil) async -> HTTPResponse {
        let body = Data(#"{"model":"\#(model)","messages":[{"role":"user","content":"hi"}]}"#.utf8)
        var headers: [(name: String, value: String)] = [("Content-Type", "application/json")]
        if let mark { headers.append((HostProtocol.backstopHeader, mark)) }
        return await service.handle(HTTPRequest(method: "POST", path: HostProtocol.completePath,
                                                headers: headers, body: body))
    }

    /// A gateway from before backstops sends what the model's tags meet,
    /// unmarked: declined, so it goes elsewhere, and nothing ran.
    @Test func theHostDeclinesAnUnmarkedRequestFromAnOldGateway() async {
        let big = backstop(tags: ["writing"])
        let (service, scheduler) = await service(big)
        for model in ["any", "any+writing"] {
            let response = await complete(service, model: model)
            #expect(response.header(HostProtocol.outcomeHeader) == "unsuitable", "\(model)")
            #expect(response.status == 400)
        }
        #expect(big.callCount == 0)
        // The old gateway's doing, not the model's: not counted as declines.
        let snapshot = await scheduler.snapshot()
        #expect(snapshot.declined.total == 0)
        #expect(snapshot.hosts.first?.declined.total == 0)
        var counts = DeclineCounts()
        counts.record(HostReply(status: 400, body: ChatCompletionResult.error("no", code: "backstop_only")), seconds: 1)
        #expect(counts == DeclineCounts())
    }

    @Test func theHostTakesARequestNamingItsExactIDOrMarked() async {
        let big = backstop()
        let (service, _) = await service(big)
        let named = await complete(service, model: "big")
        #expect(named.header(HostProtocol.outcomeHeader) == "completed")
        for mark in ["declined", "deadline", "unavailable", "named", "some-newer-reason"] {
            let marked = await complete(service, model: "any", mark: mark)
            #expect(marked.header(HostProtocol.outcomeHeader) == "completed", "\(mark)")
        }
        #expect(big.callCount == 6)
    }

    /// The same rule holds for a backstop this scheduler runs itself,
    /// whatever path a request takes to it.
    @Test func aLocalBackstopKeepsTheSameRule() async {
        let big = backstop()
        let scheduler = await Scheduler.with([big])
        let unmarked = await scheduler.run(Data(#"{"model":"any"}"#.utf8), onHost: "backstop", deadline: nil)
        guard case .rejected(let reply, _) = unmarked else { Issue.record("\(unmarked)"); return }
        #expect(reply.retryElsewhere)
        #expect(big.callCount == 0)
        let marked = await scheduler.run(Data(#"{"model":"any"}"#.utf8), onHost: "backstop", deadline: nil,
                                         backstop: .unavailable)
        if case .completed = marked {} else { Issue.record("\(marked)") }
        #expect(Scheduler.backstopRefusal(ModelInfo(id: "big", capabilities: [.text], fingerprint: "f",
                                                    answers: .backstop),
                                          mark: nil, body: Data()) != nil)
        #expect(Scheduler.backstopRefusal(ModelInfo(id: "big", capabilities: [.text], fingerprint: "f",
                                                    answers: .asked),
                                          mark: nil, body: Data()) == nil)
    }

    /// Across the host protocol: this gateway marks what it sends a peer's
    /// backstop, and the peer takes it.
    @Test func aGatewayMarksWhatItSendsAPeersBackstop() async throws {
        let peer = try await Peer()
        defer { peer.server.stop() }
        peer.host.label(answers: .backstop)
        await peer.scheduler.refresh()
        await peer.remote.refresh()
        #expect(await peer.remote.model?.answers == .backstop)
        let gateway = Scheduler()
        await gateway.add(peer.remote)
        let outcome = await gateway.submit(Data(#"{"model":"any"}"#.utf8), choice: any, deadline: nil, key: nil)
        guard let (reply, _) = completed(outcome) else { return }
        #expect(reply.backstop == .unavailable)
        #expect(peer.host.marks == [.unavailable])

        // Unmarked, as a gateway from before backstops sends it: declined.
        let old = try await peer.remote.complete(Data(#"{"model":"any"}"#.utf8), timeout: 5)
        #expect(old.retryElsewhere)
        #expect(peer.host.callCount == 1)
    }

    // MARK: Older peers and gateways

    @Test func labelsSavedBeforeAnswersHoldAModelBack() throws {
        let old = Data(#"{"tags":["editorial"],"onlyWhenAsked":true}"#.utf8)
        #expect(try JSONDecoder().decode(ModelLabels.self, from: old) == ModelLabels(tags: ["editorial"], answers: .asked))
        let plain = Data(#"{"tags":["editorial"],"onlyWhenAsked":false}"#.utf8)
        #expect(try JSONDecoder().decode(ModelLabels.self, from: plain).answers == .any)
    }

    @Test func labelsRoundTripAndStillHoldBackForAnOlderVersion() throws {
        for answers in Answers.allCases {
            let labels = ModelLabels(tags: ["writing"], answers: answers)
            let data = try JSONEncoder().encode(labels)
            #expect(try JSONDecoder().decode(ModelLabels.self, from: data) == labels)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            #expect((object?["onlyWhenAsked"] as? Bool ?? false) == (answers != .any), "\(answers)")
        }
    }

    @Test func aHostStatusFromBeforeAnswersDecodes() throws {
        let old = Data(#"{"id":"m","capabilities":["text"],"fingerprint":"f","content_filter":false,"only_when_asked":true}"#.utf8)
        #expect(try HostService.decoder.decode(ModelInfo.self, from: old).answers == .asked)
        let plain = Data(#"{"id":"m","capabilities":["text"],"fingerprint":"f","content_filter":false}"#.utf8)
        #expect(try HostService.decoder.decode(ModelInfo.self, from: plain).answers == .any)
    }

    /// A backstop still says `only_when_asked`, so a gateway from before
    /// backstops leaves it out of `any`.
    @Test func aBackstopTellsOlderGatewaysItsHeldBack() throws {
        let model = ModelInfo(id: "big", capabilities: [.text], fingerprint: "f", answers: .backstop)
        let data = try HostService.encoder.encode(model)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["answers"] as? String == "backstop")
        #expect(object?["only_when_asked"] as? Bool == true)
        #expect(try HostService.decoder.decode(ModelInfo.self, from: data) == model)
    }

    // MARK: Paid models

    @Test func aPaidBackstopAnswersAnyLastAndNeverLocal() async {
        let declining = FakeHost(id: "declining", model: "small", behavior: Self.declines)
        let paid = backstop("paid", model: "provider/model")
        paid.edit { $0.paid = true; $0.remote = true }
        let scheduler = await Scheduler.with([paid, declining])
        let outcome = await scheduler.submit(Data(), choice: any, deadline: nil, key: nil)
        guard let (reply, model) = completed(outcome) else { return }
        #expect(model.id == "provider/model" && reply.backstop == .declined)
        // For local, the mesh's refusal.
        let local = await scheduler.submit(Data(), choice: ModelChoice(model: "any+local", preference: nil),
                                           deadline: nil, key: nil)
        guard case .rejected(_, let refused) = local else { Issue.record("\(local)"); return }
        #expect(refused.id == "small")
        #expect(paid.callCount == 1)
        let exact = await scheduler.submit(Data(), choice: ModelChoice(model: "provider/model", preference: nil),
                                           deadline: nil, key: nil)
        #expect(completed(exact)?.model.id == "provider/model")
    }

    /// A request sent ahead may be billed and then wait, or be taken back:
    /// never to a paid host, even one that pulls work as a peer's does.
    @Test func nothingIsSentAheadToAPaidHost() async {
        for paidHost in [false, true] {
            let peer = FakeHost(id: "peer", model: "provider/model")
            peer.report(free: 0, pulls: true)
            if paidHost { peer.edit { $0.paid = true; $0.remote = true } }
            let scheduler = await Scheduler.with([peer])
            await scheduler.setTypical(0.2, for: "peer")
            // Long enough for the host that isn't paid that a slow runner
            // still sees time to send it one ahead. The paid host is sent
            // nothing, so its request waits out the deadline: kept short.
            let deadline = Date().addingTimeInterval(paidHost ? 3 : 30)
            let outcome = await scheduler.submit(Data(), choice: any, deadline: deadline, key: nil)
            if paidHost {
                #expect(peer.prefetchCount == 0 && peer.callCount == 0, "sent ahead to a paid host")
                if case .completed = outcome { Issue.record("a full paid host answered") }
            } else {
                #expect(peer.prefetchCount == 1, "not sent ahead to a host that isn't paid: \(outcome)")
            }
            #expect(await scheduler.snapshot().hosts.first?.prefetched == (paidHost ? 0 : 1))
        }
    }

    // MARK: What clients see

    @Test func theGatewaySaysWhyAndCountsIt() async throws {
        let small = FakeHost(id: "small", model: "small", availability: .starting("loading"))
        let big = backstop()
        let gateway = Gateway(scheduler: await Scheduler.with([big, small]), token: "t")
        let auth = ("Authorization", "Bearer t")
        let response = await gateway.handle(HTTPRequest(
            method: "POST", path: "/v1/chat/completions", headers: [auth],
            body: Data(#"{"model":"any","messages":[{"role":"user","content":"hi"}]}"#.utf8)))
        #expect(response.status == 200)
        #expect(response.header(ContractHeader.backstop) == "unavailable")

        let named = await gateway.handle(HTTPRequest(
            method: "POST", path: "/v1/chat/completions", headers: [auth],
            body: Data(#"{"model":"big","messages":[{"role":"user","content":"hi"}]}"#.utf8)))
        #expect(named.status == 200)
        #expect(named.header(ContractHeader.backstop) == nil)

        let health = await gateway.handle(HTTPRequest(method: "GET", path: "/health", headers: [auth]))
        let object = try #require(try JSONSerialization.jsonObject(with: health.body) as? [String: Any])
        let mesh = object["mesh"] as? [String: Any]
        #expect((mesh?["backstop"] as? [String: Any])?["unavailable"] as? Int == 1)
        let hosts = object["hosts"] as? [[String: Any]] ?? []
        let entry = hosts.first { $0["id"] as? String == "backstop" }
        #expect((entry?["backstop"] as? [String: Any])?["unavailable"] as? Int == 1)
        #expect(hosts.first { $0["id"] as? String == "small" }?["backstop"] == nil)

        let models = await gateway.handle(HTTPRequest(method: "GET", path: "/v1/models", headers: [auth]))
        let list = try #require(try JSONSerialization.jsonObject(with: models.body) as? [String: Any])
        let data = list["data"] as? [[String: Any]] ?? []
        let conflux = data.first { $0["id"] as? String == "big" }?["conflux"] as? [String: Any]
        #expect(conflux?["answers"] as? String == "backstop")
        #expect(conflux?["only_when_asked"] as? Bool == true)
    }
}
