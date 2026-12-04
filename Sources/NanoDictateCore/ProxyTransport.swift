import Foundation

// MARK: - ProxyEndpoint

/// Parsed forward-proxy endpoint for `transport = "proxy"`.
///
/// Accepted `http_proxy` forms are `host:port` and `http://host:port`
/// (optionally with `user:pass@` userinfo). `https://` is rejected: the
/// forward-proxy transport only establishes a plain CONNECT tunnel, so a TLS
/// proxy URL would imply a security level the implementation does not provide.
/// Credentials from the config (`proxy_user`/`proxy_password`) take precedence
/// over userinfo embedded in `http_proxy`. The display name never contains
/// credentials, so it is safe for logs and error text.
public struct ProxyEndpoint: Equatable {
  public let host: String
  public let port: Int
  public let username: String
  public let password: String

  public init(host: String, port: Int, username: String = "", password: String = "") {
    self.host = host
    self.port = port
    self.username = username
    self.password = password
  }

  /// Redacted `host:port` form (never includes credentials).
  public var displayName: String {
    if host.contains(":") {
      return "[\(host)]:\(port)"
    }
    return "\(host):\(port)"
  }

  public var hasCredentials: Bool {
    !username.isEmpty || !password.isEmpty
  }

  /// Parse an `http_proxy` value for the forward-proxy transport.
  /// Throws a distinct error for empty, `https://` and malformed values so
  /// callers can surface a human-readable fail-closed message.
  public static func parse(
    _ raw: String, username: String = "", password: String = ""
  ) throws -> ProxyEndpoint {
    var value = raw.trimmingCharacters(in: .whitespaces)
    guard !value.isEmpty else {
      throw ProxyEndpointParseError.empty
    }
    let lowercased = value.lowercased()
    if lowercased.hasPrefix("https://") {
      throw ProxyEndpointParseError.httpsNotSupported
    }
    if lowercased.hasPrefix("http://") {
      value = String(value.dropFirst("http://".count))
    } else if value.contains("://") {
      throw ProxyEndpointParseError.invalid
    }
    while value.hasSuffix("/") {
      value.removeLast()
    }
    guard !value.isEmpty, !value.contains("/") else {
      throw ProxyEndpointParseError.invalid
    }

    // Optional userinfo. Explicit config credentials win over userinfo.
    var embeddedUser = ""
    var embeddedPassword = ""
    if let atIndex = value.lastIndex(of: "@") {
      let userInfo = String(value[..<atIndex])
      value = String(value[value.index(after: atIndex)...])
      let parts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      if let first = parts.first {
        embeddedUser = String(first).removingPercentEncoding ?? String(first)
      }
      if parts.count > 1 {
        embeddedPassword = String(parts[1]).removingPercentEncoding ?? String(parts[1])
      }
    }

    let host: String
    let portText: String
    let isBracketedHost: Bool
    if value.hasPrefix("[") {
      // IPv6 literal: [2001:db8::1]:8080
      isBracketedHost = true
      guard let close = value.firstIndex(of: "]") else {
        throw ProxyEndpointParseError.invalid
      }
      host = String(value[value.index(after: value.startIndex)..<close])
      let afterClose = value.index(after: close)
      guard afterClose < value.endIndex, value[afterClose] == ":" else {
        throw ProxyEndpointParseError.invalid
      }
      portText = String(value[value.index(after: afterClose)...])
    } else {
      isBracketedHost = false
      guard let colon = value.lastIndex(of: ":") else {
        throw ProxyEndpointParseError.invalid
      }
      host = String(value[..<colon])
      portText = String(value[value.index(after: colon)...])
      guard !host.contains(":") else {
        throw ProxyEndpointParseError.invalid
      }
    }
    // A fully-qualified DNS name may carry a single trailing dot
    // (`proxy.example.com.`). It is valid per DNS rules, so accept it and
    // store the canonical form without the dot.
    var canonicalHost = host
    if !isBracketedHost, canonicalHost.hasSuffix(".") {
      // At most one trailing dot. `isValidHost` also strips one, so without
      // this guard `host..` would lose a dot here and another there and be
      // accepted as `host`.
      guard !canonicalHost.hasSuffix("..") else {
        throw ProxyEndpointParseError.invalid
      }
      canonicalHost.removeLast()
    }
    // Ports are unsigned decimal digits only: `Int("+8080")` would otherwise
    // accept a signed value that no proxy URL ever contains.
    guard
      !canonicalHost.isEmpty, Self.isValidHost(canonicalHost, isBracketed: isBracketedHost),
      !portText.isEmpty, portText.allSatisfy(\.isNumber),
      let port = Int(portText), (1...65535).contains(port)
    else {
      throw ProxyEndpointParseError.invalid
    }
    return ProxyEndpoint(
      host: canonicalHost,
      port: port,
      username: username.isEmpty ? embeddedUser : username,
      password: password.isEmpty ? embeddedPassword : password
    )
  }

  /// Reject malformed authorities at parse time. A bracketed host must be a
  /// structurally valid IPv6 literal (including the embedded-IPv4 form); an
  /// unbracketed host must be a DNS name or IPv4 address with valid label
  /// shape (no empty labels, no leading/trailing hyphen, length limits).
  /// Spaces and other punctuation fail closed instead of reaching
  /// `AppConfig`.
  static func isValidHost(_ host: String, isBracketed: Bool) -> Bool {
    if isBracketed {
      return isValidIPv6Literal(host)
    }
    // Trailing dot = fully-qualified DNS name; valid, validated without it.
    var host = host
    if host.hasSuffix(".") {
      host.removeLast()
    }
    guard !host.isEmpty, host.count <= 253 else { return false }
    // Dotted-quad: validate the octet range instead of accepting arbitrary
    // digit labels ("999.1.1.1" is not a host).
    if host.allSatisfy({ $0.isNumber || $0 == "." }) {
      return isValidIPv4Literal(host)
    }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.isEmpty else { return false }
    for label in labels {
      guard (1...63).contains(label.count) else { return false }
      guard label.first != "-", label.last != "-" else { return false }
      let allowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
      guard label.rangeOfCharacter(from: allowed.inverted) == nil else { return false }
    }
    return true
  }

  /// Dotted-quad IPv4 literal: exactly four decimal octets in 0...255.
  static func isValidIPv4Literal(_ host: String) -> Bool {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    for part in parts {
      guard (1...3).contains(part.count), part.allSatisfy({ $0.isNumber }),
        let value = Int(part), (0...255).contains(value)
      else { return false }
    }
    return true
  }

  /// Structurally valid IPv6 literal: hex groups (1...4 digits) separated by
  /// single colons, at most one `::` compression, at most 8 groups, and an
  /// optional embedded IPv4 tail (which counts as two groups).
  static func isValidIPv6Literal(_ host: String) -> Bool {
    guard host.contains(":") else { return false }
    let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:.")
    guard host.rangeOfCharacter(from: allowed.inverted) == nil else { return false }

    // Normalize an embedded IPv4 tail to two hex groups so the group-count
    // rules stay uniform: `::ffff:192.168.0.1` -> `::ffff:0:0`.
    var text = host
    if let lastColon = text.lastIndex(of: ":") {
      let tail = String(text[text.index(after: lastColon)...])
      if tail.contains(".") {
        guard isValidIPv4Literal(tail) else { return false }
        text = String(text[...lastColon]) + "0:0"
      }
    }

    let compressedParts = text.components(separatedBy: "::")
    guard compressedParts.count <= 2 else { return false }
    func groups(_ value: String) -> [String] {
      value.isEmpty
        ? [] : value.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    }
    let left = groups(compressedParts[0])
    let right = compressedParts.count == 2 ? groups(compressedParts[1]) : []
    guard
      left.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy(\.isHexDigit) }),
      right.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy(\.isHexDigit) })
    else { return false }
    let total = left.count + right.count
    if compressedParts.count == 2 {
      // `::` compresses at least one group, so the explicit groups must be
      // fewer than eight and the compression must not be empty-invalid.
      return total < 8
    }
    return total == 8
  }
}

public enum ProxyEndpointParseError: Error, Equatable {
  case empty
  case httpsNotSupported
  case invalid
}

/// Classified failure of a forward-proxy request. Each case carries a
/// human-readable message naming the redacted proxy endpoint; credentials are
/// never part of it. `authentication` is reported separately from network
/// failures so a 407/wrong-password never looks like a transient outage.
enum ProxyFailure: Equatable {
  case authentication(String)
  case timeout(String)
  case tls(String)
  case connection(String)
  case tunnel(String)
}

extension ProxyEndpointParseError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .empty:
      return "http_proxy is empty"
    case .httpsNotSupported:
      return "https:// http_proxy is not supported; use host:port or http://host:port"
    case .invalid:
      return "http_proxy is invalid; use host:port or http://host:port"
    }
  }
}

// MARK: - ProxyTransportSupport

/// Shared networking primitives for the forward-proxy transport
/// (`transport = "proxy"`): CONNECT tunnel configuration, proxy-auth
/// challenge handling and human-readable fail-closed error mapping.
///
/// Both the regular `Transcriber` path and the batch path use this type so
/// their proxy behaviour cannot drift.
public enum ProxyTransportSupport {
  /// `userInfo` marker set on every `URLError` produced from a classified
  /// proxy failure. Callers use it to keep the endpoint-naming description
  /// (e.g. a proxied dictation timeout) instead of replacing it with a
  /// generic message.
  public static let failureUserInfoKey = "NanoDictateProxyFailure"

  /// True when the error came from `failure(error:endpoint:...)` mapping
  /// rather than the origin/direct network path.
  public static func isProxyFailure(_ error: Error) -> Bool {
    (error as NSError).userInfo[failureUserInfoKey] != nil
  }

  /// `userInfo` for a mapped proxy failure: localized message plus the
  /// marker. Keeps the original `URLError.Code` (timeout/TLS/connect) intact.
  static func failureUserInfo(_ message: String) -> [String: Any] {
    [NSLocalizedDescriptionKey: message, failureUserInfoKey: true]
  }
  /// Default full-transfer budget (seconds) for callers that leave
  /// `URLRequest.timeoutInterval` unset. A proxied request is otherwise
  /// bounded by the caller's own budget (dictation 20 s, batch
  /// `timeout_seconds`), never by a separate CONNECT constant.
  public static let defaultResourceTimeout: TimeInterval = 600

  /// `connectionProxyDictionary` enabling HTTP and HTTPS CONNECT through the
  /// same endpoint. The request URL is never rewritten for this transport.
  public static func connectionProxyDictionary(host: String, port: Int) -> [AnyHashable: Any] {
    [
      "HTTPEnable": 1,
      "HTTPProxy": host,
      "HTTPPort": port,
      "HTTPSEnable": 1,
      "HTTPSProxy": host,
      "HTTPSPort": port,
    ]
  }

  /// URLSession configuration with the CONNECT proxy dictionary and the
  /// caller's transfer budget. `timeoutIntervalForRequest` is an IDLE timer
  /// for the whole task, not a CONNECT-only timer: capping it below the
  /// budget would silently truncate a slow-but-connected origin (a 15 s cap
  /// turned a 20 s dictation budget into 15 s and a 120 s batch chunk into
  /// 15 s). Both limits therefore use the caller budget, so the task stays
  /// bounded without cutting off a connected request that is still making
  /// progress. `waitsForConnectivity` is disabled so an unreachable proxy
  /// fails fast instead of waiting for a route.
  public static func makeConfiguration(
    endpoint: ProxyEndpoint,
    requestTimeout: TimeInterval,
    resourceTimeout: TimeInterval? = nil
  ) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = connectionProxyDictionary(
      host: endpoint.host, port: endpoint.port)
    let idle = requestTimeout > 0 ? requestTimeout : defaultResourceTimeout
    configuration.timeoutIntervalForRequest = idle
    configuration.timeoutIntervalForResource = max(resourceTimeout ?? idle, idle)
    configuration.waitsForConnectivity = false
    return configuration
  }

  /// Request budget to submit to a proxied session: the caller's own budget
  /// when set, otherwise `defaultResourceTimeout`. Used for both the session's
  /// idle limit and its full-transfer limit — a proxied request must never be
  /// truncated below the budget the caller is willing to wait.
  public static func requestTimeout(_ request: URLRequest) -> TimeInterval {
    request.timeoutInterval > 0 ? request.timeoutInterval : defaultResourceTimeout
  }

  /// URLSession with the proxy configuration and a delegate that answers
  /// proxy authentication challenges only when credentials are set.
  public static func makeSession(endpoint: ProxyEndpoint) -> URLSession {
    let delegate = ProxyAuthenticationDelegate(
      username: endpoint.username, password: endpoint.password)
    return makeSession(
      endpoint: endpoint, delegate: delegate, requestTimeout: defaultResourceTimeout)
  }

  /// Same as `makeSession(endpoint:)`, but lets the caller keep the delegate
  /// to observe whether the proxy requested authentication, and pass the
  /// caller's own transfer budget (`requestTimeout`).
  static func makeSession(
    endpoint: ProxyEndpoint, delegate: ProxyAuthenticationDelegate,
    requestTimeout: TimeInterval, resourceTimeout: TimeInterval? = nil
  ) -> URLSession {
    URLSession(
      configuration: makeConfiguration(
        endpoint: endpoint, requestTimeout: requestTimeout,
        resourceTimeout: resourceTimeout),
      delegate: delegate,
      delegateQueue: nil
    )
  }

  /// Pure decision used by the delegate: answer a proxy challenge only when
  /// it is a proxy challenge and credentials exist. Never answers server auth.
  public static func shouldAnswerProxyChallenge(isProxy: Bool, hasCredentials: Bool) -> Bool {
    isProxy && hasCredentials
  }

  /// Basic credential for a proxy challenge; nil when no credentials are
  /// configured (so URLSession never sends an empty `Proxy-Authorization`).
  static func credential(username: String, password: String) -> URLCredential? {
    guard !username.isEmpty || !password.isEmpty else { return nil }
    return URLCredential(user: username, password: password, persistence: .forSession)
  }

  /// Map a URLSession error to a message naming the proxy endpoint while
  /// preserving the original `URLError.Code` (timeout stays `.timedOut`,
  /// TLS failure stays `.secureConnectionFailed`). Credentials never appear.
  static func map(error: URLError, endpoint: ProxyEndpoint) -> URLError {
    switch error.code {
    case .cannotConnectToHost, .cannotFindHost:
      return URLError(
        error.code,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Cannot connect to proxy \(endpoint.displayName): \(error.localizedDescription)"
        ])
    case .secureConnectionFailed, .serverCertificateUntrusted,
      .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid:
      return URLError(
        error.code,
        userInfo: [
          NSLocalizedDescriptionKey:
            "TLS handshake through proxy \(endpoint.displayName) failed: "
            + error.localizedDescription
        ])
    default:
      return error
    }
  }

  /// Human-readable proxy-auth failure. Shared by response-based (HTTP 407)
  /// and error-based detection so both report the same distinct message.
  static func authenticationMessage(endpoint: ProxyEndpoint) -> String {
    "Proxy authentication failed at \(endpoint.displayName) "
      + "(HTTP 407 Proxy Authentication Required)"
  }

  /// Classify an error thrown by a proxied `URLSession` request. On Apple
  /// platforms a failed CONNECT is often surfaced as a CFNetwork error rather
  /// than a `URLError`, so matching only `URLError` would hide the proxy name
  /// and make 407 look like a transient outage. `proxyAuthenticationChallenged`
  /// is the session delegate's observation that the proxy asked for
  /// credentials (the reliable 407 signal; CFNetwork reports the CONNECT
  /// failure as error 310 without the status line).
  static func failure(
    error: Error, endpoint: ProxyEndpoint, proxyAuthenticationChallenged: Bool
  ) -> ProxyFailure? {
    let displayName = endpoint.displayName
    if let urlError = error as? URLError {
      switch urlError.code {
      case .userAuthenticationRequired, .userCancelledAuthentication:
        return .authentication(authenticationMessage(endpoint: endpoint))
      case .timedOut:
        return .timeout(
          "Proxy connection to \(displayName) timed out: \(urlError.localizedDescription)")
      case .secureConnectionFailed, .serverCertificateUntrusted,
        .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid:
        return .tls(map(error: urlError, endpoint: endpoint).localizedDescription)
      case .cannotConnectToHost, .cannotFindHost:
        return .connection(map(error: urlError, endpoint: endpoint).localizedDescription)
      default:
        break
      }
    }
    let nsError = error as NSError
    guard nsError.domain == "kCFErrorDomainCFNetwork" else { return nil }
    if proxyAuthenticationChallenged || nsError.code == 307 {
      return .authentication(authenticationMessage(endpoint: endpoint))
    }
    // CFNetwork surfaces a CONNECT timeout as a stream error, not always as
    // `URLError.timedOut`: the stream code carried in `_kCFStreamErrorCodeKey`
    // is a heuristic (`-2103` observed here; real timeout streams may report
    // `-2102`). `URLError.timedOut` is matched above and covers the canonical
    // path, so this only classifies the CFNetwork fallback.
    let streamCode = nsError.userInfo["_kCFStreamErrorCodeKey"] as? Int
    if streamCode == -2103 {
      return .timeout(
        "Proxy connection to \(displayName) timed out: \(nsError.localizedDescription)")
    }
    switch nsError.code {
    case 306, 310:
      return .connection(
        "Cannot connect to proxy \(displayName): \(nsError.localizedDescription)")
    case 311:
      return .tunnel(
        "Proxy tunnel failure at \(displayName): \(nsError.localizedDescription)")
    default:
      return nil
    }
  }
}

// MARK: - ProxySelection

/// Effective proxy selection for a provider section: empty provider fields
/// inherit the root config, exactly like `AppConfig.apply` and the runtime
/// builders. Shared by the batch CLI selection and the tests so the selected
/// transport cannot drift from the inherited one.
public enum ProxySelection {
  /// Effective transport kind after provider→root inheritance.
  public static func transportKind(
    for provider: AppConfig.Provider, config: AppConfig
  ) -> String {
    provider.transport.isEmpty ? config.transport : provider.transport
  }

  /// True when the effective transport routes through the forward proxy.
  public static func isProxy(for provider: AppConfig.Provider, config: AppConfig) -> Bool {
    transportKind(for: provider, config: config).caseInsensitiveCompare("proxy") == .orderedSame
  }

  /// Effective CONNECT endpoint for a provider: nil when the effective
  /// transport is not `proxy`; throws when it is `proxy` but the effective
  /// `http_proxy`/credentials are missing or invalid (fail-closed).
  public static func endpoint(
    for provider: AppConfig.Provider, config: AppConfig
  ) throws -> ProxyEndpoint? {
    guard isProxy(for: provider, config: config) else { return nil }
    return try ProxyEndpoint.parse(
      provider.httpProxy.isEmpty ? config.httpProxy : provider.httpProxy,
      username: provider.proxyUser.isEmpty ? config.proxyUser : provider.proxyUser,
      password: provider.proxyPassword.isEmpty ? config.proxyPassword : provider.proxyPassword)
  }
}

/// Answers HTTP proxy authentication challenges with Basic credentials.
/// Server (origin) authentication is never answered here: STT credentials go
/// through the normal `Authorization` header.
final class ProxyAuthenticationDelegate: NSObject, URLSessionTaskDelegate {
  private let username: String
  private let password: String
  private let lock = NSLock()
  /// Task identifiers whose proxy connection received an authentication
  /// challenge. Scoped per task so one challenged chunk cannot classify a
  /// later, unrelated failure as authentication.
  private var challengedTaskIdentifiers = Set<Int>()
  /// Challenges delivered without a task (some Foundation versions report
  /// proxy challenges at session level). Only a per-request delegate can
  /// attribute these safely; batch uses one delegate per request.
  private var sessionLevelChallengeSeen = false

  init(username: String, password: String) {
    self.username = username
    self.password = password
  }

  private var hasCredentials: Bool {
    !username.isEmpty || !password.isEmpty
  }

  /// True once the proxy asked for authentication (any task). Thread-safe:
  /// URLSession delivers challenges on its own queue while the request task
  /// runs. Single-request callers use this; batch callers use
  /// `didReceiveProxyChallenge(forTaskIdentifier:)` with a per-request
  /// delegate.
  var didReceiveProxyChallenge: Bool {
    lock.lock()
    defer { lock.unlock() }
    return sessionLevelChallengeSeen || !challengedTaskIdentifiers.isEmpty
  }

  /// True when the proxy challenged the specific task. A challenge on another
  /// task (or a session-level challenge unrelated to this failure) does not
  /// count.
  func didReceiveProxyChallenge(forTaskIdentifier identifier: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return challengedTaskIdentifiers.contains(identifier)
  }

  private func recordChallenge(taskIdentifier: Int?) {
    lock.lock()
    defer { lock.unlock() }
    if let taskIdentifier {
      challengedTaskIdentifiers.insert(taskIdentifier)
    } else {
      sessionLevelChallengeSeen = true
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    handle(
      challenge: challenge, taskIdentifier: task.taskIdentifier,
      completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    // Some Foundation versions deliver proxy challenges at session level
    // instead of task level; answer the same way in both places.
    handle(challenge: challenge, taskIdentifier: nil, completionHandler: completionHandler)
  }

  private func handle(
    challenge: URLAuthenticationChallenge,
    taskIdentifier: Int?,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let isProxy = challenge.protectionSpace.isProxy()
    if isProxy {
      recordChallenge(taskIdentifier: taskIdentifier)
    }
    // A rejected credential is never resubmitted: `previousFailureCount > 0`
    // means the Basic credential already supplied for this protection space
    // failed. Cancel authentication so the request ends with the sanitized
    // 407 diagnostic instead of looping on the same bad password. Origin
    // (server) challenges keep their default handling and never see proxy
    // credentials.
    if isProxy, challenge.previousFailureCount > 0 {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    guard
      ProxyTransportSupport.shouldAnswerProxyChallenge(
        isProxy: isProxy, hasCredentials: hasCredentials),
      let credential = ProxyTransportSupport.credential(
        username: username, password: password)
    else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    completionHandler(.useCredential, credential)
  }
}
