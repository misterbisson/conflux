import Foundation

/// How much a request asks of a model, read from its body before it runs:
/// enough to tell how long it would take on a host that has been timed
/// (`HostPace`). Text is counted in characters, since the tokens depend on
/// the model.
public struct RequestSize: Sendable, Equatable, Hashable {
    /// Characters of text in its messages.
    public var characters: Int
    public var images: Int
    /// `max_completion_tokens` or `max_tokens`, when it says.
    public var maxTokens: Int?

    public init(characters: Int = 0, images: Int = 0, maxTokens: Int? = nil) {
        self.characters = characters
        self.images = images
        self.maxTokens = maxTokens
    }

    /// From an OpenAI chat completion body. A body that isn't one is sized
    /// as nothing, and the runtime refuses it.
    public init(_ body: Data) {
        self.init()
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
        for message in object["messages"] as? [[String: Any]] ?? [] {
            switch message["content"] {
            case let text as String:
                characters += text.count
            case let parts as [[String: Any]]:
                for part in parts {
                    switch part["type"] as? String {
                    case "text": characters += (part["text"] as? String)?.count ?? 0
                    case "image_url": images += 1
                    default: break
                    }
                }
            default:
                break
            }
        }
        let limit = object["max_completion_tokens"] ?? object["max_tokens"]
        maxTokens = (limit as? NSNumber)?.intValue
    }
}

/// How quickly one host runs requests, learned from the answers it
/// completed: seconds for each prompt token read and each token written,
/// from the timings each answer carries, how many tokens its model makes of
/// text and of an image, how much it usually writes, and the time left over,
/// such as the network's. Each is weighted towards recent answers, like a
/// host's typical time, so a host that warms up or throttles is followed
/// within a few requests (docs/design.md, Deadlines).
///
/// Apple's model reports no timings, so it's never paced, and its typical
/// time stands.
public struct HostPace: Sendable, Equatable {
    public internal(set) var secondsPerPromptToken: Double?
    public internal(set) var secondsPerWrittenToken: Double?
    /// Prompt tokens beyond the text's: the chat template's.
    public internal(set) var templateTokens: Double?
    public internal(set) var tokensPerImage: Double?
    /// Tokens written, usually.
    public internal(set) var written: Double?
    /// Seconds beyond reading and writing: the network, waiting for the
    /// runtime, and anything else.
    public internal(set) var overhead: Double?

    public init() {}

    /// About right for English across these models' tokenizers. What it
    /// misses, the template's tokens take up.
    static let charactersPerToken = 4.0

    /// What a completed answer says, if it carries timings.
    struct Reading: Equatable {
        var promptTokens: Int
        var writtenTokens: Int
        /// Tokens read, and the seconds that took. Fewer tokens than the
        /// prompt's when `llama-server` reused the start of an earlier one.
        var promptRead: Int
        var promptSeconds: Double
        var writingSeconds: Double

        init?(_ body: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let usage = object["usage"] as? [String: Any], let timings = object["timings"] as? [String: Any]
            else { return nil }
            func number(_ dictionary: [String: Any], _ key: String) -> Double? {
                (dictionary[key] as? NSNumber)?.doubleValue
            }
            guard let prompt = number(usage, "prompt_tokens"), let written = number(usage, "completion_tokens"),
                  let promptMs = number(timings, "prompt_ms"), let writingMs = number(timings, "predicted_ms")
            else { return nil }
            promptTokens = Int(prompt)
            writtenTokens = Int(written)
            promptRead = Int(number(timings, "prompt_n") ?? prompt)
            promptSeconds = max(0, promptMs / 1000)
            writingSeconds = max(0, writingMs / 1000)
        }
    }

    mutating func record(_ size: RequestSize, reply body: Data, seconds: Double) {
        guard let reading = Reading(body) else { return }
        func weigh(_ old: Double?, _ new: Double) -> Double { old.map { 0.7 * $0 + 0.3 * new } ?? new }
        if reading.promptRead > 0 {
            secondsPerPromptToken = weigh(secondsPerPromptToken, reading.promptSeconds / Double(reading.promptRead))
        }
        if reading.writtenTokens > 0 {
            secondsPerWrittenToken = weigh(secondsPerWrittenToken,
                                           reading.writingSeconds / Double(reading.writtenTokens))
        }
        let beyondText = max(0, Double(reading.promptTokens) - Double(size.characters) / Self.charactersPerToken)
        if size.images > 0 {
            let images = max(0, beyondText - (templateTokens ?? 0)) / Double(size.images)
            tokensPerImage = weigh(tokensPerImage, images)
        } else {
            templateTokens = weigh(templateTokens, beyondText)
        }
        written = weigh(written, Double(reading.writtenTokens))
        overhead = weigh(overhead, max(0, seconds - reading.promptSeconds - reading.writingSeconds))
    }

    /// The tokens a request's prompt is likely to come to, once the host
    /// has been timed on requests like it: with images, once it has read
    /// one.
    func promptTokens(_ size: RequestSize) -> Double? {
        var tokens = Double(size.characters) / Self.charactersPerToken + (templateTokens ?? 0)
        if size.images > 0 {
            guard let tokensPerImage else { return nil }
            tokens += tokensPerImage * Double(size.images)
        }
        return tokens
    }

    /// Seconds a request is likely to take here, or nil until the host has
    /// been timed. It writes what the host usually writes, or `maxTokens`
    /// if that's fewer: most answers stop well before their limit.
    func seconds(for size: RequestSize) -> Double? {
        guard let secondsPerPromptToken, let secondsPerWrittenToken, let written, let overhead,
              let prompt = promptTokens(size) else { return nil }
        let writing = min(written, size.maxTokens.map(Double.init) ?? .infinity)
        return overhead + prompt * secondsPerPromptToken + writing * secondsPerWrittenToken
    }
}

/// What a request's body needs of a model, read before it's sent, so it
/// goes only to models that can answer it, rather than finding out from a
/// decline (docs/design.md, What `any` promises). These needs only narrow
/// what the client asked for, an exact ID as much as `any`.
public struct RequestNeeds: Sendable, Equatable, Hashable {
    public var size: RequestSize
    /// Whether it sends `tools`.
    public var tools: Bool
    /// The JSON Schema keywords its `response_format` schema uses, sorted.
    /// An `items` that lists a schema for each place counts as
    /// `prefixItems`, the tuple it is.
    public var schemaKeywords: [String]

    public init(size: RequestSize = RequestSize(), tools: Bool = false, schemaKeywords: [String] = []) {
        self.size = size
        self.tools = tools
        self.schemaKeywords = Set(schemaKeywords).sorted()
    }

    /// From an OpenAI chat completion body. A body that isn't one needs
    /// nothing, and the runtime refuses it.
    public init(_ body: Data) {
        self.init(size: RequestSize(body))
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
        tools = !((object["tools"] as? [Any]) ?? []).isEmpty
        guard let format = object["response_format"] as? [String: Any] else { return }
        let schema: Any? = switch format["type"] as? String {
        case "json_object": format["schema"]
        case "json_schema": (format["json_schema"] as? [String: Any])?["schema"]
        default: nil
        }
        var keywords: Set<String> = []
        Self.collect(schema, into: &keywords, depth: 0)
        schemaKeywords = keywords.sorted()
    }

    public var images: Bool { size.images > 0 }

    /// How many times a model's context a prompt must come to before it's
    /// clearly too long. It's counted roughly, so a request that's close
    /// still goes, and is declined and sent elsewhere as before.
    static let contextMargin = 1.25

    /// The prompt's tokens, roughly: its text. Images and `max_tokens` aren't
    /// counted, since what an image costs differs by model, and runtimes stop
    /// writing at the end of the context rather than decline.
    public var promptTokens: Int { Int(Double(size.characters) / HostPace.charactersPerToken) }

    /// What the model can't take of this request, or nothing if it can take
    /// it all. A model from a peer that says nothing of tools or schemas is
    /// taken to accept them.
    public func unmet(by model: ModelInfo) -> [Need] {
        var unmet: [Need] = []
        if images, !model.capabilities.contains(.vision) { unmet.append(.vision) }
        if tools, model.refusesTools { unmet.append(.tools) }
        let unenforced = schemaKeywords.filter(model.unenforced.contains)
        if !unenforced.isEmpty { unmet.append(.schema(unenforced)) }
        if let context = model.contextTokens, Double(promptTokens) > Double(context) * Self.contextMargin {
            unmet.append(.context(promptTokens))
        }
        return unmet
    }

    public func accepts(_ model: ModelInfo) -> Bool { unmet(by: model).isEmpty }

    /// One thing a request needs that a model may not have.
    public enum Need: Sendable, Equatable, Hashable {
        case vision
        case tools
        /// Schema keywords the model's runtime can't enforce.
        case schema([String])
        /// A prompt of about this many tokens.
        case context(Int)

        /// As a client would read them, after "no model served … ", a
        /// schema's keywords one by one.
        var phrases: [String] {
            switch self {
            case .vision: ["reads images"]
            case .tools: ["takes tools"]
            case .schema(let keywords): keywords.map { "enforces \($0) in a response_format schema" }
            case .context(let tokens): ["has the context for a prompt of about \(tokens) tokens"]
            }
        }
    }

    /// Why none of these models, which the request accepts, can take it:
    /// what none of them has, or, when each need is met by one model or
    /// another but no one model meets them all, every need.
    public func unmetMessage(by models: [ModelInfo]) -> String {
        let perModel = models.map { unmet(by: $0).flatMap(\.phrases) }
        // In the order `unmet` gives them, whichever model lacks which.
        func place(_ phrase: String) -> Int {
            ["reads", "takes", "enforces", "has"].firstIndex { phrase.hasPrefix($0) } ?? 4
        }
        let all = Set(perModel.joined()).sorted { (place($0), $0) < (place($1), $1) }
        let never = all.filter { phrase in perModel.allSatisfy { $0.contains(phrase) } }
        if !never.isEmpty { return "no model served for this request " + Self.list(never, "or") }
        return "no one model served for this request " + Self.list(all, "and")
    }

    private static func list(_ phrases: [String], _ conjunction: String) -> String {
        guard let last = phrases.last, phrases.count > 1 else { return phrases.first ?? "" }
        return phrases.dropLast().joined(separator: ", ") + " \(conjunction) " + last
    }

    /// The formats some host enforces. Any other is left to the model by
    /// every runtime, so it narrows nothing.
    static let enforcedFormats: Set<String> = ["date", "time", "date-time", "uuid", "uuid1", "uuid2", "uuid3",
                                               "uuid4", "uuid5"]

    /// Gathers the keywords of a schema and the schemas inside it, by where
    /// JSON Schema puts subschemas, so property names aren't taken for
    /// keywords.
    private static func collect(_ schema: Any?, into keywords: inout Set<String>, depth: Int) {
        guard depth <= JSONSchemaGrammar.recursionLimit, let schema = schema as? [String: Any] else { return }
        for (key, value) in schema {
            switch key {
            case "properties", "patternProperties", "$defs", "definitions", "dependentSchemas":
                keywords.insert(key)
                for member in (value as? [String: Any] ?? [:]).values {
                    collect(member, into: &keywords, depth: depth + 1)
                }
            case "items" where value is [Any]:
                keywords.insert("prefixItems")
                for item in value as? [Any] ?? [] { collect(item, into: &keywords, depth: depth + 1) }
            case "anyOf", "oneOf", "allOf", "prefixItems":
                keywords.insert(key)
                for item in value as? [Any] ?? [] { collect(item, into: &keywords, depth: depth + 1) }
            case "items", "additionalProperties", "not", "contains", "if", "then", "else", "propertyNames",
                 "unevaluatedItems", "unevaluatedProperties", "additionalItems":
                keywords.insert(key)
                collect(value, into: &keywords, depth: depth + 1)
            case "format" where !enforcedFormats.contains(value as? String ?? ""):
                break
            case "minLength" where (value as? NSNumber)?.intValue == 0:
                break // Asks nothing.
            default:
                keywords.insert(key)
            }
        }
    }
}
