import Foundation
import Testing
@testable import ConfluxCore

/// What a request's body needs, read before it's sent, and the models it
/// leaves out (docs/design.md, What `any` promises).
struct RequestNeedsTests {
    static func body(text: String = "hi", image: Bool = false, tools: Bool = false,
                     schema: [String: Any]? = nil) -> Data {
        var content: Any = text
        if image {
            content = [["type": "text", "text": text],
                       ["type": "image_url", "image_url": ["url": "data:image/png;base64,AAAA"]]]
        }
        var object: [String: Any] = ["messages": [["role": "user", "content": content]]]
        if tools {
            object["tools"] = [["type": "function", "function": ["name": "look", "parameters": ["type": "object"]]]]
        }
        if let schema {
            object["response_format"] = ["type": "json_schema", "json_schema": ["name": "a", "schema": schema]]
        }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    static var patternSchema: [String: Any] { [
        "type": "object",
        "properties": ["code": ["type": "string", "pattern": "^[A-Z]{3}$"]],
        "required": ["code"],
    ] }

    func submit(_ scheduler: Scheduler, _ body: Data, model: String = "any") async -> Outcome {
        await scheduler.submit(body, choice: ModelChoice(model: model, preference: nil), deadline: nil, key: nil)
    }

    // MARK: Reading the body

    @Test func readsImagesToolsAndSize() {
        let needs = RequestNeeds(Self.body(text: "hello", image: true, tools: true))
        #expect(needs.images)
        #expect(needs.tools)
        #expect(needs.size.characters == 5)
        #expect(needs.schemaKeywords.isEmpty)
        let plain = RequestNeeds(Self.body())
        #expect(!plain.images && !plain.tools)
        #expect(RequestNeeds(Data("not json".utf8)) == RequestNeeds())
    }

    @Test func readsTheSchemasKeywordsNotItsPropertyNames() {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "pattern": ["type": "string", "maxLength": 8],
                "list": ["type": "array", "items": [["type": "string"], ["type": "integer"]]],
                "pick": ["anyOf": [["type": "string", "format": "date"], ["type": "null"]]],
            ],
            "$defs": ["thing": ["type": "string", "minLength": 1]],
        ]
        let needs = RequestNeeds(Self.body(schema: schema))
        #expect(needs.schemaKeywords == ["$defs", "anyOf", "format", "maxLength", "minLength", "prefixItems",
                                         "properties", "type"])
        #expect(!needs.schemaKeywords.contains("pattern"))
        #expect(RequestNeeds(Self.body(schema: Self.patternSchema)).schemaKeywords.contains("pattern"))
        // What asks nothing, or what no host enforces, narrows nothing.
        let loose: [String: Any] = ["type": "string", "format": "email", "minLength": 0]
        #expect(RequestNeeds(Self.body(schema: loose)).schemaKeywords == ["type"])
    }

    @Test func aTextFormatHasNoSchema() throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "messages": [["role": "user", "content": "hi"]], "response_format": ["type": "text"],
        ])
        #expect(RequestNeeds(body).schemaKeywords.isEmpty)
    }

    // MARK: What a model can't take

    @Test func appleModelRefusesToolsAndListsWhatItCantEnforce() async {
        let host = AppleModelHost(id: "apple", slots: 1, maxImageDimension: 1024, selfCheck: false,
                                  recheck: .seconds(10), generator: { _ in throw CancellationError() })
        let model = await host.model
        #expect(model?.refusesTools == true)
        #expect(model?.unenforced.contains("pattern") == true)
        #expect(model?.unenforced.contains("minLength") == true)
        // Labelling keeps them.
        host.label(ModelLabels(tags: ["writing"]))
        #expect(await host.model?.refusesTools == true)
    }

    @Test func whatAModelCantTakeCrossesTheProtocolOnlyWhenSet() throws {
        let plain = ModelInfo(id: "m", capabilities: [.text], fingerprint: "f")
        let object = try JSONSerialization.jsonObject(with: HostService.encoder.encode(plain)) as? [String: Any]
        #expect(object?.keys.contains { $0.lowercased().contains("tools") || $0.contains("unenforced") } == false)

        let apple = ModelInfo(id: "afm-3-core", capabilities: [.text, .vision], fingerprint: "f",
                              refusesTools: true, unenforced: ["pattern", "format"])
        let again = try HostService.decoder.decode(ModelInfo.self, from: HostService.encoder.encode(apple))
        #expect(again == apple)
        #expect(again.unenforced == ["format", "pattern"])
    }

    @Test func aPeerFromBeforeTakesToolsAndEverySchema() throws {
        let old = Data(#"{"id":"m","capabilities":["text"],"fingerprint":"f","contentFilter":false}"#.utf8)
        let model = try HostService.decoder.decode(ModelInfo.self, from: old)
        #expect(!model.refusesTools)
        #expect(model.unenforced.isEmpty)
        let needs = RequestNeeds(Self.body(tools: true, schema: Self.patternSchema))
        #expect(needs.accepts(model))
    }

    // MARK: Narrowing before sending

    @Test func anImageNeverReachesATextOnlyModel() async {
        let text = FakeHost(id: "t", model: "text", capabilities: [.text])
        let vision = FakeHost(id: "v", model: "vision", capabilities: [.text, .vision])
        let scheduler = await Scheduler.with([text, vision])
        for _ in 0..<4 {
            let outcome = await submit(scheduler, Self.body(image: true))
            if case .completed(_, let model) = outcome { #expect(model.id == "vision") } else { Issue.record("\(outcome)") }
        }
        #expect(text.callCount == 0)
        // Text alone still reaches either.
        let plain = await submit(scheduler, Self.body(), model: "text")
        if case .completed(_, let model) = plain { #expect(model.id == "text") } else { Issue.record("\(plain)") }
    }

    @Test func toolsNeverReachAppleModel() async {
        let apple = FakeHost(id: "apple", model: "afm-3-core", contentFilter: true)
        apple.refuse(tools: true, unenforced: AppleModelSchema.unenforced)
        let file = FakeHost(id: "file", model: "gemma")
        let scheduler = await Scheduler.with([apple, file])
        for _ in 0..<4 {
            let outcome = await submit(scheduler, Self.body(tools: true))
            if case .completed(_, let model) = outcome { #expect(model.id == "gemma") } else { Issue.record("\(outcome)") }
        }
        #expect(apple.callCount == 0)
    }

    @Test func aPatternSchemaSkipsAHostThatCantEnforceIt() async {
        let unenforcing = FakeHost(id: "a", model: "in-process")
        unenforcing.refuse(unenforced: ["pattern"])
        let enforcing = FakeHost(id: "b", model: "server")
        let scheduler = await Scheduler.with([unenforcing, enforcing])
        for _ in 0..<4 {
            let outcome = await submit(scheduler, Self.body(schema: Self.patternSchema))
            if case .completed(_, let model) = outcome { #expect(model.id == "server") } else { Issue.record("\(outcome)") }
        }
        #expect(unenforcing.callCount == 0)
        // A schema without it goes to either.
        let simple: [String: Any] = ["type": "object", "properties": ["a": ["type": "string"]]]
        let outcome = await submit(scheduler, Self.body(schema: simple), model: "in-process")
        if case .completed(_, let model) = outcome { #expect(model.id == "in-process") } else { Issue.record("\(outcome)") }
    }

    @Test func aTooLongRequestSkipsASmallContextModel() async {
        let small = FakeHost(id: "s", model: "small")
        small.label(contextTokens: 4096)
        let large = FakeHost(id: "l", model: "large")
        large.label(contextTokens: 32768)
        let scheduler = await Scheduler.with([small, large])
        // About 6,000 tokens, half again as many as the small one holds.
        let long = String(repeating: "word ", count: 4800)
        for _ in 0..<4 {
            let outcome = await submit(scheduler, Self.body(text: long))
            if case .completed(_, let model) = outcome { #expect(model.id == "large") } else { Issue.record("\(outcome)") }
        }
        #expect(small.callCount == 0)
    }

    @Test func aRequestCloseToTheContextStillGoes() async {
        let small = FakeHost(id: "s", model: "small")
        small.label(contextTokens: 4096)
        let scheduler = await Scheduler.with([small])
        // About 4,500 tokens: rough counting could be wrong, so the host
        // decides.
        let close = String(repeating: "word ", count: 3600)
        let outcome = await submit(scheduler, Self.body(text: close))
        if case .completed = outcome {} else { Issue.record("\(outcome)") }
        #expect(small.callCount == 1)
    }

    @Test func anOldPeerThatListsNothingIsStillUsed() async throws {
        let old = Data(#"{"id":"old","capabilities":["text","vision"],"fingerprint":"f","contentFilter":false}"#.utf8)
        let model = try HostService.decoder.decode(ModelInfo.self, from: old)
        let peer = FakeHost(id: "peer", model: model.id)
        let scheduler = await Scheduler.with([peer])
        let outcome = await submit(scheduler, Self.body(image: true, tools: true, schema: Self.patternSchema))
        if case .completed(_, let ran) = outcome { #expect(ran.id == "old") } else { Issue.record("\(outcome)") }
    }

    @Test func declinesStillGoElsewhere() async {
        // What the gateway can't see, such as a schema that refers to
        // itself, is still declined by the host and sent on.
        let declining = FakeHost(id: "a", model: "a", behavior: { _ in
            HostReply(status: 400, body: ChatCompletionResult.error("no", code: "unsupported_by_model"),
                      retryElsewhere: true)
        })
        let scheduler = await Scheduler.with([declining])
        let other = FakeHost(id: "b", model: "b")
        await scheduler.add(other)
        var reached: Set<String> = []
        for _ in 0..<4 {
            let outcome = await submit(scheduler, Self.body())
            if case .completed(_, let model) = outcome { reached.insert(model.id) }
        }
        #expect(reached == ["b"])
    }

    // MARK: Nothing fits

    @Test func nothingServedFitsAnswersAtOnce() async {
        let slow = FakeHost(id: "t", model: "text", capabilities: [.text], behavior: FakeHost.reply(after: 30))
        slow.refuse(tools: true)
        let scheduler = await Scheduler.with([slow])
        let started = Date()
        let outcome = await submit(scheduler, Self.body(image: true))
        #expect(Date().timeIntervalSince(started) < 1)
        guard case .unsupported(let message) = outcome else { Issue.record("\(outcome)"); return }
        #expect(message.contains("reads images"))
        #expect(!message.contains("tools"))
        #expect(slow.callCount == 0)

        // An exact ID is narrowed too.
        let exact = await submit(scheduler, Self.body(tools: true), model: "text")
        guard case .unsupported(let tools) = exact else { Issue.record("\(exact)"); return }
        #expect(tools.contains("takes tools"))
        #expect(slow.callCount == 0)
    }

    @Test func eachNeedMetSomewhereButNotTogether() async {
        let text = FakeHost(id: "t", model: "text", capabilities: [.text])
        let apple = FakeHost(id: "apple", model: "afm-3-core")
        apple.refuse(tools: true)
        let scheduler = await Scheduler.with([text, apple])
        let outcome = await submit(scheduler, Self.body(image: true, tools: true))
        guard case .unsupported(let message) = outcome else { Issue.record("\(outcome)"); return }
        #expect(message == "no one model served for this request reads images and takes tools")
    }

    @Test func aModelNobodyServesIsStillUnknown() async {
        let scheduler = await Scheduler.with([FakeHost(id: "t", model: "text", capabilities: [.text])])
        let outcome = await submit(scheduler, Self.body(image: true), model: "missing")
        if case .unknownModel = outcome {} else { Issue.record("\(outcome)") }
    }

    @Test func theGatewayAnswers400UnsupportedByModel() async throws {
        let text = FakeHost(id: "t", model: "text", capabilities: [.text])
        let gateway = Gateway(scheduler: await Scheduler.with([text]), token: nil)
        let response = await gateway.handle(HTTPRequest(method: "POST", path: "/v1/chat/completions", headers: [],
                                                        body: Self.body(image: true)))
        #expect(response.status == 400)
        let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        #expect(error?["code"] as? String == "unsupported_by_model")
        #expect((error?["message"] as? String)?.contains("reads images") == true)
        #expect(text.callCount == 0)
    }
}
