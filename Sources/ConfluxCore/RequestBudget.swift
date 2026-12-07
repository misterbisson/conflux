import Foundation

/// How many requests a paid endpoint may take: a rate, as a token bucket
/// that fills at so many requests a minute and holds at most a minute's
/// worth, and a cap on requests a day, reset at local midnight
/// (docs/design.md, *Limits*).
///
/// A count of requests is known before a request runs, needs no prices,
/// and can't be overshot by requests already running. A request that asks
/// for `n` choices is billed as `n` completions, so it counts as `n`
/// requests. The clock is passed in, so tests can move it.
public struct RequestBudget: Sendable, Equatable {
    public let perMinute: Int
    public let perDay: Int
    /// Requests the bucket holds now, as of `filled`.
    private(set) var tokens: Double
    private(set) var filled: Date
    /// The start of the day `used` counts, local time.
    private(set) var day: Date
    /// Requests taken since `day` began.
    public private(set) var used: Int
    let calendar: Calendar

    public enum Decision: Sendable, Equatable {
        case allowed
        /// The bucket is empty until then.
        case rate(until: Date)
        /// The day's requests are used, until local midnight.
        case daily(until: Date)

        public var until: Date? {
            switch self {
            case .allowed: nil
            case .rate(let until), .daily(let until): until
            }
        }
    }

    /// Starts full, with `used` requests already taken today.
    public init(perMinute: Int, perDay: Int, now: Date, calendar: Calendar = .current, used: Int = 0) {
        self.perMinute = max(1, perMinute)
        self.perDay = max(1, perDay)
        self.calendar = calendar
        tokens = Double(self.perMinute)
        filled = now
        day = calendar.startOfDay(for: now)
        self.used = used
    }

    /// Whether `count` requests may be sent now, without taking them.
    public func check(_ count: Int = 1, at now: Date) -> Decision {
        var copy = self
        copy.advance(to: now)
        return copy.decision(count, at: now)
    }

    /// Takes `count` requests if they're allowed, and says whether they were.
    public mutating func take(_ count: Int = 1, at now: Date) -> Decision {
        advance(to: now)
        let decision = decision(count, at: now)
        if decision == .allowed {
            tokens -= Double(count)
            used += count
        }
        return decision
    }

    private func decision(_ count: Int, at now: Date) -> Decision {
        let count = max(1, count)
        if used + count > perDay {
            return .daily(until: calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400))
        }
        if tokens < Double(count) {
            return .rate(until: now.addingTimeInterval((Double(count) - tokens) * 60 / Double(perMinute)))
        }
        return .allowed
    }

    private mutating func advance(to now: Date) {
        let elapsed = max(0, now.timeIntervalSince(filled))
        tokens = min(Double(perMinute), tokens + elapsed * Double(perMinute) / 60)
        filled = max(filled, now)
        let today = calendar.startOfDay(for: now)
        if today > day {
            day = today
            used = 0
        }
    }
}

/// One endpoint's limits, shared by the hosts of its models: its budget,
/// and the backoff after the endpoint answers `429`.
public final class EndpointLimits: @unchecked Sendable {
    private let lock = NSLock()
    private var budget: RequestBudget
    private let clock: @Sendable () -> Date
    private let usage: EndpointUsage?
    private let endpointID: UUID
    /// Tokens and tiers the endpoint's answers reported, for the day it
    /// names. Its count of requests is the budget's.
    private var tally: EndpointSpend
    /// After a `429`: nothing until then.
    private var busyUntil: Date?
    /// The next backoff when the endpoint says busy without `Retry-After`:
    /// a second, doubling to a minute.
    private var backoff: TimeInterval = 1

    public init(endpoint: Endpoint, clock: @escaping @Sendable () -> Date = { Date() },
                calendar: Calendar = .current, usage: EndpointUsage? = nil) {
        self.clock = clock
        self.usage = usage
        endpointID = endpoint.id
        let now = clock()
        let today = usage?.today(for: endpoint.id, on: now, calendar: calendar)
            ?? EndpointSpend(day: calendar.startOfDay(for: now))
        budget = RequestBudget(perMinute: endpoint.requestsPerMinute, perDay: endpoint.requestsPerDay, now: now,
                               calendar: calendar, used: today.requests)
        tally = today
    }

    public var now: Date { clock() }

    /// Nil when a request may be sent now, otherwise until when it may not,
    /// and why.
    public var limited: (until: Date, reason: String)? {
        lock.withLock { limit(budget.check(at: clock())) }
    }

    /// Takes `count` requests: nil when they were taken, otherwise until
    /// when they may not be sent, and why.
    public func take(_ count: Int = 1) -> (until: Date, reason: String)? {
        let now = clock()
        return lock.withLock { () -> (until: Date, reason: String)? in
            if let limited = limit(budget.check(count, at: now)) { return limited }
            _ = budget.take(count, at: now)
            // Saved under the lock, so the saves are in order.
            usage?.record(spend(at: now), by: endpointID)
            return nil
        }
    }

    /// Adds what an answer says it billed to today's tally: its tokens, and
    /// `count` requests at the tier it names. An answer that names no
    /// tokens is counted as one, so a tally short of the provider's says
    /// why.
    public func bill(_ billed: Billed, count: Int = 1) {
        let count = max(1, count), now = clock()
        lock.withLock {
            var today = spend(at: now)
            today.promptTokens += billed.promptTokens ?? 0
            today.completionTokens += billed.completionTokens ?? 0
            if var tier = billed.tier {
                // What the provider names, so held to a few.
                if today.tiers[tier] == nil, today.tiers.count >= 8 { tier = "other" }
                today.tiers[tier, default: 0] += count
            }
            if billed.promptTokens == nil && billed.completionTokens == nil { today.unreported += count }
            tally = today
            usage?.record(today, by: endpointID)
        }
    }

    /// Today's requests, tokens and tiers, as of now.
    public var today: EndpointSpend {
        lock.withLock { spend(at: clock()) }
    }

    /// The rate, in requests a minute, and the cap, in requests a day.
    public var rate: (perMinute: Int, perDay: Int) {
        lock.withLock { (budget.perMinute, budget.perDay) }
    }

    /// Today's tally, started afresh once the day has turned. Called with
    /// the lock held.
    private func spend(at now: Date) -> EndpointSpend {
        let day = budget.calendar.startOfDay(for: now)
        var today = tally.day == day ? tally : EndpointSpend(day: day)
        today.requests = budget.day == day ? budget.used : 0
        return today
    }

    /// Why `count` requests at once can never be sent, or nil when they can.
    public func refusal(_ count: Int) -> String? {
        lock.withLock {
            if count > budget.perDay {
                return "asks for \(count) choices, more than the \(budget.perDay) requests a day this endpoint allows"
            }
            if count > budget.perMinute {
                return "asks for \(count) choices, more than the \(budget.perMinute) requests a minute this endpoint allows"
            }
            return nil
        }
    }

    private func limit(_ decision: RequestBudget.Decision) -> (until: Date, reason: String)? {
        let now = clock()
        if let busyUntil, busyUntil > now, decision.until.map({ $0 < busyUntil }) ?? true {
            return (busyUntil, "the endpoint said it's busy")
        }
        switch decision {
        case .allowed: return nil
        case .rate(let until):
            return (until, "rate limit: \(budget.perMinute) request\(budget.perMinute == 1 ? "" : "s") a minute")
        case .daily(let until):
            return (until, "daily limit reached: \(budget.perDay) request\(budget.perDay == 1 ? "" : "s") a day")
        }
    }

    /// The endpoint answered `429`: nothing until its `Retry-After`, or, for
    /// lack of one, for a second, doubling to a minute.
    public func backOff(retryAfter: TimeInterval?) {
        lock.withLock {
            let wait = retryAfter.map { min(max($0, 0), 3600) } ?? backoff
            backoff = min(60, backoff * 2)
            busyUntil = clock().addingTimeInterval(wait)
        }
    }

    /// An answer that wasn't `429`: the next backoff starts at a second.
    public func answered() {
        lock.withLock { backoff = 1 }
    }

    /// Requests taken today.
    public var usedToday: Int {
        lock.withLock { budget.calendar.startOfDay(for: clock()) > budget.day ? 0 : budget.used }
    }
}

/// One endpoint's day: the requests it took, the tokens its answers said
/// they read and wrote, and the requests billed at each service tier, as
/// the provider reported it (docs/design.md, *Spend*).
public struct EndpointSpend: Sendable, Equatable, Codable {
    /// The start of the day, local time.
    public var day: Date
    /// Requests taken, `n` for a request for `n` choices: what the daily
    /// cap counts.
    public var requests: Int
    public var promptTokens: Int
    public var completionTokens: Int
    /// Requests billed at each tier the provider named, such as Bedrock's
    /// `flex`, `default` or `priority`.
    public var tiers: [String: Int]
    /// Requests answered with no token counts, so the tokens undercount
    /// them.
    public var unreported: Int

    public init(day: Date, requests: Int = 0, promptTokens: Int = 0, completionTokens: Int = 0,
                tiers: [String: Int] = [:], unreported: Int = 0) {
        self.day = day
        self.requests = requests
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.tiers = tiers
        self.unreported = unreported
    }

    enum CodingKeys: String, CodingKey {
        // `used`, as the count was saved before tokens were.
        case day, requests = "used", promptTokens = "prompt_tokens", completionTokens = "completion_tokens",
             tiers = "service_tiers", unreported
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(Date.self, forKey: .day)
        requests = try c.decodeIfPresent(Int.self, forKey: .requests) ?? 0
        promptTokens = try c.decodeIfPresent(Int.self, forKey: .promptTokens) ?? 0
        completionTokens = try c.decodeIfPresent(Int.self, forKey: .completionTokens) ?? 0
        tiers = try c.decodeIfPresent([String: Int].self, forKey: .tiers) ?? [:]
        unreported = try c.decodeIfPresent(Int.self, forKey: .unreported) ?? 0
    }
}

/// A paid host's limits and its endpoint's day, for `/health` and the
/// window.
public struct HostSpend: Sendable, Equatable {
    /// The endpoint's name, which its models' IDs start with.
    public var endpoint: String
    public var perMinute: Int
    public var perDay: Int
    public var today: EndpointSpend

    public init(endpoint: String, perMinute: Int, perDay: Int, today: EndpointSpend) {
        self.endpoint = endpoint
        self.perMinute = perMinute
        self.perDay = perDay
        self.today = today
    }
}

/// What one answer says it billed: from its `usage`, and the service tier
/// it names. A streamed answer says it in its chunks, `usage` usually in the
/// last, when the request asked for it.
public struct Billed: Sendable, Equatable {
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var tier: String?

    public init(promptTokens: Int? = nil, completionTokens: Int? = nil, tier: String? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.tier = tier
    }

    /// Read from an answer's body: a chat completion, or a stream of
    /// server-sent events whose chunks are, read to the last that says.
    public init(answer body: Data) {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            self.init(object)
            return
        }
        self.init()
        for line in String(decoding: body, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("data:") else { continue }
            let data = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
            guard let chunk = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let billed = Billed(chunk)
            if billed.promptTokens != nil || billed.completionTokens != nil {
                promptTokens = billed.promptTokens
                completionTokens = billed.completionTokens
            }
            tier = billed.tier ?? tier
        }
    }

    init(_ object: [String: Any]) {
        let usage = object["usage"] as? [String: Any]
        func count(_ name: String) -> Int? {
            guard let number = usage?[name] as? NSNumber, number.doubleValue.isFinite,
                  number.doubleValue >= 0 else { return nil }
            return Int(min(number.doubleValue, Double(Int32.max)))
        }
        promptTokens = count("prompt_tokens")
        completionTokens = count("completion_tokens")
        let tier = (object["service_tier"] as? String) ?? (usage?["service_tier"] as? String)
        self.tier = tier.flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }
    }
}

/// Each endpoint's day, kept between launches, so quitting conflux doesn't
/// reset the daily cap, or the day's tokens.
public final class EndpointUsage: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var days: [String: EndpointSpend]

    public init(url: URL = EndpointUsage.defaultURL) {
        self.url = url
        days = (try? JSONDecoder().decode([String: EndpointSpend].self, from: Data(contentsOf: url))) ?? [:]
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "conflux/endpoint-usage.json")
    }

    /// The endpoint's day as saved, if it's the day `now` is in.
    func today(for endpoint: UUID, on now: Date, calendar: Calendar) -> EndpointSpend? {
        lock.withLock {
            guard let day = days[endpoint.uuidString], day.day == calendar.startOfDay(for: now) else { return nil }
            return day
        }
    }

    /// Saved under the lock, so a later count is never overwritten by an
    /// earlier one.
    func record(_ spend: EndpointSpend, by endpoint: UUID) {
        lock.withLock {
            days[endpoint.uuidString] = spend
            guard let data = try? JSONEncoder().encode(days) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
