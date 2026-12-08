import ConfluxCore
import ConfluxUI
import SwiftUI

/// The paid endpoints this Mac's gateway may send requests to, under the
/// Gateway tab, each with its models and how they stand
/// (docs/design.md, *Paid endpoints*).
struct EndpointsSection: View {
    @EnvironmentObject var model: AppModel
    @State private var editing: Draft?

    /// An endpoint being edited, and whether it's new.
    struct Draft: Identifiable {
        var endpoint: Endpoint
        var isNew: Bool
        var id: UUID { endpoint.id }
    }

    var body: some View {
        Section {
            ForEach(model.settings.endpoints) { endpoint in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(endpoint.name).font(.body.monospaced())
                            Text("\(endpoint.preset.title), \(endpoint.requestsPerMinute) a minute, "
                                 + "\(endpoint.requestsPerDay) a day, "
                                 + (endpoint.shared ? "shared with your devices" : "this Mac only"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit") { editing = Draft(endpoint: endpoint, isNew: false) }
                    }
                    // The endpoint's day, which each of its models' hosts shares.
                    if let spend = endpoint.models.lazy.compactMap({ model.endpointHost(endpoint, $0)?.spend }).first {
                        Text(Counts.describe(spend)).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    ForEach(endpoint.models) { enabled in
                        let host = model.endpointHost(endpoint, enabled)
                        let despite = model.servedDespite(endpoint, enabled)
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(endpoint.name)/\(enabled.upstreamID)").font(.caption.monospaced())
                                .textSelection(.enabled)
                            Spacer()
                            Text(despite.map { "Served anyway, though \($0)" } ?? state(of: host))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                .textSelection(.enabled)
                        }
                        if model.running, despite != nil || Self.checkFailed(host) != nil {
                            HStack {
                                Spacer()
                                Button("Check Again") { model.checkAgain(endpoint, enabled) }
                                    .help("Checks the model again, with a few paid requests.")
                                if Self.checkFailed(host) == .misread {
                                    Button("Serve Anyway") { model.serveAnyway(endpoint, enabled) }
                                        .help("""
                                            Serves the model though it failed the check. Changing its settings or \
                                            key checks it again.
                                            """)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                    if endpoint.models.isEmpty {
                        Text("No models enabled.").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            Menu("Add Endpoint") {
                ForEach(Endpoint.Preset.allCases) { preset in
                    Button(preset.title) { editing = Draft(endpoint: Self.new(preset), isNew: true) }
                }
            }
            .fixedSize()
        } header: {
            Text("Paid endpoints")
        } footer: {
            Text("""
                Every request to a paid endpoint leaves this Mac and costs money. A paid model answers as a \
                backstop unless you set it otherwise: only when the models on your devices can't take a \
                request in time. Its exact ID, such as bedrock/model-id, always reaches it. Keys stay in \
                this Mac's keychain.
                """)
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(item: $editing) { draft in
            EndpointEditor(endpoint: draft.endpoint, isNew: draft.isNew, existing: model.settings.endpoints,
                           hasKey: !draft.isNew && EndpointKeys.hasKey(for: draft.endpoint.id),
                           save: { endpoint, key in model.save(endpoint, key: key) },
                           remove: { model.remove(draft.endpoint) })
        }
    }

    func state(of host: HostSnapshot?) -> String {
        guard model.running else { return "Not running" }
        guard let host else { return "Not served" }
        return host.state.detail.map { "\(host.state.label): \($0)" } ?? host.state.label
    }

    /// How a paid model's self-check failed: the model misread, which its
    /// owner may overrule, or the endpoint refused it or didn't answer.
    enum CheckFailure { case misread, other }

    static func checkFailed(_ host: HostSnapshot?) -> CheckFailure? {
        guard case .failed(let why) = host?.state else { return nil }
        if why.hasPrefix("self-check failed") { return SelfCheck.isMisread(why) ? .misread : .other }
        if why.hasPrefix("can't check the model") { return .other }
        return nil
    }

    static func new(_ preset: Endpoint.Preset) -> Endpoint {
        // The owner sets the limits: zero until they do, which can't be saved.
        switch preset {
        case .bedrockMantle: .bedrock(region: "us-east-1", requestsPerMinute: 0, requestsPerDay: 0)
        case .openRouter: .openRouter(requestsPerMinute: 0, requestsPerDay: 0)
        case .custom: .custom(url: "http://127.0.0.1:4000/v1/chat/completions", usesKey: false,
                              requestsPerMinute: 0, requestsPerDay: 0)
        }
    }
}

/// Adds or changes one endpoint: where it is, its key, its limits, and the
/// models its owner enables.
struct EndpointEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var endpoint: Endpoint
    let isNew: Bool
    let existing: [Endpoint]
    let hasKey: Bool
    let save: (Endpoint, String?) -> String?
    let remove: () -> Void

    @State private var key = ""
    @State private var region = ""
    @State private var tier = Endpoint.ServiceTier.default
    @State private var providers = ""
    @State private var fieldsText = ""
    @State private var problem: String?
    @State private var removing = false

    init(endpoint: Endpoint, isNew: Bool, existing: [Endpoint], hasKey: Bool,
         save: @escaping (Endpoint, String?) -> String?, remove: @escaping () -> Void) {
        _endpoint = State(initialValue: endpoint)
        self.isNew = isNew
        self.existing = existing
        self.hasKey = hasKey
        self.save = save
        self.remove = remove
        _region = State(initialValue: endpoint.bedrockRegion ?? "us-east-1")
        if case .string(let value) = endpoint.fields["service_tier"], let tier = Endpoint.ServiceTier(rawValue: value) {
            _tier = State(initialValue: tier)
        }
        if case .object(let provider) = endpoint.fields["provider"], case .array(let order) = provider["order"] {
            _providers = State(initialValue: order.compactMap { if case .string(let s) = $0 { s } else { nil } }
                .joined(separator: ", "))
        }
        _fieldsText = State(initialValue: JSONValue.json(endpoint.fields))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(isNew ? "New \(endpoint.preset.title) endpoint" : endpoint.preset.title) {
                    TextField("Name", text: $endpoint.name)
                    Text("Its models' IDs start with this: \(endpoint.name)/<model ID>.")
                        .font(.caption).foregroundStyle(.secondary)
                    location
                    keyField
                }
                Section("Limits") {
                    LabeledContent("Requests a minute") {
                        TextField("Requests a minute", value: $endpoint.requestsPerMinute, format: .number, prompt: Text("Required"))
                            .labelsHidden()
                            .frame(width: 90).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Requests a day") {
                        TextField("Requests a day", value: $endpoint.requestsPerDay, format: .number, prompt: Text("Required"))
                            .labelsHidden()
                            .frame(width: 90).multilineTextAlignment(.trailing)
                    }
                    Toggle("Set slots myself", isOn: Binding(get: { endpoint.slots != nil },
                                                           set: { endpoint.slots = $0 ? 2 : nil }))
                    if let slots = endpoint.slots {
                        Stepper("\(slots) at once, for each model", value: Binding(get: { slots },
                                                                                  set: { endpoint.slots = $0 }),
                                in: 1...64)
                    }
                    Text("""
                        Both limits are required: every request costs money. When the minute's or the day's \
                        requests are used, the gateway waits, sends the request elsewhere, or answers 429 with \
                        Retry-After. The day starts at midnight. A request for several choices counts as \
                        that many.
                        """)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Sharing") {
                    Toggle("Share with my devices", isOn: $endpoint.shared)
                    Text("""
                        Your other devices' gateways can send its models requests, as they do your own models. \
                        This Mac forwards them, so the key stays here, and counts them in the limits above with \
                        its own. Another Mac that adds the same account and shares it has limits of its own, so \
                        together they can spend twice as much.
                        """)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Fields added to every request") {
                    TextEditor(text: $fieldsText).font(.caption.monospaced()).frame(minHeight: 60)
                    Text("A JSON object. These replace a request's own; model becomes the model's ID upstream.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Models") {
                    ForEach($endpoint.models) { $enabled in
                        EndpointModelRows(model: $enabled) { endpoint.models.removeAll { $0.id == enabled.id } }
                    }
                    Button("Add Model") {
                        var number = endpoint.models.count + 1
                        while endpoint.models.contains(where: { $0.upstreamID == "model-\(number)" }) { number += 1 }
                        endpoint.models.append(EndpointModel(upstreamID: "model-\(number)"))
                    }
                    Text("""
                        Enable each model you want reached, with its ID upstream, and say what it reads. A new or \
                        changed model is checked once, with a few paid requests, and isn't served if it fails \
                        unless you serve it anyway.
                        """)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            if let shown = problem ?? currentProblem {
                Text(shown).font(.caption).foregroundStyle(.red).padding(.horizontal)
            }
            HStack {
                if !isNew {
                    Button("Remove", role: .destructive) { removing = true }
                        .confirmationDialog("Remove \(endpoint.name) and its key?", isPresented: $removing) {
                            Button("Remove", role: .destructive) { remove(); dismiss() }
                        }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(currentProblem != nil)
            }
            .padding()
        }
        .frame(minWidth: 520, minHeight: 600)
        .onChange(of: region) { applyPreset() }
        .onChange(of: tier) { applyPreset() }
        .onChange(of: providers) { applyPreset() }
    }

    @ViewBuilder var location: some View {
        switch endpoint.preset {
        case .bedrockMantle:
            TextField("Region", text: $region)
            Picker("Service tier", selection: $tier) {
                ForEach(Endpoint.ServiceTier.allCases) { Text($0.rawValue).tag($0) }
            }
            Text("Flex costs half the default tier, priority more. A model without the tier refuses the request.")
                .font(.caption).foregroundStyle(.secondary)
        case .openRouter:
            TextField("Providers", text: $providers, prompt: Text("Any; or names, in order, to pin them"))
            Text("Requests go only to providers that support every parameter they send.")
                .font(.caption).foregroundStyle(.secondary)
        case .custom:
            TextField("URL", text: $endpoint.url)
            Toggle("Send a key", isOn: $endpoint.usesKey)
        }
        // A preset fills in the URL; a custom one is typed just above.
        if endpoint.preset != .custom {
            LabeledContent("URL") { Text(endpoint.url).font(.caption.monospaced()).textSelection(.enabled) }
        }
    }

    @ViewBuilder var keyField: some View {
        if endpoint.usesKey {
            SecureField("Key", text: $key, prompt: Text(hasKey ? "Kept in the keychain; type to replace it" : "Paste the key"))
            if endpoint.preset == .bedrockMantle {
                Text("A long-term Bedrock API key: short-term ones expire within hours.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Writes the preset's fields from its controls, keeping any others.
    func applyPreset() {
        var fields = (try? JSONValue.fields(fromJSON: fieldsText)) ?? endpoint.fields
        switch endpoint.preset {
        case .bedrockMantle:
            endpoint.url = Endpoint.bedrockURL(region: region.trimmingCharacters(in: .whitespaces))
            fields["service_tier"] = .string(tier.rawValue)
        case .openRouter:
            let order = providers.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            fields["provider"] = Endpoint.openRouterProvider(order: order)
        case .custom:
            return
        }
        endpoint.fields = fields
        fieldsText = JSONValue.json(fields)
    }

    var currentProblem: String? {
        if (try? JSONValue.fields(fromJSON: fieldsText)) == nil { return "The fields aren't a JSON object." }
        let others = existing.filter { $0.id != endpoint.id }
        if others.contains(where: { $0.name == endpoint.name }) { return "Another endpoint is named \(endpoint.name)." }
        if endpoint.usesKey, !hasKey, key.trimmingCharacters(in: .whitespaces).isEmpty { return "Paste the key." }
        if endpoint.models.isEmpty { return "Enable at least one model." }
        if let problem = endpoint.problem {
            return problem.hasPrefix("\(endpoint.name): ") ? String(problem.dropFirst(endpoint.name.count + 2)) : problem
        }
        return nil
    }

    func commit() {
        guard let fields = try? JSONValue.fields(fromJSON: fieldsText) else { return }
        endpoint.fields = fields
        endpoint.name = endpoint.name.trimmingCharacters(in: .whitespaces)
        endpoint.url = endpoint.url.trimmingCharacters(in: .whitespaces)
        if let problem = save(endpoint, endpoint.usesKey ? key : nil) {
            self.problem = problem
        } else {
            dismiss()
        }
    }
}

/// One enabled model's settings: its ID upstream, what it reads, its tags,
/// and when it answers: as a backstop unless its owner says otherwise.
struct EndpointModelRows: View {
    @Binding var model: EndpointModel
    let remove: () -> Void
    @State private var tagsText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Model ID upstream", text: $model.upstreamID).font(.body.monospaced())
                Button { remove() } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("Stop serving this model")
            }
            Toggle("Reads images", isOn: Binding(get: { model.capabilities.contains(.vision) },
                                                set: { model.capabilities = $0 ? [.text, .vision] : [.text] }))
            if model.capabilities.contains(.vision) {
                LabeledContent("Largest image side") {
                    TextField("Largest image side", value: $model.maxImageDimension, format: .number,
                              prompt: Text("1024"))
                        .labelsHidden()
                        .frame(width: 90).multilineTextAlignment(.trailing)
                }
            }
            LabeledContent("Context, in tokens") {
                TextField("Context, in tokens", value: $model.contextTokens, format: .number, prompt: Text("Unknown"))
                    .labelsHidden()
                    .frame(width: 90).multilineTextAlignment(.trailing)
            }
            Toggle("Declines some content", isOn: $model.contentFilter)
            TextField("Tags", text: $tagsText, prompt: Text("Comma separated, such as image-description"))
                .onAppear { tagsText = model.tags.joined(separator: ", ") }
                .onChange(of: tagsText) {
                    model.tags = ModelLabels(tags: tagsText.split(separator: ",").map(String.init)).tags
                }
            Text("Tags say what it's trusted with.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Answers", selection: $model.answers) {
                Text("As a backstop").tag(Answers.backstop)
                Text("Only requests that ask for it").tag(Answers.asked)
                Text("Any request it meets").tag(Answers.any)
            }
            Text(answersExplained)
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    /// What the Answers setting means for a paid model.
    var answersExplained: String {
        let always = "Its exact ID always reaches it, and a request for local never does."
        switch model.answers {
        case .backstop:
            return "Answers any and its tags only when no model on your devices that the request accepts can "
                + "take it: they declined it, none is serving, or a request with a deadline can't wait for "
                + "them. A request with no deadline waits for them. \(always)"
        case .asked:
            return "Answers requests that name one of its tags, alongside the models on your devices, but "
                + "never any. \(always)"
        case .any:
            return "Answers any and its tags as the models on your devices do, so it may take requests they "
                + "could have answered, each of which costs money. \(always)"
        }
    }
}
