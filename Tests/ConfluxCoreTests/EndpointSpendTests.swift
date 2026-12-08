import Foundation
import Testing
@testable import ConfluxCore

#if os(macOS)
/// What a paid endpoint spends in a day: requests, tokens and the tiers
/// they were billed at, kept between launches and shown in `/health`
/// (docs/design.md, *Spend*). Every endpoint here is a stand-in on loopback.
@Suite(.serialized) struct EndpointSpendTests {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    func usageFile() -> EndpointUsage {
        EndpointUsage(url: FileManager.default.temporaryDirectory
            .appending(path: "conflux-usage-\(UUID().uuidString).json"))
    }

    /// A streamed answer, as OpenAI-compatible endpoints send one when a
    /// request asks for `stream` with `stream_options.include_usage`: the
    /// tier in every chunk, and the usage in a last chunk with no choices.
    static func streamed(tier: String = "flex", prompt: Int = 11, completion: Int = 3) -> HTTPResponse {
        func chunk(_ object: [String: Any]) -> String {
            var object = object
            object.merge(["id": "chatcmpl-test", "object": "chat.completion.chunk", "created": 0,
                          "model": "up-model-v1", "service_tier": tier]) { $1 }
            let data = try! JSONSerialization.data(withJSONObject: object)
            return "data: \(String(decoding: data, as: UTF8.self))\n\n"
        }
        let body = chunk(["choices": [["index": 0, "delta": ["role": "assistant", "content": "h"]]], "usage": NSNull()])
            + chunk(["choices": [["index": 0, "delta": ["content": "i"], "finish_reason": "stop"]],
                     "usage": NSNull()])
            + chunk(["choices": [], "usage": ["prompt_tokens": prompt, "completion_tokens": completion,
                                              "total_tokens": prompt + completion]])
            + "data: [DONE]\n\n"
        return HTTPResponse(status: 200, headers: [("Content-Type", "text/event-stream")], body: Data(body.utf8))
    }

    // MARK: Recording

    @Test func recordsTokensAndTheTierEachAnswerReports() async throws {
        let upstream = try await Upstream.start { _ in Upstream.chat("hi", extra: ["service_tier": "flex"]) }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url, fields: ["service_tier": .string("flex")]))
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        _ = try await host.complete(chatBody(), timeout: 10)
        // Three choices are billed as three completions, at that tier.
        _ = try await host.complete(chatBody(extra: ["n": 3]), timeout: 10)
        let today = host.limits.today
        #expect(today.requests == 5)
        #expect(today.promptTokens == 15)
        #expect(today.completionTokens == 6)
        #expect(today.tiers == ["flex": 5])
        #expect(today.unreported == 0)
    }

    @Test func aTierTheProviderMovedItToIsTheOneCounted() async throws {
        // Asked for priority, billed at default: the answer's word is what
        // the bill says.
        let upstream = try await Upstream.start { _ in Upstream.chat("hi", extra: ["service_tier": "default"]) }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url, fields: ["service_tier": .string("priority")]))
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        #expect(host.limits.today.tiers == ["default": 1])
    }

    @Test func recordsTokensAndTheTierFromAStreamedAnswer() async throws {
        let upstream = try await Upstream.start { _ in Self.streamed(tier: "flex", prompt: 11, completion: 3) }
        defer { upstream.stop() }
        // The gateway doesn't stream yet, so only the owner's fields ask
        // for a stream. It's billed whatever conflux makes of it.
        let endpoint = testEndpoint(upstream.url, fields: [
            "stream": .bool(true), "stream_options": .object(["include_usage": .bool(true)]),
        ])
        let host = testHost(endpoint)
        await host.start()
        _ = try? await host.complete(chatBody(), timeout: 10)
        let today = host.limits.today
        #expect(today.requests == 1)
        #expect(today.promptTokens == 11)
        #expect(today.completionTokens == 3)
        #expect(today.tiers == ["flex": 1])
        #expect(today.unreported == 0)
    }

    @Test func readsWhatAnAnswerBilled() {
        let plain = Upstream.chat("hi", extra: ["service_tier": "priority"]).body
        #expect(Billed(answer: plain) == Billed(promptTokens: 5, completionTokens: 2, tier: "priority"))
        // A tier inside `usage`, as some providers put it.
        let inside = try! JSONSerialization.data(withJSONObject: [
            "choices": [], "usage": ["prompt_tokens": 1, "completion_tokens": 0, "service_tier": "flex"],
        ])
        #expect(Billed(answer: inside) == Billed(promptTokens: 1, completionTokens: 0, tier: "flex"))
        #expect(Billed(answer: Self.streamed(tier: "default", prompt: 40, completion: 9).body)
            == Billed(promptTokens: 40, completionTokens: 9, tier: "default"))
        // A stream without `include_usage` says the tier, and no tokens.
        let noUsage = Data(#"data: {"choices":[],"service_tier":"flex"}\#n\#ndata: [DONE]\#n\#n"#.utf8)
        #expect(Billed(answer: noUsage) == Billed(tier: "flex"))
        #expect(Billed(answer: Data("not json".utf8)) == Billed())
        let nonsense = try! JSONSerialization.data(withJSONObject: [
            "usage": ["prompt_tokens": -4, "completion_tokens": "many"], "service_tier": "",
        ])
        #expect(Billed(answer: nonsense) == Billed())
    }

    @Test func anAnswerWithoutTokenCountsIsCountedAsSuch() async throws {
        let upstream = try await Upstream.start { _ in
            .json(200, ["model": "up-model-v1",
                        "choices": [["index": 0, "message": ["role": "assistant", "content": "hi"],
                                     "finish_reason": "stop"]]])
        }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        let today = host.limits.today
        #expect(today.requests == 1)
        #expect(today.promptTokens == 0)
        #expect(today.unreported == 1)
    }

    @Test func aRefusalWithoutTokensBillsNothing() async throws {
        let upstream = try await Upstream.start { _ in Upstream.error(400, "bad request") }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        // The request counts against the cap, as it was sent; no tokens or
        // tiers, and it isn't taken for an answer that hid its count.
        #expect(host.limits.today == EndpointSpend(day: Calendar.current.startOfDay(for: Date()), requests: 1))
    }

    @Test func aRequestThatNeverComesBackIsCountedAsSuch() async throws {
        // Sent, so perhaps billed, and timed out before any answer said
        // what for.
        let upstream = try await Upstream.start { _ in
            try? await Task.sleep(for: .seconds(5))
            return Upstream.chat("too late")
        }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        await #expect(throws: HostError.self) {
            try await host.complete(chatBody(extra: ["n": 2]), timeout: 0.3)
        }
        let today = host.limits.today
        #expect(today.requests == 2)
        #expect(today.promptTokens == 0)
        #expect(today.unreported == 2)
    }

    // MARK: Days

    @Test func persistsAcrossARestart() async throws {
        let upstream = try await Upstream.start { _ in Upstream.chat("hi", extra: ["service_tier": "flex"]) }
        defer { upstream.stop() }
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 9)))
        let clock = TestClock(start)
        let usage = usageFile()
        let endpoint = testEndpoint(upstream.url)
        let host = testHost(endpoint, clock: clock, calendar: calendar, usage: usage)
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        _ = try await host.complete(chatBody(), timeout: 10)
        let before = host.limits.today
        #expect(before.promptTokens == 10)

        clock.advance(3600)
        let relaunched = testHost(endpoint, clock: clock, calendar: calendar, usage: EndpointUsage(url: usage.url))
        await relaunched.start()
        #expect(relaunched.limits.today == before)
        _ = try await relaunched.complete(chatBody(), timeout: 10)
        let after = relaunched.limits.today
        #expect(after.requests == 3)
        #expect(after.promptTokens == 15)
        #expect(after.completionTokens == 6)
        #expect(after.tiers == ["flex": 3])
    }

    @Test func readsADaySavedBeforeTokensWere() throws {
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 9)))
        let day = calendar.startOfDay(for: start)
        let endpoint = testEndpoint("http://127.0.0.1:9/v1/chat/completions")
        let url = FileManager.default.temporaryDirectory.appending(path: "conflux-usage-\(UUID().uuidString).json")
        let saved = try JSONEncoder().encode([endpoint.id.uuidString: ["day": day.timeIntervalSinceReferenceDate,
                                                                       "used": 7]])
        try saved.write(to: url)
        let limits = EndpointLimits(endpoint: endpoint, clock: { start }, calendar: calendar,
                                    usage: EndpointUsage(url: url))
        #expect(limits.today == EndpointSpend(day: day, requests: 7))
        #expect(limits.usedToday == 7)
    }

    @Test func theDayRollsOverAtLocalMidnight() async throws {
        let upstream = try await Upstream.start { _ in Upstream.chat("hi", extra: ["service_tier": "flex"]) }
        defer { upstream.stop() }
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 23)))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 7)))
        let clock = TestClock(start)
        let usage = usageFile()
        let endpoint = testEndpoint(upstream.url)
        let host = testHost(endpoint, clock: clock, calendar: calendar, usage: usage)
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        #expect(host.limits.today.requests == 1)

        // Past midnight, nothing yet: a new day, with nothing spent.
        clock.set(midnight.addingTimeInterval(1))
        #expect(host.limits.today == EndpointSpend(day: midnight))
        // Nor after a restart.
        #expect(testHost(endpoint, clock: clock, calendar: calendar, usage: EndpointUsage(url: usage.url))
            .limits.today == EndpointSpend(day: midnight))

        _ = try await host.complete(chatBody(), timeout: 10)
        #expect(host.limits.today == EndpointSpend(day: midnight, requests: 1, promptTokens: 5, completionTokens: 2,
                                                   tiers: ["flex": 1]))
    }

    @Test func limitsBeingReplacedStillAddToTheDay() async throws {
        // The owner edits the endpoint while a request runs: new limits
        // start from the day so far, and the old ones finish the request.
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 9)))
        let usage = usageFile()
        let endpoint = testEndpoint("http://127.0.0.1:9/v1/chat/completions")
        let old = EndpointLimits(endpoint: endpoint, clock: { start }, calendar: calendar, usage: usage)
        #expect(old.take() == nil)
        let new = EndpointLimits(endpoint: endpoint, clock: { start }, calendar: calendar, usage: usage)
        #expect(new.usedToday == 1)
        #expect(new.take() == nil)
        new.bill(Billed(promptTokens: 10, completionTokens: 1, tier: "flex"))
        old.bill(Billed(promptTokens: 100, completionTokens: 20, tier: "flex"))
        #expect(new.take() == nil)
        let expected = EndpointSpend(day: calendar.startOfDay(for: start), requests: 3, promptTokens: 110,
                                     completionTokens: 21, tiers: ["flex": 2])
        #expect(new.today == expected)
        #expect(old.today == expected)
        let relaunched = EndpointLimits(endpoint: endpoint, clock: { start }, calendar: calendar,
                                        usage: EndpointUsage(url: usage.url))
        #expect(relaunched.today == expected)
    }

    @Test func savesTheNewestDayWhateverOrderTheyFinish() async throws {
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 9)))
        let usage = usageFile()
        let endpoint = testEndpoint("http://127.0.0.1:9/v1/chat/completions", perMinute: 1000)
        let limits = EndpointLimits(endpoint: endpoint, clock: { start }, calendar: calendar, usage: usage)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask {
                    _ = limits.take()
                    limits.bill(Billed(promptTokens: 3, completionTokens: 1, tier: "default"))
                }
            }
        }
        let expected = EndpointSpend(day: calendar.startOfDay(for: start), requests: 200, promptTokens: 600,
                                     completionTokens: 200, tiers: ["default": 200])
        #expect(limits.today == expected)
        usage.flush()
        let saved = try JSONDecoder().decode([String: EndpointSpend].self, from: Data(contentsOf: usage.url))
        #expect(saved[endpoint.id.uuidString] == expected)
    }

    @Test func anAnswerAfterMidnightCountsForTheNewDay() throws {
        // A request taken before midnight and answered after: its tokens
        // are billed when it's answered.
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 23,
                                                                    minute: 59, second: 59)))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 7)))
        let clock = TestClock(start)
        let endpoint = testEndpoint("http://127.0.0.1:9/v1/chat/completions")
        let limits = EndpointLimits(endpoint: endpoint, clock: { clock.now }, calendar: calendar)
        #expect(limits.take() == nil)
        clock.set(midnight.addingTimeInterval(2))
        limits.bill(Billed(promptTokens: 100, completionTokens: 20, tier: "flex"))
        #expect(limits.today == EndpointSpend(day: midnight, promptTokens: 100, completionTokens: 20,
                                              tiers: ["flex": 1]))
    }

    @Test func holdsTheTiersToAFew() {
        let endpoint = testEndpoint("http://127.0.0.1:9/v1/chat/completions")
        let limits = EndpointLimits(endpoint: endpoint)
        for number in 0..<20 { limits.bill(Billed(promptTokens: 1, completionTokens: 1, tier: "tier-\(number)")) }
        let tiers = limits.today.tiers
        #expect(tiers.count == 9)
        #expect(tiers["other"] == 12)
        #expect(tiers.values.reduce(0, +) == 20)
    }

    // MARK: Reporting

    @Test func healthShowsEachPaidHostsLimitsAndDay() async throws {
        let upstream = try await Upstream.start { _ in Upstream.chat("hi", extra: ["service_tier": "flex"]) }
        defer { upstream.stop() }
        let endpoint = testEndpoint(upstream.url, name: "bedrock", perMinute: 30, perDay: 500, models: [
            EndpointModel(upstreamID: "model-a", capabilities: [.text]),
            EndpointModel(upstreamID: "model-b", capabilities: [.text]),
        ])
        // The endpoint's models share its limits, so its day.
        let limits = EndpointLimits(endpoint: endpoint)
        let hosts = endpoint.models.map {
            EndpointHost(endpoint: endpoint, model: $0, key: EndpointKey(fakeKey()), limits: limits, checks: nil)
        }
        let free = FakeHost(id: "free")
        let scheduler = await Scheduler.with([free])
        for host in hosts {
            await scheduler.add(host)
            await host.start()
        }
        await scheduler.refresh()
        _ = try await hosts[0].complete(chatBody(model: "bedrock/model-a"), timeout: 10)
        _ = try await hosts[1].complete(chatBody(model: "bedrock/model-b", extra: ["n": 2]), timeout: 10)

        let gateway = Gateway(scheduler: scheduler, token: "t")
        let health = await gateway.handle(HTTPRequest(method: "GET", path: "/health",
                                                      headers: [("Authorization", "Bearer t")]))
        let object = try #require(try JSONSerialization.jsonObject(with: health.body) as? [String: Any])
        let entries = object["hosts"] as? [[String: Any]] ?? []
        #expect(entries.first { $0["id"] as? String == "free" }?["spend"] == nil)
        for host in hosts {
            let entry = try #require(entries.first { $0["id"] as? String == host.id })
            let spend = try #require(entry["spend"] as? [String: Any])
            #expect(spend["endpoint"] as? String == "bedrock")
            #expect(spend["requests_per_minute"] as? Int == 30)
            #expect(spend["requests_per_day"] as? Int == 500)
            let today = try #require(spend["today"] as? [String: Any])
            #expect(today["requests"] as? Int == 3)
            #expect(today["prompt_tokens"] as? Int == 10)
            #expect(today["completion_tokens"] as? Int == 4)
            #expect(today["service_tiers"] as? [String: Int] == ["flex": 3])
            #expect(today["without_usage"] as? Int == 0)
            let since = try #require(today["since"] as? String)
            let parsed = try #require(try? Date(since, strategy: .iso8601))
            #expect(parsed == Calendar.current.startOfDay(for: Date()))
        }

        // Without the token, only that it's up.
        let anonymous = await gateway.handle(HTTPRequest(method: "GET", path: "/health"))
        #expect(!String(decoding: anonymous.body, as: UTF8.self).contains("spend"))
    }

    @Test func healthWritesTheDayInTheGivenTimeZone() throws {
        let day = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 7)))
        let spend = HostSpend(endpoint: "paid", perMinute: 6, perDay: 100,
                              today: EndpointSpend(day: day, requests: 4, promptTokens: 400, completionTokens: 40,
                                                   tiers: ["default": 3], unreported: 1))
        let entry = Gateway.spend(spend, timeZone: calendar.timeZone)
        let today = try #require(entry["today"] as? [String: Any])
        #expect(today["since"] as? String == "2030-12-07T00:00:00-08:00")
        #expect(today["without_usage"] as? Int == 1)
        #expect(today["service_tiers"] as? [String: Int] == ["default": 3])
    }
}
#endif
