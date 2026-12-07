import Foundation

/// What a host serves: one model artifact, run by one runtime.
public struct ModelInfo: Sendable, Equatable, Codable {
    /// The artifact's ID, as clients name it in `model` and as responses
    /// report it. For a GGUF file, its name without the extension.
    public var id: String
    public var capabilities: Set<Capability>
    /// Runtime, runtime version, and a hash of the artifact's files.
    public var fingerprint: String
    /// The longest image side worth sending. Larger images cost transfer time
    /// and give the model nothing.
    public var maxImageDimension: Int?
    /// Whether the model's runtime declines some content, as Apple's
    /// on-device model's guardrails do, answering `content_filter`. Clients
    /// that send such content can leave these models out.
    public var contentFilter: Bool
    /// Tokens of context each slot holds, when the host says. Nil from peers
    /// from before it was reported, which no `context-<N>k` request reaches.
    public var contextTokens: Int?
    /// The work the owner trusts the model with (`ModelTag`), sorted. Image
    /// tags only on a model that reads images.
    public var tags: [String]
    /// When it answers a request that doesn't name its exact ID, as its
    /// owner says (`Answers`).
    public var answers: Answers
    /// Whether its runtime refuses requests that send `tools`, as Apple's
    /// model's session, built with none, does (`RequestNeeds`).
    public var refusesTools: Bool
    /// The JSON Schema keywords its runtime can't enforce in a
    /// `response_format` schema, sorted, so a request whose schema uses one
    /// goes to another model (`RequestNeeds`).
    public var unenforced: [String]
    /// Whether every request to it costs its owner money: a model on a paid
    /// endpoint (`EndpointHost`). The scheduler sends it no request ahead
    /// and no hedged copy, and leaves it out of the mesh's utilization and
    /// idle-with-work.
    public var paid: Bool
    /// Whether a request to it leaves the owner's devices, and its
    /// fingerprint is the provider's word, which conflux can't check. A
    /// request for `local` never reaches it.
    public var remote: Bool

    public enum Capability: String, Sendable, Codable, CaseIterable {
        case text, vision
    }

    public init(id: String, capabilities: Set<Capability>, fingerprint: String, maxImageDimension: Int? = nil,
                contentFilter: Bool = false, contextTokens: Int? = nil, tags: [String] = [],
                answers: Answers = .any, refusesTools: Bool = false, unenforced: [String] = [],
                paid: Bool = false, remote: Bool = false) {
        self.id = id
        self.capabilities = capabilities
        self.fingerprint = fingerprint
        self.maxImageDimension = maxImageDimension
        self.contentFilter = contentFilter
        self.contextTokens = contextTokens
        self.tags = tags
        self.answers = answers
        self.refusesTools = refusesTools
        self.unenforced = Set(unenforced).sorted()
        self.paid = paid
        self.remote = remote
    }

    enum CodingKeys: String, CodingKey {
        case id, capabilities, fingerprint, maxImageDimension, contentFilter, contextTokens, tags, answers
        case onlyWhenAsked
        case refusesTools, unenforced
        case paid, remote
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        capabilities = try container.decode(Set<Capability>.self, forKey: .capabilities)
        fingerprint = try container.decode(String.self, forKey: .fingerprint)
        maxImageDimension = try container.decodeIfPresent(Int.self, forKey: .maxImageDimension)
        // A peer from before this was reported filters content only if it
        // serves Apple's model, which it named by the alias.
        contentFilter = try container.decodeIfPresent(Bool.self, forKey: .contentFilter)
            ?? (id == AppleModelHost.alias)
        contextTokens = try container.decodeIfPresent(Int.self, forKey: .contextTokens)
        // A peer from before tags has none, and holds nothing back.
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        answers = Answers(try container.decodeIfPresent(String.self, forKey: .answers),
                          onlyWhenAsked: try container.decodeIfPresent(Bool.self, forKey: .onlyWhenAsked) ?? false)
        // A peer from before these were reported says nothing, and is taken
        // to accept tools and every schema, as it was.
        refusesTools = try container.decodeIfPresent(Bool.self, forKey: .refusesTools) ?? false
        unenforced = Set(try container.decodeIfPresent([String].self, forKey: .unenforced) ?? []).sorted()
        paid = try container.decodeIfPresent(Bool.self, forKey: .paid) ?? false
        remote = try container.decodeIfPresent(Bool.self, forKey: .remote) ?? false
    }

    /// Leaves out tags when there are none, and `answers` when it's `any`,
    /// so a model the owner hasn't labelled reads as it did before them. So
    /// too refusing tools, and what its runtime can't enforce. A model that
    /// answers only when asked, or as a backstop, also says
    /// `only_when_asked`, so a gateway from before backstops leaves it out of
    /// `any`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(capabilities, forKey: .capabilities)
        try container.encode(fingerprint, forKey: .fingerprint)
        try container.encodeIfPresent(maxImageDimension, forKey: .maxImageDimension)
        try container.encode(contentFilter, forKey: .contentFilter)
        try container.encodeIfPresent(contextTokens, forKey: .contextTokens)
        if !tags.isEmpty { try container.encode(tags, forKey: .tags) }
        if answers != .any { try container.encode(answers.rawValue, forKey: .answers) }
        if answers.heldBack { try container.encode(true, forKey: .onlyWhenAsked) }
        if refusesTools { try container.encode(refusesTools, forKey: .refusesTools) }
        if !unenforced.isEmpty { try container.encode(unenforced, forKey: .unenforced) }
        if paid { try container.encode(paid, forKey: .paid) }
        if remote { try container.encode(remote, forKey: .remote) }
    }

    /// The same model, labelled as its owner says.
    public func labelled(_ labels: ModelLabels) -> ModelInfo {
        var model = self
        model.tags = labels.tags.filter { !ModelTag.needsVision($0) || capabilities.contains(.vision) }
        model.answers = labels.answers
        return model
    }
}

/// When a model answers a request that doesn't name its exact ID, as its
/// owner says (docs/design.md, What `any` promises).
public enum Answers: String, Sendable, Codable, CaseIterable, Identifiable {
    /// Every request whose terms it meets.
    case any
    /// Requests naming it or one of its tags: never `any`, nor a request
    /// for facts alone.
    case asked
    /// Requests whose terms it meets, but only when no other host the
    /// request accepts can take it: every other declined it, none is
    /// serving, or waiting for one would miss the request's deadline.
    case backstop

    public var id: String { rawValue }

    /// From what a peer or saved settings say: `answers`, or, from before
    /// it, whether the model was held back, which is `asked`. A value from a
    /// newer version that this one doesn't know is taken as held back, if it
    /// says so, so it answers no more than its owner meant.
    public init(_ name: String?, onlyWhenAsked: Bool) {
        self = name.flatMap(Answers.init(rawValue:)) ?? (onlyWhenAsked ? .asked : .any)
    }

    /// Whether a gateway from before backstops, which knows only holding
    /// back, should leave it out of `any`: `only_when_asked`.
    public var heldBack: Bool { self != .any }

    /// In a few words, as `conflux serve` and the README say it.
    public var summary: String {
        switch self {
        case .any: "any"
        case .asked: "only when asked for"
        case .backstop: "as a backstop"
        }
    }
}

/// The work a model is trusted with, as its owner says: the documented
/// vocabulary, which means the same in every mesh, and tags of the owner's
/// own (docs/design.md, Capabilities and tags).
public enum ModelTag {
    public struct Documented: Sendable, Identifiable, Equatable {
        public let id: String
        /// What a client can rely on a model with the tag to do.
        public let promise: String
        /// Whether it applies only to a model that reads images.
        public let needsVision: Bool
    }

    /// In the order the app shows them.
    public static let vocabulary: [Documented] = [
        Documented(id: "image-description",
                   promise: "Say accurately what an image shows, in plain words: subjects, actions, arrangement, faces, text",
                   needsVision: true),
        Documented(id: "image-critique",
                   promise: "Judge how an image works, not only what's in it: composition, light, mood, and which of several is strongest",
                   needsVision: true),
        Documented(id: "editorial", promise: "Choose, order and cut among many items toward a goal, and say why",
                   needsVision: false),
        Documented(id: "writing", promise: "Write prose with a voice, for people to read", needsVision: false),
        Documented(id: "reasoning", promise: "Work through multi-step problems, plans and analysis",
                   needsVision: false),
        Documented(id: "code", promise: "Write and review code", needsVision: false),
        Documented(id: "tools", promise: "Choose and call tools reliably", needsVision: false),
    ]

    /// The terms that aren't tags: what conflux reads for itself.
    static let facts: Set<String> = ["any", "text", "vision", "unfiltered", "local"]

    public static func isDocumented(_ tag: String) -> Bool { vocabulary.contains { $0.id == tag } }

    /// Whether the tag applies only to a model that reads images.
    public static func needsVision(_ tag: String) -> Bool {
        vocabulary.first { $0.id == tag }?.needsVision ?? false
    }

    /// Why a tag the owner typed can't be one of their own, or nil if it
    /// can: lowercase letters, digits and hyphens, starting with a letter,
    /// and not a fact's name or one of the vocabulary's.
    public static func problem(withCustom tag: String) -> String? {
        if tag.isEmpty { return "Type a tag first." }
        if tag.count > 32 { return "Use 32 characters at most." }
        guard let first = tag.unicodeScalars.first, ("a"..."z").contains(first),
              tag.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
        else { return "Use lowercase letters, digits and hyphens, starting with a letter." }
        if facts.contains(tag) || tag.hasPrefix("context-") { return "conflux uses that name itself." }
        if isDocumented(tag) { return "That's one of the tags above." }
        return nil
    }

    /// Whether a tag is well formed, documented or the owner's own.
    public static func isValid(_ tag: String) -> Bool {
        isDocumented(tag) || problem(withCustom: tag) == nil
    }
}

/// What the owner says about a model: the work it's trusted with, and
/// when it answers.
public struct ModelLabels: Sendable, Equatable, Codable {
    /// Lowercased, well formed, each once, sorted.
    public let tags: [String]
    public let answers: Answers

    public init(tags: [String] = [], answers: Answers = .any) {
        self.tags = Set(tags.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
            .filter(ModelTag.isValid).sorted()
        self.answers = answers
    }

    enum CodingKeys: String, CodingKey { case tags, answers, onlyWhenAsked }

    /// Settings edited by hand are held to the same rules, and settings
    /// saved before `answers` hold a model back as `asked`.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tags: try values.decodeIfPresent([String].self, forKey: .tags) ?? [],
                  answers: Answers(try values.decodeIfPresent(String.self, forKey: .answers),
                                   onlyWhenAsked: try values.decodeIfPresent(Bool.self, forKey: .onlyWhenAsked)
                                       ?? false))
    }

    /// Writes `onlyWhenAsked` too, for a model held back or a backstop, so
    /// a version from before `answers` still holds it back.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(tags, forKey: .tags)
        if answers != .any { try values.encode(answers.rawValue, forKey: .answers) }
        if answers.heldBack { try values.encode(true, forKey: .onlyWhenAsked) }
    }

    /// The same, with a tag added or taken away.
    public func with(_ tag: String, _ on: Bool) -> ModelLabels {
        ModelLabels(tags: on ? tags + [tag] : tags.filter { $0 != tag }, answers: answers)
    }

    /// The same, answering as given.
    public func answering(_ answers: Answers) -> ModelLabels {
        ModelLabels(tags: tags, answers: answers)
    }

    /// What a model is labelled before its owner says: Apple's model, kept
    /// under its alias, by conflux, any other with nothing.
    public static func defaults(for modelID: String) -> ModelLabels {
        modelID == AppleModelHost.alias ? AppleModelHost.defaultLabels : ModelLabels()
    }
}

/// Which models a request accepts, from its `model` field and its
/// `Conflux-Models` header (docs/clients.md).
public struct ModelChoice: Sendable, Equatable {
    public enum Option: Sendable, Equatable {
        case exact(String)
        /// Any model with what the request needs.
        case needs(Needs)

        /// Any model that answers requests for any model.
        public static let any = Option.needs(Needs())
        public static func capability(_ capability: ModelInfo.Capability) -> Option {
            .needs(Needs(vision: capability == .vision))
        }
        /// A model with no content filter, and with the capability if one is
        /// given.
        public static func unfiltered(_ capability: ModelInfo.Capability?) -> Option {
            .needs(Needs(vision: capability == .vision, unfiltered: true))
        }

        /// `apple-on-device` names Apple's model on any device, whichever
        /// one it runs (`AppleModelHost.alias`).
        public func accepts(_ model: ModelInfo) -> Bool {
            switch self {
            case .exact(let id): id == model.id || (id == AppleModelHost.alias && AppleModelHost.isApple(model))
            case .needs(let needs): needs.accepts(model)
            }
        }

        var isExact: Bool {
            if case .exact = self { true } else { false }
        }

        /// As a client would write it.
        public var name: String {
            switch self {
            case .exact(let id): id
            case .needs(let needs): needs.name
            }
        }
    }

    /// What a request needs of a model, from `any` and the terms joined to
    /// it with `+`: facts conflux reads for itself, and tags.
    public struct Needs: Sendable, Equatable, Hashable {
        public var vision: Bool
        public var unfiltered: Bool
        /// Only a model served on the owner's devices: never a remote
        /// endpoint, paid or not.
        public var local: Bool
        /// The fewest tokens of context per slot.
        public var contextTokens: Int?
        public var tags: Set<String>

        public init(vision: Bool = false, unfiltered: Bool = false, local: Bool = false, contextTokens: Int? = nil,
                    tags: Set<String> = []) {
            self.vision = vision
            self.unfiltered = unfiltered
            self.local = local
            self.contextTokens = contextTokens
            self.tags = tags
        }

        /// From `any`, an `any-` alias, or either with terms joined with
        /// `+`. Nil for anything else, which names a model.
        public init?(_ name: String) {
            let terms = name.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            switch terms[0] {
            case "any": self.init()
            case "any-vision": self.init(vision: true)
            case "any-unfiltered": self.init(unfiltered: true)
            case "any-vision-unfiltered": self.init(vision: true, unfiltered: true)
            default: return nil
            }
            for term in terms.dropFirst() {
                switch term {
                case "text": break
                case "vision": vision = true
                case "unfiltered": unfiltered = true
                case "local": local = true
                case _ where term.hasPrefix("context-"):
                    guard term.hasSuffix("k"), let thousands = Int(term.dropFirst(8).dropLast()), thousands > 0
                    else { return nil }
                    contextTokens = max(contextTokens ?? 0, thousands * 1024)
                default:
                    guard ModelTag.isValid(term) else { return nil }
                    tags.insert(term)
                    if ModelTag.needsVision(term) { vision = true }
                }
            }
        }

        /// A model held back answers only a request naming one of its tags.
        /// A backstop matches as any model does: the scheduler decides when
        /// it may take the request (`ModelChoice.place`). A paid model is
        /// matched by its own setting, as any other, a backstop unless its
        /// owner says otherwise; `local` is never met by a remote one.
        public func accepts(_ model: ModelInfo) -> Bool {
            if model.answers == .asked, tags.isDisjoint(with: model.tags) { return false }
            if vision, !model.capabilities.contains(.vision) { return false }
            if unfiltered, model.contentFilter { return false }
            if local, model.remote { return false }
            if let contextTokens, (model.contextTokens ?? 0) < contextTokens { return false }
            return tags.isSubset(of: model.tags)
        }

        /// The shortest way to write it: an alias where there is one, then
        /// the rest, sorted.
        public var name: String {
            var rest: [String] = []
            if let contextTokens { rest.append("context-\((contextTokens + 1023) / 1024)k") }
            rest += tags.sorted()
            guard !rest.isEmpty || local else {
                return (["any"] + (vision ? ["vision"] : []) + (unfiltered ? ["unfiltered"] : []))
                    .joined(separator: "-")
            }
            var facts: [String] = []
            if vision, !tags.contains(where: ModelTag.needsVision) { facts.append("vision") }
            if unfiltered { facts.append("unfiltered") }
            if local { facts.append("local") }
            return (["any"] + facts + rest).joined(separator: "+")
        }
    }

    /// In the client's order of preference.
    public var options: [Option]
    /// What the request's body needs, which narrows every option.
    public var requires: RequestNeeds

    public init(options: [Option], requires: RequestNeeds = RequestNeeds()) {
        self.options = options
        self.requires = requires
    }

    /// The same, narrowed to models that can take a request with this body.
    public func requiring(_ needs: RequestNeeds) -> ModelChoice {
        ModelChoice(options: options, requires: needs)
    }

    /// `Conflux-Models` wins when present. Otherwise `model`, where an empty
    /// or missing value accepts any model.
    public init(model: String?, preference: String?) {
        let names: [String]
        if let preference, !preference.trimmingCharacters(in: .whitespaces).isEmpty {
            names = preference.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else if let model, !model.isEmpty {
            names = [model]
        } else {
            names = ["any"]
        }
        options = names.map { name in Needs(name).map(Option.needs) ?? .exact(name) }
        requires = RequestNeeds()
    }

    /// The position of the first option this model satisfies, or nil if none
    /// does or it can't take what the body needs. Lower is more preferred.
    public func rank(_ model: ModelInfo) -> Int? {
        guard requires.accepts(model) else { return nil }
        return named(model)
    }

    /// As `rank`, by the options alone, whatever the body needs.
    public func named(_ model: ModelInfo) -> Int? {
        options.firstIndex { $0.accepts(model) }
    }

    /// Where the scheduler places a model among the options, lower first:
    /// by `rank`, except a backstop. An option naming a backstop's exact ID
    /// reaches it as any model. Otherwise it's reached only when
    /// `backstops` allows, and then after every model that isn't one, in
    /// the client's order (docs/design.md, What `any` promises).
    public func place(_ model: ModelInfo, backstops: Bool) -> Int? {
        guard requires.accepts(model) else { return nil }
        guard model.answers == .backstop else { return named(model) }
        if let exact = options.firstIndex(where: { $0.isExact && $0.accepts(model) }) { return exact }
        return backstops ? named(model).map { options.count + $0 } : nil
    }

    /// Whether an option names this model by its exact ID.
    public func namesExactly(_ model: ModelInfo) -> Bool {
        options.contains { $0.isExact && $0.accepts(model) }
    }
}
