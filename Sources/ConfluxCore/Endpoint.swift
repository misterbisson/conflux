import Foundation

/// A paid, OpenAI-compatible API its owner added, as saved: where it is,
/// what's added to every request, its limits, and the models the owner
/// enabled (docs/design.md, *Paid endpoints*).
///
/// A preset only fills in defaults. Once saved, an endpoint is its URL, its
/// fields and its models, whichever preset made it.
public struct Endpoint: Sendable, Equatable, Codable, Identifiable {
    public enum Preset: String, Sendable, Codable, CaseIterable, Identifiable {
        /// Amazon Bedrock's OpenAI-compatible endpoint, Mantle.
        case bedrockMantle = "bedrock-mantle"
        case openRouter = "openrouter"
        /// Any URL, with a key or none: a proxy on loopback, say.
        case custom

        public var id: Self { self }

        public var title: String {
            switch self {
            case .bedrockMantle: "Amazon Bedrock"
            case .openRouter: "OpenRouter"
            case .custom: "Custom"
            }
        }

        /// The name an endpoint takes from its preset, which its models'
        /// IDs start with.
        public var defaultName: String {
            switch self {
            case .bedrockMantle: "bedrock"
            case .openRouter: "openrouter"
            case .custom: "custom"
            }
        }
    }

    /// Names the key in the keychain, so renaming an endpoint keeps it.
    public var id: UUID
    /// The start of its models' IDs, `<name>/<upstream ID>`: lowercase
    /// letters, digits and hyphens.
    public var name: String
    public var preset: Preset
    /// The whole path requests are sent to, not a base.
    public var url: String
    /// Added to every request, the request's own fields kept.
    public var fields: [String: JSONValue]
    /// The rate, in requests per minute. Required: there's no unlimited.
    public var requestsPerMinute: Int
    /// The daily cap, in requests per day, reset at local midnight.
    public var requestsPerDay: Int
    /// How many requests each of its models runs at once. Nil works it out
    /// from the rate and the model's typical time.
    public var slots: Int?
    /// Only this Mac's gateway uses it, as it does unless its owner shares
    /// it. Shared, it's one more host this Mac serves its peers' gateways,
    /// which send it requests that this Mac forwards: the key stays here,
    /// and its limits count every gateway's requests together.
    public var thisMacOnly: Bool
    /// Whether requests carry a bearer key. A custom endpoint, such as a
    /// proxy on loopback, may take none.
    public var usesKey: Bool
    /// Where `conflux serve` reads the key, in a file only the user can
    /// read. The app keeps keys in the keychain instead.
    public var keyFile: String?
    public var models: [EndpointModel]

    public init(id: UUID = UUID(), name: String, preset: Preset, url: String, fields: [String: JSONValue] = [:],
                requestsPerMinute: Int, requestsPerDay: Int, slots: Int? = nil, thisMacOnly: Bool = true,
                usesKey: Bool = true, keyFile: String? = nil, models: [EndpointModel] = []) {
        self.id = id
        self.name = name
        self.preset = preset
        self.url = url
        self.fields = fields
        self.requestsPerMinute = requestsPerMinute
        self.requestsPerDay = requestsPerDay
        self.slots = slots
        self.thisMacOnly = thisMacOnly
        self.usesKey = usesKey
        self.keyFile = keyFile
        self.models = models
    }

    /// Shared with the owner's other devices: the opposite of `thisMacOnly`.
    public var shared: Bool {
        get { !thisMacOnly }
        set { thisMacOnly = !newValue }
    }

    // MARK: Presets

    public enum ServiceTier: String, Sendable, CaseIterable, Identifiable {
        case flex, `default`, priority
        public var id: Self { self }
    }

    public static func bedrockURL(region: String) -> String {
        "https://bedrock-mantle.\(region).api.aws/openai/v1/chat/completions"
    }

    public static let openRouterURL = "https://openrouter.ai/api/v1/chat/completions"

    /// Amazon Bedrock through Mantle, in a region, at a service tier.
    public static func bedrock(region: String, serviceTier: ServiceTier = .default, requestsPerMinute: Int,
                               requestsPerDay: Int, models: [EndpointModel] = []) -> Endpoint {
        Endpoint(name: Preset.bedrockMantle.defaultName, preset: .bedrockMantle, url: bedrockURL(region: region),
                 fields: ["service_tier": .string(serviceTier.rawValue)], requestsPerMinute: requestsPerMinute,
                 requestsPerDay: requestsPerDay, models: models)
    }

    /// OpenRouter, sending a request only to providers that support every
    /// parameter it sends, and, given `order`, only to those providers.
    public static func openRouter(order: [String] = [], requestsPerMinute: Int, requestsPerDay: Int,
                                  models: [EndpointModel] = []) -> Endpoint {
        Endpoint(name: Preset.openRouter.defaultName, preset: .openRouter, url: openRouterURL,
                 fields: ["provider": openRouterProvider(order: order)], requestsPerMinute: requestsPerMinute,
                 requestsPerDay: requestsPerDay, models: models)
    }

    /// `provider` for OpenRouter: `require_parameters`, and pinning when
    /// providers are named, so results stay comparable.
    public static func openRouterProvider(order: [String]) -> JSONValue {
        var provider: [String: JSONValue] = ["require_parameters": .bool(true)]
        if !order.isEmpty {
            provider["order"] = .array(order.map(JSONValue.string))
            provider["allow_fallbacks"] = .bool(false)
        }
        return .object(provider)
    }

    public static func custom(url: String, usesKey: Bool, requestsPerMinute: Int, requestsPerDay: Int,
                              models: [EndpointModel] = []) -> Endpoint {
        Endpoint(name: Preset.custom.defaultName, preset: .custom, url: url, requestsPerMinute: requestsPerMinute,
                 requestsPerDay: requestsPerDay, usesKey: usesKey, models: models)
    }

    /// The region in a Bedrock Mantle URL, for the editor.
    public var bedrockRegion: String? {
        guard let host = URL(string: url)?.host(), host.hasPrefix("bedrock-mantle."), host.hasSuffix(".api.aws")
        else { return nil }
        return String(host.dropFirst("bedrock-mantle.".count).dropLast(".api.aws".count))
    }

    // MARK: Checks

    /// What's wrong with it, in words, or nil when it can be served.
    public var problem: String? {
        if let problem = Self.problem(withName: name) { return problem }
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(), parsed.host() != nil else {
            return "\(name): the URL isn't one"
        }
        if scheme != "https" && !(scheme == "http" && Self.isLoopback(parsed)) {
            return "\(name): use https, or http only on loopback"
        }
        if requestsPerMinute < 1 { return "\(name): set a rate of at least one request a minute" }
        if requestsPerDay < 1 { return "\(name): set a daily cap of at least one request" }
        if let slots, slots < 1 { return "\(name): set at least one slot, or none to work them out" }
        var seen: Set<String> = []
        for model in models {
            if model.upstreamID.trimmingCharacters(in: .whitespaces).isEmpty { return "\(name): a model has no ID" }
            if !seen.insert(model.upstreamID).inserted { return "\(name): \(model.upstreamID) is listed twice" }
        }
        return nil
    }

    /// Why a name can't be an endpoint's, or nil if it can.
    public static func problem(withName name: String) -> String? {
        if name.isEmpty { return "Give the endpoint a name." }
        if name.count > 32 { return "Use 32 characters at most in a name." }
        guard let first = name.unicodeScalars.first, ("a"..."z").contains(first),
              name.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
        else { return "Name it with lowercase letters, digits and hyphens, starting with a letter." }
        return nil
    }

    static func isLoopback(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host()?.lowercased() ?? "")
    }

    /// Problems with a list of endpoints: each one's, and names used twice.
    public static func problems(_ endpoints: [Endpoint]) -> [String] {
        var names: Set<String> = []
        var problems = endpoints.compactMap(\.problem)
        for endpoint in endpoints where !names.insert(endpoint.name).inserted {
            problems.append("two endpoints are named \(endpoint.name)")
        }
        return problems
    }

    // MARK: Coding

    enum CodingKeys: String, CodingKey {
        case id, name, preset, url, region, fields, slots, models
        case requestsPerMinute = "requests_per_minute", requestsPerDay = "requests_per_day"
        case thisMacOnly = "this_mac_only", usesKey = "uses_key", keyFile = "key_file"
        case serviceTier = "service_tier", providers
    }

    /// Written by hand for `conflux serve --endpoints`, so what a preset
    /// fills in may be left out: a Bedrock endpoint's URL from its `region`
    /// and its fields from `service_tier`, OpenRouter's URL and `provider`
    /// from `providers`.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let preset = try values.decodeIfPresent(Preset.self, forKey: .preset) ?? .custom
        let name = try values.decodeIfPresent(String.self, forKey: .name) ?? preset.defaultName
        let perMinute = try values.decode(Int.self, forKey: .requestsPerMinute)
        let perDay = try values.decode(Int.self, forKey: .requestsPerDay)
        let models = try values.decodeIfPresent([EndpointModel].self, forKey: .models) ?? []
        var made: Endpoint
        switch preset {
        case .bedrockMantle:
            let tier = try values.decodeIfPresent(String.self, forKey: .serviceTier)
            guard let serviceTier = ServiceTier(rawValue: tier ?? "default") else {
                throw DecodingError.dataCorruptedError(forKey: .serviceTier, in: values,
                                                       debugDescription: "service_tier is flex, default or priority")
            }
            let region = try values.decodeIfPresent(String.self, forKey: .region)
            if region == nil, !values.contains(.url) {
                throw DecodingError.keyNotFound(CodingKeys.region, .init(codingPath: values.codingPath,
                                                                       debugDescription: "a Bedrock endpoint needs a region or a url"))
            }
            made = .bedrock(region: region ?? "", serviceTier: serviceTier, requestsPerMinute: perMinute,
                            requestsPerDay: perDay, models: models)
        case .openRouter:
            made = .openRouter(order: try values.decodeIfPresent([String].self, forKey: .providers) ?? [],
                               requestsPerMinute: perMinute, requestsPerDay: perDay, models: models)
        case .custom:
            guard values.contains(.url) else {
                throw DecodingError.keyNotFound(CodingKeys.url, .init(codingPath: values.codingPath,
                                                                    debugDescription: "a custom endpoint needs a url"))
            }
            made = .custom(url: "", usesKey: true, requestsPerMinute: perMinute, requestsPerDay: perDay,
                           models: models)
        }
        made.id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        made.name = name
        if let url = try values.decodeIfPresent(String.self, forKey: .url) { made.url = url }
        if let fields = try values.decodeIfPresent([String: JSONValue].self, forKey: .fields) { made.fields = fields }
        made.slots = try values.decodeIfPresent(Int.self, forKey: .slots)
        made.thisMacOnly = try values.decodeIfPresent(Bool.self, forKey: .thisMacOnly) ?? true
        made.usesKey = try values.decodeIfPresent(Bool.self, forKey: .usesKey) ?? true
        made.keyFile = try values.decodeIfPresent(String.self, forKey: .keyFile)
        self = made
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(preset, forKey: .preset)
        try container.encode(url, forKey: .url)
        try container.encode(fields, forKey: .fields)
        try container.encode(requestsPerMinute, forKey: .requestsPerMinute)
        try container.encode(requestsPerDay, forKey: .requestsPerDay)
        try container.encodeIfPresent(slots, forKey: .slots)
        try container.encode(thisMacOnly, forKey: .thisMacOnly)
        try container.encode(usesKey, forKey: .usesKey)
        try container.encodeIfPresent(keyFile, forKey: .keyFile)
        try container.encode(models, forKey: .models)
    }

    /// Endpoints from a file written for `conflux serve`: a list of them, or
    /// an object with them under `endpoints`. A relative `key_file` is
    /// taken from the file's directory.
    public static func load(from url: URL) throws -> [Endpoint] {
        let data = try Data(contentsOf: url)
        struct Wrapped: Decodable { let endpoints: [Endpoint] }
        var endpoints = try (try? JSONDecoder().decode([Endpoint].self, from: data))
            ?? (try JSONDecoder().decode(Wrapped.self, from: data)).endpoints
        let directory = url.deletingLastPathComponent()
        for index in endpoints.indices {
            if let file = endpoints[index].keyFile, !file.hasPrefix("/") {
                endpoints[index].keyFile = directory.appending(path: file).standardizedFileURL.path
            }
        }
        return endpoints
    }
}

/// A model the owner enabled on an endpoint, with what they say it can do,
/// like any model's facts and tags.
public struct EndpointModel: Sendable, Equatable, Codable, Identifiable {
    /// The model's ID upstream, sent as `model`.
    public var upstreamID: String
    public var capabilities: Set<ModelInfo.Capability>
    /// The longest image side worth sending.
    public var maxImageDimension: Int?
    /// Tokens of context.
    public var contextTokens: Int?
    /// Whether the provider declines some content.
    public var contentFilter: Bool
    public var tags: [String]
    /// When it answers a request that doesn't name its exact ID: as a
    /// backstop unless its owner says otherwise, since every request costs
    /// money (docs/design.md, *Paid endpoints*).
    public var answers: Answers

    public var id: String { upstreamID }

    public init(upstreamID: String, capabilities: Set<ModelInfo.Capability> = [.text], maxImageDimension: Int? = nil,
                contextTokens: Int? = nil, contentFilter: Bool = true, tags: [String] = [],
                answers: Answers = .backstop) {
        self.upstreamID = upstreamID
        self.capabilities = capabilities.union([.text])
        self.maxImageDimension = maxImageDimension
        self.contextTokens = contextTokens
        self.contentFilter = contentFilter
        self.tags = ModelLabels(tags: tags).tags
        self.answers = answers
    }

    enum CodingKeys: String, CodingKey {
        case upstreamID = "id", capabilities, maxImageDimension = "max_image_dimension",
             contextTokens = "context_tokens", contentFilter = "content_filter", tags, answers
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(upstreamID: try values.decode(String.self, forKey: .upstreamID),
                  capabilities: try values.decodeIfPresent(Set<ModelInfo.Capability>.self, forKey: .capabilities)
                    ?? [.text],
                  maxImageDimension: try values.decodeIfPresent(Int.self, forKey: .maxImageDimension),
                  contextTokens: try values.decodeIfPresent(Int.self, forKey: .contextTokens),
                  // Most providers moderate: filtering is assumed until the
                  // owner says otherwise.
                  contentFilter: try values.decodeIfPresent(Bool.self, forKey: .contentFilter) ?? true,
                  tags: try values.decodeIfPresent([String].self, forKey: .tags) ?? [],
                  answers: try Self.answers(values))
    }

    /// `answers`, a backstop when it's left out, as it was before paid
    /// models had the setting, when only an exact ID reached them. A value
    /// this version doesn't know is refused, rather than guessed at, since
    /// a guess could spend the owner's money.
    static func answers(_ values: KeyedDecodingContainer<CodingKeys>) throws -> Answers {
        guard let name = try values.decodeIfPresent(String.self, forKey: .answers) else { return .backstop }
        guard let answers = Answers(rawValue: name) else {
            throw DecodingError.dataCorruptedError(forKey: .answers, in: values,
                                                   debugDescription: "answers is any, asked or backstop")
        }
        return answers
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(upstreamID, forKey: .upstreamID)
        try container.encode(capabilities.map(\.rawValue).sorted(), forKey: .capabilities)
        try container.encodeIfPresent(maxImageDimension, forKey: .maxImageDimension)
        try container.encodeIfPresent(contextTokens, forKey: .contextTokens)
        try container.encode(contentFilter, forKey: .contentFilter)
        try container.encode(tags, forKey: .tags)
        if encoder.userInfo[Self.forSelfCheck] as? Bool != true {
            try container.encode(answers.rawValue, forKey: .answers)
        }
    }

    /// Set on an encoder, leaves out what the self-check doesn't depend on:
    /// `answers` (`EndpointChecks.hash`).
    static let forSelfCheck = CodingUserInfoKey(rawValue: "conflux.selfCheck")!

    /// The model as the mesh sees it: `<endpoint>/<upstream ID>`, paid and
    /// remote, with a fingerprint that says it's the provider's word.
    public func info(endpoint: String) -> ModelInfo {
        let vision = capabilities.contains(.vision)
        return ModelInfo(id: "\(endpoint)/\(upstreamID)", capabilities: capabilities.union([.text]),
                         fingerprint: "remote:\(endpoint)/\(upstreamID)",
                         maxImageDimension: vision ? (maxImageDimension ?? 1024) : nil, contentFilter: contentFilter,
                         contextTokens: contextTokens, tags: tags.filter { !ModelTag.needsVision($0) || vision },
                         answers: answers, paid: true, remote: true)
    }
}

/// Any JSON value, for the fields an endpoint adds to every request.
public indirect enum JSONValue: Sendable, Equatable, Codable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    /// As JSONSerialization reads and writes it.
    public var foundation: Any {
        switch self {
        case .object(let value): value.mapValues(\.foundation)
        case .array(let value): value.map(\.foundation)
        case .string(let value): value
        case .number(let value): value == value.rounded() && abs(value) < 1e15 ? Int(value) as Any : value
        case .bool(let value): value
        case .null: NSNull()
        }
    }

    /// Fields as the owner types them in the editor: a JSON object.
    public static func fields(fromJSON text: String) throws -> [String: JSONValue] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        return try JSONDecoder().decode([String: JSONValue].self, from: Data(trimmed.utf8))
    }

    public static func json(_ fields: [String: JSONValue]) -> String {
        guard !fields.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(fields)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
