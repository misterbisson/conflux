import ConfluxCore
import Foundation

/// `conflux serve`: the gateway and this Mac's host, without a window.
enum ServeCommand {
    static let usage = """
    usage: conflux                  open the window
           conflux serve [--model PATH] [--apple-model] [--peer ID ...] [--endpoints FILE] [options]
                         [-- llama-server arguments]
           conflux token [--rotate] print the gateway's bearer token
           conflux id [--identity NAME]
                                    print this device's endpoint ID, for peers
           conflux log [--identity NAME]
                                    print what happened to the mesh: hosts
                                    coming and going, and what each did

    serve: run the gateway on 127.0.0.1, serve a model file, Apple's
    on-device model or both, and use peers' and paid endpoints'. It needs a
    model, peers or endpoints.

      --model PATH            GGUF model file
      --mmproj PATH           multimodal projector, for vision models
      --slots N               requests run at once (default 1)
      --ctx-per-slot N        context per slot (default 4096)

      For a model conflux knows, these and --image-min-tokens, --tags and
      --answers default to what it suggests, which it prints.

      --max-image-dimension N longest image side clients should send (default 1024)
      --image-min-tokens N    fewest tokens per image (Qwen-VL models want 1024)
      --tags LIST             the work the model is trusted with, comma
                              separated: image-description, image-critique,
                              editorial, writing, reasoning, code, tools, or
                              tags of your own
      --answers WHEN          when the model answers a request that doesn't
                              name it: any request it meets (any), only
                              requests that name one of its tags (asked), or
                              only when no other model the request accepts
                              can take it (backstop)
      --only-when-asked       the same as --answers asked
      --port N                gateway port (default 8090)
      --no-token              let clients connect without the bearer token
      --skip-self-check       report Ready without checking the model reads input
      --apple-model           also serve Apple's on-device model, as the one
                              this device runs, such as afm-3-core, and as
                              apple-on-device (Apple Intelligence must be on)
      --apple-slots N         its requests run at once (default 2)
      --apple-tags LIST       its tags (default image-description; "" for none)
      --runtime NAME          in-process (default), or llama-server to run
                              llama.cpp's server as a separate process
      --llama-server PATH     llama-server to run (default: Homebrew or PATH)
      --peer ID               another device's endpoint ID (from its conflux id):
                              it may use this host, and this gateway uses its.
                              Repeat for more. Peers have to name each other.
      --identity NAME         which of this Mac's device keys to use (default
                              "default"), so two nodes can run on one Mac
      --endpoints FILE        paid, OpenAI-compatible endpoints, as JSON (see
                              docs/running.md). Each request to one costs
                              money. A paid model answers as a backstop unless
                              its "answers" says any or asked, and its exact
                              ID always reaches it. Each endpoint's key goes
                              in a key_file only you can read (chmod 600).

    Arguments after -- go to llama-server, with --runtime llama-server.
    """

    struct Options {
        var settings: NodeSettings
        var identity: String
        /// What conflux suggests for the model, when it knows it.
        var known: ModelDefaults?
    }

    static func parse(_ args: [String]) throws -> Options {
        var values: [String: String] = [:]
        var peers: [String] = []
        var flags: Set<String> = []
        var extra: [String] = []
        var index = 0
        let valued: Set<String> = ["--model", "--mmproj", "--slots", "--ctx-per-slot", "--max-image-dimension",
                                   "--port", "--llama-server", "--image-min-tokens", "--runtime", "--identity",
                                   "--apple-slots", "--tags", "--apple-tags", "--endpoints", "--answers"]
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                extra = Array(args[(index + 1)...])
                break
            } else if ["--no-token", "--skip-self-check", "--apple-model", "--only-when-asked"].contains(arg) {
                flags.insert(arg)
                index += 1
            } else if arg == "--peer" {
                guard index + 1 < args.count else { throw UsageError("--peer needs an endpoint ID") }
                let id = args[index + 1].lowercased()
                guard DeviceIdentity.isEndpointID(id) else {
                    throw UsageError("--peer takes 64 hex characters, from the other device's conflux id")
                }
                peers.append(id)
                index += 2
            } else if valued.contains(arg) {
                guard index + 1 < args.count else { throw UsageError("\(arg) needs a value") }
                values[arg] = args[index + 1]
                index += 2
            } else {
                throw UsageError("unknown option: \(arg)")
            }
        }
        let model = values["--model"]
        let apple = flags.contains("--apple-model")
        let endpoints = try values["--endpoints"].map(endpoints(in:)) ?? []
        guard model != nil || apple || !peers.isEmpty || !endpoints.isEmpty else {
            throw UsageError("give a --model, --apple-model, a --peer, --endpoints, or more than one")
        }
        if values["--apple-slots"] != nil && !apple { throw UsageError("--apple-slots needs --apple-model") }
        if values["--apple-tags"] != nil && !apple { throw UsageError("--apple-tags needs --apple-model") }
        let answers: Answers?
        switch (values["--answers"], flags.contains("--only-when-asked")) {
        case (nil, false): answers = nil
        case (nil, true): answers = .asked
        case (let name?, let asked):
            guard let named = Answers(rawValue: name) else {
                throw UsageError("--answers takes any, asked or backstop")
            }
            if asked && named != .asked { throw UsageError("--only-when-asked is --answers asked") }
            answers = named
        }
        if (values["--tags"] != nil || answers != nil) && model == nil {
            throw UsageError("--tags and --answers need --model")
        }
        func tags(_ flag: String) throws -> [String]? {
            guard let text = values[flag] else { return nil }
            let tags = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
            if let bad = tags.first(where: { !ModelTag.isValid($0) }) {
                throw UsageError("\(flag): \(bad) isn't a tag: "
                                 + (ModelTag.problem(withCustom: bad) ?? "use lowercase letters, digits and hyphens"))
            }
            return tags
        }
        func int(_ flag: String, _ fallback: Int, minimum: Int = 1) throws -> Int {
            guard let text = values[flag] else { return fallback }
            guard let value = Int(text), value >= minimum else { throw UsageError("\(flag) must be at least \(minimum)") }
            return value
        }
        let port = try int("--port", 8090, minimum: 0)
        guard port <= 65535 else { throw UsageError("--port must be at most 65535") }
        let runtime = try values["--runtime"].map { name in
            guard let runtime = ModelConfig.Runtime(rawValue: name) else {
                throw UsageError("--runtime is in-process or llama-server")
            }
            return runtime
        } ?? .inProcess
        if runtime == .inProcess && (!extra.isEmpty || values["--llama-server"] != nil) {
            throw UsageError("llama-server options need --runtime llama-server")
        }
        var host = try model.map { model in ModelConfig(
            runtime: runtime, model: model, projector: values["--mmproj"],
            slots: try int("--slots", 1), contextPerSlot: try int("--ctx-per-slot", 4096, minimum: 256),
            maxImageDimension: try int("--max-image-dimension", 1024, minimum: 64),
            imageMinTokens: values["--image-min-tokens"] == nil ? nil : try int("--image-min-tokens", 0),
            selfCheck: !flags.contains("--skip-self-check"),
            executable: values["--llama-server"], extraArguments: extra) }
        let appleModel = AppleModelSettings(enabled: apple, slots: try int("--apple-slots", AppleModelHost.defaultSlots),
                                            selfCheck: !flags.contains("--skip-self-check"))
        // A model conflux knows takes its suggestions for what isn't given.
        let known = model.flatMap(ModelCatalog.defaults(forModelAt:))
        if let known, var config = host {
            if values["--ctx-per-slot"] == nil { config.contextPerSlot = known.contextPerSlot }
            if values["--slots"] == nil, let slots = known.slots { config.slots = slots }
            if values["--image-min-tokens"] == nil { config.imageMinTokens = known.imageMinTokens }
            host = config
        }
        var labels: [String: ModelLabels] = [:]
        if let host, values["--tags"] != nil || answers != nil {
            labels[host.modelID] = ModelLabels(tags: try tags("--tags") ?? known?.labels.tags ?? [],
                                               answers: answers ?? known?.labels.answers ?? .any)
        }
        if let tags = try tags("--apple-tags") { labels[AppleModelHost.alias] = ModelLabels(tags: tags) }
        let settings = NodeSettings(host: host, port: UInt16(port), requireToken: !flags.contains("--no-token"),
                                    peers: peers, appleModel: appleModel, labels: labels, endpoints: endpoints)
        return Options(settings: settings, identity: values["--identity"] ?? "default", known: known)
    }

    /// Paid endpoints from a file, each sound, and each that takes a key
    /// reading it from a file: there's no keychain here.
    static func endpoints(in path: String) throws -> [Endpoint] {
        let endpoints: [Endpoint]
        do {
            endpoints = try Endpoint.load(from: URL(fileURLWithPath: path))
        } catch let error as DecodingError {
            throw UsageError("--endpoints: \(path) isn't endpoints: \(Self.describe(error))")
        } catch {
            throw UsageError("--endpoints: can't read \(path): \(error.localizedDescription)")
        }
        if let problem = Endpoint.problems(endpoints).first { throw UsageError("--endpoints: \(problem)") }
        for endpoint in endpoints {
            if endpoint.usesKey && endpoint.keyFile == nil {
                throw UsageError("--endpoints: \(endpoint.name) needs a key_file, or \"uses_key\": false")
            }
            if endpoint.models.isEmpty { throw UsageError("--endpoints: \(endpoint.name) enables no models") }
        }
        return endpoints
    }

    static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            context.debugDescription.isEmpty || context.debugDescription.hasPrefix("No value")
                ? "\(key.stringValue) is missing" : context.debugDescription
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            ([context.codingPath.map(\.stringValue).joined(separator: ".")].filter { !$0.isEmpty }
                + [context.debugDescription]).joined(separator: ": ")
        @unknown default: "\(error)"
        }
    }

    struct UsageError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func run(_ args: [String]) async -> Int32 {
        let settings: NodeSettings, identity: String, known: ModelDefaults?
        do {
            (settings, identity, known) = try {
                let options = try parse(args)
                return (options.settings, options.identity, options.known)
            }()
        } catch {
            say("conflux: \(error)\n\n\(usage)")
            return 64
        }
        let node = ConfluxNode(scheduler: Scheduler(events: EventLog(url: EventLog.defaultURL(identity: identity))))
        let port: UInt16
        do {
            port = try await node.start(settings, identity: try DeviceIdentity.load(label: identity))
        } catch {
            say("conflux: can't start the gateway: \(error.localizedDescription)")
            return 1
        }
        // Serving until stopped, so awake until stopped: a Mac that idle
        // sleeps is woken by every request a peer sends, and sleeps again
        // in the middle of running it.
        awake.set(true)
        say("gateway on http://127.0.0.1:\(port)/v1")
        if let known, let config = settings.host {
            let labels = settings.labels(for: config)
            say("\(known.name): conflux suggests \(known.summary); serving with "
                + "\(config.contextPerSlot.formatted()) tokens per slot, \(config.slots) slot\(config.slots == 1 ? "" : "s"), "
                + (labels.tags.isEmpty ? "no tags" : "tagged \(labels.tags.joined(separator: ", "))")
                + (labels.answers == .any ? "" : ", answering \(labels.answers.summary)"))
        }
        say(settings.requireToken ? "token: conflux token (stored at \(TokenStore.defaultURL.path))"
            : "no token required: any process on this Mac can use the gateway")
        if let log = node.logURL { say("llama.cpp log: \(log.path)") }
        for endpoint in settings.endpoints {
            say("paid endpoint \(endpoint.name): \(endpoint.requestsPerMinute) requests a minute, "
                + "\(endpoint.requestsPerDay) a day")
            for model in endpoint.models {
                say("  \(endpoint.name)/\(model.upstreamID): "
                    + (model.tags.isEmpty ? "no tags" : "tagged \(model.tags.joined(separator: ", "))")
                    + ", answering \(model.answers.summary)")
            }
        }
        if let events = node.events { say("mesh log: \(events.url.path), or conflux log") }
        if !settings.peers.isEmpty {
            if let problem = node.meshProblem {
                say("mesh: not running: \(problem)")
            } else {
                say("mesh: this device is \((try? DeviceIdentity.load(label: identity))?.endpointID ?? "?")")
                say("mesh: peers \(settings.peers.map(DeviceIdentity.short).joined(separator: ", "))")
            }
        }

        let stop = { (signal: Int32) -> DispatchSourceSignal in
            Darwin.signal(signal, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signal, queue: .main)
            source.setEventHandler {
                Task {
                    await node.stop()
                    exit(0)
                }
            }
            source.resume()
            return source
        }
        // Held in a static: a local that's only read with `_ =` is released
        // early in optimized builds, and a released source never fires.
        signalSources = [stop(SIGINT), stop(SIGTERM)]

        // Report state changes until stopped.
        var last = ""
        while true {
            let snapshot = await node.scheduler.snapshot()
            let line = snapshot.hosts.map { host in
                "\(host.id): \(host.state.label)\(host.state.detail.map { " (\($0))" } ?? "") "
                    + "\(host.active)/\(host.capacity) busy"
            }.joined(separator: "; ") + "; \(snapshot.completed) completed, \(snapshot.failed) failed"
            let paths = node.peers.map { "\(DeviceIdentity.short($0.endpointID)) \($0.path.label)" }
            let changed = snapshot.hosts.map { "\($0.state)/\($0.capacity)" }.joined()
                + node.peers.map { "\($0.path == .none)" }.joined()
            if changed != last {
                say(line + (paths.isEmpty ? "" : "; " + paths.joined(separator: ", ")))
                last = changed
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    nonisolated(unsafe) static var signalSources: [DispatchSourceSignal] = []
    static let awake = IdleSleepHold(reason: "conflux serve is serving models")

    static func say(_ text: String) {
        print(text)
        fflush(stdout)
    }
}
