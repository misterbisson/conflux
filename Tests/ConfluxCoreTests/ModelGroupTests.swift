import Foundation
import Testing
@testable import ConfluxCore

/// `groups` in `/v1/models`: each name a request can send that floats, with
/// the models it reaches and what all of them guarantee (docs/design.md,
/// What `any` promises).
@Suite struct ModelGroupTests {
    /// A mesh with Apple's model, a small model that reads images, a large
    /// one held back, a local backstop, a paid endpoint's model, and a model
    /// that isn't serving.
    func mesh() -> [FakeHost] {
        let apple = FakeHost(id: "apple", model: "afm-3-core", contentFilter: true)
        apple.label(tags: ["image-description"], contextTokens: 4096)
        apple.refuse(tools: true, unenforced: ["pattern", "minLength"])
        let small = FakeHost(id: "small", model: "small")
        small.label(tags: ["image-description", "house-style"], contextTokens: 8192)
        small.refuse(unenforced: ["pattern"])
        let large = FakeHost(id: "large", model: "large", capabilities: [.text])
        large.label(tags: ["editorial", "writing"], answers: .asked, contextTokens: 32768)
        let big = FakeHost(id: "big", model: "big")
        big.label(tags: ["editorial"], answers: .backstop, contextTokens: 65536)
        let paid = FakeHost(id: "paid", model: "paid/up-model", capabilities: [.text])
        paid.label(tags: ["writing"], answers: .backstop, contextTokens: 131_072)
        paid.edit { $0.paid = true; $0.remote = true }
        let down = FakeHost(id: "down", model: "down", availability: .failed("self-check failed"))
        down.label(tags: ["code"], contextTokens: 4096)
        return [apple, small, large, big, paid, down]
    }

    func listing(_ hosts: [FakeHost]) async throws -> [String: Any] {
        let gateway = Gateway(scheduler: await Scheduler.with(hosts), token: "t")
        let response = await gateway.handle(HTTPRequest(method: "GET", path: "/v1/models",
                                                        headers: [("Authorization", "Bearer t")], body: Data()))
        #expect(response.status == 200)
        return try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    func groups(_ hosts: [FakeHost]) async throws -> [String: [String: Any]] {
        let entries = try #require(try await listing(hosts)["groups"] as? [[String: Any]])
        return Dictionary(uniqueKeysWithValues: entries.map { ($0["id"] as? String ?? "", $0) })
    }

    @Test func listsAnyThenEachTagServedInOrder() async throws {
        let entries = try #require(try await listing(mesh())["groups"] as? [[String: Any]])
        // The vocabulary's in its order, then the owner's own. `code` only
        // a model that isn't serving carries.
        #expect(entries.map { $0["id"] as? String } == [
            "any", "any+image-description", "any+editorial", "any+writing", "any+house-style",
        ])
        #expect(entries.map { $0["tag"] as? String } == [
            nil, "image-description", "editorial", "writing", "house-style",
        ])
    }

    @Test func anyReachesBackstopsButNotAModelHeldBack() async throws {
        let any = try #require(try await groups(mesh())["any"])
        #expect(any["members"] as? [String] == ["afm-3-core", "big", "paid/up-model", "small"])
        #expect(any["backstops"] as? [String] == ["big", "paid/up-model"])
        #expect(any["paid"] as? Bool == true)
        let guarantees = try #require(any["guarantees"] as? [String: Any])
        #expect(guarantees["vision"] as? Bool == false)
        #expect(guarantees["tools"] as? Bool == false)
        #expect(guarantees["unenforced"] as? [String] == ["minLength", "pattern"])
        #expect(guarantees["unfiltered"] as? Bool == false)
        #expect(guarantees["local"] as? Bool == false)
        #expect(guarantees["context_tokens"] as? Int == 4096)
    }

    @Test func aTagReachesTheModelsHeldBackWithIt() async throws {
        let all = try await groups(mesh())
        let editorial = try #require(all["any+editorial"])
        #expect(editorial["members"] as? [String] == ["big", "large"])
        #expect(editorial["backstops"] as? [String] == ["big"])
        #expect(editorial["paid"] as? Bool == false)
        let guarantees = try #require(editorial["guarantees"] as? [String: Any])
        #expect(guarantees["vision"] as? Bool == false)
        #expect(guarantees["tools"] as? Bool == true)
        #expect(guarantees["unenforced"] as? [String] == [])
        #expect(guarantees["unfiltered"] as? Bool == true)
        #expect(guarantees["local"] as? Bool == true)
        #expect(guarantees["context_tokens"] as? Int == 32768)

        let writing = try #require(all["any+writing"])
        #expect(writing["members"] as? [String] == ["large", "paid/up-model"])
        #expect(writing["backstops"] as? [String] == ["paid/up-model"])
        #expect(writing["paid"] as? Bool == true)
        #expect((writing["guarantees"] as? [String: Any])?["local"] as? Bool == false)
    }

    @Test func anImageTagGuaranteesImagesAndWhatItsWeakestMemberEnforces() async throws {
        let all = try await groups(mesh())
        let description = try #require(all["any+image-description"])
        #expect(description["members"] as? [String] == ["afm-3-core", "small"])
        #expect(description["backstops"] as? [String] == [])
        let guarantees = try #require(description["guarantees"] as? [String: Any])
        #expect(guarantees["vision"] as? Bool == true)
        #expect(guarantees["tools"] as? Bool == false)
        #expect(guarantees["unenforced"] as? [String] == ["minLength", "pattern"])
        #expect(guarantees["unfiltered"] as? Bool == false)
        #expect(guarantees["local"] as? Bool == true)
        #expect(guarantees["context_tokens"] as? Int == 4096)

        let own = try #require(all["any+house-style"])
        #expect(own["members"] as? [String] == ["small"])
        let mine = try #require(own["guarantees"] as? [String: Any])
        #expect(mine["tools"] as? Bool == true && mine["unenforced"] as? [String] == ["pattern"])
        #expect(mine["context_tokens"] as? Int == 8192)
    }

    /// A group's members are what the scheduler places a request naming it
    /// on, backstops last, and no other model.
    @Test func membersAreWhatTheSchedulerReaches() async throws {
        var models: [ModelInfo] = []
        for host in mesh() where await host.availability == .available {
            models.append(try #require(await host.model))
        }
        let groups = ModelGroup.groups(among: models)
        #expect(groups.count == 5)
        for group in groups {
            let choice = ModelChoice(model: group.id, preference: nil)
            let reached = models.filter { choice.place($0, backstops: true) != nil }.map(\.id).sorted()
            #expect(group.members == reached, "\(group.id)")
            let before = models.filter { choice.place($0, backstops: false) != nil }.map(\.id)
            #expect(Set(group.members).subtracting(before) == Set(group.backstops), "\(group.id)")
        }
    }

    @Test func noContextWhenAMemberDoesntSayOne() async throws {
        let known = FakeHost(id: "known", model: "known")
        known.label(contextTokens: 4096)
        // A peer from before contexts were reported.
        let peer = FakeHost(id: "peer", model: "peer")
        let any = try #require(try await groups([known, peer])["any"])
        #expect(any["members"] as? [String] == ["known", "peer"])
        let guarantees = try #require(any["guarantees"] as? [String: Any])
        #expect(guarantees["context_tokens"] == nil)
        #expect(guarantees["vision"] as? Bool == true && guarantees["local"] as? Bool == true)
    }

    @Test func noGroupReachesNothing() async throws {
        // Held back, so `any` reaches nothing, and is left out.
        let large = FakeHost(id: "large", model: "large")
        large.label(tags: ["editorial"], answers: .asked)
        #expect(try await groups([large]).keys.sorted() == ["any+editorial"])
        // Nothing serving: no groups, but still the field.
        let down = FakeHost(id: "down", model: "down", availability: .failed("self-check failed"))
        let entries = try #require(try await listing([down])["groups"] as? [[String: Any]])
        #expect(entries.isEmpty)
    }

    /// Two hosts serving one model, labelled differently, are each matched
    /// on their own labels, as the scheduler matches them.
    @Test func oneModelOnTwoHostsIsMatchedOnEach() async throws {
        let mac = FakeHost(id: "mac", model: "afm-3-core", contentFilter: true)
        mac.label(tags: ["image-description"], answers: .backstop, contextTokens: 8192)
        let ipad = FakeHost(id: "ipad", model: "afm-3-core", contentFilter: true)
        ipad.label(contextTokens: 4096)
        ipad.refuse(tools: true)
        for order in [[mac, ipad], [ipad, mac]] {
            let all = try await groups(order)
            let any = try #require(all["any"])
            #expect(any["members"] as? [String] == ["afm-3-core"])
            // The iPad's answers any, so it isn't a backstop there.
            #expect(any["backstops"] as? [String] == [])
            let guarantees = try #require(any["guarantees"] as? [String: Any])
            #expect(guarantees["context_tokens"] as? Int == 4096)
            #expect(guarantees["tools"] as? Bool == false)
            // Only the Mac's carries the tag: the iPad's isn't reached.
            let description = try #require(all["any+image-description"])
            #expect(description["members"] as? [String] == ["afm-3-core"])
            #expect(description["backstops"] as? [String] == ["afm-3-core"])
            let tagged = try #require(description["guarantees"] as? [String: Any])
            #expect(tagged["context_tokens"] as? Int == 8192)
            #expect(tagged["tools"] as? Bool == true)
        }
        // A backstop on every host it's reached on is one.
        ipad.label(answers: .backstop, contextTokens: 4096)
        #expect(try await groups([mac, ipad])["any"]?["backstops"] as? [String] == ["afm-3-core"])
    }

    /// A member out of service for now, at its rate or paused, stays in
    /// its groups, so a group doesn't promise more for a minute.
    @Test func aMemberOutOfServiceForNowStays() async throws {
        let small = FakeHost(id: "small", model: "small")
        small.label(contextTokens: 8192)
        let paid = FakeHost(id: "paid", model: "paid/up-model", capabilities: [.text],
                            availability: .limited(until: Date().addingTimeInterval(30), "at its rate"))
        paid.label(answers: .backstop, contextTokens: 131_072)
        paid.edit { $0.paid = true; $0.remote = true }
        let paused = FakeHost(id: "paused", model: "paused", availability: .paused("memory pressure"))
        paused.label(contextTokens: 2048)
        let down = FakeHost(id: "down", model: "down", availability: .failed("self-check failed"))
        down.label(contextTokens: 1024)
        let any = try #require(try await groups([small, paid, paused, down])["any"])
        #expect(any["members"] as? [String] == ["paid/up-model", "paused", "small"])
        #expect(any["backstops"] as? [String] == ["paid/up-model"])
        #expect(any["paid"] as? Bool == true)
        let guarantees = try #require(any["guarantees"] as? [String: Any])
        #expect(guarantees["local"] as? Bool == false)
        #expect(guarantees["context_tokens"] as? Int == 2048)
    }

    /// A tag a request can't name, from a peer that doesn't hold to the
    /// rules, or a fact's name, gets no group.
    @Test func noGroupForATagARequestCantName() async throws {
        let peer = FakeHost(id: "peer", model: "peer")
        peer.edit { $0.tags = ["Not A Tag", "local", "vision", "writing"] }
        #expect(try await groups([peer]).keys.sorted() == ["any", "any+writing"])
    }
}
