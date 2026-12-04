import Foundation
@testable import NanoDictateCore

// MARK: - Mock transport

private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
    func reject(_ challenge: URLAuthenticationChallenge) {}
}

private final class BatchResponseURLProtocol: URLProtocol {
    static var status = 200
    static var headers: [String: String] = [:]
    static var body = Data()
    static var error: Error?
    static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        if let error = Self.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: Self.status, httpVersion: "HTTP/1.1",
                headerFields: Self.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Stubs the session used by the Transcriber forward-proxy branch: the real
/// `sendViaForwardProxy` runs, but the CONNECT session is replaced with a
/// `URLProtocol` so the proxied success/error paths are observable without
/// network. Mirrors `BatchResponseURLProtocol`.
private final class ProxyStubURLProtocol: URLProtocol {
    static var status = 200
    static var headers: [String: String] = [:]
    static var body = Data()
    static var error: Error?
    static var lastRequest: URLRequest?
    static var delay: TimeInterval = 0
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        let delay = Self.delay
        guard delay > 0 else {
            deliver()
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.cancelled else { return }
            self.deliver()
        }
    }

    private func deliver() {
        if let error = Self.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: Self.status, httpVersion: "HTTP/1.1",
                headerFields: Self.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { cancelled = true }
}

private final class ProxyMockTransport: HTTPTransport, @unchecked Sendable {
    var status: Int
    var body: Data
    private(set) var requestCount = 0
    private(set) var lastRequest: URLRequest?

    init(status: Int, body: Data = Data()) {
        self.status = status
        self.body = body
    }

    func send(request: URLRequest) async throws -> (
        status: Int, body: Data, headers: [String: String]
    ) {
        requestCount += 1
        lastRequest = request
        return (status, body, [:])
    }
}

final class ProxyTransportTests: XCTestCase {

    private let wavData = Data([0x52, 0x49, 0x46, 0x46])  // "RIFF"

    private func runAsync(
        _ testName: String, timeout: TimeInterval = 10,
        _ body: @escaping () async throws -> Void
    ) {
        let expectation = expectation(description: testName)
        Task {
            do {
                try await body()
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: timeout)
    }

    // MARK: - ProxyEndpoint parsing

    @objc func testProxyEndpointAcceptsHostPortAndHTTPPrefix() throws {
        let bare = try ProxyEndpoint.parse("proxy.invalid:8080")
        XCTAssertEqual(bare.host, "proxy.invalid")
        XCTAssertEqual(bare.port, 8080)
        XCTAssertFalse(bare.hasCredentials)

        let withScheme = try ProxyEndpoint.parse("http://proxy.example.com:8080")
        XCTAssertEqual(withScheme.host, "proxy.example.com")
        XCTAssertEqual(withScheme.port, 8080)

        let trailing = try ProxyEndpoint.parse("http://proxy.example.com:8080/")
        XCTAssertEqual(trailing.host, "proxy.example.com")
        XCTAssertEqual(trailing.port, 8080)
    }

    @objc func testProxyEndpointAcceptsTrailingDotFQDN() throws {
        let endpoint = try ProxyEndpoint.parse("proxy.example.com.:8080")
        XCTAssertEqual(endpoint.host, "proxy.example.com", "trailing dot is canonicalized away")
        XCTAssertEqual(endpoint.port, 8080)
        XCTAssertTrue(ProxyEndpoint.isValidHost("proxy.example.com.", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost(".", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("proxy.example.com..", isBracketed: false))
    }

    @objc func testProxyEndpointRejectsDoubleTrailingDot() {
        // `parse` and `isValidHost` each strip one trailing dot; without a
        // guard `proxy.example.com..` would lose one in each and be accepted.
        XCTAssertThrowsError(
            try ProxyEndpoint.parse("proxy.example.com..:8080")
        ) { error in
            XCTAssertEqual(error as? ProxyEndpointParseError, .invalid)
        }
    }

    @objc func testProxyEndpointRejectsSignedPort() {
        for value in [
            "proxy.example.com:+8080", "proxy.example.com:-1", "proxy.example.com: 8080",
        ] {
            XCTAssertThrowsError(try ProxyEndpoint.parse(value), "must reject \(value)") {
                error in
                XCTAssertEqual(error as? ProxyEndpointParseError, .invalid, "value=\(value)")
            }
        }
    }

    @objc func testProxyEndpointAcceptsIPv6() throws {
        let endpoint = try ProxyEndpoint.parse("http://[2001:db8::1]:8080")
        XCTAssertEqual(endpoint.host, "2001:db8::1")
        XCTAssertEqual(endpoint.port, 8080)
        XCTAssertEqual(endpoint.displayName, "[2001:db8::1]:8080")
    }

    @objc func testProxyEndpointExplicitCredentialsWinOverUserinfo() throws {
        let endpoint = try ProxyEndpoint.parse(
            "http://embedded:secret@proxy.example.com:8080",
            username: "alice", password: "hunter2")
        XCTAssertEqual(endpoint.username, "alice")
        XCTAssertEqual(endpoint.password, "hunter2")
        XCTAssertFalse(endpoint.displayName.contains("alice"))
        XCTAssertFalse(endpoint.displayName.contains("hunter2"))

        let embedded = try ProxyEndpoint.parse("http://embedded:secret@proxy.example.com:8080")
        XCTAssertEqual(embedded.username, "embedded")
        XCTAssertEqual(embedded.password, "secret")
    }

    @objc func testProxyEndpointRejectsHTTPS() {
        XCTAssertThrowsError(try ProxyEndpoint.parse("https://proxy.example.com:8080")) { error in
            XCTAssertEqual(error as? ProxyEndpointParseError, .httpsNotSupported)
        }
    }

    @objc func testProxyEndpointRejectsEmptyAndMalformed() {
        XCTAssertThrowsError(try ProxyEndpoint.parse("")) { error in
            XCTAssertEqual(error as? ProxyEndpointParseError, .empty)
        }
        for value in [
            "proxy.example.com",
            "socks5://proxy.example.com:1080",
            "proxy.example.com:not-a-port",
            "proxy.example.com:0",
            "proxy.example.com:70000",
            "http://proxy.example.com:8080/path",
        ] {
            XCTAssertThrowsError(try ProxyEndpoint.parse(value), "must reject \(value)") {
                error in
                XCTAssertEqual(error as? ProxyEndpointParseError, .invalid, "value=\(value)")
            }
        }
    }

    @objc func testProxyEndpointRejectsInvalidHostCharacters() {
        for value in [
            "proxy example.com:8080",
            "proxy_example.com:8080",
            "pro/xy.example.com:8080",
            "[not-ipv6]:8080",
            "[:8080",
            "[2001:db8::1]8080",
            "http://:8080",
            "a..b:8080",
            "-proxy.example.com:8080",
            "proxy-.example.com:8080",
            "proxy..example.com:8080",
            "[::::]:8080",
            "[1:2:3:4:5:6:7:8:9]:8080",
            "[1::2::3]:8080",
            "[2001:db8:192.168.0.1]:8080",
            "999.1.1.1:8080",
        ] {
            XCTAssertThrowsError(try ProxyEndpoint.parse(value), "must reject \(value)") {
                error in
                XCTAssertEqual(error as? ProxyEndpointParseError, .invalid, "value=\(value)")
            }
        }
        XCTAssertEqual(try? ProxyEndpoint.parse("127.0.0.1:8080").host, "127.0.0.1")
        XCTAssertEqual(
            try? ProxyEndpoint.parse("proxy-1.example.com:8080").host, "proxy-1.example.com")
        XCTAssertEqual(
            try? ProxyEndpoint.parse("[::ffff:192.168.0.1]:8080").host, "::ffff:192.168.0.1")
    }

    @objc func testProxyEndpointRejectsInvalidHostCharactersDirectly() {
        XCTAssertTrue(ProxyEndpoint.isValidHost("proxy.example.com", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("proxy example.com", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("proxy.example.com", isBracketed: true))
        XCTAssertTrue(ProxyEndpoint.isValidHost("2001:db8::1", isBracketed: true))
        XCTAssertFalse(ProxyEndpoint.isValidHost("2001:db8::1", isBracketed: false))
        XCTAssertTrue(ProxyEndpoint.isValidHost("::1", isBracketed: true))
        XCTAssertTrue(ProxyEndpoint.isValidHost("::", isBracketed: true))
        XCTAssertFalse(ProxyEndpoint.isValidHost("::::", isBracketed: true))
        XCTAssertFalse(ProxyEndpoint.isValidHost("1:2:3:4:5:6:7:8:9", isBracketed: true))
        XCTAssertFalse(ProxyEndpoint.isValidHost("1::2::3", isBracketed: true))
        XCTAssertFalse(ProxyEndpoint.isValidHost("", isBracketed: true))
        XCTAssertFalse(ProxyEndpoint.isValidHost("a..b", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("-a.b", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("a-.b", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost(String(repeating: "a", count: 64) + ".b",
                                                  isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("", isBracketed: false))
        XCTAssertFalse(ProxyEndpoint.isValidHost("999.1.1.1", isBracketed: false))
        XCTAssertTrue(ProxyEndpoint.isValidHost("255.255.255.255", isBracketed: false))
    }

    @objc func testProxyEndpointParseErrorsHaveDescriptions() {
        XCTAssertEqual(ProxyEndpointParseError.empty.description, "http_proxy is empty")
        XCTAssertTrue(
            ProxyEndpointParseError.httpsNotSupported.description.contains("https://"))
        XCTAssertTrue(ProxyEndpointParseError.invalid.description.contains("invalid"))
    }

    // MARK: - Session configuration

    @objc func testPublicMakeSessionBuildsProxySession() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let session = ProxyTransportSupport.makeSession(endpoint: endpoint)
        defer { session.finishTasksAndInvalidate() }
        XCTAssertEqual(
            session.configuration.connectionProxyDictionary?["HTTPSProxy"] as? String,
            "proxy.invalid")
    }

    @objc func testProxyConnectionDictionaryEnablesHTTPAndHTTPS() {
        let dictionary = ProxyTransportSupport.connectionProxyDictionary(
            host: "proxy.invalid", port: 8080)
        XCTAssertEqual(dictionary["HTTPEnable"] as? Int, 1)
        XCTAssertEqual(dictionary["HTTPProxy"] as? String, "proxy.invalid")
        XCTAssertEqual(dictionary["HTTPPort"] as? Int, 8080)
        XCTAssertEqual(dictionary["HTTPSEnable"] as? Int, 1)
        XCTAssertEqual(dictionary["HTTPSProxy"] as? String, "proxy.invalid")
        XCTAssertEqual(dictionary["HTTPSPort"] as? Int, 8080)
    }

    @objc func testProxyConfigurationUsesCallerBudgetForIdleAndResource() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let configuration = ProxyTransportSupport.makeConfiguration(
            endpoint: endpoint, requestTimeout: Transcriber.networkRequestTimeout)
        let dictionary = configuration.connectionProxyDictionary
        XCTAssertEqual(dictionary?["HTTPSProxy"] as? String, "proxy.invalid")
        XCTAssertEqual(dictionary?["HTTPSPort"] as? Int, 8080)
        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertEqual(
            configuration.timeoutIntervalForRequest, Transcriber.networkRequestTimeout,
            "dictation's 20 s budget must be the request idle timeout, not 15 s")
        XCTAssertEqual(
            configuration.timeoutIntervalForResource, Transcriber.networkRequestTimeout,
            "the same budget bounds the full task")
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 20)
    }

    @objc func testProxyConfigurationKeepsCallerResourceTimeout() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let configuration = ProxyTransportSupport.makeConfiguration(
            endpoint: endpoint, requestTimeout: 120, resourceTimeout: 300)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 120)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 300)

        let batch = ProxyTransportSupport.makeConfiguration(
            endpoint: endpoint, requestTimeout: 120)
        XCTAssertEqual(
            batch.timeoutIntervalForRequest, 120,
            "batch timeout_seconds must be the idle timeout, not a 15 s CONNECT bound")
        XCTAssertEqual(batch.timeoutIntervalForResource, 120)
    }

    @objc func testRequestTimeoutKeepsCallerBudget() {
        var request = URLRequest(url: URL(string: "https://api.example/v1")!)
        request.timeoutInterval = 120
        XCTAssertEqual(ProxyTransportSupport.requestTimeout(request), 120)
        request.timeoutInterval = 0
        XCTAssertEqual(
            ProxyTransportSupport.requestTimeout(request),
            ProxyTransportSupport.defaultResourceTimeout)
    }

    @objc func testDictationProxySessionUsesBudgetForIdleAndResource() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        var request = URLRequest(url: URL(string: "https://api.example/v1")!)
        request.timeoutInterval = Transcriber.networkRequestTimeout
        let budget = ProxyTransportSupport.requestTimeout(request)
        XCTAssertEqual(budget, Transcriber.networkRequestTimeout)
        XCTAssertEqual(budget, 20, "dictation budget must stay 20 s")

        let session = ProxyTransportSupport.makeSession(
            endpoint: endpoint, delegate: ProxyAuthenticationDelegate(username: "", password: ""),
            requestTimeout: budget)
        defer { session.finishTasksAndInvalidate() }
        XCTAssertEqual(session.configuration.timeoutIntervalForRequest, 20)
        XCTAssertEqual(session.configuration.timeoutIntervalForResource, 20)
    }

    @objc func testProxiedTimeoutKeepsEndpointDescription() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let mapped = Transcriber.proxyRequestError(
            URLError(.timedOut), endpoint: endpoint, proxyAuthenticationChallenged: false)
        guard let urlError = mapped as? URLError else {
            XCTFail("expected URLError, got \(mapped)")
            return
        }
        XCTAssertEqual(urlError.code, .timedOut)
        XCTAssertTrue(ProxyTransportSupport.isProxyFailure(urlError))
        XCTAssertTrue(urlError.localizedDescription.contains("proxy.invalid:8080"))
        let message = Transcriber.timeoutMessage(for: urlError)
        XCTAssertEqual(message, urlError.localizedDescription,
                       "proxied timeout must keep the endpoint-naming message")
        XCTAssertNotEqual(message, Transcriber.sttTimeoutMessage)
    }

    @objc func testDirectTimeoutKeepsGenericMessage() {
        let direct = URLError(.timedOut)
        XCTAssertFalse(ProxyTransportSupport.isProxyFailure(direct))
        XCTAssertEqual(
            Transcriber.timeoutMessage(for: direct), Transcriber.sttTimeoutMessage)
    }

    @objc func testBatchTransportConfiguresProxyDictionary() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let proxyTransport = URLSessionBatchTransport(proxy: endpoint)
        XCTAssertEqual(
            proxyTransport.connectionProxyDictionary?["HTTPSProxy"] as? String,
            "proxy.invalid")
        XCTAssertEqual(
            proxyTransport.connectionProxyDictionary?["HTTPSPort"] as? Int,
            8080)
        XCTAssertEqual(
            proxyTransport.configuredRequestTimeout,
            ProxyTransportSupport.defaultResourceTimeout)
        XCTAssertEqual(
            proxyTransport.configuredResourceTimeout,
            ProxyTransportSupport.defaultResourceTimeout)

        let directTransport = URLSessionBatchTransport()
        XCTAssertNil(directTransport.connectionProxyDictionary)
    }

    @objc func testBatchTransportKeepsConfiguredBatchBudget() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let transport = URLSessionBatchTransport(proxy: endpoint, resourceTimeout: 45)
        XCTAssertEqual(transport.configuredRequestTimeout, 45)
        XCTAssertEqual(transport.configuredResourceTimeout, 45)
    }

    @objc func testBatchTransportSubmitsCallerBudgetUnchanged() {
        BatchResponseURLProtocol.lastRequest = nil
        BatchResponseURLProtocol.status = 200
        BatchResponseURLProtocol.body = Data("ok".utf8)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchResponseURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let transport = URLSessionBatchTransport(
            session: session,
            proxyEndpoint: ProxyEndpoint(host: "proxy.invalid", port: 8080))

        runAsync("testBatchCallerBudget") {
            // The caller's budget (batch timeout_seconds) must reach the origin
            // intact: capping it at 15 s silently dropped slow segments.
            var longBudget = URLRequest(url: URL(string: "https://api.example/v1")!)
            longBudget.timeoutInterval = 120
            _ = try await transport.send(request: longBudget)
            XCTAssertEqual(
                BatchResponseURLProtocol.lastRequest?.timeoutInterval, 120,
                "proxied send must keep the caller's 120 s budget, not cap it at 15 s")

            var shortBudget = URLRequest(url: URL(string: "https://api.example/v2")!)
            shortBudget.timeoutInterval = 5
            _ = try await transport.send(request: shortBudget)
            XCTAssertEqual(
                BatchResponseURLProtocol.lastRequest?.timeoutInterval, 5,
                "a smaller caller budget must be preserved")
        }
        session.finishTasksAndInvalidate()
    }

    @objc func testBatchProxyAuthFailureBecomes407Response() {
        let message = "Proxy authentication failed at proxy.invalid:8080"
        let response = URLSessionBatchTransport.proxyFailureResponse(.authentication(message))
        XCTAssertEqual(response?.status, 407)
        XCTAssertEqual(response?.body, Data(message.utf8), "407 must carry the sanitized message")

        XCTAssertNil(
            URLSessionBatchTransport.proxyFailureResponse(
                .timeout("Proxy connection timed out")))
    }

    @objc func testBatchTunneledOrigin5xxStaysNormalResponse() {
        BatchResponseURLProtocol.status = 503
        BatchResponseURLProtocol.headers = ["Retry-After": "7"]
        BatchResponseURLProtocol.body = Data("bad gateway".utf8)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchResponseURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let transport = URLSessionBatchTransport(
            session: session,
            proxyEndpoint: ProxyEndpoint(host: "proxy.invalid", port: 8080))

        runAsync("testBatchOrigin5xx") {
            let request = URLRequest(url: URL(string: "https://api.example/v1")!)
            let response = try await transport.send(request: request)
            XCTAssertEqual(response.status, 503, "origin 5xx must reach the provider path")
            XCTAssertEqual(response.retryAfterSeconds, 7)
            XCTAssertEqual(response.body, Data("bad gateway".utf8))
        }
        session.finishTasksAndInvalidate()
    }

    @objc func testBatchProxyFailuresKeepDistinctErrorCodes() {
        let timeout = URLSessionBatchTransport.proxyFailureError(
            .timeout("Proxy connection to proxy.invalid:8080 timed out"))
        XCTAssertEqual((timeout as? URLError)?.code, .timedOut)
        XCTAssertTrue(timeout.localizedDescription.contains("proxy.invalid:8080"))

        let tls = URLSessionBatchTransport.proxyFailureError(
            .tls("TLS handshake through proxy proxy.invalid:8080 failed"))
        XCTAssertEqual((tls as? URLError)?.code, .secureConnectionFailed)

        let connection = URLSessionBatchTransport.proxyFailureError(
            .connection("Cannot connect to proxy proxy.invalid:8080"))
        XCTAssertEqual((connection as? URLError)?.code, .cannotConnectToHost)

        let tunnel = URLSessionBatchTransport.proxyFailureError(
            .tunnel("Proxy tunnel failure at proxy.invalid:8080"))
        XCTAssertEqual((tunnel as? URLError)?.code, .cannotConnectToHost)
    }

    @objc func testBatchSessionLevelProxyChallengeBecomes407() {
        // Some Foundation versions deliver the proxy challenge on the session
        // delegate instead of the per-request delegate. That observation must
        // still turn a failed CONNECT into a non-retryable 407.
        BatchResponseURLProtocol.error = NSError(domain: "kCFErrorDomainCFNetwork", code: 310)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchResponseURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let proxyDelegate = ProxyAuthenticationDelegate(username: "alice", password: "secret")
        // Session-level challenge: no task identifier is recorded.
        proxyDelegate.urlSession(session, didReceive: makeProxyChallenge()) { _, _ in }
        XCTAssertTrue(proxyDelegate.didReceiveProxyChallenge)

        let transport = URLSessionBatchTransport(
            session: session,
            proxyEndpoint: ProxyEndpoint(host: "proxy.invalid", port: 8080),
            proxyDelegate: proxyDelegate)

        runAsync("testBatchSessionChallenge") {
            let response = try await transport.send(
                request: URLRequest(url: URL(string: "https://api.example/v1")!))
            XCTAssertEqual(response.status, 407, "a challenged CONNECT must be non-retryable auth")
            let body = String(decoding: response.body, as: UTF8.self)
            XCTAssertTrue(body.contains("proxy.invalid:8080"))
            XCTAssertFalse(body.contains("secret"), "credentials must never leak")
        }
        session.finishTasksAndInvalidate()
        BatchResponseURLProtocol.error = nil
    }

    @objc func testBatchUnchallengedTunnelErrorStaysRetryable() {
        // Control: without an observed challenge the same CFNetwork error is a
        // retryable connection failure, not authentication.
        BatchResponseURLProtocol.error = NSError(domain: "kCFErrorDomainCFNetwork", code: 310)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchResponseURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let transport = URLSessionBatchTransport(
            session: session,
            proxyEndpoint: ProxyEndpoint(host: "proxy.invalid", port: 8080))

        runAsync("testBatchUnchallengedTunnel") {
            do {
                _ = try await transport.send(
                    request: URLRequest(url: URL(string: "https://api.example/v1")!))
                XCTFail("Expected a connection failure")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotConnectToHost)
                XCTAssertTrue(
                    error.localizedDescription.contains("proxy.invalid:8080"),
                    "the connected proxy must still be named")
            }
        }
        session.finishTasksAndInvalidate()
        BatchResponseURLProtocol.error = nil
    }

    // MARK: - Proxy authentication

    @objc func testProxyChallengeAnsweredOnlyWithCredentials() {
        XCTAssertTrue(
            ProxyTransportSupport.shouldAnswerProxyChallenge(
                isProxy: true, hasCredentials: true))
        XCTAssertFalse(
            ProxyTransportSupport.shouldAnswerProxyChallenge(
                isProxy: true, hasCredentials: false))
        XCTAssertFalse(
            ProxyTransportSupport.shouldAnswerProxyChallenge(
                isProxy: false, hasCredentials: true),
            "server auth must not receive proxy credentials")
    }

    @objc func testProxyCredentialOnlyWhenConfigured() {
        XCTAssertNil(
            ProxyTransportSupport.credential(username: "", password: ""),
            "no credentials must not produce an empty Proxy-Authorization")
        let credential = ProxyTransportSupport.credential(
            username: "alice", password: "secret")
        XCTAssertEqual(credential?.user, "alice")
        XCTAssertEqual(credential?.password, "secret")
    }

    private func makeProxyChallenge(previousFailureCount: Int = 0)
        -> URLAuthenticationChallenge
    {
        let space = URLProtectionSpace(
            proxyHost: "proxy.invalid", port: 8080, type: "http",
            realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        return URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil,
            previousFailureCount: previousFailureCount,
            failureResponse: nil, error: nil, sender: ChallengeSender())
    }

    private func makeOriginChallenge() -> URLAuthenticationChallenge {
        let space = URLProtectionSpace(
            host: "api.example", port: 443, protocol: "https",
            realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        return URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
            failureResponse: nil, error: nil, sender: ChallengeSender())
    }

    @objc func testProxyChallengeDelegateUsesCredentialsWhenConfigured() {
        let delegate = ProxyAuthenticationDelegate(username: "alice", password: "secret")
        let task = URLSession.shared.dataTask(with: URL(string: "https://example.invalid")!)
        var disposition: URLSession.AuthChallengeDisposition?
        var credential: URLCredential?
        delegate.urlSession(
            URLSession.shared, task: task, didReceive: makeProxyChallenge()
        ) { result, usedCredential in
            disposition = result
            credential = usedCredential
        }
        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "alice")
        XCTAssertEqual(credential?.password, "secret")
        XCTAssertTrue(delegate.didReceiveProxyChallenge)
        XCTAssertTrue(delegate.didReceiveProxyChallenge(forTaskIdentifier: task.taskIdentifier))
    }

    @objc func testProxyChallengeDelegateDefaultsWithoutCredentials() {
        let delegate = ProxyAuthenticationDelegate(username: "", password: "")
        var disposition: URLSession.AuthChallengeDisposition?
        delegate.urlSession(
            URLSession.shared, didReceive: makeProxyChallenge()
        ) { result, _ in
            disposition = result
        }
        XCTAssertEqual(disposition, .performDefaultHandling)
        XCTAssertTrue(delegate.didReceiveProxyChallenge)
    }

    @objc func testProxyChallengeScopedToChallengedTask() {
        let delegate = ProxyAuthenticationDelegate(username: "alice", password: "secret")
        let challenged = URLSession.shared.dataTask(with: URL(string: "https://one.invalid")!)
        let other = URLSession.shared.dataTask(with: URL(string: "https://two.invalid")!)
        delegate.urlSession(
            URLSession.shared, task: challenged, didReceive: makeProxyChallenge()
        ) { _, _ in }
        XCTAssertTrue(delegate.didReceiveProxyChallenge(forTaskIdentifier: challenged.taskIdentifier))
        XCTAssertFalse(
            delegate.didReceiveProxyChallenge(forTaskIdentifier: other.taskIdentifier),
            "another chunk's challenge must not classify this failure as auth")
        XCTAssertFalse(
            delegate.didReceiveProxyChallenge(forTaskIdentifier: 0),
            "unknown task identifier must not be reported as challenged")
    }

    @objc func testProxyChallengeRejectsRepeatedCredential() {
        let delegate = ProxyAuthenticationDelegate(username: "alice", password: "wrong")
        let task = URLSession.shared.dataTask(with: URL(string: "https://example.invalid")!)
        var disposition: URLSession.AuthChallengeDisposition?
        var credential: URLCredential?
        delegate.urlSession(
            URLSession.shared, task: task,
            didReceive: makeProxyChallenge(previousFailureCount: 1)
        ) { result, usedCredential in
            disposition = result
            credential = usedCredential
        }
        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential, "a rejected credential must never be resubmitted")
        XCTAssertTrue(delegate.didReceiveProxyChallenge(forTaskIdentifier: task.taskIdentifier))
    }

    @objc func testOriginChallengeNeverReceivesProxyCredentials() {
        let delegate = ProxyAuthenticationDelegate(username: "alice", password: "secret")
        let task = URLSession.shared.dataTask(with: URL(string: "https://example.invalid")!)
        var disposition: URLSession.AuthChallengeDisposition?
        var credential: URLCredential?
        delegate.urlSession(
            URLSession.shared, task: task, didReceive: makeOriginChallenge()
        ) { result, usedCredential in
            disposition = result
            credential = usedCredential
        }
        XCTAssertEqual(disposition, .performDefaultHandling)
        XCTAssertNil(credential)
        XCTAssertFalse(delegate.didReceiveProxyChallenge)
        XCTAssertFalse(delegate.didReceiveProxyChallenge(forTaskIdentifier: task.taskIdentifier))
    }

    // MARK: - Error mapping

    @objc func testCannotConnectErrorNamesProxyEndpoint() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let mapped = ProxyTransportSupport.map(
            error: URLError(.cannotConnectToHost), endpoint: endpoint)
        XCTAssertEqual(mapped.code, .cannotConnectToHost)
        XCTAssertTrue(mapped.localizedDescription.contains("proxy.invalid:8080"))
    }

    @objc func testTimeoutPreservesURLErrorCode() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let mapped = ProxyTransportSupport.map(error: URLError(.timedOut), endpoint: endpoint)
        XCTAssertEqual(mapped.code, .timedOut)
    }

    @objc func testTLSFailureReportedSeparatelyAndNamesProxy() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let mapped = ProxyTransportSupport.map(
            error: URLError(.secureConnectionFailed), endpoint: endpoint)
        XCTAssertEqual(mapped.code, .secureConnectionFailed)
        XCTAssertTrue(mapped.localizedDescription.contains("TLS"))
        XCTAssertTrue(mapped.localizedDescription.contains("proxy.invalid:8080"))
    }

    @objc func testErrorMappingNeverIncludesCredentials() {
        let endpoint = ProxyEndpoint(
            host: "proxy.invalid", port: 8080, username: "alice", password: "top-secret")
        let mapped = ProxyTransportSupport.map(
            error: URLError(.cannotConnectToHost), endpoint: endpoint)
        XCTAssertFalse(mapped.localizedDescription.contains("alice"))
        XCTAssertFalse(mapped.localizedDescription.contains("top-secret"))
    }

    @objc func testCFNetworkProxyConnectionFailureNamesProxy() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let error = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: 310,
            userInfo: ["_kCFStreamErrorCodeKey": -2096])
        guard
            let failure = ProxyTransportSupport.failure(
                error: error, endpoint: endpoint, proxyAuthenticationChallenged: false)
        else {
            XCTFail("CFNetwork proxy failure must be classified")
            return
        }
        guard case .connection(let message) = failure else {
            XCTFail("Expected .connection, got \(failure)")
            return
        }
        XCTAssertTrue(message.contains("proxy.invalid:8080"))
    }

    @objc func testCFNetworkProxyTimeoutClassifiedAsTimeout() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let error = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: 310,
            userInfo: ["_kCFStreamErrorCodeKey": -2103])
        guard
            let failure = ProxyTransportSupport.failure(
                error: error, endpoint: endpoint, proxyAuthenticationChallenged: false)
        else {
            XCTFail("CFNetwork proxy timeout must be classified")
            return
        }
        guard case .timeout(let message) = failure else {
            XCTFail("Expected .timeout, got \(failure)")
            return
        }
        XCTAssertTrue(message.contains("proxy.invalid:8080"))
    }

    @objc func testURLErrorProxyFailuresAreClassified() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)

        let auth = ProxyTransportSupport.failure(
            error: URLError(.userAuthenticationRequired), endpoint: endpoint,
            proxyAuthenticationChallenged: false)
        guard case .authentication(let authMessage) = auth else {
            XCTFail("Expected .authentication, got \(String(describing: auth))")
            return
        }
        XCTAssertTrue(authMessage.contains("authentication"))

        let timeout = ProxyTransportSupport.failure(
            error: URLError(.timedOut), endpoint: endpoint,
            proxyAuthenticationChallenged: false)
        guard case .timeout(let timeoutMessage) = timeout else {
            XCTFail("Expected .timeout, got \(String(describing: timeout))")
            return
        }
        XCTAssertTrue(timeoutMessage.contains("proxy.invalid:8080"))

        let tls = ProxyTransportSupport.failure(
            error: URLError(.secureConnectionFailed), endpoint: endpoint,
            proxyAuthenticationChallenged: false)
        guard case .tls(let tlsMessage) = tls else {
            XCTFail("Expected .tls, got \(String(describing: tls))")
            return
        }
        XCTAssertTrue(tlsMessage.contains("TLS"))

        let connection = ProxyTransportSupport.failure(
            error: URLError(.cannotFindHost), endpoint: endpoint,
            proxyAuthenticationChallenged: false)
        guard case .connection(let connectionMessage) = connection else {
            XCTFail("Expected .connection, got \(String(describing: connection))")
            return
        }
        XCTAssertTrue(connectionMessage.contains("proxy.invalid:8080"))
    }

    @objc func testUnrecognizedProxyErrorsStayUnclassified() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        XCTAssertNil(
            ProxyTransportSupport.failure(
                error: URLError(.badURL), endpoint: endpoint,
                proxyAuthenticationChallenged: false))
        XCTAssertNil(
            ProxyTransportSupport.failure(
                error: NSError(domain: "NSCocoaErrorDomain", code: 1), endpoint: endpoint,
                proxyAuthenticationChallenged: false))
        let tunnel = ProxyTransportSupport.failure(
            error: NSError(domain: "kCFErrorDomainCFNetwork", code: 311), endpoint: endpoint,
            proxyAuthenticationChallenged: false)
        guard case .tunnel(let message) = tunnel else {
            XCTFail("Expected .tunnel, got \(String(describing: tunnel))")
            return
        }
        XCTAssertTrue(message.contains("tunnel"))
    }

    @objc func testProxyAuthenticationChallengeClassifiedAsAuthFailure() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let error = NSError(domain: "kCFErrorDomainCFNetwork", code: 310)
        guard
            let failure = ProxyTransportSupport.failure(
                error: error, endpoint: endpoint, proxyAuthenticationChallenged: true)
        else {
            XCTFail("A proxy auth challenge must be classified")
            return
        }
        guard case .authentication(let message) = failure else {
            XCTFail("Expected .authentication, got \(failure)")
            return
        }
        XCTAssertTrue(message.contains("authentication"))
        XCTAssertTrue(message.contains("proxy.invalid:8080"))
        XCTAssertFalse(message.contains("secret"))
    }

    @objc func testBadProxyCredentialsClassifiedAsAuthFailure() {
        let endpoint = ProxyEndpoint(
            host: "proxy.invalid", port: 8080, username: "alice", password: "top-secret")
        let error = NSError(domain: "kCFErrorDomainCFNetwork", code: 307)
        guard
            let failure = ProxyTransportSupport.failure(
                error: error, endpoint: endpoint, proxyAuthenticationChallenged: false)
        else {
            XCTFail("Bad proxy credentials must be classified")
            return
        }
        guard case .authentication(let message) = failure else {
            XCTFail("Expected .authentication, got \(failure)")
            return
        }
        XCTAssertFalse(message.contains("alice"))
        XCTAssertFalse(message.contains("top-secret"))
    }

    @objc func testProxyRequestErrorKeepsAuthDistinct() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let error = NSError(domain: "kCFErrorDomainCFNetwork", code: 310)
        let mapped = Transcriber.proxyRequestError(
            error, endpoint: endpoint, proxyAuthenticationChallenged: true)
        guard let transcribeError = mapped as? TranscribeError,
            case .http(let code, let message) = transcribeError
        else {
            XCTFail("Expected TranscribeError.http(407), got \(mapped)")
            return
        }
        XCTAssertEqual(code, 407)
        XCTAssertTrue(message.contains("authentication"))
    }

    @objc func testProxyRequestErrorKeepsTimeoutCode() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        let error = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: 310,
            userInfo: ["_kCFStreamErrorCodeKey": -2103])
        let mapped = Transcriber.proxyRequestError(
            error, endpoint: endpoint, proxyAuthenticationChallenged: false)
        XCTAssertEqual((mapped as? URLError)?.code, .timedOut)
        XCTAssertTrue(mapped.localizedDescription.contains("proxy.invalid:8080"))
    }

    @objc func testProxyResponseErrorsAreDistinct() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        guard
            let auth = Transcriber.proxyResponseError(
                status: 407, endpoint: endpoint, proxyChallengeObserved: true)
        else {
            XCTFail("A challenged 407 must map to an error")
            return
        }
        guard case .http(let code, let message) = auth else {
            XCTFail("407 must stay an HTTP error, got \(auth)")
            return
        }
        XCTAssertEqual(code, 407)
        XCTAssertTrue(message.contains("authentication"))

        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 407, endpoint: endpoint, proxyChallengeObserved: false),
            "an origin 407 without a proxy challenge must not be relabeled")
        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 502, endpoint: endpoint, proxyChallengeObserved: false),
            "origin 5xx is a provider error, not a proxy tunnel failure")
        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 502, endpoint: endpoint, proxyChallengeObserved: true))
        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 500, endpoint: endpoint, proxyChallengeObserved: false))
        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 200, endpoint: endpoint, proxyChallengeObserved: true))
        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 400, endpoint: endpoint, proxyChallengeObserved: false))
        XCTAssertNil(
            Transcriber.proxyResponseError(
                status: 429, endpoint: endpoint, proxyChallengeObserved: false))
    }

    @objc func testPreTunnelProxyFailureIsClassifiedAsTunnelFailure() {
        let endpoint = ProxyEndpoint(host: "proxy.invalid", port: 8080)
        // CFNetwork reports a proxy answering CONNECT with a non-2xx status as
        // a tunnel/connection error before any HTTP response exists.
        let error = NSError(domain: "kCFErrorDomainCFNetwork", code: 311)
        guard
            let failure = ProxyTransportSupport.failure(
                error: error, endpoint: endpoint, proxyAuthenticationChallenged: false)
        else {
            XCTFail("A pre-tunnel proxy failure must be classified")
            return
        }
        guard case .tunnel(let message) = failure else {
            XCTFail("Expected .tunnel, got \(failure)")
            return
        }
        XCTAssertTrue(message.contains("tunnel"))
        XCTAssertTrue(message.contains("proxy.invalid:8080"))

        let mapped = Transcriber.proxyRequestError(
            error, endpoint: endpoint, proxyAuthenticationChallenged: false)
        XCTAssertEqual((mapped as? URLError)?.code, .cannotConnectToHost)
        XCTAssertTrue(mapped.localizedDescription.contains("tunnel"))
    }

    // MARK: - Transcriber behaviour

    private func makeProxyTranscriber(
        transport: ProxyMockTransport, httpProxy: String = "proxy.invalid:8080",
        proxyUser: String = "", proxyPassword: String = ""
    ) -> Transcriber {
        Transcriber(
            baseURL: "https://api.example/v1/audio/transcriptions",
            model: "gigaam-v3",
            apiKey: "test-key",
            transport: transport,
            transportKind: "proxy",
            networkChecker: { true },
            httpProxy: httpProxy,
            proxyUser: proxyUser,
            proxyPassword: proxyPassword,
            adapterID: "gigaam",
            retrySleep: { _ in }
        )
    }

    @objc func testProxyTransportDoesNotRewriteURL() {
        let transport = ProxyMockTransport(status: 200, body: Data(#"{"text":"ok"}"#.utf8))
        let transcriber = makeProxyTranscriber(
            transport: transport, proxyUser: "alice", proxyPassword: "secret")

        runAsync("testProxyNoRewrite") {
            let result = try await transcriber.transcribe(wav: self.wavData)
            XCTAssertEqual(result.text, "ok")
            guard let request = transport.lastRequest else {
                XCTFail("No STT request captured")
                return
            }
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://api.example/v1/audio/transcriptions",
                "proxy transport must not rewrite the target URL")
            XCTAssertNil(
                request.value(forHTTPHeaderField: "Proxy-Authorization"),
                "CONNECT proxy auth is answered by the session delegate, not a header")
        }
        XCTAssertEqual(transport.requestCount, 1)
    }

    @objc func testProxyTransportFailsClosedWithoutRequest() {
        for proxy in ["", "https://proxy.example.com:8080", "not-a-proxy"] {
            let transport = ProxyMockTransport(status: 200, body: Data(#"{"text":"ok"}"#.utf8))
            let transcriber = makeProxyTranscriber(transport: transport, httpProxy: proxy)
            runAsync("testProxyFailClosed-\(proxy)") {
                do {
                    _ = try await transcriber.transcribe(wav: self.wavData)
                    XCTFail("Expected proxy configuration error for \(proxy)")
                } catch let error as TranscribeError {
                    guard case .invalidResponse(let message) = error else {
                        XCTFail("Expected .invalidResponse for \(proxy), got \(error)")
                        return
                    }
                    XCTAssertTrue(message.contains("http_proxy"))
                }
            }
            XCTAssertEqual(
                transport.requestCount, 0,
                "invalid proxy must fail before any request (proxy=\(proxy))")
        }
    }

    private func makeStubbedProxyTranscriber(
    onDelegate: ((ProxyAuthenticationDelegate) -> Void)? = nil
  ) -> Transcriber {
    let transcriber = Transcriber(
      baseURL: "https://api.example/v1/audio/transcriptions",
      model: "gigaam-v3",
      apiKey: "test-key",
      transportKind: "proxy",
      networkChecker: { true },
      httpProxy: "proxy.invalid:8080",
      proxyUser: "alice",
      proxyPassword: "secret",
      adapterID: "gigaam",
      retrySleep: { _ in }
    )
    transcriber.proxySessionFactory = { _, delegate, _ in
      onDelegate?(delegate)
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [ProxyStubURLProtocol.self]
      return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }
    return transcriber
  }

  private func proxyTestRequest(timeout: TimeInterval = 20) -> URLRequest {
    var request = URLRequest(url: URL(string: "https://api.example/v1/audio/transcriptions")!)
    request.httpMethod = "POST"
    request.timeoutInterval = timeout
    return request
  }

  private func resetProxyStub(
    status: Int = 200, body: Data = Data(), error: Error? = nil
  ) {
    ProxyStubURLProtocol.status = status
    ProxyStubURLProtocol.headers = [:]
    ProxyStubURLProtocol.body = body
    ProxyStubURLProtocol.error = error
    ProxyStubURLProtocol.lastRequest = nil
    ProxyStubURLProtocol.delay = 0
  }

  @objc func testProxiedSendSucceedsThroughForwardProxy() {
    resetProxyStub(
      status: 200, body: Data(#"{"text":"hello"}"#.utf8))
    ProxyStubURLProtocol.headers = ["Content-Type": "application/json"]
    var captured: ProxyAuthenticationDelegate?
    let transcriber = makeStubbedProxyTranscriber { captured = $0 }

    runAsync("testProxiedSendSuccess") {
      let response = try await transcriber.sendForTesting(request: self.proxyTestRequest())
      XCTAssertEqual(response.status, 200)
      XCTAssertEqual(response.body, Data(#"{"text":"hello"}"#.utf8))
      XCTAssertEqual(response.headers["Content-Type"], "application/json")
    }
    XCTAssertNotNil(captured, "the proxied branch must create a challenge delegate")
    XCTAssertEqual(
      ProxyStubURLProtocol.lastRequest?.url?.absoluteString,
      "https://api.example/v1/audio/transcriptions",
      "the CONNECT proxy must not rewrite the request URL")
    XCTAssertEqual(
      ProxyStubURLProtocol.lastRequest?.timeoutInterval,
      Transcriber.networkRequestTimeout,
      "the proxied request must keep the caller's 20 s budget")
  }

  @objc func testProxiedSendWaitsForSlowOriginBeyondOldConnectBound() {
    // Regression: the session idle timer used to be a hard 15 s CONNECT bound,
    // so an origin answering at 16 s failed with -1001 even though the caller
    // allowed 18 s. The request idle timeout must equal the caller budget.
    resetProxyStub(status: 200, body: Data(#"{"text":"slow"}"#.utf8))
    ProxyStubURLProtocol.delay = 16
    let transcriber = makeStubbedProxyTranscriber()
    var capturedBudget: TimeInterval?
    transcriber.proxySessionFactory = { endpoint, delegate, budget in
      capturedBudget = budget
      let configuration = ProxyTransportSupport.makeConfiguration(
        endpoint: endpoint, requestTimeout: budget)
      configuration.protocolClasses = [ProxyStubURLProtocol.self]
      return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    runAsync("testProxiedSlowOrigin", timeout: 25) {
      let response = try await transcriber.sendForTesting(
        request: self.proxyTestRequest(timeout: 18))
      XCTAssertEqual(response.status, 200)
      XCTAssertEqual(response.body, Data(#"{"text":"slow"}"#.utf8))
    }
    XCTAssertEqual(capturedBudget, 18, "the session factory must receive the caller budget")
    XCTAssertEqual(
      ProxyStubURLProtocol.lastRequest?.timeoutInterval, 18,
      "the origin must be allowed the full 18 s caller budget")
  }

  @objc func testProxiedSendHonorsScaledBudgetNotFixedBound() {
    // Scaled-down companion to the 16 s regression: a 3 s budget must be the
    // idle timeout and an origin answering at 2 s must succeed.
    resetProxyStub(status: 200, body: Data(#"{"text":"ok"}"#.utf8))
    ProxyStubURLProtocol.delay = 2
    let transcriber = makeStubbedProxyTranscriber()
    var capturedBudget: TimeInterval?
    transcriber.proxySessionFactory = { endpoint, delegate, budget in
      capturedBudget = budget
      let configuration = ProxyTransportSupport.makeConfiguration(
        endpoint: endpoint, requestTimeout: budget)
      configuration.protocolClasses = [ProxyStubURLProtocol.self]
      return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    runAsync("testProxiedScaledBudget", timeout: 10) {
      let response = try await transcriber.sendForTesting(
        request: self.proxyTestRequest(timeout: 3))
      XCTAssertEqual(response.status, 200)
    }
    XCTAssertEqual(capturedBudget, 3, "the session factory must receive the caller budget")
    XCTAssertEqual(ProxyStubURLProtocol.lastRequest?.timeoutInterval, 3)
  }

  @objc func testProxied407WithObservedChallengeIsAuthenticationFailure() {
    resetProxyStub(status: 407, body: Data("proxy says 407".utf8))
    let request = proxyTestRequest()
    let transcriber = makeStubbedProxyTranscriber { delegate in
      // Record the challenge on the real delegate the send will use; the
      // factory is invoked when the proxied send starts.
      delegate.urlSession(
        URLSession.shared,
        task: URLSession.shared.dataTask(with: request),
        didReceive: self.makeProxyChallenge()
      ) { _, _ in }
    }

    runAsync("testProxied407") {
      do {
        _ = try await transcriber.sendForTesting(request: request)
        XCTFail("A challenged 407 must be a proxy-authentication failure")
      } catch let error as TranscribeError {
        guard case .http(let code, let message) = error else {
          XCTFail("Expected .http(407), got \(error)")
          return
        }
        XCTAssertEqual(code, 407)
        XCTAssertTrue(message.contains("proxy.invalid:8080"))
        XCTAssertFalse(message.contains("secret"), "credentials must never leak")
      }
    }
  }

  @objc func testProxiedSendMapsTunnelErrorToAuthenticationWhenChallenged() {
    // A failed CONNECT is reported by CFNetwork as error 310, which alone
    // looks like a retryable connection error; the observed challenge must
    // reclassify it as authentication.
    resetProxyStub(error: NSError(domain: "kCFErrorDomainCFNetwork", code: 310))
    let request = proxyTestRequest()
    let transcriber = makeStubbedProxyTranscriber { delegate in
      delegate.urlSession(
        URLSession.shared,
        task: URLSession.shared.dataTask(with: request),
        didReceive: self.makeProxyChallenge()
      ) { _, _ in }
    }

    runAsync("testProxiedTunnelAuth") {
      do {
        _ = try await transcriber.sendForTesting(request: request)
        XCTFail("Expected proxy authentication failure")
      } catch let error as TranscribeError {
        guard case .http(let code, let message) = error else {
          XCTFail("Expected .http(407), got \(error)")
          return
        }
        XCTAssertEqual(code, 407)
        XCTAssertTrue(message.contains("authentication"))
      }
    }
  }

  @objc func testProxiedTimeoutKeepsEndpointAndCode() {
    resetProxyStub(error: URLError(.timedOut))
    let transcriber = makeStubbedProxyTranscriber()
    runAsync("testProxiedTimeout") {
      do {
        _ = try await transcriber.sendForTesting(request: self.proxyTestRequest())
        XCTFail("Expected a timeout")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .timedOut)
        XCTAssertTrue(ProxyTransportSupport.isProxyFailure(error))
        XCTAssertTrue(error.localizedDescription.contains("proxy.invalid:8080"))
      }
    }
  }

  @objc func testProxiedTLSErrorKeepsEndpointAndCode() {
    resetProxyStub(error: URLError(.secureConnectionFailed))
    let transcriber = makeStubbedProxyTranscriber()
    runAsync("testProxiedTLS") {
      do {
        _ = try await transcriber.sendForTesting(request: self.proxyTestRequest())
        XCTFail("Expected a TLS failure")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .secureConnectionFailed)
        XCTAssertTrue(ProxyTransportSupport.isProxyFailure(error))
        XCTAssertTrue(error.localizedDescription.contains("proxy.invalid:8080"))
      }
    }
  }

  @objc func testProxiedConnectionErrorKeepsEndpointAndCode() {
    resetProxyStub(error: URLError(.cannotConnectToHost))
    let transcriber = makeStubbedProxyTranscriber()
    runAsync("testProxiedConnect") {
      do {
        _ = try await transcriber.sendForTesting(request: self.proxyTestRequest())
        XCTFail("Expected a connection failure")
      } catch let error as URLError {
        XCTAssertEqual(error.code, .cannotConnectToHost)
        XCTAssertTrue(ProxyTransportSupport.isProxyFailure(error))
        XCTAssertTrue(error.localizedDescription.contains("proxy.invalid:8080"))
      }
    }
  }

  @objc func testOrigin407IsNotRelabeledAsProxyAuthFailure() {
        // An injected transport cannot observe a proxy challenge, so a 407
        // from it is an origin response: it must keep the provider body and
        // must not be relabeled as proxy authentication.
        let transport = ProxyMockTransport(status: 407, body: Data("origin auth required".utf8))
        let transcriber = makeProxyTranscriber(transport: transport)

        runAsync("testOrigin407") {
            do {
                _ = try await transcriber.transcribe(wav: self.wavData)
                XCTFail("Expected HTTP 407")
            } catch let error as TranscribeError {
                guard case .http(let code, let message) = error else {
                    XCTFail("Expected .http(407), got \(error)")
                    return
                }
                XCTAssertEqual(code, 407)
                XCTAssertEqual(message, "origin auth required")
                XCTAssertFalse(message.contains("Proxy authentication failed"))
            }
        }
        XCTAssertEqual(transport.requestCount, 1, "407 is not retryable")
    }

    // MARK: - Effective proxy selection (CLI batch / inheritance)

    @objc func testProxySelectionInheritsRootProxyForEmptyProvider() throws {
        let config = try AppConfig.parse(
            """
            transport = "proxy"
            http_proxy = "proxy.invalid:8080"
            proxy_user = "root-user"
            proxy_password = "root-pass"

            [providers.secondary]
            base_url = "https://api.example/v1"
            model = "m"
            api_key = "k"
            """)
        let provider = config.providers[0]
        XCTAssertTrue(ProxySelection.isProxy(for: provider, config: config))
        XCTAssertEqual(
            ProxySelection.transportKind(for: provider, config: config), "proxy",
            "an empty section transport must inherit the effective root")
        let endpoint = try ProxySelection.endpoint(for: provider, config: config)
        XCTAssertEqual(endpoint?.host, "proxy.invalid")
        XCTAssertEqual(endpoint?.port, 8080)
        XCTAssertEqual(endpoint?.username, "root-user")
        XCTAssertEqual(endpoint?.password, "root-pass")
    }

    @objc func testProxySelectionKeepsExplicitProviderOverride() throws {
        let config = try AppConfig.parse(
            """
            transport = "proxy"
            http_proxy = "root.invalid:8080"

            [providers.direct]
            base_url = "https://api.example/v1"
            model = "m"
            api_key = "k"
            transport = "direct"
            """)
        let provider = config.providers[0]
        XCTAssertFalse(ProxySelection.isProxy(for: provider, config: config))
        let endpoint = try ProxySelection.endpoint(for: provider, config: config)
        XCTAssertNil(endpoint)
    }

    @objc func testProxySelectionFailsClosedWithoutProxySettings() {
        var config = AppConfig.defaults
        config.transport = "proxy"
        config.httpProxy = ""
        let provider = AppConfig.Provider(
            id: "p", name: "P", baseURL: "https://api.example/v1", model: "m",
            apiKey: "k", apiKeyFile: nil, proxyKey: "")
        XCTAssertThrowsError(try ProxySelection.endpoint(for: provider, config: config)) {
            error in
            XCTAssertEqual(error as? ProxyEndpointParseError, .empty)
        }
    }

    @objc func testProxySelectionDrivesBatchTransportSelection() throws {
        let config = try AppConfig.parse(
            """
            transport = "proxy"
            http_proxy = "proxy.invalid:8080"

            [providers.secondary]
            base_url = "https://api.example/v1"
            model = "m"
            api_key = "k"
            """)
        let provider = config.providers[0]
        let endpoint = try ProxySelection.endpoint(for: provider, config: config)
        guard let endpoint else {
            XCTFail("effective proxy endpoint must be selected")
            return
        }
        let proxyTransport = URLSessionBatchTransport(proxy: endpoint)
        XCTAssertEqual(
            proxyTransport.connectionProxyDictionary?["HTTPSProxy"] as? String,
            "proxy.invalid")
        XCTAssertNil(URLSessionBatchTransport().connectionProxyDictionary)
    }
}
