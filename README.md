# NanoDictate

Lightweight voice dictation for macOS and Windows 10/11 (Windows releases are being qualified). Double-tap **Alt**, speak, and NanoDictate types the recognized text directly into the app you are already using.

- **~25 MB RAM** in normal background use
- **Works out of the box** with a preconfigured STT provider and model — no API key required
- Types directly into the currently focused macOS or Windows app
- **Double-Alt** to start/stop, **Esc** to cancel, quick double-Alt to undo the last insertion
- Stable-signed macOS release builds so Microphone and Accessibility permissions normally persist across upgrades; Windows signing status is documented separately
- OpenAI, Groq, Cloudflare Workers AI, and custom OpenAI-compatible transcription endpoints
- Apple Silicon and Intel
- macOS **12 Monterey or later**
- No Xcode or Swift toolchain required

## Quick start

Install the app with Homebrew Cask:

```bash
brew install --cask kodmial/nanodictate/nanodictate
```

Start the background agent:

```bash
nanodictate start
```

On first use, allow **NanoDictateAgent** in **System Settings → Privacy & Security**:

- **Microphone** — records your voice
- **Accessibility** — inserts recognized text into the focused app

If the global hotkey does not respond, also enable **Input Monitoring**.

Release builds use a stable signing identity, so these permissions are normally granted once and retained across upgrades.

Now use:

```text
Double-Alt   Start recording
Double-Alt   Stop and transcribe
Esc          Cancel
Double-Alt   Immediately after insertion: undo
```

No configuration is required for the default setup.

## Windows 10/11 (x64)

Windows is distributed directly from our [GitHub Releases](https://github.com/kodmial/nanodictate/releases), without an external catalogue. **Preferred:** download `nanodictate-X.Y.Z-windows-x64-setup.exe` and run it. The per-user installer needs no administrator rights, Rust, Visual Studio, .NET SDK, Scoop, or manual provider setup.

Alternatively, **one command installs or updates** the newest complete stable release, verifies its published SHA-256, enables per-user startup, and starts it:

```powershell
irm https://raw.githubusercontent.com/kodmial/nanodictate/main/scripts/install-windows.ps1 | iex
```

There is also a first-party Scoop bucket for users who already have Scoop:

```powershell
scoop bucket add nanodictate https://github.com/kodmial/nanodictate
scoop install nanodictate
# Update after a later release:
scoop update nanodictate
```

The ZIP and EXE contain a self-contained WinUI app using the same Rust engine; end users do **not** install .NET SDK or Rust. Every channel installs one `NanoDictate.App.exe`, starts it quietly in the background (no settings window or console), and creates `%APPDATA%\NanoDictate\config.toml` from the bundled keyless Airubiz default on first use. Double-Alt then shows only the temporary microphone HUD. Settings remains optional from the Start Menu. Future updates keep the same per-user configuration and startup path. See [Windows distribution and validation](windows/DISTRIBUTION.md) for upgrade, uninstall, signing limits and current hardware-test status.

## Features

- System-wide voice dictation into the focused application
- Global double-Alt hotkey
- Automatic or explicit speech-language selection
- English and Russian interface/language workflow
- Preconfigured keyless STT provider for immediate use
- OpenAI transcription
- Groq transcription
- Cloudflare Workers AI transcription
- Custom OpenAI-compatible endpoints
- Runtime provider switching
- Interactive terminal UI (macOS agent CLI)
- One-shot audio-file transcription
- Optional provider failover
- Optional chunked transcription and provider routing
- Optional review before text insertion
- Configurable insertion method, sounds, timeouts, and logging

## Providers

NanoDictate ships with a working default configuration:

| Provider | Default model | API key |
| --- | --- | --- |
| Airubiz | `gigaam-v3-ctc-sherpa` | Not required |
| OpenAI | Provider default / configurable | Required |
| Groq | Provider default / configurable | Required |
| Cloudflare Workers AI | Configurable | Required |

Any supported OpenAI-compatible transcription endpoint can also be configured with a custom `base_url` and `model`.

The recommended OpenAI batch transcription model is `gpt-transcribe` (the
adapter default when `model` is empty). Explicit `model = "whisper-1"`
remains a legacy compatibility path; see `docs/stt-capabilities.md` for the
model profiles and migration notes.

List providers (macOS agent CLI; the Windows release installs only the background WinUI app, while the source-built `NanoDictate.Host` offers `doctor`, `providers` and `transcribe-file` diagnostics):

```bash
nanodictate provider list
```

Switch provider:

```bash
nanodictate provider use <id>
```

Set an API key securely:

```bash
nanodictate config set-key <id>
```

## CLI

Run without arguments to open the interactive TUI:

```bash
nanodictate
```

Common commands:

```bash
nanodictate start
nanodictate stop
nanodictate status

nanodictate provider list
nanodictate provider use <id>

nanodictate config init
nanodictate config set-key <id>

nanodictate transcribe FILE
nanodictate logs

nanodictate --help
nanodictate --version
```

`nanodictate transcribe FILE` performs one-shot file transcription without using the global dictation workflow.

## Configuration

The user configuration is stored at:

```text
macOS:   ~/.config/nanodictate/config.toml
Windows: %APPDATA%\NanoDictate\config.toml
```

It is created automatically from the bundled defaults on first launch and a
pre-existing file is never replaced. On macOS, recreate it explicitly with:

```bash
nanodictate config init
```

The full configuration reference is [`config.example.toml`](config.example.toml).

### Core options

| Option | Purpose |
| --- | --- |
| `active_provider` | Active STT provider |
| `language` | STT language hint; empty means automatic detection |
| `ui_language` | UI language |
| `sounds_enabled` | Enable start/stop feedback sounds |
| `timeout_seconds` | STT request timeout |
| `log_level` | Logging verbosity |
| `double_alt_max_interval` | Maximum interval between Alt presses |
| `undo_max_interval` | Time window for quick undo |
| `undo_sound_enabled` | Play feedback for undo |
| `insert_method` | Text insertion method |
| `review_before_insert` | Review transcription before insertion |
| `chunked` | Enable chunked transcription |
| `chunked_final_pass` | Chunked final-pass policy: `always` / `on-uncertainty` (default) / `never` |
| `auto_failover` | Enable provider failover |
| `providers` | Provider list used by failover |

### Provider options

Each provider can define:

```toml
base_url = ""
model = ""
api_key = ""
# api_key_file = "~/.config/nanodictate/keys/provider.txt"
```

For the active provider, `NANODICTATE_API_KEY` can override the configured key without writing it to disk.

Advanced provider configurations can also use transport/proxy settings such as:

```text
transport
http_proxy
proxy_user
proxy_password
proxy_key
proxy_key_header
```

`transport = "proxy"` routes STT through a real HTTPS-over-CONNECT forward
proxy (for example a local xray HTTP listener). `http_proxy` accepts
`host:port` or `http://host:port`; an `https://` value is a configuration
error. Optional `proxy_user`/`proxy_password` are used for Basic proxy
authentication. The transport is fail-closed: an empty or invalid
`http_proxy`, an unreachable proxy, proxy authentication failure (HTTP 407), a
connect timeout, or a TLS handshake failure is reported as an error and never
falls back to a direct request. The request URL is not rewritten (unlike the
URL-as-path `transport = "http"`).

Proxy and origin failures are classified by where they happen:

- **Before the CONNECT tunnel exists**, every failure is a proxy failure and is
  reported with the redacted proxy endpoint: connection refused, timeout, TLS
  handshake error, or a CONNECT response that does not establish a tunnel.
  HTTPS always goes through CONNECT, so an error status returned by the proxy
  while answering CONNECT reaches the client through CFNetwork as a connection
  or tunnel error, not as an HTTP response; it is therefore classified as a
  tunnel failure.
- **After the tunnel is established**, HTTP responses come from the origin
  provider. An upstream 5xx keeps normal provider handling (same retry policy
  as a direct request) and is not relabeled as a proxy tunnel failure. An
  origin 407 (the upstream server demanding its own credentials) is reported as
  an origin HTTP error, not as proxy authentication. Only a 407 observed during
  a proxy authentication challenge is reported as a proxy-auth failure.

The pre-tunnel/post-tunnel split is the documented contract for issue #257: an
origin-visible 5xx is necessarily a post-tunnel origin response, and a
pre-tunnel proxy 5xx cannot be distinguished from other CONNECT failures at the
CFNetwork layer, so tunnel classification is accepted rather than treated as a
defect. This applies to both single-utterance dictation and batch transcription
(`nanodictate transcribe <file>` with batch flags such as `--provider`).
Realtime/WebSocket transcription is an explicit exception: it uses
`URLSessionWebSocketTransport` with the default `URLSession` and does not apply
`transport`/`http_proxy`.

```toml
[providers.groq-via-proxy]
base_url = "https://api.groq.com/openai/v1/audio/transcriptions"
model = "whisper-large-v3"
api_key = ""
transport = "proxy"
http_proxy = "proxy.example.com:8080"
# proxy_user = ""
# proxy_password = ""
```

Optional routing can select different providers for chunk segments and the final pass:

```toml
[routing]
segment_provider = "cloudflare"
final_provider = "groq"
```

Chunked final-pass policy (`chunked_final_pass`): `always` re-uploads the
complete recording for every multi-segment dictation (historical,
quality-first); `on-uncertainty` (default) skips that re-upload when all
segments look acceptable and keeps it as fallback for empty segments or
seams without word timestamps; `never` never re-uploads after successful
segments. A failed segment still recovers via the full pass. With true
streaming providers this replay is normally unnecessary — prefer `never`
there. See `docs/stt-benchmark.md` for the always-vs-default evidence
(bytes, tail latency, WER/CER).

See [`config.example.toml`](config.example.toml) for the canonical defaults and complete examples.

## Update

```bash
brew update
brew upgrade --cask nanodictate
```

Normal release upgrades keep the same signing identity, so existing Microphone and Accessibility grants should remain valid.

## Uninstall

Stop the background agent first:

```bash
nanodictate stop
brew uninstall --cask nanodictate
```

NanoDictate leaves user data in place:

```text
~/.config/nanodictate/
~/Library/Logs/NanoDictate/
```

Remove those directories manually only if you also want to delete your configuration and logs.

## Alternative installation: MacPorts

NanoDictate is also available through the project MacPorts tree.

Initial installation:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/kodmial/nanodictate/main/scripts/install-macports.sh)
```

Update:

```bash
sudo port selfupdate
sudo port upgrade nanodictate
```

Uninstall:

```bash
sudo port uninstall nanodictate
```

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for build, test, and contribution instructions.

## License

[MIT](LICENSE)
