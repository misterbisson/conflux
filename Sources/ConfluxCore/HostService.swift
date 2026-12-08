import Foundation

/// The protocol between a gateway and a host on another device: HTTP, carried
/// over iroh. Version 0, in the paths, until apple-iroh lets conflux name its
/// own ALPN (docs/plan.md, *apple-iroh changes*).
public enum HostProtocol {
    public static let version = 0
    public static let statusPath = "/conflux/0/host"
    public static let completePath = "/conflux/0/complete"
    /// Stops the completion named by `Conflux-Request-ID`, if it's still
    /// running or waiting: a hedged copy that lost.
    public static let cancelPath = "/conflux/0/cancel"
    /// Names one copy of a request, on a completion and on a cancel.
    public static let requestIDHeader = "Conflux-Request-ID"
    /// What became of a request sent to a host: `completed`, `rejected`
    /// (the runtime refused it, a 4xx to pass on), `unsuitable` (refused
    /// here, but another host might take it: declined content, or too long
    /// for this model), `busy`, `unavailable`, `failed` (the runtime answered
    /// with a server error, so the host is up and another try may work), or
    /// `cancelled` by the gateway that sent it. Gateways that predate
    /// `unsuitable` pass it on as a 4xx, and those that predate `failed` read
    /// it as a server error, from its 5xx status.
    public static let outcomeHeader = "Conflux-Outcome"
    /// On a status request: the `generation` the gateway last saw. The host
    /// answers once its status has changed since, or after `Conflux-Wait`
    /// seconds, whichever is first.
    public static let afterHeader = "Conflux-After"
    public static let waitHeader = "Conflux-Wait"
    /// The longest a status request waits for a change.
    public static let longestWait: TimeInterval = 5
    /// On a completion: `1` if the request was sent ahead and may wait on the
    /// host for its next free slot.
    public static let prefetchHeader = "Conflux-Prefetch"
    /// On a completion's answer: how the host's slots stand once the request
    /// has left its slot, as `generation capacity active held`, so the
    /// gateway needn't wait for the status that says the same.
    public static let slotsHeader = "Conflux-Slots"
    /// The files of the model the host serves, listed (`PeerFileList`), and
    /// each by its role below it: `…/files/model`, `…/files/projector`.
    public static let filesPath = "/conflux/0/files"
    /// On a status request, a completion or a cancel: which of the device's
    /// hosts it's for, by the ID its status lists in `hosts`. Without it,
    /// the device's first host: its model file's, or Apple's model when it
    /// has no model file. Hosts before it was added ignore it, so a gateway
    /// sends it only to a host whose status listed `hosts`.
    public static let hostHeader = "Conflux-Host"
    /// On a completion: why the gateway sent it to a backstop, `declined`,
    /// `deadline` or `unavailable`, or `named` when the request named the
    /// backstop's exact ID in `Conflux-Models`. A backstop declines a
    /// request without it, `unsuitable`, unless the body's `model` is its
    /// exact ID, so a gateway from before backstops can't send it work
    /// first.
    public static let backstopHeader = ContractHeader.backstop
    /// On a completion's answer: seconds until the host takes its next
    /// request, when it's allowed none now, as `limited_seconds` says in a
    /// status. A paid endpoint out of requests refuses one `busy`, and this
    /// tells the gateway how long to wait without waiting for the status.
    public static let limitedHeader = "Conflux-Limited"
    /// On a status request, a completion or a cancel: what the gateway
    /// knows of a model beyond what every gateway does, comma-separated.
    /// `paid` says it reads `paid` and `remote` on a model and keeps their
    /// rules: nothing sent ahead, no hedged copy, never a request for
    /// `local`. A host lists a paid model, and answers for it, only to a
    /// gateway that says so: one from before reads it as a model like any
    /// other, and could send it hedged copies, each billed.
    public static let knowsHeader = "Conflux-Knows"
    /// What this version's gateways send in `Conflux-Knows`.
    public static let knows = "paid"
}

/// What a host tells gateways about itself, polled every second.
struct HostStatus: Codable, Equatable {
    var `protocol`: Int
    var model: ModelInfo?
    /// `available`, `starting`, `paused`, `failed` or `offline`.
    var availability: String
    var detail: String?
    /// Slots it takes work in now, after its owner's intent and resource
    /// policy.
    var capacity: Int
    var active: Int
    var typicalSeconds: Double?
    /// Seconds the host has had a free slot since it started, counted by
    /// the host. A gateway can't see slots other gateways use, so it takes
    /// this to measure the time the host sat idle while its work waited.
    /// Optional: hosts before it was added don't send it.
    var freeSeconds: Double?
    /// Slot-seconds the host has spent running requests, from any gateway,
    /// and slot-seconds it has offered, since it started, counted by the
    /// host. A gateway takes the difference between two statuses as the
    /// host's utilization over that time. Optional: hosts before they were
    /// added don't send them.
    var busySlotSeconds: Double?
    var slotSeconds: Double?
    /// Requests sent ahead, waiting for a slot. Nil from hosts before host
    /// pull.
    var held: Int?
    /// Counts the host's status changes, for `Conflux-After`. Nil from
    /// hosts before host pull, which answer at once.
    var generation: Int?
    /// What kind of device it is: chip, cores and memory, nothing that
    /// identifies it. Nil from hosts before it was added.
    var hardware: HardwareInfo?
    /// The ID of the host this status describes, on its device. Nil from
    /// hosts before a device could serve more than one to its peers.
    var host: String?
    /// Every host the device serves to its peers, by ID, the one it answers
    /// for by default first. A gateway asks for the others by name, with
    /// `Conflux-Host`. Nil from hosts before it was added.
    var hosts: [String]?
    /// Seconds until the host takes its next request, when it's allowed
    /// none now: a paid endpoint that used its requests for the minute or
    /// the day, or whose provider said it's busy. `detail` says which. Its
    /// requests are counted here, whichever gateway sent them, so every
    /// gateway waits. `availability` says what gateways from before it was
    /// added read: `available` with no capacity for a wait of a minute or
    /// less, and `paused` for a longer one.
    var limitedSeconds: Double?

    init(_ host: HostSnapshot?, generation: Int? = nil, hardware: HardwareInfo? = HardwareInfo.current,
         hosts: [String]? = nil) {
        self.protocol = HostProtocol.version
        self.host = host?.id
        self.hosts = hosts
        model = host?.model
        capacity = host?.capacity ?? 0
        active = host?.active ?? 0
        typicalSeconds = host?.typicalSeconds
        freeSeconds = host?.freeSeconds
        busySlotSeconds = host?.busySlotSeconds
        slotSeconds = host?.slotSeconds
        held = host?.held ?? 0
        self.generation = generation
        self.hardware = hardware
        switch host?.state {
        case nil:
            (availability, detail) = ("offline", "this device isn't serving a model")
        case .ready, .busy, .draining:
            (availability, detail) = ("available", nil)
        case .paused(let why):
            (availability, detail) = ("paused", why)
        case .starting(let why):
            (availability, detail) = ("starting", why)
        case .failed(let why):
            (availability, detail) = ("failed", why)
        case .offline:
            (availability, detail) = ("offline", nil)
        }
    }

    /// What the status says, received at `received`: limited until then
    /// plus `limited_seconds`, while that's still ahead.
    func hostAvailability(received: Date) -> HostAvailability {
        if let limitedSeconds, availability == "available" || availability == "paused" {
            let until = received.addingTimeInterval(limitedSeconds)
            if until > Date() { return .limited(until: until, detail ?? "limited") }
        }
        return hostAvailability
    }

    var hostAvailability: HostAvailability {
        switch availability {
        case "available": .available
        case "starting": .starting(detail ?? "starting")
        case "paused": .paused(detail ?? "paused")
        case "failed": .failed(detail ?? "failed")
        default: .offline
        }
    }
}

/// Serves this device's own hosts to other devices' gateways. It listens on
/// loopback, where apple-iroh carries peers' streams to it, and accepts only
/// connections this process opened, so a program on this Mac can't use it to
/// get around the gateway's token.
final class HostService: Sendable {
    let scheduler: Scheduler
    /// What this device serves now, which changes as its owner turns a
    /// model on or off while it serves.
    private let served: Served

    final class Served: @unchecked Sendable {
        private let lock = NSLock()
        private var hostIDs: [String]
        private var files: [PeerFile.Role: String]

        init(hostIDs: [String], files: [PeerFile.Role: String]) {
            self.hostIDs = hostIDs
            self.files = files
        }

        var now: (hostIDs: [String], files: [PeerFile.Role: String]) { lock.withLock { (hostIDs, files) } }

        func set(hostIDs: [String], files: [PeerFile.Role: String]) {
            lock.withLock {
                self.hostIDs = hostIDs
                self.files = files
            }
        }
    }

    /// This device's hosts, the one it answers for by default first: none
    /// when it serves no model and only uses peers'. Peers' gateways read the
    /// list in each status, and follow it as it changes.
    var hostIDs: [String] { served.now.hostIDs }
    /// The files this device's host serves, by role: the only files it
    /// sends, whatever a request names.
    var files: [PeerFile.Role: String] { served.now.files }

    /// Changes what this device serves, while it runs.
    func update(hostIDs: [String], files: [PeerFile.Role: String]) {
        served.set(hostIDs: hostIDs, files: files)
    }
    /// Completions running or waiting, by request ID, so a gateway can cancel
    /// them, and IDs cancelled before their request arrived.
    private let running = Running()

    final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [String: Task<Outcome, Never>] = [:]
        private var early: [String: Date] = [:]

        /// Whether this request was cancelled before it arrived.
        func cancelledEarly(_ id: String) -> Bool {
            lock.withLock {
                early = early.filter { $0.value > Date().addingTimeInterval(-60) }
                return early.removeValue(forKey: id) != nil
            }
        }

        /// Registers a completion, unless it was cancelled in the meantime.
        func start(_ id: String, _ task: Task<Outcome, Never>) -> Bool {
            lock.withLock {
                if early.removeValue(forKey: id) != nil { return false }
                tasks[id] = task
                return true
            }
        }

        func finish(_ id: String) { lock.withLock { _ = tasks.removeValue(forKey: id) } }

        /// Whether a running completion was cancelled. Remembered for a
        /// minute either way, in case the request is still on its way.
        func cancel(_ id: String) -> Bool {
            lock.withLock {
                guard let task = tasks.removeValue(forKey: id) else {
                    early[id] = Date()
                    return false
                }
                task.cancel()
                return true
            }
        }
    }

    init(scheduler: Scheduler, hostIDs: [String], files: [PeerFile.Role: String] = [:]) {
        self.scheduler = scheduler
        served = Served(hostIDs: hostIDs, files: files)
    }

    convenience init(scheduler: Scheduler, hostID: String?, files: [PeerFile.Role: String] = [:]) {
        self.init(scheduler: scheduler, hostIDs: hostID.map { [$0] } ?? [], files: files)
    }

    /// The host whose files it serves: the device's first, the model file's.
    var hostID: String? { hostIDs.first }

    /// The hosts a gateway may use, the one it answers for by default
    /// first: all of them for one that says it knows `paid`, and otherwise
    /// all but the paid ones, which it would take for models like any other.
    func hostIDs(for request: HTTPRequest) async -> [String] {
        let ids = hostIDs
        let knows = request.header(HostProtocol.knowsHeader)?.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        if knows.contains("paid") { return ids }
        let paid = await scheduler.paidHosts(among: ids)
        return ids.filter { !paid.contains($0) }
    }

    /// The host a request is for: the one `Conflux-Host` names, or the
    /// first, of those this gateway may use. Nil when it names one this
    /// device doesn't serve it, or it serves it none.
    func host(for request: HTTPRequest) async -> String? {
        let ids = await hostIDs(for: request)
        guard let named = request.header(HostProtocol.hostHeader) else { return ids.first }
        return ids.contains(named) ? named : nil
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        switch (request.method, request.path) {
        case ("GET", HostProtocol.statusPath):
            let after = request.header(HostProtocol.afterHeader).flatMap(Int.init)
            let wait = request.header(HostProtocol.waitHeader).flatMap(TimeInterval.init)
                .map { min(max(0, $0), HostProtocol.longestWait) } ?? 0
            let visible = await hostIDs(for: request)
            var status = HostStatus(nil, generation: 0, hosts: visible)
            if let hostID = await host(for: request) {
                let (host, generation) = await scheduler.status(of: hostID, after: after, wait: wait)
                status = HostStatus(host, generation: generation, hosts: visible)
                // Listed but not in the scheduler: say which host this is.
                status.host = hostID
                // A paid endpoint's model runs on no hardware of the owner's.
                if host?.model?.remote == true { status.hardware = nil }
                if let limit = await scheduler.limit(of: hostID) {
                    status.limitedSeconds = max(0, limit.until.timeIntervalSinceNow)
                    status.detail = limit.reason
                }
            } else if let named = request.header(HostProtocol.hostHeader) {
                status.detail = "this device doesn't serve \(named) now"
                if after != nil { try? await Task.sleep(for: .seconds(wait)) }
            } else if after != nil {
                // Nothing will change: don't have the gateway ask again at once.
                try? await Task.sleep(for: .seconds(wait))
            }
            let body = (try? HostService.encoder.encode(status)) ?? Data()
            return HTTPResponse(status: 200, headers: [("Content-Type", "application/json")], body: body)
        case ("POST", HostProtocol.completePath):
            return await complete(request)
        case ("POST", HostProtocol.cancelPath):
            guard let id = request.header(HostProtocol.requestIDHeader) else {
                return Gateway.error(400, "name the request in \(HostProtocol.requestIDHeader)",
                                     type: "invalid_request_error")
            }
            return .json(200, ["cancelled": running.cancel(id)])
        case ("GET", HostProtocol.filesPath):
            return await listFiles()
        case ("GET", let path) where path.hasPrefix(HostProtocol.filesPath + "/"):
            return await serveFile(String(path.dropFirst(HostProtocol.filesPath.count + 1)), for: request)
        default:
            return Gateway.error(404, "no such endpoint: \(request.path)", type: "invalid_request_error")
        }
    }

    func complete(_ request: HTTPRequest) async -> HTTPResponse {
        let deadline = request.header(ContractHeader.timeout).flatMap(TimeInterval.init)
            .map { Date().addingTimeInterval($0) }
        guard let hostID = await host(for: request) else {
            let message = request.header(HostProtocol.hostHeader).map { "this device doesn't serve \($0) now" }
                ?? "this device serves no model"
            return HTTPResponse(status: 503, headers: [("Content-Type", "application/json"),
                                                       (HostProtocol.outcomeHeader, "unavailable")],
                                body: ChatCompletionResult.error(message, type: "server_error"))
        }
        let prefetch = request.header(HostProtocol.prefetchHeader) == "1"
        // Any mark will do, a newer gateway's reason included: only a
        // request with none is held to the backstop's rule.
        let backstop = request.header(HostProtocol.backstopHeader).flatMap { $0.isEmpty ? nil : $0 }
            .map { BackstopReason(rawValue: $0) ?? .named }
        let id = request.header(HostProtocol.requestIDHeader)
        let outcome: Outcome
        if let id, running.cancelledEarly(id) {
            outcome = .cancelled
        } else {
            let scheduler = self.scheduler, body = request.body
            let task = Task {
                await scheduler.run(body, onHost: hostID, deadline: deadline, prefetch: prefetch, backstop: backstop)
            }
            if let id, !running.start(id, task) { task.cancel() }
            // The gateway that sent it closed the connection: it won't read
            // the answer, so the slot goes to other work.
            outcome = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }
        if let id { running.finish(id) }
        let (host, generation) = await scheduler.status(of: hostID, after: nil, wait: 0)
        var slots = [(HostProtocol.slotsHeader,
                      "\(generation) \(host?.capacity ?? 0) \(host?.active ?? 0) \(host?.held ?? 0)")]
        if let limit = await scheduler.limit(of: hostID) {
            slots.append((HostProtocol.limitedHeader, String(format: "%.1f", max(0, limit.until.timeIntervalSinceNow))))
        }
        func reply(_ status: Int, _ outcome: String, _ body: Data,
                   _ headers: [(name: String, value: String)] = []) -> HTTPResponse {
            HTTPResponse(status: status, headers: [("Content-Type", "application/json"),
                                                   (HostProtocol.outcomeHeader, outcome)] + slots + headers, body: body)
        }
        switch outcome {
        case .completed(let result, let model):
            // Named here, by the host that ran it.
            return reply(result.status, "completed", Gateway.attribute(result.body, to: model))
        case .rejected(let result, let model):
            return reply(result.status, result.retryElsewhere ? "unsuitable" : "rejected",
                         Gateway.attribute(result.body, to: model))
        case .busy(let retryAfter):
            return reply(429, "busy", ChatCompletionResult.error("no free slot", type: "rate_limit_error"),
                         [(ContractHeader.retryAfter, String(retryAfter))])
        case .unavailable(let retryAfter, let message):
            return reply(503, "unavailable", ChatCompletionResult.error(message, type: "server_error"),
                         [(ContractHeader.retryAfter, String(retryAfter))])
        case .failed(let status, let message):
            return reply(max(500, status), "failed", ChatCompletionResult.error(message, type: "server_error"))
        case .unknownModel(let message):
            return reply(503, "unavailable", ChatCompletionResult.error(message, type: "server_error"))
        case .unsupported(let message):
            // A gateway's answer, which a host's requests never get.
            return reply(400, "unsuitable", ChatCompletionResult.error(message, code: "unsupported_by_model"))
        case .draining(let retryAfter):
            // A gateway's answer, which a host's requests never get.
            return reply(503, "unavailable", ChatCompletionResult.error("draining", type: "server_error"),
                         [(ContractHeader.retryAfter, String(retryAfter))])
        case .cancelled:
            return reply(409, "cancelled", ChatCompletionResult.error("cancelled by the gateway that sent it",
                                                                      type: "server_error"))
        }
    }

    /// The files, each with its size and SHA-256. The host hashed them as
    /// it started, so this is a lookup in `FileHash`'s cache, or waits for
    /// that hashing to finish. A transfer holds no slot.
    func listFiles() async -> HTTPResponse {
        var listed: [PeerFile] = []
        for role in PeerFile.Role.allCases {
            guard let path = files[role] else { continue }
            do {
                listed.append(PeerFile(role: role, name: URL(fileURLWithPath: path).lastPathComponent,
                                       size: try Self.size(of: path), sha256: try await FileHash.sha256(of: path)))
            } catch {
                return Gateway.error(503, "can't read the model's files: \(error.localizedDescription)",
                                     type: "server_error")
            }
        }
        var list = PeerFileList(files: listed)
        if !listed.isEmpty, let hostID, let model = await scheduler.status(of: hostID, after: nil, wait: 0).0?.model {
            list.modelID = model.id
            // Provisional until the host has hashed its files.
            list.fingerprint = model.fingerprint == "identifying" ? nil : model.fingerprint
        }
        let body = (try? PeerFileList.encoder.encode(list)) ?? Data()
        return HTTPResponse(status: 200, headers: [("Content-Type", "application/json")], body: body)
    }

    /// One of the files, by its role, with `Range` for resuming. A name that
    /// isn't one of the roles is refused: a path never comes from a request.
    func serveFile(_ name: String, for request: HTTPRequest) async -> HTTPResponse {
        guard let role = PeerFile.Role(rawValue: name), let path = files[role] else {
            return Gateway.error(404, "this device serves no such file", type: "invalid_request_error")
        }
        do {
            let size = try Self.size(of: path)
            let digest = try await FileHash.sha256(of: path)
            return .file(at: path, size: size, etag: digest, for: request)
        } catch {
            return Gateway.error(503, "can't read the model's files: \(error.localizedDescription)",
                                 type: "server_error")
        }
    }

    static func size(of path: String) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()
}
