import XCTest
@testable import cduyzhTranslatorCore

final class LocalAgentTransportTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = LocalMagpieGateway.directSessionConfiguration()
        configuration.protocolClasses = [LocalAgentStubProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        LocalAgentStubProtocol.handler = nil
        super.tearDown()
    }

    private func configuration(transport: LocalAgentTransport = .magpie, effort: String = "low") -> LocalCodexCLIConfiguration {
        LocalCodexCLIConfiguration(
            cliPath: "/not/an/installed/codex",
            workingDirectory: "/not/a/workspace",
            model: "group/current-model",
            reasoningEffort: effort,
            timeoutSeconds: 30,
            autoDetect: false,
            transport: transport,
            gatewayEndpoint: "http://127.0.0.1:3425"
        )
    }

    private func engine(configuration: LocalCodexCLIConfiguration) -> LocalCodexCLITranslatorEngine {
        LocalCodexCLITranslatorEngine(
            configuration: { configuration },
            contextProvider: { _ in XCTFail("Request snapshot must be used"); return TranslationPromptContext() },
            processRunner: { _, _, _, _, _ in XCTFail("Direct transport must never launch CLI"); return "" },
            gatewayFactory: { [session = session!] endpoint in try LocalMagpieGateway(endpoint: endpoint, session: session) }
        )
    }

    func testDirectTransportUsesPromptSnapshotWithoutCLIOrWorkspace() async throws {
        var generationCalls = 0
        LocalAgentStubProtocol.handler = { request in
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            generationCalls += 1
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as! [String: Any]
            XCTAssertEqual(body["model"] as? String, "group/current-model")
            XCTAssertEqual(body["reasoning_effort"] as? String, "ultra")
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            XCTAssertTrue(messages[0]["content"]!.contains("Preserve product names."))
            XCTAssertTrue(messages[0]["content"]!.contains("User term memory"))
            XCTAssertTrue(messages[0]["content"]!.contains("Domain knowledge"))
            XCTAssertTrue(messages[0]["content"]!.contains("Earlier translation context"))
            XCTAssertEqual(messages[1]["content"], "Hello world.")
            XCTAssertNil(body["tools"])
            return (200, Self.translation)
        }
        let snapshot = configuration(effort: "ultra")
        var request = TranslationRequest(text: " Hello world. ", sourceLang: "en", targetLang: "zh-CN", engine: .localAgent)
        request.localAgentConfiguration = snapshot
        request.promptContext = TranslationPromptContext(
            instructions: "Preserve product names.", personalMemory: "User term memory",
            domainKnowledge: "Domain knowledge", historyContext: "Earlier translation context"
        )
        let result = try await engine(configuration: configuration(transport: .cli)).translate(request: request)
        XCTAssertEqual(result.targetText, "你好，世界。")
        XCTAssertEqual(result.engineUsed, "Magpie 网关直连 (group/current-model)")
        XCTAssertEqual(result.promptTokens, 100)
        XCTAssertEqual(result.completionTokens, 5)
        XCTAssertEqual(result.totalTokens, 105)
        XCTAssertNil(result.reasoningContent)
        XCTAssertEqual(generationCalls, 1)
    }

    func testGenerationFailureDoesNotFallBackToCLI() async throws {
        var generationCalls = 0
        LocalAgentStubProtocol.handler = { request in
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            generationCalls += 1
            return (503, Data())
        }
        var request = TranslationRequest(text: "Hello world.", engine: .localAgent)
        request.promptContext = TranslationPromptContext()
        do {
            _ = try await engine(configuration: configuration()).translate(request: request)
            XCTFail("An upstream failure must propagate")
        } catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .httpStatus(503)) }
        XCTAssertEqual(generationCalls, 1)
    }

    func testDirectCatalogDoesNotNeedInstalledCLI() async throws {
        LocalAgentStubProtocol.handler = { request in
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            XCTAssertEqual(request.url?.path, "/v1/models")
            return (200, Data(#"{"data":[{"id":"group/current-model","reasoning_levels":["low","max","ultra"]}]}"#.utf8))
        }
        let models = try await engine(configuration: configuration()).fetchAvailableModels()
        XCTAssertEqual(models.map(\.modelID), ["group/current-model"])
        XCTAssertEqual(models[0].reasoningEfforts, ["low", "max", "ultra"])
    }

    func testTransportAndEndpointSeparateCachedResults() {
        let direct = configuration()
        XCTAssertNotEqual(direct.cacheIdentity, configuration(transport: .cli).cacheIdentity)
        var moved = direct
        moved.gatewayEndpoint = "http://127.0.0.1:9999"
        XCTAssertNotEqual(direct.cacheIdentity, moved.cacheIdentity)
        let reasoning = configuration(effort: "ultra")
        XCTAssertNotEqual(direct.cacheIdentity, reasoning.cacheIdentity)
    }

    func testLiveMagpieTranslationWhenExplicitlyEnabled() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["ITRANS_TEST_MAGPIE_MODEL"], !model.isEmpty else {
            throw XCTSkip("Set ITRANS_TEST_MAGPIE_MODEL to opt in to one real gateway translation.")
        }
        let input = environment["ITRANS_TEST_MAGPIE_INPUT"] ?? "Hello world."
        let effort = environment["ITRANS_TEST_MAGPIE_EFFORT"] ?? "low"
        let configuration = LocalCodexCLIConfiguration(
            cliPath: "/not/an/installed/codex", workingDirectory: "", model: model,
            reasoningEffort: effort, timeoutSeconds: 120, autoDetect: false, transport: .magpie
        )
        let request = TranslationRequest(text: input, sourceLang: "en", targetLang: "zh-CN", engine: .localAgent)
        let result = try await LocalCodexCLITranslatorEngine(configuration: { configuration }).translate(request: request)
        XCTAssertFalse(result.targetText.isEmpty)
        XCTAssertTrue(result.engineUsed.hasPrefix("Magpie 网关直连"))
        let summary: [String: Any] = [
            "model": model, "effort": effort, "input": input, "translation": result.targetText,
            "latency_ms": result.latencyMs, "prompt_tokens": result.promptTokens,
            "completion_tokens": result.completionTokens, "reasoning_tokens": result.reasoningTokens
        ]
        print("ITRANS_MAGPIE_BENCHMARK " + String(data: try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]), encoding: .utf8)!)
    }

    private static let hello = Data(#"{"name":"magpie"}"#.utf8)
    private static let translation = Data(#"{"choices":[{"message":{"content":"你好，世界。"},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":5,"total_tokens":105}}"#.utf8)
}

private final class LocalAgentStubProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            var captured = request
            if captured.httpBody == nil, let stream = captured.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var body = Data()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    body.append(contentsOf: buffer.prefix(count))
                }
                captured.httpBody = body
            }
            let (status, data) = try Self.handler!(captured)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
