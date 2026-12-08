import Foundation

#if os(macOS)
/// One model on a paid, OpenAI-compatible endpoint, served as a host: it
/// forwards requests to the endpoint's URL, as `LlamaServerHost` forwards
/// them to `llama-server`, without a process to run (docs/design.md,
/// *Paid endpoints*).
///
/// Every request costs its owner money, so it never sends one just to see
/// whether the endpoint is up: it's available unless its last answer said
/// otherwise. Its endpoint's limits, shared by the endpoint's models, say
/// when its next request is allowed.
public final class EndpointHost: InferenceHost, @unchecked Sendable {
    public let id: String
    public let endpoint: Endpoint
    public let settings: EndpointModel
    private let key: EndpointKey?
    /// Why there's no key when one is needed: missing, or in a file others
    /// can read.
    private let keyProblem: String?
    public let limits: EndpointLimits
    /// Where self-check results are remembered. Nil skips the check.
    private let checks: EndpointChecks?
    private let session: URLSession

    private let lock = NSLock()
    private var state: HostAvailability = .starting("not started")
    private var info: ModelInfo
    /// Seconds a request it completed took, smoothed.
    private var typical: Double?
    private var observers: [@Sendable () -> Void] = []
    private var stopped = false
    /// Counts starts, so a check waiting to try again gives way to one
    /// its owner asked for since.
    private var starts = 0

    /// What a request is assumed to take before one has completed, for
    /// working out slots from the rate.
    static let assumedSeconds = 10.0

    public init(endpoint: Endpoint, model: EndpointModel, key: EndpointKey?, keyProblem: String? = nil,
                limits: EndpointLimits, checks: EndpointChecks?) {
        id = Self.hostID(endpoint: endpoint.name, model: model.upstreamID)
        self.endpoint = endpoint
        settings = model
        self.key = key
        self.keyProblem = keyProblem ?? (endpoint.usesKey && key == nil ? "no key for \(endpoint.name): add one" : nil)
        self.limits = limits
        self.checks = checks
        info = model.info(endpoint: endpoint.name)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = (endpoint.slots ?? endpoint.requestsPerMinute) + 2
        configuration.timeoutIntervalForResource = 3600
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }

    /// The scheduler's ID for an endpoint's model.
    public static func hostID(endpoint: String, model: String) -> String { "endpoint:\(endpoint)/\(model)" }

    public var model: ModelInfo? { get async { lock.withLock { info } } }

    /// Its endpoint's, when the owner set them. Otherwise enough for
    /// requests of its typical time to use the whole rate, and no more than
    /// a minute's requests.
    public var slots: Int {
        if let slots = endpoint.slots { return slots }
        let seconds = lock.withLock { typical } ?? Self.assumedSeconds
        let rate = Double(endpoint.requestsPerMinute)
        return max(1, min(endpoint.requestsPerMinute, Int((rate / 60 * seconds).rounded(.up))))
    }

    public var availability: HostAvailability {
        get async {
            let current = lock.withLock { state }
            guard current == .available else { return current }
            if let limited = limits.limited { return .limited(until: limited.until, limited.reason) }
            return .available
        }
    }

    /// Runs on no hardware of the owner's.
    public var hardware: HardwareInfo? { nil }

    /// Its endpoint's limits and today's spend, shared by the endpoint's
    /// models.
    public var spend: HostSpend? {
        let rate = limits.rate
        return HostSpend(endpoint: endpoint.name, perMinute: rate.perMinute, perDay: rate.perDay, today: limits.today)
    }

    public func observe(_ changed: @escaping @Sendable () -> Void) {
        lock.withLock { observers.append(changed) }
    }

    private func changed() {
        for observer in lock.withLock({ observers }) { observer() }
    }

    private func set(_ new: HostAvailability) {
        let changed = lock.withLock { () -> Bool in
            guard !stopped || new == .offline, state != new else { return false }
            state = new
            return true
        }
        if changed { self.changed() }
    }

    // MARK: Lifecycle

    /// Runs the self-check if what it depends on changed since it last ran,
    /// and otherwise takes its remembered result. Returns once the host is
    /// available or has failed.
    public func start() async {
        let start = lock.withLock { () -> Int in
            starts += 1
            return starts
        }
        if let keyProblem { return set(.failed(keyProblem)) }
        guard let checks else { return set(.available) }
        let hash = checkHash
        if let known = checks.result(for: hash) {
            return set(known.serves ? .available : .failed("self-check failed: \(known.reason ?? "unknown")"))
        }
        while lock.withLock({ !stopped && starts == start }) {
            set(.starting("checking that the model reads its input"))
            let check = await selfCheck()
            switch check {
            case .passed:
                checks.remember(.init(passed: true, at: Date()), for: hash)
                return set(.available)
            case .failed(let why):
                checks.remember(.init(passed: false, reason: why, at: Date()), for: hash)
                return set(.failed("self-check failed: \(why)"))
            case .unreachable(let why):
                // Not the model's doing, so not remembered: tried again.
                set(.failed("can't check the model: \(why); trying again in 5 minutes"))
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    /// What its self-check's result is remembered against.
    private var checkHash: String { EndpointChecks.hash(endpoint, settings, key: key) }

    /// The failed self-check its owner chose to serve it despite, or nil
    /// where it passed, failed and isn't served, or hasn't been checked.
    public var servedDespite: String? {
        guard let known = checks?.result(for: checkHash), !known.passed, known.servedAnyway == true else { return nil }
        return known.reason ?? "unknown"
    }

    /// Serves it though its self-check failed, as its owner chose. Kept
    /// with the result, so it holds at the next launch, and any change to
    /// what was checked checks it again. Does nothing unless the model ran
    /// the check and misread: a refused key, an error or no answer would
    /// fail every request too.
    public func serveAnyway() {
        guard keyProblem == nil, let checks, var known = checks.result(for: checkHash), !known.passed,
              SelfCheck.isMisread(known.reason ?? "") else { return }
        known.servedAnyway = true
        checks.remember(known, for: checkHash)
        set(.available)
    }

    /// Forgets what its self-check found, and whether its owner chose to
    /// serve it anyway, and checks it again: a few paid requests. Returns
    /// once it's available or has failed.
    public func checkAgain() async {
        checks?.forget(checkHash)
        await start()
    }

    public func stop() {
        lock.withLock {
            stopped = true
            state = .offline
        }
        session.invalidateAndCancel()
        changed()
    }

    enum Check: Equatable {
        case passed
        /// The model misread, or the endpoint refused it: remembered.
        case failed(String)
        /// The endpoint didn't answer, or was busy: not the model's doing.
        case unreachable(String)
    }

    /// The same check as every host's, through this endpoint's limits.
    func selfCheck() async -> Check {
        let transient = Flag()
        let problem = await SelfCheck.run(vision: settings.capabilities.contains(.vision)) { body in
            while let limited = self.limits.take() {
                self.set(.starting("waiting for its limit to check the model: \(limited.reason)"))
                try await Task.sleep(for: .seconds(max(0.05, limited.until.timeIntervalSince(self.limits.now))))
            }
            self.set(.starting("checking that the model reads its input"))
            do {
                let (request, _) = try self.rewrite(body)
                let answer: Answer
                do {
                    answer = try await self.send(request, timeout: 120)
                } catch {
                    self.limits.unanswered()
                    throw error
                }
                self.bill(answer, count: 1)
                switch answer.status {
                case 200..<300:
                    return HostReply(status: answer.status, body: answer.body)
                case 401, 403:
                    return HostReply(status: answer.status, body: Data("the endpoint refused the key".utf8))
                case 429:
                    self.limits.backOff(retryAfter: Self.retryAfter(answer.headers, now: self.limits.now))
                    transient.set()
                    throw HostError.busy("the endpoint said it's busy")
                case 408, 500...:
                    transient.set()
                    throw HostError.failed(status: answer.status, message: self.message(answer.body))
                default:
                    return HostReply(status: answer.status, body: Data(self.message(answer.body).utf8))
                }
            } catch let error as HostError {
                if case .unavailable = error { transient.set() }
                throw error
            }
        }
        guard let problem else { return .passed }
        return transient.isSet ? .unreachable(problem) : .failed(problem)
    }

    // MARK: Requests

    public func complete(_ body: Data, timeout: TimeInterval) async throws -> HostReply {
        let current = lock.withLock { state }
        guard current == .available else {
            throw HostError.unavailable(Self.why(current) ?? "the endpoint isn't ready")
        }
        let request: URLRequest, object: [String: Any]
        do {
            (request, object) = try rewrite(body)
        } catch {
            return HostReply(status: 400, body: ChatCompletionResult.error("the body must be a JSON object"))
        }
        // Each of `n` choices is billed as a completion, so each counts.
        let count = Self.choices(object)
        if let refusal = limits.refusal(count) {
            return decline("\(info.id) \(refusal)", code: "too_many_choices")
        }
        if let limited = limits.take(count) {
            changed()
            throw HostError.busy(limited.reason)
        }
        // That may have been its last request for now.
        if limits.limited != nil { changed() }
        let started = Date()
        let answer: Answer
        do {
            answer = try await send(request, timeout: timeout)
        } catch {
            // Sent, and maybe billed, with nothing back to say what for.
            limits.unanswered(count: count)
            throw error
        }
        bill(answer, count: count)
        return try interpret(answer, asked: object, seconds: Date().timeIntervalSince(started))
    }

    /// Adds what an answer says it billed to the endpoint's day, whatever
    /// conflux makes of the answer: a success, and any other answer that
    /// reports tokens, since the provider bills it.
    private func bill(_ answer: Answer, count: Int) {
        let billed = Billed(answer: answer.body)
        let reported = billed.promptTokens != nil || billed.completionTokens != nil
        guard (200..<300).contains(answer.status) || reported else { return }
        limits.bill(billed, count: count)
    }

    /// The request as the endpoint takes it: `model` replaced with the
    /// model's ID upstream, the endpoint's fields merged in over the
    /// request's own, and the key, if there is one, as a bearer token.
    func rewrite(_ body: Data) throws -> (URLRequest, [String: Any]) {
        guard var object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let url = URL(string: endpoint.url) else { throw HostError.unavailable("not a JSON object") }
        let fields = endpoint.fields.mapValues(\.foundation)
        object = Self.merge(object, over: fields)
        object["model"] = settings.upstreamID
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: object)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key { request.setValue("Bearer \(key.value)", forHTTPHeaderField: "Authorization") }
        return (request, object)
    }

    /// The request's fields, with the endpoint's in place of any the request
    /// also sets: the owner chooses what the endpoint costs, so a request
    /// can't change its `service_tier`, or OpenRouter's `provider` settings.
    /// Where both are objects, they merge the same way, so a request's own
    /// `provider` keeps the keys the owner didn't set.
    static func merge(_ request: [String: Any], over fields: [String: Any]) -> [String: Any] {
        var merged = request
        for (name, value) in fields {
            if let own = merged[name] as? [String: Any], let value = value as? [String: Any] {
                merged[name] = merge(own, over: value)
            } else {
                merged[name] = value
            }
        }
        return merged
    }

    /// How many choices a request asks for, at least one.
    static func choices(_ object: [String: Any]) -> Int {
        guard let n = (object["n"] as? NSNumber)?.doubleValue, n.isFinite else { return 1 }
        return Int(min(max(n.rounded(.up), 1), 1_000_000))
    }

    struct Answer: Sendable {
        var status: Int
        var body: Data
        /// Lowercased names.
        var headers: [String: String] = [:]
    }

    /// Sends the request, timed out at what's left of the deadline. A client
    /// that hangs up closes it, which stops nothing the provider started.
    private func send(_ request: URLRequest, timeout: TimeInterval) async throws -> Answer {
        let seconds = max(0.1, timeout)
        var timed = request
        timed.timeoutInterval = seconds
        let request = timed, session = session
        return try await withThrowingTaskGroup(of: Answer.self) { group in
            group.addTask {
                do {
                    let (data, response) = try await session.data(for: request)
                    let http = response as? HTTPURLResponse
                    var headers: [String: String] = [:]
                    for (name, value) in http?.allHeaderFields ?? [:] {
                        if let name = name as? String { headers[name.lowercased()] = "\(value)" }
                    }
                    return Answer(status: http?.statusCode ?? 0, body: data, headers: headers)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as URLError where error.code == .cancelled {
                    throw Task.isCancelled ? CancellationError() as any Error : HostError.unavailable("cancelled")
                } catch let error as URLError where error.code == .timedOut {
                    throw HostError.unavailable("the endpoint didn't answer in \(Int(seconds.rounded())) s")
                } catch {
                    throw HostError.unavailable("the endpoint didn't answer: \(error.localizedDescription)")
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw HostError.unavailable("the endpoint didn't answer in \(Int(seconds.rounded())) s")
            }
            defer { group.cancelAll() }
            guard var first = try await group.next() else { throw CancellationError() }
            // An answer that echoes the key, even a 200, has it taken out
            // before it goes anywhere: to a client, a log, or a peer.
            if let key { first.body = key.redact(first.body) }
            return first
        }
    }

    /// What the endpoint's answer means (docs/design.md, *What its answers
    /// mean*).
    func interpret(_ answer: Answer, asked: [String: Any], seconds: Double) throws -> HostReply {
        let object = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        switch answer.status {
        case 200..<300:
            limits.answered()
            guard let object else {
                throw HostError.failed(status: 502, message: "the endpoint's answer isn't JSON")
            }
            let choice = (object["choices"] as? [[String: Any]])?.first
            if choice?["finish_reason"] as? String == "content_filter" {
                return decline("\(info.id) declined the content: the provider's content filter",
                               code: "content_filter")
            }
            if Self.asksForJSON(asked), !Self.parses(choice) {
                return decline("\(info.id) didn't answer with the JSON the request asked for",
                               code: "unsupported_by_model")
            }
            lock.withLock { typical = typical.map { 0.7 * $0 + 0.3 * seconds } ?? seconds }
            return HostReply(status: answer.status, body: answer.body, model: answered(object))
        case 429:
            limits.backOff(retryAfter: Self.retryAfter(answer.headers, now: limits.now))
            changed()
            throw HostError.busy("the endpoint said it's busy")
        case 401:
            throw refused(answer.status)
        case 403 where !Self.isModeration(object):
            throw refused(answer.status)
        case 400..<500 where Self.isModeration(object):
            limits.answered()
            return decline("\(info.id) declined the content: \(message(answer.body))", code: "content_filter")
        case 413:
            limits.answered()
            return tooLong(answer.body)
        case 400..<500 where Self.isTooLong(object):
            limits.answered()
            return tooLong(answer.body)
        case 408:
            throw HostError.unavailable("the endpoint timed out")
        case 400..<500:
            limits.answered()
            return HostReply(status: answer.status, body: Data(redact(answer.body).utf8), model: info)
        default:
            throw HostError.failed(status: answer.status, message: message(answer.body))
        }
    }

    /// The key was refused: the host fails until its owner changes it.
    private func refused(_ status: Int) -> HostError {
        set(.failed("the endpoint refused the key (\(status)); change the key to try again"))
        return HostError.failed(status: status, message: "the endpoint refused the key")
    }

    private func tooLong(_ body: Data) -> HostReply {
        decline("the request is too long for \(info.id): \(message(body))", code: "context_length_exceeded")
    }

    private func decline(_ message: String, code: String) -> HostReply {
        HostReply(status: 400, body: ChatCompletionResult.error(message, code: code), model: info,
                  retryElsewhere: true)
    }

    /// The model, with the fingerprint the answer gives: `remote:`, the
    /// endpoint, the model the answer names, the provider that answered
    /// when it says, as OpenRouter does, and its own fingerprint. It's the
    /// provider's word, which conflux can't check.
    private func answered(_ object: [String: Any]) -> ModelInfo {
        var model = info
        var fingerprint = "remote:\(endpoint.name)/\(object["model"] as? String ?? settings.upstreamID)"
        if let provider = object["provider"] as? String, !provider.isEmpty { fingerprint += ":\(provider)" }
        if let own = object["system_fingerprint"] as? String, !own.isEmpty { fingerprint += ":\(own)" }
        model.fingerprint = fingerprint
        return model
    }

    /// The upstream's message, short and without the key.
    private func message(_ body: Data) -> String {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let text = (object?["error"] as? [String: Any])?["message"] as? String
            ?? object?["message"] as? String
            ?? String(decoding: body.prefix(200), as: UTF8.self)
        return redact(Data(text.prefix(200).utf8))
    }

    private func redact(_ body: Data) -> String {
        let text = String(decoding: body, as: UTF8.self)
        return key?.redact(text) ?? text
    }

    static func why(_ availability: HostAvailability) -> String? {
        switch availability {
        case .starting(let why), .failed(let why), .paused(let why), .limited(_, let why): why
        case .offline: "the endpoint isn't served"
        case .available: nil
        }
    }

    // MARK: Reading answers

    static func asksForJSON(_ request: [String: Any]) -> Bool {
        let type = (request["response_format"] as? [String: Any])?["type"] as? String
        return type == "json_object" || type == "json_schema"
    }

    /// Whether the first choice's content is JSON, as a request asking for
    /// it needs. A choice that calls tools instead has answered.
    static func parses(_ choice: [String: Any]?) -> Bool {
        guard let message = choice?["message"] as? [String: Any] else { return false }
        guard let content = message["content"] as? String else { return message["tool_calls"] != nil }
        var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // Some models fence their JSON in Markdown even when asked not to.
        if text.hasPrefix("```") {
            text = text.drop { $0 != "\n" }.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasSuffix("```") { text = String(text.dropLast(3)) }
        }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil
            && (text.hasPrefix("{") || text.hasPrefix("["))
    }

    private static func words(_ error: [String: Any]?) -> String {
        guard let error = (error?["error"] as? [String: Any]) ?? error else { return "" }
        return [error["code"], error["type"], error["message"]].compactMap { $0.map { "\($0)" } }
            .joined(separator: " ").lowercased()
    }

    /// A refusal the provider marks as moderation or a content filter.
    static func isModeration(_ error: [String: Any]?) -> Bool {
        let text = words(error)
        return ["moderation", "content_filter", "content filter", "content_policy", "content policy", "flagged",
                "guardrail", "safety"].contains { text.contains($0) }
    }

    /// A refusal because the request is too long for the model.
    static func isTooLong(_ error: [String: Any]?) -> Bool {
        let text = words(error)
        return ["context_length_exceeded", "context length", "context window", "maximum context", "too many tokens",
                "prompt is too long", "input is too long", "too long for"].contains { text.contains($0) }
    }

    /// `Retry-After` in seconds, or as an HTTP date.
    static func retryAfter(_ headers: [String: String], now: Date) -> TimeInterval? {
        guard let value = headers["retry-after"] else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(trimmed) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: trimmed).map { max(0, $0.timeIntervalSince(now)) }
    }
}

/// A flag set from any task.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
#endif
