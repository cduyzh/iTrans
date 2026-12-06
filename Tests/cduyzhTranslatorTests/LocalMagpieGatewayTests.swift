import XCTest
import Network
@testable import cduyzhTranslatorCore

final class LocalMagpieGatewayTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = LocalMagpieGateway.directSessionConfiguration()
        configuration.protocolClasses = [MagpieStubProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        MagpieStubProtocol.handler = nil
        MagpieStubProtocol.onStart = nil
        MagpieStubProtocol.onStop = nil
        super.tearDown()
    }

    private func gateway() throws -> LocalMagpieGateway {
        try LocalMagpieGateway(endpoint: "http://127.0.0.1:3425", session: session)
    }

    func testEndpointAcceptsOnlyExplicitLoopbackWithNoCredentialsOrExtraURLParts() throws {
        for endpoint in ["http://127.0.0.1:3425", " https://localhost:8443/v1/ ", "http://[::1]:3425/"] {
            XCTAssertNoThrow(try LocalMagpieGateway(endpoint: endpoint, session: session), endpoint)
        }
        for endpoint in ["https://example.com", "http://192.168.1.2:3425", "http://127.0.0.2:3425", "http://localhost.example.com", "file:///tmp/gateway", "http://name:password@localhost:3425", "http://localhost/?key=secret", "http://localhost/#fragment", "http://localhost/admin", "http://localhost:0", "http://localhost:65536"] {
            XCTAssertThrowsError(try LocalMagpieGateway(endpoint: endpoint, session: session), endpoint) {
                XCTAssertEqual($0 as? LocalMagpieGatewayError, .invalidEndpoint)
            }
        }
        XCTAssertEqual(try LocalMagpieGateway(endpoint: "http://localhost:3425/v1/", session: session).endpoint.absoluteString, "http://localhost:3425")
    }

    func testOwnSessionDisablesOnlyProxyAndPersistentStorage() throws {
        let configuration = LocalMagpieGateway.directSessionConfiguration()
        let proxies = try XCTUnwrap(configuration.connectionProxyDictionary)
        XCTAssertEqual(proxies["HTTPEnable"] as? Int, 0)
        XCTAssertEqual(proxies["HTTPSEnable"] as? Int, 0)
        XCTAssertEqual(proxies["SOCKSEnable"] as? Int, 0)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
    }

    func testPortDiscoveryOnlyReadsPortAndRejectsBooleanOrInvalidPorts() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("itrans-magpie-discovery-\(UUID().uuidString)")
        let directory = home.appendingPathComponent("magpie")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = directory.appendingPathComponent("settings.json")
        for (port, expected) in [("8765", "http://127.0.0.1:8765"), ("true", LocalMagpieGateway.defaultEndpoint), ("-2", LocalMagpieGateway.defaultEndpoint), ("65536", LocalMagpieGateway.defaultEndpoint), ("8765.5", LocalMagpieGateway.defaultEndpoint)] {
            let bytes = Data("{\"port\":\(port),\"unrelated\":\"preserve\"}".utf8)
            try bytes.write(to: settings)
            XCTAssertEqual(LocalMagpieGateway.discoveredEndpoint(environment: ["XDG_CONFIG_HOME": home.path]), expected)
            XCTAssertEqual(try Data(contentsOf: settings), bytes)
        }
    }

    func testModelsValidateServiceAndKeepFullIDsAndDynamicEfforts() async throws {
        var paths: [String] = []
        MagpieStubProtocol.handler = { request in
            paths.append(request.url!.path)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer magpie-itrans")
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            return (200, Data(#"{"data":[{"id":"provider/model","display_name":"Current model","supported_reasoning_levels":[{"effort":"none"},{"effort":"max"},{"effort":"ultra"},{"effort":"max"},{"effort":"bad value"}]},{"id":"provider/model"},{"id":"group/my-group","reasoning_levels":["low","high"]},{"id":"hidden","hidden":true}]}"#.utf8))
        }
        let models = try await gateway().loadModels()
        XCTAssertEqual(paths, ["/api/hello", "/v1/models"])
        XCTAssertEqual(models.map(\.modelID), ["provider/model", "group/my-group"])
        XCTAssertEqual(models[0].reasoningEfforts, ["none", "max", "ultra"])
        XCTAssertEqual(models[0].defaultReasoningEffort, "")
        XCTAssertEqual(models[1].reasoningEfforts, ["low", "high"])
    }

    func testWrongServiceNeverReceivesSourceText() async throws {
        var paths: [String] = []
        MagpieStubProtocol.handler = { request in
            paths.append(request.url!.path)
            return (200, Data(#"{"name":"unrelated-service"}"#.utf8))
        }
        do {
            _ = try await gateway().translate(model: "provider/model", reasoningEffort: "default", systemPrompt: "Translate", sourceText: "private source text", timeout: 30)
            XCTFail("A different local service must never receive the source text")
        } catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .notMagpie) }
        XCTAssertEqual(paths, ["/api/hello"])
    }

    func testTranslationSendsOneMinimalRequestAndKeepsNoneEffortWithoutTools() async throws {
        var paths: [String] = []
        MagpieStubProtocol.handler = { request in
            paths.append(request.url!.path)
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as! [String: Any]
            XCTAssertEqual(body["model"] as? String, "deepseek/deepseek-flash")
            XCTAssertEqual(body["reasoning_effort"] as? String, "none")
            XCTAssertEqual(body["stream"] as? Bool, false)
            XCTAssertNil(body["tools"])
            XCTAssertNil(body["thinking"])
            XCTAssertNil(body["temperature"])
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            XCTAssertEqual(messages, [["role": "system", "content": "Translate"], ["role": "user", "content": "Hello"]])
            return (200, Self.translation())
        }
        let result = try await gateway().translate(model: "deepseek/deepseek-flash", reasoningEffort: "none", systemPrompt: "Translate", sourceText: "Hello", timeout: 30)
        XCTAssertEqual(paths, ["/api/hello", "/v1/chat/completions"])
        XCTAssertEqual(result.content, "你好")
        XCTAssertEqual(result.promptTokens, 5)
        XCTAssertEqual(result.completionTokens, 7)
        XCTAssertEqual(result.reasoningTokens, 4)
        XCTAssertEqual(result.totalTokens, 12)
    }

    func testDefaultEffortIsOmittedAndContentPartsAreRead() async throws {
        MagpieStubProtocol.handler = { request in
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as! [String: Any]
            XCTAssertNil(body["reasoning_effort"])
            return (200, Data(#"{"choices":[{"message":{"content":[{"type":"text","text":"你"},{"type":"reasoning","text":"hidden"},{"type":"text","text":"好"}]},"finish_reason":"stop"}]}"#.utf8))
        }
        let result = try await gateway().translate(model: "model", reasoningEffort: "default", systemPrompt: "Translate", sourceText: "Hello", timeout: 30)
        XCTAssertEqual(result.content, "你好")
    }

    func testMissingModelOrUnsafeEffortNeverConnects() async throws {
        MagpieStubProtocol.handler = { _ in XCTFail("Invalid config must fail before network"); return (500, Data()) }
        do {
            _ = try await gateway().translate(model: " ", reasoningEffort: "default", systemPrompt: "Translate", sourceText: "Hello", timeout: 30)
            XCTFail("Model must be explicit")
        } catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .modelRequired) }
        do {
            _ = try await gateway().translate(model: "model", reasoningEffort: "bad\nvalue", systemPrompt: "Translate", sourceText: "Hello", timeout: 30)
            XCTFail("Effort token must be safe")
        } catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .invalidReasoningEffort) }
    }

    func testErrorsDoNotRetryOrExposeResponseBodies() async throws {
        var postCalls = 0
        MagpieStubProtocol.handler = { request in
            if request.url?.path == "/api/hello" { return (200, Self.hello) }
            postCalls += 1
            return (429, Data("echoed-private-secret".utf8))
        }
        do {
            _ = try await gateway().translate(model: "model", reasoningEffort: "low", systemPrompt: "Translate", sourceText: "Hello", timeout: 30)
            XCTFail("An upstream failure must fail")
        } catch {
            XCTAssertEqual(error as? LocalMagpieGatewayError, .httpStatus(429))
            XCTAssertFalse(error.localizedDescription.contains("echoed-private"))
        }
        XCTAssertEqual(postCalls, 1)
    }

    func testTruncatedOrReasoningOnlyResponseIsRejected() async throws {
        for (content, finish, expected) in [("partial", "length", LocalMagpieGatewayError.truncatedResponse), ("", "stop", .invalidResponse)] {
            MagpieStubProtocol.handler = { request in
                request.url?.path == "/api/hello" ? (200, Self.hello) : (200, Self.translation(content: content, finish: finish))
            }
            do {
                _ = try await gateway().translate(model: "model", reasoningEffort: "low", systemPrompt: "Translate", sourceText: "Hello", timeout: 30)
                XCTFail("Invalid output must not be returned")
            } catch { XCTAssertEqual(error as? LocalMagpieGatewayError, expected) }
        }
    }

    func testRedirectStatusIsRejectedAndNotRetried() async throws {
        var requests = 0
        MagpieStubProtocol.handler = { _ in requests += 1; return (302, Data()) }
        do { try await gateway().validateService(); XCTFail("A redirect cannot validate Magpie") }
        catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .httpStatus(302)) }
        XCTAssertEqual(requests, 1)
    }

    func testRealHTTPRedirectCannotSendRequestsToAnotherPath() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "loopback listener ready")
        let queue = DispatchQueue(label: "itrans-magpie-redirect-test")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let body = #"{"name":"magpie"}"#
                let response = request.contains("GET /api/hello ")
                    ? "HTTP/1.1 302 Found\r\nLocation: /escaped\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    : "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 2)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let client = try LocalMagpieGateway(endpoint: "http://127.0.0.1:\(port)")
        do { try await client.validateService(); XCTFail("URLSession must not follow the redirect") }
        catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .httpStatus(302)) }
    }

    func testUnavailableGatewayIsTypedAndNeverRetried() async throws {
        var requests = 0
        MagpieStubProtocol.handler = { _ in requests += 1; throw URLError(.cannotConnectToHost) }
        do { try await gateway().validateService(); XCTFail("An offline gateway must fail") }
        catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .unavailable) }
        XCTAssertEqual(requests, 1)
    }

    func testOversizedResponseIsRejectedBeforeDecoding() async throws {
        MagpieStubProtocol.handler = { _ in (200, Data(repeating: 32, count: LocalMagpieGateway.maximumResponseBytes + 1)) }
        do { try await gateway().validateService(); XCTFail("The response must be bounded") }
        catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .responseTooLarge) }
    }

    func testCancellationStopsTheInFlightRequest() async throws {
        let started = expectation(description: "started")
        let stopped = expectation(description: "stopped")
        MagpieStubProtocol.onStart = { _ in started.fulfill() }
        MagpieStubProtocol.onStop = { stopped.fulfill() }
        let client = try gateway()
        let pending = Task { try await client.validateService() }
        await fulfillment(of: [started], timeout: 2)
        pending.cancel()
        do { try await pending.value; XCTFail("Cancellation must stop the request") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        await fulfillment(of: [stopped], timeout: 2)
    }

    func testServiceDeadlineStopsResponseKeptAliveBySlowChunks() async throws {
        let bodyStarted = expectation(description: "hello body started")
        let disconnected = expectation(description: "hello peer disconnected")
        let server = try SlowMagpieHTTPServer(slowPath: "/api/hello", onBody: { bodyStarted.fulfill() }, onDisconnect: { disconnected.fulfill() })
        try await server.start(in: self)
        defer { server.stop() }
        let client = try LocalMagpieGateway(endpoint: server.endpoint)
        let start = ContinuousClock.now
        do { try await client.validateService(timeout: 0.25); XCTFail("Slow bytes must not extend the deadline") }
        catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .timeout) }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        await fulfillment(of: [bodyStarted, disconnected], timeout: 1)
        XCTAssertGreaterThanOrEqual(server.bodyChunkCount, 3)
    }

    func testModelCatalogDeadlineStopsIncompleteSlowResponse() async throws {
        let bodyStarted = expectation(description: "models body started")
        let disconnected = expectation(description: "models peer disconnected")
        let server = try SlowMagpieHTTPServer(slowPath: "/v1/models", onBody: { bodyStarted.fulfill() }, onDisconnect: { disconnected.fulfill() })
        try await server.start(in: self)
        defer { server.stop() }
        let client = try LocalMagpieGateway(endpoint: server.endpoint)
        do { _ = try await client.loadModels(timeout: 0.25); XCTFail("An incomplete catalog must respect its deadline") }
        catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .timeout) }
        await fulfillment(of: [bodyStarted, disconnected], timeout: 1)
    }

    func testTranslationDeadlineIncludesHelloAndEntirePOSTBody() async throws {
        let bodyStarted = expectation(description: "post body started")
        let disconnected = expectation(description: "post peer disconnected")
        // Each request fits within 0.35 s on its own; their combined duration does not.
        let server = try SlowMagpieHTTPServer(slowPath: "/v1/chat/completions", helloDelay: 0.2, completeBodyAfter: 0.25, onBody: { bodyStarted.fulfill() }, onDisconnect: { disconnected.fulfill() })
        try await server.start(in: self)
        defer { server.stop() }
        let client = try LocalMagpieGateway(endpoint: server.endpoint)
        do {
            _ = try await client.translate(model: "model", reasoningEffort: "low", systemPrompt: "Translate", sourceText: "Hello", timeout: 0.35)
            XCTFail("hello and POST must share one total deadline")
        } catch { XCTAssertEqual(error as? LocalMagpieGatewayError, .timeout) }
        await fulfillment(of: [bodyStarted, disconnected], timeout: 1)
        XCTAssertEqual(server.postCount, 1)
    }

    func testCancellationAfterPOSTBodyBeginsDisconnectsAndDoesNotRetry() async throws {
        let bodyStarted = expectation(description: "post body started")
        let disconnected = expectation(description: "post peer disconnected")
        let server = try SlowMagpieHTTPServer(slowPath: "/v1/chat/completions", onBody: { bodyStarted.fulfill() }, onDisconnect: { disconnected.fulfill() })
        try await server.start(in: self)
        defer { server.stop() }
        let client = try LocalMagpieGateway(endpoint: server.endpoint)
        let pending = Task {
            try await client.translate(model: "model", reasoningEffort: "low", systemPrompt: "Translate", sourceText: "Hello", timeout: 10)
        }
        await fulfillment(of: [bodyStarted], timeout: 2)
        pending.cancel()
        let cancelledAt = ContinuousClock.now
        do { _ = try await pending.value; XCTFail("Cancelling an unfinished POST must stop it") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(1))
        await fulfillment(of: [disconnected], timeout: 1)
        XCTAssertEqual(server.postCount, 1)
    }

    func testTimeoutInputsAreNormalizedBeforeNetwork() async throws {
        for (timeout, expected) in [(0.0, 0.1), (-5.0, 0.1), (Double.nan, 2.0), (Double.infinity, 2.0)] {
            MagpieStubProtocol.handler = { request in
                // validateService preserves its 30 s finite fallback; no timeout fires for this immediate response.
                if timeout.isFinite { XCTAssertEqual(request.timeoutInterval, expected, accuracy: 0.0001) }
                else { XCTAssertEqual(request.timeoutInterval, 30, accuracy: 0.0001) }
                return (200, Self.hello)
            }
            try await gateway().validateService(timeout: timeout)
        }
    }

    private static let hello = Data(#"{"name":"magpie","version":"test"}"#.utf8)

    private static func translation(content: String = "你好", finish: String = "stop") -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": content, "reasoning_content": "hidden private reasoning"], "finish_reason": finish]],
            "usage": ["prompt_tokens": 5, "completion_tokens": 7, "total_tokens": 12, "completion_tokens_details": ["reasoning_tokens": 4]]
        ])
    }
}

/// A native loopback HTTP server that sends real body bytes but intentionally keeps the response
/// unfinished, so deadlines/cancellation are exercised while AsyncBytes is waiting for its next byte.
private final class SlowMagpieHTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "itrans-magpie-slow-http-test")
    private let slowPath: String
    private let helloDelay: TimeInterval
    private let completeBodyAfter: TimeInterval?
    private let onBody: () -> Void
    private let onDisconnect: () -> Void
    private var connections: [NWConnection] = []
    private var timers: [DispatchSourceTimer] = []
    private var chunks = 0
    private var posts = 0

    var endpoint: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
    var bodyChunkCount: Int { queue.sync { chunks } }
    var postCount: Int { queue.sync { posts } }

    init(slowPath: String, helloDelay: TimeInterval = 0, completeBodyAfter: TimeInterval? = nil, onBody: @escaping () -> Void, onDisconnect: @escaping () -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.slowPath = slowPath
        self.helloDelay = helloDelay
        self.completeBodyAfter = completeBodyAfter
        self.onBody = onBody
        self.onDisconnect = onDisconnect
    }

    func start(in test: XCTestCase) async throws {
        let ready = test.expectation(description: "slow loopback listener ready")
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.readRequest(connection, buffer: Data())
        }
        listener.start(queue: queue)
        await test.fulfillment(of: [ready], timeout: 2)
        _ = try XCTUnwrap(listener.port)
    }

    func stop() {
        queue.sync {
            timers.forEach { $0.cancel() }
            timers.removeAll()
            connections.forEach { $0.cancel() }
            connections.removeAll()
            listener.cancel()
        }
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self else { return }
            var received = buffer
            if let data { received.append(data) }
            if received.range(of: Data("\r\n\r\n".utf8)) == nil {
                if !complete && error == nil { self.readRequest(connection, buffer: received) }
                return
            }
            let firstLine = String(data: received, encoding: .utf8)?.components(separatedBy: "\r\n").first ?? ""
            if firstLine.hasPrefix("POST ") { self.posts += 1 }
            if firstLine.contains(" \(self.slowPath) ") {
                self.respondSlowly(connection)
            } else {
                self.queue.asyncAfter(deadline: .now() + self.helloDelay) {
                    let body = #"{"name":"magpie"}"#
                    let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
    }

    private func respondSlowly(_ connection: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\n \r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            self.chunks += 1
            self.onBody()
        })
        // Observe the client's FIN after cancellation, rather than mistaking sent headers for cancellation.
        watchForDisconnect(connection)
        if let delay = completeBodyAfter {
            queue.asyncAfter(deadline: .now() + delay) {
                let body = #"{"choices":[{"message":{"content":"你好"},"finish_reason":"stop"}]}"#
                let chunk = "\(String(body.utf8.count, radix: 16))\r\n\(body)\r\n0\r\n\r\n"
                connection.send(content: Data(chunk.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        } else {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.04, repeating: 0.04)
            timer.setEventHandler { [weak self] in
                connection.send(content: Data("1\r\n \r\n".utf8), completion: .contentProcessed { error in
                    guard let self, error == nil else { return }
                    self.chunks += 1
                })
            }
            timers.append(timer)
            timer.resume()
        }
    }

    private func watchForDisconnect(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] _, _, complete, error in
            guard let self else { return }
            if complete || error != nil {
                self.timers.forEach { $0.cancel() }
                self.onDisconnect()
            } else { self.watchForDisconnect(connection) }
        }
    }
}

private final class MagpieStubProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var onStart: ((URLRequest) -> Void)?
    static var onStop: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let onStart = Self.onStart { onStart(request); return }
        do {
            var captured = request
            if captured.httpBody == nil, let stream = captured.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
                defer { buffer.deallocate() }
                while stream.hasBytesAvailable {
                    let count = stream.read(buffer, maxLength: 4_096)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                captured.httpBody = data
            }
            let (status, data) = try Self.handler!(captured)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() { Self.onStop?() }
}
