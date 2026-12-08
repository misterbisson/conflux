import Foundation
import Testing
@testable import ConfluxCore

#if os(macOS)
/// A Mac that shares a paid endpoint with its devices: its own model, and
/// the endpoint's, behind a host service on loopback, with its own gateway.
/// It records everything its host service sends, to show what a peer can
/// see.
final class SharingMac: @unchecked Sendable {
    let own = FakeHost(id: ConfluxNode.localHostID, model: "model-a")
    let paid: EndpointHost
    let scheduler: Scheduler
    let gateway: Gateway
    let server: HTTPServer
    let base: URL
    private let recorder = Recorder()

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String] = []
        func record(_ response: HTTPResponse) {
            let text = response.headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n") + "\n"
                + String(decoding: response.body, as: UTF8.self)
            lock.withLock { answers.append(text) }
        }
        var all: [String] { lock.withLock { answers } }
    }

    init(endpoint: Endpoint, key: String = fakeKey(), clock: HeldClock? = nil) async throws {
        let limits = clock.map { clock in EndpointLimits(endpoint: endpoint, clock: { clock.now }) }
            ?? EndpointLimits(endpoint: endpoint)
        paid = EndpointHost(endpoint: endpoint, model: endpoint.models[0], key: EndpointKey(key), limits: limits,
                            checks: nil)
        let scheduler = await Scheduler.with([own])
        self.scheduler = scheduler
        await scheduler.add(paid)
        await paid.start()
        await scheduler.refresh()
        gateway = Gateway(scheduler: scheduler, token: nil)
        let service = HostService(scheduler: scheduler, hostIDs: [ConfluxNode.localHostID, paid.id])
        let recorder = recorder
        server = HTTPServer(onlyFromThisProcess: true) { request in
            let response = await service.handle(request)
            recorder.record(response)
            return response
        }
        let port = try await server.start(port: 0)
        base = URL(string: "http://127.0.0.1:\(port)")!
    }

    /// Every answer its host service gave, headers and body.
    var sent: [String] { recorder.all }
    var link: FixedLink { FixedLink(base: base) }
    func stop() { server.stop() }
}

/// Another device's gateway, using the sharing Mac's hosts as a peer's,
/// with a model of its own.
struct PeerGateway {
    let scheduler: Scheduler
    let gateway: Gateway
    let hosts: PeerHosts
    let peerID: String

    init(_ mac: SharingMac, own: [FakeHost] = [], endpointID: String = String(repeating: "cd", count: 32)) async {
        scheduler = await Scheduler.with(own)
        gateway = Gateway(scheduler: scheduler, token: nil)
        hosts = PeerHosts(endpointID: endpointID, link: mac.link, scheduler: scheduler)
        peerID = RemoteHost.id(endpointID, mac.paid.id)
        await hosts.start(every: .milliseconds(100))
    }

    /// Waits until the shared endpoint's model is in its scheduler.
    func sees(_ modelID: String) async -> Bool {
        await eventually {
            await scheduler.snapshot().hosts.contains { $0.id == peerID && $0.model?.id == modelID }
        }
    }

    var paid: HostSnapshot? { get async { await scheduler.snapshot().hosts.first { $0.id == peerID } } }

    func stop() async { await hosts.stop() }
}

func postChat(_ gateway: Gateway, _ body: Data, timeout: Int = 10) async -> HTTPResponse {
    await gateway.handle(HTTPRequest(method: "POST", path: "/v1/chat/completions",
                                     headers: [(ContractHeader.timeout, String(timeout))], body: body))
}

/// Sharing a paid endpoint with the owner's devices: one more host in
/// `/conflux/0/host`, forwarded from the Mac that holds the key, its limits
/// counted there for every gateway (docs/design.md, *This Mac only, or
/// shared*). No test reaches a real provider.
@Suite(.serialized) struct EndpointSharingTests {
    @Test func anEndpointIsThisMacOnlyUnlessItsOwnerSharesIt() throws {
        let endpoint = testEndpoint("https://example.invalid/v1/chat/completions")
        #expect(endpoint.thisMacOnly && !endpoint.shared)
        let written = Data(#"{"url": "https://example.invalid/v1", "requests_per_minute": 1, "requests_per_day": 1}"#.utf8)
        #expect(try JSONDecoder().decode(Endpoint.self, from: written).shared == false)
        var shared = endpoint
        shared.shared = true
        #expect(!shared.thisMacOnly)
        #expect(shared.problem == nil)
        let saved = try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(shared))
        #expect(saved.shared && saved == shared)
    }

    /// Done when, first part: a peer's gateway sends a request to the
    /// endpoint another Mac shares, as its backstop.
    @Test func aPeersGatewayBackstopsOntoTheSharedEndpoint() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url))
        defer { mac.stop() }
        let peer = await PeerGateway(mac, own: [PaidSchedulingTests.declining()])
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))

        // Paid and remote, a backstop by default, on no hardware.
        let paid = try #require(await peer.paid)
        #expect(paid.model?.paid == true && paid.model?.remote == true && paid.model?.answers == .backstop)
        #expect(paid.hardware == nil)
        let listed = try #require(json(await peer.gateway.models().body)["data"] as? [[String: Any]])
        let entry = try #require(listed.first { $0["id"] as? String == "paid/up-model" })
        let conflux = try #require(entry["conflux"] as? [String: Any])
        #expect(conflux["paid"] as? Bool == true && conflux["answers"] as? String == "backstop")

        // The peer's model declines; the shared endpoint answers, as a
        // backstop, saying why.
        let response = await postChat(peer.gateway, PaidSchedulingTests.describe("any+image-description"))
        #expect(response.status == 200)
        #expect(response.header(ContractHeader.backstop) == "declined")
        #expect(json(response.body)["model"] as? String == "paid/up-model")
        #expect((json(response.body)["system_fingerprint"] as? String)?.hasPrefix("remote:paid/") == true)
        #expect(upstream.requests.count == 1)
        #expect(json(try #require(upstream.requests.first).body)["model"] as? String == "up-model")
        // Run on the Mac that shares it, and counted there.
        #expect(await mac.scheduler.snapshot().hosts.first { $0.id == mac.paid.id }?.completed == 1)
        #expect(await peer.paid?.backstop == BackstopCounts(declined: 1))
        #expect(mac.own.callCount == 0)
    }

    /// Done when, second part: the key stays on the Mac that holds it,
    /// even when the endpoint echoes it back.
    @Test func theKeyIsAbsentFromEverythingAPeerReceives() async throws {
        let key = fakeKey()
        let upstream = try await Upstream.start { request in
            let sent = request.header("Authorization") ?? ""
            let asked = String(decoding: request.body, as: UTF8.self)
            if asked.contains("echo-200") { return Upstream.chat("you sent \(sent)") }
            if asked.contains("echo-400") { return Upstream.error(400, "bad request from \(sent)") }
            if asked.contains("echo-500") { return Upstream.error(500, "internal error for \(sent)") }
            return Upstream.error(401, "Incorrect API key provided: \(sent)")
        }
        defer { upstream.stop() }
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url), key: key)
        defer { mac.stop() }
        let peer = await PeerGateway(mac)
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))

        var received: [String] = []
        for content in ["echo-200", "echo-400", "echo-500", "refuse"] {
            let body = chatBody(extra: ["messages": [["role": "user", "content": content]]])
            let response = await postChat(peer.gateway, body)
            received.append("\(response.status) \(response.headers) " + String(decoding: response.body, as: UTF8.self))
        }
        #expect(received[0].hasPrefix("200"))
        #expect(received[1].hasPrefix("400"))
        // The key was refused: the host fails, and the peer hears why.
        #expect(await eventually {
            if case .failed(let why) = await peer.paid?.state { return why.contains("refused the key") }
            return false
        })
        let health = try JSONSerialization.data(withJSONObject: Gateway.health(await peer.scheduler.snapshot()))
        received.append(String(decoding: health, as: UTF8.self))
        received.append(String(decoding: await peer.gateway.models().body, as: UTF8.self))
        received.append("\(await peer.scheduler.snapshot())")

        // The endpoint was sent the key each time, and nothing the peer
        // got holds it, nor its end.
        #expect(upstream.requests.count >= 4)
        #expect(upstream.requests.allSatisfy { $0.header("Authorization") == "Bearer \(key)" })
        let everything = (mac.sent + received).joined(separator: "\n")
        #expect(mac.sent.count > 4)
        #expect(everything.contains("<key>"))
        #expect(!everything.contains(key))
        #expect(!everything.contains(String(key.suffix(12))))
    }

    /// A key with `/` and `+`, as base64-style keys have, echoed the way
    /// some JSON encoders write it: `/` as `\/`, or every character as
    /// `\uXXXX`. Neither reaches the peer, in any form.
    @Test func aKeyEchoedEscapedIsTakenOutToo() async throws {
        let key = "conflux/test+key/\(UUID().uuidString)+end"
        let slashed = key.replacingOccurrences(of: "/", with: "\\/")
        let escaped = key.unicodeScalars.map { String(format: "\\u%04x", $0.value) }.joined()
        let upstream = try await Upstream.start { request in
            let asked = String(decoding: request.body, as: UTF8.self)
            func raw(_ status: Int, _ json: String) -> HTTPResponse {
                HTTPResponse(status: status, headers: [("Content-Type", "application/json")], body: Data(json.utf8))
            }
            if asked.contains("slashed-200") {
                return raw(200, #"{"id":"c","object":"chat.completion","model":"up-model-v1","choices":[{"index":0,"#
                    + #""message":{"role":"assistant","content":"you sent \#(slashed)"},"finish_reason":"stop"}]}"#)
            }
            if asked.contains("escaped-200") {
                return raw(200, #"{"id":"c","object":"chat.completion","model":"up-model-v1","choices":[{"index":0,"#
                    + #""message":{"role":"assistant","content":"you sent \#(escaped)"},"finish_reason":"stop"}]}"#)
            }
            if asked.contains("escaped-400") {
                return raw(400, #"{"error":{"message":"bad key \#(escaped)","type":"error"}}"#)
            }
            return HTTPResponse(status: 500, headers: [("Content-Type", "text/plain")],
                                body: Data("internal error for \(slashed)".utf8))
        }
        defer { upstream.stop() }
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url), key: key)
        defer { mac.stop() }
        let peer = await PeerGateway(mac)
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))

        var received: [Data] = []
        for content in ["slashed-200", "escaped-200", "escaped-400", "plain-500"] {
            let response = await postChat(peer.gateway, chatBody(extra: ["messages": [["role": "user", "content": content]]]))
            received.append(response.body)
        }
        #expect(upstream.requests.allSatisfy { $0.header("Authorization") == "Bearer \(key)" })
        let peerText = received.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
        #expect(peerText.contains("<key>"))
        // As sent, and as each body reads once its JSON escapes are undone.
        let decoded = received.compactMap { body -> String? in
            guard let object = try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed),
                  let data = try? JSONSerialization.data(withJSONObject: object,
                                                         options: [.fragmentsAllowed, .withoutEscapingSlashes])
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        #expect(decoded.count >= 3)
        let everything = ([peerText] + mac.sent + decoded).joined(separator: "\n")
        for form in [key, slashed, escaped, String(key.suffix(12))] {
            #expect(!everything.contains(form), "the key reached the peer as \(form)")
        }
    }

    /// Done when, third part: both gateways together stay inside the rate,
    /// a request for `n` choices counting as `n`, and the one that finds it
    /// used answers 429 with when to try again, without counting the host
    /// at fault.
    @Test func twoGatewaysTogetherAreHeldToTheRate() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        // Held, so the bucket doesn't refill while the test runs.
        let clock = HeldClock(holding: Date())
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url, perMinute: 4), clock: clock)
        defer { mac.stop() }
        let peer = await PeerGateway(mac)
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))

        // One from the Mac's own gateway, then two choices and one more
        // from the peer's: the minute's four.
        #expect(await postChat(mac.gateway, chatBody()).status == 200)
        #expect(await postChat(peer.gateway, chatBody(extra: ["n": 2])).status == 200)
        #expect(await postChat(peer.gateway, chatBody()).status == 200)
        #expect(mac.paid.limits.usedToday == 4)

        // Neither gateway sends another, and neither waits past a deadline
        // too short for the next one.
        for gateway in [peer.gateway, mac.gateway, peer.gateway] {
            let started = Date()
            let busy = await postChat(gateway, chatBody(), timeout: 5)
            #expect(busy.status == 429)
            let retryAfter = try #require(busy.header("Retry-After").flatMap(Int.init))
            // Four a minute: the next is allowed fifteen seconds after they
            // were used.
            #expect((10...15).contains(retryAfter), "Retry-After \(retryAfter)")
            #expect(Date().timeIntervalSince(started) < 5, "waited for a request it couldn't make in time")
        }
        #expect(upstream.requests.count == 3)
        #expect(mac.paid.limits.usedToday == 4)

        // The peer's gateway knows the host is limited, and doesn't hold it
        // at fault.
        #expect(await eventually { await peer.paid?.state == .busy })
        let paid = try #require(await peer.paid)
        #expect(paid.failed == 0 && paid.failures.unavailable == 0)
        #expect(await mac.scheduler.snapshot().hosts.first { $0.id == mac.paid.id }?.failed == 0)
    }

    /// A peer that finds the rate used as its request arrives hears when
    /// it's next allowed in the answer itself, and waits for it when that
    /// fits inside its deadline.
    @Test func aPeerWaitsForTheNextAllowedRequestWhenItFits() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let drained = Date().addingTimeInterval(1)
        let clock = HeldClock(holding: drained)
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url, perMinute: 60), clock: clock)
        defer { mac.stop() }
        let peer = await PeerGateway(mac)
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))
        // The minute's requests, used by the Mac at one instant.
        for _ in 0..<60 { #expect(mac.paid.limits.take() == nil) }
        await mac.scheduler.refresh()
        let next = drained.addingTimeInterval(1)
        #expect(await eventually {
            let host = peer.hosts.hosts.first(where: { $0.id == peer.peerID })
            if case .limited(let until, _) = await host?.availability {
                return abs(until.timeIntervalSince(next)) < 1
            }
            return false
        })
        clock.release()

        let response = await postChat(peer.gateway, chatBody(), timeout: 10)
        #expect(response.status == 200)
        #expect(Date() >= next.addingTimeInterval(-0.5))
        #expect(upstream.requests.count == 1)
    }

    /// The daily cap holds across gateways too, and pauses the host for
    /// the day on each, saying why.
    @Test func twoGatewaysTogetherAreHeldToTheDailyCap() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let clock = HeldClock(holding: Date())
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url, perMinute: 100, perDay: 3), clock: clock)
        defer { mac.stop() }
        let peer = await PeerGateway(mac)
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))

        #expect(await postChat(peer.gateway, chatBody()).status == 200)
        #expect(await postChat(mac.gateway, chatBody()).status == 200)
        #expect(await postChat(peer.gateway, chatBody()).status == 200)
        for gateway in [mac.gateway, peer.gateway] {
            let capped = await postChat(gateway, chatBody())
            #expect(capped.status == 429)
            #expect((capped.header("Retry-After").flatMap(Int.init) ?? 0) >= 1)
        }
        #expect(upstream.requests.count == 3)
        #expect(await eventually { await peer.paid?.state == .paused("daily limit reached: 3 requests a day") })
        #expect(await peer.paid?.failed == 0)
    }

    /// Done when, last part: a request that asks for `local` never reaches
    /// a shared endpoint, through the peer's gateway or sent to the host
    /// directly, whatever its model answers.
    @Test func localNeverReachesTheSharedEndpoint() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url, models: [EndpointModel(
            upstreamID: "up-model", capabilities: [.text, .vision], tags: ["image-description"], answers: .any)]))
        defer { mac.stop() }
        let declining = PaidSchedulingTests.declining()
        let peer = await PeerGateway(mac, own: [declining])
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))

        // The peer's own model's refusal, not the shared endpoint.
        let refused = await postChat(peer.gateway, PaidSchedulingTests.describe("any+image-description+local"))
        #expect(refused.status == 400)
        #expect((json(refused.body)["error"] as? [String: Any])?["code"] as? String == "content_filter")
        #expect(declining.callCount == 1)
        for name in ["any+local", "any-vision+local"] {
            let response = await postChat(peer.gateway, chatBody(model: name), timeout: 2)
            #expect(json(response.body)["model"] as? String != "paid/up-model", "\(name) reached the paid model")
        }
        #expect(upstream.requests.isEmpty)

        // Sent to the host itself, as a gateway that knew paid models but
        // not this rule would.
        var request = URLRequest(url: mac.base.appending(path: HostProtocol.completePath))
        request.httpMethod = "POST"
        request.httpBody = chatBody(model: "any+local")
        request.setValue(mac.paid.id, forHTTPHeaderField: HostProtocol.hostHeader)
        request.setValue("deadline", forHTTPHeaderField: HostProtocol.backstopHeader)
        request.setValue(HostProtocol.knows, forHTTPHeaderField: HostProtocol.knowsHeader)
        let (body, answer) = try await URLSession.shared.data(for: request)
        let http = try #require(answer as? HTTPURLResponse)
        #expect(http.statusCode == 400)
        #expect(http.value(forHTTPHeaderField: HostProtocol.outcomeHeader) == "unsuitable")
        #expect((json(body)["error"] as? [String: Any])?["code"] as? String == "local_only")
        #expect(upstream.requests.isEmpty)

        // Without local, it answers.
        #expect(await postChat(peer.gateway, chatBody(model: "any")).status == 200)
        #expect(upstream.requests.count == 1)
    }

    /// A gateway that doesn't say it knows `paid` reads a paid model as a
    /// model like any other, and could send it hedged copies, each billed.
    /// So a shared endpoint is listed, and answers, only to a gateway that
    /// says it knows, as this version's do. The device's own models are
    /// served to every gateway as before.
    @Test func aGatewayThatDoesntKnowPaidModelsNeverSeesTheSharedEndpoint() async throws {
        let upstream = try await Upstream.start()
        defer { upstream.stop() }
        let mac = try await SharingMac(endpoint: testEndpoint(upstream.url, models: [EndpointModel(
            upstreamID: "up-model", capabilities: [.text, .vision], answers: .any)]))
        defer { mac.stop() }

        func status(host: String? = nil, knows: Bool) async throws -> HostStatus {
            var request = URLRequest(url: mac.base.appending(path: HostProtocol.statusPath))
            if let host { request.setValue(host, forHTTPHeaderField: HostProtocol.hostHeader) }
            if knows { request.setValue(HostProtocol.knows, forHTTPHeaderField: HostProtocol.knowsHeader) }
            let (data, _) = try await URLSession.shared.data(for: request)
            return try HostService.decoder.decode(HostStatus.self, from: data)
        }
        // This version's gateways say they know, and see both.
        #expect(try await status(knows: true).hosts == [ConfluxNode.localHostID, mac.paid.id])
        #expect(try await status(host: mac.paid.id, knows: true).model?.paid == true)
        // One from before sees only the device's own model, and the endpoint
        // as a host the device doesn't serve.
        let before = try await status(knows: false)
        #expect(before.hosts == [ConfluxNode.localHostID])
        #expect(before.model?.id == "model-a")
        let hidden = try await status(host: mac.paid.id, knows: false)
        #expect(hidden.availability == "offline" && hidden.model == nil)

        // Nor does it reach it, even by its exact ID.
        var request = URLRequest(url: mac.base.appending(path: HostProtocol.completePath))
        request.httpMethod = "POST"
        request.httpBody = chatBody(model: "paid/up-model")
        request.setValue(mac.paid.id, forHTTPHeaderField: HostProtocol.hostHeader)
        let (_, answer) = try await URLSession.shared.data(for: request)
        let http = try #require(answer as? HTTPURLResponse)
        #expect(http.statusCode == 503)
        #expect(http.value(forHTTPHeaderField: HostProtocol.outcomeHeader) == "unavailable")
        #expect(upstream.requests.isEmpty)

        // This version's gateway, through PeerHosts, sends the header and
        // reaches it.
        let peer = await PeerGateway(mac)
        defer { Task { await peer.stop() } }
        #expect(await peer.sees("paid/up-model"))
        #expect(await postChat(peer.gateway, chatBody(model: "paid/up-model")).status == 200)
        #expect(upstream.requests.count == 1)
    }
}
#endif
