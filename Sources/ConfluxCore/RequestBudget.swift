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
        budget = RequestBudget(perMinute: endpoint.requestsPerMinute, perDay: endpoint.requestsPerDay, now: now,
                               calendar: calendar, used: usage?.used(by: endpoint.id, on: now, calendar: calendar) ?? 0)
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
        let (limited, used, day) = lock.withLock { () -> ((until: Date, reason: String)?, Int, Date) in
            if let limited = limit(budget.check(count, at: now)) { return (limited, budget.used, budget.day) }
            _ = budget.take(count, at: now)
            return (nil, budget.used, budget.day)
        }
        if limited == nil { usage?.record(used, by: endpointID, on: day) }
        return limited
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

/// Each endpoint's requests taken today, kept between launches, so quitting
/// conflux doesn't reset the daily cap.
public final class EndpointUsage: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var days: [String: Day]

    struct Day: Codable, Equatable {
        /// The start of the day, local time, when it was counted.
        var day: Date
        var used: Int
    }

    public init(url: URL = EndpointUsage.defaultURL) {
        self.url = url
        days = (try? JSONDecoder().decode([String: Day].self, from: Data(contentsOf: url))) ?? [:]
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "conflux/endpoint-usage.json")
    }

    func used(by endpoint: UUID, on now: Date, calendar: Calendar) -> Int {
        lock.withLock {
            guard let day = days[endpoint.uuidString], day.day == calendar.startOfDay(for: now) else { return 0 }
            return day.used
        }
    }

    func record(_ used: Int, by endpoint: UUID, on day: Date) {
        let data = lock.withLock { () -> Data? in
            days[endpoint.uuidString] = Day(day: day, used: used)
            return try? JSONEncoder().encode(days)
        }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
