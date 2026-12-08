import Foundation
import Testing
@testable import ConfluxCore

#if os(macOS)
/// A stand-in for a paid endpoint, on loopback: it records what it's sent
/// and answers as each test scripts. No test reaches a real provider.
final class Upstream: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [HTTPRequest] = []
    private var script: @Sendable (HTTPRequest) async -> HTTPResponse
    private var server: HTTPServer?
    private(set) var port: UInt16 = 0

    init(_ script: @escaping @Sendable (HTTPRequest) async -> HTTPResponse = { _ in Upstream.chat("hi") }) {
        self.script = script
    }

    static func start(_ script: @escaping @Sendable (HTTPRequest) async -> HTTPResponse = { _ in Upstream.chat("hi") })
        async throws -> Upstream {
        let upstream = Upstream(script)
        let server = HTTPServer { [upstream] request in await upstream.handle(request) }
        upstream.port = try await server.start(port: 0)
        upstream.server = server
        return upstream
    }

    private func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let script = lock.withLock { () -> @Sendable (HTTPRequest) async -> HTTPResponse in
            received.append(request)
            return self.script
        }
        return await script(request)
    }

    func answer(_ script: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) {
        lock.withLock { self.script = script }
    }

    var requests: [HTTPRequest] { lock.withLock { received } }
    var url: String { "http://127.0.0.1:\(port)/v1/chat/completions" }
    func stop() { server?.stop() }

    /// A chat completion, as OpenAI-compatible endpoints answer.
    static func chat(_ content: String, model: String = "up-model-v1", finish: String = "stop",
                     extra: [String: Any] = [:]) -> HTTPResponse {
        var object: [String: Any] = [
            "id": "chatcmpl-test", "object": "chat.completion", "created": 0, "model": model,
            "choices": [["index": 0, "message": ["role": "assistant", "content": content], "finish_reason": finish]],
            "usage": ["prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7],
        ]
        object.merge(extra) { $1 }
        return .json(200, object)
    }

    static func error(_ status: Int, _ message: String, code: String? = nil,
                      headers: [(name: String, value: String)] = []) -> HTTPResponse {
        var error: [String: Any] = ["message": message, "type": "error"]
        error["code"] = code
        return .json(status, ["error": error], headers: headers)
    }
}

/// A clock a test moves by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

/// A clock held at one time until released, then the real one: a budget
/// drained while it's held is drained at that instant, however long the
/// machine running the test takes, and refills in real time after, as the
/// scheduler waits in real time.
final class HeldClock: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Date?
    init(holding date: Date) { held = date }
    var now: Date { lock.withLock { held ?? Date() } }
    func release() { lock.withLock { held = nil } }
}

/// A key made up for the test: never a real one.
func fakeKey() -> String { "conflux-test-key-\(UUID().uuidString)" }

func testEndpoint(_ url: String, name: String = "paid", perMinute: Int = 600, perDay: Int = 100_000,
                  fields: [String: JSONValue] = [:], usesKey: Bool = true, slots: Int? = nil,
                  models: [EndpointModel] = [EndpointModel(upstreamID: "up-model", capabilities: [.text, .vision],
                                                           tags: ["image-description"])]) -> Endpoint {
    Endpoint(name: name, preset: .custom, url: url, fields: fields, requestsPerMinute: perMinute,
             requestsPerDay: perDay, slots: slots, usesKey: usesKey, models: models)
}

func testHost(_ endpoint: Endpoint, key: String? = fakeKey(), clock: TestClock? = nil,
              calendar: Calendar = .current, usage: EndpointUsage? = nil,
              checks: EndpointChecks? = nil) -> EndpointHost {
    let limits = clock.map { clock in EndpointLimits(endpoint: endpoint, clock: { clock.now }, calendar: calendar,
                                                     usage: usage) }
        ?? EndpointLimits(endpoint: endpoint, calendar: calendar, usage: usage)
    return EndpointHost(endpoint: endpoint, model: endpoint.models[0], key: key.map(EndpointKey.init),
                        limits: limits, checks: checks)
}

func chatBody(model: String = "paid/up-model", extra: [String: Any] = [:]) -> Data {
    var object: [String: Any] = ["model": model, "messages": [["role": "user", "content": "hello"]]]
    object.merge(extra) { $1 }
    return try! JSONSerialization.data(withJSONObject: object)
}

func json(_ data: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

func errorCode(_ reply: HostReply) -> String? { (json(reply.body)["error"] as? [String: Any])?["code"] as? String }

@Suite(.serialized) struct EndpointHostTests {
    // MARK: The request

    @Test func rewritesTheRequestForTheEndpoint() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let key = fakeKey()
        let endpoint = testEndpoint(upstream.url, fields: [
            "service_tier": .string("default"),
            "provider": .object(["require_parameters": .bool(true)]),
            "added": .number(1),
        ])
        let host = testHost(endpoint, key: key)
        await host.start()
        let reply = try await host.complete(chatBody(extra: [
            "service_tier": "flex", "provider": ["order": ["A"], "require_parameters": false], "temperature": 0.5,
        ]), timeout: 10)
        #expect(reply.status == 200)

        let sent = try #require(upstream.requests.first)
        #expect(sent.method == "POST" && sent.path == "/v1/chat/completions")
        #expect(sent.header("Authorization") == "Bearer \(key)")
        let body = json(sent.body)
        #expect(body["model"] as? String == "up-model")
        // The owner's fields win, and the request's others are kept.
        #expect(body["service_tier"] as? String == "default")
        #expect(body["added"] as? Int == 1)
        #expect(body["temperature"] as? Double == 0.5)
        let provider = try #require(body["provider"] as? [String: Any])
        #expect(provider["order"] as? [String] == ["A"])
        #expect(provider["require_parameters"] as? Bool == true)
        #expect((body["messages"] as? [[String: Any]])?.first?["content"] as? String == "hello")
    }

    @Test func sendsNoKeyToAnEndpointThatTakesNone() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url, usesKey: false), key: nil)
        await host.start()
        #expect(await host.availability == .available)
        _ = try await host.complete(chatBody(), timeout: 10)
        #expect(upstream.requests.first?.header("Authorization") == nil)
    }

    @Test func failsWithoutTheKeyItNeeds() async throws {
        let host = testHost(testEndpoint("https://example.invalid/v1/chat/completions"), key: nil)
        await host.start()
        guard case .failed(let why) = await host.availability else { Issue.record("not failed"); return }
        #expect(why.contains("no key"))
    }

    // MARK: What its answers mean

    @Test func anAnswerNamesTheModelAndTheProvidersFingerprint() async throws {
        let upstream = try await Upstream.start { _ in
            Upstream.chat("hi", extra: ["system_fingerprint": "fp_123", "provider": "SomeProvider"])
        }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        let reply = try await host.complete(chatBody(), timeout: 10)
        #expect(reply.status == 200 && !reply.retryElsewhere)
        let model = try #require(reply.model)
        #expect(model.id == "paid/up-model")
        #expect(model.fingerprint == "remote:paid/up-model-v1:SomeProvider:fp_123")
        #expect(model.paid && model.remote)
    }

    @Test func jsonThatDoesntParseIsDeclined() async throws {
        let upstream = try await Upstream.start { _ in Upstream.chat("Sure! Here it is: {not json") }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        let asked = chatBody(extra: ["response_format": ["type": "json_object"]])
        let declined = try await host.complete(asked, timeout: 10)
        #expect(declined.status == 400 && declined.retryElsewhere)
        #expect(errorCode(declined) == "unsupported_by_model")

        // Asked for nothing in particular, the same answer is an answer.
        #expect(try await host.complete(chatBody(), timeout: 10).status == 200)
        // And JSON that parses, even fenced, is.
        upstream.answer { _ in Upstream.chat("```json\n{\"a\": 1}\n```") }
        let schema = chatBody(extra: ["response_format": ["type": "json_schema", "json_schema": ["name": "x"]]])
        #expect(try await host.complete(schema, timeout: 10).status == 200)
    }

    @Test func aContentFilterFinishIsDeclined() async throws {
        let upstream = try await Upstream.start { _ in Upstream.chat("", finish: "content_filter") }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        let reply = try await host.complete(chatBody(), timeout: 10)
        #expect(reply.retryElsewhere && errorCode(reply) == "content_filter")
    }

    @Test func aRequestForSeveralChoicesCountsAsThatMany() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let clock = TestClock(Date())
        let host = testHost(testEndpoint(upstream.url, perMinute: 3, perDay: 5), clock: clock)
        await host.start()
        #expect(try await host.complete(chatBody(extra: ["n": 2]), timeout: 10).status == 200)
        #expect(host.limits.usedToday == 2)
        // One request is left this minute, not the two it asks for.
        await #expect(throws: HostError.busy("rate limit: 3 requests a minute")) {
            try await host.complete(chatBody(extra: ["n": 2]), timeout: 10)
        }
        #expect(host.limits.usedToday == 2)
        #expect(try await host.complete(chatBody(), timeout: 10).status == 200)
        // Two of the day's five are left, not the three it asks for.
        clock.advance(60)
        await #expect(throws: HostError.self) {
            try await host.complete(chatBody(extra: ["n": 3]), timeout: 10)
        }
        #expect(host.limits.usedToday == 3)
        #expect(upstream.requests.count == 2)
    }

    @Test func moreChoicesThanTheLimitsAllowAreRefused() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url, perMinute: 3), clock: TestClock(Date()))
        await host.start()
        let reply = try await host.complete(chatBody(extra: ["n": 4]), timeout: 10)
        #expect(reply.status == 400 && reply.retryElsewhere)
        #expect(errorCode(reply) == "too_many_choices")
        #expect(host.limits.usedToday == 0)
        #expect(upstream.requests.isEmpty)
    }

    @Test func theOwnersChoicesCountAndNotTheRequests() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url, fields: ["n": .number(1)]), clock: TestClock(Date()))
        await host.start()
        #expect(try await host.complete(chatBody(extra: ["n": 3]), timeout: 10).status == 200)
        #expect(json(try #require(upstream.requests.first).body)["n"] as? Int == 1)
        #expect(host.limits.usedToday == 1)
    }

    @Test func busyBacksOffUntilRetryAfter() async throws {
        let upstream = try await Upstream.start { _ in
            Upstream.error(429, "slow down", headers: [("Retry-After", "7")])
        }
        defer { upstream.stop() }
        let clock = TestClock(Date())
        let host = testHost(testEndpoint(upstream.url), clock: clock)
        await host.start()
        await #expect(throws: HostError.busy("the endpoint said it's busy")) {
            try await host.complete(chatBody(), timeout: 10)
        }
        guard case .limited(let until, _) = await host.availability else { Issue.record("not limited"); return }
        #expect(abs(until.timeIntervalSince(clock.now) - 7) < 0.01)
        clock.advance(7.5)
        #expect(await host.availability == .available)
    }

    @Test func busyWithoutRetryAfterBacksOffASecondDoubling() async throws {
        let upstream = try await Upstream.start { _ in Upstream.error(429, "slow down") }
        defer { upstream.stop() }
        let clock = TestClock(Date())
        let host = testHost(testEndpoint(upstream.url), clock: clock)
        await host.start()
        var waits: [TimeInterval] = []
        for _ in 0..<8 {
            _ = try? await host.complete(chatBody(), timeout: 10)
            guard case .limited(let until, _) = await host.availability else { break }
            waits.append((until.timeIntervalSince(clock.now) * 10).rounded() / 10)
            clock.set(until.addingTimeInterval(0.01))
        }
        #expect(waits == [1, 2, 4, 8, 16, 32, 60, 60])
    }

    @Test func aRefusedKeyFailsTheHost() async throws {
        for status in [401, 403] {
            let upstream = try await Upstream.start { _ in Upstream.error(status, "invalid api key") }
            defer { upstream.stop() }
            let host = testHost(testEndpoint(upstream.url))
            await host.start()
            await #expect(throws: HostError.failed(status: status, message: "the endpoint refused the key")) {
                try await host.complete(chatBody(), timeout: 10)
            }
            guard case .failed(let why) = await host.availability else { Issue.record("not failed"); return }
            #expect(why.contains("refused the key"))
            // And takes nothing more until the key changes.
            await #expect(throws: HostError.self) { try await host.complete(chatBody(), timeout: 10) }
            #expect(upstream.requests.count == 1)
        }
    }

    @Test func moderationIsDeclinedAsContentFilter() async throws {
        let upstream = try await Upstream.start { _ in
            Upstream.error(403, "Your input was flagged by moderation", code: "moderation")
        }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        let reply = try await host.complete(chatBody(), timeout: 10)
        #expect(reply.status == 400 && reply.retryElsewhere && errorCode(reply) == "content_filter")
        #expect(await host.availability == .available)

        upstream.answer { _ in Upstream.error(400, "The request was blocked by a guardrail") }
        #expect(errorCode(try await host.complete(chatBody(), timeout: 10)) == "content_filter")
    }

    @Test func tooLongIsDeclinedAsContextLengthExceeded() async throws {
        let upstream = try await Upstream.start { _ in
            Upstream.error(400, "This model's maximum context length is 8192 tokens", code: "context_length_exceeded")
        }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        let reply = try await host.complete(chatBody(), timeout: 10)
        #expect(reply.retryElsewhere && errorCode(reply) == "context_length_exceeded")
        upstream.answer { _ in HTTPResponse(status: 413, body: Data("too large".utf8)) }
        #expect(errorCode(try await host.complete(chatBody(), timeout: 10)) == "context_length_exceeded")
    }

    @Test func otherClientErrorsArePassedOn() async throws {
        let upstream = try await Upstream.start { _ in Upstream.error(400, "temperature must be at most 2") }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        let reply = try await host.complete(chatBody(), timeout: 10)
        #expect(reply.status == 400 && !reply.retryElsewhere)
        #expect(String(decoding: reply.body, as: UTF8.self).contains("temperature must be at most 2"))
    }

    @Test func serverErrorsAndTimeoutsAreFailures() async throws {
        let upstream = try await Upstream.start { _ in Upstream.error(502, "bad gateway") }
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        await host.start()
        await #expect(throws: HostError.failed(status: 502, message: "bad gateway")) {
            try await host.complete(chatBody(), timeout: 10)
        }
        upstream.answer { _ in
            try? await Task.sleep(for: .seconds(5))
            return Upstream.chat("late")
        }
        let started = Date()
        do {
            _ = try await host.complete(chatBody(), timeout: 0.5)
            Issue.record("answered")
        } catch let error as HostError {
            guard case .unavailable = error else { Issue.record("not unavailable: \(error)"); return }
        }
        // Well before the answer, five seconds off, however slow the runner.
        #expect(Date().timeIntervalSince(started) < 4.5)
        // Neither fails the host: the next request may go.
        #expect(await host.availability == .available)
    }

    // MARK: What the model reports

    @Test func reportsAPaidRemoteModelAndNoHardware() async throws {
        let host = testHost(testEndpoint("http://127.0.0.1:1/v1/chat/completions"))
        let model = try #require(await host.model)
        #expect(model.id == "paid/up-model")
        #expect(model.fingerprint.hasPrefix("remote:"))
        #expect(model.paid && model.remote)
        #expect(model.capabilities == [.text, .vision] && model.tags == ["image-description"])
        #expect(host.hardware == nil)
        #expect(host.id == "endpoint:paid/up-model")
    }

    @Test func sendsNothingToSeeWhetherItsUp() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let host = testHost(testEndpoint(upstream.url))
        let scheduler = Scheduler()
        await scheduler.add(host)
        await host.start()
        for _ in 0..<3 { await scheduler.refresh() }
        _ = await host.availability
        #expect(upstream.requests.isEmpty)
    }

    // MARK: Slots

    @Test func slotsComeFromTheRateUnlessSet() async throws {
        #expect(testHost(testEndpoint("http://127.0.0.1:1/x", perMinute: 30)).slots == 5) // 30/min, 10 s
        #expect(testHost(testEndpoint("http://127.0.0.1:1/x", perMinute: 3)).slots == 1)
        #expect(testHost(testEndpoint("http://127.0.0.1:1/x", perMinute: 30, slots: 2)).slots == 2)
    }

    // MARK: Self-check

    /// Answers the text self-check as a working model would.
    static func reader(_ request: HTTPRequest) -> HTTPResponse {
        let messages = json(request.body)["messages"] as? [[String: Any]]
        let content = (messages?.first?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        return Upstream.chat(content.components(separatedBy: ": ").last ?? "")
    }

    @Test func checksOnceAndRemembersAgainstItsSettings() async throws {
        let upstream = try await Upstream.start(Self.reader)
        defer { upstream.stop() }
        let checks = EndpointChecks(url: FileManager.default.temporaryDirectory
            .appending(path: "conflux-checks-\(UUID().uuidString).json"))
        let endpoint = testEndpoint(upstream.url, models: [EndpointModel(upstreamID: "up-model")])
        let key = fakeKey()
        let first = testHost(endpoint, key: key, checks: checks)
        await first.start()
        #expect(await first.availability == .available)
        let checked = upstream.requests.count
        #expect(checked == 3)

        // Unchanged, as at the next launch: no check.
        let again = testHost(endpoint, key: key, checks: EndpointChecks(url: checks.url))
        await again.start()
        #expect(await again.availability == .available)
        #expect(upstream.requests.count == checked)

        // A new key is checked again.
        let rekeyed = testHost(endpoint, key: fakeKey(), checks: checks)
        await rekeyed.start()
        #expect(upstream.requests.count == checked * 2)

        // So are new settings, and a model that fails isn't served.
        upstream.answer { _ in Upstream.chat("I can't read that") }
        var changed = endpoint
        changed.models[0].contextTokens = 8192
        let failing = testHost(changed, key: key, checks: checks)
        await failing.start()
        guard case .failed(let why) = await failing.availability else { Issue.record("not failed"); return }
        #expect(why.hasPrefix("self-check failed"))
        await #expect(throws: HostError.self) { try await failing.complete(chatBody(), timeout: 5) }
        let failed = upstream.requests.count
        let remembered = testHost(changed, key: key, checks: checks)
        await remembered.start()
        guard case .failed = await remembered.availability else { Issue.record("not remembered"); return }
        #expect(upstream.requests.count == failed)
    }

    /// A model that reads random letters as a word, as a large model can.
    static func wordReader(_ request: HTTPRequest) -> HTTPResponse { Upstream.chat("NIVEAU") }

    @Test func itsOwnerCanServeAModelThatMisreadAndCheckItAgain() async throws {
        let upstream = try await Upstream.start(Self.wordReader)
        defer { upstream.stop() }
        let checks = EndpointChecks(url: FileManager.default.temporaryDirectory
            .appending(path: "conflux-checks-\(UUID().uuidString).json"))
        let endpoint = testEndpoint(upstream.url, models: [EndpointModel(upstreamID: "up-model")])
        let key = fakeKey()
        let host = testHost(endpoint, key: key, checks: checks)
        await host.start()
        guard case .failed(let why) = await host.availability else { Issue.record("not failed"); return }
        #expect(SelfCheck.isMisread(why))
        #expect(host.servedDespite == nil)

        // Served anyway, with nothing sent.
        let checked = upstream.requests.count
        host.serveAnyway()
        #expect(await host.availability == .available)
        #expect(host.servedDespite?.contains("NIVEAU") == true)
        #expect(upstream.requests.count == checked)

        // It holds at the next launch, with no check.
        let relaunched = testHost(endpoint, key: key, checks: EndpointChecks(url: checks.url))
        await relaunched.start()
        #expect(await relaunched.availability == .available)
        #expect(relaunched.servedDespite != nil)
        #expect(upstream.requests.count == checked)

        // A change to what was checked checks it again, and isn't served.
        var changed = endpoint
        changed.models[0].contextTokens = 8192
        let changedHost = testHost(changed, key: key, checks: checks)
        await changedHost.start()
        guard case .failed = await changedHost.availability else { Issue.record("served unchecked"); return }
        #expect(upstream.requests.count == checked * 2)

        // Checking again forgets the owner's choice, and passes once it reads.
        upstream.answer(Self.reader)
        await relaunched.checkAgain()
        #expect(upstream.requests.count == checked * 3)
        #expect(await relaunched.availability == .available)
        #expect(relaunched.servedDespite == nil)
    }

    @Test func aModelTheEndpointRefusedCantBeServedAnyway() async throws {
        let upstream = try await Upstream.start { _ in Upstream.error(401, "bad key") }
        defer { upstream.stop() }
        let checks = EndpointChecks(url: FileManager.default.temporaryDirectory
            .appending(path: "conflux-checks-\(UUID().uuidString).json"))
        let host = testHost(testEndpoint(upstream.url, models: [EndpointModel(upstreamID: "up-model")]), checks: checks)
        await host.start()
        guard case .failed(let why) = await host.availability else { Issue.record("not failed"); return }
        #expect(!SelfCheck.isMisread(why))
        host.serveAnyway()
        guard case .failed = await host.availability else { Issue.record("served a refused model"); return }
        #expect(host.servedDespite == nil)
    }
}

@Suite struct RequestBudgetTests {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    @Test func aBurstIsHeldToTheRate() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var budget = RequestBudget(perMinute: 6, perDay: 1000, now: start, calendar: calendar)
        // A minute's worth at once, then one every ten seconds.
        for _ in 0..<6 { #expect(budget.take(at: start) == .allowed) }
        #expect(budget.take(at: start) == .rate(until: start.addingTimeInterval(10)))
        #expect(budget.check(at: start.addingTimeInterval(9.9)) != .allowed)
        #expect(budget.take(at: start.addingTimeInterval(10)) == .allowed)
        #expect(budget.take(at: start.addingTimeInterval(10)) != .allowed)
        // It never holds more than a minute's worth.
        let later = start.addingTimeInterval(3600)
        for _ in 0..<6 { #expect(budget.take(at: later) == .allowed) }
        #expect(budget.take(at: later) != .allowed)
    }

    @Test func severalRequestsAtOnceTakeAsMany() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var budget = RequestBudget(perMinute: 6, perDay: 8, now: start, calendar: calendar)
        #expect(budget.take(4, at: start) == .allowed)
        // Two left: three wait until the bucket holds three, ten seconds on.
        #expect(budget.take(3, at: start) == .rate(until: start.addingTimeInterval(10)))
        #expect(budget.take(3, at: start.addingTimeInterval(10)) == .allowed)
        #expect(budget.used == 7)
        // One left today: two wait for tomorrow.
        guard case .daily = budget.take(2, at: start.addingTimeInterval(120)) else {
            Issue.record("not held to the day"); return
        }
        #expect(budget.take(at: start.addingTimeInterval(120)) == .allowed)
    }

    @Test func theCapPausesUntilLocalMidnight() throws {
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 23)))
        var budget = RequestBudget(perMinute: 100, perDay: 2, now: start, calendar: calendar)
        #expect(budget.take(at: start) == .allowed)
        #expect(budget.take(at: start) == .allowed)
        let midnight = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 7)))
        #expect(budget.take(at: start) == .daily(until: midnight))
        #expect(budget.take(at: midnight.addingTimeInterval(-1)) == .daily(until: midnight))
        #expect(budget.take(at: midnight) == .allowed)
        #expect(budget.used == 1)
    }

    @Test func theCapPausesTheHostUntilTheNextDay() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let start = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 6, hour: 22)))
        let clock = TestClock(start)
        let usage = EndpointUsage(url: FileManager.default.temporaryDirectory
            .appending(path: "conflux-usage-\(UUID().uuidString).json"))
        let endpoint = testEndpoint(upstream.url, perDay: 2)
        let host = testHost(endpoint, clock: clock, calendar: calendar, usage: usage)
        await host.start()
        _ = try await host.complete(chatBody(), timeout: 10)
        _ = try await host.complete(chatBody(), timeout: 10)
        await #expect(throws: HostError.busy("daily limit reached: 2 requests a day")) {
            try await host.complete(chatBody(), timeout: 10)
        }
        let midnight = try #require(calendar.date(from: DateComponents(year: 2030, month: 12, day: 7)))
        #expect(await host.availability == .limited(until: midnight, "daily limit reached: 2 requests a day"))
        #expect(upstream.requests.count == 2)

        // Quitting doesn't reset it.
        let relaunched = testHost(endpoint, clock: clock, calendar: calendar,
                                  usage: EndpointUsage(url: usage.url))
        await relaunched.start()
        guard case .limited = await relaunched.availability else { Issue.record("cap reset"); return }

        // The scheduler shows it paused, saying why.
        let scheduler = Scheduler()
        await scheduler.add(host)
        let state = await scheduler.snapshot().hosts.first?.state
        #expect(state == .paused("daily limit reached: 2 requests a day"))

        clock.set(midnight.addingTimeInterval(1))
        #expect(await host.availability == .available)
        #expect(try await host.complete(chatBody(), timeout: 10).status == 200)
    }
}

@Suite(.serialized) struct PaidSchedulingTests {
    @Test func answersBusyWithRetryAfterRatherThanWaitingPastTheDeadline() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        // Held, so the bucket doesn't refill while the test runs, however
        // slowly: the next request is allowed a minute from when it began.
        let clock = HeldClock(holding: Date())
        let endpoint = testEndpoint(upstream.url, perMinute: 1)
        let host = EndpointHost(endpoint: endpoint, model: endpoint.models[0], key: EndpointKey(fakeKey()),
                                limits: EndpointLimits(endpoint: endpoint, clock: { clock.now }), checks: nil)
        let scheduler = Scheduler()
        await scheduler.add(host)
        await host.start()
        await scheduler.refresh()
        let gateway = Gateway(scheduler: scheduler, token: nil)
        func post() async -> HTTPResponse {
            await gateway.handle(HTTPRequest(method: "POST", path: "/v1/chat/completions",
                                             headers: [("Conflux-Timeout", "10")], body: chatBody()))
        }
        #expect(await post().status == 200)
        let started = Date()
        let busy = await post()
        #expect(busy.status == 429)
        let retryAfter = try #require(busy.header("Retry-After").flatMap(Int.init))
        #expect((55...60).contains(retryAfter))
        // Not at the end of the queue, nine seconds off: at once.
        #expect(Date().timeIntervalSince(started) < 5, "waited for a request it couldn't make in time")
        #expect(upstream.requests.count == 1)
    }

    @Test func waitsForTheNextAllowedRequestWhenItFits() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        // Held a second ahead, so the next request is allowed two seconds
        // from now in real time, well inside the deadline.
        let drained = Date().addingTimeInterval(1)
        let clock = HeldClock(holding: drained)
        let endpoint = testEndpoint(upstream.url, perMinute: 60)
        let host = EndpointHost(endpoint: endpoint, model: endpoint.models[0], key: EndpointKey(fakeKey()),
                                limits: EndpointLimits(endpoint: endpoint, clock: { clock.now }), checks: nil)
        let scheduler = Scheduler()
        await scheduler.add(host)
        await host.start()
        // The minute's requests, used at one instant, without sending any.
        for _ in 0..<60 { #expect(host.limits.take() == nil) }
        let next = drained.addingTimeInterval(1)
        #expect(await host.availability == .limited(until: next, "rate limit: 60 requests a minute"))
        await scheduler.refresh()
        clock.release()

        let outcome = await scheduler.submit(chatBody(), choice: ModelChoice(model: "paid/up-model", preference: nil),
                                             deadline: Date().addingTimeInterval(10), key: nil)
        guard case .completed = outcome else { Issue.record("not completed: \(outcome)"); return }
        // It waited for the next allowed request, not a moment less.
        #expect(Date() >= next)
        #expect(upstream.requests.count == 1)
    }

    // MARK: Answers

    /// A request for image descriptions, with an image, as a client sends it.
    static func describe(_ model: String) -> Data {
        chatBody(model: model, extra: ["messages": [["role": "user", "content": [
            ["type": "text", "text": "what's this?"],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,iVBORw0KGgo="]],
        ]]]])
    }

    static let declinesContent: @Sendable (Int) async throws -> HostReply = { _ in
        HostReply(status: 400, body: ChatCompletionResult.error("declined", code: "content_filter"),
                  retryElsewhere: true)
    }

    /// A model on the owner's devices tagged for image descriptions, as
    /// Apple's model is, that declines what it's sent.
    static func declining() -> FakeHost {
        let host = FakeHost(id: "local", model: "on-device", capabilities: [.text, .vision], behavior: declinesContent)
        host.label(tags: ["image-description"])
        return host
    }

    static func post(_ gateway: Gateway, _ body: Data) async -> HTTPResponse {
        await gateway.handle(HTTPRequest(method: "POST", path: "/v1/chat/completions",
                                         headers: [("Authorization", "Bearer t")], body: body))
    }

    @Test func aPaidModelIsABackstopUnlessItsOwnerSaysOtherwise() throws {
        let model = EndpointModel(upstreamID: "up-model")
        #expect(model.answers == .backstop)
        #expect(model.info(endpoint: "paid").answers == .backstop)
        // Saved before the setting, or written without it: a backstop.
        let old = Data(#"{"id": "up-model", "tags": ["image-description"]}"#.utf8)
        #expect(try JSONDecoder().decode(EndpointModel.self, from: old).answers == .backstop)
        let any = Data(#"{"id": "up-model", "answers": "any"}"#.utf8)
        #expect(try JSONDecoder().decode(EndpointModel.self, from: any).answers == .any)
        // A value it doesn't know is refused, not guessed at.
        let unknown = Data(#"{"id": "up-model", "answers": "always"}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(EndpointModel.self, from: unknown) }
        var asked = model
        asked.answers = .asked
        #expect(try JSONDecoder().decode(EndpointModel.self, from: JSONEncoder().encode(asked)) == asked)
    }

    /// Each self-check is paid for: when a model answers changes nothing it
    /// checks, so changing it, or upgrading to a version that has it,
    /// doesn't run the check again.
    @Test func answersDoesntChangeWhatTheSelfCheckRemembers() throws {
        let endpoint = testEndpoint("http://127.0.0.1:1/v1/chat/completions")
        let model = endpoint.models[0]
        var open = model
        open.answers = .any
        #expect(EndpointChecks.hash(endpoint, model, key: nil) == EndpointChecks.hash(endpoint, open, key: nil))
        // The same as the settings hashed before `answers`.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var before = try #require(try JSONSerialization.jsonObject(with: encoder.encode(model)) as? [String: Any])
        #expect(before.removeValue(forKey: "answers") as? String == "backstop")
        let checked = try JSONSerialization.jsonObject(with: {
            let check = JSONEncoder()
            check.userInfo[EndpointModel.forSelfCheck] = true
            return try check.encode(model)
        }()) as? [String: Any]
        #expect(checked.map { NSDictionary(dictionary: $0) } == NSDictionary(dictionary: before))
        // What it checks still counts.
        var renamed = model
        renamed.upstreamID = "other-model"
        #expect(EndpointChecks.hash(endpoint, model, key: nil) != EndpointChecks.hash(endpoint, renamed, key: nil))
    }

    /// The first use: images the model on the owner's devices declines go
    /// to a cheap vision model upstream, saying why.
    @Test func whatTheMeshDeclinesGoesToThePaidBackstop() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url))
        let local = Self.declining()
        let scheduler = await Scheduler.with([local])
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        let gateway = Gateway(scheduler: scheduler, token: "t")

        let response = await Self.post(gateway, Self.describe("any+image-description"))
        #expect(response.status == 200)
        #expect(response.header(ContractHeader.backstop) == "declined")
        #expect(json(response.body)["model"] as? String == "paid/up-model")
        #expect(local.callCount == 1)
        #expect(upstream.requests.count == 1)
        // Sent upstream as the model's own ID, not the alias.
        #expect(json(try #require(upstream.requests.first).body)["model"] as? String == "up-model")
        #expect(await scheduler.snapshot().backstop == BackstopCounts(declined: 1))
    }

    @Test func localNeverReachesAPaidModel() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url))
        let local = Self.declining()
        let scheduler = await Scheduler.with([local])
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        let gateway = Gateway(scheduler: scheduler, token: "t")

        // The mesh's refusal, not the backstop.
        let response = await Self.post(gateway, Self.describe("any+image-description+local"))
        #expect(response.status == 400)
        #expect((json(response.body)["error"] as? [String: Any])?["code"] as? String == "content_filter")
        #expect(response.header(ContractHeader.backstop) == nil)
        #expect(local.callCount == 1)

        // Nor whatever its owner sets it to answer, alone in the mesh.
        let anyPaid = testHost(testEndpoint(upstream.url, name: "open", models: [EndpointModel(
            upstreamID: "up-model", capabilities: [.text, .vision], tags: ["image-description"], answers: .any)]))
        let alone = Scheduler()
        await alone.add(anyPaid)
        await anyPaid.start()
        await alone.refresh()
        let info = try #require(await anyPaid.model)
        for name in ["any+local", "any-vision+local", "any+image-description+local"] {
            #expect(ModelChoice(model: name, preference: nil).rank(info) == nil, "\(name) accepts a paid model")
            let outcome = await alone.submit(chatBody(model: name), choice: ModelChoice(model: name, preference: nil),
                                             deadline: Date().addingTimeInterval(3), key: nil)
            if case .completed = outcome { Issue.record("\(name) reached the paid model") }
        }
        #expect(upstream.requests.isEmpty)
        // Its exact ID still reaches it.
        guard case .completed(_, let exact) = await alone.submit(
            chatBody(model: "open/up-model"), choice: ModelChoice(model: "open/up-model", preference: nil),
            deadline: nil, key: nil)
        else { Issue.record("exact ID not answered"); return }
        #expect(exact.id == "open/up-model")
    }

    @Test func aPaidModelSetToAnswerAnyTakesAnyAsTheMeshsModelsDo() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url, models: [EndpointModel(
            upstreamID: "up-model", capabilities: [.text, .vision], tags: ["image-description"], answers: .any)]))
        let scheduler = Scheduler()
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        let gateway = Gateway(scheduler: scheduler, token: "t")
        for body in [chatBody(model: "any"), Self.describe("any-vision"), Self.describe("any+image-description")] {
            let response = await Self.post(gateway, body)
            #expect(response.status == 200)
            #expect(json(response.body)["model"] as? String == "paid/up-model")
            // Not a backstop: nothing to say why.
            #expect(response.header(ContractHeader.backstop) == nil)
        }
        #expect(upstream.requests.count == 3)

        // Beside a model on the owner's devices, it's one more host: the
        // quicker takes the request.
        let local = FakeHost(id: "local", model: "on-device", behavior: FakeHost.reply(after: 0))
        await scheduler.add(local)
        await scheduler.setTypical(5, for: paid.id)
        await scheduler.setTypical(0.1, for: "local")
        guard case .completed(_, let model) = await scheduler.submit(
            chatBody(model: "any"), choice: ModelChoice(model: "any", preference: nil), deadline: nil, key: nil)
        else { Issue.record("any not answered"); return }
        #expect(model.id == "on-device")
        await scheduler.setTypical(0.1, for: paid.id)
        await scheduler.setTypical(5, for: "local")
        guard case .completed(_, let quicker) = await scheduler.submit(
            chatBody(model: "any"), choice: ModelChoice(model: "any", preference: nil), deadline: nil, key: nil)
        else { Issue.record("any not answered"); return }
        #expect(quicker.id == "paid/up-model")
    }

    @Test func aPaidModelSetToAnswerWhenAskedTakesItsTagsButNotAny() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url, models: [EndpointModel(
            upstreamID: "up-model", capabilities: [.text, .vision], tags: ["image-description"], answers: .asked)]))
        let scheduler = Scheduler()
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        let any = await scheduler.submit(chatBody(model: "any"), choice: ModelChoice(model: "any", preference: nil),
                                         deadline: Date().addingTimeInterval(3), key: nil)
        if case .completed = any { Issue.record("any reached a paid model set to answer when asked") }
        #expect(upstream.requests.isEmpty)
        let tag = await scheduler.submit(Self.describe("any+image-description"),
                                         choice: ModelChoice(model: "any+image-description", preference: nil),
                                         deadline: nil, key: nil)
        guard case .completed(let reply, _) = tag else { Issue.record("\(tag)"); return }
        #expect(reply.backstop == nil)
        #expect(upstream.requests.count == 1)
    }

    /// The rule every backstop keeps: a gateway from before backstops would
    /// send it a request for its tag first, at the owner's cost.
    @Test func aPaidBackstopDeclinesARequestNoGatewayMarkedForIt() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url))
        let scheduler = Scheduler()
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        let deadline = Date().addingTimeInterval(10)

        let unmarked = await scheduler.run(Self.describe("any+image-description"), onHost: paid.id, deadline: deadline)
        guard case .rejected(let refusal, _) = unmarked else { Issue.record("\(unmarked)"); return }
        #expect(errorCode(refusal) == "backstop_only")
        #expect(refusal.retryElsewhere)
        #expect(upstream.requests.isEmpty)
        // Not counted as the model declining.
        #expect(await scheduler.snapshot().declined.total == 0)

        // Marked, by a gateway that knows backstops, it runs.
        let marked = await scheduler.run(Self.describe("any+image-description"), onHost: paid.id, deadline: deadline,
                                         backstop: .declined)
        guard case .completed = marked else { Issue.record("\(marked)"); return }
        // So does a request naming it exactly.
        let named = await scheduler.run(Self.describe("paid/up-model"), onHost: paid.id, deadline: deadline)
        guard case .completed = named else { Issue.record("\(named)"); return }
        #expect(upstream.requests.count == 2)
    }

    /// A request that says nothing of how long it can wait waits for the
    /// mesh, however long, and never costs money for it.
    @Test func withNoDeadlineNothingOverflowsToAPaidBackstop() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url))
        let gate = Gate()
        let local = FakeHost(id: "local", model: "on-device", capabilities: [.text, .vision], behavior: gate.reply())
        local.label(tags: ["image-description"])
        let scheduler = await Scheduler.with([local])
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        await scheduler.setTypical(30, for: "local")
        let choice = ModelChoice(model: "any+image-description", preference: nil)
        let body = Self.describe("any+image-description")
        let first = Task { await scheduler.submit(body, choice: choice, deadline: nil, key: nil) }
        #expect(await eventually { local.callCount == 1 })
        let second = Task { await scheduler.submit(body, choice: choice, deadline: nil, key: nil) }
        #expect(await eventually { await scheduler.snapshot().queued == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(upstream.requests.isEmpty)
        await gate.release()
        for task in [first, second] {
            guard case .completed(let reply, let model) = await task.value else { Issue.record("not answered"); continue }
            #expect(model.id == "on-device" && reply.backstop == nil)
        }
        #expect(upstream.requests.isEmpty)

        // With a deadline the mesh can't meet, it does: that's what the
        // backstop is for.
        let gate2 = Gate()
        local.behavior = gate2.reply()
        await scheduler.setTypical(30, for: "local")
        let third = Task { await scheduler.submit(body, choice: choice, deadline: nil, key: nil) }
        #expect(await eventually { local.callCount == 3 })
        let hurried = await scheduler.submit(body, choice: choice, deadline: Date().addingTimeInterval(5), key: nil)
        guard case .completed(let reply, let model) = hurried else { Issue.record("\(hurried)"); return }
        #expect(model.id == "paid/up-model" && reply.backstop == .deadline)
        await gate2.release()
        _ = await third.value
        #expect(upstream.requests.count == 1)
    }

    /// A hedged copy is billed whether or not it wins, so none goes to a
    /// paid host, even one set to answer any request.
    @Test func noHedgedCopyGoesToAPaidHost() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url, models: [EndpointModel(
            upstreamID: "up-model", capabilities: [.text, .vision], answers: .any)]))
        let slow = FakeHost(id: "slow", model: "on-device", behavior: FakeHost.reply(after: 2))
        let scheduler = await Scheduler.with([slow])
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        // The slow host looks quick, so it's chosen, then straggles while
        // the paid one sits idle.
        await scheduler.setTypical(0.1, for: "slow")
        await scheduler.setTypical(1, for: paid.id)
        let outcome = await scheduler.submit(chatBody(model: "any"), choice: ModelChoice(model: "any", preference: nil),
                                             deadline: Date().addingTimeInterval(60), key: nil)
        guard case .completed(_, let model) = outcome else { Issue.record("\(outcome)"); return }
        #expect(model.id == "on-device")
        #expect(await scheduler.snapshot().hedged == 0)
        #expect(upstream.requests.isEmpty)
    }

    /// A paid host's slots aren't the owner's devices' capacity: busy or
    /// free, they leave the mesh's utilization and idle-with-work alone.
    @Test func aPaidHostStaysOutOfTheMeshsUtilization() async throws {
        let upstream = try await Upstream.start { _ in
            try? await Task.sleep(for: .milliseconds(300))
            return Upstream.chat("hi")
        }
        defer { upstream.stop() }
        let paid = testHost(testEndpoint(upstream.url, slots: 4))
        let local = FakeHost(id: "local", model: "on-device")
        let scheduler = await Scheduler.with([local])
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    _ = await scheduler.submit(chatBody(), choice: ModelChoice(model: "paid/up-model", preference: nil),
                                               deadline: nil, key: nil)
                }
            }
        }
        #expect(upstream.requests.count == 4)
        let snapshot = await scheduler.snapshot()
        // The local host offered its slot and ran nothing: none of the
        // paid host's busy slots count.
        #expect(snapshot.utilization == 0)
        let host = try #require(snapshot.hosts.first { $0.id == paid.id })
        #expect(host.completed == 4)
        #expect(host.utilization == nil && host.idleWithWorkSeconds == 0)
        // Its requests and tokens are still counted.
        let minutes = await scheduler.activity(since: Date().addingTimeInterval(-60))[paid.id] ?? []
        #expect(ActivityTotals(minutes).completed == 4)
    }

    @Test func theRequestsNeedsNarrowAPaidModelAsAnyOther() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let textOnly = testHost(testEndpoint(upstream.url, models: [EndpointModel(upstreamID: "up-model")]))
        let scheduler = Scheduler()
        await scheduler.add(textOnly)
        await textOnly.start()
        await scheduler.refresh()
        let info = try #require(await textOnly.model)
        // Taken, as a peer listing nothing is, to accept tools and schemas.
        #expect(!info.refusesTools && info.unenforced.isEmpty)
        // Its owner says it reads no images: a request sending one isn't sent.
        let image = chatBody(extra: ["messages": [["role": "user", "content": [
            ["type": "text", "text": "what's this?"],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,iVBORw0KGgo="]],
        ]]]])
        let outcome = await scheduler.submit(image, choice: ModelChoice(model: "paid/up-model", preference: nil),
                                             deadline: Date().addingTimeInterval(3), key: nil)
        guard case .unsupported = outcome else { Issue.record("not unsupported: \(outcome)"); return }
        #expect(upstream.requests.isEmpty)
        // Tools go to it.
        let tools = chatBody(extra: ["tools": [["type": "function", "function": ["name": "f", "parameters": [
            "type": "object"]]]]])
        guard case .completed = await scheduler.submit(tools, choice: ModelChoice(model: "paid/up-model",
                                                                                 preference: nil),
                                                       deadline: nil, key: nil)
        else { Issue.record("tools not sent"); return }
        #expect(upstream.requests.count == 1)
    }

    @Test func modelsListsAPaidModelAsPaid() async throws {
        let paid = testHost(testEndpoint("http://127.0.0.1:1/v1/chat/completions"))
        let scheduler = Scheduler()
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        let response = await Gateway(scheduler: scheduler, token: nil).models()
        let data = try #require(json(response.body)["data"] as? [[String: Any]])
        let entry = try #require(data.first { $0["id"] as? String == "paid/up-model" })
        let conflux = try #require(entry["conflux"] as? [String: Any])
        #expect(conflux["paid"] as? Bool == true && conflux["remote"] as? Bool == true)
        // A backstop by default, which older gateways leave out of any.
        #expect(conflux["answers"] as? String == "backstop" && conflux["only_when_asked"] as? Bool == true)
    }

    @Test func noKeyInAnyLogOutput() async throws {
        let key = fakeKey()
        // An endpoint that echoes the key it was sent, as some do.
        let upstream = try await Upstream.start { request in
            let sent = request.header("Authorization") ?? ""
            return request.path.hasSuffix("refuse") ? Upstream.error(401, "Incorrect API key provided: \(sent)")
                : Upstream.error(500, "internal error for \(sent)")
        }
        defer { upstream.stop() }
        let log = EventLog(url: FileManager.default.temporaryDirectory
            .appending(path: "conflux-events-\(UUID().uuidString)/mesh.log"))
        var config = SchedulerConfig()
        config.eventSettle = 0
        config.eventGap = 0
        let scheduler = Scheduler(config: config, events: log)
        let refusing = testHost(testEndpoint(upstream.url.replacingOccurrences(of: "completions", with: "refuse"),
                                             name: "refusing"), key: key)
        let failing = testHost(testEndpoint(upstream.url, name: "failing"), key: key)
        for host in [refusing, failing] {
            await scheduler.add(host)
            await host.start()
        }
        await scheduler.refresh()
        var outcomes: [String] = []
        for id in ["refusing/up-model", "failing/up-model"] {
            outcomes.append("\(await scheduler.submit(chatBody(model: id), choice: ModelChoice(model: id, preference: nil), deadline: Date().addingTimeInterval(5), key: nil))")
        }
        #expect(upstream.requests.contains { $0.header("Authorization") == "Bearer \(key)" })
        for _ in 0..<3 { await scheduler.refresh() }
        log.flush()
        let snapshot = await scheduler.snapshot()
        let health = try JSONSerialization.data(withJSONObject: Gateway.health(snapshot))
        var dumped = ""
        dump(refusing, to: &dumped)
        let everything = [log.read(), String(decoding: health, as: UTF8.self), "\(snapshot)", outcomes.joined(),
                          dumped, "\(EndpointKey(key))", String(reflecting: EndpointKey(key))].joined(separator: "\n")
        #expect(log.read().contains("refused the key"))
        #expect(!everything.contains(key))
        #expect(!everything.contains(String(key.suffix(12))))
    }
}

@Suite struct EndpointSettingsTests {
    @Test func presetsFillInWhatsLeftOut() throws {
        let text = """
        [
          {"preset": "bedrock-mantle", "region": "us-west-2", "service_tier": "flex",
           "requests_per_minute": 10, "requests_per_day": 500, "key_file": "bedrock.key",
           "models": [{"id": "vendor.vision-model", "capabilities": ["vision"], "tags": ["image-description"]}]},
          {"preset": "openrouter", "providers": ["SomeProvider"], "requests_per_minute": 5, "requests_per_day": 100,
           "key_file": "/keys/openrouter.key", "models": [{"id": "vendor/model", "context_tokens": 32768}]},
          {"name": "proxy", "url": "http://127.0.0.1:4000/v1/chat/completions", "uses_key": false,
           "requests_per_minute": 60, "requests_per_day": 1000, "models": [{"id": "anything"}]}
        ]
        """
        let folder = FileManager.default.temporaryDirectory.appending(path: "conflux-endpoints-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "endpoints.json")
        try Data(text.utf8).write(to: file)
        let endpoints = try Endpoint.load(from: file)
        #expect(Endpoint.problems(endpoints).isEmpty)

        let bedrock = endpoints[0]
        #expect(bedrock.name == "bedrock")
        #expect(bedrock.url == "https://bedrock-mantle.us-west-2.api.aws/openai/v1/chat/completions")
        #expect(bedrock.fields == ["service_tier": .string("flex")])
        #expect(bedrock.keyFile == folder.appending(path: "bedrock.key").standardizedFileURL.path)
        #expect(bedrock.models[0].capabilities == [.text, .vision] && bedrock.models[0].contentFilter)
        #expect(bedrock.models[0].info(endpoint: bedrock.name).id == "bedrock/vendor.vision-model")

        let openRouter = endpoints[1]
        #expect(openRouter.url == "https://openrouter.ai/api/v1/chat/completions")
        #expect(openRouter.fields["provider"] == .object([
            "require_parameters": .bool(true), "order": .array([.string("SomeProvider")]),
            "allow_fallbacks": .bool(false),
        ]))

        let proxy = endpoints[2]
        #expect(proxy.preset == .custom && !proxy.usesKey && proxy.thisMacOnly)

        // As saved beside the app's other settings, it reads back the same.
        let settings = NodeSettings(endpoints: endpoints)
        let decoded = try JSONDecoder().decode(NodeSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.endpoints == endpoints)
        // Settings saved before endpoints still load.
        #expect(try JSONDecoder().decode(NodeSettings.self, from: Data("{}".utf8)).endpoints.isEmpty)
    }

    @Test func limitsAreRequired() throws {
        let missing = Data(#"[{"name": "x", "url": "https://example.invalid/v1", "models": []}]"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([Endpoint].self, from: missing) }
        var endpoint = testEndpoint("https://example.invalid/v1/chat/completions", perMinute: 0)
        #expect(endpoint.problem != nil)
        endpoint.requestsPerMinute = 10
        endpoint.requestsPerDay = 0
        #expect(endpoint.problem != nil)
        endpoint.requestsPerDay = 10
        #expect(endpoint.problem == nil)
        endpoint.url = "http://example.invalid/v1/chat/completions"
        #expect(endpoint.problem?.contains("https") == true)
        endpoint.url = "http://127.0.0.1:4000/v1/chat/completions"
        #expect(endpoint.problem == nil)
    }

    @Test func keyFilesMustBeTheUsersAlone() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "conflux-key-\(UUID().uuidString)")
        let key = fakeKey()
        FileManager.default.createFile(atPath: file.path, contents: Data((key + "\n").utf8),
                                       attributes: [.posixPermissions: 0o644])
        #expect(throws: EndpointKeys.Problem.readableByOthers(file.path)) { try EndpointKeys.read(file: file.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try EndpointKeys.read(file: file.path) == EndpointKey(key))
    }
}
#endif
