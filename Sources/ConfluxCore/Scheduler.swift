import Foundation

/// What became of one request.
public enum Outcome: Sendable, Equatable {
    /// The runtime answered successfully. `model` is what ran.
    case completed(HostReply, model: ModelInfo)
    /// The runtime refused the request itself (a 4xx). Passed on, naming
    /// `model`, the model that refused. When several declined, it's the last.
    case rejected(HostReply, model: ModelInfo)
    /// No slot in time: 429.
    case busy(retryAfter: Int)
    /// Hosts failed and time ran out, or no host for an accepted model is up: 503.
    case unavailable(retryAfter: Int, message: String)
    /// The runtime answered with a server error: a host's answer to another
    /// device's gateway, which may try again. A gateway's own clients get
    /// `unavailable` instead.
    case failed(status: Int, message: String)
    /// No host has served a model this request accepts: 404.
    case unknownModel(String)
    /// Models it accepts are served, but none can take what its body needs,
    /// such as an image or `tools`: 400, `unsupported_by_model`, at once.
    case unsupported(String)
    /// This gateway is draining: it finishes what clients already sent it
    /// and takes nothing new. 503.
    case draining(retryAfter: Int)
    /// Whoever sent it cancelled it: another device's gateway, for a hedged
    /// copy that lost, or a client that closed its connection, which isn't
    /// there to read the answer.
    case cancelled
}

public struct SchedulerConfig: Sendable {
    /// How long a request without a deadline may wait for a slot.
    public var defaultQueueWait: TimeInterval = 30
    /// The longest a request without a deadline may run.
    public var maxExecution: TimeInterval = 600
    /// Answer this long before a client's deadline, so the answer arrives in time.
    public var margin: TimeInterval = 1
    /// How long a finished result is kept for clients that retry with the same key.
    public var idempotencyTTL: TimeInterval = 900
    public var idempotencyCapacity = 1000
    /// Send one request ahead to fast hosts on other devices, to wait there
    /// for their next free slot, so the slot doesn't sit idle for a round
    /// trip (docs/design.md, *Hosts pull*).
    public var prefetch = true
    /// A host is fast enough to take a request ahead when its typical time is
    /// at most this many times the quickest compatible host's...
    public var prefetchFactor = 1.5
    /// ...and at most this many seconds. A round trip matters less against
    /// a long request, and a request waiting behind one is held back longer.
    public var prefetchUpTo: TimeInterval = 20
    /// At the tail of a batch, when nothing waits, send a copy of a request
    /// that has run well past its host's typical time to an idle host, take
    /// the first answer, and cancel the other (docs/design.md, *Failures and
    /// stragglers*).
    public var hedge = true
    /// Well past is this many times the host's typical time.
    public var hedgeAfter = 2.0
    /// The event log writes a host's new state once it has held this long,
    /// so a moment's blip, which the summaries count, isn't a line of its
    /// own...
    public var eventSettle: TimeInterval = 5
    /// ...and at most one line per host this often, so a host that keeps
    /// changing can't fill it. Each line keeps the time its state began.
    public var eventGap: TimeInterval = 60
    /// How often it sums up what each host did.
    public var eventSummary: TimeInterval = 300

    public init() {}
}

/// How the person running a host wants it to behave.
public enum OwnerIntent: String, Sendable, Codable {
    case serving
    /// Finish what's running, take nothing new.
    case draining
    /// Take nothing new.
    case paused
}

/// The state a host is in, as the design defines it.
public enum HostState: Sendable, Equatable {
    case ready
    case busy
    case draining
    case paused(String)
    case starting(String)
    case failed(String)
    case offline

    public var label: String {
        switch self {
        case .ready: "Ready"
        case .busy: "Busy"
        case .draining: "Draining"
        case .paused: "Paused"
        case .starting: "Starting"
        case .failed: "Failed"
        case .offline: "Offline"
        }
    }

    public var detail: String? {
        switch self {
        case .paused(let why), .starting(let why), .failed(let why): why
        default: nil
        }
    }
}

/// What went wrong with requests sent to hosts, by kind.
public struct FailureCounts: Sendable, Equatable {
    /// Nothing answered: refused, reset, timed out, or the host was lost.
    public var unavailable = 0
    /// The runtime answered with a server error.
    public var failed = 0
    /// The host had no free slot when the request reached it: another
    /// gateway took it first. Not the host's fault.
    public var busy = 0
    /// The client's deadline passed while the request ran. Not the host's
    /// fault either.
    public var deadline = 0

    public init(unavailable: Int = 0, failed: Int = 0, busy: Int = 0, deadline: Int = 0) {
        self.unavailable = unavailable
        self.failed = failed
        self.busy = busy
        self.deadline = deadline
    }

    /// The ones that count against a host: not answering, and server errors.
    public var hostFaults: Int { unavailable + failed }
    public var total: Int { unavailable + failed + busy + deadline }

    /// A host that said busy answered, and nothing ran there, so it's busy
    /// however near the deadline the answer came.
    mutating func record(_ error: HostError, outOfTime: Bool) {
        switch error {
        case .busy: busy += 1
        case _ where outOfTime: deadline += 1
        case .unavailable: unavailable += 1
        case .failed: failed += 1
        case .cancelled: break
        }
    }
}

/// Why a request went to a backstop: a model that answers only when no
/// other host the request accepts can take it (docs/design.md, What `any`
/// promises). Clients read it in `Conflux-Backstop`, and backstops require
/// it in the host protocol.
public enum BackstopReason: String, Sendable, Equatable, CaseIterable {
    /// Every other host it accepts declined it.
    case declined
    /// Waiting for a slot on another host would miss its deadline.
    case deadline
    /// No other host it accepts is serving.
    case unavailable
    /// It named the backstop by its exact ID, in `Conflux-Models`, so it
    /// isn't a backstop's request at all. Only in the host protocol, where
    /// the host can't see that header: never in a response.
    case named

    /// Why, as a client reads it in `Conflux-Backstop`: nil for `named`.
    public var forClients: BackstopReason? { self == .named ? nil : self }
}

/// What a backstop answered, by why it was sent there.
public struct BackstopCounts: Sendable, Equatable {
    public var declined = 0
    public var deadline = 0
    public var unavailable = 0

    public init(declined: Int = 0, deadline: Int = 0, unavailable: Int = 0) {
        self.declined = declined
        self.deadline = deadline
        self.unavailable = unavailable
    }

    public var total: Int { declined + deadline + unavailable }

    mutating func record(_ reason: BackstopReason) {
        switch reason {
        case .declined: declined += 1
        case .deadline: deadline += 1
        case .unavailable: unavailable += 1
        case .named: break
        }
    }
}

/// Requests a host declined that another host might take: refusals with
/// `HostReply.retryElsewhere`. Not failures, so they don't count against a
/// host, but each costs a slot for as long as it took, and the request's
/// time, so they're counted apart.
public struct DeclineCounts: Sendable, Equatable {
    /// The model declined the content.
    public var content = 0
    /// The request was too long for the model.
    public var length = 0
    /// The request asked for something the model or its runtime doesn't do.
    public var unsupported = 0
    /// Seconds spent on requests that were declined, slot time that
    /// answered nothing.
    public var seconds: Double = 0

    public init(content: Int = 0, length: Int = 0, unsupported: Int = 0, seconds: Double = 0) {
        self.content = content
        self.length = length
        self.unsupported = unsupported
        self.seconds = seconds
    }

    public var total: Int { content + length + unsupported }

    /// Counts a decline by its `error.code`. A code it doesn't know is
    /// counted as unsupported.
    mutating func record(_ reply: HostReply, seconds: Double) {
        switch Self.code(of: reply.body) {
        // A backstop refusing a request its gateway didn't mark for it:
        // the gateway's doing, from before backstops, not the model's.
        case "backstop_only": return
        case "content_filter": content += 1
        case "context_length_exceeded": length += 1
        default: unsupported += 1
        }
        self.seconds += seconds
    }

    static func code(of body: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return (object?["error"] as? [String: Any])?["code"] as? String
    }
}

/// Why the last request that failed on a host failed, and when: what the
/// failure counts leave out, so the reason can be read on the gateway's
/// device rather than dug out of the failing one's log.
public struct HostFailure: Sendable, Equatable {
    public var reason: String
    public var at: Date

    public init(reason: String, at: Date) {
        self.reason = reason
        self.at = at
    }

    /// "3 min ago: runtime answered 500: …", for the window.
    public func summary(now: Date = Date()) -> String {
        "\(Self.ago(now.timeIntervalSince(at))): \(reason)"
    }

    static func ago(_ seconds: TimeInterval) -> String {
        let seconds = max(0, Int(seconds))
        switch seconds {
        case ..<60: return "\(seconds) s ago"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86400) d ago"
        }
    }
}

public struct HostSnapshot: Sendable, Equatable, Identifiable {
    public var id: String
    public var model: ModelInfo?
    public var state: HostState
    public var slots: Int
    public var capacity: Int
    public var active: Int
    public var completed: Int
    public var failures: FailureCounts
    /// Requests it declined that another host might take, by this
    /// gateway's count.
    public var declined: DeclineCounts
    /// Smoothed seconds per request it completed, once there's history.
    public var typicalSeconds: Double?
    /// How quickly it reads and writes, from the answers it completed, for
    /// a request's expected time. Empty for a host whose answers carry no
    /// timings, such as Apple's model's.
    public var pace: HostPace
    /// Completions in the last ten minutes, scaled to an hour.
    public var perHour: Double
    /// Seconds this host had a free slot while work it could run waited at
    /// this gateway. Should stay near zero.
    public var idleWithWorkSeconds: Double
    /// Seconds this host has had a free slot at all, by its own count. A
    /// host reports it to peers' gateways, which can't see its slots.
    public var freeSeconds: Double
    /// Requests sent ahead and waiting for a slot: on this Mac's host, from
    /// peers' gateways; on a peer's, as it last said.
    public var held: Int
    /// Requests sent ahead: to a peer's host by this gateway, or taken ahead
    /// by this Mac's host.
    public var prefetched: Int
    /// What kind of device it runs on, when known.
    public var hardware: HardwareInfo?
    /// Busy slot-seconds over offered slot-seconds in the last ten minutes,
    /// 0 to 1: how much of what the host offers it uses. Nil when it offered
    /// no slot. For a peer's host, as the host counts it, whichever gateway
    /// sent the work, when it says; otherwise this gateway's share.
    public var utilization: Double?
    /// How long its requests took in the last ten minutes, from this
    /// gateway: the median, and the tail that the typical time, which
    /// follows the median, doesn't show.
    public var requestSeconds: Percentiles?
    /// Slot-seconds spent running requests, and offered, since it was first
    /// added, by this scheduler's count. A host reports its own to peers'
    /// gateways, which can't see the slots other gateways use.
    public var busySlotSeconds: Double
    public var slotSeconds: Double
    /// Times it left this scheduler and was added again: a peer's host when
    /// the peer reconnects or lists it again. Its counts carry over.
    public var rejoined: Int
    /// The last request that failed on it, by this scheduler's count: why,
    /// and when. Kept, like its counts, if it leaves and comes back.
    public var lastFailure: HostFailure?
    /// What it answered as a backstop, by why each request was sent to it.
    public var backstop: BackstopCounts
    /// A paid host's limits and today's spend.
    public var spend: HostSpend?

    public init(id: String, model: ModelInfo? = nil, state: HostState, slots: Int = 0, capacity: Int = 0,
                active: Int = 0, completed: Int = 0, failures: FailureCounts = FailureCounts(),
                declined: DeclineCounts = DeclineCounts(), typicalSeconds: Double? = nil, perHour: Double = 0,
                idleWithWorkSeconds: Double = 0,
                freeSeconds: Double = 0, held: Int = 0, prefetched: Int = 0, hardware: HardwareInfo? = nil,
                utilization: Double? = nil, requestSeconds: Percentiles? = nil, busySlotSeconds: Double = 0,
                slotSeconds: Double = 0, rejoined: Int = 0, lastFailure: HostFailure? = nil,
                pace: HostPace = HostPace(), backstop: BackstopCounts = BackstopCounts(), spend: HostSpend? = nil) {
        self.id = id
        self.model = model
        self.state = state
        self.slots = slots
        self.capacity = capacity
        self.active = active
        self.completed = completed
        self.failures = failures
        self.declined = declined
        self.typicalSeconds = typicalSeconds
        self.pace = pace
        self.perHour = perHour
        self.idleWithWorkSeconds = idleWithWorkSeconds
        self.freeSeconds = freeSeconds
        self.held = held
        self.prefetched = prefetched
        self.hardware = hardware
        self.utilization = utilization
        self.requestSeconds = requestSeconds
        self.busySlotSeconds = busySlotSeconds
        self.slotSeconds = slotSeconds
        self.rejoined = rejoined
        self.lastFailure = lastFailure
        self.backstop = backstop
        self.spend = spend
    }

    /// Requests that failed because of the host.
    public var failed: Int { failures.hostFaults }
}

public struct SchedulerSnapshot: Sendable, Equatable {
    public var hosts: [HostSnapshot]
    public var queued: Int
    /// Requests this gateway completed, on any host.
    public var completed: Int
    /// What went wrong with requests this gateway sent to hosts. Most were
    /// retried on another host.
    public var failures: FailureCounts
    /// Answers passed on from runtimes that refused a request (4xx).
    public var rejected: Int
    /// Requests hosts declined that another host might take, added up over
    /// every host this gateway sent work to, including hosts that have left.
    public var declined: DeclineCounts = DeclineCounts()
    /// Requests completed on another host after one or more declined them.
    public var rerouted = 0
    /// Requests backstops answered, by why each was sent to one.
    public var backstop = BackstopCounts()
    /// Answers of 429: no slot in time.
    public var busy: Int
    /// Answers of 503: hosts failed and time ran out, none was up, or this
    /// gateway was draining.
    public var unavailable: Int
    /// Copies of requests sent to an idle host at the tail of a batch.
    public var hedged: Int
    /// Copies that answered first.
    public var hedgeWins: Int
    /// This gateway's completions in the last ten minutes, scaled to an hour.
    public var perHour: Double
    /// The hosts' idle-with-work seconds, added up: seconds of a host with a
    /// free slot sitting idle while work it could run waited here. Should
    /// stay near zero.
    public var idleWithWorkSeconds: Double
    /// Busy slot-seconds over offered ones in the last ten minutes, on every
    /// host, including hosts that have left since: 0 to 1, nil when none
    /// offered a slot.
    public var utilization: Double? = nil
    /// How long requests waited here for a slot in the last ten minutes,
    /// those that got one at once included: the queue's other half, with
    /// `queued` and idle-with-work.
    public var waitSeconds: Percentiles? = nil
    /// Whether this gateway is draining: finishing what clients sent it,
    /// taking nothing new from them.
    public var draining = false
    /// Requests clients sent this gateway that it's running or holding now,
    /// on any host. Each runs once however many clients share its key.
    public var clientRequests = 0

    /// Requests that failed because of a host.
    public var failed: Int { failures.hostFaults }
}

/// Matches requests to hosts and keeps every slot busy while work waits.
///
/// Requests wait here only briefly, and always get an answer before their
/// deadline (docs/design.md, *Deadlines*). Hosts never get more requests than
/// they have slots, and a request is never sent to a host where it's expected
/// to take longer than what's left of its deadline: by its size, once the
/// host's pace is known, or by the host's typical time.
public actor Scheduler {
    struct Entry {
        let host: any InferenceHost
        var model: ModelInfo?
        var availability: HostAvailability = .starting("not checked yet")
        var intent: OwnerIntent = .serving
        /// From resource policy: at most this many slots, and why.
        var limit: (slots: Int, reason: String?)?
        var active: [UUID: Date] = [:]
        var completed = 0
        var failures = FailureCounts()
        var declined = DeclineCounts()
        var typical: Double?
        /// How quickly it reads and writes, for a request's expected time.
        var pace = HostPace()
        /// When requests completed, for throughput. Ten minutes are kept.
        var recent: [Date] = []

        // Idle-with-work accounting (see `account()`). Each `…Since` is set
        // while its condition holds, and the time is added when it changes.
        /// Seconds with a free slot, as this scheduler sees the host.
        var freeTime: TimeInterval = 0
        var freeSince: Date?
        /// Seconds that work this host could run waited here.
        var waitedTime: TimeInterval = 0
        var waitedSince: Date?
        /// Seconds both held, for a host whose slots this scheduler sees.
        var idleTime: TimeInterval = 0
        var idleSince: Date?
        /// For a host on another device, which counts its own free time: the
        /// last count it reported, and `waitedTime` when it arrived.
        var freeSample: (free: Double, waited: TimeInterval, at: Date)?

        /// What a host on another device last said about its slots.
        var report: HostReport?
        /// The host said busy: it has no slot free until it says otherwise.
        var full = false
        /// When a request was last sent ahead to this host.
        var prefetchedAt: Date?
        var prefetched = 0

        // Utilization (see `account()`): slot-seconds busy and offered,
        // added up each time slots change, at the counts since the last.
        var busySlotTime: TimeInterval = 0
        var slotTime: TimeInterval = 0
        var slotsSince: Date?
        var slotsBusy = 0
        var slotsOffered = 0
        /// For a host on another device that counts its own slot-seconds:
        /// the last count it reported.
        var slotSample: (busy: Double, offered: Double, at: Date)?
        /// How long requests that completed took, for the tail. Ten minutes
        /// are kept.
        var durations: [(at: Date, seconds: Double)] = []
        var rejoined = 0
        /// Why the last request that failed here failed, and when.
        var lastFailure: HostFailure?
        /// What it answered as a backstop, and why each went there.
        var backstop = BackstopCounts()

        /// What's counted about a host, kept when it leaves so that its
        /// counts carry over if it comes back with the same ID.
        struct Counts {
            var completed: Int
            var failures: FailureCounts
            var declined: DeclineCounts
            var prefetched: Int
            var recent: [Date]
            var durations: [(at: Date, seconds: Double)]
            var freeTime: TimeInterval
            var idleTime: TimeInterval
            var busySlotTime: TimeInterval
            var slotTime: TimeInterval
            var rejoined: Int
            var lastFailure: HostFailure?
            var backstop: BackstopCounts
        }

        var counts: Counts {
            get {
                Counts(completed: completed, failures: failures, declined: declined, prefetched: prefetched,
                       recent: recent, durations: durations, freeTime: freeTime, idleTime: idleTime,
                       busySlotTime: busySlotTime, slotTime: slotTime, rejoined: rejoined,
                       lastFailure: lastFailure, backstop: backstop)
            }
            set {
                completed = newValue.completed
                failures = newValue.failures
                declined = newValue.declined
                prefetched = newValue.prefetched
                recent = newValue.recent
                durations = newValue.durations
                freeTime = newValue.freeTime
                idleTime = newValue.idleTime
                busySlotTime = newValue.busySlotTime
                slotTime = newValue.slotTime
                rejoined = newValue.rejoined
                lastFailure = newValue.lastFailure
                backstop = newValue.backstop
            }
        }

        var capacity: Int {
            guard intent == .serving, availability == .available, model != nil else { return 0 }
            return min(host.slots, limit?.slots ?? host.slots)
        }

        /// Slots free for this scheduler to fill. For a host on another
        /// device that does host pull, other gateways share the slots, so
        /// it's what the host last said, less what was sent since. The host
        /// says again whenever its slots change, and with each answer.
        var free: Int {
            let own = max(0, capacity - active.count)
            guard let report, report.pulls else { return own }
            if full { return 0 }
            let sent = active.values.filter { $0 > report.at }.count
            return max(0, min(own, report.free - sent))
        }

        /// Whether every request to it costs its owner money: sent nothing
        /// ahead and no hedged copy, since each is billed whether or not it
        /// runs to use, and left out of the mesh's utilization and
        /// idle-with-work, which measure the owner's own devices.
        var paid: Bool { model?.paid ?? false }

        /// Whether a request may be sent ahead to wait here: a host on
        /// another device that holds none, as far as this gateway knows.
        /// Never a paid one.
        var canHold: Bool {
            guard !paid, let report, report.pulls, !full, capacity > 0, report.held == 0 else { return false }
            return (prefetchedAt ?? .distantPast) < report.at
        }

        var state: HostState {
            switch availability {
            case .offline: return .offline
            case .failed(let why): return .failed(why)
            case .starting(let why): return .starting(why)
            case .paused(let why): return .paused(why)
            // A wait of a minute or less is a rate refilling, or an
            // endpoint's backoff: busy. Longer, such as a daily cap, it's
            // paused, saying why.
            case .limited(let until, let why): return until.timeIntervalSinceNow > 60 ? .paused(why) : .busy
            case .available: break
            }
            switch intent {
            case .paused: return .paused("paused by its owner")
            case .draining: return active.isEmpty ? .paused("drained") : .draining
            case .serving: break
            }
            if let limit, limit.slots == 0 { return .paused(limit.reason ?? "paused by resource policy") }
            return free > 0 ? .ready : .busy
        }

        /// Whether it takes work, or will: slots, requests still running, or
        /// a limit that lifts at a known time.
        var serving: Bool { capacity > 0 || !active.isEmpty || limitedUntil != nil }

        /// How long a request of this size is likely to take here: from its
        /// pace once that's known, otherwise its typical time, the same for
        /// any request. Nil for a host not yet timed.
        func expected(_ size: RequestSize) -> Double? { pace.seconds(for: size) ?? typical }

        /// When a host allowed no request now will take its next: a paid
        /// endpoint out of requests for the minute or the day. Its slot
        /// frees then, as far as deadlines go.
        var limitedUntil: Date? {
            guard intent == .serving, model != nil, case .limited(let until, _) = availability else { return nil }
            return until
        }

        /// Exponentially weighted, so a host that warms up or throttles is
        /// tracked within a few requests.
        mutating func record(seconds: Double) {
            typical = typical.map { 0.7 * $0 + 0.3 * seconds } ?? seconds
        }
    }

    /// A slot held for one request, registered in its host's `active` set.
    struct Lease: Sendable {
        let host: String
        let id: UUID
        /// Sent ahead, to wait on the host for a slot.
        var prefetch = false
        /// May wait on the host for a slot if another gateway took the free
        /// one first: sent to a fast host. True of every request sent ahead.
        var mayWait = false
        /// Sent to a backstop, and why: the mark a backstop requires.
        var backstop: BackstopReason?
    }

    struct Waiter {
        let id: UUID
        let choice: ModelChoice
        let size: RequestSize
        let excluded: Set<String>
        /// Waiting for a slot on this host only: a request a peer's gateway
        /// sent ahead.
        var pinned: String?
        /// Backstops may take it too, after every other host, and why. Nil
        /// while it waits for the hosts that aren't backstops.
        var backstop: BackstopReason?
        let remaining: () -> TimeInterval?
        let continuation: CheckedContinuation<Lease?, Never>
    }

    let config: SchedulerConfig
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var waiting: [Waiter] = []
    private var seen: [String: ModelInfo] = [:]
    /// Requests with an `Idempotency-Key` that are running, and the clients
    /// waiting for each.
    private var inFlight: [String: Shared] = [:]
    private var finished: [String: (outcome: Outcome, at: Date)] = [:]
    private var completedCount = 0, rejectedCount = 0, busyCount = 0, unavailableCount = 0
    private var failures = FailureCounts()
    private var declined = DeclineCounts()
    private var reroutedCount = 0
    private var backstopCount = BackstopCounts()
    private var recent: [Date] = []
    /// Each host's last day, by the minute, kept here so it outlasts hosts
    /// that leave and come back.
    private var activity: [String: ActivityLog] = [:]
    /// Every host's idle-with-work time, kept here too so it outlasts hosts
    /// that leave.
    private var idleWithWork: TimeInterval = 0
    /// The counts of hosts that have left, by ID, for if they come back.
    private var departed: [String: Entry.Counts] = [:]
    /// How long requests waited for a slot here, for the last ten minutes.
    private var waits: [(at: Date, seconds: Double)] = []
    /// The most durations kept for ten minutes, a host's or the queue's:
    /// more than enough for a tail, at any rate a mesh reaches.
    static let durationsKept = 20_000
    private var refreshing: Task<Void, Never>?
    /// Each host's status changes, counted, so peers' gateways can wait for
    /// the next one (`status(of:after:wait:)`).
    private var generations: [String: Int] = [:]
    private var fingerprints: [String: String] = [:]
    private var watchers: [UUID: (host: String, continuation: CheckedContinuation<Void, Never>)] = [:]
    /// When each limited host is next read, at the time it said its next
    /// request is allowed, so a request waiting for it gets it then.
    private var wakes: [String: Date] = [:]

    /// A request that clients sending the same key share. It runs while any
    /// of them waits for it.
    struct Shared {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    }

    /// One request's copies in flight: the first, and a hedge.
    struct Attempt {
        let body: Data
        let size: RequestSize
        let choice: ModelChoice
        let tried: Set<String>
        let remaining: () -> TimeInterval?
        /// The first copy's lease.
        let first: UUID
        var copies: [UUID: (lease: Lease, model: ModelInfo, started: Date)] = [:]
        var hedged = false
        /// Hosts where a copy failed, or was declined, while another ran on.
        var failed: Set<String> = []
        /// The models that declined a copy while another ran on, in order.
        var declinedBy: [String] = []
        let continuation: CheckedContinuation<Answer, Never>
    }

    /// The copy that settled a request, and what became of it.
    struct Answer {
        let host: String
        let model: ModelInfo
        let result: Result<HostReply, HostError>
        let failed: Set<String>
        /// The models that declined a copy while another ran on.
        let declinedBy: [String]
    }

    private var attempts: [UUID: Attempt] = [:]
    /// Each copy's task, by lease, to cancel the one that loses.
    private var copies: [UUID: Task<Void, Never>] = [:]
    private var hedgeCount = 0, hedgeWinCount = 0
    /// Whether `submit` turns new requests away (`setDraining`).
    private var draining = false
    /// Requests from `submit` running or waiting now.
    private var clientRequests = 0
    /// What a draining gateway tells clients to wait before trying again:
    /// it takes nothing new until its owner resumes it, so not soon.
    static let drainingRetryAfter = 30

    /// Where it writes what happens to its hosts, kept between launches.
    public nonisolated let events: EventLog?
    /// Each host's state as last written, and when it began and was written.
    private var logged: [String: (kind: String, text: String, since: Date, written: Date)] = [:]
    /// A state not yet written: settling, or waiting for `eventGap`.
    private var pendingState: [String: (kind: String, text: String, since: Date)] = [:]
    /// States that settled but changed before they could be written.
    private var unlogged: [String: Int] = [:]
    /// Hosts whose device has been described once.
    private var described: Set<String> = []
    /// Counts when the last summary was written, to say what changed since.
    private var tallies: [String: Tally] = [:]
    private var gatewayTally: GatewayTally?
    private var nextSummary: Date?

    public init(config: SchedulerConfig = SchedulerConfig(), events: EventLog? = nil) {
        self.config = config
        self.events = events
    }

    // MARK: Hosts

    /// Adds a host, or replaces the one with its ID. A host that left and
    /// comes back keeps its counts, so they go on matching the activity
    /// history and the gateway's own, which outlast it too.
    public func add(_ host: any InferenceHost) async {
        var entry = Entry(host: host)
        if let existing = entries[host.id] {
            entry.counts = existing.counts
        } else {
            order.append(host.id)
            if let counts = departed.removeValue(forKey: host.id) {
                entry.counts = counts
                entry.rejoined += 1
            }
        }
        entries[host.id] = entry
        let id = host.id
        host.observe { [weak self] in Task { await self?.refresh(hostID: id) } }
        await refresh()
    }

    public func remove(hostID: String) {
        account() // Its slot and idle time, up to now.
        if let entry = entries.removeValue(forKey: hostID) {
            departed[hostID] = entry.counts
            noteRemoved(hostID, entry)
        }
        order.removeAll { $0 == hostID }
    }

    /// Stops sending a host work and removes it once the requests it runs
    /// have finished, or, `cancelling`, stops them at once, and each goes to
    /// another host that serves a model it accepts, as when slots are cut.
    /// Returns once it's removed.
    public func retire(hostID: String, cancelling: Bool) async {
        guard entries[hostID] != nil else { return }
        entries[hostID]?.intent = .draining
        if cancelling {
            for lease in entries[hostID].map({ Array($0.active.keys) }) ?? [] { copies[lease]?.cancel() }
        }
        dispatch()
        while let active = entries[hostID]?.active, !active.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
        remove(hostID: hostID)
        dispatch()
    }

    public func setIntent(_ intent: OwnerIntent, for hostID: String) {
        entries[hostID]?.intent = intent
        dispatch()
    }

    public func setLimit(_ slots: Int?, reason: String?, for hostID: String) {
        entries[hostID]?.limit = slots.map { ($0, reason) }
        dispatch()
    }

    /// Sets a host's typical time as if it had been measured, so tests of
    /// decisions that depend on it don't depend on how fast the machine
    /// running them is. Requests that complete still update it.
    func setTypical(_ seconds: Double?, for hostID: String) {
        entries[hostID]?.typical = seconds
        dispatch()
    }

    /// Reads each host's model and availability. Runs every second once
    /// `startRefreshing` is called. Tests call it directly.
    public func refresh() async {
        for id in order { await read(id) }
        dispatch()
    }

    /// Reads one host, when it says something changed.
    func refresh(hostID: String) async {
        await read(hostID)
        dispatch()
    }

    private func read(_ id: String) async {
        guard let host = entries[id]?.host else { return }
        let model = await host.model
        let availability = await host.availability
        let report = await host.report
        entries[id]?.model = model
        entries[id]?.availability = availability
        if let model { seen[model.id] = model }
        if case .limited(let until, _) = availability, wakes[id] != until {
            wakes[id] = until
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0.01, until.timeIntervalSinceNow + 0.01)))
                await self?.woke(id, at: until)
            }
        }
        if let report, report.at > (entries[id]?.report?.at ?? .distantPast) {
            entries[id]?.report = report
            entries[id]?.full = false
            if let seconds = report.freeSeconds { note((seconds, report.at), for: id) }
            if let busy = report.busySlotSeconds, let offered = report.slotSeconds {
                noteSlots(busy: busy, offered: offered, at: report.at, for: id)
            }
        }
    }

    private func woke(_ id: String, at until: Date) async {
        guard wakes[id] == until else { return }
        wakes[id] = nil
        await refresh(hostID: id)
    }

    public func startRefreshing(every interval: Duration = .seconds(1)) {
        refreshing?.cancel()
        refreshing = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stopRefreshing() {
        refreshing?.cancel()
        refreshing = nil
    }

    /// The models clients can ask for right now, and the ones seen before.
    public func models() -> [(model: ModelInfo, hosts: Int, serving: Int)] {
        seen.values.sorted { $0.id < $1.id }.map { model in
            let hosts = entries.values.filter { $0.model?.id == model.id }
            return (model, hosts.count, hosts.filter { $0.capacity > 0 }.count)
        }
    }

    /// Each host's model, as it's matched: one per host, so a model two
    /// hosts label differently appears twice. Every host that serves or
    /// will again, limited, paused or busy, but not one that failed or is
    /// gone. For the groups in `/v1/models`, which shouldn't change with a
    /// moment's availability.
    public func hostModels() -> [ModelInfo] {
        entries.values.compactMap { entry in
            switch entry.availability {
            case .failed, .offline: nil
            default: entry.model
            }
        }
    }

    // MARK: Requests

    /// Runs one request: finds a host, waits for a slot if it's worth
    /// waiting, retries on another host if one fails, and answers before
    /// `deadline`. Requests with the same `key` run once.
    ///
    /// Cancelling the calling task, as the gateway does when a client closes
    /// its connection, stops the request and frees its slot, and the answer
    /// is `.cancelled`. A request other clients wait for with the same key
    /// runs on for them.
    ///
    /// While draining, a request is turned away unless it shares its key
    /// with one already running or answered.
    public func submit(_ body: Data, choice: ModelChoice, deadline: Date?, key: String?) async -> Outcome {
        pruneFinished()
        guard let key else {
            guard !draining else { return turnAway() }
            return await executeForClient(body, choice: choice, deadline: deadline)
        }
        if let done = finished[key] { return done.outcome }
        if inFlight[key] == nil {
            guard !draining else { return turnAway() }
            let shared = UUID()
            let task = Task {
                let outcome = await self.executeForClient(body, choice: choice, deadline: deadline)
                self.finish(key, shared: shared, outcome)
            }
            inFlight[key] = Shared(id: shared, task: task)
        }
        guard let shared = inFlight[key]?.id else { return .cancelled }
        let id = UUID()
        // Isolated to this actor by name, as in `enqueue`.
        return await withTaskCancellationHandler(operation: {
            await join(key, shared: shared, as: id)
        }, onCancel: {
            Task { await self.leave(key, shared: shared, as: id) }
        }, isolation: self)
    }

    /// Drains this gateway, or opens it again. Draining, it finishes the
    /// requests clients already sent it, on any host, and answers new ones
    /// `.draining`. Hosts' own intents, and requests other devices' gateways
    /// send this device's hosts, are apart from it.
    public func setDraining(_ draining: Bool) {
        self.draining = draining
    }

    private func turnAway() -> Outcome {
        unavailableCount += 1
        return .draining(retryAfter: Self.drainingRetryAfter)
    }

    /// Runs a request a client sent, counted while it runs or waits.
    private func executeForClient(_ body: Data, choice: ModelChoice, deadline: Date?) async -> Outcome {
        clientRequests += 1
        defer { clientRequests -= 1 }
        return await execute(body, choice: choice, deadline: deadline)
    }

    private func join(_ key: String, shared: UUID, as id: UUID) async -> Outcome {
        await withCheckedContinuation { continuation in
            guard inFlight[key]?.id == shared else {
                continuation.resume(returning: finished[key]?.outcome ?? .cancelled)
                return
            }
            guard !Task.isCancelled else {
                continuation.resume(returning: .cancelled)
                stopIfUnwanted(key)
                return
            }
            inFlight[key]?.waiters[id] = continuation
        }
    }

    /// A client stopped waiting for a request it shares. The last to go
    /// cancels it, and a client that sends the key after that starts it again.
    private func leave(_ key: String, shared: UUID, as id: UUID) {
        guard inFlight[key]?.id == shared, let waiter = inFlight[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: .cancelled)
        stopIfUnwanted(key)
    }

    /// How many clients wait for the request running with this key.
    func clients(waitingFor key: String) -> Int { inFlight[key]?.waiters.count ?? 0 }

    private func stopIfUnwanted(_ key: String) {
        guard let shared = inFlight[key], shared.waiters.isEmpty else { return }
        inFlight[key] = nil
        shared.task.cancel()
    }

    private func finish(_ key: String, shared: UUID, _ outcome: Outcome) {
        switch outcome {
        case .completed, .rejected:
            finished[key] = (outcome, Date())
        default:
            break // Worth trying again: don't remember.
        }
        // Unless every client left, and it was cancelled and forgotten.
        guard let running = inFlight[key], running.id == shared else { return }
        inFlight[key] = nil
        for waiter in running.waiters.values { waiter.resume(returning: outcome) }
    }

    func execute(_ body: Data, choice: ModelChoice, deadline: Date?) async -> Outcome {
        func remaining() -> TimeInterval? { deadline.map { $0.timeIntervalSinceNow - config.margin } }
        // What the body needs narrows every choice below, so the request
        // goes only to models that can take it (docs/design.md, What `any`
        // promises).
        let needs = RequestNeeds(body)
        let choice = choice.requiring(needs)
        let size = needs.size

        let eligible = entries.values.filter { $0.model.map { choice.rank($0) != nil } ?? false }
        // Stop waiting once there'd be no time left to run on even the
        // fastest host it may go to: those that aren't backstops, unless
        // backstops may take it too, or they're all it has.
        let regular = eligible.filter { $0.model.map { choice.place($0, backstops: false) != nil } ?? false }
        func queueUntil(backstops: Bool) -> Date {
            let hosts = backstops || regular.isEmpty ? eligible : regular
            let quickest = hosts.compactMap { $0.expected(size) }.min() ?? 0
            return deadline.map { $0.addingTimeInterval(-config.margin - quickest) }
                ?? Date().addingTimeInterval(config.defaultQueueWait)
        }
        if eligible.isEmpty {
            if seen.values.contains(where: { choice.rank($0) != nil }) {
                return unavailable(retryAfter: 30, "no host serving an accepted model is running")
            }
            // Models it names are served, but none can take what it sends:
            // say so now, rather than send it to be declined.
            let named = (entries.values.compactMap(\.model) + seen.values).filter { choice.named($0) != nil }
            if !named.isEmpty {
                rejectedCount += 1
                return .unsupported(needs.unmetMessage(by: named))
            }
            return .unknownModel(describe(choice))
        }
        if !eligible.contains(where: { $0.capacity > 0 || !$0.active.isEmpty || $0.limitedUntil != nil }) {
            let starting = eligible.contains { if case .starting = $0.availability { true } else { false } }
            let why = eligible.compactMap { $0.state.detail }.first ?? "no host is taking work"
            return unavailable(retryAfter: starting ? 5 : 30, why)
        }

        var tried: Set<String> = []
        // The models that declined it and sent it on to another host, in
        // order, each once.
        var declinedBy: [String] = []
        // The hosts given a second try after a runtime error.
        var retried: Set<String> = []
        // Time spent waiting for a slot, on every try.
        var waited: TimeInterval = 0
        defer { noteWait(waited) }
        // It waited for the hosts that aren't backstops as long as a backstop
        // could still finish it, and got no slot.
        var overdue = false
        while true {
            // Its client has gone: no one would read the answer.
            if Task.isCancelled { return .cancelled }
            // Whether backstops may take it, and why (docs/design.md, What
            // `any` promises). A request with no deadline never overflows.
            let backstop = backstopReason(choice: choice, size: size, tried: tried, declinedBy: declinedBy,
                                          remaining: remaining(), overdue: overdue)
            // Only limited hosts could take it: worth waiting for only if
            // the soonest would still finish it in time.
            if let retryAfter = limitedWait(choice: choice, size: size, excluding: tried,
                                            until: queueUntil(backstops: backstop != nil),
                                            backstops: backstop != nil) {
                busyCount += 1
                return .busy(retryAfter: retryAfter)
            }
            // While it waits for the other hosts, a backstop could take it
            // if the wait runs long: it stops waiting while the backstop
            // would still finish it, and looks again.
            var until = queueUntil(backstops: backstop != nil)
            if backstop == nil, !overdue, let deadline,
               let latest = backstopLatest(choice: choice, size: size, tried: tried, deadline: deadline) {
                until = min(until, latest)
            }
            let asked = Date()
            let acquired = await acquire(choice: choice, size: size, excluding: tried, until: until,
                                         remaining: remaining, backstop: backstop)
            waited += Date().timeIntervalSince(asked)
            guard let lease = acquired else {
                if Task.isCancelled { return .cancelled }
                if backstop == nil, !overdue, hasBackstop(for: choice, excluding: tried) {
                    overdue = true
                    continue
                }
                busyCount += 1
                return .busy(retryAfter: estimateWait(choice, backstops: backstop != nil))
            }
            guard let model = entries[lease.host]?.model else {
                entries[lease.host]?.active[lease.id] = nil
                tried.insert(lease.host)
                continue
            }
            let answer = await attempt(body, size: size, lease: lease, model: model, choice: choice, tried: tried,
                                       remaining: remaining)
            tried.formUnion(answer.failed)
            for declining in answer.declinedBy where !declinedBy.contains(declining) { declinedBy.append(declining) }
            let hostID = answer.host
            switch answer.result {
            case .success(var reply):
                reply.declinedBy = declinedBy
                // A hedged copy never runs on a backstop, so only the lease's
                // own host answers as one.
                reply.backstop = hostID == lease.host ? lease.backstop?.forClients : nil
                if (200..<300).contains(reply.status) {
                    completedCount += 1
                    if !declinedBy.isEmpty { reroutedCount += 1 }
                    if let reason = reply.backstop {
                        entries[hostID]?.backstop.record(reason)
                        backstopCount.record(reason)
                    }
                    recent.append(Date())
                    return .completed(reply, model: reply.model ?? answer.model)
                }
                if reply.retryElsewhere {
                    // Declined here, or too long for this model: another
                    // host serving an accepted model may take it.
                    tried.insert(hostID)
                    let others = entries.values.contains { $0.model.map { choice.rank($0) != nil } ?? false
                        && !tried.contains($0.host.id) && ($0.capacity > 0 || !$0.active.isEmpty) }
                    if others && !(remaining().map { $0 <= 0 } ?? false) {
                        let declining = (reply.model ?? answer.model).id
                        if !declinedBy.contains(declining) { declinedBy.append(declining) }
                        continue
                    }
                }
                rejectedCount += 1
                return .rejected(reply, model: reply.model ?? answer.model)
            case .failure(let error):
                if Task.isCancelled { return .cancelled }
                // Running out of the client's time isn't the host's fault.
                let outOfTime = remaining().map { $0 <= 0.5 } ?? false
                failures.record(error, outOfTime: outOfTime)
                if outOfTime {
                    // Busy is an answer, however late: the request didn't
                    // run, and the host has no slot for it now.
                    if case .busy = error {
                        busyCount += 1
                        return .busy(retryAfter: estimateWait(choice))
                    }
                    return unavailable(retryAfter: estimateWait(choice), "the deadline passed while the request was running")
                }
                if case .busy = error, entries[hostID]?.report == nil {
                    // A paid endpoint out of requests says so as busy. If
                    // it's now limited, the request waits for it, or goes
                    // elsewhere, as for any limited host.
                    await read(hostID)
                    if entries[hostID]?.limitedUntil != nil { continue }
                }
                if case .busy = error, entries[hostID]?.report?.pulls == true {
                    // Another gateway took the slot first. The request waits
                    // here again, for this host to say it has one free, or
                    // for another host.
                    entries[hostID]?.full = true
                    continue
                }
                tried.insert(hostID)
                let message: String = switch error {
                case .unavailable(let why), .busy(let why): why
                case .failed(let status, let why): "runtime answered \(status): \(why)"
                case .cancelled: "the request was cancelled"
                }
                // Another host to send it to, not a backstop: a failure
                // here doesn't let one take it while the hosts it accepts
                // first could.
                let others = entries.values.contains { $0.model.map { choice.place($0, backstops: false) != nil }
                    ?? false && !tried.contains($0.host.id) && $0.capacity > 0 }
                let outOfTimeNow = remaining().map { $0 <= 0 } ?? false
                if !others || outOfTimeNow {
                    if case .busy = error {
                        busyCount += 1
                        return .busy(retryAfter: estimateWait(choice))
                    }
                    // A runtime error needn't come again: Apple's model now
                    // and then fails a request it runs the next time. With
                    // no other host to send it to, it gets one more try on
                    // the host that failed it.
                    if case .failed = error, !outOfTimeNow, retried.insert(hostID).inserted {
                        tried.remove(hostID)
                        continue
                    }
                    // Every host it accepts first failed it, or can't be
                    // reached: a backstop may take it, as unavailable.
                    if !outOfTimeNow, hasBackstop(for: choice, excluding: tried) { continue }
                    return unavailable(retryAfter: 5, message)
                }
            }
        }
    }

    /// Runs a request on the host holding `lease`, and keeps that host's
    /// record: its slot, its typical time, what it completed and failed.
    private func perform(_ body: Data, size: RequestSize, lease: Lease, host: any InferenceHost,
                         remaining: () -> TimeInterval?) async -> Result<HostReply, HostError> {
        let started = Date()
        let timeout = remaining() ?? config.maxExecution
        let result: Result<HostReply, HostError>
        if let model = entries[lease.host]?.model,
           let refusal = Self.backstopRefusal(model, mark: lease.backstop, body: body) {
            // The rule a backstop on another device keeps, kept for one
            // here too, whatever sent the request.
            result = .success(refusal)
        } else if timeout <= 0 {
            result = .failure(.unavailable("no time left before the deadline"))
        } else {
            do {
                let options = RequestOptions(id: lease.id, prefetch: lease.mayWait, backstop: lease.backstop)
                result = .success(try await host.complete(body, timeout: timeout, options: options))
            } catch let error as HostError {
                result = .failure(Task.isCancelled ? .cancelled : error)
            } catch {
                result = .failure(Task.isCancelled || error is CancellationError
                                  ? .cancelled : .unavailable(error.localizedDescription))
            }
        }

        entries[lease.host]?.active[lease.id] = nil
        // A host on another device says how its slots stand with each answer.
        if entries[lease.host]?.report != nil { await read(lease.host) }
        switch result {
        case .success(let reply):
            let now = Date()
            let seconds = now.timeIntervalSince(started)
            if (200..<300).contains(reply.status) {
                // Only what it completed: a refusal, often quick, would make
                // the host look faster than it is, and draw more requests
                // for it to decline.
                entries[lease.host]?.record(seconds: seconds)
                entries[lease.host]?.pace.record(size, reply: reply.body, seconds: seconds)
                entries[lease.host]?.completed += 1
                entries[lease.host]?.recent.append(now)
                entries[lease.host]?.durations.append((now, seconds))
                activity[lease.host, default: ActivityLog()].completed(Usage(reply.body), at: now)
                if let first = entries[lease.host]?.recent.first, first < now.addingTimeInterval(-600) {
                    entries[lease.host]?.recent.removeAll { $0 < now.addingTimeInterval(-600) }
                }
                if let durations = entries[lease.host]?.durations {
                    entries[lease.host]?.durations = Self.pruned(durations, at: now)
                }
            } else if reply.retryElsewhere {
                entries[lease.host]?.declined.record(reply, seconds: seconds)
                declined.record(reply, seconds: seconds)
            }
        case .failure(.cancelled):
            break // A hedged copy that lost, or a client that left: not the host's doing.
        case .failure(let error):
            let outOfTime = remaining().map { $0 <= 0.5 } ?? false
            entries[lease.host]?.failures.record(error, outOfTime: outOfTime)
            entries[lease.host]?.lastFailure = HostFailure(reason: error.reason, at: Date())
            if !outOfTime, error.isHostFault { activity[lease.host, default: ActivityLog()].failed() }
            if case .unavailable(let why) = error, !outOfTime {
                entries[lease.host]?.availability = .starting("not answering: \(why)")
            }
        }
        dispatch()
        return result
    }

    /// Runs a request from another device's gateway on one of this node's
    /// own hosts, now or not at all: no queue, since that gateway holds the
    /// queue and can try another host. Admission is this host's: a request
    /// gets a slot only if one is free, whoever's gateway it came from.
    ///
    /// A request sent ahead (`prefetch`) may instead wait here for the next
    /// free slot, ahead of anything else, if nothing else is waiting ahead
    /// and it would still finish in time.
    ///
    /// A backstop declines, `unsuitable`, a request the gateway didn't mark
    /// for it with `backstop`, unless the body names its exact ID: a gateway
    /// from before backstops would otherwise send it work first.
    public func run(_ body: Data, onHost hostID: String, deadline: Date?, prefetch: Bool = false,
                    backstop: BackstopReason? = nil) async -> Outcome {
        func remaining() -> TimeInterval? { deadline.map { $0.timeIntervalSinceNow - config.margin } }
        let size = RequestSize(body)
        guard let entry = entries[hostID], let model = entry.model else {
            return .unavailable(retryAfter: 30, message: "this device isn't serving a model")
        }
        if let refusal = Self.backstopRefusal(model, mark: backstop, body: body) ?? Self.localRefusal(model, body: body) {
            // Not counted as a decline (`DeclineCounts`).
            return .rejected(refusal, model: model)
        }
        /// How long until it takes work again: when its limit lifts, for a
        /// paid endpoint out of requests.
        func retryAfter(_ otherwise: Int) -> Int {
            guard let until = entries[hostID]?.limitedUntil else { return otherwise }
            return max(1, Int(until.timeIntervalSinceNow.rounded(.up)))
        }
        var lease: Lease
        if entry.free > 0 {
            if let remaining = remaining(), remaining <= (entry.expected(size) ?? 0) {
                return .busy(retryAfter: 1)
            }
            lease = reserve(hostID)
            account()
        } else {
            if entry.capacity == 0 {
                switch entry.state {
                case .paused, .draining, .busy:
                    // Held back on purpose: paused or draining, resting, or
                    // limited to no slots by resource policy, as an iPad is
                    // at critical memory pressure. It answered, with no slot
                    // to give, so the gateway that sent this learns as much
                    // from the slots in the answer and sends it elsewhere,
                    // without counting this host as not answering. Its
                    // status said so already, but a gateway can send before
                    // that reaches it.
                    return .busy(retryAfter: retryAfter(30))
                default:
                    return .unavailable(retryAfter: 30, message: entry.state.detail ?? "this device isn't taking work")
                }
            }
            // Never held for a paid host: it's sent nothing ahead.
            guard prefetch, !model.paid,
                  let held = await hold(hostID, size: size, deadline: deadline, remaining: remaining) else {
                if Task.isCancelled { return .cancelled }
                return .busy(retryAfter: estimateWait(ModelChoice(options: [.exact(model.id)])))
            }
            lease = held
        }
        lease.backstop = backstop
        guard let host = entries[hostID]?.host else {
            entries[hostID]?.active[lease.id] = nil
            return .unavailable(retryAfter: 30, message: "this device isn't serving a model")
        }
        switch await perform(body, size: size, lease: lease, host: host, remaining: remaining) {
        case .success(let reply):
            return (200..<300).contains(reply.status) ? .completed(reply, model: model)
                : .rejected(reply, model: model)
        case .failure(.busy):
            // A paid endpoint out of requests says so as busy: its state now,
            // so the answer's slots and the next status say it's limited.
            await read(hostID)
            return .busy(retryAfter: retryAfter(1))
        case .failure(.cancelled):
            return .cancelled
        case .failure(.unavailable(let why)):
            return .unavailable(retryAfter: 5, message: why)
        case .failure(.failed(let status, let why)):
            return .failed(status: status, message: why)
        }
    }

    private func unavailable(retryAfter: Int, _ message: String) -> Outcome {
        unavailableCount += 1
        return .unavailable(retryAfter: retryAfter, message: message)
    }

    /// A backstop's refusal of a request no gateway marked for it, unless
    /// the body names its exact ID: nil when it may take the request. The
    /// refusal is `unsuitable`, so the gateway that sent it tries another
    /// host, and it costs nothing.
    static func backstopRefusal(_ model: ModelInfo, mark: BackstopReason?, body: Data) -> HostReply? {
        guard model.answers == .backstop, mark == nil else { return nil }
        let named = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["model"] as? String
        if let named, ModelChoice.Option.exact(named).accepts(model) { return nil }
        let message = "\(model.id) answers as a backstop: name it by its exact ID, or send the request "
            + "through a gateway that knows backstops"
        return HostReply(status: 400, body: ChatCompletionResult.error(message, code: "backstop_only"),
                         model: model, retryElsewhere: true)
    }

    /// A remote model's refusal of a request whose body asks for `local`,
    /// from a peer's gateway: the gateway never sends one, and the host
    /// keeps the rule too, whatever sent it. The refusal is `unsuitable`,
    /// so the gateway tries another host, and it costs nothing.
    static func localRefusal(_ model: ModelInfo, body: Data) -> HostReply? {
        guard model.remote,
              let named = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["model"] as? String,
              let needs = ModelChoice.Needs(named), needs.local else { return nil }
        let message = "\(model.id) is a remote model, and the request asks for local"
        return HostReply(status: 400, body: ChatCompletionResult.error(message, code: "local_only"),
                         model: model, retryElsewhere: true)
    }

    /// A host with a free slot for this request, now or once one frees up,
    /// or nil if none does before `until`.
    /// With `backstop`, backstops may take it too, after every other host.
    private func acquire(choice: ModelChoice, size: RequestSize, excluding: Set<String>, until: Date,
                         remaining: @escaping () -> TimeInterval?, backstop: BackstopReason? = nil) async -> Lease? {
        if let choice = pick(choice: choice, size: size, excluding: excluding, remaining: remaining(),
                             backstop: backstop) {
            defer { account() }
            return reserve(choice)
        }
        return await enqueue(choice: choice, size: size, excluding: excluding, pinned: nil, until: until,
                             remaining: remaining, backstop: backstop)
    }

    /// Holds a request a peer's gateway sent ahead until this host's next
    /// slot frees up, if it would still finish in time and no other request
    /// is held here. One at most, whichever gateway sent it: a host takes
    /// one request more than its slots, no more.
    private func hold(_ hostID: String, size: RequestSize, deadline: Date?,
                      remaining: @escaping () -> TimeInterval?) async -> Lease? {
        guard let entry = entries[hostID], let typical = entry.typical,
              !waiting.contains(where: { $0.pinned == hostID }) else { return nil }
        let now = Date()
        // When the soonest running request ends, by the typical time, since
        // their sizes aren't kept; then this one, by its own.
        let soonest = entry.active.values.map { max(0, typical - now.timeIntervalSince($0)) }.min() ?? 0
        let expected = entry.expected(size) ?? typical
        let left = remaining() ?? config.defaultQueueWait
        guard soonest + expected < left else { return nil }
        entries[hostID]?.prefetched += 1
        // Pinned to this host, so the choice decides nothing. Its own model,
        // which a model held back answers too.
        let choice = ModelChoice(options: [entry.model.map { .exact($0.id) } ?? .any])
        return await enqueue(choice: choice, size: size, excluding: [], pinned: hostID,
                             until: now.addingTimeInterval(left - expected), remaining: remaining)
    }

    private func enqueue(choice: ModelChoice, size: RequestSize, excluding: Set<String>, pinned: String?, until: Date,
                         remaining: @escaping () -> TimeInterval?, backstop: BackstopReason? = nil) async -> Lease? {
        let wait = until.timeIntervalSinceNow
        guard wait > 0 else { return nil }
        let id = UUID()
        // Work waiting here means the tail of the batch is over: hedged
        // copies give their slots back.
        if pinned == nil { shedHedges() }
        // Isolated to this actor by name. The default overload is
        // nonisolated(nonsending), and optimized, it can return here off the
        // actor once `park` has waited: the request then runs on unguarded
        // state, and the next continuation's isolation check aborts the app.
        // SchedulerTests catch it only when built optimized.
        return await withTaskCancellationHandler(operation: {
            await park(id, choice: choice, size: size, excluding: excluding, pinned: pinned, for: wait,
                       remaining: remaining, backstop: backstop)
        }, onCancel: {
            Task { await self.expire(id) }
        }, isolation: self)
    }

    private func park(_ id: UUID, choice: ModelChoice, size: RequestSize, excluding: Set<String>, pinned: String?,
                      for wait: TimeInterval, remaining: @escaping () -> TimeInterval?,
                      backstop: BackstopReason?) async -> Lease? {
        await withCheckedContinuation { continuation in
            guard !Task.isCancelled else {
                continuation.resume(returning: nil)
                return
            }
            waiting.append(Waiter(id: id, choice: choice, size: size, excluded: excluding, pinned: pinned,
                                  backstop: backstop, remaining: remaining,
                                  continuation: continuation))
            account()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                await self?.expire(id)
            }
        }
    }

    private func reserve(_ choice: Pick) -> Lease {
        reserve(choice.id, prefetch: choice.prefetch, mayWait: choice.mayWait, backstop: choice.backstop)
    }

    private func reserve(_ host: String, prefetch: Bool = false, mayWait: Bool = false,
                         backstop: BackstopReason? = nil) -> Lease {
        let lease = Lease(host: host, id: UUID(), prefetch: prefetch, mayWait: mayWait || prefetch, backstop: backstop)
        let now = Date()
        entries[host]?.active[lease.id] = now
        if prefetch {
            entries[host]?.prefetchedAt = now
            entries[host]?.prefetched += 1
        }
        return lease
    }

    private func expire(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: nil)
        account()
    }

    /// Where to send a request.
    struct Pick {
        let id: String
        /// Sent ahead, to wait for a slot.
        var prefetch = false
        /// May wait for a slot if the free one is taken first.
        var mayWait = false
        /// The mark a backstop requires, when it's one.
        var backstop: BackstopReason?
    }

    /// The mark a request sent to this host carries, if its model is a
    /// backstop: `named` when the request names its exact ID, otherwise why
    /// backstops may take it.
    private func mark(_ entry: Entry, for choice: ModelChoice, _ reason: BackstopReason?) -> BackstopReason? {
        guard let model = entry.model, model.answers == .backstop else { return nil }
        return choice.namesExactly(model) ? .named : reason
    }

    /// The most preferred host with a free slot whose typical time fits,
    /// and of those the quickest. A host not yet measured counts as
    /// quickest, so it gets a request and a typical time. Failing that, a fast host on another device to send the request
    /// ahead to, where it waits for that host's next free slot.
    ///
    /// Fast is judged against the quickest host the request could use, and
    /// a request may wait on a fast host only if it would still have time to
    /// wait behind a whole request, then run. A slow host is never sent
    /// work to wait.
    ///
    /// Backstops only with `backstop`, why they may take it, and then after
    /// every other host.
    private func pick(choice: ModelChoice, size: RequestSize, excluding: Set<String>,
                      remaining: TimeInterval?, backstop: BackstopReason? = nil) -> Pick? {
        let backstops = backstop != nil
        let quickest = config.prefetch ? entries.values.filter {
            $0.capacity > 0 && rank($0, for: choice, size: size, excluding: excluding, remaining: remaining,
                                    backstops: backstops) != nil
        }.compactMap { $0.expected(size) }.min() : nil
        func fast(_ entry: Entry) -> Bool {
            guard let quickest, !entry.paid, entry.report?.pulls == true, let expected = entry.expected(size),
                  expected <= config.prefetchUpTo, expected <= quickest * config.prefetchFactor else { return false }
            // Waits behind a whole request, of the usual size, then runs.
            return remaining.map { $0 > (entry.typical ?? expected) + expected } ?? true
        }

        let candidates = order.compactMap { id -> (entry: Entry, rank: Int)? in
            guard let entry = entries[id], entry.free > 0,
                  let rank = rank(entry, for: choice, size: size, excluding: excluding, remaining: remaining,
                                  backstops: backstops)
            else { return nil }
            return (entry, rank)
        }
        // Otherwise every tie goes to the host that joined first, slow or
        // not, while a quicker one sits idle.
        if let best = candidates.min(by: {
            ($0.rank, $0.entry.expected(size) ?? 0, -$0.entry.free) < ($1.rank, $1.entry.expected(size) ?? 0, -$1.entry.free)
        }) {
            return Pick(id: best.entry.host.id, mayWait: fast(best.entry),
                        backstop: mark(best.entry, for: choice, backstop))
        }

        let ahead = order.compactMap { id -> (entry: Entry, rank: Int, expected: Double)? in
            guard let entry = entries[id], entry.canHold, fast(entry), let expected = entry.expected(size),
                  let rank = rank(entry, for: choice, size: size, excluding: excluding, remaining: remaining,
                                  backstops: backstops)
            else { return nil }
            return (entry, rank, expected)
        }
        return ahead.min { ($0.rank, $0.expected) < ($1.rank, $1.expected) }
            .map { Pick(id: $0.entry.host.id, prefetch: true, backstop: mark($0.entry, for: choice, backstop)) }
    }

    /// Whether a waiting request could run on this host, free slot or not.
    private func fits(_ waiter: Waiter, _ entry: Entry) -> Bool {
        if let pinned = waiter.pinned { return pinned == entry.host.id }
        return rank(entry, for: waiter.choice, size: waiter.size, excluding: waiter.excluded,
                    remaining: waiter.remaining(), backstops: waiter.backstop != nil) != nil
    }

    /// How far down a request's preferences this host is, if the request
    /// could run on it at all, free slot or not: its model is accepted, the
    /// request hasn't failed there, and the time a request its size is
    /// expected to take there fits. A backstop only if the request names it,
    /// or `backstops` allows (`ModelChoice.place`).
    private func rank(_ entry: Entry, for choice: ModelChoice, size: RequestSize, excluding: Set<String>,
                      remaining: TimeInterval?, backstops: Bool = false) -> Int? {
        guard !excluding.contains(entry.host.id), let model = entry.model,
              let rank = choice.place(model, backstops: backstops)
        else { return nil }
        if let remaining, remaining <= (entry.expected(size) ?? 0) { return nil }
        return rank
    }

    /// Hands free slots to waiting requests: first those sent ahead by
    /// peers' gateways, which are already here, then the rest, oldest first.
    private func dispatch() {
        for ahead in [true, false] {
            var index = 0
            while index < waiting.count {
                let waiter = waiting[index]
                guard (waiter.pinned != nil) == ahead else {
                    index += 1
                    continue
                }
                let choice: Pick? = if let pinned = waiter.pinned {
                    (entries[pinned]?.free ?? 0) > 0 ? Pick(id: pinned) : nil
                } else {
                    pick(choice: waiter.choice, size: waiter.size, excluding: waiter.excluded,
                         remaining: waiter.remaining(), backstop: waiter.backstop)
                }
                if let choice {
                    waiting.remove(at: index)
                    // Reserved here, so the next waiter can't see the slot as free.
                    waiter.continuation.resume(returning: reserve(choice))
                } else {
                    index += 1
                }
            }
        }
        // A slot that nothing waits for may take a straggler's copy.
        if waiting.isEmpty {
            for id in attempts.keys { hedge(id) }
        }
        account()
        noteEvents()
    }

    // MARK: Hedging

    /// Runs a request on the host holding `lease`, and, if it runs well past
    /// that host's typical time while another host sits idle and nothing
    /// waits, a copy on that host too. Returns the first answer and cancels
    /// the other copy. Failures wait for the other copy, if one is running.
    private func attempt(_ body: Data, size: RequestSize, lease: Lease, model: ModelInfo, choice: ModelChoice,
                         tried: Set<String>,
                         remaining: @escaping () -> TimeInterval?) async -> Answer {
        let id = UUID()
        // Copies run in tasks of their own, so cancelling the request's task
        // stops them here. Isolated to this actor by name, as in `enqueue`.
        return await withTaskCancellationHandler(operation: {
            await begin(body, size: size, lease: lease, model: model, choice: choice, tried: tried,
                        remaining: remaining, as: id)
        }, onCancel: {
            Task { await self.abandon(id) }
        }, isolation: self)
    }

    private func begin(_ body: Data, size: RequestSize, lease: Lease, model: ModelInfo, choice: ModelChoice,
                       tried: Set<String>,
                       remaining: @escaping () -> TimeInterval?, as id: UUID) async -> Answer {
        await withCheckedContinuation { continuation in
            attempts[id] = Attempt(body: body, size: size, choice: choice, tried: tried, remaining: remaining,
                                   first: lease.id,
                                   continuation: continuation)
            launch(lease, model: model, for: id)
            if Task.isCancelled {
                abandon(id)
            } else if config.hedge, let due = hedgeDue(lease, size: size) {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(due))
                    await self?.hedge(id)
                }
            }
        }
    }

    /// Stops every copy of a request whose client has gone. The request
    /// settles as cancelled once they have left their slots.
    private func abandon(_ id: UUID) {
        guard let attempt = attempts[id] else { return }
        attempts[id]?.hedged = true // So it gets no copy.
        for copy in attempt.copies.values { cancel(copy.lease) }
    }

    private func launch(_ lease: Lease, model: ModelInfo, for id: UUID) {
        guard let attempt = attempts[id], let host = entries[lease.host]?.host else { return }
        attempts[id]?.copies[lease.id] = (lease, model, Date())
        let body = attempt.body, size = attempt.size, remaining = attempt.remaining
        copies[lease.id] = Task {
            let result = await self.perform(body, size: size, lease: lease, host: host, remaining: remaining)
            self.settle(id, lease: lease, result: result)
        }
    }

    /// One copy is done. The first answer settles the request, and the other
    /// copy is cancelled. A failure settles it only if no other copy runs.
    private func settle(_ id: UUID, lease: Lease, result: Result<HostReply, HostError>) {
        copies[lease.id] = nil
        guard var attempt = attempts[id], let copy = attempt.copies.removeValue(forKey: lease.id) else { return }
        if !attempt.copies.isEmpty {
            switch result {
            case .failure(let error):
                if error != .cancelled { attempt.failed.insert(lease.host) }
                attempts[id] = attempt
                return
            case .success(let reply) where reply.retryElsewhere && !(200..<300).contains(reply.status):
                // Declined here, often quickly, by a copy's host: the other
                // copy may yet answer, so it runs on rather than being
                // cancelled for a refusal.
                attempt.failed.insert(lease.host)
                let declining = (reply.model ?? copy.model).id
                if !attempt.declinedBy.contains(declining) { attempt.declinedBy.append(declining) }
                attempts[id] = attempt
                return
            case .success:
                break
            }
        }
        attempts[id] = nil
        for other in attempt.copies.values { cancel(other.lease) }
        if case .success(let reply) = result, (200..<300).contains(reply.status), lease.id != attempt.first {
            hedgeWinCount += 1
        }
        attempt.continuation.resume(returning: Answer(host: lease.host, model: copy.model, result: result,
                                                      failed: attempt.failed, declinedBy: attempt.declinedBy))
    }

    /// Stops a copy. A host on another device is told, and answers the copy
    /// as cancelled once it has left its slot. A host this scheduler runs
    /// stops when the copy's task is cancelled.
    private func cancel(_ lease: Lease) {
        guard let entry = entries[lease.host], entry.report != nil else {
            copies[lease.id]?.cancel()
            return
        }
        let host = entry.host
        Task { await host.cancel(lease.id) }
    }

    /// Sends a copy of a straggling request to an idle host, if nothing waits
    /// and it hasn't been hedged already. The idle host is the quickest with a
    /// free slot that the request accepts and that would finish in time.
    private func hedge(_ id: UUID) {
        guard config.hedge, waiting.isEmpty, let attempt = attempts[id], !attempt.hedged,
              attempt.copies.count == 1, let running = attempt.copies.values.first,
              // Still in its slot: not one that has just answered.
              entries[running.lease.host]?.active[running.lease.id] != nil,
              let due = hedgeDue(running.lease, size: attempt.size), Date().timeIntervalSince(running.started) >= due
        else { return }
        let excluding = attempt.tried.union(attempt.failed).union([running.lease.host])
        let remaining = attempt.remaining()
        let idle = order.compactMap { host -> (id: String, model: ModelInfo, typical: Double)? in
            // Never a paid host: a hedged copy is billed whether or not it wins.
            guard let entry = entries[host], entry.free > 0, !entry.paid, let model = entry.model,
                  rank(entry, for: attempt.choice, size: attempt.size, excluding: excluding,
                       remaining: remaining) != nil else { return nil }
            return (host, model, entry.expected(attempt.size) ?? .infinity)
        }
        guard let target = idle.min(by: { $0.typical < $1.typical }) else { return }
        attempts[id]?.hedged = true
        hedgeCount += 1
        let marked = entries[target.id].flatMap { mark($0, for: attempt.choice, nil) }
        launch(reserve(target.id, backstop: marked), model: target.model, for: id)
        account()
    }

    /// How long a copy runs before it counts as straggling: well past what
    /// a request its size is expected to take on its host, plus the host's
    /// typical time for a copy sent ahead, which may first wait behind a
    /// whole request.
    private func hedgeDue(_ lease: Lease, size: RequestSize) -> TimeInterval? {
        guard let entry = entries[lease.host], let expected = entry.expected(size) else { return nil }
        return expected * config.hedgeAfter + (lease.prefetch ? entry.typical ?? expected : 0)
    }

    /// Cancels hedged copies still running alongside their first, so their
    /// slots go to work that's waiting.
    private func shedHedges() {
        for attempt in attempts.values where attempt.copies.count > 1 {
            for copy in attempt.copies.values where copy.lease.id != attempt.first {
                cancel(copy.lease)
            }
        }
    }

    /// When no host could take a request but limited ones, which allow no
    /// request until some time: the seconds a client should wait, if even
    /// the soonest of them couldn't finish it by `until`. Nil when one
    /// could, so the request waits for it, or when another host could take
    /// it, now or once its slot frees.
    private func limitedWait(choice: ModelChoice, size: RequestSize, excluding: Set<String>, until: Date,
                             backstops: Bool) -> Int? {
        let accepted = entries.values.filter {
            !excluding.contains($0.host.id) && $0.model.map { choice.place($0, backstops: backstops) != nil } ?? false
        }
        guard !accepted.contains(where: { $0.capacity > 0 }) else { return nil }
        let limited = accepted.compactMap { entry in entry.limitedUntil.map { ($0, entry.expected(size) ?? 0) } }
        guard let soonest = limited.min(by: { $0.0 < $1.0 }) else { return nil }
        // The queue's end leaves room for the quickest host; this one needs
        // its own time beyond that.
        let quickest = accepted.compactMap { $0.expected(size) }.min() ?? 0
        guard soonest.0.addingTimeInterval(soonest.1 - quickest) > until else { return nil }
        return max(1, Int(soonest.0.timeIntervalSinceNow.rounded(.up)))
    }

    // MARK: Backstops

    /// The backstops this request could go to, if allowed: hosts it accepts
    /// only as backstops, not tried yet.
    private func backstops(for choice: ModelChoice, excluding: Set<String>) -> [Entry] {
        entries.values.filter { entry in
            guard !excluding.contains(entry.host.id), let model = entry.model else { return false }
            return choice.place(model, backstops: false) == nil && choice.place(model, backstops: true) != nil
        }
    }

    private func hasBackstop(for choice: ModelChoice, excluding: Set<String>) -> Bool {
        backstops(for: choice, excluding: excluding).contains { $0.serving }
    }

    /// Why backstops may take this request now, or nil while it should wait
    /// for the hosts it accepts that aren't backstops: when every one of
    /// those declined it, none is serving, or, for a request with a
    /// deadline, waiting for a slot on one wouldn't leave time to run there,
    /// by the expected wait and each host's expected time. A request with no
    /// deadline never overflows: it waits for the mesh.
    private func backstopReason(choice: ModelChoice, size: RequestSize, tried: Set<String>, declinedBy: [String],
                                remaining: TimeInterval?, overdue: Bool) -> BackstopReason? {
        // None serving: nothing to send it to, so nothing changes.
        guard hasBackstop(for: choice, excluding: tried) else { return nil }
        let others = entries.values.filter { $0.model.map { choice.place($0, backstops: false) != nil } ?? false }
        let left = others.filter { !tried.contains($0.host.id) }
        if left.isEmpty {
            // Each was tried: it declined, or failed.
            let declined = others.contains { $0.model.map { declinedBy.contains($0.id) } ?? false }
            return declined ? .declined : .unavailable
        }
        let serving = left.filter(\.serving)
        if serving.isEmpty { return .unavailable }
        guard let remaining else { return nil }
        // A free slot that fits: it goes there.
        if serving.contains(where: { $0.free > 0 && remaining > ($0.expected(size) ?? 0) }) { return nil }
        if overdue { return .deadline }
        let run = serving.compactMap { $0.expected(size) }.min() ?? 0
        let open = serving.filter { $0.capacity > 0 }
        let capacity = open.reduce(0) { $0 + $1.capacity }
        var wait = capacity > 0 ? Double(estimateWait(hosts: open, capacity: capacity, choice: choice)) : .infinity
        if let limited = serving.compactMap(\.limitedUntil).min() { wait = min(wait, limited.timeIntervalSinceNow) }
        return remaining <= wait + run ? .deadline : nil
    }

    /// The latest a request with a deadline can stop waiting for the other
    /// hosts and still be finished by a backstop: its deadline, less the
    /// margin and twice the quickest backstop's expected time, so it isn't
    /// left with just enough. For backstops not yet timed, the quickest
    /// other host's, and at least a second. Nil when no backstop could take
    /// it.
    private func backstopLatest(choice: ModelChoice, size: RequestSize, tried: Set<String>,
                                deadline: Date) -> Date? {
        let backstops = backstops(for: choice, excluding: tried).filter(\.serving)
        guard !backstops.isEmpty else { return nil }
        let others = entries.values.filter { $0.model.map { choice.place($0, backstops: false) != nil } ?? false }
        let expected = backstops.compactMap { $0.expected(size) }.min()
            ?? others.compactMap { $0.expected(size) }.min() ?? 0
        return deadline.addingTimeInterval(-config.margin - 2 * max(1, expected))
    }

    /// Seconds until a slot is likely to free up for this choice, on the
    /// hosts it accepts that aren't backstops, unless `backstops` may take
    /// it too, or they're all it has.
    func estimateWait(_ choice: ModelChoice, backstops: Bool = false) -> Int {
        var accepted = entries.values.filter { $0.model.map { choice.place($0, backstops: backstops) != nil } ?? false }
        if accepted.isEmpty { accepted = entries.values.filter { $0.model.map { choice.rank($0) != nil } ?? false } }
        let hosts = accepted.filter { $0.capacity > 0 }
        let capacity = hosts.reduce(0) { $0 + $1.capacity }
        // A host allowed no request now frees at the time it said.
        let limited = accepted.compactMap(\.limitedUntil).min().map { max(1, Int($0.timeIntervalSinceNow.rounded(.up))) }
        guard capacity > 0 else { return limited ?? 30 }
        if let limited { return min(limited, estimateWait(hosts: hosts, capacity: capacity, choice: choice)) }
        return estimateWait(hosts: hosts, capacity: capacity, choice: choice)
    }

    private func estimateWait(hosts: [Entry], capacity: Int, choice: ModelChoice) -> Int {
        let now = Date()
        var soonest = Double.infinity
        var typical = 0.0
        for host in hosts {
            guard let t = host.typical else { continue }
            typical = max(typical, t)
            for started in host.active.values {
                soonest = min(soonest, max(0, t - now.timeIntervalSince(started)))
            }
        }
        guard typical > 0 else { return 2 }
        if soonest == .infinity { soonest = 0 }
        let ahead = Double(waiting.filter { $0.pinned == nil && $0.choice.options == choice.options }.count) / Double(capacity)
        return min(60, max(1, Int((soonest + ahead * typical).rounded(.up))))
    }

    private func describe(_ choice: ModelChoice) -> String {
        let names = choice.options.map(\.name)
        return "no host serves \(names.joined(separator: ", "))"
    }

    private func pruneFinished() {
        let cutoff = Date().addingTimeInterval(-config.idempotencyTTL)
        finished = finished.filter { $0.value.at > cutoff }
        if finished.count > config.idempotencyCapacity {
            let keep = finished.sorted { $0.value.at > $1.value.at }.prefix(config.idempotencyCapacity)
            finished = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        recent.removeAll { $0 < Date().addingTimeInterval(-600) }
    }

    /// Keeps each host's idle-with-work time: how long it had a free slot
    /// while a request it could run waited here. Called whenever slots or
    /// the queue change.
    ///
    /// For a host whose slots this scheduler holds, that's exact. A host on
    /// another device may be free when this gateway thinks it's full, or
    /// busy with other gateways' work, so it counts its own free time and
    /// reports it (`note(_:for:)`).
    private func account() {
        let now = Date()
        for id in order {
            guard var entry = entries[id] else { continue }
            if let since = entry.slotsSince {
                let span = now.timeIntervalSince(since)
                let busy = Double(entry.slotsBusy) * span, offered = Double(entry.slotsOffered) * span
                entry.busySlotTime += busy
                entry.slotTime += offered
                // A host that counts its own goes by its count instead. A
                // paid host's slots aren't the owner's devices' capacity,
                // so they stay out of the activity utilization comes from.
                if entry.report?.slotSeconds == nil, !entry.paid {
                    activity[id, default: ActivityLog()].slots(busy: busy, offered: offered, from: since, to: now)
                }
            }
            // Offered: the slots it takes work in, and any still finishing
            // work while it drains or after they were cut.
            entry.slotsSince = now
            entry.slotsBusy = entry.active.count
            entry.slotsOffered = max(entry.capacity, entry.active.count)
            if let since = entry.freeSince { entry.freeTime += now.timeIntervalSince(since) }
            if let since = entry.waitedSince { entry.waitedTime += now.timeIntervalSince(since) }
            if let since = entry.idleSince {
                let idle = now.timeIntervalSince(since)
                entry.idleTime += idle
                idleWithWork += idle
            }
            let free = entry.free > 0
            let waited = waiting.contains { fits($0, entry) }
            entry.freeSince = free ? now : nil
            entry.waitedSince = waited ? now : nil
            // A paid host with a free slot isn't capacity going to waste:
            // a backstop's is meant to sit free.
            entry.idleSince = free && waited && entry.report == nil && !entry.paid ? now : nil
            entries[id] = entry

            // What a peer's gateway sees of this host, to tell it when it changes.
            // Its model's labels too: the owner can change them while it serves.
            let fingerprint = "\(entry.state)|\(entry.capacity)|\(entry.active.count)|\(held(id))|"
                + (entry.model?.fingerprint ?? "") + "|" + (entry.model?.tags.joined(separator: ",") ?? "")
                + "|\(entry.model?.answers.rawValue ?? "")|\(entry.model?.contextTokens ?? 0)"
            if fingerprints[id] != fingerprint {
                fingerprints[id] = fingerprint
                generations[id, default: 0] += 1
                for (key, watcher) in watchers where watcher.host == id {
                    watchers.removeValue(forKey: key)
                    watcher.continuation.resume()
                }
            }
        }
    }

    private func held(_ id: String) -> Int { waiting.filter { $0.pinned == id }.count }

    /// One host's snapshot, and the count of its status changes. With
    /// `after`, waits up to `wait` seconds for a change past that count, so a
    /// peer's gateway hears of a free slot the moment there is one.
    func status(of hostID: String, after: Int?, wait: TimeInterval) async -> (host: HostSnapshot?, generation: Int) {
        account()
        if let after, generations[hostID, default: 0] <= after, wait > 0 {
            let id = UUID()
            await withCheckedContinuation { continuation in
                watchers[id] = (hostID, continuation)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    await self?.stopWatching(id)
                }
            }
        }
        account() // Its free and slot time, up to now.
        return (hostSnapshot(hostID, since: Date().addingTimeInterval(-600)), generations[hostID, default: 0])
    }

    /// Which of these hosts serve a paid model, which a peer's gateway sees
    /// only if it knows `paid` (`HostProtocol.knowsHeader`).
    func paidHosts(among ids: [String]) -> Set<String> {
        Set(ids.filter { id in
            #if os(macOS)
            // An endpoint's host is paid whatever its model says now.
            if entries[id]?.host is EndpointHost { return true }
            #endif
            return entries[id]?.model?.paid == true
        })
    }

    /// Until when one of this node's hosts takes no request, and why, when
    /// it's limited: a paid endpoint out of requests for the minute or the
    /// day, or whose provider said it's busy. Peers' gateways hear it in the
    /// host's status, so they wait for it as this gateway does.
    func limit(of hostID: String) -> (until: Date, reason: String)? {
        guard let entry = entries[hostID], entry.limitedUntil != nil,
              case .limited(let until, let reason) = entry.availability else { return nil }
        return (until, reason)
    }

    private func stopWatching(_ id: UUID) {
        watchers.removeValue(forKey: id)?.continuation.resume()
    }

    /// Takes a free-time count from a host on another device, and counts the
    /// part of it spent while work for that host waited here as idle with
    /// work. Between two reports, the share is the fraction of the time
    /// that work waited: exact when work waited throughout, as it does
    /// while a mesh is saturated.
    private func note(_ reported: (seconds: Double, at: Date), for id: String) {
        account()
        guard var entry = entries[id] else { return }
        if let last = entry.freeSample {
            guard reported.at > last.at else { return }
            let span = reported.at.timeIntervalSince(last.at)
            let free = reported.seconds - last.free
            if free > 0, span > 0, !entry.paid { // A count that went down is a host that restarted.
                let share = min(1, max(0, (entry.waitedTime - last.waited) / span))
                let idle = min(free, span) * share
                entry.idleTime += idle
                idleWithWork += idle
            }
        }
        entry.freeSample = (reported.seconds, entry.waitedTime, reported.at)
        entry.idleSince = nil
        entries[id] = entry
    }

    /// Takes a slot-seconds count from a host on another device: what it ran
    /// since its last report, whichever gateway sent the work, goes into its
    /// activity, so its utilization is the host's own and not this
    /// gateway's share of it.
    private func noteSlots(busy: Double, offered: Double, at: Date, for id: String) {
        guard var entry = entries[id], !entry.paid else { return }
        if let last = entry.slotSample {
            guard at > last.at else { return }
            let busied = busy - last.busy, offers = offered - last.offered
            // A count that went down is a host that restarted.
            if busied >= 0, offers >= 0 {
                activity[id, default: ActivityLog()].slots(busy: busied, offered: offers, from: last.at, to: at)
            }
        }
        entry.slotSample = (busy, offered, at)
        entries[id] = entry
    }

    /// Records how long a request waited for a slot here.
    private func noteWait(_ seconds: TimeInterval) {
        let now = Date()
        waits.append((now, seconds))
        waits = Self.pruned(waits, at: now)
    }

    /// Durations from the last ten minutes, and no more than are kept.
    static func pruned(_ durations: [(at: Date, seconds: Double)], at now: Date) -> [(at: Date, seconds: Double)] {
        let cutoff = now.addingTimeInterval(-600)
        guard let first = durations.first, first.at < cutoff || durations.count > durationsKept else { return durations }
        return Array(durations.drop { $0.at < cutoff }.suffix(durationsKept))
    }

    /// Each host's activity from `date` on, by host ID, including hosts
    /// that have left.
    public func activity(since date: Date) -> [String: [ActivityMinute]] {
        activity.mapValues { $0.since(date) }.filter { !$0.value.isEmpty }
    }

    /// One host as it stands, with its rates and tails from `cutoff` on.
    private func hostSnapshot(_ id: String, since cutoff: Date) -> HostSnapshot? {
        guard let e = entries[id] else { return nil }
        return HostSnapshot(id: id, model: e.model, state: e.state, slots: e.host.slots, capacity: e.capacity,
                            active: e.active.count, completed: e.completed, failures: e.failures,
                            declined: e.declined, typicalSeconds: e.typical,
                            perHour: Double(e.recent.filter { $0 > cutoff }.count) * 6,
                            idleWithWorkSeconds: e.idleTime, freeSeconds: e.freeTime,
                            held: e.report?.held ?? held(id), prefetched: e.prefetched,
                            hardware: e.host.hardware,
                            utilization: activity[id].flatMap { ActivityTotals($0.since(cutoff)).utilization },
                            requestSeconds: Percentiles(e.durations.filter { $0.at > cutoff }.map(\.seconds)),
                            busySlotSeconds: e.busySlotTime, slotSeconds: e.slotTime, rejoined: e.rejoined,
                            lastFailure: e.lastFailure, pace: e.pace, backstop: e.backstop, spend: e.host.spend)
    }

    public func snapshot() -> SchedulerSnapshot {
        account()
        let cutoff = Date().addingTimeInterval(-600)
        let hosts = order.compactMap { hostSnapshot($0, since: cutoff) }
        let mesh = activity.values.reduce(into: (busy: 0.0, offered: 0.0)) {
            let lately = ActivityTotals($1.since(cutoff))
            $0.busy += lately.busySlotSeconds
            $0.offered += lately.slotSeconds
        }
        return SchedulerSnapshot(hosts: hosts, queued: waiting.count, completed: completedCount,
                                 failures: failures, rejected: rejectedCount, declined: declined,
                                 rerouted: reroutedCount, backstop: backstopCount, busy: busyCount,
                                 unavailable: unavailableCount, hedged: hedgeCount, hedgeWins: hedgeWinCount,
                                 perHour: Double(recent.filter { $0 > cutoff }.count) * 6,
                                 idleWithWorkSeconds: idleWithWork,
                                 utilization: mesh.offered > 0 ? min(1, mesh.busy / mesh.offered) : nil,
                                 waitSeconds: Percentiles(waits.filter { $0.at > cutoff }.map(\.seconds)),
                                 draining: draining, clientRequests: clientRequests)
    }

    // MARK: Event log

    /// Writes each host's state once it changes and settles, and every few
    /// minutes what each host did. Runs with each dispatch, so at least
    /// every second while refreshing.
    private func noteEvents() {
        guard let events else { return }
        let now = Date()
        for id in order {
            guard let entry = entries[id] else { continue }
            if tallies[id] == nil { tallies[id] = Tally(entry) }
            let (kind, text) = Self.describe(entry)
            if logged[id]?.text == text {
                pendingState[id] = nil
                continue
            }
            if pendingState[id]?.text != text {
                if let pending = pendingState[id], now.timeIntervalSince(pending.since) >= config.eventSettle {
                    unlogged[id, default: 0] += 1
                }
                pendingState[id] = (kind, text, now)
            }
            guard let pending = pendingState[id], now.timeIntervalSince(pending.since) >= config.eventSettle,
                  now.timeIntervalSince(logged[id]?.written ?? .distantPast) >= config.eventGap else { continue }
            var line = pending.text
            if kind == "serving", !described.contains(id), let device = Self.describe(entry.host.hardware) {
                line += ", on \(device)"
                described.insert(id)
            }
            if let before = logged[id] {
                let changes = unlogged.removeValue(forKey: id) ?? 0
                line += changes == 0
                    ? " (\(before.kind) for \(EventLog.duration(pending.since.timeIntervalSince(before.since))))"
                    : " (\(changes) shorter change\(changes == 1 ? "" : "s") since \(before.kind))"
            }
            events.record(id, line, at: pending.since)
            logged[id] = (kind, pending.text, pending.since, now)
            pendingState[id] = nil
        }
        guard let due = nextSummary else {
            nextSummary = now.addingTimeInterval(config.eventSummary)
            gatewayTally = gatewayCounts
            return
        }
        if now >= due {
            summarize(events)
            nextSummary = now.addingTimeInterval(config.eventSummary)
        }
    }

    private func noteRemoved(_ id: String, _ entry: Entry) {
        guard let events else { return }
        var line = "removed"
        if let before = logged[id] {
            line += " (\(before.kind) for \(EventLog.duration(-before.since.timeIntervalSinceNow)))"
        }
        events.record(id, line)
        logged[id] = nil
        pendingState[id] = nil
        unlogged[id] = nil
        tallies[id] = nil
        described.remove(id)
    }

    /// What each host did since the last summary, for those that did
    /// anything, and what the gateway answered its clients.
    private func summarize(_ events: EventLog) {
        let span = "last \(EventLog.duration(config.eventSummary))"
        for id in order {
            guard let entry = entries[id] else { continue }
            let now = Tally(entry), before = tallies[id] ?? now
            tallies[id] = now
            let failures = FailureCounts(unavailable: now.failures.unavailable - before.failures.unavailable,
                                         failed: now.failures.failed - before.failures.failed,
                                         busy: now.failures.busy - before.failures.busy,
                                         deadline: now.failures.deadline - before.failures.deadline)
            let parts = Self.counted([(now.completed - before.completed, "completed"),
                                      (now.declined - before.declined, "declined"),
                                      (failures.unavailable, "unavailable"), (failures.failed, "failed"),
                                      (failures.busy, "busy"), (failures.deadline, "out of time")])
            guard !parts.isEmpty else { continue }
            var line = "\(span): \(parts)"
            if failures.total > 0, let why = entry.lastFailure?.reason { line += "; last failure: \(why)" }
            events.record(id, line)
        }
        let now = gatewayCounts, before = gatewayTally ?? now
        gatewayTally = now
        let parts = Self.counted([(now.completed - before.completed, "completed"),
                                  (now.rejected - before.rejected, "rejected"),
                                  (now.rerouted - before.rerouted, "sent to another host"),
                                  (now.busy - before.busy, "answered busy (429)"),
                                  (now.unavailable - before.unavailable, "answered unavailable (503)")])
        if !parts.isEmpty { events.record("gateway", "\(span): \(parts)") }
    }

    private var gatewayCounts: GatewayTally {
        GatewayTally(completed: completedCount, rejected: rejectedCount, rerouted: reroutedCount,
                     busy: busyCount, unavailable: unavailableCount)
    }

    /// "3 completed, 2 unavailable", leaving out what didn't happen.
    private static func counted(_ counts: [(Int, String)]) -> String {
        counts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }

    /// A host's state for the log, and its kind, which says how long it
    /// lasted. Ready and busy are both serving: a host goes between them
    /// with every request.
    static func describe(_ entry: Entry) -> (kind: String, text: String) {
        switch entry.state {
        case .ready, .busy:
            let slots = entry.host.slots, capacity = entry.capacity
            var text = "serving \(entry.model?.id ?? "no model"), \(capacity) slot\(capacity == 1 ? "" : "s")"
            if capacity < slots, let reason = entry.limit?.reason { text += " of \(slots): \(reason)" }
            return ("serving", text)
        case .draining: return ("draining", "draining")
        case .paused(let why): return ("paused", "paused: \(why)")
        case .starting(let why): return ("starting", "starting: \(why)")
        case .failed(let why): return ("failed", "failed: \(why)")
        case .offline: return ("offline", "offline")
        }
    }

    /// "Mac14,15, Apple M2, 24 GB": which kind of device, never which one.
    static func describe(_ hardware: HardwareInfo?) -> String? {
        guard let hardware else { return nil }
        let parts = [hardware.modelIdentifier, hardware.chip,
                     hardware.memoryBytes.map { "\(Int((Double($0) / 1_073_741_824).rounded(.up))) GB" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// What the event log counts of a host between summaries.
struct Tally {
    var completed: Int
    var declined: Int
    var failures: FailureCounts

    init(_ entry: Scheduler.Entry) {
        completed = entry.completed
        declined = entry.declined.total
        failures = entry.failures
    }
}

/// What the event log counts of the gateway between summaries.
struct GatewayTally {
    var completed: Int
    var rejected: Int
    var rerouted: Int
    var busy: Int
    var unavailable: Int
}
