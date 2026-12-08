import Foundation

/// Everything one device runs, as saved between launches.
public struct NodeSettings: Sendable, Equatable, Codable {
    /// The model this Mac serves, or nil to serve none.
    public var host: ModelConfig?
    /// Whether to serve `host`'s model file. Off keeps its settings for
    /// later, and serves Apple's model alone, or none.
    public var servesModelFile: Bool
    /// The gateway's port on 127.0.0.1.
    public var port: UInt16
    /// Whether clients must send the bearer token. Turning it off lets any
    /// process on this Mac use the gateway.
    public var requireToken: Bool
    /// Other devices' endpoint IDs, added by hand. Each may use this Mac's
    /// host, and this Mac's gateway sends work to theirs. With none, and none
    /// in the device directory, conflux starts no iroh endpoint and contacts
    /// nothing.
    public var peers: [String]
    /// Whether this Mac lists itself in the device directory, iCloud Keychain,
    /// and trusts the other devices listed there. Only a signed app has a
    /// directory; built from source, peers are added by hand.
    public var iCloudKeychain: Bool
    /// The endpoint ID this Mac last listed in the directory. Its listing gone
    /// while this is set means another device forgot this one.
    public var listedID: String?
    /// Apple's on-device model, served alongside `host`'s.
    public var appleModel: AppleModelSettings
    /// Whether this device runs a gateway for clients. An iPad doesn't: it
    /// serves its model to the Macs' gateways, and uses nobody's host
    /// (docs/plan.md, Phase 3).
    public var gateway: Bool
    /// Whether this device's hosts rest at serious heat, until it's back to
    /// fair (`ResourcePolicy`). Off until the owner turns it on.
    public var coolDown: Bool
    /// What the owner says about each model, by its ID, so a model chosen
    /// again gets its labels back. A model with none here has its defaults
    /// (`ModelLabels.defaults(for:)`).
    public var labels: [String: ModelLabels]
    /// Paid endpoints this Mac's gateway sends requests to, as their owner
    /// set them (`Endpoint`). Their keys are kept apart, in the keychain.
    public var endpoints: [Endpoint]

    public init(host: ModelConfig? = nil, port: UInt16 = 8090, requireToken: Bool = true, peers: [String] = [],
                iCloudKeychain: Bool = true, listedID: String? = nil,
                appleModel: AppleModelSettings = AppleModelSettings(), gateway: Bool = true,
                coolDown: Bool = false, servesModelFile: Bool = true, labels: [String: ModelLabels] = [:],
                endpoints: [Endpoint] = []) {
        self.host = host
        self.servesModelFile = servesModelFile
        self.port = port
        self.requireToken = requireToken
        self.peers = peers
        self.iCloudKeychain = iCloudKeychain
        self.listedID = listedID
        self.appleModel = appleModel
        self.gateway = gateway
        self.coolDown = coolDown
        self.labels = labels
        self.endpoints = endpoints
    }

    /// What the owner says about a model, or its defaults.
    public func labels(for modelID: String) -> ModelLabels {
        labels[modelID] ?? .defaults(for: modelID)
    }

    /// What the owner says about a model file's model, or, before they've
    /// said, what conflux suggests for it (`ModelCatalog`), from its header.
    public func labels(for config: ModelConfig) -> ModelLabels {
        labels[config.modelID] ?? ModelCatalog.defaults(forModelAt: config.model)?.labels
            ?? .defaults(for: config.modelID)
    }

    // Settings saved before a field existed still load.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(ModelConfig.self, forKey: .host)
        servesModelFile = try values.decodeIfPresent(Bool.self, forKey: .servesModelFile) ?? true
        port = try values.decodeIfPresent(UInt16.self, forKey: .port) ?? 8090
        requireToken = try values.decodeIfPresent(Bool.self, forKey: .requireToken) ?? true
        peers = try values.decodeIfPresent([String].self, forKey: .peers) ?? []
        iCloudKeychain = try values.decodeIfPresent(Bool.self, forKey: .iCloudKeychain) ?? true
        listedID = try values.decodeIfPresent(String.self, forKey: .listedID)
        appleModel = try values.decodeIfPresent(AppleModelSettings.self, forKey: .appleModel) ?? AppleModelSettings()
        gateway = try values.decodeIfPresent(Bool.self, forKey: .gateway) ?? true
        coolDown = try values.decodeIfPresent(Bool.self, forKey: .coolDown) ?? false
        labels = try values.decodeIfPresent([String: ModelLabels].self, forKey: .labels) ?? [:]
        endpoints = try values.decodeIfPresent([Endpoint].self, forKey: .endpoints) ?? []
    }
}

/// Whether to serve Apple's on-device model, and how (`AppleModelHost`).
public struct AppleModelSettings: Sendable, Equatable, Codable {
    /// Off until the owner turns it on.
    public var enabled: Bool
    public var slots: Int
    public var selfCheck: Bool

    public init(enabled: Bool = false, slots: Int = AppleModelHost.defaultSlots, selfCheck: Bool = true) {
        self.enabled = enabled
        self.slots = slots
        self.selfCheck = selfCheck
    }
}

/// A device this Mac trusts, and why: added by hand, listed in the device
/// directory, or both.
public struct TrustedPeer: Sendable, Equatable, Identifiable {
    public var id: String { endpointID }
    public let endpointID: String
    /// The name it listed itself under, when it's listed.
    public var name: String?
    public var addedByHand: Bool
    public var listed: Bool { name != nil }

    public init(endpointID: String, name: String? = nil, addedByHand: Bool = false) {
        self.endpointID = endpointID
        self.name = name
        self.addedByHand = addedByHand
    }

    /// Hand-added peers and listed devices together, each once, without this
    /// device or anything that isn't an endpoint ID.
    public static func merge(manual: [String], listed: [ListedDevice], this: String?) -> [TrustedPeer] {
        var peers: [String: TrustedPeer] = [:]
        for id in manual where DeviceIdentity.isEndpointID(id) {
            peers[id] = TrustedPeer(endpointID: id, addedByHand: true)
        }
        for device in listed where DeviceIdentity.isEndpointID(device.endpointID) {
            peers[device.endpointID, default: TrustedPeer(endpointID: device.endpointID)].name = device.name
        }
        if let this { peers[this] = nil }
        return peers.values.sorted { $0.endpointID < $1.endpointID }
    }
}

/// A peer as this Mac sees it, for the window.
public struct PeerStatus: Sendable, Equatable, Identifiable {
    public var id: String { endpointID }
    public var endpointID: String
    /// The scheduler's ID for the peer's host: the one it answers for by
    /// default, its model file's, or Apple's model when it has no model
    /// file.
    public var hostID: String
    public var path: PeerPath
    /// The scheduler's IDs for every host the peer serves, `hostID` first:
    /// Apple's model alongside the model file, say.
    public var hostIDs: [String]

    public init(endpointID: String, hostID: String, path: PeerPath, hostIDs: [String]? = nil) {
        self.endpointID = endpointID
        self.hostID = hostID
        self.path = path
        self.hostIDs = hostIDs ?? (hostID.isEmpty ? [] : [hostID])
    }
}

/// A device's gateway and its own hosts, started and stopped together. On an
/// iPad, its hosts alone.
public final class ConfluxNode: @unchecked Sendable {
    public let scheduler: Scheduler
    private let lock = NSLock()
    private var server: HTTPServer?
    /// The model file this device serves, with llama.cpp.
    private var host: (any ManagedHost)?
    /// Apple's on-device model, alongside it.
    private var apple: AppleModelHost?
    /// Each local host's resource monitor, by host ID.
    private var monitors: [String: ResourceMonitor] = [:]
    /// Whether local hosts rest at serious heat (`NodeSettings.coolDown`).
    private var coolDown = false
    /// Unloads the model under sustained critical memory pressure, and
    /// loads it again once pressure is normal (`MemoryRelief`).
    private var relief = MemoryRelief()
    /// When relief next looks again, if pressure doesn't change before.
    private var reliefCheck: Task<Void, Never>?
    /// The slots the model's owner asked for, which relief loads it with
    /// again.
    private var ownerSlots = 0
    private var boundPort: UInt16?
    private var service: HTTPServer?
    /// What peers' gateways are told this device serves.
    private var hostService: HostService?
    private var mesh: Mesh?
    /// Each peer's hosts, in the scheduler.
    private var remotes: [PeerHosts] = []
    private var meshFailure: String?
    private var identity: DeviceIdentity?
    private var manual: [String] = []
    private var directory: (any DeviceDirectory)?
    private var listed: [ListedDevice] = []
    private var directoryFailure: String?
    private var trusted: [TrustedPeer] = []
    private var watching: (task: Task<Void, Never>, ticker: Task<Void, Never>, wake: AsyncStream<Void>.Continuation)?
    /// Whether this node uses peers' hosts: only with a gateway to send them
    /// work.
    private var usesPeers = true
    /// Whether it has started since it last stopped, so stopping says so
    /// in the event log once.
    private var started = false
    /// The peers the event log last said it trusts.
    private var loggedTrust: [String]?
    /// What the owner says about each model, by its ID
    /// (`NodeSettings.labels`).
    private var labels: [String: ModelLabels] = [:]
    #if os(macOS)
    /// Each paid endpoint's model, by host ID, and what it was made from,
    /// so a change of settings or key replaces it.
    private var endpointHosts: [String: (host: EndpointHost, signature: String)] = [:]
    /// Each endpoint's limits, shared by its models, and what they were
    /// made from.
    private var endpointLimits: [UUID: (limits: EndpointLimits, signature: String)] = [:]
    /// The host IDs of the endpoints' models their owner shares with their
    /// other devices, which peers' gateways may send requests to.
    private var sharedEndpoints: [String] = []
    private let endpointUsage = EndpointUsage()
    private let endpointChecks = EndpointChecks()
    #endif
    /// How often a running node reads the directory. The keychain sends no
    /// notice of changes, so it asks.
    static let directoryInterval: Duration = .seconds(10)

    /// The scheduler's IDs for this device's hosts.
    public static let localHostID = "local"
    public static let appleHostID = "apple"

    public init(scheduler: Scheduler = Scheduler()) {
        self.scheduler = scheduler
    }

    public var port: UInt16? { lock.withLock { boundPort } }

    /// Starts the gateway first, so clients get answers ("starting") while the
    /// model loads, then the host, then the mesh if there are peers. Returns
    /// the gateway's port, or 0 without a gateway. A mesh that can't start
    /// leaves the gateway and host running, and says why in `meshProblem`.
    ///
    /// Peers are the hand-added ones and, with a `directory` and
    /// `settings.iCloudKeychain`, every other device listed there. The
    /// directory is read again every few seconds, and the mesh follows it.
    ///
    /// The gateway takes `pairedApps`' tokens as well as the owner's.
    @discardableResult
    public func start(_ settings: NodeSettings, identity: @autoclosure () throws -> DeviceIdentity = try .load(),
                      directory: (any DeviceDirectory)? = nil,
                      tokenURL: URL = TokenStore.defaultURL,
                      pairedApps: PairedApps? = nil) async throws -> UInt16 {
        await stop()
        var port: UInt16 = 0
        if settings.gateway {
            let token = settings.requireToken ? try TokenStore.token(at: tokenURL) : nil
            let gateway = Gateway(scheduler: scheduler, token: token, pairedApps: pairedApps)
            let server = HTTPServer { request in await gateway.handle(request) }
            port = try await server.start(port: settings.port)
            lock.withLock {
                self.server = server
                boundPort = port
            }
        }
        lock.withLock {
            usesPeers = settings.gateway
            coolDown = settings.coolDown
            labels = settings.labels
            started = true
        }
        events?.record("node", "started: conflux \(AppVersion.current), "
                       + (settings.gateway ? "gateway on 127.0.0.1:\(port)" : "no gateway")
                       + ", \(settings.peers.count) peer\(settings.peers.count == 1 ? "" : "s") added by hand"
                       + (settings.iCloudKeychain && directory != nil ? ", iCloud Keychain on" : ""))
        await scheduler.startRefreshing()

        // With no slots, a host that can't change its slots isn't started:
        // there'd be nothing it could do.
        if settings.servesModelFile, let config = settings.host,
           case let host = Self.host(for: config, labels: settings.labels(for: config)),
           config.slots > 0 || host is any ResizableHost {
            lock.withLock {
                self.host = host
                ownerSlots = config.slots
                relief = MemoryRelief()
            }
            await serve(host)
        }
        if settings.appleModel.enabled {
            let apple = AppleModelHost(id: Self.appleHostID, slots: settings.appleModel.slots,
                                       selfCheck: settings.appleModel.selfCheck,
                                       labels: settings.labels(for: AppleModelHost.alias))
            lock.withLock { self.apple = apple }
            await serve(apple)
        }
        #if os(macOS)
        // Only a gateway sends them requests.
        if settings.gateway { await setEndpoints(settings.endpoints) }
        #endif

        let directory = settings.iCloudKeychain ? directory : nil
        let manual = settings.peers.filter(DeviceIdentity.isEndpointID)
        lock.withLock {
            self.directory = directory
            self.manual = manual
        }
        // No peers and no directory, no endpoint: conflux contacts nothing,
        // and needs no key.
        guard directory != nil || !manual.isEmpty else { return port }
        do {
            let identity = try identity()
            lock.withLock { self.identity = identity }
        } catch {
            lock.withLock { meshFailure = "\(error)" }
            events?.record("node", "mesh not running: \(error)")
            return port
        }
        await refreshPeers()
        if directory != nil { watchDirectory() }
        return port
    }

    /// Adds a local host to the scheduler, starts it, and holds its slots to
    /// what resource policy allows.
    private func serve(_ host: any LocalHost) async {
        let monitor = ResourceMonitor()
        lock.withLock { monitors[host.id] = monitor }
        await scheduler.add(host)
        let resizable = host as? any ResizableHost
        monitor.start { [weak self] reading in
            Task { await self?.limit(host, under: reading) }
            if let resizable { Task { await self?.relieve(resizable) } }
        }
        Task { await host.start() }
    }

    /// Unloads a host's model once memory pressure has been critical for a
    /// few seconds, and loads it again with its owner's slots once pressure
    /// has been normal for a while (`MemoryRelief`). Only a host whose slots
    /// can change: one that can't is only paused.
    private func relieve(_ host: any ResizableHost) async {
        let now = ContinuousClock.now
        guard let (action, slots, monitor) = lock.withLock({ () -> (MemoryRelief.Action, Int, ResourceMonitor)? in
            guard let monitor = monitors[host.id], self.host === host else { return nil }
            let action = relief.observe(monitor.reading.memory, at: now)
            reliefCheck?.cancel()
            reliefCheck = relief.nextCheck.map { next in
                Task { [weak self] in
                    try? await Task.sleep(until: next, clock: .continuous)
                    guard !Task.isCancelled, let self else { return }
                    // In a task of its own: relieving cancels this check to
                    // replace it, and loading the model again shouldn't run
                    // in a cancelled task.
                    Task { await self.relieve(host) }
                }
            }
            return (action, ownerSlots, monitor)
        }) else { return }
        switch action {
        case .none: return
        // Stopping what runs: the device is short of memory now, and the
        // gateways send those requests elsewhere.
        case .release: await host.resize(to: 0, cancelling: true, because: MemoryRelief.reason)
        case .restore: await host.resize(to: slots, cancelling: false)
        }
        await limit(host, under: monitor.reading)
    }

    /// The device's memory pressure, and what resource policy is doing
    /// about it, for the Memory pressure tile. Nil without a host on this
    /// device, which is what watches it.
    public var memoryStatus: MemoryStatus? {
        let (hosts, monitor, relief) = lock.withLock {
            ([host as (any LocalHost)?, apple].compactMap { $0 }, monitors.values.first, relief)
        }
        guard let pressure = monitor?.reading.memory else { return nil }
        return MemoryStatus(pressure: pressure, action: relief.action(slots: hosts.map(\.slots), memory: pressure))
    }

    /// Holds a host to what resource policy allows of the slots it has now,
    /// or lifts the limit when nothing limits it.
    private func limit(_ host: any LocalHost, under reading: ResourceReading) async {
        let limit = ResourcePolicy.limit(slots: host.slots, reading: reading, coolDown: lock.withLock { coolDown })
        await scheduler.setLimit(limit.reason == nil ? nil : limit.slots, reason: limit.reason, for: host.id)
    }

    /// Rests this device's hosts at serious heat, or stops resting them,
    /// while they serve.
    public func setCoolDown(_ on: Bool) async {
        let watched = lock.withLock { () -> [(any LocalHost, ResourceMonitor)] in
            coolDown = on
            return [host as (any LocalHost)?, apple].compactMap { host in
                host.flatMap { host in monitors[host.id].map { (host, $0) } }
            }
        }
        for (host, monitor) in watched { await limit(host, under: monitor.reading) }
    }

    /// What the Heat tile shows for this device's hosts now.
    public var heatStatus: HeatStatus {
        let (hosts, reading, coolDown) = lock.withLock {
            ([host as (any LocalHost)?, apple].compactMap { $0 }, monitors.values.first?.reading, coolDown)
        }
        return ResourcePolicy.heat(slots: hosts.map(\.slots), reading: reading ?? ResourceMonitor().reading,
                                   coolDown: coolDown)
    }

    /// Changes how many requests this device's model runs at once, without
    /// stopping (`LlamaHost.resize(to:cancelling:)`). None frees the model
    /// and leaves requests to peers' hosts. Does nothing without a model, or
    /// with a runtime whose slots can't change, such as `llama-server`.
    /// While memory relief has unloaded the model, it only takes the slots
    /// for when the model loads again.
    public func setSlots(_ slots: Int, cancelling: Bool) async {
        let (host, monitor, released) = lock.withLock { () -> ((any ManagedHost)?, ResourceMonitor?, Bool) in
            ownerSlots = slots
            return (self.host, self.host.flatMap { monitors[$0.id] }, relief.released)
        }
        guard let host = host as? any ResizableHost, !released else { return }
        await host.resize(to: slots, cancelling: cancelling)
        if let monitor { await limit(host, under: monitor.reading) }
    }

    /// Changes how many requests Apple's model runs at once, without
    /// stopping (`AppleModelHost.resize(to:cancelling:because:)`). Does
    /// nothing while it isn't served.
    public func setAppleSlots(_ slots: Int, cancelling: Bool) async {
        guard let (apple, monitor) = lock.withLock({ apple.map { ($0, monitors[$0.id]) } }) else { return }
        await apple.resize(to: slots, cancelling: cancelling)
        if let monitor { await limit(apple, under: monitor.reading) }
    }

    /// Starts serving a model file while the node runs, or, with nil, stops
    /// serving it: it takes no new requests, and goes once those it runs
    /// have finished, or, `cancelling`, at once, each going to another host.
    /// Peers' gateways hear of it at their next status.
    public func setModelFile(_ config: ModelConfig?, cancelling: Bool = false) async {
        if let old = lock.withLock({ () -> (any ManagedHost)? in
            defer {
                if let host { monitors.removeValue(forKey: host.id)?.stop() }
                host = nil
                reliefCheck?.cancel(); reliefCheck = nil; relief = MemoryRelief()
            }
            return host
        }) {
            announce()
            await scheduler.retire(hostID: old.id, cancelling: cancelling)
            old.stop()
        }
        guard let config, case let host = Self.host(for: config, labels: labels(for: config)),
              config.slots > 0 || host is any ResizableHost
        else { return }
        lock.withLock {
            self.host = host
            ownerSlots = config.slots
        }
        await serve(host)
        announce()
    }

    /// Starts serving Apple's on-device model while the node runs, or, with
    /// nil, stops serving it, as `setModelFile` does.
    public func setAppleModel(_ settings: AppleModelSettings?, cancelling: Bool = false) async {
        if let old = lock.withLock({ () -> AppleModelHost? in
            defer {
                if let apple { monitors.removeValue(forKey: apple.id)?.stop() }
                apple = nil
            }
            return apple
        }) {
            announce()
            await scheduler.retire(hostID: old.id, cancelling: cancelling)
            old.stop()
        }
        guard let settings, settings.enabled else { return }
        let apple = AppleModelHost(id: Self.appleHostID, slots: settings.slots, selfCheck: settings.selfCheck,
                                   labels: labels(for: AppleModelHost.alias))
        lock.withLock { self.apple = apple }
        await serve(apple)
        announce()
    }

    /// Labels a model as its owner says, at once if this device serves it,
    /// and for whenever it serves it again. Peers' gateways hear of it at
    /// their next status.
    public func setLabels(_ labels: ModelLabels, forModel modelID: String) {
        let hosts = lock.withLock { () -> [any LocalHost] in
            self.labels[modelID] = labels
            var hosts: [any LocalHost] = []
            if let host, host.config.modelID == modelID { hosts.append(host) }
            if let apple, modelID == AppleModelHost.alias { hosts.append(apple) }
            return hosts
        }
        for host in hosts { host.label(labels) }
    }

    private func labels(for modelID: String) -> ModelLabels {
        lock.withLock { labels[modelID] } ?? .defaults(for: modelID)
    }

    private func labels(for config: ModelConfig) -> ModelLabels {
        lock.withLock { labels[config.modelID] } ?? ModelCatalog.defaults(forModelAt: config.model)?.labels
            ?? .defaults(for: config.modelID)
    }

    /// The model file's files, for peers to copy: the starter model's
    /// included. None for Apple's model.
    private var servedFiles: [PeerFile.Role: String] {
        var files: [PeerFile.Role: String] = [:]
        if let config = lock.withLock({ host?.config }) {
            files[.model] = config.model
            files[.projector] = config.projector
        }
        return files
    }

    /// Tells peers' gateways, through the host service, which hosts and
    /// files this device serves now.
    private func announce() {
        lock.withLock { hostService }?.update(hostIDs: servedHostIDs, files: servedFiles)
    }

    /// The hosts this device serves its peers' gateways: its own, the model
    /// file's first, then the paid endpoints' models its owner shares,
    /// which this Mac forwards to, so their keys stay here.
    private var servedHostIDs: [String] {
        var ids = localHosts.map(\.id)
        #if os(macOS)
        ids += lock.withLock { sharedEndpoints }
        #endif
        return ids
    }

    /// Why this device's model has fewer slots than asked for, when it does.
    public var slotProblem: String? { (lock.withLock { host } as? LlamaHost)?.slotProblem }

    /// The hosts on this device.
    private var localHosts: [any LocalHost] {
        lock.withLock { [host as (any LocalHost)?, apple].compactMap { $0 } }
    }

    /// Reads the directory, then grows or restarts the mesh to match. A
    /// directory that can't be read leaves the peers it last gave: an
    /// unreadable list trusts nobody new.
    func refreshPeers() async {
        let (identity, manual, directory) = lock.withLock { (self.identity, self.manual, self.directory) }
        guard let identity else { return }
        if let directory {
            do {
                let listed = try directory.others(than: identity.endpointID)
                let recovered = lock.withLock { () -> Bool in
                    defer { self.listed = listed; directoryFailure = nil }
                    return directoryFailure != nil
                }
                if recovered { events?.record("node", "reading the device directory again") }
            } catch {
                let first = lock.withLock { () -> Bool in
                    defer { directoryFailure = "\(error)" }
                    return directoryFailure == nil
                }
                if first { events?.record("node", "can't read the device directory: \(error)") }
            }
        }
        let trusted = TrustedPeer.merge(manual: manual, listed: lock.withLock { listed }, this: identity.endpointID)
        await apply(trusted, identity: identity)
    }

    /// Makes the mesh trust exactly `trusted`. Added peers join the running
    /// mesh; a removed one means a new mesh, because apple-iroh can't take an
    /// ID off its allow list or close one peer's connection.
    private func apply(_ trusted: [TrustedPeer], identity: DeviceIdentity) async {
        let wanted = trusted.map(\.endpointID)
        let (mesh, usesPeers) = lock.withLock { () -> (Mesh?, Bool) in
            self.trusted = trusted
            return (self.mesh, self.usesPeers)
        }
        let current = Set(mesh?.peers ?? [])
        guard Set(wanted) != current || (mesh == nil && !wanted.isEmpty) else { return }
        // By the IDs the scheduler gives their hosts, which the rest of the
        // log uses; not by name.
        if lock.withLock({ defer { loggedTrust = wanted }; return loggedTrust != wanted }) {
            events?.record("node", wanted.isEmpty ? "trusts no peers"
                           : "trusts \(wanted.count) peer\(wanted.count == 1 ? "" : "s"): "
                           + wanted.map { RemoteHost.id($0) }.joined(separator: ", "))
        }
        do {
            if let mesh, current.isSubset(of: wanted) {
                let added = wanted.filter { !current.contains($0) }
                try mesh.allow(added)
                let joined = usesPeers ? added.compactMap { peer in
                    mesh.link(to: peer).map { PeerHosts(endpointID: peer, link: $0, scheduler: scheduler) }
                } : []
                lock.withLock { remotes += joined }
                for remote in joined { await remote.start() }
            } else {
                await stopMesh()
                if !wanted.isEmpty { try await startMesh(peers: wanted, identity: identity) }
            }
            lock.withLock { meshFailure = nil }
        } catch {
            // It tries again with each read of the directory: said once.
            let message = "\(error)"
            if lock.withLock({ defer { meshFailure = message }; return meshFailure != message }) {
                events?.record("node", "mesh not running: \(message)")
            }
        }
    }

    private func watchDirectory() {
        let (ticks, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.directoryInterval)
                wake.yield()
            }
        }
        let task = Task { [weak self] in
            for await _ in ticks { await self?.refreshPeers() }
        }
        lock.withLock { watching = (task, ticker, wake) }
    }

    /// Reads the directory now rather than at the next tick, after this
    /// device changed it.
    public func refreshSoon() { lock.withLock { watching?.wake }?.yield() }

    private func startMesh(peers: [String], identity: DeviceIdentity) async throws {
        // This device's hosts, for peers' gateways: the model file's first,
        // then Apple's model, each named in the status so a peer's gateway
        // can ask for the second (`PeerHosts`). Served without a host too,
        // so peers hear "serves no model" rather than nothing.
        // And the files of the model it serves, the starter model's
        // included, for peers to copy. None for Apple's model.
        let handler = HostService(scheduler: scheduler, hostIDs: servedHostIDs, files: servedFiles)
        lock.withLock { hostService = handler }
        let service: HTTPServer
        let exposure: Mesh.Exposure
        if let path = Self.hostSocket {
            service = HTTPServer(onlyFromThisProcess: false) { request in await handler.handle(request) }
            try await service.start(socket: path)
            exposure = .socket(path)
        } else {
            service = HTTPServer(onlyFromThisProcess: true) { request in await handler.handle(request) }
            exposure = .port(try await service.start(port: 0))
        }
        lock.withLock { self.service = service }
        let mesh: Mesh
        do {
            mesh = try Mesh(identity: identity, peers: peers, exposing: exposure)
        } catch {
            service.stop()
            lock.withLock { self.service = nil }
            throw error
        }
        let remotes = lock.withLock { usesPeers } ? peers.compactMap { peer in
            mesh.link(to: peer).map { PeerHosts(endpointID: peer, link: $0, scheduler: scheduler) }
        } : []
        lock.withLock {
            self.mesh = mesh
            self.remotes = remotes
        }
        for remote in remotes { await remote.start() }
    }

    /// The Unix socket peers' streams reach the host service through, or nil
    /// for a loopback port.
    ///
    /// On a Mac, a loopback port, and the host service takes connections only
    /// from this process (`ProcessSockets`). iPadOS can't say which process
    /// connected, so there a socket in the app's container, which other apps
    /// can't reach. `CONFLUX_HOST_SOCKET=1` uses the socket on a Mac too, to
    /// test that path.
    static var hostSocket: String? {
        #if os(macOS)
        guard ProcessInfo.processInfo.environment["CONFLUX_HOST_SOCKET"] == "1" else { return nil }
        #endif
        return socketPath(in: NSTemporaryDirectory(), pid: getpid())
    }

    /// The longest a socket's path can be, in bytes.
    static let socketPathLimit = 103

    /// A socket in `directory`, one per process so two on one Mac don't
    /// collide. iPadOS's temporary directory, in the app's container, takes
    /// 89 of the 103 bytes a socket's path holds, so there the name is as
    /// short as it can be.
    static func socketPath(in directory: String, pid: Int32) -> String {
        let directory = directory as NSString
        let path = directory.appendingPathComponent("conflux-\(pid).sock")
        guard path.utf8.count > socketPathLimit else { return path }
        return directory.appendingPathComponent("c\(pid)")
    }

    /// Why the mesh isn't running, when there are peers and it should be.
    public var meshProblem: String? { lock.withLock { meshFailure } }

    /// Why the directory couldn't be read, the last time it was asked.
    public var directoryProblem: String? { lock.withLock { directoryFailure } }

    /// The devices the mesh trusts now, and why.
    public var trustedPeers: [TrustedPeer] { lock.withLock { trusted } }

    /// Each peer, and how its connection is carried. A peer's `hostID` is
    /// empty on a node that doesn't use peers' hosts.
    public var peers: [PeerStatus] {
        let (mesh, remotes) = lock.withLock { (self.mesh, self.remotes) }
        guard let mesh else { return [] }
        return mesh.peers.map { peer in
            let remote = remotes.first { $0.endpointID == peer }
            return PeerStatus(endpointID: peer, hostID: remote?.primary.id ?? "", path: mesh.path(to: peer),
                              hostIDs: remote?.hosts.map(\.id) ?? [])
        }
    }

    /// The files a peer's host offers: the model it serves and its
    /// projector. The peer is one this device trusts, and the mesh is
    /// running, with or without a host of its own. Takes as long as the peer
    /// takes to hash its files, if it hasn't yet.
    public func files(of peer: String) async throws -> PeerFileList {
        try await peerFiles(peer).list()
    }

    /// Copies one of a peer's files to `destination`, through `partial`,
    /// resuming what an earlier pull left there (`PeerFiles.pull`). Cancel
    /// the task to stop it; the partial file stays, to resume.
    public func pull(_ file: PeerFile, from peer: String, to destination: URL, partial: URL,
                     progress: @escaping @Sendable (PullProgress) -> Void = { _ in }) async throws {
        try await peerFiles(peer).pull(file, to: destination, partial: partial, progress: progress)
    }

    private func peerFiles(_ peer: String) throws -> PeerFiles {
        guard let link = lock.withLock({ mesh })?.link(to: peer) else { throw PeerFilesError.notAPeer }
        return PeerFiles(link: link)
    }

    /// Devices that tried to connect and weren't peers.
    public var refusedConnections: Int { lock.withLock { mesh }?.refused ?? 0 }

    /// The host for a model, by its runtime. iPadOS can't start processes,
    /// so there a `llama-server` setting runs in-process instead.
    static func host(for config: ModelConfig, labels: ModelLabels = ModelLabels()) -> any ManagedHost {
        switch config.runtime {
        case .inProcess:
            return LlamaHost(config: config, labels: labels)
        case .llamaServer:
            #if os(macOS)
            return LlamaServerHost(config: config, labels: labels)
            #else
            return LlamaHost(config: config, labels: labels)
            #endif
        }
    }

    public func stop() async {
        // The watcher changes the mesh, so it stops first.
        if let watching = lock.withLock({ () -> (task: Task<Void, Never>, ticker: Task<Void, Never>,
                                                 wake: AsyncStream<Void>.Continuation)? in
            defer { self.watching = nil }
            return self.watching
        }) {
            watching.ticker.cancel()
            watching.wake.finish()
            await watching.task.value
        }
        let hosts = localHosts
        let (server, monitors) = lock.withLock { () -> (HTTPServer?, [ResourceMonitor]) in
            defer {
                self.server = nil; host = nil; apple = nil; self.monitors = [:]; boundPort = nil
                reliefCheck?.cancel(); reliefCheck = nil; relief = MemoryRelief()
            }
            return (self.server, Array(self.monitors.values))
        }
        for monitor in monitors { monitor.stop() }
        for host in hosts { host.stop() }
        server?.stop()
        await scheduler.setDraining(false)
        await stopMesh()
        lock.withLock {
            meshFailure = nil
            identity = nil
            manual = []
            usesPeers = true
            directory = nil
            listed = []
            directoryFailure = nil
            trusted = []
            loggedTrust = nil
        }
        await scheduler.stopRefreshing()
        for host in hosts { await scheduler.remove(hostID: host.id) }
        #if os(macOS)
        await setEndpoints([])
        #endif
        if lock.withLock({ defer { started = false }; return started }) { events?.record("node", "stopped") }
    }

    #if os(macOS)
    /// Serves these paid endpoints' models, and no others: a model whose
    /// endpoint's settings or key changed is replaced, and one that's gone
    /// stops at once, each request it runs going to another host. A new or
    /// changed model runs its self-check; one that hasn't changed takes the
    /// result it last had. An endpoint with a problem (`Endpoint.problem`)
    /// is left out, and the event log says why.
    ///
    /// The models of an endpoint its owner shares are served to peers'
    /// gateways too, and peers hear of them in the next status. Sharing it,
    /// or no longer, changes nothing else, so it doesn't replace the host.
    public func setEndpoints(_ endpoints: [Endpoint]) async {
        var wanted: [String: (endpoint: Endpoint, model: EndpointModel, key: EndpointKey?, problem: String?,
                              signature: String)] = [:]
        let problems = Endpoint.problems(endpoints)
        let names = endpoints.map(\.name)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for endpoint in endpoints where endpoint.problem == nil && names.filter({ $0 == endpoint.name }).count == 1 {
            var key: EndpointKey?, problem: String?
            do throws(EndpointKeys.Problem) { key = try EndpointKeys.key(for: endpoint) } catch { problem = "\(error)" }
            var unshared = endpoint
            unshared.thisMacOnly = true
            let settings = (try? encoder.encode(unshared)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            for model in endpoint.models {
                let id = EndpointHost.hostID(endpoint: endpoint.name, model: model.upstreamID)
                wanted[id] = (endpoint, model, key, problem,
                              [settings, model.upstreamID, key?.digest ?? problem ?? "no key"].joined(separator: "\n"))
            }
        }
        for problem in problems { events?.record("node", "endpoint not served: \(problem)") }
        let shared = wanted.filter { $0.value.endpoint.shared }.keys.sorted()

        let (gone, added, sharing) = lock.withLock { () -> ([EndpointHost], [EndpointHost], Bool) in
            var gone: [EndpointHost] = []
            for (id, served) in endpointHosts where wanted[id]?.signature != served.signature {
                gone.append(served.host)
                endpointHosts[id] = nil
            }
            var added: [EndpointHost] = []
            for (id, want) in wanted where endpointHosts[id] == nil {
                let limitsSignature = "\(want.endpoint.requestsPerMinute)/\(want.endpoint.requestsPerDay)"
                let limits: EndpointLimits
                if let known = endpointLimits[want.endpoint.id], known.signature == limitsSignature {
                    limits = known.limits
                } else {
                    limits = EndpointLimits(endpoint: want.endpoint, usage: endpointUsage)
                    endpointLimits[want.endpoint.id] = (limits, limitsSignature)
                }
                let host = EndpointHost(endpoint: want.endpoint, model: want.model, key: want.key,
                                        keyProblem: want.problem, limits: limits, checks: endpointChecks)
                endpointHosts[id] = (host, want.signature)
                added.append(host)
            }
            let used = Set(endpointHosts.values.map(\.host.endpoint.id))
            endpointLimits = endpointLimits.filter { used.contains($0.key) }
            let sharing = shared != sharedEndpoints || !gone.isEmpty || !added.isEmpty
            sharedEndpoints = shared
            return (gone, added, sharing)
        }
        for host in gone {
            await scheduler.retire(hostID: host.id, cancelling: true)
            host.stop()
        }
        for host in added {
            await scheduler.add(host)
            Task { await host.start() }
        }
        // Peers hear of a shared host once it's in the scheduler, and stop
        // asking for one that's gone.
        if sharing { announce() }
    }

    /// One paid model's host, by its host ID.
    private func endpointHost(_ id: String) -> EndpointHost? { lock.withLock { endpointHosts[id]?.host } }

    /// Checks a paid model again, as its owner asked: a few paid requests.
    public func checkEndpointModelAgain(_ id: String) async {
        guard let host = endpointHost(id) else { return }
        events?.record("node", "\(id): checking again, as its owner asked")
        await host.checkAgain()
    }

    /// Serves a paid model whose self-check failed, as its owner chose
    /// (`EndpointHost.serveAnyway`).
    public func serveEndpointModelAnyway(_ id: String) {
        guard let host = endpointHost(id) else { return }
        host.serveAnyway()
        if let why = host.servedDespite { events?.record("node", "\(id): served anyway by its owner, though \(why)") }
    }

    /// The failed self-check a paid model is served despite, by its owner's
    /// choice, or nil.
    public func endpointModelServedDespite(_ id: String) -> String? { endpointHost(id)?.servedDespite }
    #endif

    private func stopMesh() async {
        let (service, mesh, remotes) = lock.withLock { () -> (HTTPServer?, Mesh?, [PeerHosts]) in
            defer { self.service = nil; self.hostService = nil; self.mesh = nil; self.remotes = [] }
            return (self.service, self.mesh, self.remotes)
        }
        for remote in remotes { await remote.stop() }
        service?.stop()
        mesh?.stop()
    }

    /// Sets this device's hosts' intent. Draining drains the gateway too:
    /// it finishes what clients sent it, on any host, and takes nothing new
    /// from them, so the device can stop without cutting anything off.
    /// Pausing is for this device's hosts alone, and its gateway goes on
    /// sending clients' work to peers.
    public func setIntent(_ intent: OwnerIntent) async {
        for host in localHosts { await scheduler.setIntent(intent, for: host.id) }
        await scheduler.setDraining(intent == .draining)
    }

    public var logURL: URL? { lock.withLock { host?.logURL } }

    /// Where it writes what happens to the mesh: its scheduler's log.
    public var events: EventLog? { scheduler.events }
}
