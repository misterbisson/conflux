import Foundation

/// A name a request can send that floats over the owner's models, `any` or
/// `any+<tag>`, with the models it reaches and what every one of them
/// guarantees, for `groups` in `/v1/models` (docs/design.md, What `any`
/// promises).
public struct ModelGroup: Sendable, Equatable {
    /// As a request names it: `any`, or `any+<tag>`.
    public let id: String
    /// The tag, or nil for `any`.
    public let tag: String?
    /// The models a request naming it reaches, backstops included, by ID.
    public let members: [ModelInfo]

    /// The group a request with this name reaches among these models,
    /// matched as the scheduler matches it (`ModelChoice.Needs.accepts`):
    /// `any` leaves out the models that answer only when asked, a tag
    /// reaches them, and both reach backstops, after every other model.
    init(tag: String?, among models: [ModelInfo]) {
        let id = tag.map { "any+" + $0 } ?? "any"
        self.id = id
        self.tag = tag
        let needs = ModelChoice.Needs(id) ?? ModelChoice.Needs()
        members = models.filter(needs.accepts).sorted { $0.id < $1.id }
    }

    /// One for each name a request can send that reaches a model here: `any`,
    /// then each tag a model carries, the vocabulary's in its order, then the
    /// owner's own, sorted. A name that reaches none isn't listed.
    public static func groups(among models: [ModelInfo]) -> [ModelGroup] {
        let tags = Set(models.flatMap(\.tags))
        let names = [nil] + ModelTag.vocabulary.map(\.id).filter(tags.contains)
            + tags.filter { !ModelTag.isDocumented($0) }.sorted()
        return names.map { ModelGroup(tag: $0, among: models) }.filter { !$0.members.isEmpty }
    }

    /// The members that answer only when no other model the request accepts
    /// can take it.
    public var backstops: [ModelInfo] { members.filter { $0.answers == .backstop } }

    /// Whether some member costs its owner money.
    public var paid: Bool { members.contains(where: \.paid) }

    // What every member guarantees. Each is what a request with that need
    // would find in every member (`RequestNeeds`), so a request the group
    // guarantees is never left out of a member for it.

    /// Every member reads images.
    public var vision: Bool { members.allSatisfy { RequestNeeds(size: RequestSize(images: 1)).accepts($0) } }

    /// Every member takes `tools`.
    public var tools: Bool { members.allSatisfy { RequestNeeds(tools: true).accepts($0) } }

    /// The schema keywords some member can't enforce, sorted: a
    /// `response_format` using none of them is enforced by every member.
    public var unenforced: [String] { Set(members.flatMap(\.unenforced)).sorted() }

    /// No member declines content, as `unfiltered` asks.
    public var unfiltered: Bool { members.allSatisfy { !$0.contentFilter } }

    /// Every member is served on the owner's devices, as `local` asks: none
    /// is a remote endpoint, paid or not.
    public var local: Bool { members.allSatisfy { !$0.remote } }

    /// The smallest context per slot among the members, or nil when one
    /// doesn't say, as a peer from before it was reported doesn't.
    public var contextTokens: Int? {
        let contexts = members.map(\.contextTokens)
        guard !contexts.contains(nil) else { return nil }
        return contexts.compactMap { $0 }.min()
    }

    /// As `/v1/models` lists it.
    var json: [String: Any] {
        var guarantees: [String: Any] = [
            "vision": vision, "tools": tools, "unenforced": unenforced, "unfiltered": unfiltered, "local": local,
        ]
        if let contextTokens { guarantees["context_tokens"] = contextTokens }
        var entry: [String: Any] = [
            "id": id, "members": members.map(\.id), "backstops": backstops.map(\.id), "paid": paid,
            "guarantees": guarantees,
        ]
        if let tag { entry["tag"] = tag }
        return entry
    }
}
