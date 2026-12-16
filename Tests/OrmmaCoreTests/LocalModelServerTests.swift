import Foundation
import OrmmaCore
import OrmmaReadCore
import XCTest
@testable import OrmmaLLM

// MARK: - URLProtocol stub (no real server, no real network)

struct CapturedRequest {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data?
    var json: [String: Any]? { body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
}

final class StubURLProtocol: URLProtocol {
    enum Reply {
        case json(Int, String)
        case sse(Int, [String])
        case fail(URLError.Code)
        case redirect(String)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: ((CapturedRequest) -> Reply)?
    nonisolated(unsafe) private static var _seen: [CapturedRequest] = []

    static func install(_ h: @escaping (CapturedRequest) -> Reply) {
        lock.lock(); _handler = h; _seen = []; lock.unlock()
    }
    static var seen: [CapturedRequest] { lock.lock(); defer { lock.unlock() }; return _seen }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func readBody(_ req: URLRequest) -> Data? {
        if let b = req.httpBody { return b }
        guard let s = req.httpBodyStream else { return nil }
        s.open(); defer { s.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while s.hasBytesAvailable {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    override func startLoading() {
        let cap = CapturedRequest(
            url: request.url!, method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:], body: Self.readBody(request)
        )
        Self.lock.lock()
        Self._seen.append(cap)
        let handler = Self._handler
        Self.lock.unlock()
        guard let handler else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }

        switch handler(cap) {
        case .json(let status, let body):
            respond(status: status, type: "application/json", body: Data(body.utf8))
        case .sse(let status, let events):
            respond(status: status, type: "text/event-stream", body: Data((events.map { "data: \($0)\n\n" }).joined().utf8))
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .redirect(let to):
            let resp = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": to])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: to)!), redirectResponse: resp)
            // The session's delegate refuses the redirect; the 302 itself then becomes the final answer.
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func respond(status: Int, type: String, body: Data) {
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func resolver(_ table: [String: [String]]) -> HostResolver { { table[$0] ?? [] } }

private let goodAnswer = #"{"answerable": true, "claims": [{"text": "It is blue.", "passage": 1, "quote": "the sky is blue"}]}"#

private func completion(_ content: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["role": "assistant", "content": content]]]])
    return String(data: data, encoding: .utf8)!
}

private func sseChunk(_ delta: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": delta]]]])
    return String(data: data, encoding: .utf8)!
}

private func openAIConfig(_ url: String = "http://127.0.0.1:8080", model: String = "qwen3-4b", lan: Bool = false) -> LocalLLMConfig {
    LocalLLMConfig(enabled: true, endpointURL: url, modelName: model, serverKind: .openaiCompatible, allowLocalNetwork: lan)
}

// MARK: - Locality rules

final class LocalEndpointPolicyTests: XCTestCase {
    private func ok(_ url: String, lan: Bool = false) -> Bool {
        LocalEndpointPolicy.syntacticallyAllowed(url, allowLocalNetwork: lan) != nil
    }

    func testLoopbackAlwaysAllowed() {
        for u in ["http://127.0.0.1:11434", "http://localhost:1234", "http://[::1]:8080", "https://localhost"] {
            XCTAssertTrue(ok(u), u)
            XCTAssertTrue(ok(u, lan: true), u)
        }
    }

    func testUserInfoTrickIsRefused() {
        for u in ["http://127.0.0.1@evil.com", "http://127.0.0.1:11434@evil.com", "http://localhost@evil.com:80", "http://127.0.0.1:80@192.168.1.5"] {
            XCTAssertFalse(ok(u), u)
            XCTAssertFalse(ok(u, lan: true), u)
        }
        // The host really is evil.com
        XCTAssertEqual(URL(string: "http://127.0.0.1@evil.com")?.host, "evil.com")
    }

    func testPrivateAddressesNeedTheSwitch() {
        let privateHosts = ["10.1.2.3", "10.255.255.255", "172.16.0.1", "172.31.255.254", "192.168.1.5", "100.64.0.1", "100.127.255.255",
                            "[fe80::1]", "[febf::1]", "[fc00::1]", "[fd12:3456::1]", "my-mac.local"]
        for h in privateHosts {
            XCTAssertFalse(ok("http://\(h):1234"), "\(h) must be refused by default")
            XCTAssertTrue(ok("http://\(h):1234", lan: true), "\(h) must be allowed with the switch")
        }
    }

    func testPublicAddressesAlwaysRefused() {
        let publicHosts = ["8.8.8.8", "1.1.1.1", "172.15.0.1", "172.32.0.1", "100.63.255.255", "100.128.0.1", "192.169.0.1", "11.0.0.1",
                           "[2001:4860:4860::8888]", "[fec0::1]", "[::ffff:8.8.8.8]"]
        for h in publicHosts {
            XCTAssertFalse(ok("http://\(h)"), h)
            XCTAssertFalse(ok("http://\(h)", lan: true), h)
        }
    }

    func testIPv4MappedIPv6IsClassifiedByItsIPv4() {
        XCTAssertEqual(LocalEndpointPolicy.classify(ipLiteral: "::ffff:127.0.0.1"), .loopback)
        XCTAssertEqual(LocalEndpointPolicy.classify(ipLiteral: "::ffff:192.168.0.2"), .privateNetwork)
        XCTAssertEqual(LocalEndpointPolicy.classify(ipLiteral: "::ffff:8.8.8.8"), .publicAddress)
        XCTAssertNil(LocalEndpointPolicy.classify(ipLiteral: "example.com"))
    }

    func testOnlyHTTPAndHTTPS() {
        XCTAssertFalse(ok("file:///etc/passwd"))
        XCTAssertFalse(ok("ftp://127.0.0.1"))
        XCTAssertFalse(ok("127.0.0.1:11434"))
        XCTAssertFalse(ok(""))
    }

    func testNamesAreOnlyConsideredWithTheSwitch() {
        XCTAssertFalse(ok("http://studio.example.com"))
        XCTAssertTrue(ok("http://studio.example.com", lan: true))   // syntactic only; DNS decides below
    }

    func testPublicHostNameIsRefusedAfterResolving() {
        let r = resolver(["api.example.com": ["93.184.216.34"], "trick.local": ["8.8.8.8"], "mixed.local": ["192.168.1.9", "1.2.3.4"]])
        for host in ["api.example.com", "trick.local", "mixed.local"] {
            let url = URL(string: "http://\(host):8080")!
            XCTAssertThrowsError(try LocalEndpointPolicy.authorize(url, allowLocalNetwork: true, resolver: r), host) { e in
                guard case OrmmaError.nonLoopbackEndpointRejected = e else { return XCTFail("wrong error \(e)") }
            }
            XCTAssertThrowsError(try LocalEndpointPolicy.authorize(url, allowLocalNetwork: false, resolver: r), host)
        }
    }

    func testPrivateHostNameResolvesAndIsPinned() throws {
        let r = resolver(["studio.local": ["192.168.1.20"]])
        let url = URL(string: "http://studio.local:1234")!
        XCTAssertThrowsError(try LocalEndpointPolicy.authorize(url, allowLocalNetwork: false, resolver: r))
        let a = try LocalEndpointPolicy.authorize(url, allowLocalNetwork: true, resolver: r)
        XCTAssertEqual(a.url.host, "192.168.1.20")
        XCTAssertEqual(a.url.port, 1234)
        XCTAssertEqual(a.hostHeader, "studio.local:1234")
    }

    func testLocalhostMustResolveToLoopback() throws {
        let good = try LocalEndpointPolicy.authorize(URL(string: "http://localhost:11434")!, allowLocalNetwork: false, resolver: resolver(["localhost": ["::1", "127.0.0.1"]]))
        XCTAssertEqual(good.url.host, "127.0.0.1")
        // A hostile hosts file or resolver cannot send "localhost" to a public address.
        XCTAssertThrowsError(try LocalEndpointPolicy.authorize(URL(string: "http://localhost:11434")!, allowLocalNetwork: false, resolver: resolver(["localhost": ["8.8.8.8"]])))
        XCTAssertThrowsError(try LocalEndpointPolicy.authorize(URL(string: "http://localhost:11434")!, allowLocalNetwork: false, resolver: resolver([:])))
    }

    func testLiteralsNeedNoResolver() throws {
        let boom: HostResolver = { _ in XCTFail("literal addresses must not be resolved"); return [] }
        _ = try LocalEndpointPolicy.authorize(URL(string: "http://127.0.0.1:1")!, allowLocalNetwork: false, resolver: boom)
        _ = try LocalEndpointPolicy.authorize(URL(string: "http://10.0.0.2:1")!, allowLocalNetwork: true, resolver: boom)
        XCTAssertThrowsError(try LocalEndpointPolicy.authorize(URL(string: "http://8.8.8.8")!, allowLocalNetwork: true, resolver: boom))
    }

    func testConfigNormalizesV1AndKeepsOldDefaults() {
        let c = openAIConfig("http://127.0.0.1:1234/v1/")
        XCTAssertEqual(c.normalizedEndpoint, "http://127.0.0.1:1234")
        XCTAssertNotNil(c.validatedLoopbackURL)
        XCTAssertNil(openAIConfig("https://api.openai.com/v1").validatedEndpointURL)
        XCTAssertNil(openAIConfig("http://192.168.1.5:1234/v1").validatedEndpointURL)
        XCTAssertNotNil(openAIConfig("http://192.168.1.5:1234/v1", lan: true).validatedEndpointURL)
        XCTAssertNil(openAIConfig("http://192.168.1.5:1234/v1", lan: true).validatedLoopbackURL)
        let off = LocalLLMConfig()
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.serverKind, .ollama)
        XCTAssertFalse(off.allowLocalNetwork)
        let decoded = try? JSONDecoder().decode(LocalLLMConfig.self, from: Data(#"{"enabled":true,"endpointURL":"http://127.0.0.1:11434","modelName":"x"}"#.utf8))
        XCTAssertEqual(decoded?.serverKind, .ollama)
    }

    func testSystemResolverResolvesLocalhost() {
        let addrs = LocalEndpointPolicy.systemResolve("localhost")
        XCTAssertFalse(addrs.isEmpty)
        XCTAssertTrue(addrs.allSatisfy { LocalEndpointPolicy.classify(ipLiteral: $0) == .loopback })
    }
}

// MARK: - OpenAI-compatible client

final class OpenAICompatibleClientTests: XCTestCase {
    private func makeClient(key: String? = nil, dns: [String: [String]] = [:]) -> OpenAICompatibleClient {
        OpenAICompatibleClient(apiKey: { key }, protocolClasses: [StubURLProtocol.self], resolver: resolver(dns))
    }

    func testListModelsWithAndWithoutV1Suffix() async throws {
        StubURLProtocol.install { _ in .json(200, #"{"object":"list","data":[{"id":"qwen3-4b"},{"id":"llama-8b"}]}"#) }
        for base in ["http://127.0.0.1:1234", "http://127.0.0.1:1234/", "http://127.0.0.1:1234/v1", "http://127.0.0.1:1234/v1/"] {
            let models = try await makeClient().listModels(config: openAIConfig(base))
            XCTAssertEqual(models.map(\.name), ["qwen3-4b", "llama-8b"])
        }
        XCTAssertEqual(Set(StubURLProtocol.seen.map(\.url.path)), ["/v1/models"])
        XCTAssertTrue(StubURLProtocol.seen.allSatisfy { $0.method == "GET" })
    }

    func testListModelsRejectsNonModelListAndHTTPErrors() async {
        StubURLProtocol.install { _ in .json(200, "<html>hello</html>") }
        do { _ = try await makeClient().listModels(config: openAIConfig()); XCTFail() } catch {}
        StubURLProtocol.install { _ in .json(401, "{}") }
        do { _ = try await makeClient().listModels(config: openAIConfig()); XCTFail() } catch {
            XCTAssertTrue(error.localizedDescription.contains("401"), "\(error)")
        }
    }

    func testChatSendsJSONSchemaAndKeyAndReturnsText() async throws {
        StubURLProtocol.install { _ in .json(200, completion(goodAnswer)) }
        let c = makeClient(key: "sk-local-secret")
        let out = try await c.chat(config: openAIConfig(), system: "sys", user: "usr", schema: GroundedPrompt.claimsSchema, maxTokens: 260, onAccumulated: nil)
        XCTAssertEqual(out, goodAnswer)
        let req = try XCTUnwrap(StubURLProtocol.seen.first)
        XCTAssertEqual(req.url.path, "/v1/chat/completions")
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.headers["Authorization"], "Bearer sk-local-secret")
        let body = try XCTUnwrap(req.json)
        XCTAssertEqual(body["model"] as? String, "qwen3-4b")
        XCTAssertEqual(body["temperature"] as? Double, 0)
        XCTAssertEqual(body["max_tokens"] as? Int, 260)
        XCTAssertEqual(body["stream"] as? Bool, false)
        let rf = try XCTUnwrap(body["response_format"] as? [String: Any])
        XCTAssertEqual(rf["type"] as? String, "json_schema")
        let js = try XCTUnwrap(rf["json_schema"] as? [String: Any])
        XCTAssertEqual(js["name"] as? String, "grounded_answer")
        XCTAssertNotNil((js["schema"] as? [String: Any])?["properties"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        // The key is only in the header, never in the body.
        XCTAssertFalse(String(data: req.body ?? Data(), encoding: .utf8)!.contains("sk-local-secret"))
        XCTAssertEqual(c.recordedStructuredMode(config: openAIConfig()), .jsonSchema)
    }

    func testNoKeyMeansNoAuthorizationHeader() async throws {
        StubURLProtocol.install { _ in .json(200, completion(goodAnswer)) }
        _ = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: nil, maxTokens: 10, onAccumulated: nil)
        XCTAssertNil(StubURLProtocol.seen.first?.headers["Authorization"])
        XCTAssertNil(StubURLProtocol.seen.first?.json?["response_format"], "no schema means no response_format")
    }

    func testFallsBackToJSONObjectThenRemembersIt() async throws {
        StubURLProtocol.install { r in
            let type = ((r.json?["response_format"] as? [String: Any])?["type"] as? String)
            return type == "json_schema" ? .json(400, #"{"error":"unsupported response_format"}"#) : .json(200, completion(goodAnswer))
        }
        let c = makeClient()
        let out = try await c.chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: nil)
        XCTAssertEqual(out, goodAnswer)
        let types = StubURLProtocol.seen.map { ($0.json?["response_format"] as? [String: Any])?["type"] as? String }
        XCTAssertEqual(types, ["json_schema", "json_object"])
        XCTAssertEqual(c.recordedStructuredMode(config: openAIConfig()), .jsonObject)

        // The next request starts at the mode that worked.
        _ = try await c.chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: nil)
        XCTAssertEqual(StubURLProtocol.seen.count, 3)
        XCTAssertEqual((StubURLProtocol.seen[2].json?["response_format"] as? [String: Any])?["type"] as? String, "json_object")
    }

    func testFallsBackToNoFormatAfterBothAreRejected() async throws {
        StubURLProtocol.install { r in r.json?["response_format"] == nil ? .json(200, completion(goodAnswer)) : .json(422, "{}") }
        let c = makeClient()
        let out = try await c.chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: nil)
        XCTAssertEqual(out, goodAnswer)
        XCTAssertEqual(StubURLProtocol.seen.count, 3)
        XCTAssertNil(StubURLProtocol.seen[2].json?["response_format"])
        XCTAssertEqual(c.recordedStructuredMode(config: openAIConfig()), StructuredOutputMode.none)
    }

    func testEveryModeRejectedGivesAnErrorAfterThreeTries() async {
        StubURLProtocol.install { _ in .json(400, "{}") }
        do {
            _ = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: nil)
            XCTFail("should throw")
        } catch { XCTAssertTrue(error.localizedDescription.contains("400"), "\(error)") }
        XCTAssertEqual(StubURLProtocol.seen.count, 3)
    }

    func testAuthErrorIsNotRetried() async {
        StubURLProtocol.install { _ in .json(401, "{}") }
        do {
            _ = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: nil)
            XCTFail("should throw")
        } catch { XCTAssertTrue(error.localizedDescription.contains("401"), "\(error)") }
        XCTAssertEqual(StubURLProtocol.seen.count, 1)
    }

    func testTimeoutAndConnectionErrors() async {
        StubURLProtocol.install { _ in .fail(.timedOut) }
        do { _ = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: nil, maxTokens: 10, onAccumulated: nil); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("timed out"), "\(error)") }
        StubURLProtocol.install { _ in .fail(.cannotConnectToHost) }
        do { _ = try await makeClient().listModels(config: openAIConfig()); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Could not reach"), "\(error)") }
    }

    func testEmptyAnswerIsAnError() async {
        StubURLProtocol.install { _ in .json(200, completion("  ")) }
        do { _ = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: nil, maxTokens: 10, onAccumulated: nil); XCTFail() } catch {}
    }

    func testRedirectsAreRefused() async {
        StubURLProtocol.install { r in r.url.host == "127.0.0.1" ? .redirect("http://203.0.113.9/v1/models") : .json(200, #"{"data":[{"id":"stolen"}]}"#) }
        do {
            let m = try await makeClient().listModels(config: openAIConfig())
            XCTFail("redirect was followed: \(m)")
        } catch { XCTAssertTrue(error.localizedDescription.contains("302"), "\(error)") }
        XCTAssertEqual(StubURLProtocol.seen.map(\.url.host), ["127.0.0.1"], "the redirect target must never be contacted")
    }

    func testStreamingParsesServerSentEvents() async throws {
        let partials = PartialBox()
        StubURLProtocol.install { _ in
            .sse(200, [sseChunk(#"{"answerable": true, "claims": [{"text": "It is "#), sseChunk(#"blue.", "passage": 1, "quote": "x"}]}"#), "[DONE]"])
        }
        let out = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: { partials.add($0) })
        XCTAssertEqual(out, #"{"answerable": true, "claims": [{"text": "It is blue.", "passage": 1, "quote": "x"}]}"#)
        XCTAssertEqual(partials.count, 2)
        XCTAssertEqual(StubURLProtocol.seen.first?.json?["stream"] as? Bool, true)
    }

    func testStreamingFallbackWorksBeforeTheFirstToken() async throws {
        StubURLProtocol.install { r in
            (r.json?["response_format"] as? [String: Any])?["type"] as? String == "json_schema" ? .json(400, "{}") : .sse(200, [sseChunk(goodAnswer), "[DONE]"])
        }
        let out = try await makeClient().chat(config: openAIConfig(), system: "s", user: "u", schema: GroundedPrompt.claimsSchema, maxTokens: 10, onAccumulated: { _ in })
        XCTAssertEqual(out, goodAnswer)
    }

    func testSynthesizeUsesTheEnginePromptAndFiltersPartialText() async throws {
        let partials = PartialBox()
        StubURLProtocol.install { _ in .sse(200, [sseChunk(goodAnswer), "[DONE]"]) }
        let out = try await makeClient().synthesizeGroundedAnswer(question: "What colour?", citations: [], config: openAIConfig(), onPartialText: { partials.add($0) })
        XCTAssertEqual(out, goodAnswer)
        XCTAssertEqual(partials.last, "It is blue.")
        let body = try XCTUnwrap(StubURLProtocol.seen.first?.json)
        let msgs = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertTrue(msgs[0]["content"]!.contains("strictly grounded Mac answer engine"))
        XCTAssertTrue(msgs[1]["content"]!.hasPrefix("Question: What colour?"))
    }

    func testTestConnectionReportsTimingsAndStructuredResult() async throws {
        StubURLProtocol.install { _ in .sse(200, [sseChunk(goodAnswer), "[DONE]"]) }
        let r = try await makeClient().testConnection(config: openAIConfig())
        XCTAssertTrue(r.structuredJSONWorked)
        XCTAssertEqual(r.structuredMode, .jsonSchema)
        XCTAssertNotNil(r.timeToFirstTokenSeconds)
        XCTAssertGreaterThanOrEqual(r.totalSeconds, r.timeToFirstTokenSeconds ?? 0)

        StubURLProtocol.install { _ in .sse(200, [sseChunk("hello there"), "[DONE]"]) }
        let r2 = try await makeClient().testConnection(config: openAIConfig(model: "other"))
        XCTAssertFalse(r2.structuredJSONWorked)
    }

    // Locality at the client level: nothing reaches the transport.

    func testPublicHostsNeverReachTheTransport() async {
        StubURLProtocol.install { _ in .json(200, "{}") }
        let c = makeClient(dns: ["models.example.com": ["93.184.216.34"], "sneaky.local": ["1.1.1.1"]])
        for url in ["https://api.openai.com/v1", "http://8.8.8.8:8080", "http://127.0.0.1@evil.com:8080",
                    "http://models.example.com:8080", "http://sneaky.local:8080"] {
            for lan in [false, true] {
                do { _ = try await c.listModels(config: openAIConfig(url, lan: lan)); XCTFail("\(url) lan=\(lan) was allowed") } catch {}
                do { _ = try await c.chat(config: openAIConfig(url, lan: lan), system: "s", user: "u", schema: nil, maxTokens: 1, onAccumulated: nil); XCTFail() } catch {}
            }
        }
        XCTAssertTrue(StubURLProtocol.seen.isEmpty, "requests leaked: \(StubURLProtocol.seen.map(\.url))")
    }

    func testPrivateServerNeedsTheSwitchAndIsPinnedToTheCheckedAddress() async throws {
        StubURLProtocol.install { _ in .json(200, #"{"data":[{"id":"m"}]}"#) }
        let c = makeClient(dns: ["studio.local": ["192.168.1.20"]])
        do { _ = try await c.listModels(config: openAIConfig("http://192.168.1.20:1234")); XCTFail() } catch {}
        XCTAssertTrue(StubURLProtocol.seen.isEmpty)
        _ = try await c.listModels(config: openAIConfig("http://192.168.1.20:1234", lan: true))
        _ = try await c.listModels(config: openAIConfig("http://studio.local:1234", lan: true))
        XCTAssertEqual(StubURLProtocol.seen.map(\.url.host), ["192.168.1.20", "192.168.1.20"])
        XCTAssertEqual(StubURLProtocol.seen[1].headers["Host"], "studio.local:1234")
    }

    func testSessionHardening() {
        let cfg = LocalHTTP().session.configuration
        XCTAssertNil(cfg.urlCache)
        XCTAssertFalse(cfg.httpShouldSetCookies)
        XCTAssertNil(cfg.httpCookieStorage)
        XCTAssertEqual(cfg.connectionProxyDictionary?.count, 0)
        XCTAssertFalse(cfg.waitsForConnectivity)
    }
}

final class PartialBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
    var last: String? { lock.lock(); defer { lock.unlock() }; return items.last }
}

// MARK: - Ollama client and the facade

final class OllamaClientTests: XCTestCase {
    private func makeClient() -> OllamaClient {
        OllamaClient(apiKey: { nil }, protocolClasses: [StubURLProtocol.self], resolver: resolver([:]))
    }
    private let cfg = LocalLLMConfig(enabled: true, endpointURL: "http://127.0.0.1:11434", modelName: "qwen2.5:3b")

    func testListModelsFlagsCloudModels() async throws {
        StubURLProtocol.install { _ in
            .json(200, #"{"models":[{"name":"qwen2.5:3b","size":1900000000},{"name":"big:cloud","size":1,"remote_host":"https://ollama.com"}]}"#)
        }
        let models = try await makeClient().listModels(config: cfg)
        XCTAssertEqual(models.map(\.name), ["qwen2.5:3b", "big:cloud"])
        XCTAssertEqual(models.map(\.isRemoteCloud), [false, true])
        XCTAssertEqual(StubURLProtocol.seen.first?.url.path, "/api/tags")
    }

    func testChatChecksShowThenSendsFormatJSON() async throws {
        StubURLProtocol.install { r in
            r.url.path == "/api/show" ? .json(200, #"{"details":{}}"#) : .json(200, #"{"message":{"content":"{\"answerable\":false,\"claims\":[]}"},"done":true}"#)
        }
        let out = try await makeClient().synthesizeGroundedAnswer(question: "q", citations: [], config: cfg, onPartialText: nil)
        XCTAssertEqual(out, #"{"answerable":false,"claims":[]}"#)
        XCTAssertEqual(StubURLProtocol.seen.map(\.url.path), ["/api/show", "/api/chat"])
        let body = try XCTUnwrap(StubURLProtocol.seen[1].json)
        XCTAssertEqual(body["format"] as? String, "json")
        XCTAssertEqual((body["options"] as? [String: Any])?["num_predict"] as? Int, 260)
        XCTAssertEqual(body["stream"] as? Bool, false)
    }

    func testCloudModelIsRefusedBeforeAnyPassageIsSent() async {
        StubURLProtocol.install { r in
            r.url.path == "/api/show" ? .json(200, #"{"remote_host":"https://ollama.com"}"#) : .json(200, #"{"message":{"content":"x"}}"#)
        }
        do {
            _ = try await makeClient().synthesizeGroundedAnswer(question: "q", citations: [], config: cfg, onPartialText: nil)
            XCTFail("cloud model must be refused")
        } catch {}
        XCTAssertEqual(StubURLProtocol.seen.map(\.url.path), ["/api/show"])

        // A ":cloud" name is refused without even asking the server.
        StubURLProtocol.install { _ in .json(200, "{}") }
        var cloud = cfg; cloud.modelName = "qwen3:cloud"
        do { _ = try await makeClient().synthesizeGroundedAnswer(question: "q", citations: [], config: cloud, onPartialText: nil); XCTFail() } catch {}
        XCTAssertTrue(StubURLProtocol.seen.isEmpty)
    }

    func testShowFailureFailsClosed() async {
        StubURLProtocol.install { r in r.url.path == "/api/show" ? .fail(.timedOut) : .json(200, #"{"message":{"content":"x"}}"#) }
        do { _ = try await makeClient().synthesizeGroundedAnswer(question: "q", citations: [], config: cfg, onPartialText: nil); XCTFail() } catch {}
        XCTAssertEqual(StubURLProtocol.seen.map(\.url.path), ["/api/show"])
    }

    func testStreamingNDJSON() async throws {
        let partials = PartialBox()
        StubURLProtocol.install { r in
            if r.url.path == "/api/show" { return .json(200, "{}") }
            let l1 = #"{"message":{"content":"{\"answerable\":true,\"claims\":[{\"text\":\"Hi there\","},"done":false}"#
            let l2 = #"{"message":{"content":"\"passage\":1,\"quote\":\"q\"}]}"},"done":true}"#
            return .json(200, l1 + "\n" + l2 + "\n")
        }
        let out = try await makeClient().synthesizeGroundedAnswer(question: "q", citations: [], config: cfg, onPartialText: { partials.add($0) })
        XCTAssertTrue(out.hasSuffix("}]}"))
        XCTAssertEqual(partials.last, "Hi there")
    }

    func testRedirectsAreRefusedAndTimeoutsAreErrors() async {
        StubURLProtocol.install { _ in .redirect("http://203.0.113.9/api/tags") }
        do { _ = try await makeClient().listModels(config: cfg); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("302"), "\(error)") }
        XCTAssertEqual(StubURLProtocol.seen.count, 1)
        StubURLProtocol.install { _ in .fail(.timedOut) }
        do { _ = try await makeClient().listModels(config: cfg); XCTFail() } catch {}
    }

    func testFacadePicksTheClientByServerKind() async throws {
        let facade = LocalLLMClient(apiKey: { nil }, protocolClasses: [StubURLProtocol.self], resolver: resolver([:]))
        StubURLProtocol.install { r in
            r.url.path == "/api/tags" ? .json(200, #"{"models":[{"name":"ollama-model"}]}"#) : .json(200, #"{"data":[{"id":"openai-model"}]}"#)
        }
        let a = try await facade.listModels(config: cfg)
        var o = cfg; o.serverKind = .openaiCompatible; o.endpointURL = "http://127.0.0.1:1234/v1"
        let b = try await facade.listModels(config: o)
        XCTAssertEqual(a.map(\.name), ["ollama-model"])
        XCTAssertEqual(b.map(\.name), ["openai-model"])
        XCTAssertEqual(StubURLProtocol.seen.map(\.url.path), ["/api/tags", "/v1/models"])
    }
}

// MARK: - Detect

final class LocalModelDetectorTests: XCTestCase {
    func testDetectsOnlyAnsweringServersOnLoopback() async {
        StubURLProtocol.install { r in
            switch r.url.port {
            case 11434: return .json(200, #"{"models":[{"name":"qwen2.5:3b","size":2000000000}]}"#)
            case 1234: return .json(200, #"{"data":[{"id":"qwen3-4b-instruct-2507"}]}"#)
            case 8000: return .json(200, "<html>not a model server</html>")
            default: return .fail(.cannotConnectToHost)
            }
        }
        let found = await LocalModelDetector(protocolClasses: [StubURLProtocol.self]).detect()
        XCTAssertEqual(found.map(\.port), [1234, 11434])
        XCTAssertEqual(found.map(\.kind), [.openaiCompatible, .ollama])
        XCTAssertEqual(found.first?.models.map(\.name), ["qwen3-4b-instruct-2507"])
        XCTAssertEqual(found.last?.label, "Ollama")
        let seen = StubURLProtocol.seen
        XCTAssertEqual(Set(seen.map { $0.url.port ?? 0 }), [11434, 1234, 8080, 1337, 8000])
        XCTAssertTrue(seen.allSatisfy { $0.url.host == "127.0.0.1" }, "detect must only touch loopback")
        XCTAssertEqual(seen.first { $0.url.port == 11434 }?.url.path, "/api/tags")
        XCTAssertEqual(seen.first { $0.url.port == 8080 }?.url.path, "/v1/models")
    }

    func testProbeTimeoutIs300ms() {
        XCTAssertEqual(LocalModelDetector.timeout, 0.3)
        XCTAssertEqual(LocalModelDetector.probes.map(\.port), [11434, 1234, 8080, 1337, 8000])
    }

    func testNothingRunningMeansEmptyList() async {
        StubURLProtocol.install { _ in .fail(.timedOut) }
        let found = await LocalModelDetector(protocolClasses: [StubURLProtocol.self]).detect()
        XCTAssertTrue(found.isEmpty)
    }
}

// MARK: - Live test (skipped unless a server is provided)

final class LiveLocalModelTests: XCTestCase {
    func testLiveOpenAICompatibleServer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["ORMMA_LIVE_LLM_URL"], !url.isEmpty,
              let model = env["ORMMA_LIVE_LLM_MODEL"], !model.isEmpty else {
            throw XCTSkip("Set ORMMA_LIVE_LLM_URL and ORMMA_LIVE_LLM_MODEL to run against a real OpenAI-compatible server")
        }
        var config = LocalLLMConfig(enabled: true, endpointURL: url, modelName: model, serverKind: .openaiCompatible)
        if env["ORMMA_LIVE_LLM_ALLOW_LAN"] == "1" { config.allowLocalNetwork = true }
        let client = LocalLLMClient(apiKey: { env["ORMMA_LIVE_LLM_API_KEY"] })

        let models = try await client.listModels(config: config)
        XCTAssertFalse(models.isEmpty, "server listed no models")

        let result = try await client.testConnection(config: config)
        print("live test: first token \(result.timeToFirstTokenSeconds ?? -1) s, total \(result.totalSeconds) s, structured JSON \(result.structuredJSONWorked), mode \(result.structuredMode?.rawValue ?? "?")")
        XCTAssertGreaterThan(result.totalSeconds, 0)
        XCTAssertNotNil(result.timeToFirstTokenSeconds)
    }
}
