import Foundation

// swiftlint:disable file_length
// Файл 920 строк: пакетный пайплайн (планировщик + последовательный проход +
// параллельный пул + чекпоинт/resume + построение запроса) как один enum с
// чистыми функциями. Вынос части в отдельный файл/тип изменит public-контракт
// и доступ к private-состоянию — структурное правило отключено точечно.

// MARK: - Ответственность: пакетное распознавание файла

// Sequential-конвейер для ОЧЕНЬ длинных аудиофайлов: фиксированные чанки с
// оверлэпом (BatchSegmenter) → по-чанковая транскрибация ОДНИМ провайдером
// (никакой routing segment/final и никакого автоfailover) → сшивка с дедупом
// по границе (BatchTextJoiner) → checkpoint/resume.
//
// Пайплайн ЧИСТЫЙ: STT и сон инъецируются замыканиями (тесты без сети и без
// реальных пауз); реальный HTTP-путь — `URLSessionBatchTransport` + построение
// запроса из полей провайдера через ProviderRequestBuilder (тот же
// OpenAI-совместимый мультипарт, что и legacy-путь Transcriber).

// MARK: - Ошибки и HTTP-ответ батча

/// Ошибка одного чанка. Транспортные сбои и перегруженность сервера
/// (429/503/5xx) — ретраябельны; 4xx (кроме 429) и не-JSON ответы — нет.
public struct BatchHTTPError: Error, Equatable {
  public enum Kind: Equatable {
    case network
    case http
    case invalidResponse
  }

  public let kind: Kind
  /// HTTP-статус (только для .http).
  public let status: Int?
  public let message: String
  /// Retry-After из заголовка ответа (секунды); nil — нет заголовка.
  public let retryAfter: TimeInterval?

  public init(kind: Kind, status: Int? = nil, message: String, retryAfter: TimeInterval? = nil) {
    self.kind = kind
    self.status = status
    self.message = message
    self.retryAfter = retryAfter
  }

  public static func network(_ message: String) -> BatchHTTPError {
    BatchHTTPError(kind: .network, message: message)
  }

  public static func http(_ status: Int, message: String, retryAfter: TimeInterval?)
    -> BatchHTTPError
  {  // swiftlint:disable:this opening_brace
    BatchHTTPError(kind: .http, status: status, message: message, retryAfter: retryAfter)
  }

  public static func invalidResponse(_ message: String) -> BatchHTTPError {
    BatchHTTPError(kind: .invalidResponse, message: message)
  }

  /// Ретраябельно: транспортный сбой, 429 (rate limit), 503/5xx.
  /// 4xx (кроме 429) и не-JSON ответ — нет (повторять бессмысленно).
  public var isRetryable: Bool {
    switch kind {
    case .network:
      return true
    case .invalidResponse:
      return false
    case .http:
      guard let status else { return false }
      return status == 429 || status >= 500
    }
  }
}

/// Ответ HTTP-запроса батча (заголовки нужны для Retry-After).
public struct BatchHTTPResponse: Equatable {
  public let status: Int
  /// Заголовки ответа с НИЖНИМ регистром ключей (для case-insensitive поиска).
  public let headers: [String: String]
  public let body: Data

  public init(status: Int, headers: [String: String], body: Data) {
    self.status = status
    self.headers = headers
    self.body = body
  }

  /// Upper limit on the server-requested delay between retries.
  public static let maxRetryAfter: TimeInterval = 60

  /// Значение заголовка Retry-After: целое число секунд. HTTP-дата не
  /// разбирается (возвращается nil — фолбэк на backoff). Не-finite или
  /// отрицательные значения отвергаются, значение ограничено сверху.
  public var retryAfterSeconds: TimeInterval? {
    guard
      let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespaces),
      let value = Double(raw), value.isFinite, value >= 0
    else { return nil }
    return min(value, Self.maxRetryAfter)
  }
}

/// Транспорт батча: тот же минимальный контракт, что HTTPTransport у
/// Transcriber, но с заголовками в ответе (Retry-After). Существующий
/// HTTPTransport не трогаем — батч живёт на своей схеме.
public protocol BatchHTTPTransport: AnyObject {
  func send(request: URLRequest) async throws -> BatchHTTPResponse
}

/// Реальный транспорт батча: URLSession.
///
/// По умолчанию — прямой `URLSession.shared`. Для `transport = "proxy"`
/// создаётся отдельная сессия с CONNECT-прокси (`ProxyTransportSupport`):
/// URL запроса не переписывается, прокси-аутентификация отвечается
/// делегатом только при наличии кредов, ошибки соединения называют прокси.
public final class URLSessionBatchTransport: BatchHTTPTransport {
  private let session: URLSession
  private let proxyEndpoint: ProxyEndpoint?
  private let proxyDelegate: ProxyAuthenticationDelegate?

  public init() {
    self.session = .shared
    self.proxyEndpoint = nil
    self.proxyDelegate = nil
  }

  public init(
    proxy endpoint: ProxyEndpoint,
    resourceTimeout: TimeInterval = ProxyTransportSupport.defaultResourceTimeout
  ) {
    let delegate = ProxyAuthenticationDelegate(
      username: endpoint.username, password: endpoint.password)
    // The batch budget (`timeout_seconds`) bounds both the request idle timer
    // and the full transfer: URLSession's request timeout is an idle timer for
    // the whole task, so capping it below the budget would truncate a slow
    // origin and turn a normal chunk into a skipped placeholder.
    self.session = ProxyTransportSupport.makeSession(
      endpoint: endpoint, delegate: delegate, requestTimeout: resourceTimeout)
    self.proxyEndpoint = endpoint
    self.proxyDelegate = delegate
  }

  /// Internal seam for tests: reuse a session with stubbed responses while
  /// exercising the proxied response path.
  init(
    session: URLSession, proxyEndpoint: ProxyEndpoint,
    proxyDelegate: ProxyAuthenticationDelegate? = nil
  ) {
    self.session = session
    self.proxyEndpoint = proxyEndpoint
    self.proxyDelegate = proxyDelegate
  }

  deinit {
    if proxyEndpoint != nil {
      session.finishTasksAndInvalidate()
    }
  }

  /// Effective CONNECT proxy dictionary of the batch session (nil — direct).
  /// Internal seam for tests; production uses it only through `session`.
  var connectionProxyDictionary: [AnyHashable: Any]? {
    session.configuration.connectionProxyDictionary
  }

  /// Effective resource (full transfer) timeout of the batch session.
  /// Internal seam for tests; equals the batch budget (`timeout_seconds`).
  var configuredResourceTimeout: TimeInterval {
    session.configuration.timeoutIntervalForResource
  }

  /// Effective request idle timeout of the batch session. Internal seam for
  /// tests; must equal the batch budget, not a separate CONNECT constant.
  var configuredRequestTimeout: TimeInterval {
    session.configuration.timeoutIntervalForRequest
  }

  public func send(request: URLRequest) async throws -> BatchHTTPResponse {
    if let proxyEndpoint {
      // The request keeps the caller's transfer budget (batch
      // `timeout_seconds`); the session's idle and resource limits use the
      // same budget, so a slow-but-connected origin is never truncated below
      // the time the caller is willing to wait.
      // Per-request delegate: its challenge state covers only this chunk, so
      // a challenge observed by another concurrent chunk never misclassifies
      // this failure as authentication.
      let requestDelegate = ProxyAuthenticationDelegate(
        username: proxyEndpoint.username, password: proxyEndpoint.password)
      let data: Data
      let response: URLResponse
      do {
        (data, response) = try await session.data(for: request, delegate: requestDelegate)
      } catch {
        // A proxy challenge may be delivered at task level (request delegate)
        // or at session level (session delegate, some Foundation versions).
        // Either observation means the CONNECT proxy asked for credentials,
        // so a 407 must be reported as authentication, not a retryable
        // connection error.
        let challenged =
          requestDelegate.didReceiveProxyChallenge
          || (proxyDelegate?.didReceiveProxyChallenge ?? false)
        guard
          let failure = ProxyTransportSupport.failure(
            error: error, endpoint: proxyEndpoint,
            proxyAuthenticationChallenged: challenged)
        else {
          throw error
        }
        if let response = Self.proxyFailureResponse(failure) {
          return response
        }
        throw Self.proxyFailureError(failure)
      }
      // A response from the tunneled origin (including 5xx) is a normal
      // provider response: callers keep its status and Retry-After and apply
      // the regular provider-error path. Only CONNECT/auth failures are
      // attributed to the proxy above.
      return try Self.makeResponse(data: data, response: response)
    }
    let (data, response) = try await session.data(for: request)
    return try Self.makeResponse(data: data, response: response)
  }

  /// Batch response from a URLSession result (shared by direct and proxied).
  static func makeResponse(data: Data, response: URLResponse) throws -> BatchHTTPResponse {
    guard let httpResponse = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    var headers: [String: String] = [:]
    for (key, value) in httpResponse.allHeaderFields {
      guard let stringKey = key as? String, let stringValue = value as? String else { continue }
      headers[stringKey.lowercased()] = stringValue
    }
    return BatchHTTPResponse(status: httpResponse.statusCode, headers: headers, body: data)
  }

  /// Authentication failures are reported as a normal 407 response so the
  /// batch runner aborts (non-retryable auth failure) instead of retrying
  /// every chunk. The sanitized proxy message is carried in the body so the
  /// CLI prints the endpoint and reason instead of an empty response. Other
  /// proxy failures are thrown and stay retryable exactly like direct
  /// transport errors.
  static func proxyFailureResponse(_ failure: ProxyFailure) -> BatchHTTPResponse? {
    guard case .authentication(let message) = failure else { return nil }
    return BatchHTTPResponse(status: 407, headers: [:], body: Data(message.utf8))
  }

  static func proxyFailureError(_ failure: ProxyFailure) -> Error {
    switch failure {
    case .authentication(let message):
      return URLError(.userAuthenticationRequired, userInfo: [NSLocalizedDescriptionKey: message])
    case .timeout(let message):
      return URLError(.timedOut, userInfo: ProxyTransportSupport.failureUserInfo(message))
    case .tls(let message):
      return URLError(
        .secureConnectionFailed, userInfo: ProxyTransportSupport.failureUserInfo(message))
    case .connection(let message), .tunnel(let message):
      return URLError(
        .cannotConnectToHost, userInfo: ProxyTransportSupport.failureUserInfo(message))
    }
  }
}

// MARK: - Checkpoint

/// Результат одного чанка в чекпоинте.
public struct BatchSegmentRecord: Codable, Equatable {
  public static let statusOK = "ok"
  public static let statusSkipped = "skipped"

  public let index: Int
  public let bodyStart: TimeInterval
  public let bodyEnd: TimeInterval
  /// "ok" — распознан; "skipped" — после исчерпания ретраев поставлен «[…]».
  public let status: String
  public let text: String

  public init(
    index: Int, bodyStart: TimeInterval, bodyEnd: TimeInterval, status: String, text: String
  ) {
    self.index = index
    self.bodyStart = bodyStart
    self.bodyEnd = bodyEnd
    self.status = status
    self.text = text
  }

  public var isResolved: Bool {
    // Skipped chunks must stay unresolved: on --resume they are retried,
    // not seeded with the "[…]" placeholder (a wrong key made them skipped).
    status == Self.statusOK
  }
}

/// Чекпоинт пакетного распознавания: сохраняется после КАЖДОГО чанка, чтобы
/// Ctrl+C + `--resume` продолжали с места.
public struct BatchCheckpoint: Codable, Equatable {
  public static let currentVersion = 1

  public let version: Int
  public let providerID: String
  public let sourceFile: String
  public let totalSegments: Int
  public let segments: [BatchSegmentRecord]

  public init(
    version: Int,
    providerID: String,
    sourceFile: String,
    totalSegments: Int,
    segments: [BatchSegmentRecord]
  ) {
    self.version = version
    self.providerID = providerID
    self.sourceFile = sourceFile
    self.totalSegments = totalSegments
    self.segments = segments
  }

  /// Запись чанка (по ключу — index), если он уже разрешён (ok only).
  /// Ищем по полю index, а не по позиции в массиве: в "рваной" контрольной
  /// точке разрешённые чанки могут идти не подряд (пропуски) — позиция в
  /// массиве не обязана совпадать с номером чанка.
  public func resolvedRecord(index: Int) -> BatchSegmentRecord? {
    guard index >= 0, index < totalSegments else { return nil }
    guard let record = segments.first(where: { $0.index == index }), record.isResolved else {
      return nil
    }
    return record
  }
}

// MARK: - Outcome

/// Result of a batch recognition run.
public struct BatchOutcome: Equatable {
  public let text: String
  public let totalSegments: Int
  public let okCount: Int
  public let skippedCount: Int
  /// 1-based indexes of skipped (placeholder) chunk indexes.
  public let skippedIndexes: [Int]
  public let elapsed: TimeInterval

  public init(
    text: String,
    totalSegments: Int,
    okCount: Int,
    skippedCount: Int,
    skippedIndexes: [Int],
    elapsed: TimeInterval
  ) {
    self.text = text
    self.totalSegments = totalSegments
    self.okCount = okCount
    self.skippedCount = skippedCount
    self.skippedIndexes = skippedIndexes
    self.elapsed = elapsed
  }
}

// MARK: - Parallel run state

/// Thread-safe state of a parallel run (maxConcurrent > 1).
/// Все изменяемые поля под NSLock; методы короткие, I/O (чекпоинт, прогресс)
/// выполняется вызвавшим воркером ПОСЛЕ возврата из метода. Поля доступны
/// только через методы — поэтому класс помечен @unchecked Sendable.
private final class BatchRunState: @unchecked Sendable {
  private let lock = NSLock()
  private let total: Int
  /// Раздатчик работ: следующий индекс чанка для обработки.
  private var nextJob = 0
  /// Слоты результатов: nil — не разрешён; запись — ok/skipped.
  private var slots: [BatchSegmentRecord?]
  /// Сколько слотов уже разрешено (для прогресса).
  private var resolvedCount = 0
  /// Курсор: первый индекс, с которого слоты ещё не заполнены подряд.
  private var cursor = 0
  /// Сколько записей уже сохранено в чекпоинт (подряд с 0).
  private var savedCount = 0

  /// - Parameters:
  ///   - total: число чанков (specs.count).
  ///   - seeded: разрешённые resume-слоты (nil — распознавать). Слоты из
  ///     чекпоинта уже сохранены в файле — они не переписываются.
  init(total: Int, seeded: [BatchSegmentRecord?]) {
    self.total = total
    slots = Array(repeating: nil, count: total)
    for (i, record) in seeded.enumerated() {
      if let record {
        slots[i] = record
        resolvedCount += 1
      }
    }
    while cursor < total, slots[cursor] != nil {
      cursor += 1
    }
    savedCount = cursor
  }

  /// Следующий индекс чанка для обработки (nil — работы закончились).
  /// Уже разрешённые слоты (resume-сеяные из чекпоинта) пропускает:
  /// повторно распознавать их не надо.
  func takeJob() -> Int? {
    lock.lock()
    defer { lock.unlock() }
    while nextJob < total {
      let job = nextJob
      nextJob += 1
      if slots[job] == nil {
        return job
      }
    }
    return nil
  }

  /// Результат store(index:record:): для чекпоинта и прогресса воркером.
  struct StoreResult {
    let record: BatchSegmentRecord
    let completed: Int
    /// Конец нового подряд резолвленного префикса; -1 — курсор не сдвинулся
    /// (чекпоинт не надо переписывать).
    let prefixEnd: Int
  }

  /// Кладёт результат чанка; двигает курсор и возвращает, что надо
  /// сохранить/показать. НЕ делает I/O — только атомарное обновление.
  func store(_ index: Int, _ record: BatchSegmentRecord) -> StoreResult {
    lock.lock()
    defer { lock.unlock() }
    slots[index] = record
    resolvedCount += 1
    while cursor < total, slots[cursor] != nil {
      cursor += 1
    }
    let prefixEnd = cursor > savedCount ? cursor : -1
    if prefixEnd >= 0 {
      savedCount = prefixEnd
    }
    return StoreResult(record: record, completed: resolvedCount, prefixEnd: prefixEnd)
  }

  /// Резолвленные записи в порядке индексов (для итоговой сборки).
  func resolvedRecords() -> [BatchSegmentRecord] {
    lock.lock()
    defer { lock.unlock() }
    return slots.compactMap { $0 }
  }

  /// Подряд резолвленный префикс [0..<end] (для чекпоинта).
  /// Гарантируется: все слоты в диапазоне заполнены (инвариант курсора).
  func resolvedPrefix(_ end: Int) -> [BatchSegmentRecord] {
    lock.lock()
    defer { lock.unlock() }
    guard end > 0 else { return [] }
    return (0..<min(end, total)).compactMap { slots[$0] }
  }
}

/// Serialized checkpoint writer for the PARALLEL pass.
///
/// The problem it solves: workers call `saveCheckpoint(cp, path)` in parallel
/// (atomic writes to the same file). Even an `.atomic` write to one URL is not
/// serialized: two writes can collide on the temp file (torn/empty file), or
/// the final rename of an older (shorter) prefix can land AFTER the rename of
/// a newer (longer) one — the file is empty or stale at resume time, and the
/// chunks already admitted by the checkpoint have to be recognized again.
///
/// Here the write goes strictly one worker at a time and only when the new
/// prefix is strictly longer than what is already saved: the file grows
/// monotonically and is always valid.
final class CheckpointWriter: @unchecked Sendable {
  private let lock = NSLock()
  private var savedEnd = 0

  /// Saves the prefix [0..<end] when longer than what is already written.
  /// `makeCheckpoint(end)` builds the checkpoint UNDER the lock — the length
  /// and the content cannot diverge from the already-saved prefix.
  func saveIfLonger(
    end: Int,
    path: String,
    saveCheckpoint: (BatchCheckpoint, String) throws -> Void,
    makeCheckpoint: (Int) -> BatchCheckpoint
  ) {
    lock.lock()
    defer { lock.unlock() }
    guard end > savedEnd else { return }
    savedEnd = end
    let checkpoint = makeCheckpoint(end)
    try? saveCheckpoint(checkpoint, path)
  }
}

// MARK: - Pipeline

// Тело enum 401 строка: 6 public-функций запуска с общим ядром. Вынос в
// расширения разорвёт доступ к private-состоянию — точечное отключение.
// swiftlint:disable:next type_body_length
public enum BatchTranscriber {
  /// Транскрибация ОДНОГО запроса (без ретраев); throws BatchHTTPError.
  /// Параметры: `attempt` (0-based, для диагностики), WAV-данные чанка,
  /// 0-based индекс чанка (для имени multipart-файла), контекстный prompt
  /// (хвост распознанного текста предыдущего чанка — chaining; nil — без
  /// контекста; параллельный путь всегда nil).
  public typealias SendOne = (Int, Data, Int, String?) async throws -> String
  /// Ретраябельная транскрибация одной попытки (`attempt` 0-based).
  public typealias SendRetryable = (Int) async throws -> String
  /// Прогресс: (i, N, bodyStartSec, bodyEndSec, elapsedSec, status) — 1-based i.
  public typealias ProgressHandler = (Int, Int, TimeInterval, TimeInterval, TimeInterval, String) ->
    Void

  /// Плейсхолдер для чанка, распознавание которого провалилось.
  public static let placeholder = "[…]"

  // MARK: Ретраи чанка

  /// Ретраи одного чанка: до `1 + retries` попыток. Между попытками —
  /// backoff (`2s/4s/8s` по умолчанию), при HTTP 429/503 — Retry-After
  /// (если есть; иначе backoff). Неретраябельная ошибка — сразу наружу;
  /// любые не-BatchHTTPError ошибки (транспорт) трактуются как ретраябельные.
  public static func transcribeChunk(
    send: SendRetryable,
    retries: Int = 3,
    backoff: [TimeInterval] = [2, 4, 8],
    delay: (TimeInterval) async throws -> Void
  ) async throws -> String {
    precondition(retries >= 0)
    let schedule = backoff.isEmpty ? [2.0] : backoff
    for attempt in 0...retries {
      do {
        return try await send(attempt)
      } catch let error as BatchHTTPError where !error.isRetryable {
        // 4xx (кроме 429) / не-JSON ответ — повторять бессмысленно.
        throw error
      } catch {
        // Отмена — не сетевой сбой: прерываемся сразу, без ретраев.
        if Task.isCancelled {
          throw CancellationError()
        }
        let batchError = error as? BatchHTTPError
        guard attempt < retries else {
          throw batchError ?? BatchHTTPError.network(error.localizedDescription)
        }
        let wait = batchError?.retryAfter ?? schedule[min(attempt, schedule.count - 1)]
        try await delay(wait)
      }
    }
    throw BatchHTTPError.network("unreachable (retries exhausted)")
  }

  // MARK: Основной прогон

  /// Прогон пакетного распознавания: сегментация → по-чанковая
  /// транскрибация (с ретраями и плейсхолдерами) → сшивка с дедупом.
  ///
  /// - Parameters:
  ///   - samples: PCM-сэмплы всего файла (in-memory путь).
  ///   - maxSegment/overlap/sampleRate: параметры BatchSegmenter.
  ///   - providerID/sourceFile: для чекпоинта (идентичность при resume).
  ///   - checkpointStore/resume: хранилище чекпоинта и флаг продолжения;
  ///     `store == nil` — чекпоинт не пишется.
  ///   - sendOne: ТРАНСПОРТ без ретраев (ретраи внутри). Принимает WAV-данные
  ///     чанка, его индекс и контекстный prompt (следующий чанк после
  ///     успешно распознанного получает хвост его текста — chaining) и
  ///     возвращает текст; ошибка — BatchHTTPError.
  ///   - delay: пауза между ретраями (в тестах — мгновенный).
  ///   - maxConcurrent: параллельных воркеров. 1 (по умолчанию) — строго
  ///     последовательная отправка (один сервер): чанки идут по порядку и
  ///     КАЖДЫЙ следующий получает контекстный prompt предыдущего. > 1 —
  ///     пул воркеров: порядок воркеров произвольный, контекстная цепочка
  ///     ломается, prompt = nil; порядок результата и чекпоинт/resume не
  ///     меняются (чекпоинт пишет подряд резолвленный префикс).
  ///   - cutAtPauses/pauseDuration/maxDrift: выравнивание границ чанка на
  ///     паузу речи (по умолчанию включено, пауза ≥ 0.3 с — см.
  ///     BatchSegmenter.plan). При выравнивании на тишину дедуп на стыках
  ///     не нужен (граница легла в паузу) — сшивка BatchTextJoiner всё равно
  ///     дедуплицирует безопасно (максимальное совпадение суффикс/префикс).
  ///   - onProgress: прогресс-колбэк (первый вызов после первого чанка).
  public static func run(
    samples: [Int16],
    sampleRate: Int = 16000,
    maxSegment: TimeInterval = 30,
    overlap: TimeInterval = 2.5,
    providerID: String,
    sourceFile: String,
    checkpointPath: String? = nil,
    resume: Bool = false,
    loadCheckpoint: (String) -> BatchCheckpoint? = { try? Self.loadCheckpoint(from: $0) },
    saveCheckpoint: @escaping (BatchCheckpoint, String) throws -> Void = {
      try Self.saveCheckpoint($0, to: $1)
    },
    sendOne: @escaping SendOne,
    delay: @escaping (TimeInterval) async throws -> Void,
    maxConcurrent: Int = 1,
    cutAtPauses: Bool = true,
    pauseDuration: TimeInterval = 0.3,
    maxDrift: TimeInterval = 5.0,
    onProgress: ProgressHandler? = nil,
    /// `true` when `sendOne` routes through the forward proxy. A 407 is then
    /// a terminal proxy-authentication failure; for direct transports a 407
    /// keeps normal provider 4xx handling (skip/placeholder).
    usesProxyTransport: Bool = false
  ) async throws -> BatchOutcome {
    let content = ArrayPCMBatchContent(samples: samples, sampleRate: sampleRate)
    let specs = try BatchSegmenter.plan(
      content: content,
      maxSegment: maxSegment,
      overlap: overlap,
      cutAtPauses: cutAtPauses,
      pauseDuration: pauseDuration,
      maxDrift: maxDrift
    )
    return try await execute(
      specs: specs,
      content: content,
      sampleRate: sampleRate,
      providerID: providerID,
      sourceFile: sourceFile,
      checkpointPath: checkpointPath,
      resume: resume,
      loadCheckpoint: loadCheckpoint,
      saveCheckpoint: saveCheckpoint,
      sendOne: sendOne,
      delay: delay,
      maxConcurrent: maxConcurrent,
      onProgress: onProgress,
      usesProxyTransport: usesProxyTransport
    )
  }

  /// Прогон пакетного распознавания из WAV-ФАЙЛА напрямую (read-окна):
  /// PCM-сэмплы читаются из файла по мере необходимости, в RAM не
  /// поднимается весь файл (важно для длинных записей). Всё остальное
  /// идентично run(samples:...) — чекпоинт/resume, ретраи, порядок.
  /// sampleRate берётся из заголовка WAV (клиент конвертирует в 16 кГц).
  /// maxConcurrent — как в run(samples:...): 1 последовательно, > 1 пул.
  public static func run(
    fileURL: URL,
    maxSegment: TimeInterval = 30,
    overlap: TimeInterval = 2.5,
    providerID: String,
    sourceFile: String,
    checkpointPath: String? = nil,
    resume: Bool = false,
    loadCheckpoint: (String) -> BatchCheckpoint? = { try? Self.loadCheckpoint(from: $0) },
    saveCheckpoint: @escaping (BatchCheckpoint, String) throws -> Void = {
      try Self.saveCheckpoint($0, to: $1)
    },
    sendOne: @escaping SendOne,
    delay: @escaping (TimeInterval) async throws -> Void,
    maxConcurrent: Int = 1,
    cutAtPauses: Bool = true,
    pauseDuration: TimeInterval = 0.3,
    maxDrift: TimeInterval = 5.0,
    onProgress: ProgressHandler? = nil,
    /// See `run(samples:...)`: 407 is terminal only for the proxy transport.
    usesProxyTransport: Bool = false
  ) async throws -> BatchOutcome {
    let content = try WAVFilePCMBatchContent(wavURL: fileURL)
    let specs = try BatchSegmenter.plan(
      content: content,
      maxSegment: maxSegment,
      overlap: overlap,
      cutAtPauses: cutAtPauses,
      pauseDuration: pauseDuration,
      maxDrift: maxDrift
    )
    return try await execute(
      specs: specs,
      content: content,
      sampleRate: content.sampleRate,
      providerID: providerID,
      sourceFile: sourceFile,
      checkpointPath: checkpointPath,
      resume: resume,
      loadCheckpoint: loadCheckpoint,
      saveCheckpoint: saveCheckpoint,
      sendOne: sendOne,
      delay: delay,
      maxConcurrent: maxConcurrent,
      onProgress: onProgress,
      usesProxyTransport: usesProxyTransport
    )
  }

  // MARK: Общее ядро (sequential / параллельный пул)

  /// Общее исполнение для обоих входов (массив/файл). Границы уже
  /// посчитаны в `specs`; сэмплы материализуем по требованию из `content`.
  /// maxConcurrent = 1 — строго последовательный проход (режим по
  /// умолчанию); > 1 — пул воркеров с общим раздатчиком чанков. Оба пути
  /// дают одинаковый итог: порядок текста, чекпоинт/resume, плейсхолдеры.
  // swiftlint:disable:next function_parameter_count
  private static func execute(
    specs: [BatchBodySpec],
    content: PCMBatchContent,
    sampleRate: Int,
    providerID: String,
    sourceFile: String,
    checkpointPath: String?,
    resume: Bool,
    loadCheckpoint: (String) -> BatchCheckpoint?,
    saveCheckpoint: @escaping (BatchCheckpoint, String) throws -> Void,
    sendOne: @escaping SendOne,
    delay: @escaping (TimeInterval) async throws -> Void,
    maxConcurrent: Int = 1,
    onProgress: ProgressHandler?,
    usesProxyTransport: Bool = false
  ) async throws -> BatchOutcome {
    let started = CFAbsoluteTimeGetCurrent()

    guard !specs.isEmpty else {
      return BatchOutcome(
        text: "",
        totalSegments: 0,
        okCount: 0,
        skippedCount: 0,
        skippedIndexes: [],
        elapsed: 0
      )
    }

    // Resume: валидный чекпоинт — та же версия, тот же провайдер, ТОТ ЖЕ
    // ФАЙЛ (sourceFile) и то же число сегментов. Чекпоинт чужого файла или
    // другой нарезки молча не применяем — разрешённые чанки берём только
    // из подходящего, остальные распознаём заново (вызывающий в main.swift
    // дополнительно предупреждает в stderr о несовпадении sourceFile).
    // Слоты: nil — чанк надо распознавать; запись — уже разрешён (ok/skipped).
    var slots = [BatchSegmentRecord?](repeating: nil, count: specs.count)
    if resume, let path = checkpointPath, let checkpoint = loadCheckpoint(path) {
      // swiftformat:disable indent wrapMultilineStatementBraces
      // (условия-продолжения: swiftformat переносит `{` на отдельную строку,
      // SwiftLint Kodeco этого запрещает — строка выравнивания под SwiftLint)
      if checkpoint.version == BatchCheckpoint.currentVersion,
        checkpoint.providerID == providerID,
        checkpoint.sourceFile == sourceFile,
        checkpoint.totalSegments == specs.count
      {  // swiftlint:disable:this opening_brace
        for i in specs.indices {
          // resolvedRecord уже гарантирует index в пределах
          // totalSegments == slots.count — дополнительный guard не нужен.
          if let resolved = checkpoint.resolvedRecord(index: i),
            abs(resolved.bodyStart - specs[i].bodyStart) < 0.001,
            abs(resolved.bodyEnd - specs[i].bodyEnd) < 0.001
          {  // swiftlint:disable:this opening_brace
            slots[i] = resolved
          }
        }
      }
      // swiftformat:enable indent wrapMultilineStatementBraces
    }

    let outcome: BatchOutcome
    if maxConcurrent <= 1 {
      outcome = try await executeSequential(
        specs: specs,
        content: content,
        sampleRate: sampleRate,
        providerID: providerID,
        sourceFile: sourceFile,
        checkpointPath: checkpointPath,
        saveCheckpoint: saveCheckpoint,
        slots: slots,
        sendOne: sendOne,
        delay: delay,
        started: started,
        onProgress: onProgress,
        usesProxyTransport: usesProxyTransport
      )
    } else {
      outcome = try await executeParallel(
        specs: specs,
        content: content,
        sampleRate: sampleRate,
        providerID: providerID,
        sourceFile: sourceFile,
        checkpointPath: checkpointPath,
        saveCheckpoint: saveCheckpoint,
        slots: slots,
        sendOne: sendOne,
        delay: delay,
        maxConcurrent: maxConcurrent,
        started: started,
        onProgress: onProgress,
        usesProxyTransport: usesProxyTransport
      )
    }
    return outcome
  }

  // MARK: Sequential-проход

  /// Terminal auth status for a failed chunk: 401/403 mean a bad key/config
  /// for every transport. 407 means a proxy-authentication failure ONLY when
  /// the batch transport is the forward proxy; a direct origin 407 is a normal
  /// provider 4xx and keeps the pre-#257 skip/placeholder behavior.
  static func isTerminalAuthStatus(_ status: Int?, usesProxyTransport: Bool) -> Bool {
    guard let status else { return false }
    if status == 401 || status == 403 { return true }
    return status == 407 && usesProxyTransport
  }

  /// Последовательный проход (maxConcurrent <= 1): чанки строго по порядку;
  /// чекпоинт пишется после КАЖДОГО чанка, прогресс — по каждому чанку.
  // swiftlint:disable:next function_parameter_count
  private static func executeSequential(
    specs: [BatchBodySpec],
    content: PCMBatchContent,
    sampleRate: Int,
    providerID: String,
    sourceFile: String,
    checkpointPath: String?,
    saveCheckpoint: @escaping (BatchCheckpoint, String) throws -> Void,
    slots: [BatchSegmentRecord?],
    sendOne: @escaping SendOne,
    delay: @escaping (TimeInterval) async throws -> Void,
    started: TimeInterval,
    onProgress: ProgressHandler?,
    usesProxyTransport: Bool
  ) async throws -> BatchOutcome {
    var records = slots
    for (i, spec) in specs.enumerated() {
      if let resolved = records[i] {
        onProgress?(
          i + 1,
          specs.count,
          spec.bodyStart,
          spec.bodyEnd,
          CFAbsoluteTimeGetCurrent() - started,
          resolved.status
        )
        continue
      }

      let chunkSamples = try spec.samples(from: content)
      // Chunk bytes encoded by the shared engine (canonical WAV codec).
      let wav = try RustEngine.wavEncode(
        samples: chunkSamples, sampleRate: UInt32(sampleRate), channels: 1)
      // Контекстная склейка (chaining): следующий чанк получает prompt'ом
      // хвост текста последнего УСПЕШНО распознанного чанка (рекомендация
      // «Практики длинной речи»). Плейсхолдеры "[…]" не цепляются; первый
      // чанк/пустой префикс — nil (без контекста).
      let prompt = contextPrompt(records: records, index: i)
      let text: String
      let status: String
      do {
        text = try await transcribeChunk(
          send: { attempt in
            try await sendOne(attempt, wav, spec.index, prompt)
          }, delay: delay)
        status = BatchSegmentRecord.statusOK
      } catch {
        if Task.isCancelled {
          throw CancellationError()
        }
        if let httpError = error as? BatchHTTPError, httpError.kind == .http,
          Self.isTerminalAuthStatus(httpError.status, usesProxyTransport: usesProxyTransport)
        {  // swiftlint:disable:this opening_brace
          // 401/403 are terminal for every transport; 407 only for the proxy
          // transport (a direct origin 407 is a normal provider 4xx). Auth
          // errors are non-retryable and mean a bad key/config — abort the run
          // instead of skipping every chunk: the checkpoint keeps the chunk
          // unresolved so --resume retries it after the key is fixed.
          throw httpError
        }
        text = Self.placeholder
        status = BatchSegmentRecord.statusSkipped
      }
      records[i] = BatchSegmentRecord(
        index: i,
        bodyStart: spec.bodyStart,
        bodyEnd: spec.bodyEnd,
        status: status,
        text: text
      )

      if let path = checkpointPath {
        let checkpoint = BatchCheckpoint(
          version: BatchCheckpoint.currentVersion,
          providerID: providerID,
          sourceFile: sourceFile,
          totalSegments: specs.count,
          segments: records.compactMap { $0 }
        )
        try? saveCheckpoint(checkpoint, path)
      }
      onProgress?(
        i + 1,
        specs.count,
        spec.bodyStart,
        spec.bodyEnd,
        CFAbsoluteTimeGetCurrent() - started,
        status
      )
    }

    return try makeOutcome(
      records: records.compactMap { $0 },
      totalSegments: specs.count,
      started: started
    )
  }

  // MARK: Параллельный проход (maxConcurrent > 1)

  /// Параллельный проход: пул воркеров берёт чанки из общего раздатчика.
  /// Итоговый порядок текста — по индексам (join по records), чекпоинт
  /// пишет подряд резолвленный префикс (как в sequential — формат файла
  /// не меняется), прогресс — по монотонному счётчику завершённых.
  // swiftlint:disable:next function_parameter_count function_body_length
  private static func executeParallel(
    specs: [BatchBodySpec],
    content: PCMBatchContent,
    sampleRate: Int,
    providerID: String,
    sourceFile: String,
    checkpointPath: String?,
    saveCheckpoint: @escaping (BatchCheckpoint, String) throws -> Void,
    slots: [BatchSegmentRecord?],
    sendOne: @escaping SendOne,
    delay: @escaping (TimeInterval) async throws -> Void,
    maxConcurrent: Int,
    started: TimeInterval,
    onProgress: ProgressHandler?,
    usesProxyTransport: Bool
  ) async throws -> BatchOutcome {
    let state = BatchRunState(total: specs.count, seeded: slots)
    let completedCount = slots.filter { $0 != nil }.count

    // Разрешённые resume-чанки: прогресс сразу, работа им не нужна.
    for (i, spec) in specs.enumerated() {
      if let resolved = slots[i] {
        onProgress?(
          completedCount,
          specs.count,
          spec.bodyStart,
          spec.bodyEnd,
          CFAbsoluteTimeGetCurrent() - started,
          resolved.status
        )
      }
    }

    // Пустых работ не осталось — весь прогон уже в чекпоинте.
    if completedCount == specs.count {
      let records = slots.compactMap { $0 }
      return try makeOutcome(records: records, totalSegments: specs.count, started: started)
    }

    let workers = min(maxConcurrent, specs.count - completedCount)
    let ckWriter = CheckpointWriter()
    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0..<workers {
        group.addTask {
          while let job = state.takeJob() {
            let spec = specs[job]
            let chunkSamples = try spec.samples(from: content)
            // Chunk bytes encoded by the shared engine (canonical WAV codec).
            let wav = try RustEngine.wavEncode(
              samples: chunkSamples, sampleRate: UInt32(sampleRate), channels: 1)
            let text: String
            let status: String
            do {
              text = try await transcribeChunk(
                send: { attempt in
                  // Параллельный путь контекст не шлёт: порядок
                  // воркеров произвольный, цепочка не выстраивается.
                  try await sendOne(attempt, wav, spec.index, nil)
                }, delay: delay)
              status = BatchSegmentRecord.statusOK
            } catch {
              if Task.isCancelled {
                throw CancellationError()
              }
              if let httpError = error as? BatchHTTPError, httpError.kind == .http,
                Self.isTerminalAuthStatus(
                  httpError.status, usesProxyTransport: usesProxyTransport)
              {  // swiftlint:disable:this opening_brace
                // Same as sequential: 401/403 always abort; 407 only for the
                // proxy transport. Keep the chunk unresolved in the checkpoint
                // for --resume.
                throw httpError
              }
              text = Self.placeholder
              status = BatchSegmentRecord.statusSkipped
            }
            let record = BatchSegmentRecord(
              index: job,
              bodyStart: spec.bodyStart,
              bodyEnd: spec.bodyEnd,
              status: status,
              text: text
            )
            let stored = state.store(job, record)

            // Чекпоинт: серилизованная запись через CheckpointWriter.
            // Guard `end > savedEnd` внутри serializedWriter гарантирует
            // монотонный рост: файл всегда содержит полный подряд
            // резолвленный префикс, и параллельные Atomic-записи
            // в один и тот же путь не пересекаются.
            if stored.prefixEnd >= 0, let path = checkpointPath {
              let prefixEnd = stored.prefixEnd
              ckWriter.saveIfLonger(
                end: prefixEnd,
                path: path,
                saveCheckpoint: saveCheckpoint
              ) { end in
                let prefix = state.resolvedPrefix(end)
                return BatchCheckpoint(
                  version: BatchCheckpoint.currentVersion,
                  providerID: providerID,
                  sourceFile: sourceFile,
                  totalSegments: specs.count,
                  segments: prefix
                )
              }
            }
            // Прогресс: монотонный счётчик завершённых (не индекс).
            if let onProgress {
              onProgress(
                stored.completed,
                specs.count,
                spec.bodyStart,
                spec.bodyEnd,
                CFAbsoluteTimeGetCurrent() - started,
                stored.record.status
              )
            }
          }
        }
      }
      try await group.waitForAll()
    }

    let records = state.resolvedRecords()
    return try makeOutcome(
      records: records,
      totalSegments: specs.count,
      started: started
    )
  }

  // MARK: Контекстный промпт (chaining между чанками)

  /// Контекстный prompt для чанка `index`: хвост (BatchPromptChain.tail,
  /// ~600 символов ≈ 224 токена) текста последнего УСПЕШНО распознанного
  /// чанка перед ним, идя ВНИЗ от index-1 и пропуская плейсхолдеры "[…]".
  /// Resume-сеяные записи входят — это настоящие распознанные тексты.
  /// Первый чанк (index == 0) и пустой префикс → nil.
  private static func contextPrompt(records: [BatchSegmentRecord?], index: Int) -> String? {
    guard index > 0 else { return nil }
    var i = index - 1
    while i >= 0 {
      if let record = records[i], record.status == BatchSegmentRecord.statusOK {
        return BatchPromptChain.tail(record.text)
      }
      i -= 1
    }
    return nil
  }

  // MARK: Сборка итога

  private static func makeOutcome(
    records: [BatchSegmentRecord], totalSegments: Int, started: TimeInterval
  ) throws -> BatchOutcome {
    // Chunk texts joined by the shared engine (canonical overlap dedup).
    let joined = try RustEngine.joinChunkTexts(records.map(\.text))
    let skippedIndexes = records.enumerated()
      .filter { $0.element.status == BatchSegmentRecord.statusSkipped }
      .map { $0.offset + 1 }
    return BatchOutcome(
      text: joined,
      totalSegments: totalSegments,
      okCount: records.filter { $0.status == BatchSegmentRecord.statusOK }.count,
      skippedCount: skippedIndexes.count,
      skippedIndexes: skippedIndexes,
      elapsed: CFAbsoluteTimeGetCurrent() - started
    )
  }

  // MARK: - Checkpoint I/O

  public static let checkpointFileExtension = "checkpoint.json"

  public static func saveCheckpoint(_ checkpoint: BatchCheckpoint, to path: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(checkpoint)
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
  }

  public static func loadCheckpoint(from path: String) throws -> BatchCheckpoint? {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(BatchCheckpoint.self, from: data)
  }
}

// MARK: - Построение запроса чанка из конфига провайдера

/// Готовый URLRequest чанка + JSON-путь к тексту в ответе (nil — плоский
/// ключ "text", OpenAI-совместимый).
public struct BatchPreparedRequest {
  public let request: URLRequest
  public let transcriptPath: [String]?

  public init(request: URLRequest, transcriptPath: [String]?) {
    self.request = request
    self.transcriptPath = transcriptPath
  }
}

public enum BatchRequestBuilder {
  /// Собирает URLRequest для ОДНОГО чанка из полей провайдера (секция
  /// `[providers.X]` конфига): через ProviderRequestBuilder.plan — провайдер
  /// сам решает формат тела (OpenAI-совместимый мультипарт, cloudflare —
  /// сырые WAV-байты). Auth-заголовок добавляется только при непустом ключе.
  /// Прокси-заголовок (X-Api-Key etc.) ставится только при непустом proxyKey,
  /// имя заголовка — из proxyKeyHeader (fallback на корневой — у вызывающего).
  /// Таймаут — из конфига (`timeout_seconds`), без потолка
  /// Transcriber.networkRequestTimeout (чанки длинные, сервер — self-hosted).
  /// nil — не собрался (пустой/битый base_url).
  ///   - batchParams: пакетные параметры устойчивой транскрибации
  ///     (контекстный prompt chaining + temperature=0 + stable-поля после
  ///     гейтинга в STTAdapter.plan); nil — prompt/stable-поля не шлются,
  ///     тело запроса байт-в-байт как без пакетного пути.
  ///   - needsWordTimestamps: запросить `verbose_json` + word granularities
  ///     там, где профиль модели их поддерживает (стыковка чанков по
  ///     таймстампам). Default false: обычный батч шлёт plain transcription.
  ///   - bias: contextual biasing (vocabulary + extra languages), gated per
  ///     model profile; empty = byte-identical behavior.
  ///   - audioFormat: requested upload container, capability-gated per model
  ///     profile; default `.wav` keeps byte-identical behavior.
  // swiftlint:disable:next function_parameter_count
  public static func makeRequest(
    provider: AppConfig.Provider,
    apiKey: String,
    language: String,
    timeout: TimeInterval,
    wav: Data,
    chunkIndex: Int,
    batchParams: BatchSTTParams? = nil,
    needsWordTimestamps: Bool = false,
    proxyKey: String = "",
    proxyKeyHeader: String = "X-Proxy-Key",
    audioFormat: STTUploadFormat = .wav,
    bias: STTContextualBias = .none
  ) -> BatchPreparedRequest? {
    let prepared = Transcriber.prepareUpload(
      wav: wav, filename: "segment-\(chunkIndex + 1).wav", audioFormat: audioFormat,
      adapterID: provider.id, model: provider.model)
    let spec = ProviderRequestBuilder.plan(
      adapterID: provider.id,
      baseURL: provider.baseURL,
      model: provider.model,
      apiKey: apiKey.isEmpty ? "" : apiKey,
      language: language,
      wav: prepared.data,
      filename: prepared.filename,
      needsWordTimestamps: needsWordTimestamps,
      batchParams: batchParams,
      audioFormat: prepared.effectiveFormat,
      bias: bias
    )
    guard let url = spec.url else { return nil }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = spec.bodyData
    request.setValue(spec.contentType, forHTTPHeaderField: "Content-Type")
    for (name, value) in spec.headers {
      // Пустой apiKey — Authorization не отправляем вовсе (иначе уйдёт
      // «Bearer » с пустым токеном). Остальные заголовки — как есть.
      if name == "Authorization", apiKey.isEmpty {
        continue
      }
      request.setValue(value, forHTTPHeaderField: name)
    }
    // Прокси-аутентификация (HTTP-прокси поверх API): только при
    // непустом proxyKey — пустой не должен уходить пустым заголовком.
    if !proxyKey.isEmpty {
      request.setValue(proxyKey, forHTTPHeaderField: proxyKeyHeader)
    }
    request.timeoutInterval = timeout
    return BatchPreparedRequest(request: request, transcriptPath: spec.transcriptPath)
  }
}
