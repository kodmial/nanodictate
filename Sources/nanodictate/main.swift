// swiftlint:disable file_length
import Darwin
import Foundation
import NanoDictateCore

// MARK: - Utils

func eprint(_ message: String) {
  FileHandle.standardError.write(Data((message + "\n").utf8))
}

func runProcess(_ launchPath: String, _ args: [String]) -> (  // swiftlint:disable:this large_tuple
  status: Int32, stdout: String, stderr: String
) {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: launchPath)
  process.arguments = args
  let outPipe = Pipe()
  let errPipe = Pipe()
  process.standardOutput = outPipe
  process.standardError = errPipe
  do {
    try process.run()
  } catch {
    return (-1, "", "Failed to launch \(launchPath): \(error.localizedDescription)")
  }
  process.waitUntilExit()
  let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  return (process.terminationStatus, stdout, stderr)
}

/// User GUI domain for launchctl, e.g. "gui/501".
let guiDomain = AgentService.guiDomain()

/// LaunchAgent service name (plist Label, the target of
/// launchctl print/bootstrap/bootout).
let agentServiceName = AgentService.name

/// Absolute (realpath) path to the agent binary for service registration:
/// NANODICTATE_AGENT_BIN → NanoDictateAgent sibling of the realpath of the
/// invoked CLI → sibling of the raw argv[0] (dev build). One daemon for any
/// install method: brew/port invoke the CLI through a symlink — realpath
/// keeps the Cellar/opt/local path that does not go stale until the next
/// `start`.
func findAgentBinaryPath() -> String {
  return resolveAgentBinaryPath(invokedBinary: CommandLine.arguments[0])
}

// MARK: - Subcommands

func cmdStart() -> Int32 {
  let fileManager = FileManager.default
  let home = fileManager.homeDirectoryForCurrentUser
  let logsDir = home.appendingPathComponent("Library/Logs/NanoDictate")

  do {
    try fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true)
  } catch {
    eprint(String(format: L10n.tr("cli.dir.error"), "\(error)"))
    return 1
  }

  let agentBinary = findAgentBinaryPath()
  guard !agentBinary.isEmpty else {
    eprint(L10n.tr("cli.agent.notfound"))
    return 1
  }
  let logPath = logsDir.appendingPathComponent("agent.log").path

  // Full takeover: the previous plist is re-read, the old process is
  // unloaded (tolerant to "no such service"), the canonical plist is
  // overwritten and the service is loaded again. A repeated start of an
  // already running agent correctly changes owner/path (launchd keeps the
  // plan from the plist as of bootstrap time).
  let installer = AgentInstaller(launchctl: Launchctl(run: runProcess))
  let result = installer.install(agentBinary: agentBinary, logPath: logPath)

  if let writeError = result.writeError {
    eprint(String(format: L10n.tr("cli.plist.writeerror"), writeError))
    return 1
  }
  if result.binaryPathChanged {
    print(L10n.tr("cli.agent.tccRehint"))
  }
  if result.registered {
    print("NanoDictate agent started")
    return 0
  }
  let msg1 = result.bootstrapError
  let msg2 = result.loadError
  eprint(
    msg1.isEmpty
      ? L10n.tr("cli.bootstrap.nodata") : String(format: L10n.tr("cli.bootstrap.fail"), msg1))
  eprint(msg2.isEmpty ? L10n.tr("cli.load.nodata") : String(format: L10n.tr("cli.load.fail"), msg2))
  return 1
}

func cmdStop() -> Int32 {
  let target = "\(guiDomain)/\(agentServiceName)"
  let bootout = runProcess("/bin/launchctl", ["bootout", target])
  if bootout.status == 0 {
    print("NanoDictate agent stopped")
    return 0
  }
  // Legacy `launchctl unload` takes a plist PATH, not a service target
  // (bootout above already accepts the gui-domain target).
  let unload = runProcess("/bin/launchctl", ["unload", AgentService.canonicalURL().path])
  if unload.status == 0 {
    print("NanoDictate agent stopped")
    return 0
  }
  let msg1 = bootout.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
  let msg2 = unload.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
  eprint(
    msg1.isEmpty ? L10n.tr("cli.bootout.nodata") : String(format: L10n.tr("cli.bootout.fail"), msg1)
  )
  eprint(
    msg2.isEmpty ? L10n.tr("cli.unload.nodata") : String(format: L10n.tr("cli.unload.fail"), msg2))
  return 1
}

func cmdStatus() -> Int32 {
  let printResult = runProcess("/bin/launchctl", ["print", "\(guiDomain)/\(agentServiceName)"])
  let running = printResult.status == 0
  print(running ? "running" : "not running")

  let pgrep = runProcess("/usr/bin/pgrep", ["-f", "NanoDictateAgent"])
  if pgrep.status == 0 {
    let pids = pgrep.stdout.split(whereSeparator: \.isWhitespace).map(String.init)
    print("pid: \(pids.joined(separator: " "))")
  } else {
    print("pid: none")
  }

  do {
    let providers = try ProviderStore.loadProviders()
    if let active = ProviderStore.activeProvider {
      print("provider: \(active.name)")
    } else if providers.isEmpty {
      print("provider: \(L10n.tr("cli.no.providers"))")
    } else {
      print("provider: \(L10n.tr("cli.no.active"))")
    }
  } catch {
    print("provider: (\(error))")
  }

  if !FileManager.default.fileExists(atPath: AppConfig.defaultPath()) {
    print(L10n.tr("cli.config.hint"))
  }

  return running ? 0 : 1
}

/// "(empty)" for empty secrets, otherwise — first 4 + "***" + last 4 chars.
func secretDisplay(_ secret: String) -> String {
  secret.isEmpty ? L10n.tr("cli.placeholder.empty") : AppConfig.maskSecret(secret)
}

/// Asks in a TTY whether to overwrite the existing config. In a pipe — false.
func configOverwriteConfirmed(_ path: String) -> Bool {
  guard isTTY(), stdinIsTTY() else { return false }
  eprint(String(format: L10n.tr("cli.config.overwrite"), path))
  let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
  return answer == "y" || answer == "yes"
}

/// Writes the canon (config.example.toml) into the config (creating the
/// directory when needed) with 0600 permissions. Canon unavailable — a clear
/// error.
func writeConfigTemplate(path: String) -> Int32 {
  guard let example = AppConfig.exampleContent() else {
    eprint(L10n.tr("cli.config.example.notfound"))
    return 1
  }
  let fileManager = FileManager.default
  let dir = (path as NSString).deletingLastPathComponent
  do {
    try fileManager.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try Data(example.utf8)
      .write(to: URL(fileURLWithPath: path), options: .atomic)
    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
  } catch {
    eprint(String(format: L10n.tr("cli.config.writeerror"), path, "\(error)"))
    return 1
  }
  print(String(format: L10n.tr("cli.config.template"), path))
  print(L10n.tr("cli.config.fillserts"))
  return 0
}

/// `config set-key <provider> [key] [--stdin]` — api_key by a pointed
/// edit of the `[providers.<id>]` section. Key not passed: read from stdin
/// (with --stdin or in a pipe), otherwise — keyboard input. Warns when the
/// NANODICTATE_API_KEY env variable is active (it takes priority over the
/// file).
func cmdConfigSetKey(path: String, args: [String]) -> Int32 {
  guard let providerID = args.first else {
    eprint(L10n.tr("cli.setkey.usage"))
    return 1
  }
  let rest = Array(args.dropFirst())
  let useStdin = rest.contains("--stdin")
  // swiftlint:disable:next trailing_closure
  let keyArg = rest.first(where: { !$0.hasPrefix("--") })

  let value: String
  if let keyArg {
    value = keyArg
  } else if useStdin || !stdinIsTTY() {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    value = String(decoding: data, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  } else {
    eprint(String(format: L10n.tr("cli.setkey.prompt"), providerID))
    guard let line = readLine() else {
      eprint(L10n.tr("cli.setkey.cancelled"))
      return 1
    }
    value = line.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  guard !value.isEmpty else {
    eprint(L10n.tr("cli.setkey.empty"))
    return 1
  }
  guard !value.contains("\""), !value.contains("\\"), !value.contains("\n") else {
    eprint(L10n.tr("cli.setkey.invalid"))
    return 1
  }

  if let envKey = ProcessInfo.processInfo.environment["NANODICTATE_API_KEY"], !envKey.isEmpty {
    eprint(L10n.tr("cli.setkey.envwarn"))
    eprint(L10n.tr("cli.setkey.envnote"))
  }

  do {
    // Materialize the canon first (auto-copy), then patch the key: a fresh
    // config would otherwise contain only [providers.X] api_key and the canon
    // auto-copy would never run (cf. MenuActions.toggleLanguage).
    _ = try? AppConfig.load(from: nil)
    // writeProviderKeyValue expects a value in config-string format (with
    // quotes), like writeKeyValue for strings (cf. writeActiveProvider).
    try AppConfig.writeProviderKeyValue(
      providerID: providerID, key: "api_key", value: "\"\(value)\"", to: path)
  } catch {
    eprint(String(format: L10n.tr("cli.config.writeerror"), path, "\(error)"))
    return 1
  }
  print(String(format: L10n.tr("cli.setkey.updated"), providerID, path))
  return 0
}

/// Is stdin a terminal (for entering a key from the keyboard vs a pipe).
func stdinIsTTY() -> Bool {
  isatty(STDIN_FILENO) == 1
}

func cmdConfig(_ args: [String]) -> Int32 {
  let path = AppConfig.defaultPath()
  let fileManager = FileManager.default
  var exists = fileManager.fileExists(atPath: path)

  // `config path` — an alias of `config --path`.
  if args.first?.lowercased() == "path" || args.contains("--path") {
    print(path)
    return 0
  }

  // `config init [--force]` — create the template (does not overwrite
  // without confirmation).
  if args.first?.lowercased() == "init" {
    guard !exists || args.contains("--force") || configOverwriteConfirmed(path) else {
      eprint(String(format: L10n.tr("cli.config.exists"), path))
      eprint(L10n.tr("cli.config.forcehint"))
      return 1
    }
    return writeConfigTemplate(path: path)
  }

  // `config set-key <provider> [key]` — a pointed api_key edit in a section.
  if args.first?.lowercased() == "set-key" {
    return cmdConfigSetKey(path: path, args: Array(args.dropFirst()))
  }

  do {
    let config = try AppConfig.load(from: nil)
    // load() on a fresh machine creates the file itself (auto-copy of the
    // canon) — exists, computed above BEFORE load, is stale; re-read it for
    // the --show-file branch and the info output, otherwise we would print
    // "Config not found" with the file already created, and --show-file
    // would show the error text instead of the content.
    exists = fileManager.fileExists(atPath: path)

    if args.contains("--show-file") {
      if exists {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
          eprint(String(format: L10n.tr("cli.config.noread"), path))
          return 1
        }
        print(AppConfig.maskFileSecrets(in: content))
      } else {
        print(String(format: L10n.tr("cli.config.missing"), path))
      }
      return 0
    }

    print("path: \(path)")
    if !exists {
      print(String(format: L10n.tr("cli.config.missing"), path))
    }
    print("active_provider: \(config.activeProvider.isEmpty ? L10n.tr("cli.config.noset") : config.activeProvider)")
    print("base_url: \(config.baseURL)")
    print("model: \(config.model)")
    print("timeout_seconds: \(config.timeoutSeconds)")
    print("sounds_enabled: \(config.soundsEnabled)")
    print("double_alt_max_interval: \(config.doubleAltMaxInterval)")
    print("log_level: \(config.logLevel)")
    print("language: \(config.language)")
    print("chunked_final_pass: \(config.chunkedFinalPass.configValue)")
    print("api_key: \(secretDisplay(config.apiKey))")
    print("proxy_key: \(secretDisplay(config.proxyKey))")
    return 0
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
}

// MARK: - Providers (несколько STT-провайдеров)

func providerList() -> Int32 {
  do {
    let (activeID, providers) = try AppConfig.loadProvidersOnly(from: nil)
    guard !providers.isEmpty else {
      print(L10n.tr("cli.provider.nosections"))
      return 0
    }
    for provider in providers {
      let marker = provider.id == activeID ? "*" : " "
      let display = provider.name.isEmpty ? provider.id : provider.name
      print("\(marker) \(display) [\(provider.id)]")
      print("    base_url: \(provider.baseURL)")
      print("    model: \(provider.model)")
      print("    api_key: \(secretDisplay(provider.apiKey))")
      if let keyFile = provider.apiKeyFile {
        print("    api_key_file: \(keyFile)")
      }
      print("    proxy_key: \(secretDisplay(provider.proxyKey))")
    }
    print(L10n.tr("cli.provider.activeMarker"))
    return 0
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
}

func providerUse(_ name: String, _ args: [String]) -> Int32 {
  do {
    // Materialize the canon first (auto-copy), then set the active provider:
    // a fresh config would otherwise contain only active_provider and the
    // canon auto-copy would never run (cf. MenuActions.toggleLanguage).
    _ = try? AppConfig.load(from: nil)
    try ProviderStore.setActive(providerID: name)
  } catch let ProviderStoreError.unknownProvider(providerID: id, available: available) {
    eprint(String(format: L10n.tr("cli.provider.notfound"), id, available.joined(separator: ", ")))
    return 2
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
  print(String(format: L10n.tr("cli.provider.active"), name))
  return restartAgentIfNeeded(args)
}

/// Agent restart (--no-restart skips it). Common for config-changing
  /// commands: provider use and routing set/unset. The canonical plist is
  /// overwritten (the path does not go stale after a manager update), then
  /// kickstart -k; if the service is not loaded — a full install
/// (bootout → bootstrap).
func restartAgentIfNeeded(_ args: [String]) -> Int32 {
  if args.contains("--no-restart") {
    print(L10n.tr("cli.provider.norestart"))
    return 0
  }
  let agentBinary = findAgentBinaryPath()
  guard !agentBinary.isEmpty else {
    eprint(L10n.tr("cli.agent.notfound"))
    return 1
  }
  let logPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/NanoDictate/agent.log").path
  let installer = AgentInstaller(launchctl: Launchctl(run: runProcess))
  let result = installer.restart(agentBinary: agentBinary, logPath: logPath)

  if let writeError = result.writeError {
    eprint(String(format: L10n.tr("cli.plist.writeerror"), writeError))
    return 1
  }
  if result.binaryPathChanged {
    print(L10n.tr("cli.agent.tccRehint"))
  }
  if result.registered {
    print(L10n.tr("cli.provider.restart"))
    return 0
  }
  let msg = result.kickError.isEmpty ? result.bootstrapError : result.kickError
  eprint(String(format: L10n.tr("cli.provider.kickfail"), msg.isEmpty ? result.loadError : msg))
  return 1
}

func providerStatus() -> Int32 {
  let printResult = runProcess("/bin/launchctl", ["print", "\(guiDomain)/\(agentServiceName)"])
  let running = printResult.status == 0
  do {
    let providers = try ProviderStore.loadProviders()
    if let active = ProviderStore.activeProvider {
      print("active: \(active.name) [\(active.id)]")
      print("model: \(active.model)")
      print("base_url: \(active.baseURL)")
    } else if providers.isEmpty {
      print("active: \(L10n.tr("cli.no.providers"))")
    } else {
      print("active: \(L10n.tr("cli.no.active"))")
    }
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
  print(running ? "agent: running" : "agent: not running")
  return running ? 0 : 1
}

func providerShow(_ name: String) -> Int32 {
  do {
    let (activeID, providers) = try AppConfig.loadProvidersOnly(from: nil)
    guard let provider = providers.first(where: { $0.id == name }) else {
      let available = providers.map(\.id)
      eprint(
        String(format: L10n.tr("cli.provider.notfound"), name, available.joined(separator: ", ")))
      return 2
    }
    print("id: \(provider.id)")
    print("name: \(provider.name.isEmpty ? provider.id : provider.name)")
    print("active: \(provider.id == activeID)")
    print("base_url: \(provider.baseURL)")
    print("model: \(provider.model)")
    if provider.apiKey.isEmpty {
      print("api_key: \(L10n.tr("cli.config.noset"))")
      print(L10n.tr("cli.config.secretWarning"))
    } else {
      print("api_key: \(secretDisplay(provider.apiKey))")
    }
    if let keyFile = provider.apiKeyFile {
      let expanded = (keyFile as NSString).expandingTildeInPath
      print("api_key_file: \(keyFile)")
      if !FileManager.default.fileExists(atPath: expanded) {
        print(String(format: L10n.tr("cli.config.secretFileMissing"), expanded))
      }
    }
    if provider.proxyKey.isEmpty {
      print("proxy_key: \(L10n.tr("cli.config.noset"))")
    } else {
      print("proxy_key: \(secretDisplay(provider.proxyKey))")
    }
    return 0
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
}

func cmdProvider(_ args: [String]) -> Int32 {
  switch args.first?.lowercased() {
  case "list":
    return providerList()
  case "use", "set":
    let rest = Array(args.dropFirst())
    // --no-restart is not positional: recognized anywhere (incl. before the
    // name — otherwise it would go into validation as an invalid id).
    guard let name = rest.first(where: { $0 != "--no-restart" }) else {
      eprint(L10n.tr("usage.provider.use"))
      return 1
    }
    return providerUse(name, rest)
  case "status":
    return providerStatus()
  case "show":
    guard let name = args.dropFirst().first else {
      eprint(L10n.tr("usage.provider.show"))
      return 1
    }
    return providerShow(name)
  default:
    eprint(L10n.tr("usage.provider"))
    return 1
  }
}

// MARK: - STT routing by roles ([routing])

  /// `nanodictate routing [show]`: roles from the [routing] section and
/// their effective values (fallback to the active provider on an
/// empty/unknown role). Tolerant parsing like provider list — the display
/// works even with a stale active_provider.
func routingShow() -> Int32 {
  let path = AppConfig.defaultPath()
  guard FileManager.default.fileExists(atPath: path) else {
    print(String(format: L10n.tr("cli.config.missing"), path))
    return 0
  }
  let (activeID, providers) = (try? AppConfig.loadProvidersOnly(from: nil)) ?? ("", [])
  // routing is parsed only in the full parse (a coarse fallback to the
  // defaults with a broken active_provider — fixed by the provider use
  // command).
  let config = (try? AppConfig.load(from: nil)) ?? AppConfig.defaults
  let ids = providers.map(\.id)
  let seg = config.routing.segmentProvider
  let fin = config.routing.finalProvider
  let activeDisplay = activeID.isEmpty ? L10n.tr("cli.config.unset") : activeID
  func effective(_ role: String) -> String {
    !role.isEmpty && ids.contains(role)
      ? role
      : (activeID.isEmpty
        ? L10n.tr("cli.config.unset") : "\(activeID) \(L10n.tr("cli.config.active"))")
  }
  print("active_provider: \(activeDisplay)")
  print("segment_provider: \(seg.isEmpty ? L10n.tr("cli.config.unset") : seg)")
  print("final_provider: \(fin.isEmpty ? L10n.tr("cli.config.unset") : fin)")
  print("segment (effective): \(effective(seg))")
  print("final (effective): \(effective(fin))")
  return 0
}

/// Role key in the config ([routing]); nil — unknown role.
func routingKey(for role: String) -> String? {
  switch role {
  case "segment": return "segment_provider"
  case "final": return "final_provider"
  default: return nil
  }
}

/// `nanodictate routing set segment|final <id> [--no-restart]`: point edit
/// of a role key in [routing]. Id validation against [providers.X] sections
/// like provider use; atomic write + chmod 600; agent restart (unless
/// --no-restart). The role takes effect on agent restart.
func routingSet(role: String, providerID: String, args: [String]) -> Int32 {
  guard let key = routingKey(for: role) else {
    eprint(L10n.tr("cli.routing.usage"))
    return 1
  }
  do {
    // Materialize the canon first (auto-copy), then validate the route id:
    // a fresh config would otherwise contain only [routing] and the canon
    // auto-copy would never run (cf. MenuActions.toggleLanguage).
    _ = try? AppConfig.load(from: nil)
    let (_, providers) = try AppConfig.loadProvidersOnly(from: nil)
    guard providers.contains(where: { $0.id == providerID }) else {
      let available = providers.map(\.id)
      eprint(
        String(
          format: L10n.tr("cli.routing.noexist"), providerID, available.joined(separator: ", ")))
      eprint(L10n.tr("cli.routing.listHint"))
      return 2
    }
    try AppConfig.writeRoutingKeyValue(
      key: key, value: "\"\(providerID)\"", to: AppConfig.defaultPath())
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
  print(String(format: L10n.tr("cli.routing.role"), role, providerID))
  return restartAgentIfNeeded(args)
}

/// `nanodictate routing unset segment|final [--no-restart]`: clear a role
/// (an empty value is written — the resolver falls back to the active
/// provider).
func routingUnset(role: String, args: [String]) -> Int32 {
  guard let key = routingKey(for: role) else {
    eprint(L10n.tr("cli.routing.unset.usage"))
    return 1
  }
  do {
    // Materialize the canon first (auto-copy), then patch the key: a fresh
    // config would otherwise contain only [routing] and the canon auto-copy
    // would never run (cf. MenuActions.toggleLanguage).
    _ = try? AppConfig.load(from: nil)
    try AppConfig.writeRoutingKeyValue(key: key, value: "\"\"", to: AppConfig.defaultPath())
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
  print(String(format: L10n.tr("cli.routing.reset"), role))
  return restartAgentIfNeeded(args)
}

func cmdRouting(_ args: [String]) -> Int32 {
  switch args.first?.lowercased() {
  case nil, "show", "status":
    return routingShow()
  case "set":
    let rest = Array(args.dropFirst())
    // --no-restart is not positional: recognized anywhere (incl. before
    // the role/name — otherwise it would go into validation as an invalid id).
    let positional = rest.filter { $0 != "--no-restart" }
    guard let role = positional.first, let providerID = positional.dropFirst().first else {
      eprint(L10n.tr("cli.routing.usage"))
      return 1
    }
    return routingSet(role: role, providerID: providerID, args: rest)
  case "unset":
    let rest = Array(args.dropFirst())
    let positional = rest.filter { $0 != "--no-restart" }
    guard let role = positional.first else {
      eprint(L10n.tr("cli.routing.unset.usage"))
      return 1
    }
    return routingUnset(role: role, args: rest)
  default:
    eprint(L10n.tr("cli.routing.main.usage"))
    return 1
  }
}

// swiftlint:disable:next cyclomatic_complexity function_body_length
func cmdTranscribe(_ args: [String]) -> Int32 {
  // Batch flags (--provider/--out/--max-segment/--overlap/--no-progress/
  // --resume) switch to batch mode; without them — one-shot transcription as before.
  var batch = BatchTranscribeOptions()
  var batchRequested = false
  var file: String?
  var i = 0
  while i < args.count {
    let argument = args[i]
    switch argument {
    case "--provider":
      guard i + 1 < args.count else {
        eprint(L10n.tr("cli.flag.provider"))
        return 1
      }
      batch.providerID = args[i + 1]
      i += 2
      batchRequested = true
    case "--out":
      guard i + 1 < args.count else {
        eprint(L10n.tr("cli.flag.out"))
        return 1
      }
      batch.outPath = args[i + 1]
      i += 2
      batchRequested = true
    case "--max-segment":
      guard i + 1 < args.count, let value = Double(args[i + 1]), value.isFinite, value > 0, value <= 3600 else {
        eprint(L10n.tr("cli.flag.maxsegment"))
        return 1
      }
      batch.maxSegment = value
      i += 2
      batchRequested = true
    case "--overlap":
      guard i + 1 < args.count, let value = Double(args[i + 1]), value.isFinite, value >= 0, value <= 3600 else {
        eprint(L10n.tr("cli.flag.overlap"))
        return 1
      }
      batch.overlap = value
      i += 2
      batchRequested = true
    case "--no-progress":
      batch.showProgress = false
      i += 1
      batchRequested = true
    case "--cut-at-pauses":
      batch.cutAtPauses = true
      i += 1
      batchRequested = true
    case "--no-cut-at-pauses":
      batch.cutAtPauses = false
      i += 1
      batchRequested = true
    case "--resume":
      batch.resume = true
      i += 1
      batchRequested = true
    case "--parallel":
      guard i + 1 < args.count, let value = Int(args[i + 1]), value >= 1 else {
        eprint(L10n.tr("cli.flag.parallel"))
        return 1
      }
      batch.maxConcurrent = value
      i += 2
      batchRequested = true
    case "--json":
      batch.json = true
      i += 1
    case "--help", "-h":
      eprint(usageTranscribeBatch)
      return 0
    default:
      if argument.hasPrefix("-") {
        eprint(String(format: L10n.tr("cli.flag.unknown"), argument))
        eprint(usageTranscribeBatch)
        return 1
      }
      guard file == nil else {
        eprint(String(format: L10n.tr("cli.flag.extra"), argument))
        return 1
      }
      file = argument
      i += 1
    }
  }
  guard let file else {
    eprint(L10n.tr("cli.transcribe.nofile"))
    eprint(usageTranscribeBatch)
    return 1
  }
  if !batchRequested {
    return cmdTranscribeLegacy(file, json: batch.json)
  }
  return cmdTranscribeBatch(file, options: batch)
}

struct BatchTranscribeOptions {
  var providerID = "gigaam"
  var outPath: String?
  var maxSegment: TimeInterval = 30
  var overlap: TimeInterval = 2.5
  var maxConcurrent = 1
  var showProgress = true
  // ON by default: split at speech pauses ≥ 0.3 s (per the "Long speech
  // practice" guide). --no-cut-at-pauses reverts to fixed-length chunks
  // (for compatibility with old-run checkpoints).
  var cutAtPauses = true
  var resume = false
  var json = false
}

// swiftlint:disable indentation_width
var usageTranscribeBatch: String {
  """
    \(L10n.tr("usage.transcribe"))
    \(L10n.tr("usage.batch"))
      \(L10n.tr("usage.batch.desc"))
  """
}
// swiftlint:enable indentation_width

func formatClock(_ seconds: TimeInterval) -> String {
  let totalSeconds = max(0, Int(seconds.rounded()))
  return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
}

/// Stable string stamp (djb2 over UTF-8 bytes) for a checkpoint key.
/// `String.hashValue` is not suitable: randomized across processes.
func stableCheckpointStamp(_ string: String) -> String {
  var hash: UInt64 = 5381
  for byte in string.utf8 {
    hash = (hash &* 33) &+ UInt64(byte)
  }
  return String(hash, radix: 16)
}

/// One batch-mode progress line on stderr, rewritten with \r
/// (no \n until done). One shared instance per run — atomic redraws
/// under NSLock. Format:
///   [12/84] ████████████░░░░░░░░░░ 33% · ~4 min left · avg 7.2s/chunk
/// finish() emits a newline (before the summary/errors); a repeated
/// finish() is a no-op. When disabled (--no-progress) it writes nothing.
final class BatchProgressBar {
  private let lock = NSLock()
  private let enabled: Bool
  private let width: Int
  private var finished = false

  init(enabled: Bool, width: Int = 24) {
    self.enabled = enabled
    self.width = width
  }

  /// Redraw the line. `completed` — count of finished chunks (N of [N/M]),
  /// `elapsed` — seconds since the run start.
  func update(completed: Int, total: Int, elapsed: TimeInterval) {
    lock.lock()
    defer { lock.unlock() }
    guard enabled, !finished else { return }
    let pct = total <= 0 ? 1.0 : min(1.0, max(0, Double(completed) / Double(total)))
    let filled = Int((pct * Double(width)).rounded())
    let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
    let avg = completed > 0 ? elapsed / Double(completed) : 0
    let eta = avg * Double(max(0, total - completed))
    let percent = Int((pct * 100).rounded())
    let line = String(
      format: "\u{1B}[2K\r[%d/%d] %@ %3d%% · %@ · " + L10n.tr("progress.avgPerChunk"),
      completed,
      total,
      bar,
      percent,
      BatchProgressBar.etaText(eta),
      avg
    )
    FileHandle.standardError.write(Data(line.utf8))
  }

  /// Close the line with a newline (before the summary/error). Idempotent.
  func finish() {
    lock.lock()
    defer { lock.unlock() }
    guard enabled, !finished else { return }
    finished = true
    FileHandle.standardError.write(Data("\u{1B}[2K\r\n".utf8))
  }

  /// "~45 sec" / "~4 min" / "~1 h 12 min" (rounded up — we do not promise
  /// extra time).
  private static func etaText(_ seconds: TimeInterval) -> String {
    let totalSeconds = Int(seconds.rounded(.up))
    if totalSeconds < 60 {
      return String(format: L10n.tr("progress.eta.sec"), totalSeconds)
    }
    let minutes = totalSeconds / 60
    if minutes < 60 {
      return String(format: L10n.tr("progress.eta.min"), minutes)
    }
    let hours = minutes / 60
    let remainingMinutes = minutes % 60
    if remainingMinutes == 0 {
      return String(format: L10n.tr("progress.eta.hour"), hours)
    }
    return String(format: L10n.tr("progress.eta.hm"), hours, remainingMinutes)
  }
}

// swiftlint:disable:next cyclomatic_complexity function_body_length
func cmdTranscribeBatch(_ file: String, options: BatchTranscribeOptions) -> Int32 {
  let fileManager = FileManager.default

  // 1. Config and provider (all from config.toml, nothing hardcoded).
  let config: AppConfig
  do { config = try AppConfig.load(from: nil) } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
  // swiftlint:disable:next trailing_closure
  var provider = config.providers.first(where: { $0.id == options.providerID })
  if provider == nil, options.providerID == "gigaam" {
    // Canon (config.example.toml) has no gigaam section — airubiz is
    // active there: fall back to the active provider, else the first
    // available, so batch mode works out-of-the-box without a flag edit.
    let active: AppConfig.Provider? = (try? ProviderStore.loadProviders())
      .flatMap { list in
        // swiftlint:disable:next trailing_closure
        list.first(where: { $0.isActive }).flatMap { active in
          // swiftlint:disable:next trailing_closure
          config.providers.first(where: { $0.id == active.id })
        }
      }
    let fallback = active ?? config.providers.first
    if let fallback {
      eprint(String(format: L10n.tr("cli.transcribe.warn"), fallback.id))
      provider = fallback
    }
  }
  guard let provider else {
    let available = config.providers.map(\.id).joined(separator: ", ")
    eprint(String(format: L10n.tr("cli.transcribe.noprovider"), options.providerID, available))
    return 1
  }
  guard !ProviderRequestBuilder.resolveBaseURL(provider.baseURL, for: provider.id).isEmpty else {
    eprint(String(format: L10n.tr("cli.transcribe.nourl"), provider.id))
    return 1
  }

  let resolvedModel = ProviderRequestBuilder.resolveModel(provider.model, for: provider.id)
  if ProviderRequestBuilder.isRealtime(adapterID: provider.id, model: resolvedModel) {
    eprint(String(format: L10n.tr("cli.batch.realtimeUnsupported"), provider.id))
    return 1
  }

  // 2. Convert to 16 kHz mono PCM16 WAV, STREAMING without loading into RAM.
  // Try to open the input directly (on-demand read windows from the file):
  // if not PCM16 WAV or not 16 kHz mono — afconvert to a temp file
  // (the temp lives until the run ends — run(fileURL:) reads windows from it).
  let inputURL = URL(fileURLWithPath: file)
  var wavURL = inputURL
  var tempWavURL: URL?
  var wavSampleCount = 0
  var wavSampleRate = 0
  do {
    let probe = try WAVFilePCMBatchContent(wavURL: wavURL)
    guard probe.sampleRate == 16000, probe.channels == 1 else {
      throw WAVFilePCMBatchContent.WAVFileError.invalidWAV
    }
    // The probe is needed ONLY for the summary (sampleCount/sampleRate):
    // take the values and release the object — its FileHandle closes in
    // deinit, and run(fileURL:) reopens the file with its own read windows.
    wavSampleCount = probe.sampleCount
    wavSampleRate = probe.sampleRate
  } catch {
    // Why the probe failed:
    // fileNotFound/ioError — the file is physically unavailable, afconvert
    // conversion will not help — show the original error and exit.
    if let probeError = error as? WAVFilePCMBatchContent.WAVFileError,
      case .fileNotFound = probeError
    {  // swiftlint:disable:this opening_brace
      eprint(String(format: L10n.tr("cli.transcribe.filenotfound"), file))
      return 1
    }
    if let probeError = error as? WAVFilePCMBatchContent.WAVFileError,
      case let .ioError(message) = probeError
    {  // swiftlint:disable:this opening_brace
      eprint(String(format: L10n.tr("cli.transcribe.readerror"), file, message))
      return 1
    }
    // invalidWAV (not PCM16 WAV / not 16 kHz mono) — regular case:
    // afconvert to a temp file (the temp lives until the run ends —
    // run(fileURL:) reads windows from it).
    let converted = fileManager.temporaryDirectory.appendingPathComponent(
      "nanodictate-batch-\(UUID().uuidString).wav")
    let conv = runProcess(
      "/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", file, converted.path])
    guard conv.status == 0 else {
      let msg = conv.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      eprint(
        String(format: L10n.tr("cli.transcribe.waverror"), file, msg.isEmpty ? conv.stdout : msg))
      return 1
    }
    tempWavURL = converted
    wavURL = converted
    guard let content = try? WAVFilePCMBatchContent(wavURL: converted) else {
      eprint(String(format: L10n.tr("cli.transcribe.converror"), converted.path))
      try? fileManager.removeItem(at: converted)
      return 1
    }
    wavSampleCount = content.sampleCount
    wavSampleRate = content.sampleRate
  }

  // Immutable copies for capture in the Task (var cannot be captured in an
  // @Sendable closure): after this block neither wavURL, tempWavURL,
  // nor the summary counters change.
  let batchWavURL = wavURL
  let tempWavForCleanup = tempWavURL
  let batchSampleCount = wavSampleCount
  let batchSampleRate = wavSampleRate

  // 3. Checkpoint: next to --out, else a stable path in the temp folder.
  // The temp checkpoint key includes the STAMP OF THE FULL FILE PATH
  // (different files with the same name do not collide) + the provider +
  // maxSegment + overlap (chunking depends on both).
  let checkpointPath: String
  if let out = options.outPath {
    checkpointPath = out + ".checkpoint.json"
  } else {
    // Chunking depends on the chunking parameters; pause alignment
    // (--cut-at-pauses, ON by default) sets different boundaries —
    // the "-pause" suffix in the checkpoint key. Old checkpoints without
    // the suffix (fixed chunking, before pause alignment landed) are
    // inherently incompatible and correctly ignored by resume.
    let pauseFactor = options.cutAtPauses ? "-pause" : ""
    // Overlap in the key is encoded in milliseconds so 2.5 and 2 (and any
    // fractional second) get distinct checkpoint identities — Int(2.5) and
    // Int(2.0) both truncated to 2 and shared one key. Equivalence: an
    // integer-second overlap 2/5/10 now reads 2000/5000/10000. Old pre-fix
    // temp checkpoints keyed "-2-"/"-5-"/"-10-" no longer match the new key
    // and are correctly ignored by resume — same policy as "-pause" above.
    let overlapKey = Int((options.overlap * 1000).rounded())
    // maxSegment in the key is also encoded in milliseconds — Int(30.5) and
    // Int(30) both truncated to 30, but 30500 and 30000 differ, so fractional
    // second values get distinct checkpoint identities (same policy as
    // overlap above). Old pre-fix temp checkpoints keyed "-30-" no longer
    // match the new key and are correctly ignored by resume.
    let maxSegmentKey = Int((options.maxSegment * 1000).rounded())
    let checkpointName =
      "nanodictate-batch-\(stableCheckpointStamp(inputURL.path))-\(provider.id)-"
      + "\(maxSegmentKey)-\(overlapKey)\(pauseFactor).checkpoint.json"
    checkpointPath = fileManager.temporaryDirectory.appendingPathComponent(checkpointName).path
  }
  if options.resume, !fileManager.fileExists(atPath: checkpointPath) {
    eprint(String(format: L10n.tr("progress.noresume"), checkpointPath))
  }
  let sourcePath = inputURL.path
  if options.resume, fileManager.fileExists(atPath: checkpointPath) {
    if let checkpoint = try? BatchTranscriber.loadCheckpoint(from: checkpointPath) {
      if checkpoint.sourceFile != sourcePath {
        eprint(
          String(format: L10n.tr("progress.badcheckpoint"), checkpointPath, checkpoint.sourceFile))
      }
    }
  }

  // 4. Real chunk transport: request by provider fields + Retry-After.
  // The env key is scoped to the ACTIVE provider (the same active-id
  // convention as in NanoDictateAgent: empty active_provider → first in
  // order): an explicit --provider with its own key gets its key, without
  // a key — empty (the request fails normally), the env key does not leak
  // to foreign sections.
  let batchTransportKind = provider.transport.isEmpty ? config.transport : provider.transport
  let batchHTTPProxy = provider.httpProxy.isEmpty ? config.httpProxy : provider.httpProxy
  let batchProxyUser = provider.proxyUser.isEmpty ? config.proxyUser : provider.proxyUser
  let batchProxyPassword =
    provider.proxyPassword.isEmpty ? config.proxyPassword : provider.proxyPassword
  let transport: BatchHTTPTransport
  if batchTransportKind.lowercased() == "proxy" {
    let endpoint: ProxyEndpoint
    do {
      endpoint = try ProxyEndpoint.parse(
        batchHTTPProxy, username: batchProxyUser, password: batchProxyPassword)
    } catch {
      eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
      if let tempWav = tempWavURL {
        try? fileManager.removeItem(at: tempWav)
      }
      return 1
    }
    // Full-transfer budget stays the batch `timeout_seconds`; the CONNECT
    // bound is configured separately inside the proxy session.
    let resourceTimeout =
      config.timeoutSeconds > 0
      ? config.timeoutSeconds : ProxyTransportSupport.defaultResourceTimeout
    transport = URLSessionBatchTransport(proxy: endpoint, resourceTimeout: resourceTimeout)
  } else {
    transport = URLSessionBatchTransport()
  }
  let activeAdapterID: String? =
    config.activeProvider.isEmpty
    ? config.providers.first?.id
    : config.activeProvider
  let apiKey = RetryProvider.resolveAPIKey(for: provider, activeProviderID: activeAdapterID)
  let language = config.language
  let bias = STTContextualBias(
    vocabulary: config.vocabulary, extraLanguages: config.extraLanguages)
  let sendOne: BatchTranscriber.SendOne = { _, wav, chunkIndex, prompt in
    guard
      let prepared = BatchRequestBuilder.makeRequest(
        provider: provider,
        apiKey: apiKey,
        language: language,
        timeout: config.timeoutSeconds,
        wav: wav,
        chunkIndex: chunkIndex,
        batchParams: BatchSTTParams(prompt: prompt),
        proxyKey: provider.proxyKey,
        proxyKeyHeader: provider.proxyKeyHeader.isEmpty
          ? config.proxyKeyHeader : provider.proxyKeyHeader,
        bias: bias
      )
    else {
      throw BatchHTTPError.invalidResponse(
        String(format: L10n.tr("cli.batch.badBaseUrl"), provider.id))
    }
    let response: BatchHTTPResponse
    do {
      response = try await transport.send(request: prepared.request)
    } catch let batchError as BatchHTTPError {
      // Keep the transport's own classification (status, Retry-After):
      // wrapping it as .network would lose the non-retryable 4xx/auth
      // decision. Origin 5xx stay normal provider responses here.
      throw batchError
    } catch {
      throw BatchHTTPError.network(error.localizedDescription)
    }
    guard (200...299).contains(response.status) else {
      let snippet = String(decoding: response.body, as: UTF8.self)
      throw BatchHTTPError.http(
        response.status,
        message: String(snippet.prefix(300)),
        retryAfter: response.retryAfterSeconds
      )
    }
    do {
      // Chunk response text parsed by the shared engine (canonical
      // transcript policy); transport stays native URLSession.
      return try RustEngine.parseTranscriptResponse(
        body: response.body, path: prepared.transcriptPath
      ).text
      .trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
      throw BatchHTTPError.invalidResponse(
        String(format: L10n.tr("cli.batch.parseError"), "\(error)"))
    }
  }

  // 4b. One shared progress bar per run (atomic redraws).
  let progressBar = BatchProgressBar(enabled: options.showProgress)

  Task {
    do {
      let outcome = try await BatchTranscriber.run(
        fileURL: batchWavURL,
        maxSegment: options.maxSegment,
        overlap: options.overlap,
        providerID: provider.id,
        sourceFile: sourcePath,
        checkpointPath: checkpointPath,
        resume: options.resume,
        sendOne: sendOne,
        delay: { seconds in
          if seconds > 0 {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
          }
        },
        maxConcurrent: options.maxConcurrent,
        cutAtPauses: options.cutAtPauses,
        // swiftlint:disable:next trailing_closure
        onProgress: { completedChunks, totalChunks, _, _, elapsed, _ in
          progressBar.update(completed: completedChunks, total: totalChunks, elapsed: elapsed)
        }
      )
      progressBar.finish()  // newline before the summary/errors (no defer: exit never returns)

      // 5. Text: to --out (atomically) or to stdout. To a file — with a
      // trailing newline (empty text — empty file, no bare \n).
      if let out = options.outPath {
        do {
          let content = outcome.text.isEmpty ? outcome.text : outcome.text + "\n"
          try content.write(to: URL(fileURLWithPath: out), atomically: true, encoding: .utf8)
        } catch {
          eprint(String(format: L10n.tr("cli.transcribe.writeError"), out, "\(error)"))
          if let tempWav = tempWavForCleanup {
            try? FileManager.default.removeItem(at: tempWav)
          }
          exit(1)
        }
      } else {
        print(outcome.text)
      }

      if let tempWav = tempWavForCleanup {
        try? FileManager.default.removeItem(at: tempWav)
      }  // read windows done

      // 6. Summary to stderr.
      let duration = Double(batchSampleCount) / Double(batchSampleRate)
      var summary = String(
        format: L10n.tr("progress.summary"),
        formatClock(duration),
        outcome.totalSegments,
        outcome.okCount,
        outcome.skippedCount,
        Int(outcome.elapsed)
      )
      if !outcome.skippedIndexes.isEmpty {
        summary += String(
          format: L10n.tr("progress.skipped"),
          outcome.skippedIndexes.map(String.init).joined(separator: ", "))
      }
      eprint(summary)
      eprint(String(format: L10n.tr("progress.checkpoint"), checkpointPath))

      // 7. --json: as in one-shot mode — transcription_raw.json next to the FILE
      // (in batch mode this is a copy of the checkpoint with chunk texts).
      if options.json {
        let rawURL = inputURL.deletingLastPathComponent().appendingPathComponent(
          "transcription_raw.json")
        do {
          try Data(contentsOf: URL(fileURLWithPath: checkpointPath)).write(
            to: rawURL, options: .atomic)
          eprint(String(format: L10n.tr("progress.jsonsaved"), rawURL.path))
        } catch {
          eprint(String(format: L10n.tr("progress.jsonfail"), rawURL.path, "\(error)"))
        }
      }
      exit(0)
    } catch {
      progressBar.finish()  // newline before the error (no defer: exit never returns)
      if let tempWav = tempWavForCleanup {
        try? FileManager.default.removeItem(at: tempWav)
      }  // converted temp WAV no longer needed: --resume re-converts from the source
      eprint(String(format: L10n.tr("cli.error.generic"), "\(error)"))
      exit(1)
    }
  }

  // Keep the main thread alive until the async batch finishes (it exits above).
  RunLoop.main.run()
  return 1  // unreachable
}

// swiftlint:disable:next function_body_length
func cmdTranscribeLegacy(_ file: String, json: Bool) -> Int32 {
  let fileManager = FileManager.default
  let inputURL = URL(fileURLWithPath: file)

  var wavURL = inputURL
  var tempWavURL: URL?
  if inputURL.pathExtension.lowercased() != "wav" {
    let converted = fileManager.temporaryDirectory.appendingPathComponent(
      "nanodictate-\(UUID().uuidString).wav")
    let conv = runProcess(
      "/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", file, converted.path])
    guard conv.status == 0 else {
      let msg = conv.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      eprint(
        String(format: L10n.tr("cli.transcribe.waverror"), file, msg.isEmpty ? conv.stdout : msg))
      return 1
    }
    tempWavURL = converted
    wavURL = converted
  }

  let data: Data
  do {
    data = try Data(contentsOf: wavURL)
  } catch {
    eprint(String(format: L10n.tr("cli.transcribe.readerror"), wavURL.path, "\(error)"))
    if let tempWav = tempWavURL {
      try? fileManager.removeItem(at: tempWav)
    }
    return 1
  }
  // WAV data is loaded; the converted temp file is no longer needed.
  if let tempWav = tempWavURL {
    try? fileManager.removeItem(at: tempWav)
  }

  let config: AppConfig
  do {
    config = try AppConfig.load(from: nil)
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }

  // Active provider = request adapter (as in NanoDictateAgent): on an empty
  // active_provider — the first provider in order, else its id.
  let activeAdapterID: String? =
    config.activeProvider.isEmpty
    ? config.providers.first?.id
    : config.activeProvider
  let transcriber = Transcriber(
    baseURL: config.baseURL,
    model: config.model,
    apiKey: config.apiKey,
    proxyKey: config.proxyKey,
    proxyKeyHeader: config.proxyKeyHeader,
    language: config.language,
    timeout: config.timeoutSeconds,
    logLevel: config.logLevel,
    transportKind: config.transport,
    cookieRelayProvider: config.transport == "cookie-relay"
      ? CookieRelayProvider.makeForCookieRelay(baseURL: config.baseURL)
      : nil,
    httpProxy: config.httpProxy,
    proxyUser: config.proxyUser,
    proxyPassword: config.proxyPassword,
    adapterID: activeAdapterID,
    contextualBias: STTContextualBias(
      vocabulary: config.vocabulary, extraLanguages: config.extraLanguages)
  )
  // Data is always WAV (non-WAV is converted above). The upload container
  // follows `upload_format` through the model profile capabilities; the
  // Transcriber FLAC-encodes the WAV bytes per provider request when FLAC is
  // selected, so bytes always match metadata.
  let filename = "audio.wav"
  let rawURL = inputURL.deletingLastPathComponent().appendingPathComponent("transcription_raw.json")
  let uploadFormat = config.effectiveUploadFormat(
    adapterID: activeAdapterID ?? "", model: config.model)

  Task {
    do {
      let result = try await transcriber.transcribe(
        wav: data, filename: filename, audioFormat: uploadFormat)
      print(result.text)
      if json {
        do {
          try result.rawData.write(to: rawURL, options: .atomic)
          print(String(format: L10n.tr("progress.jsonsaved"), rawURL.path))
        } catch {
          eprint(String(format: L10n.tr("progress.jsonfail"), rawURL.path, "\(error)"))
        }
      }
      exit(0)
    } catch {
      eprint(String(format: L10n.tr("cli.error.generic"), "\(error)"))
      exit(1)
    }
  }

  // Keep the main thread alive until the async transcribe finishes (it exits above).
  RunLoop.main.run()
  return 1  // unreachable
}

func cmdLogs() -> Int32 {
  let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/NanoDictate/agent.log")
  guard FileManager.default.fileExists(atPath: logURL.path) else {
    print(L10n.tr("cli.logs.notfound"))
    return 1
  }
  let body = readLogFile(maxLines: 50).joined(separator: "\n")
  if !body.isEmpty {
    print(body)
  }
  return 0
}

// MARK: - Last text and retry with another provider

/// `nanodictate last`: the last recognized text from the agent's state file
/// `~/Library/Application Support/NanoDictate/last_text.txt` (written by the
/// agent on every successful insert, retry included; mode 0600). The text is
/// deliberately NOT parsed from agent.log — the transcript never goes into
/// the log (CWE-532).
func cmdLast() -> Int32 {
  let base =
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ?? FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support")
  let stateURL = base.appendingPathComponent("NanoDictate/last_text.txt", isDirectory: false)
  guard
    let content = try? String(contentsOf: stateURL, encoding: .utf8),
    !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  else {
    print(L10n.tr("cli.last.notext"))
    return 1
  }
  print(content.trimmingCharacters(in: .whitespacesAndNewlines))
  return 0
}

/// `nanodictate retry <provider>`: asks the agent to re-recognize the last
/// WAV (it lives in the agent's memory) with the given provider. Via
/// DistributedNotificationCenter — the insert is done by the AGENT itself
/// (it already has the Accessibility right and the familiar
/// insert/review path).
func cmdRetry(_ name: String) -> Int32 {
  let providers: [AppConfig.Provider]
  do {
    providers = try AppConfig.loadProvidersOnly(from: nil).providers
  } catch {
    eprint(String(format: L10n.tr("cli.flag.configload"), "\(error)"))
    return 1
  }
  guard let provider = providers.first(where: { $0.id == name }) else {
    let available = providers.map(\.id)
    eprint(
      String(format: L10n.tr("cli.provider.notfound"), name, available.joined(separator: ", ")))
    return 2
  }
  let target = "\(guiDomain)/\(agentServiceName)"
  let running = runProcess("/bin/launchctl", ["print", target]).status == 0
  guard running else {
    eprint(L10n.tr("cli.retry.notrunning"))
    return 1
  }
  DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("com.nanodictate.agent.retryRequest"),
    object: nil,
    userInfo: ["provider": name],
    deliverImmediately: true
  )
  let display = provider.name.isEmpty ? provider.id : provider.name
  print(String(format: L10n.tr("cli.retry.sent"), display, provider.id))
  return 0
}

/// Provider ids in one line (hint for retry usage).
func providerNamesText() -> String {
  let ids = (try? AppConfig.loadProvidersOnly(from: nil).providers.map(\.id)) ?? []
  return ids.isEmpty ? L10n.tr("cli.provider.nosections") : ids.joined(separator: ", ")
}

// MARK: - Benchmark (STT quality/latency/bandwidth harness)

/// `nanodictate benchmark --local [--json <path>] [--markdown <path>]`: runs
/// the deterministic synthetic benchmark (no network, no secrets) comparing
/// two reference STT configurations and prints a human-readable summary.
/// `--live` is opt-in and requires NANODICTATE_BENCHMARK_LIVE=1; it sends
/// fixture audio to the configured active provider. Synthetic fixtures are
/// tones, not speech, so --live requires --live-wav-dir speech audio for
/// quality scoring; fixtures without readable speech are skipped, never scored.
func cmdBenchmark(_ args: [String]) -> Int32 {
  var jsonPath: String?
  var markdownPath: String?
  var liveWavDir: String?
  var live = false
  var i = 0
  while i < args.count {
    switch args[i] {
    case "--json":
      guard i + 1 < args.count else {
        eprint("benchmark: --json requires a path")
        return 1
      }
      jsonPath = args[i + 1]
      i += 2
    case "--markdown":
      guard i + 1 < args.count else {
        eprint("benchmark: --markdown requires a path")
        return 1
      }
      markdownPath = args[i + 1]
      i += 2
    case "--live-wav-dir":
      guard i + 1 < args.count else {
        eprint("benchmark: --live-wav-dir requires a directory")
        return 1
      }
      liveWavDir = args[i + 1]
      i += 2
    case "--live":
      live = true
      i += 1
    case "--local", "--help", "-h":
      if args[i] == "--help" || args[i] == "-h" {
        print("Usage: nanodictate benchmark [--local] [--live] [--json <path>]")
        print("  --markdown <path> --live-wav-dir <dir>")
        print("  --local (default): deterministic synthetic run, no network.")
        print("  --live: send fixture audio to the active provider.")
        print("    Requires NANODICTATE_BENCHMARK_LIVE=1 (opt-in, uses API key).")
        print("    --live-wav-dir <dir>: <fixture-id>.wav speech for live WER.")
        return 0
      }
      i += 1
    default:
      eprint("benchmark: unknown flag \(args[i])")
      eprint("Usage: nanodictate benchmark [--local] [--live] [--json <path>]")
      return 1
    }
  }
  if live {
    return cmdBenchmarkLive(
      jsonPath: jsonPath, markdownPath: markdownPath, liveWavDir: liveWavDir)
  }
  return cmdBenchmarkLocal(jsonPath: jsonPath, markdownPath: markdownPath)
}

func writeBenchmarkOutputs(
  report: BenchmarkReport, jsonPath: String?, markdownPath: String?
) -> Int32 {
  print(report.markdown())
  if let jsonPath {
    do {
      try report.jsonData().write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
      eprint("benchmark: JSON written to \(jsonPath)")
    } catch {
      eprint("benchmark: failed to write JSON: \(error)")
      return 1
    }
  }
  if let markdownPath {
    do {
      try report.markdown().write(
        to: URL(fileURLWithPath: markdownPath), atomically: true, encoding: .utf8)
      eprint("benchmark: Markdown written to \(markdownPath)")
    } catch {
      eprint("benchmark: failed to write Markdown: \(error)")
      return 1
    }
  }
  return 0
}

/// Deterministic local run: two reference configs over synthetic fixtures.
/// The second config gets a fixed insertion error so the comparison shows a
/// non-zero WER delta; timings and byte counts are measured for real.
func cmdBenchmarkLocal(jsonPath: String?, markdownPath: String?) -> Int32 {
  let fixtures = BenchmarkFixtures.builtins()
  let configs = [
    BenchmarkSTTConfig(name: "openai-whisper-1", adapterID: "openai", model: "whisper-1"),
    BenchmarkSTTConfig(name: "groq-whisper-large-v3", adapterID: "groq", model: "whisper-large-v3"),
  ]
  var hypotheses: [String: [String: String]] = [:]
  for config in configs {
    var perFixture: [String: String] = [:]
    for fixture in fixtures {
      if config.name == "openai-whisper-1" {
        perFixture[fixture.id] = fixture.transcript
      } else {
        perFixture[fixture.id] = fixture.transcript + " extra"
      }
    }
    hypotheses[config.name] = perFixture
  }
  do {
    let report = try BenchmarkRunner.run(
      fixtures: fixtures, configs: configs,
      provider: BenchmarkRunner.scriptedProvider(hypotheses: hypotheses))
    // WAV vs FLAC transport comparison on the same fixtures (size, local
    // encode time, upload body accounting, lossless check): short and
    // near-60-second speech are both covered by the built-in corpus.
    // Recognition is measured per format through the same scripted provider
    // (both containers carry the identical transcript-bearing fixture audio,
    // so lossless FLAC must score identically to WAV) rather than inferred
    // from encoding or the local round trip. Printed to stdout and appended
    // to the markdown file; the JSON file keeps the historic
    // BenchmarkReport shape (machine-readable transport rows are available
    // via BenchmarkRunner.compareTransportFormats for programmatic use).
    let transportConfig = BenchmarkSTTConfig(
      name: "transport", adapterID: "openai", model: "whisper-1")
    let transportProvider: BenchmarkRunner.TransportProviderRun = { fixture, _, _, _ in
      BenchmarkHypothesis(text: fixture.transcript, requestSeconds: 0)
    }
    let transport = BenchmarkRunner.compareTransportFormats(
      fixtures: fixtures,
      config: transportConfig,
      provider: transportProvider)
    let transportMarkdown = BenchmarkTransportComparison.markdown(transport)
    // Request-body memory (issue #32): audio vs body bytes, multipart
    // overhead and peak-transient estimates for the same fixtures, so the
    // near-60-second request reports before (in-memory) and after
    // (file-backed) in one table.
    let requestMemory = BenchmarkRunner.requestMemoryRows(
      fixtures: fixtures, config: transportConfig)
    let requestMemoryMarkdown = STTRequestMemoryRow.markdown(requestMemory)
    // Chunked final-pass accounting (always vs default on-uncertainty): the
    // long fixture is segmented for real and upload bytes use the exact
    // multipart bodies. Scripted segment hypotheses are confident slices of
    // the reference with synthetic uniform word timings, so the stitched
    // text runs the production dedupeOverlap + finalize path; the default
    // skips the final full-recording upload here. WER equality in this
    // deterministic table is tautological (both hypotheses derive from the
    // reference transcript) and is NOT recognition-quality evidence:
    // synthetic tones do not speak the transcript. Real quality trade-off
    // and no-boundary-regression evidence come from transcript-bearing
    // speech with actual segment/final STT results (opt-in live benchmark
    // with --live-wav-dir, plus ChunkedPipeline dedupe unit tests).
    // Printed after the main report; file outputs append the section.
    let chunkedConfig = configs[0]
    var chunkedMarkdown = ""
    if let longFixture = fixtures.first(where: { $0.durationBucket == .long }) {
      let chunkedRows = chunkedComparisonRows(fixture: longFixture, config: chunkedConfig)
      chunkedMarkdown = ChunkedBenchmark.markdown(fixtureID: longFixture.id, rows: chunkedRows)
    }
    print(report.markdown())
    print("")
    if !chunkedMarkdown.isEmpty {
      print(chunkedMarkdown)
      print("")
    }
    print(transportMarkdown)
    print("")
    print(requestMemoryMarkdown)
    var fullMarkdown = report.markdown() + "\n"
    if !chunkedMarkdown.isEmpty {
      fullMarkdown += chunkedMarkdown + "\n"
    }
    fullMarkdown += transportMarkdown + "\n" + requestMemoryMarkdown
    if let jsonPath {
      // JSON keeps the machine-readable STT report; chunked and transport
      // rows are human-evidence in markdown (scripted, deterministic).
      do {
        try report.jsonData().write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
        eprint("benchmark: JSON written to \(jsonPath)")
      } catch {
        eprint("benchmark: failed to write JSON: \(error)")
        return 1
      }
    }
    if let markdownPath {
      do {
        try fullMarkdown.write(
          to: URL(fileURLWithPath: markdownPath), atomically: true, encoding: .utf8)
        eprint("benchmark: Markdown written to \(markdownPath)")
      } catch {
        eprint("benchmark: failed to write Markdown: \(error)")
        return 1
      }
    }
    return 0
  } catch {
    eprint("benchmark: local run failed: \(error)")
    return 1
  }
}

/// Scripted chunked hypotheses for local policy/byte accounting: split the
/// fixture transcript across the real AudioSegmenter segments and attach
/// synthetic uniform word timings per segment so the stitched hypothesis runs
/// the production dedupeOverlap + finalize path (the same code
/// ChunkedPipeline.recognizeWAV uses). Deterministic, no network.
///
/// The resulting WER equality is tautological — both the stitched and final
/// hypotheses derive from the reference transcript — and must not be read as
/// recognition-quality proof (synthetic audio is tones, not speech). Quality
/// trade-off evidence requires transcript-bearing speech plus actual segment
/// and final STT results (opt-in live benchmark via transcript-bearing WAVs);
/// no segment-boundary regression is covered by ChunkedPipeline dedupe tests
/// exercising the same production path.
func chunkedComparisonRows(
  fixture: BenchmarkFixture,
  config: BenchmarkSTTConfig
) -> [ChunkedPolicyComparison] {
  let segments = AudioSegmenter.segments(
    samples: fixture.samples, sampleRate: fixture.sampleRate)
  let words = BenchmarkText.words(fixture.transcript)
  var segmentTexts: [String] = []
  if segments.isEmpty {
    segmentTexts = []
  } else {
    let perSegment = max(1, words.count / max(1, segments.count))
    for index in 0..<segments.count {
      let start = index * perSegment
      let end = index == segments.count - 1 ? words.count : min(words.count, start + perSegment)
      if start < end {
        segmentTexts.append(words[start..<end].joined(separator: " "))
      } else {
        segmentTexts.append("")
      }
    }
  }
  let hasTimestamps = Array(repeating: true, count: max(1, segmentTexts.count))
  // Explicit timed words with uniform timings over each segment duration so
  // the comparison scores the text the pipeline would insert (seam duplicates
  // inside glued overlaps removed, same finalization as recognizeWAV).
  var segmentWords: [[TimedWord]] = []
  for (index, text) in segmentTexts.enumerated() {
    let duration =
      index < segments.count
      ? Double(segments[index].samples.count) / Double(max(1, fixture.sampleRate)) : 0
    let overlap = index < segments.count ? segments[index].overlapSeconds : 0
    segmentWords.append(
      ChunkedBenchmark.syntheticWords(
        for: text, segmentDuration: duration, overlapSeconds: overlap))
  }
  return ChunkedBenchmark.compare(
    fixture: fixture,
    config: config,
    segmentTexts: segmentTexts,
    segmentHasTimestamps: hasTimestamps,
    segmentWords: segmentWords,
    finalText: fixture.transcript)
}

/// Opt-in live run: fixture audio through the active configured provider.
/// Never runs in CI; requires NANODICTATE_BENCHMARK_LIVE=1 so a benchmark
/// cannot silently spend API quota or leak audio by default. Synthetic
/// fixtures are tones, not speech, so live quality scoring requires
/// transcript-bearing `<fixture-id>.wav` files via --live-wav-dir or
/// NANODICTATE_BENCHMARK_LIVE_WAV_DIR. Fixtures without readable speech
/// audio are skipped (never scored) so reported WER/CER only reflect
/// recognition quality on audio that speaks each transcript.
func liveChunkedSection(
  fixture: BenchmarkFixture,
  fullHypothesis: String,
  transcriber: Transcriber,
  benchmarkConfig: BenchmarkSTTConfig
) async -> String? {
  let segments = AudioSegmenter.segments(
    samples: fixture.samples, sampleRate: fixture.sampleRate)
  guard segments.count > 1 else { return nil }
  var segmentTexts: [String] = []
  var segmentHasTimestamps: [Bool] = []
  var segmentWords: [[TimedWord]] = []
  var promptParts: [String] = []
  for (index, segment) in segments.enumerated() {
    let segmentWAV = WAVEncoder.encode(
      samples: segment.samples, sampleRate: fixture.sampleRate)
    let prompt: String? =
      promptParts.isEmpty ? nil : ChunkedPipeline.truncatedPrompt(promptParts)
    do {
      let segmentResult = try await transcriber.transcribe(
        wav: segmentWAV, filename: "segment-\(index + 1).wav", prompt: prompt,
        needsWordTimestamps: true)
      segmentTexts.append(segmentResult.text)
      segmentHasTimestamps.append(!segmentResult.words.isEmpty)
      segmentWords.append(segmentResult.words)
      promptParts.append(TextRefinement.finalize(segmentResult.text))
    } catch {
      eprint(
        "benchmark: live chunked segment \(index + 1) for \(fixture.id) failed: \(error); skipping chunked comparison for this fixture."
      )
      return nil
    }
  }
  let rows = ChunkedBenchmark.compare(
    fixture: fixture,
    config: benchmarkConfig,
    segmentTexts: segmentTexts,
    segmentHasTimestamps: segmentHasTimestamps,
    segmentWords: segmentWords,
    finalText: fullHypothesis)
  let alwaysRow = rows.first { $0.policy == ChunkedFinalPassPolicy.always.configValue }
  let defaultRow = rows.first {
    $0.policy == ChunkedFinalPassPolicy.default.configValue
  }
  let stitchedHypothesis = defaultRow?.hypothesis ?? fullHypothesis
  let boundary = ChunkedBenchmark.boundaryDiagnostics(
    stitched: stitchedHypothesis, final: fullHypothesis)
  let matchNote =
    ChunkedBenchmark.defaultMatchesAlways(rows: rows)
    ? "no segment-boundary regression (default matches always)"
    : "REGRESSION: default hypothesis differs from always; inspect boundary"
  var section = ChunkedBenchmark.markdown(fixtureID: "\(fixture.id) (live)", rows: rows)
  if let alwaysRow, let defaultRow {
    let alwaysWER = BenchmarkFormat.ratio(alwaysRow.wer)
    let defaultWER = BenchmarkFormat.ratio(defaultRow.wer)
    let alwaysCER = BenchmarkFormat.ratio(alwaysRow.cer)
    let defaultCER = BenchmarkFormat.ratio(defaultRow.cer)
    section += "- live WER always \(alwaysWER) vs default \(defaultWER)\n"
    section += "- live CER always \(alwaysCER) vs default \(defaultCER)\n"
  }
  section += "- boundary: \(boundary)\n- \(matchNote)\n"
  return section
}

func liveChunkedSections(
  fixtures: [BenchmarkFixture],
  results: [BenchmarkCaseResult],
  transcriber: Transcriber,
  benchmarkConfig: BenchmarkSTTConfig
) async -> [String] {
  var sections: [String] = []
  for fixture in fixtures {
    guard let fullHypothesis = results.first(where: { $0.fixtureID == fixture.id })?.hypothesis
    else { continue }
    if let section = await liveChunkedSection(
      fixture: fixture, fullHypothesis: fullHypothesis, transcriber: transcriber,
      benchmarkConfig: benchmarkConfig)
    {
      sections.append(section)
    }
  }
  return sections
}

func cmdBenchmarkLive(
  jsonPath: String?, markdownPath: String?, liveWavDir: String? = nil
) -> Int32 {
  guard ProcessInfo.processInfo.environment["NANODICTATE_BENCHMARK_LIVE"] == "1" else {
    eprint("benchmark: --live requires NANODICTATE_BENCHMARK_LIVE=1 (opt-in).")
    eprint("Refusing to send audio to a real provider without explicit consent.")
    return 2
  }
  let config: AppConfig
  do {
    config = try AppConfig.load(from: nil)
  } catch {
    eprint("benchmark: cannot load config: \(error)")
    return 1
  }
  let activeAdapterID: String? =
    config.activeProvider.isEmpty ? config.providers.first?.id : config.activeProvider
  let transcriber = Transcriber(
    baseURL: config.baseURL,
    model: config.model,
    apiKey: config.apiKey,
    proxyKey: config.proxyKey,
    proxyKeyHeader: config.proxyKeyHeader,
    language: config.language,
    timeout: config.timeoutSeconds,
    logLevel: config.logLevel,
    transportKind: config.transport,
    cookieRelayProvider: config.transport == "cookie-relay"
      ? CookieRelayProvider.makeForCookieRelay(baseURL: config.baseURL)
      : nil,
    httpProxy: config.httpProxy,
    proxyUser: config.proxyUser,
    proxyPassword: config.proxyPassword,
    adapterID: activeAdapterID,
    contextualBias: STTContextualBias(
      vocabulary: config.vocabulary, extraLanguages: config.extraLanguages)
  )
  let envWavDir = ProcessInfo.processInfo.environment[
    "NANODICTATE_BENCHMARK_LIVE_WAV_DIR"]
  let resolvedWavDir = liveWavDir ?? envWavDir
  guard let wavDir = resolvedWavDir, !wavDir.isEmpty else {
    eprint("benchmark: --live quality scoring requires transcript-bearing speech audio.")
    eprint("Synthetic tones do not speak the fixture transcripts, so their WER/CER")
    eprint("would not measure recognition quality. Provide --live-wav-dir <dir> (or")
    eprint("NANODICTATE_BENCHMARK_LIVE_WAV_DIR) with <fixture-id>.wav files speaking")
    eprint("each fixture's exact transcript.")
    return 2
  }
  let resolved = BenchmarkLiveAudio.resolvedLiveFixtures(fromDirectoryPath: wavDir)
  let speechFixtures = resolved.filter(\.isSpeech).map(\.fixture)
  let nonSpeech = resolved.filter { !$0.isSpeech }
  let fm = FileManager.default
  for entry in nonSpeech {
    let path = (wavDir as NSString).appendingPathComponent(
      BenchmarkLiveAudio.fileName(for: entry.fixture.id))
    if fm.fileExists(atPath: path) {
      eprint("benchmark: skipping live fixture \(entry.fixture.id): unreadable or")
      eprint("invalid WAV at \(path); its synthetic audio is not scored.")
    } else {
      eprint("benchmark: skipping live fixture \(entry.fixture.id): missing")
      eprint("\(path); its synthetic audio is not scored.")
    }
  }
  guard !speechFixtures.isEmpty else {
    eprint("benchmark: no readable live speech audio in \(wavDir); nothing to score.")
    eprint("Add <fixture-id>.wav files speaking each fixture's transcript.")
    return 2
  }
  if !nonSpeech.isEmpty {
    eprint("benchmark: scoring \(speechFixtures.count)/\(resolved.count) fixtures with")
    eprint("speech audio; synthetic fixtures are excluded from WER/CER.")
  }
  let fixtures = speechFixtures
  let resolvedAdapter =
    (activeAdapterID?.isEmpty == false)
    ? activeAdapterID! : STTAdapterID.openAICompatible.rawValue
  let benchmarkConfig = BenchmarkSTTConfig(
    name: activeAdapterID ?? "active",
    adapterID: resolvedAdapter,
    model: ProviderRequestBuilder.resolveModel(config.model, for: resolvedAdapter),
    language: config.language,
    bias: STTContextualBias(
      vocabulary: config.vocabulary, extraLanguages: config.extraLanguages)
  )
  Task {
    do {
      var results: [BenchmarkCaseResult] = []
      for fixture in fixtures {
        let caseStart = Date()
        let encodeStart = Date()
        let wav = WAVEncoder.encode(samples: fixture.samples, sampleRate: fixture.sampleRate)
        let encodeSeconds = Date().timeIntervalSince(encodeStart)
        let upload = BenchmarkRunner.uploadBytes(config: benchmarkConfig, wav: wav)
        let requestStart = Date()
        let outcome = try await transcriber.transcribe(wav: wav)
        let requestSeconds = Date().timeIntervalSince(requestStart)
        let endToEndSeconds = Date().timeIntervalSince(caseStart)
        results.append(
          BenchmarkCaseResult(
            fixtureID: fixture.id,
            category: fixture.category.rawValue,
            durationBucket: fixture.durationBucket.rawValue,
            configName: benchmarkConfig.name,
            adapterID: benchmarkConfig.adapterID,
            model: benchmarkConfig.model,
            wer: BenchmarkText.wer(reference: fixture.transcript, hypothesis: outcome.text),
            cer: BenchmarkText.cer(reference: fixture.transcript, hypothesis: outcome.text),
            referenceWords: BenchmarkText.words(fixture.transcript).count,
            hypothesisWords: BenchmarkText.words(outcome.text).count,
            wavBytes: wav.count,
            uploadBytes: upload,
            encodeMs: encodeSeconds * 1_000.0,
            requestMs: requestSeconds * 1_000.0,
            endToEndMs: endToEndSeconds * 1_000.0,
            peakRSSKB: BenchmarkResources.peakRSSKilobytes(),
            hypothesis: outcome.text
          ))
      }
      // WAV vs FLAC transport recognition on the same transcript-bearing
      // speech: transcribe each fixture in both containers through the live
      // provider and report per-format hypotheses plus WER/CER. Size-only or
      // local round-trip measurements never stand in for recognition quality.
      let flacSupported = BenchmarkRunner.supportsFLAC(config: benchmarkConfig)
      var transportRows: [BenchmarkTransportComparison] = []
      for fixture in fixtures {
        let wavStart = Date()
        let wav = WAVEncoder.encode(samples: fixture.samples, sampleRate: fixture.sampleRate)
        let wavEncodeMs = Date().timeIntervalSince(wavStart) * 1_000.0
        let flacStart = Date()
        let flac = FLACEncoder.encode(
          samples: fixture.samples, sampleRate: fixture.sampleRate, channels: 1)
        let flacEncodeMs = Date().timeIntervalSince(flacStart) * 1_000.0
        let lossless =
          flac.map { (try? FLACDecoder.decode($0))?.samples == fixture.samples } ?? false
        let uploadWav = BenchmarkRunner.uploadBytes(
          config: benchmarkConfig, wav: wav, audioFormat: .wav)
        let uploadFlac: Int
        if flacSupported, let flac {
          uploadFlac = BenchmarkRunner.uploadBytes(
            config: benchmarkConfig, wav: flac, audioFormat: .flac)
        } else {
          uploadFlac = 0
        }
        let wavOutcome = try await transcriber.transcribe(wav: wav, audioFormat: .wav)
        var flacOutcomeText: String?
        if flacSupported, flac != nil {
          // Pass WAV bytes with the FLAC container: Transcriber FLAC-encodes
          // the recovered PCM per provider request, so bytes always match
          // metadata (never pre-encoded FLAC relabelled as WAV or vice versa).
          let flacOutcome = try await transcriber.transcribe(
            wav: wav, filename: "audio.wav", audioFormat: .flac)
          flacOutcomeText = flacOutcome.text
        }
        transportRows.append(
          BenchmarkTransportComparison(
            fixtureID: fixture.id,
            category: fixture.category.rawValue,
            durationBucket: fixture.durationBucket.rawValue,
            durationSeconds: fixture.durationSeconds,
            wavBytes: wav.count,
            flacBytes: flac?.count ?? 0,
            wavEncodeMs: wavEncodeMs,
            flacEncodeMs: flacEncodeMs,
            uploadWavBytes: uploadWav,
            uploadFlacBytes: uploadFlac,
            lossless: lossless,
            flacSupported: flacSupported,
            wavWER: BenchmarkText.wer(
              reference: fixture.transcript, hypothesis: wavOutcome.text),
            wavCER: BenchmarkText.cer(
              reference: fixture.transcript, hypothesis: wavOutcome.text),
            flacWER: flacOutcomeText.map {
              BenchmarkText.wer(reference: fixture.transcript, hypothesis: $0)
            },
            flacCER: flacOutcomeText.map {
              BenchmarkText.cer(reference: fixture.transcript, hypothesis: $0)
            },
            wavHypothesis: wavOutcome.text,
            flacHypothesis: flacOutcomeText
          ))
      }
      let report = BenchmarkReport(
        results: results, summaries: BenchmarkRunner.summarize(results: results))
      let transportMarkdown = BenchmarkTransportComparison.markdown(transportRows)
      // Live chunked quality evidence on transcript-bearing speech: re-run
      // segmentation for real, transcribe each segment with actual STT
      // (timestamps requested, prompt chained like production), then compare
      // `always` vs default `on-uncertainty` with those real segment/final
      // results. WER/CER per policy plus a boundary omission/duplication
      // check replace the scripted local table as quality evidence.
      let chunkedSections = await liveChunkedSections(
        fixtures: fixtures, results: results, transcriber: transcriber,
        benchmarkConfig: benchmarkConfig)
      if chunkedSections.isEmpty {
        eprint(
          "benchmark: no multi-segment live fixtures for chunked comparison (single-segment audio needs no final pass)."
        )
      }
      var fullMarkdown = report.markdown() + "\n" + transportMarkdown
      for section in chunkedSections {
        fullMarkdown += "\n" + section
      }
      print(fullMarkdown)
      if let jsonPath {
        do {
          try report.jsonData().write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
          eprint("benchmark: JSON written to \(jsonPath)")
        } catch {
          eprint("benchmark: failed to write JSON: \(error)")
          exit(1)
        }
      }
      if let markdownPath {
        do {
          try fullMarkdown.write(
            to: URL(fileURLWithPath: markdownPath), atomically: true, encoding: .utf8)
          eprint("benchmark: Markdown written to \(markdownPath)")
        } catch {
          eprint("benchmark: failed to write Markdown: \(error)")
          exit(1)
        }
      }
      exit(0)
    } catch {
      eprint("benchmark: live run failed: \(error)")
      exit(1)
    }
  }
  RunLoop.main.run()
  return 1
}

// MARK: - Usage

var usage: String {
  """
  \(L10n.tr("usage.title"))

  \(L10n.tr("usage.cmds"))
    start                            \(L10n.tr("usage.start"))
    stop                             \(L10n.tr("usage.stop"))
    status                           \(L10n.tr("usage.status"))
    config                           \(L10n.tr("usage.config"))
      config init [--force]          \(L10n.tr("usage.config.init"))
      config set-key \(L10n.tr("usage.placeholder.provider")) [\(L10n.tr("usage.placeholder.key"))] [--stdin]
        \(L10n.tr("usage.config.setkey"))
      config path                    \(L10n.tr("usage.config.path"))
      config --show-file             \(L10n.tr("usage.config.showfile"))
    provider list                    \(L10n.tr("usage.provider"))
      provider use \(L10n.tr("usage.placeholder.name")) [--no-restart]
      provider set \(L10n.tr("usage.placeholder.name")) [--no-restart] (\(L10n.tr("usage.placeholder.setAlias")))
        \(L10n.tr("usage.provider.use"))
      provider status                \(L10n.tr("usage.provider.status"))
      provider show \(L10n.tr("usage.placeholder.name"))              \(L10n.tr("usage.provider.show"))
    routing [show]                   \(L10n.tr("usage.routing"))
      routing set \(L10n.tr("usage.placeholder.role")) \(L10n.tr("usage.placeholder.name")) [--no-restart]
        \(L10n.tr("usage.routing.set"))
      routing unset \(L10n.tr("usage.placeholder.role")) [--no-restart]
        \(L10n.tr("usage.routing.unset"))
    transcribe \(L10n.tr("usage.placeholder.file")) [--json]         \(L10n.tr("usage.transcribe"))
    transcribe \(L10n.tr("usage.placeholder.file")) [--json]         \(L10n.tr("usage.batch"))
      [--provider <id>] [--out \(L10n.tr("usage.placeholder.path"))]
        [--max-segment <\(L10n.tr("usage.placeholder.seconds"))>] [--overlap <\(L10n.tr("usage.placeholder.seconds"))>]
      [--no-progress] [--resume]
        \(L10n.tr("usage.batch.desc"))
    retry \(L10n.tr("usage.placeholder.name"))                        \(L10n.tr("usage.retry"))
    last                             \(L10n.tr("usage.last"))
    logs                             \(L10n.tr("usage.logs"))
    benchmark [--local] [--live] [--json <path>] [--markdown <path>]
                                     STT benchmark (local deterministic by default)
    help                             \(L10n.tr("usage.help"))
    --version, -v                    print version and exit
  """
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())

/// Localize early: read ui_language from config (if exists) before any output.
/// The probe must not create the file: `load` auto-copies the canon to
/// defaultPath when config.toml is missing, which would make `config init`
/// report "Config already exists" on a fresh machine.
let uiLanguage: String? = FileManager.default.fileExists(atPath: AppConfig.defaultPath())
  ? (try? AppConfig.load(from: nil))?.uiLanguage : nil
L10n.language = uiLanguage == "ru" ? .ru : .en

guard let command = args.first?.lowercased() else {
  // No command in an interactive terminal — a light menu; in a pipe/script — usage.
  if MenuGate.shouldRunMenu(hasCommand: false, tty: isTTY()) {
    exit(runMenu())
  }
  print(usage)
  exit(0)
}

switch command {
case "start":
  exit(cmdStart())
case "stop":
  exit(cmdStop())
case "status":
  exit(cmdStatus())
case "config":
  exit(cmdConfig(Array(args.dropFirst())))
case "provider":
  exit(cmdProvider(Array(args.dropFirst())))
case "routing":
  exit(cmdRouting(Array(args.dropFirst())))
case "transcribe":
  exit(cmdTranscribe(Array(args.dropFirst())))
case "benchmark":
  exit(cmdBenchmark(Array(args.dropFirst())))
case "retry":
  guard let name = args.dropFirst().first else {
    eprint(L10n.tr("cli.retry.usage"))
    eprint(String(format: L10n.tr("cli.retry.available"), providerNamesText()))
    exit(1)
  }
  exit(cmdRetry(name))
case "last":
  exit(cmdLast())
case "logs":
  exit(cmdLogs())
case "--version", "-v":
  print("nanodictate \(NanoDictateVersion.string)")
  exit(0)
case "help", "-h", "--help":
  print(usage)
  exit(0)
default:
  eprint(String(format: L10n.tr("cli.cmd.unknown"), command))
  print(usage)
  exit(1)
}
