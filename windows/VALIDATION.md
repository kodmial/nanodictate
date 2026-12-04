# Windows validation and evidence status

Runbook for the shipped Windows product plus the contracts CI enforces on
every change. Check off physical items on a release candidate; file deviations
as follow-up issues.

## Shipped first-use path

1. Download `nanodictate-X.Y.Z-windows-x64-setup.exe` from the stable GitHub
   Release (or run `scripts/install-windows.ps1`).
2. The per-user installer starts one `NanoDictate.App.exe --background`. No
   settings window, console or developer dashboard appears on first use.
3. On first launch the app copies the bundled `config.example.toml` to
   `%APPDATA%\NanoDictate\config.toml` if absent. The default keyless Airubiz
   provider and model make an immediate first dictation possible.
4. Double-Alt shows the transient microphone HUD only; release audio, STT and
   insertion follow the shared session contract, then the HUD hides.
5. Settings remains optional via the Start Menu shortcut or a second launch
   while idle. Closing settings leaves the background agent running.

## Installer process-tree incident (issue #234)

The Windows host run
[39684741385 / job 119516008970](https://github.com/kodmial/nanodictate/actions/runs/39684741385/job/119516008970)
at HEAD `ccb8dee403fe5f89830bc5d5cb5487720ff8c83b` started step 19
`Verify portable files and silent install/upgrade/uninstall` at
2026-10-21 22:16:23 UTC. The step emitted its inline script and `##[endgroup]`
at 22:16:23, then produced no further output and was cancelled at 23:12:42
UTC (56m19s) when the job reached its 60-minute limit. During job finalization,
GitHub logged:

```
Terminate orphan process: pid (5632) (NanoDictate.App)
```

The finalization log identifies the persistent product agent (pid 5632) as the
surviving process, not the setup root. No setup process remained at cleanup,
consistent with Setup having completed before the outer wait blocked. GitHub
did not serve the live job log while the step was running and the step logged
no subphase entry/exit, so neither the exact live stack nor which of the four
phases was stalled could be observed. The end-of-job log above is the strongest
available process detail; the orphan's final exit state was not recorded because
GitHub terminated it during job finalization. The step's inline script contained
four unbounded `Start-Process ... -Wait` calls for first install, same-version
reinstall, versioned upgrade and uninstall. Microsoft documents `Start-Process -Wait` as
waiting for the whole process tree, while Inno `[Run] ... nowait postinstall`
intentionally starts `NanoDictate.App.exe --background` and leaves it running.
Setup could therefore complete while the outer tree wait remained blocked for
the lifetime of the background agent.

The regression harness in `scripts/test-windows-installer-runner.ps1` proves
both halves deterministically on Windows: legacy `Start-Process -Wait` stays
blocked by a short-lived launcher's persistent child, while the shared runner
returns after the installer root completes and leaves that independent child
alive.

The repair is `scripts/windows-installer-runner.psm1`. It waits for the direct
installer, then for Inno-style bootstrap/worker descendants, but never for
`NanoDictate.App`. The module supports Windows PowerShell 5.1 and PowerShell 7
by constructing Inno Setup-compatible command lines with whole-argument quoting
instead of `ProcessStartInfo.ArgumentList` or MSVCRT backslash escaping. Every
install/reinstall/upgrade/uninstall phase has a deadline, writes phase evidence
and retains `/LOG` output; timeouts terminate only processes owned by that test
phase. The workflows upload `windows/artifacts/installer-logs/**` with
`if: always()` so a failed validation still leaves the useful diagnostic. The CI lifecycle also runs the exact
user-facing `Install-NanoDictateVerified` path, checks one background agent and
preserves user configuration across reinstall, versioned upgrade and uninstall.
The first successful Windows run records the actual phase durations in
`windows-ci-lifecycle-measurements.json`; the 240-second setup and 120-second
uninstall caps leave headroom for runner variability while failing long before
the 45-minute job budget.

## Automated evidence (headless)

- `windows.yml` builds the Rust DLL, portable solution, WinUI 3 app and host;
  runs Rust tests, xUnit tests, the smoke executable (deterministic, synthetic
  capture and transcription planning), `doctor` and `providers`; builds the
  real self-contained ZIP and Inno EXE; and exercises silent install,
  same-version reinstall, versioned upgrade, uninstall, startup registration
  and config preservation.
- `test-windows-distribution.ps1` guards the first-use launch contracts and
  `test-windows-install-chain.ps1` exercises the offline manifest -> release
  asset -> SHA256SUMS selection, including a lagging manifest and an
  incomplete release upload.
- `test-release-candidate.ps1` checks exact ZIP/EXE payload identity, the
  bundled keyless Airubiz defaults, install/reinstall/uninstall, exactly one
  persistent background agent and records the measured installer/ZIP size and
  elapsed times. It reports the actual candidate, not an unsupported
  performance target.
- `test-ci-installer-lifecycle.ps1` exercises the user-facing install function
  against the candidate EXE, then same-version reinstall, a versioned in-place
  upgrade and uninstall. Every phase uses the shared bounded runner, retains
  Inno logs and fails closed with a per-operation deadline.
- xUnit asserts first-use config bootstrap (copy once, never overwrite,
  keyless Airubiz defaults), single-instance ownership/recovery, failover/
  backoff/review/retry/overlay/mic-request gates, multipart/transport shape,
  chunked stitching, synthetic capture readiness/undo/Enter semantics, and
  the shared HUD fixture constants, RMS/VU vectors, presentation scenarios,
  generation guards and fail-closed review.
- Smoke asserts mean per-block cost stays well below the 100 ms block budget
  and prints activation-to-ready, callback cost, CPU/working-set,
  consumed-vs-emitted frames, copies per block and auto-stop outcome.
- Published-release smoke (`windows-release-smoke.yml`,
  `windows-distribution-smoke.yml`) downloads public assets, checks them
  against `SHA256SUMS.txt`, installs/upgrades/uninstalls and preserves user
  configuration. Authenticode is reported separately as `VALID` or
  `UNVERIFIED`; a passing install never implies a signed build.

## Hosted real-dictation qualification (opt-in, issue #254)

`windows.yml` and the published-distribution smoke prove installation,
configuration and synthetic/smoke behavior; they do not prove real interactive
dictation. `.github/workflows/windows-real-dictation.yml` is the separate,
opt-in qualification for the real product path on a standard GitHub-hosted
`windows-latest` runner:

1. install the actual published installer (or an exact-commit candidate built
   by the same workflow) and start exactly one background agent;
2. focus Notepad and inject a real Double-Alt through `SendInput`, which the
   product's `WH_KEYBOARD_LL` hook receives;
3. observe the transient HUD, distinguish the 178-point recording panel from
   the 150-point starting/error panel, and capture BMP evidence;
4. enumerate MMDevice endpoints, require an active virtual capture endpoint
   that is the product's **default console capture endpoint**, and render a
   test-owned spoken WAV into the paired virtual render endpoint;
5. stop dictation through the product hotkey, let the configured real STT
   provider answer, and assert the normalized phrase in the focused editor
   (classic Edit text or a clipboard round-trip). The harness seeds the test
   document with a run-unique marker and requires it in the read text, so a
   different Notepad tab that becomes active only during the clipboard
   round-trip can never satisfy the assertion.

The workflow is `workflow_dispatch` only, read-only (`contents: read`), has no
schedule/push/pull-request trigger, is not a required check, and never installs
a driver, reboots the runner, uses credentials or mocks a transcript/provider
response. A probe-only dispatch skips the GUI contract-test step so a runner
that cannot pass the interactive focus checks still records its session and
audio facts; full qualification runs keep that contract gate, and the separate
contract workflow is unchanged. It is opt-in; the issue's admission policy
reserves dispatch for the maintainer automation, and GitHub only registers
`workflow_dispatch` workflows that exist on the default branch. The first
dispatch therefore happens after this file is merged to `main`:

```bash
gh workflow run windows-real-dictation.yml -f source=published
gh workflow run windows-real-dictation.yml -f probe_only=true
gh workflow run windows-real-dictation.yml -f source=published \
  -f phrase_text="quick brown fox jumps" \
  -f phrase_wav="qualification-input/phrase.wav" \
  -f config_path="qualification-input/config.toml"
```

`phrase_text` must match what the supplied WAV actually says, because the
assertion compares the editor text against it. Both paths are
repository-relative and must stay outside `windows/artifacts/real-dictation/`
and `windows/artifacts/installer-logs/`, which the workflow uploads as
evidence; a config file inside either directory is rejected before the harness
starts.

Dispatching the same workflow against a feature branch before that merge is
rejected with HTTP 404 ("workflow ... not found on the default branch"). That
is a registration limitation, not a runner result: it neither proves nor
excludes an interactive desktop or a virtual capture endpoint.

For a full audio assertion the spoken phrase must be intelligible to the
configured model. The keyless default provider uses a Russian model, while
hosted Windows SAPI voices are typically English-only; supply a test-owned
`phrase_wav` (16-bit PCM) and/or a non-secret `config_path` that matches the
provider language when the defaults do not. Both paths must resolve inside the
checkout, and `config_path` must never contain credentials or point into an
uploaded evidence directory. The harness copies it to `%APPDATA%`, preserves
and restores any existing `%APPDATA%\NanoDictate\config.toml` in its cleanup
path (including failures), and removes only the test copy when no file existed
before.

Window screenshots count as window evidence only when `PrintWindow` captured
the window. If that capture fails or times out, the harness discards the
screen-region fallback instead of uploading it, because it can show an
overlapping window or unrelated desktop content. The harness never captures
the full desktop.

A full run requires an isolated interactive desktop. Before sending Double-Alt
the harness enumerates visible top-level windows and refuses to start when any
application window other than the harness, the test editor, the launched
product agent or a known shell surface is present. The test editor itself is
excluded from that enumeration, so the harness also inspects its UI Automation
tab structure and refuses to start unless the window has no tab container or
exposes exactly one tab whose name is this run's unique document; an editor
with another open tab could receive the provider result and is treated as a
shared insertion target. The harness repeats the desktop check and the
single-document check immediately before the Return hotkey, and again after the
provider completes, so it never reports a verified insertion into a target that
stopped being isolated. Tab inspection that fails closed is reported as not
isolated. An event-driven foreground guard is installed before the Return
hotkey; it watches foreground and title changes and sends Escape as soon as the
test document stops owning the foreground. The same guard installs a low-level
keyboard hook while it is active: because the product inserts with `SendInput`,
injected insertion keystrokes are discarded if the foreground or active tab is
no longer this run's document, even if the asynchronous Escape cancellation has
not been processed yet. Escape itself is always passed through so the product
can still cancel. Windows can silently remove a low-level hook whose callback
times out, so the harness injects a harmless F24 probe immediately before
Return and again after provider completion; both probes must be acknowledged by
the guard hook, and a missing acknowledgement cancels the recording instead of
crediting insertion. In addition, the guard acquires the system foreground lock
until every launched agent is confirmed gone, so another process cannot use
`SetForegroundWindow` to take the insertion target even if Windows removes the
keyboard hook. Windows clears the lock when the user takes foreground action,
and the harness unlocks it after agent termination. A rejected lock is treated
as a cancelled recording. This protects an unattended qualification; a local
full run still must use a dedicated session because user input intentionally
breaks the lock.

The Windows contract-test step also exercises the real interop rather than only
the stubbed guard and job used by the harness scenarios. It opens a unique test
editor, focuses it, acquires the foreground lock with Notepad foreground, and
requires the real low-level hook to acknowledge a probe. It then removes that
real hook while the guard and lock stay active and requires the next probe to
detect the loss, so a silently removed hook during provider completion cannot
be mistaken for a healthy one. A separate holder process owns a real guard and a
kill-on-close job with an assigned child that samples attempts to focus a
test-owned second target and inject a real Return while the holder is alive and
continues sampling after it disappears, recording each sampled attempt with no
grace period. The holder acquires the foreground lock before the target is
started, because the lock is only granted while the holder may set the
foreground window; this ordering also keeps the target from taking the editor's
foreground. The holder only reports readiness after the child is watching it and
the real guard holds the foreground, so force-terminating that holder closes the
kill-on-close job that owns the child. The sampled post-exit attempts and marker
remain empty, and the second target observes no inserted input in the sampled
window. These are sampled observations; they do not establish whether guard
removal or child exit happened first. A passed-through Escape is the guard's
cancellation key, not insertion content. A control then focuses that target and
injects Return to prove the observation is live and the guard is gone. The check
also verifies that closing a kill-on-close job terminates its assigned child
during normal teardown. If the session has no interactive input desktop, the
guard portion is skipped and the job-only portion still runs.

If the graceful stop leaves a process behind, the harness
terminates and closes the kill-on-close job while the guard is still active,
then waits for every launched process to exit instead of relying on harness
teardown ordering. If the harness itself is forcibly terminated, Windows
closes the kill-on-close job handle with the process. The real interop test
verifies that the assigned child is terminated and that its sampled attempts
show no action after the holder exits; a control Return after exit confirms the
guard is gone.
The contract tests also drive the playback stop path with a last-moment target
loss and require Escape cancellation without Return. The no-route path never
sends Return: it sends Escape and waits for the HUD to hide, preserving only the
GUI verdict. The foreground is also rechecked synchronously after the desktop
and tab inspections and immediately before Return. Close other
applications and close other Notepad tabs, or use a dedicated Windows session,
for a local full run.

`probe_only` records the session/desktop/audio-endpoint facts without
installing or launching the product. It reports `NOT VERIFIED / PROBE ONLY` as
a diagnostic, not as a qualification verdict. A full run without an interactive
input desktop records that limitation and stops before downloading or
installing the product. A full run uploads
`windows/artifacts/real-dictation/` (`evidence.json`, `summary.md`, verified
HUD window screenshots, the synthesized phrase WAV) plus installer logs, and exits
nonzero unless the status is `FULL E2E VERIFIED`, so a green job cannot be
mistaken for real dictation. The job summary and the artifact report exactly
one status:

- `FULL E2E VERIFIED` — install, foreground editor, real Double-Alt, recording
  HUD, virtual capture into genuine WASAPI capture, real STT and insertion all
  observed;
- `PARTIAL VERIFIED` — one complete leg was observed: the full GUI activation
  path through the recording-phase HUD, or the full audio/STT/insertion path,
  with the remaining segments named. A HUD that only reaches the
  starting/error phase proves the hook fired, not that capture ran, and is not
  a partial GUI leg;
- `NOT VERIFIED / HOSTED RUNNER BLOCKED` — no complete leg was observed (for
  example no interactive input desktop or no virtual capture endpoint). The
  observed limitation and the failing proof are recorded.

A per-segment PASS only means that step was observed; only the reported status
and attached evidence count as qualification. A purely synthetic pass, a loaded
audio fixture and a mocked transcript are never accepted as verification.

**Current status: `NOT VERIFIED` — no hosted real-dictation qualification run
has been observed as of 2026-11-16.** The required DoD status cannot be applied
yet because no runner was observed: on 2026-11-16 the implementation branch
contained this workflow but `main` did not, and
`gh workflow run windows-real-dictation.yml --ref opencode/429-checkpoint-opencode-429-issue-issue254-gen-1`
was rejected with HTTP 404 ("workflow ... not found on the default branch").
GitHub only registers `workflow_dispatch` workflows from the default branch, so
the first probe and full qualification must follow the merge. This is a
workflow-registration blocker, not `NOT VERIFIED / HOSTED RUNNER BLOCKED`:
no interactive desktop, audio endpoint, provider or insertion capability has
been tested or excluded. There is no run URL, tested build, screenshot or log
to cite yet, and neither `FULL E2E VERIFIED` nor `PARTIAL VERIFIED` may be
claimed. The unverified segments are the entire path: real installer launch
and background agent, foreground Notepad, real Double-Alt hotkey delivery,
recording HUD, virtual capture into the product's genuine WASAPI input, real
STT response and focused-editor insertion. The physical Windows 10/11 desktop
checklist below remains mandatory for hardware, privacy, device-loss and
insertion parity.

## Evidence status by stage

| Stage | Automated evidence | Physical Windows status |
| --- | --- | --- |
| Release selection, asset, SHA-256 | PowerShell/static scripts plus published smoke; verified by CI when release assets exist | Not applicable (no physical Windows check) |
| Inno install/upgrade/uninstall, startup, config retention | Candidate and published smoke; verified headless | **Outstanding physical install/upgrade/uninstall check** |
| First-run config from bundled example, keyless Airubiz | xUnit bootstrap + candidate payload check | Not separately re-run on real desktop |
| One quiet background launch, no forced settings | Installer/script/manifest contract tests | **Outstanding interactive check** |
| Second launch / single instance | xUnit mutex + existing idle-settings routing tests | WinUI relaunch on real desktop **outstanding** |
| Double-Alt hook, Escape/Return | Deterministic routing tests | **Outstanding real keyboard check** |
| HUD phases, meter, placement, theme | Shared fixture, xUnit, synthetic capture | **Outstanding real HUD/caret check** |
| WASAPI microphone, privacy denial, device loss | Classifier and synthetic pipeline tests | **Outstanding real device/privacy check** |
| STT request/response and failover | Mock transport and Rust policy vectors | Live provider over real network **outstanding** |
| Unicode/Russian/emoji insertion, undo, clipboard | Sender/chunk/undo tests | **Outstanding real focused-app check** |
| Hosted real-dictation path (#254) | Opt-in `windows-real-dictation.yml`: install, real Double-Alt, HUD, virtual capture, real STT, editor assertion | `NOT VERIFIED` — dispatch blocked until the workflow is registered on `main`; no hosted run observed |

Do not infer supported hardware behavior from `doctor`, the ZIP smoke, a
virtual audio device or a hosted runner. Record a real Windows 10 and Windows
11 desktop run before claiming it. The opt-in hosted qualification above only
reports what that hosted runner observed; it never substitutes for the
physical checklist.

## Manual hardware checklist

1. Clean install/first launch: install the published EXE on a fresh profile.
   Confirm exactly one `NanoDictate.App.exe` starts in the background, no
   settings window or console appears, and `%APPDATA%\NanoDictate\config.toml`
   is created from the example without touching any pre-existing config.
2. Silent upgrade: install a previous published version, edit the config, then
   run the newer EXE (and separately `install-windows.ps1`). Confirm one
   background agent, preserved config and unchanged logon startup path.
3. Microphone access: deny once -> privacy guidance with
   `ms-settings:privacy-microphone` appears and repeat prompts are throttled;
   allow -> recording starts. Unplug the only microphone -> actionable
   no-device/disconnect message.
4. Repeated recording: start/stop 10 times; every session reaches readiness
   exactly once and releases COM objects (no leak, no wedge).
5. Immediate speech: speak within 200 ms of activation; the first word
   survives (no warm-up frames dropped).
6. Device change: unplug/replug the default capture device mid-session ->
   session aborts with DeviceChanged; one restart resumes.
7. Global activation: double-Alt toggles from a focused editor; single Alt,
   other keys, and repeats never trigger.
8. Escape/Return: Escape cancels capture, latch, and scheduled Enter; Return
   arms the latch and stops; synthetic Enter is never re-routed.
9. Unicode insertion: Cyrillic + emoji insert correctly in direct mode;
   Backspace undo erases exactly the last insertion inside the window.
10. Clipboard mode: insert via clipboard restores the original text after
    0.5 s; overlapping inserts keep only the latest restore.
11. Normal/chunked transcription: short utterance inserts once; a 2-minute
    recording in chunked mode stitches in order with no duplication at seams.
12. Retry/failover: airplane-mode attempt fails fast with no silent fallback;
    with two providers and auto-failover, the failed provider moves to the end
    and the second answers.
13. Restart/startup: sign out and back in -> dictation hotkey works with no
    visible window; a second launch opens optional settings only while idle
    and never creates a second hook or process.
14. HUD phases: fast start skips `Starting`; a slow start shows it only after
    the grace window; the timer starts on the first valid buffer; stop shows
    Processing with three dots and insert/empty/cancel hide within 0.8 s,
    errors/microphone failure within 2 s.
15. HUD placement/style: the panel appears above the UIA text caret when the
    focused editor exposes TextPattern (native caret/pointer/screen center
    fallback), is clamped on secondary/DPI-scaled monitors, respects
    light/dark/high-contrast colors and Reduce Motion, stays topmost, takes no
    focus, is click-through, and never appears in the taskbar or Alt-Tab.
16. HUD robustness: Escape during Processing hides the panel immediately even
    while Rust is still settling; a rapid restart keeps the new generation
    visible; a stale hide or late callback cannot dismiss it.
17. Review prompt: enabled review shows the transient window; missing or
    failed UI inserts nothing (fail-closed); a second launch while
    recording/transcribing does not open settings or steal focus.
18. Uninstall: use the Inno uninstaller and Scoop's uninstall separately.
    Confirm the application and its own Run value are removed while
    `%APPDATA%\NanoDictate\config.toml` and logs remain.

## Measurement comparison

Record per session: activation-to-ready (trigger->request,
request->engine-started, engine-started->first-buffer), mean/max block
callback cost, CPU time, working set, device frames vs engine samples,
and auto-stop outcome (the smoke line prints the same fields). Use the actual
candidate or published smoke for installer size and the download/install
timings it records. Record launch elapsed time during the manual desktop check
before proposing a performance change. Compare
against the macOS contracts in `docs/stt-benchmark.md` and
`docs/realtime-transcription.md`; file material regressions (missed first
word, block cost near the 100 ms budget, sample loss, duplicated seams, or a
clearly redundant transfer) as release blockers.
