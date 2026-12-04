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
    guard
      !host.isEmpty, Self.isValidHost(host, isBracketed: isBracketedHost),
      let port = Int(portText), (1...65535).contains(port)
    else {
      throw ProxyEndpointParseError.invalid
    }
    return ProxyEndpoint(
      host: host,
      port: port,
      username: username.isEmpty ? embeddedUser : username,
      password: password.isEmpty ? embeddedPassword : password
    )
  }

  /// Reject malformed authorities at parse time. A bracketed host must be an
  /// IPv6 literal (hex digits, colons and embedded IPv4 dots, at least one
  /// colon); an unbracketed host must be a DNS name or IPv4 address (ASCII
  /// letters, digits, hyphens and dots). Spaces and other punctuation fail
  /// closed instead of reaching `AppConfig`.
  static func isValidHost(_ host: String, isBracketed: Bool) -> Bool {
    if isBracketed {
      guard host.contains(":") else { return false }
      let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:.")
      return host.rangeOfCharacter(from: allowed.inverted) == nil
    }
    let allowed = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")
    return host.rangeOfCharacter(from: allowed.inverted) == nil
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
  /// Upper bound of a proxy connection attempt (seconds): the request-level
  /// idle limit used by `URLSession`. A connect timeout surfaces as
  /// `URLError.timedOut`. This is a CONNECTION limit only — it must never be
  /// applied to the full transfer, or dictation (20 s) and batch
  /// (`timeout_seconds`) would expire mid-request.
  public static let connectTimeout: TimeInterval = 15

  /// Upper bound of a full proxied transfer (seconds), independent of
  /// `connectTimeout`. Callers with a larger budget (e.g. batch
  /// `timeout_seconds`) pass a larger value; dictation's 20 s budget fits
  /// comfortably.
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

  /// URLSession configuration with the CONNECT proxy dictionary and a bounded
  /// connect timeout. `timeoutIntervalForResource` is a separate transfer
  /// budget, so a slow-but-connected request is not cut off at
  /// `connectTimeout`. `waitsForConnectivity` is disabled so an unreachable
  /// proxy fails fast instead of waiting for a route.
  public static func makeConfiguration(
    endpoint: ProxyEndpoint,
    resourceTimeout: TimeInterval = defaultResourceTimeout
  ) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = connectionProxyDictionary(
      host: endpoint.host, port: endpoint.port)
    configuration.timeoutIntervalForRequest = connectTimeout
    configuration.timeoutIntervalForResource = resourceTimeout
    configuration.waitsForConnectivity = false
    return configuration
  }

  /// Request timeout to submit to a proxied session: the caller's own budget
  /// when set, otherwise the connection bound. Never capped to
  /// `connectTimeout` — the transfer budget stays the caller's (dictation
  /// 20 s, batch `timeout_seconds`).
  public static func requestTimeout(_ request: URLRequest) -> TimeInterval {
    request.timeoutInterval > 0 ? request.timeoutInterval : connectTimeout
  }

  /// URLSession with the proxy configuration and a delegate that answers
  /// proxy authentication challenges only when credentials are set.
  public static func makeSession(endpoint: ProxyEndpoint) -> URLSession {
    let delegate = ProxyAuthenticationDelegate(
      username: endpoint.username, password: endpoint.password)
    return makeSession(endpoint: endpoint, delegate: delegate)
  }

  /// Same as `makeSession(endpoint:)`, but lets the caller keep the delegate
  /// to observe whether the proxy requested authentication.
  static func makeSession(
    endpoint: ProxyEndpoint, delegate: ProxyAuthenticationDelegate,
    resourceTimeout: TimeInterval = defaultResourceTimeout
  ) -> URLSession {
    URLSession(
      configuration: makeConfiguration(endpoint: endpoint, resourceTimeout: resourceTimeout),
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
  public static func map(error: URLError, endpoint: ProxyEndpoint) -> URLError {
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
