#Requires -Version 7.0
<#
.SYNOPSIS
  Opt-in qualification of real NanoDictate dictation on a Windows desktop.

.DESCRIPTION
  Proves (or disproves) the real Windows product path on the machine that runs
  it: install the actual NanoDictate distribution, start the background agent,
  focus Notepad, inject a real Double-Alt, observe the HUD, route a test-owned
  spoken WAV through a virtual capture endpoint into the product's genuine
  WASAPI capture, let the configured real STT provider answer, and assert the
  resulting text in Notepad.

  The script never mocks a transcript or calls the provider itself. Every
  segment is reported as observed PASS/FAIL, and the run ends with exactly one
  of the statuses required by issue #254:
    FULL E2E VERIFIED / PARTIAL VERIFIED / NOT VERIFIED / HOSTED RUNNER BLOCKED

  A missing virtual microphone, a provider failure or a headless session is
  recorded as an observed limitation; it is never converted into a pass.

.PARAMETER ProbeOnly
  Bounded feasibility probe: records the session, desktop and audio-endpoint
  facts without installing or launching the product. Useful to decide whether a
  full qualification is even meaningful on a runner.

.PARAMETER PhraseText
  The test-owned phrase the WAV says and the text asserted in Notepad. Use at
  least two unambiguous ordinary words: the assertion requires every
  normalized token to appear in order, so a brand name that a model may split
  into several words makes a good run look like a failure.

.PARAMETER PhraseWav
  Optional prerecorded 16-bit PCM WAV with the phrase. When empty the script
  synthesizes the phrase with the runner's SAPI voice.

.PARAMETER ConfigPath
  Optional provider config copied to %APPDATA%\NanoDictate\config.toml before
  launch. It is never uploaded or printed; use it to supply an already
  configured real provider without committing credentials.
#>
[CmdletBinding()]
param(
    [ValidateSet('published', 'candidate')][string]$Source = 'published',
    [string]$Version = '',
    [string]$Repository = 'kodmial/nanodictate',
    [string]$InstallerPath = '',
    [switch]$ProbeOnly,
    [string]$PhraseText = 'quick brown fox jumps',
    [string]$PhraseWav = '',
    [string]$ConfigPath = '',
    [ValidateRange(10, 600)][int]$AppLaunchTimeoutSeconds = 60,
    [ValidateRange(1, 60)][int]$HudTimeoutSeconds = 10,
    [ValidateRange(5, 600)][int]$ResultTimeoutSeconds = 180,
    [ValidateRange(1, 30)][int]$AudioSeconds = 4,
    [string]$EvidenceDirectory = '',
    [string]$LogDirectory = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $repoRoot 'scripts/windows-installer-runner.psm1') -Force
Import-Module (Join-Path $repoRoot 'scripts/windows-real-dictation.psm1') -Force
if (-not $EvidenceDirectory) {
    $EvidenceDirectory = Join-Path $repoRoot 'windows/artifacts/real-dictation'
}
if (-not $LogDirectory) {
    $LogDirectory = Join-Path $repoRoot 'windows/artifacts/installer-logs'
}
New-Item -ItemType Directory -Force -Path $EvidenceDirectory | Out-Null
New-Item -ItemType Directory -Force -Path $LogDirectory | Out-Null
$startedAt = [DateTime]::UtcNow
$tempCandidates = @(
    if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
)
$tempRoot = Resolve-RealDictationScratchDirectory -ExcludedDirectory @($EvidenceDirectory, $LogDirectory) -CandidateDirectory $tempCandidates

$segments = [System.Collections.Generic.List[object]]::new()
$limitations = [System.Collections.Generic.List[string]]::new()
$evidenceFiles = [System.Collections.Generic.List[string]]::new()
$installedDirectory = $null
$installationOwned = $false
$notepadProcess = $null
$notepadProcessId = 0
$notepadWindow = $null
$installerSha256 = ''
$configTarget = $null
$configBackupDirectory = $null
$configBackupPath = $null
$configExistedBefore = $false
$configCleanupRequired = $false
$agentProcessIds = @()
$agentJob = $null
# Foreground guards are deliberately retained through the whole run. A hidden
# HUD or a quiet injected-input interval cannot prove that insertion and its
# rollback have finished, so they may only be disposed once the launched agent
# processes are confirmed gone.
$script:retainedForegroundGuards = [System.Collections.Generic.List[object]]::new()
$testedVersion = $Version
# A candidate installer is built from the workflow checkout, so that SHA is
# the tested commit. A published installer must be attributed to its own
# release commit, which is resolved later; never fall back to the checkout.
$testedCommit = if ($Source -eq 'candidate' -and $env:GITHUB_SHA) { $env:GITHUB_SHA } else { 'unknown' }
$providerLabel = [pscustomobject]@{ Provider = 'unknown'; Model = 'unknown' }
$audioInventory = $null
$audioRoute = $null
$sessionProbe = $null
$guiFlags = [pscustomobject]@{
    AppLaunched = $false
    EditorFocused = $false
    DoubleAltDelivered = $false
    HudAppeared = $false
    RecordingPhase = $false
}
$audioFlags = [pscustomobject]@{
    VirtualCaptureEndpointPresent = $false
    DefaultCaptureIsVirtual = $false
    WavPlayed = $false
    PhraseMatched = $false
}
$fatal = $null

function Add-Segment {
    param([string]$Name, [bool]$Observed, [string]$Detail)
    $segments.Add([pscustomobject]@{
        name = $Name
        observed = [bool]$Observed
        detail = $Detail
    })
}

function Add-Limitation {
    param([string]$Detail)
    if (-not $limitations.Contains($Detail)) {
        $limitations.Add($Detail)
    }
}

function Add-EvidenceFile {
    param([string]$Path)
    if ($Path -and (Test-Path -LiteralPath $Path) -and -not $evidenceFiles.Contains($Path)) {
        $evidenceFiles.Add($Path)
    }
}

function Save-EvidenceScreenshot {
    <#
      Captures a BMP of the verified HUD window. The capture is staged outside
      the uploaded evidence directory and published only when PrintWindow
      produced real window content; a screen-region fallback can include
      unrelated desktop content and is discarded instead.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('window')][string]$Kind,
        [long]$Handle = 0
    )
    $capturePath = Join-Path $tempRoot ("$Name.capture.bmp")
    try {
        $result = Save-RealDictationScreenshot -Kind $Kind -Handle $Handle -Path $capturePath
    } catch {
        # A capture failure is missing evidence, not a fatal harness error:
        # record it and keep driving the product path.
        Add-Segment -Name $Name -Observed $false -Detail (
            "$Kind screenshot could not be captured: $($_.Exception.Message -replace '\|', '/')")
        Add-Limitation "The $Kind screenshot for '$Name' was not captured because the capture call failed; visual evidence is missing."
        return
    }
    $windowEvidence = [bool]$result.WindowEvidence
    if ($result.Saved -and $result.NonBlankPixels -gt 0 -and $windowEvidence) {
        $path = Join-Path $EvidenceDirectory ("$Name.bmp")
        try {
            Move-Item -LiteralPath $result.Path -Destination $path -Force -ErrorAction Stop
        } catch {
            Remove-Item -LiteralPath $result.Path -Force -ErrorAction SilentlyContinue
            Add-Segment -Name $Name -Observed $false -Detail (
                "$Kind screenshot could not be published to ${path}: $($_.Exception.Message -replace '\|', '/')")
            Add-Limitation "The $Kind screenshot for '$Name' was captured but could not be published as evidence."
            return
        }
        Add-EvidenceFile $path
        Add-Segment -Name $Name -Observed $true -Detail (
            "{0} screenshot via {1} ({2}x{3}, {4} non-blank pixels)" -f
                $Kind, $result.Method, $result.Width, $result.Height, $result.NonBlankPixels)
    } elseif ($result.Saved -and $result.NonBlankPixels -gt 0) {
        # A BitBlt fallback can capture whatever covers the window, including
        # unrelated desktop content. It is never published as evidence.
        Remove-Item -LiteralPath $result.Path -Force -ErrorAction SilentlyContinue
        Add-Segment -Name $Name -Observed $false -Detail (
            "screen-region capture via {0} ({1}x{2}) was discarded; a PrintWindow capture was unavailable, so this is not window evidence" -f
                $result.Method, $result.Width, $result.Height)
        Add-Limitation "The $Kind screenshot for '$Name' was a screen-region copy because PrintWindow did not complete; it was discarded rather than published because it can show unrelated content."
    } elseif ($result.Saved) {
        Remove-Item -LiteralPath $result.Path -Force -ErrorAction SilentlyContinue
        Add-Segment -Name $Name -Observed $false -Detail "$Kind screenshot at $capturePath contains no non-blank pixels"
        Add-Limitation "The $Kind screenshot for '$Name' is blank; it is not visual proof of the HUD."
    } else {
        Add-Segment -Name $Name -Observed $false -Detail "$Kind screenshot could not be saved to $capturePath"
        Add-Limitation "The $Kind screenshot for '$Name' was not captured; visual evidence is missing."
    }
}

function Write-Evidence {
    $verdict = Get-RealDictationVerdict -Gui $guiFlags -Audio $audioFlags -ProbeOnly:$ProbeOnly
    $evidence = [pscustomobject]@{
        schema = 'nanodictate.windows-real-dictation/1'
        generatedAt = [DateTime]::UtcNow.ToString('o')
        startedAt = $startedAt.ToString('o')
        status = $verdict.Status
        fullyVerified = $verdict.FullyVerified
        unverifiedSegments = $verdict.UnverifiedSegments
        tested = [pscustomobject]@{
            source = $Source
            repository = $Repository
            version = if ($testedVersion) { $testedVersion } else { 'unknown' }
            commit = $testedCommit
            installer = if ($InstallerPath) { $InstallerPath } else { '' }
            installerSha256 = $installerSha256
            phraseText = $PhraseText
            phraseWav = $PhraseWav
            provider = $providerLabel.Provider
            model = $providerLabel.Model
        }
        environment = [pscustomobject]@{
            osDescription = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
            osArchitecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
            powershell = $PSVersionTable.PSVersion.ToString()
            runnerImage = if ($env:ImageOS) { "$($env:ImageOS) $($env:ImageVersion)" } else { '' }
            runnerOs = [string]$env:RUNNER_OS
            processorCount = [Environment]::ProcessorCount
            run = [pscustomobject]@{
                runId = [string]$env:GITHUB_RUN_ID
                runAttempt = [string]$env:GITHUB_RUN_ATTEMPT
                runUrl = if ($env:GITHUB_RUN_ID -and $env:GITHUB_REPOSITORY) {
                    "$($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$($env:GITHUB_RUN_ID)"
                } else { '' }
                workflow = [string]$env:GITHUB_WORKFLOW
                job = [string]$env:GITHUB_JOB
                ref = [string]$env:GITHUB_REF
                sha = [string]$env:GITHUB_SHA
            }
            session = $sessionProbe
            audio = [pscustomobject]@{
                defaultCapture = if ($audioInventory) { $audioInventory.DefaultCapture } else { $null }
                endpoints = @(if ($audioInventory) { $audioInventory.Endpoints })
                route = $audioRoute
            }
        }
        segments = @($segments)
        limitations = @($limitations)
        evidenceFiles = @($evidenceFiles)
    }
    $evidencePath = Join-Path $EvidenceDirectory 'evidence.json'
    $evidence | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $evidencePath -Encoding utf8
    $summary = Format-RealDictationSummary -Evidence $evidence
    $summaryPath = Join-Path $EvidenceDirectory 'summary.md'
    Set-Content -LiteralPath $summaryPath -Value $summary -Encoding utf8
    if ($env:GITHUB_STEP_SUMMARY) {
        $summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY
    }
    if ($env:GITHUB_OUTPUT) {
        "status=$($evidence.status)" | Add-Content -LiteralPath $env:GITHUB_OUTPUT
    }
    Write-Host ''
    Write-Host "REAL_DICTATION_STATUS=$($evidence.status)"
    foreach ($segment in @($segments)) {
        $label = if ($segment.observed) { 'PASS' } else { 'FAIL' }
        Write-Host ("[{0}] {1}: {2}" -f $label, $segment.name, $segment.detail)
    }
    foreach ($limitation in @($limitations)) {
        Write-Host "LIMITATION: $limitation"
    }
    if (-not $verdict.FullyVerified) {
        Write-Host "::warning title=Windows real dictation not fully verified::$($evidence.status)"
    }
    return $evidence
}

function Get-InstalledPayload {
    param([string]$Directory)
    foreach ($name in @('NanoDictate.App.exe', 'NanoDictate.App.dll', 'NanoDictate.App.runtimeconfig.json',
                        'nanodictate_core.dll', 'config.example.toml', 'coreclr.dll', 'hostfxr.dll')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Directory $name))) {
            throw "Installed NanoDictate payload is missing $name under $Directory"
        }
    }
}

function Resolve-InstallerAsset {
    $resolvedVersion = $Version
    $headers = @{
        'User-Agent' = 'NanoDictate-windows-real-dictation'
        'Accept' = 'application/vnd.github+json'
    }
    if ($resolvedVersion) {
        if ($resolvedVersion -notmatch '^v?(\d+\.\d+\.\d+)$') {
            throw "Version must be a stable semver like 0.1.46; got '$resolvedVersion'"
        }
        $resolvedVersion = $Matches[1]
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/releases/tags/v$resolvedVersion" `
            -Headers $headers -TimeoutSec 60
    } else {
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/releases/latest" `
            -Headers $headers -TimeoutSec 60
        $resolvedVersion = ([string]$release.tag_name).TrimStart('v')
    }
    if ($resolvedVersion -notmatch '^\d+\.\d+\.\d+$') {
        throw "Unexpected release tag for the published installer: $($release.tag_name)"
    }
    $releaseCommit = $null
    try {
        # Identify the source commit of the published tag, not the workflow
        # checkout: a published installer must be attributable to its release.
        $releaseCommit = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/commits/v$resolvedVersion" `
            -Headers $headers -TimeoutSec 60
    } catch {
        $releaseCommit = $null
    }
    if ($null -ne $releaseCommit -and [string]$releaseCommit.sha -match '^[0-9a-fA-F]{40}$') {
        $script:testedCommit = ([string]$releaseCommit.sha).ToLowerInvariant()
        Add-Segment -Name 'published release commit resolved' -Observed $true -Detail "v$resolvedVersion -> $($script:testedCommit)"
    } else {
        # An unresolved or malformed release commit must stay unknown rather
        # than borrowing the workflow checkout SHA recorded in run.sha.
        $script:testedCommit = 'unknown'
        Add-Limitation "Could not resolve the commit for published release v$resolvedVersion; evidence records the tested commit as unknown and the workflow checkout only under environment.run.sha."
    }
    $assetName = "nanodictate-$resolvedVersion-windows-x64-setup.exe"
    $asset = @($release.assets) | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
    if ($null -eq $asset) {
        throw "Release v$resolvedVersion does not publish $assetName"
    }
    $sumsAsset = @($release.assets) | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
    if ($null -eq $sumsAsset) {
        throw "Release v$resolvedVersion does not publish SHA256SUMS.txt"
    }
    $sumsPath = Join-Path $tempRoot 'SHA256SUMS.txt'
    Invoke-WebRequest -Uri $sumsAsset.browser_download_url -OutFile $sumsPath -MaximumRedirection 5 -TimeoutSec 120
    $sums = Get-Content -LiteralPath $sumsPath -Raw
    $pattern = '(?im)^([a-f0-9]{64})\s+\*?' + [regex]::Escape($assetName) + '\s*$'
    $match = [regex]::Match($sums, $pattern)
    if (-not $match.Success) {
        throw "Published SHA256SUMS.txt does not list $assetName"
    }
    $expected = $match.Groups[1].Value.ToLowerInvariant()
    $target = Join-Path $tempRoot $assetName
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $target -MaximumRedirection 5 -TimeoutSec 300
    $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        throw "Published installer SHA-256 mismatch: expected $expected, got $actual"
    }
    $script:testedVersion = $resolvedVersion
    $script:installerSha256 = $actual
    Add-Segment -Name 'published release asset selected' -Observed $true -Detail "v$resolvedVersion $assetName matches SHA256SUMS.txt"
    return $target
}

function Get-ProviderLabel {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Provider = 'unknown'; Model = 'unknown' }
    }
    $text = Get-Content -LiteralPath $Path -Raw
    $active = [regex]::Match($text, '(?m)^\s*active_provider\s*=\s*"([^"]+)"')
    $provider = if ($active.Success) { $active.Groups[1].Value } else { 'unknown' }
    $model = 'unknown'
    if ($provider -ne 'unknown') {
        $section = [regex]::Match($text,
            '(?ms)^\s*\[providers\.' + [regex]::Escape($provider) + '\]\s*(.*?)(?=^\s*\[|\z)')
        if ($section.Success) {
            $modelMatch = [regex]::Match($section.Groups[1].Value, '(?m)^\s*model\s*=\s*"([^"]*)"')
            if ($modelMatch.Success -and $modelMatch.Groups[1].Value) {
                $model = $modelMatch.Groups[1].Value
            }
        }
    }
    return [pscustomobject]@{ Provider = $provider; Model = $model }
}

function Find-RealDictationHudWindow {
    <#
      Finds the visible NanoDictate HUD only among the launched agent's
      processes, so an unrelated NanoDictate window cannot stand in for the
      product under test.
    #>
    param([Parameter(Mandatory)][int[]]$ProcessIds)

    foreach ($processId in $ProcessIds) {
        $window = @(Get-RealDictationProcessWindow -ProcessId $processId |
            Where-Object { $_.Visible -and $_.Title -eq 'NanoDictate' } |
            Select-Object -First 1)
        if ($window.Count -gt 0) {
            return $window[0]
        }
    }
    return $null
}

function Get-RealDictationHudBaseline {
    <# Snapshots the launched agent's HUD windows before activation. #>
    param([Parameter(Mandatory)][int[]]$ProcessIds)

    $windows = [System.Collections.Generic.List[object]]::new()
    foreach ($processId in $ProcessIds) {
        foreach ($window in @(Get-RealDictationProcessWindow -ProcessId $processId |
                Where-Object { $_.Visible -and $_.Title -eq 'NanoDictate' })) {
            $windows.Add([pscustomobject]@{
                Handle = [long]$window.Handle
                Width = [int]$window.Width
                Height = [int]$window.Height
                Phase = Get-RealDictationHudPhase -Window $window
            })
        }
    }
    return @($windows)
}

function Watch-RealDictationHud {
    <#
      Polls for the launched agent's NanoDictate HUD and records its geometry.
      The recording panel is 178 points tall versus 150 for every other phase,
      so the observed height (scaled by the panel width) distinguishes a real
      recording HUD from a starting/error overlay without reading internals.
      Only an appearance while the baseline is empty counts; a pre-existing
      HUD, including one that advances from starting to recording, is never
      credited to this activation.
    #>
    param(
        [Parameter(Mandatory)][int[]]$AgentProcessIds,
        [object[]]$Baseline = @(),
        [ValidateRange(1, 60)][int]$TimeoutSeconds = 10
    )
    $observations = [System.Collections.Generic.List[object]]::new()
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $firstSeenMs = $null
    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $window = Find-RealDictationHudWindow -ProcessIds $AgentProcessIds
        if ($null -ne $window -and (Test-RealDictationHudChanged -Window $window -Baseline $Baseline)) {
            if ($null -eq $firstSeenMs) {
                $firstSeenMs = [int]$stopwatch.ElapsedMilliseconds
            }
            $observations.Add($window)
            # Stop as soon as the recording panel is observed so the spoken
            # phrase is fed immediately instead of after an arbitrary delay.
            if ((Get-RealDictationHudPhase -Window $window) -eq 'recording') {
                break
            }
        }
        Start-Sleep -Milliseconds 50
    }
    $recording = $false
    $phases = @()
    foreach ($observation in $observations) {
        $phase = Get-RealDictationHudPhase -Window $observation
        if ($phase -eq 'recording') {
            $recording = $true
        }
        $phases += $phase
    }
    return [pscustomobject]@{
        FirstSeenMilliseconds = $firstSeenMs
        Observations = @($observations)
        Phases = @($phases)
        RecordingObserved = [bool]$recording
        LastSeen = if ($observations.Count -gt 0) { $observations[$observations.Count - 1] } else { $null }
    }
}

function Wait-RealDictationHudHidden {
    <#
      Waits for the agent-owned HUD to hide. Foreground ownership is enforced
      by the event-driven ForegroundGuard installed before the stop hotkey, so
      this loop only observes the product HUD and never delays cancellation
      until its next poll.
    #>
    param(
        [Parameter(Mandatory)][int[]]$ProcessIds,
        [int]$TimeoutSeconds = 10
    )
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        if ($null -eq (Find-RealDictationHudWindow -ProcessIds $ProcessIds)) {
            return [pscustomobject]@{
                Hidden = $true
                ElapsedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
            }
        }
        Start-Sleep -Milliseconds 50
    }
    return [pscustomobject]@{
        Hidden = $false
        ElapsedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
    }
}

function Get-RealDictationUnexpectedDesktopWindow {
    <#
      Returns the first visible top-level window that does not belong to this
      run: the harness, the test editor, the launched product agent, or a known
      shell surface. A full qualification must not request transcription while
      another application window could receive the provider result.
    #>
    param(
        [Parameter(Mandatory)][long]$EditorHandle,
        [Parameter(Mandatory)][int[]]$AgentProcessIds
    )
    $allowedProcessIds = @([int]$PID) + @($AgentProcessIds)
    $allowedProcessNames = @(
        'conhost', 'OpenConsole', 'WindowsTerminal', 'wt',
        'dwm', 'explorer', 'sihost', 'ctfmon',
        'ShellExperienceHost', 'StartMenuExperienceHost', 'SearchHost',
        'SearchApp', 'TextInputHost', 'RuntimeBroker'
    )
    $fileExplorerClasses = @('CabinetWClass', 'ExploreWClass')
    foreach ($window in @(Get-RealDictationDesktopWindow)) {
        if ($null -eq $window) { continue }
        if ([long]$window.Handle -eq $EditorHandle) { continue }
        if ($allowedProcessIds -contains [int]$window.ProcessId) { continue }
        try {
            $processName = [string](Get-Process -Id ([int]$window.ProcessId) -ErrorAction Stop).ProcessName
        } catch {
            # A window whose owner cannot be identified is not assumed safe.
            return $window
        }
        if ($allowedProcessNames -contains $processName) {
            # A File Explorer window has an editable address bar; its shell
            # surfaces (desktop, taskbar) are not document targets.
            if ($processName -eq 'explorer' -and
                $fileExplorerClasses -contains [string]$window.ClassName) {
                return $window
            }
            continue
        }
        return $window
    }
    return $null
}

function Get-RealDictationEditorIsolation {
    <#
      Returns whether the editor window exposes only this run's document.
      A tabbed editor could route the provider's SendInput insertion into an
      unrelated document even while the top-level window handle and title look
      correct, so the qualification fails closed when the tab structure cannot
      be inspected.
    #>
    param(
        [Parameter(Mandatory)][long]$EditorHandle,
        [Parameter(Mandatory)][string]$TitlePattern
    )
    try {
        $tabInfo = Get-RealDictationEditorTabInfo -Handle $EditorHandle
        $verdict = Test-RealDictationEditorTabsIsolated -TabInfo $tabInfo `
            -TitlePattern $TitlePattern
        return [pscustomobject]@{
            Isolated = [bool]$verdict.Isolated
            Reason = [string]$verdict.Reason
            TabInfo = $tabInfo
        }
    } catch {
        return [pscustomobject]@{
            Isolated = $false
            Reason = "the editor window tab structure could not be inspected: $($_.Exception.Message)"
            TabInfo = $null
        }
    }
}

function Invoke-RealDictationGuardedStop {
    <#
      Stops dictation only when the desktop is isolated, the test editor owns
      the foreground, and the editor window exposes only this run's document.
      The foreground guard is installed before Return and remains active until
      the HUD hides; any focus or title change cancels the recording
      immediately and the guard discards injected insertion keystrokes, so the
      provider result cannot be delivered to another document even if the
      asynchronous cancel is late. The foreground, desktop and tab structure
      are checked again immediately before Return, and once more after provider
      completion, so a shared insertion target is never credited as a
      successful insertion.
    #>
    param(
        [Parameter(Mandatory)][int[]]$AgentProcessIds,
        [Parameter(Mandatory)][long]$EditorHandle,
        [Parameter(Mandatory)][string]$EditorTitlePattern,
        [Parameter(Mandatory)][string]$EditorFileStem,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [Parameter(Mandatory)][string]$SegmentName,
        [Parameter(Mandatory)][string]$InactiveLimitation,
        [Parameter(Mandatory)][string]$ForegroundLostLimitation
    )
    $foreground = Get-RealDictationForegroundWindow
    $targetActive = Test-RealDictationActiveEditorWindow -Foreground $foreground `
        -EditorHandle $EditorHandle -TitlePattern $EditorTitlePattern
    $unexpectedWindow = Get-RealDictationUnexpectedDesktopWindow -EditorHandle $EditorHandle `
        -AgentProcessIds $AgentProcessIds
    $desktopIsolated = $null -eq $unexpectedWindow
    $editorIsolation = Get-RealDictationEditorIsolation -EditorHandle $EditorHandle `
        -TitlePattern $EditorTitlePattern
    $editorIsolated = [bool]$editorIsolation.Isolated
    $guard = $null
    $guardError = $null
    $hookVerified = $null
    if ($targetActive -and $desktopIsolated -and $editorIsolated) {
        try {
            $guard = New-RealDictationForegroundGuard -Handle $EditorHandle `
                -TitlePattern $EditorTitlePattern
            $guard.Start()
            # Retain the guard through editor reading and cleanup. It is only
            # disposed after the launched agent is gone, so a delayed insertion
            # or rollback cannot resume after the hook was removed.
            $script:retainedForegroundGuards.Add($guard)
            if (-not [bool]$guard.ForegroundLocked) {
                throw 'The foreground guard did not acquire the foreground lock; another process could take the insertion target.'
            }
            # CheckNow() also covers a focus change that happened while the
            # hook was being installed; the guard has already sent Escape.
            if (-not $guard.CheckNow()) {
                $targetActive = $false
            } else {
                # Recheck both insertion-target conditions immediately before
                # Return. The guard is already active during these checks, so
                # a focus change during the inspection still cancels the
                # recording asynchronously.
                $unexpectedWindow = Get-RealDictationUnexpectedDesktopWindow `
                    -EditorHandle $EditorHandle -AgentProcessIds $AgentProcessIds
                $desktopIsolated = $null -eq $unexpectedWindow
                $editorIsolation = Get-RealDictationEditorIsolation `
                    -EditorHandle $EditorHandle -TitlePattern $EditorTitlePattern
                $editorIsolated = [bool]$editorIsolation.Isolated
                # Recheck the foreground as the last action before Return. The
                # desktop and tab inspections take time; if focus changed while
                # they ran, the guard's event may not have been processed yet,
                # but CheckNow() observes the change synchronously here. Also
                # prove the low-level hook still answers: Windows can remove it
                # silently after a callback timeout, and retaining the guard
                # object alone does not show that it still filters insertion.
                if ($desktopIsolated -and $editorIsolated -and $guard.CheckNow()) {
                    $hookVerified = $guard.VerifyKeyboardHook(500)
                    if ($hookVerified -and $guard.CheckNow()) {
                        Send-RealDictationKey -Key 'return'
                    } else {
                        $targetActive = $false
                        Send-RealDictationKey -Key 'escape'
                    }
                } else {
                    $targetActive = $false
                    Send-RealDictationKey -Key 'escape'
                }
            }
        } catch {
            $guardError = $_
            $targetActive = $false
            Send-RealDictationKey -Key 'escape'
        }
    } else {
        Send-RealDictationKey -Key 'escape'
    }
    $requested = [bool]($targetActive -and $desktopIsolated -and $editorIsolated -and
        $null -eq $guardError)
    Add-Segment -Name $SegmentName -Observed $requested -Detail (
        "foreground is '{0}' (pid {1}); expected this run's unique file '{2}'; editor isolation: {3}" -f
            $(if ($foreground) { $foreground.Title } else { '<none>' }),
            $(if ($foreground) { $foreground.ProcessId } else { 0 }),
            $EditorFileStem, $editorIsolation.Reason)
    if (-not $desktopIsolated) {
        Add-Limitation ("Another application window '{0}' (pid {1}, class '{2}') was visible before the stop hotkey; the recording was cancelled without requesting transcription because the desktop is not isolated." -f
            $unexpectedWindow.Title, $unexpectedWindow.ProcessId, $unexpectedWindow.ClassName)
    } elseif (-not $editorIsolated) {
        Add-Limitation ("The test editor window is not a single-document insertion target ($($editorIsolation.Reason)); the recording was cancelled without requesting transcription because another tab could receive the provider result.")
    } elseif ($null -ne $guardError) {
        Add-Limitation "The foreground guard could not be installed or its keyboard hook could not be verified ($($guardError.Exception.Message)); the recording was cancelled without requesting transcription."
    } elseif ($hookVerified -eq $false) {
        Add-Limitation "The foreground guard's low-level keyboard hook did not acknowledge an injected probe, so Windows may have silently removed it after a callback timeout; the recording was cancelled without requesting transcription."
    } elseif (-not $targetActive) {
        Add-Limitation $InactiveLimitation
    }
    $hidden = $null
    $timedOut = $false
    $waitError = $null
    try {
        $hidden = Wait-RealDictationHudHidden -ProcessIds $AgentProcessIds -TimeoutSeconds $TimeoutSeconds
        if (-not $hidden.Hidden) {
            $timedOut = $true
            # The stop hotkey did not hide the HUD. Request cancellation
            # explicitly; when a guard was installed it stays active until the
            # product acknowledges the cancel.
            Send-RealDictationKey -Key 'escape'
            $cancelTimeoutSeconds = [Math]::Max(1, [Math]::Min($TimeoutSeconds, 10))
            $hidden = Wait-RealDictationHudHidden -ProcessIds $AgentProcessIds `
                -TimeoutSeconds $cancelTimeoutSeconds
        }
        if (-not $hidden.Hidden -and $null -ne $guard) {
            # Cancellation was not acknowledged. Terminate only the agent
            # processes this run launched, and keep the guard active until
            # they are gone so a late provider result cannot reach another
            # document after the hook is removed.
            foreach ($agentProcessId in $AgentProcessIds) {
                Stop-Process -Id $agentProcessId -Force -ErrorAction SilentlyContinue
            }
            $terminationStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $terminationTimeoutSeconds = [Math]::Max(1, [Math]::Min($TimeoutSeconds, 5))
            while ($terminationStopwatch.Elapsed.TotalSeconds -lt $terminationTimeoutSeconds) {
                $remaining = @($AgentProcessIds | Where-Object {
                    $null -ne (Get-Process -Id $_ -ErrorAction SilentlyContinue)
                })
                if ($remaining.Count -eq 0) {
                    $hidden = [pscustomobject]@{
                        Hidden = $true
                        ElapsedMilliseconds = [int]($hidden.ElapsedMilliseconds +
                            $terminationStopwatch.ElapsedMilliseconds)
                    }
                    break
                }
                Start-Sleep -Milliseconds 100
            }
        }
    } catch {
        $waitError = $_
        $hidden = [pscustomobject]@{
            Hidden = $false
            ElapsedMilliseconds = 0
        }
        # The HUD observation failed, so completion is unknown. Cancel while
        # the guard still filters an in-flight insertion, then retain the guard
        # rather than removing it on an unconfirmed stop.
        try {
            Send-RealDictationKey -Key 'escape'
        } catch {
            Add-Limitation "The HUD wait failed after the stop hotkey and the Escape cancellation also failed ($($_.Exception.Message)); insertion completion could not be confirmed."
        }
    }
    if ($null -ne $waitError) {
        Add-Limitation "The HUD wait failed after the stop hotkey ($($waitError.Exception.Message)); the recording was cancelled while the foreground guard was active, and the guard remains active because insertion completion could not be confirmed."
    }
    # A hidden HUD can precede the end of an in-flight insertion or its
    # rollback, and a quiet interval does not prove that a delayed insertion
    # will not start later (even before the first injected event). The guard is
    # therefore not disposed here: it stays active until the finally block
    # confirms the launched agent is gone.
    # Probe the hook again after provider completion. A low-level hook that
    # Windows removed is never reinstalled, so the pre-Return and post-stop
    # probes together prove it filtered input for the whole insertion window.
    $hookHealthyAfterCompletion = $null
    if ($requested -and $null -ne $guard -and $null -eq $waitError) {
        try {
            $hookHealthyAfterCompletion = $guard.VerifyKeyboardHook(500)
        } catch {
            $hookHealthyAfterCompletion = $false
            Add-Limitation "The foreground guard's low-level keyboard hook could not be probed after provider completion ($($_.Exception.Message)); insertion is unverified."
        }
        if (-not $hookHealthyAfterCompletion) {
            try {
                Send-RealDictationKey -Key 'escape'
            } catch {
                Add-Limitation "The foreground guard's low-level keyboard hook stopped answering and the Escape cancellation also failed ($($_.Exception.Message)); insertion is unverified."
            }
        }
    }
    # The probe injects input, so refresh both observations afterwards rather
    # than crediting an insertion target that changed during the probe.
    if ($null -ne $guard) {
        $null = $guard.CheckNow()
    }
    $foregroundLost = $null -ne $guard -and
        ([bool]$guard.ForegroundLost -or [bool]$guard.CancelSent)
    $postStopEditorIsolation = Get-RealDictationEditorIsolation -EditorHandle $EditorHandle `
        -TitlePattern $EditorTitlePattern
    $postStopUnexpectedWindow = Get-RealDictationUnexpectedDesktopWindow `
        -EditorHandle $EditorHandle -AgentProcessIds $AgentProcessIds
    $insertionTargetHeld = [bool]($requested -and -not $foregroundLost -and -not $timedOut -and
        $null -eq $waitError -and $hookHealthyAfterCompletion -eq $true -and
        $postStopEditorIsolation.Isolated -and $null -eq $postStopUnexpectedWindow)
    if ($requested -and $foregroundLost) {
        Add-Limitation $ForegroundLostLimitation
    }
    if ($requested -and -not $postStopEditorIsolation.Isolated) {
        Add-Limitation ("The test editor window did not remain a single-document insertion target through provider completion ($($postStopEditorIsolation.Reason)); insertion is unverified.")
    }
    if ($requested -and $hookHealthyAfterCompletion -eq $false) {
        Add-Limitation "The foreground guard's low-level keyboard hook stopped acknowledging probes during provider completion, so Windows may have silently removed it after a callback timeout; the recording was cancelled and insertion is unverified."
    }
    if ($requested -and $null -ne $postStopUnexpectedWindow) {
        Add-Limitation ("Another application window '{0}' (pid {1}, class '{2}') was visible after provider completion; insertion is unverified." -f
            $postStopUnexpectedWindow.Title, $postStopUnexpectedWindow.ProcessId, $postStopUnexpectedWindow.ClassName)
    }
    if ($requested) {
        Add-Segment -Name 'insertion target held through provider completion' `
            -Observed $insertionTargetHeld `
            -Detail ("foreground lost: {0}; guard hook healthy after completion: {1}; editor after completion: {2}; other application window after completion: {3}" -f
                $foregroundLost, $hookHealthyAfterCompletion, $postStopEditorIsolation.Reason,
                $(if ($null -eq $postStopUnexpectedWindow) { '<none>' } else {
                    "'$($postStopUnexpectedWindow.Title)' (pid $($postStopUnexpectedWindow.ProcessId), class $($postStopUnexpectedWindow.ClassName))"
                }))
    }
    return [pscustomobject]@{
        Hidden = [bool]$hidden.Hidden
        ElapsedMilliseconds = [int]$hidden.ElapsedMilliseconds
        TimedOut = [bool]$timedOut
        WaitError = $waitError
        RequestedTranscription = $requested
        ForegroundLost = [bool]$foregroundLost
        InsertionTargetHeld = [bool]$insertionTargetHeld
    }
}

try {
    if (-not (Test-RealDictationPlatform)) {
        throw 'The real-dictation qualification requires Windows.'
    }
    if (-not $ProbeOnly -and (Get-DictationTokens -Text $PhraseText).Count -lt 2) {
        throw "PhraseText must contain at least two words so the assertion cannot pass on an unrelated transcript; got '$PhraseText'."
    }

    # ---------------------------------------------------------------
    # Environment, session and audio feasibility (always recorded).
    # ---------------------------------------------------------------
    $sessionProbe = Get-RealDictationSessionProbe
    Add-Segment -Name 'interactive session' -Observed ([bool]$sessionProbe.InputDesktopAvailable) -Detail (
        "session {0}, desktop '{1}', input desktop available: {2}" -f
            $sessionProbe.SessionId, $sessionProbe.DesktopName, $sessionProbe.InputDesktopAvailable)
    if (-not $sessionProbe.InputDesktopAvailable) {
        Add-Limitation 'OpenInputDesktop failed: the job is not attached to an interactive input desktop, so real keyboard injection and UI observation cannot be performed in this session.'
    }
    if (-not $sessionProbe.UserInteractive) {
        Add-Limitation 'Environment.UserInteractive is false; the runner process is not attached to an interactive window station.'
    }

    # An MMDevice enumeration failure is an audio limitation, not a reason to
    # abort the whole qualification: the GUI leg can still be observed, while
    # playback and insertion stay unverified. It is recorded separately from a
    # successful probe that simply found no virtual endpoint.
    $audioProbeError = $null
    try {
        $audioInventory = Get-RealDictationAudioEndpoint -DefaultFlow capture
        $audioRoute = Resolve-VirtualAudioRoute -Endpoints $audioInventory.Endpoints -DefaultCaptureEndpoint $audioInventory.DefaultCapture
    } catch {
        $audioProbeError = $_
    }
    if ($null -ne $audioProbeError) {
        Add-Segment -Name 'audio endpoint probe' -Observed $false -Detail (
            "MMDevice enumeration failed: $($audioProbeError.Exception.Message -replace '\|', '/')")
        Add-Limitation "The audio endpoint probe failed ($($audioProbeError.Exception.Message)); playback and insertion cannot be verified in this run."
    } else {
        $audioFlags.VirtualCaptureEndpointPresent = [bool]($null -ne $audioRoute.VirtualCapture)
        $audioFlags.DefaultCaptureIsVirtual = [bool]$audioRoute.DefaultCaptureIsVirtual

        $captureNames = @($audioInventory.Endpoints | Where-Object { $_.Flow -eq 'capture' } | ForEach-Object { "$($_.Name) [$($_.State)]" })
        $renderNames = @($audioInventory.Endpoints | Where-Object { $_.Flow -eq 'render' } | ForEach-Object { "$($_.Name) [$($_.State)]" })
        Add-Segment -Name 'audio endpoints enumerated' -Observed ($captureNames.Count -gt 0 -or $renderNames.Count -gt 0) -Detail (
            "capture: {0} | render: {1}" -f (($captureNames -join '; ') -replace '\|', '/'), (($renderNames -join '; ') -replace '\|', '/'))
        Add-Segment -Name 'virtual capture endpoint present' -Observed $audioFlags.VirtualCaptureEndpointPresent -Detail $audioRoute.Reason
        if (-not $audioFlags.VirtualCaptureEndpointPresent) {
            Add-Limitation $audioRoute.Reason
            Add-Limitation 'No virtual capture endpoint means a test-owned WAV cannot enter NanoDictate''s genuine WASAPI input; loading an audio file in the harness is not microphone capture.'
        } elseif (-not $audioFlags.DefaultCaptureIsVirtual) {
            Add-Limitation $audioRoute.Reason
            Add-Limitation 'The product always opens the default console capture endpoint, so a non-default virtual cable cannot feed real WASAPI capture without changing the system default device.'
        } elseif ($null -eq $audioRoute.PairedRender -or
            [string]::IsNullOrWhiteSpace([string]$audioRoute.PairedRender.Id)) {
            Add-Limitation "Virtual capture endpoint found but no usable render endpoint can feed it: $($audioRoute.PairedRenderReason)"
        } else {
            Add-Segment -Name 'virtual audio route' -Observed $true -Detail $audioRoute.PairedRenderReason
        }
    }

    if ($ProbeOnly) {
        Add-Limitation 'Probe-only run: no installer, app, hotkey, microphone or provider action was attempted.'
        exit 0
    }

    if (-not $sessionProbe.InputDesktopAvailable) {
        # A full run cannot inject the hotkey or observe the HUD without an
        # interactive input desktop. Finish after the session/audio evidence
        # with the existing non-full exit code instead of downloading and
        # installing a product that cannot be exercised.
        Add-Limitation 'The full qualification stopped after collecting session and audio facts because no interactive input desktop is available; no installer was downloaded or run and no dictation was attempted.'
        $blockedExitCode = Get-RealDictationExitCode -FullyVerified $false
        exit $blockedExitCode
    }

    # ---------------------------------------------------------------
    # Install the actual distribution.
    # ---------------------------------------------------------------
    if ($Source -eq 'published') {
        $installer = Resolve-InstallerAsset
    } else {
        if (-not $InstallerPath -or -not (Test-Path -LiteralPath $InstallerPath)) {
            throw "Candidate source requires -InstallerPath pointing at the exact-commit setup.exe; got '$InstallerPath'"
        }
        $installer = (Resolve-Path -LiteralPath $InstallerPath).Path
        $script:installerSha256 = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
        $testedVersion = if ($Version) { $Version } else { '0.0.0' }
        Add-Segment -Name 'exact-commit candidate selected' -Observed $true -Detail "local candidate $installer ($($script:installerSha256))"
    }

    $installedDirectory = Join-Path $env:LOCALAPPDATA 'Programs\NanoDictate'
    # A local qualification must never replace or uninstall an installation it
    # does not own. Inno Setup defaults UsePreviousAppDir to yes, so a prior
    # installation registered in another directory would be reused even when
    # the default directory is empty. Refuse before stopping anything; the
    # hosted workflow runs on a disposable VM, so a fresh directory is expected.
    $registeredInstallation = Get-RealDictationRegisteredInstallation
    if ($registeredInstallation) {
        $registeredLocation = if ($registeredInstallation.InstallLocation) {
            " at $($registeredInstallation.InstallLocation)"
        } else { '' }
        throw "A registered NanoDictate installation exists$registeredLocation (uninstall key $($registeredInstallation.KeyPath)). The qualification only installs and uninstalls an installation it created; remove the existing installation first."
    }
    $preexistingInstallation = @('NanoDictate.App.exe', 'unins000.exe') | Where-Object {
        Test-Path -LiteralPath (Join-Path $installedDirectory $_)
    } | Select-Object -First 1
    if ($preexistingInstallation) {
        throw "A pre-existing NanoDictate installation exists at $installedDirectory. The qualification only installs and uninstalls an installation it created; remove the existing installation first."
    }
    if (Test-Path -LiteralPath $installedDirectory) {
        $preexistingEntries = @(Get-ChildItem -LiteralPath $installedDirectory -Force)
        if ($preexistingEntries.Count -gt 0) {
            throw "The NanoDictate installation directory $installedDirectory already contains files. The qualification only removes a directory it created; remove the existing directory first."
        }
    }
    # Inno Setup and the Scoop manifest both write the same per-user startup
    # value. A Scoop copy can live in another directory and have no Inno
    # uninstall registration, so the guards above would miss it: setup would
    # replace its startup command and uninstall would delete it.
    $startupKeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    # Treat only a confirmed missing key or value as absent. Any other read
    # failure must stop the run: setup can still write the shared value, so
    # assuming absence could replace a startup command the qualification does
    # not own.
    $startupEntry = Get-RealDictationStartupEntry -KeyPath $startupKeyPath -ValueName 'NanoDictate'
    if ($startupEntry.Error) {
        throw "Could not read the NanoDictate startup entry at ${startupKeyPath}: $($startupEntry.Error). The qualification cannot prove that setup would not replace an existing startup command, so it refuses to run."
    }
    if ($startupEntry.EntryExists) {
        throw "An existing NanoDictate startup entry already exists at $startupKeyPath pointing at '$($startupEntry.Command)'. Setup would replace it and uninstall would delete it, so the qualification refuses to run; remove the existing installation or startup entry first."
    }
    $installationOwned = $true
    $configTarget = Join-Path $env:APPDATA 'NanoDictate\config.toml'
    if ($ConfigPath) {
        if (-not (Test-Path -LiteralPath $ConfigPath)) {
            throw "ConfigPath does not exist: $ConfigPath"
        }
        # Capture the user config state before setup runs. The installer starts
        # the product, whose first-use bootstrap may create a default config;
        # recording state afterwards would mistake that run-created default for
        # a pre-existing user config and restore it instead of removing it.
        # Keep the backup outside every uploaded directory.
        $configBackupDirectory = Resolve-RealDictationConfigBackupDirectory `
            -ExcludedDirectory @($EvidenceDirectory, $LogDirectory)
        $configState = Get-RealDictationProviderConfigState `
            -TargetPath $configTarget -BackupDirectory $configBackupDirectory
        $configExistedBefore = $configState.ExistedBefore
        $configBackupPath = $configState.BackupPath
        # Cleanup is required before installation so a config created by the
        # installer is removed (or an existing one restored) even when setup
        # fails after creating it.
        $configCleanupRequired = $true
    }
    $null = Stop-NanoDictateProcessesUnderPath -InstallDirectory $installedDirectory -TimeoutSeconds 15
    Invoke-BoundedInstallerProcess -FilePath $installer `
        -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-') `
        -Phase 'real-dictation-install' -TimeoutSeconds 240 `
        -LogDirectory $LogDirectory -InnoLogFileName 'real-dictation-install.log' | Out-Null
    Get-InstalledPayload -Directory $installedDirectory

    if ($ConfigPath) {
        # The application reads the user config only at launch, so stop the
        # installer-started agent before replacing it, then start exactly one.
        $null = Stop-NanoDictateProcessesUnderPath -InstallDirectory $installedDirectory -TimeoutSeconds 15
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $configTarget) | Out-Null
        Set-RealDictationProviderConfig -TargetPath $configTarget -SourcePath $ConfigPath
        Add-Segment -Name 'operator config applied' -Observed $true -Detail 'copied the supplied provider config to %APPDATA%\NanoDictate\config.toml (never uploaded; any previous file is restored after the run)'
    }

    # Put the launched agent in a kill-on-close job object before it can
    # receive a provider result. If this harness exits unexpectedly, Windows
    # terminates the job members, so the foreground guard is never released
    # while a still-running agent could deliver a pending insertion elsewhere.
    $agentJob = New-RealDictationAgentJob
    $agents = @(Start-NanoDictateBackgroundIfNeeded -InstallDirectory $installedDirectory -TimeoutSeconds 30)
    $agentProcessIds = @($agents | ForEach-Object { [int]$_.Id })
    try {
        foreach ($agentProcessId in $agentProcessIds) {
            $agentJob.Assign($agentProcessId)
        }
    } catch {
        $assignmentError = $_
        # Without the job boundary the run cannot guarantee that an agent
        # survives the harness safely, so stop the launched processes and fail
        # before any dictation is attempted.
        foreach ($agentProcessId in $agentProcessIds) {
            Stop-Process -Id $agentProcessId -Force -ErrorAction SilentlyContinue
        }
        $agentJob.Dispose()
        $agentJob = $null
        throw "Could not isolate the launched NanoDictate agent in a kill-on-close job object: $($assignmentError.Exception.Message)"
    }
    if ($agents.Count -ne 1) {
        throw "Expected exactly one NanoDictate background agent after install, found $($agents.Count)"
    }
    $guiFlags.AppLaunched = $true
    Add-Segment -Name 'product installed and background agent started' -Observed $true -Detail (
        "one NanoDictate.App agent (pid $($agents[0].Id)) from $installedDirectory; isolated in a kill-on-close job object")
    Add-Segment -Name 'launched agent isolated from harness exit' -Observed $true -Detail (
        'the agent runs in a kill-on-close job object, so Windows terminates it if the harness exits before confirming termination')

    if (-not (Test-Path -LiteralPath $configTarget)) {
        # First-use bootstrap happens just after the agent starts; allow the
        # documented copy to land before treating a missing config as fatal.
        $configDeadline = [DateTime]::UtcNow.AddSeconds(15)
        while (-not (Test-Path -LiteralPath $configTarget) -and [DateTime]::UtcNow -lt $configDeadline) {
            Start-Sleep -Milliseconds 200
        }
    }
    if (-not (Test-Path -LiteralPath $configTarget)) {
        throw "First-use config was not created at $configTarget"
    }
    $providerLabel = Get-ProviderLabel -Path $configTarget
    Add-Segment -Name 'real STT provider configured' -Observed ($providerLabel.Provider -ne 'unknown') -Detail (
        "active provider '$($providerLabel.Provider)', model '$($providerLabel.Model)' from the installed user config")

    # ---------------------------------------------------------------
    # Foreground editor + real Double-Alt + HUD.
    # ---------------------------------------------------------------
    $editorFileStem = 'nanodictate-real-dictation-' + [guid]::NewGuid().ToString('N')
    $editorPath = Join-Path $tempRoot ($editorFileStem + '.txt')
    # Seed the document with a run-unique marker. Title checks before and
    # after Ctrl+A/Ctrl+C cannot prove which tab supplied the clipboard text,
    # so the read itself must carry this marker; no other tab can contain it.
    $editorMarker = 'nanodictate-real-dictation-marker-' + [guid]::NewGuid().ToString('N')
    [System.IO.File]::WriteAllText($editorPath, $editorMarker + "`r`n")
    # A unique test filename scopes both window-discovery paths. Windows 11
    # Notepad can still host the file inside a window with unrelated tabs.
    $editorTitlePattern = [regex]::Escape($editorFileStem)
    $notepadProcess = Start-Process -FilePath 'notepad.exe' -ArgumentList ('"{0}"' -f $editorPath) -PassThru
    $notepadWindow = $null
    $notepadProcessId = [int]$notepadProcess.Id
    $startedUtc = [DateTime]::UtcNow
    $deadline = $startedUtc.AddSeconds($AppLaunchTimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $windows = @(Get-RealDictationProcessWindow -ProcessId $notepadProcessId |
            Where-Object { $_.Title -match $editorTitlePattern })
        if ($windows.Count -gt 0) {
            $notepadWindow = $windows[0]
            break
        }
        # Windows 11 may hand notepad.exe to a packaged process, so the
        # launched pid can exit before its editor window appears. Fall back to
        # the editor window opened for this run's unique test file and use its
        # owning process from then on.
        if ([DateTime]::UtcNow -gt $startedUtc.AddSeconds(5)) {
            $fallback = Get-RealDictationWindowByTitlePattern -Pattern $editorTitlePattern
            if ($null -ne $fallback) {
                $notepadWindow = $fallback
                break
            }
        }
        Start-Sleep -Milliseconds 200
    }
    if ($null -eq $notepadWindow) {
        throw "Notepad did not expose a visible top-level window within $AppLaunchTimeoutSeconds seconds."
    }
    if (-not (Set-RealDictationForegroundWindow -Handle $notepadWindow.Handle)) {
        throw 'Could not move Notepad to the foreground; a real global hotkey test needs a focused editor.'
    }
    $foreground = Get-RealDictationForegroundWindow
    $guiFlags.EditorFocused = Test-RealDictationActiveEditorWindow -Foreground $foreground `
        -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
    $foregroundDescription = if ($null -eq $foreground) {
        '<no foreground window>'
    } else {
        "'$($foreground.Title)' (handle $($foreground.Handle), pid $($foreground.ProcessId))"
    }
    Add-Segment -Name 'foreground editor focused' -Observed $guiFlags.EditorFocused -Detail (
        "foreground is $foregroundDescription; expected this run's unique file '$editorFileStem' in window handle $($notepadWindow.Handle)")
    if (-not $guiFlags.EditorFocused) {
        Add-Limitation 'Notepad could not own the foreground; injection would not reach the intended focused editor.'
    }

    # The product inserts with SendInput into whatever owns the foreground when
    # the provider answers. A shared desktop therefore makes the insertion
    # target unprovable even if the test editor is focused now. Refuse to start
    # recording until no other application window can receive the result.
    $unexpectedActivationWindow = Get-RealDictationUnexpectedDesktopWindow `
        -EditorHandle $notepadWindow.Handle -AgentProcessIds $agentProcessIds
    Add-Segment -Name 'isolated desktop before activation' `
        -Observed ($null -eq $unexpectedActivationWindow) `
        -Detail $(if ($null -eq $unexpectedActivationWindow) {
            'no other application window is visible on the interactive desktop'
        } else {
            "visible window '{0}' (pid {1}, class '{2}') could receive the transcript" -f
                $unexpectedActivationWindow.Title, $unexpectedActivationWindow.ProcessId,
                $unexpectedActivationWindow.ClassName
        })
    if ($null -ne $unexpectedActivationWindow) {
        throw "Refusing to activate dictation on a shared desktop: visible window '$($unexpectedActivationWindow.Title)' (pid $($unexpectedActivationWindow.ProcessId), class '$($unexpectedActivationWindow.ClassName)') could receive the transcript. Close other applications or run the qualification in a dedicated Windows session."
    }

    # The top-level editor window can host several documents as tabs. Excluding
    # that window from the desktop check is only safe while it exposes exactly
    # this run's document; another tab would be an unrelated insertion target.
    $activationEditorIsolation = Get-RealDictationEditorIsolation `
        -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
    Add-Segment -Name 'single-document editor before activation' `
        -Observed ([bool]$activationEditorIsolation.Isolated) `
        -Detail $activationEditorIsolation.Reason
    if (-not $activationEditorIsolation.Isolated) {
        throw "Refusing to activate dictation in a multi-document editor: $($activationEditorIsolation.Reason)"
    }

    $hudBaseline = @(Get-RealDictationHudBaseline -ProcessIds $agentProcessIds)
    Add-Segment -Name 'HUD hidden before activation' -Observed ($hudBaseline.Count -eq 0) -Detail $(
        if ($hudBaseline.Count -eq 0) {
            'no visible NanoDictate HUD owned by the launched agent before Double-Alt'
        } else {
            "the launched agent already showed {0} NanoDictate HUD window(s) before Double-Alt ({1})" -f
                $hudBaseline.Count,
                (($hudBaseline | ForEach-Object { "$($_.Width)x$($_.Height) $($_.Phase)" }) -join ', ')
        })
    if ($hudBaseline.Count -gt 0) {
        Add-Limitation 'A visible NanoDictate HUD owned by the launched agent already existed before Double-Alt; HUD attribution requires a hidden baseline, so this activation cannot be credited even if that pre-existing HUD later changes phase.'
    }

    # A different Notepad tab can become active after the focus call while the
    # process id still matches, so verify the exact foreground handle and title
    # before the hotkey and refuse to activate anything else. Record the result,
    # then repeat the check after HUD baseline collection as the last action
    # before SendInput.
    $activationForeground = Get-RealDictationForegroundWindow
    $activationTargetReady = Test-RealDictationActiveEditorWindow -Foreground $activationForeground `
        -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
    if (-not $activationTargetReady) {
        $null = Set-RealDictationForegroundWindow -Handle $notepadWindow.Handle
        $activationForeground = Get-RealDictationForegroundWindow
        $activationTargetReady = Test-RealDictationActiveEditorWindow -Foreground $activationForeground `
            -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
    }
    Add-Segment -Name 'test-owned editor tab active before activation' -Observed $activationTargetReady -Detail (
        "foreground is '{0}' (handle {1}, pid {2}); expected this run's unique file '{3}' in window handle {4}" -f
            $(if ($activationForeground) { $activationForeground.Title } else { '<none>' }),
            $(if ($activationForeground) { $activationForeground.Handle } else { 0 }),
            $(if ($activationForeground) { $activationForeground.ProcessId } else { 0 }),
            $editorFileStem, $notepadWindow.Handle)
    # Evidence bookkeeping above can itself take time, so repeat the check as
    # the last action before SendInput.
    $activationForeground = Get-RealDictationForegroundWindow
    $activationStillReady = Test-RealDictationActiveEditorWindow -Foreground $activationForeground `
        -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
    if (-not $activationStillReady) {
        throw 'Refusing to send Double-Alt: the foreground handle/title is no longer this run''s test editor.'
    }
    $activationEditorIsolation = Get-RealDictationEditorIsolation `
        -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
    $activationUnexpectedWindow = Get-RealDictationUnexpectedDesktopWindow `
        -EditorHandle $notepadWindow.Handle -AgentProcessIds $agentProcessIds
    if (-not $activationEditorIsolation.Isolated -or
        $null -ne $activationUnexpectedWindow) {
        throw ("Refusing to send Double-Alt: the insertion target changed ({0}; {1})." -f
            $activationEditorIsolation.Reason,
            $(if ($null -eq $activationUnexpectedWindow) {
                'no other application window is visible'
            } else {
                "another window '$($activationUnexpectedWindow.Title)' (pid $($activationUnexpectedWindow.ProcessId)) appeared"
            }))
    }
    Send-RealDictationDoubleAlt -GapMilliseconds 90
    # Only record delivery after SendInput actually succeeded; a thrown
    # injection is a fatal harness failure, not an observed hotkey.
    $guiFlags.DoubleAltDelivered = $true
    $hud = Watch-RealDictationHud -AgentProcessIds $agentProcessIds -Baseline $hudBaseline `
        -TimeoutSeconds $HudTimeoutSeconds
    $guiFlags.HudAppeared = $null -ne $hud.FirstSeenMilliseconds
    $guiFlags.RecordingPhase = [bool]$hud.RecordingObserved
    if ($guiFlags.HudAppeared) {
        $first = $hud.Observations[0]
        Add-Segment -Name 'HUD appeared after Double-Alt' -Observed $true -Detail (
            "agent-owned NanoDictate HUD appeared after $($hud.FirstSeenMilliseconds) ms at {0}x{1} (phases: {2})" -f
                $first.Width, $first.Height, (($hud.Phases | Select-Object -Unique) -join ', '))
        Save-EvidenceScreenshot -Name 'hud-first-visible' -Kind window -Handle $first.Handle
        Add-Segment -Name 'HUD reached the recording phase' -Observed $guiFlags.RecordingPhase -Detail (
            "observed panel heights: {0}; recording panel is 178 points tall versus 150 for starting/error" -f
                (($hud.Observations | ForEach-Object { "$($_.Width)x$($_.Height)" } | Select-Object -Unique) -join ', '))
        if (-not $guiFlags.RecordingPhase) {
            Add-Limitation 'The HUD appeared but never reached the recording phase: NanoDictate could not start capture on this runner (microphone missing, privacy denial or WASAPI failure). The authentic activation path is proven; capture is not.'
        }
    } else {
        Add-Segment -Name 'HUD appeared after Double-Alt' -Observed $false -Detail (
            "no agent-owned NanoDictate HUD appeared or changed within $HudTimeoutSeconds seconds after a real Double-Alt")
        Add-Limitation 'A real Double-Alt produced no attributable HUD: the global hook, capture start or window rendering is blocked in this session.'
    }

    # ---------------------------------------------------------------
    # Virtual microphone -> real WASAPI capture -> real STT -> insertion.
    # ---------------------------------------------------------------
    if ($guiFlags.RecordingPhase) {
        $currentForeground = Get-RealDictationForegroundWindow
        $editorFocusedDuringRecording = Test-RealDictationActiveEditorWindow -Foreground $currentForeground `
            -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
        Add-Segment -Name 'focused editor kept the foreground' -Observed $editorFocusedDuringRecording -Detail (
            "foreground is '{0}' (handle {1}, pid {2}); expected this run's unique file '{3}'" -f
                $(if ($currentForeground) { $currentForeground.Title } else { '<none>' }),
                $(if ($currentForeground) { $currentForeground.Handle } else { 0 }),
                $(if ($currentForeground) { $currentForeground.ProcessId } else { 0 }),
                $editorFileStem)

        # The route was recorded before the installer ran. The product opens
        # whatever the default capture endpoint is when recording starts, so
        # re-resolve it now and reject a changed or unresolved route instead of
        # playing into the endpoint that used to be the default. A probe failure
        # here leaves the audio leg unverified instead of aborting the GUI run.
        $activationRoute = $null
        $activationInventory = $null
        $routeReachableAtActivation = $false
        $routeReason = 'no audio route was resolved before installation'
        if ($null -ne $audioRoute) {
            try {
                $activationInventory = Get-RealDictationAudioEndpoint -DefaultFlow capture
                $activationRoute = Resolve-VirtualAudioRoute -Endpoints $activationInventory.Endpoints `
                    -DefaultCaptureEndpoint $activationInventory.DefaultCapture
                $routeUnchanged = $null -ne $activationRoute.VirtualCapture -and
                    (Test-EndpointIdentityMatch -Candidate $activationRoute.VirtualCapture -Reference $audioRoute.VirtualCapture) -and
                    (Test-EndpointIdentityMatch -Candidate $activationRoute.PairedRender -Reference $audioRoute.PairedRender)
                $routeReachableAtActivation = [bool]($routeUnchanged -and
                    $activationRoute.DefaultCaptureIsVirtual -and
                    $null -ne $activationRoute.PairedRender -and
                    -not [string]::IsNullOrWhiteSpace([string]$activationRoute.PairedRender.Id))
                $routeReason = $activationRoute.Reason
            } catch {
                $routeReason = "the activation-time audio probe failed: $($_.Exception.Message)"
            }
        }
        # The verdict reads the audio flags, so record the route actually in
        # force when recording started instead of only the initial inventory.
        $audioFlags.DefaultCaptureIsVirtual = $routeReachableAtActivation
        $activationDefaultName = if ($null -eq $activationInventory -or $null -eq $activationInventory.DefaultCapture) {
            '<none>'
        } else {
            [string]$activationInventory.DefaultCapture.Name
        }
        $expectedDefaultName = if ($null -eq $audioRoute -or $null -eq $audioRoute.VirtualCapture) {
            '<none>'
        } else {
            [string]$audioRoute.VirtualCapture.Name
        }
        Add-Segment -Name 'capture route unchanged at activation' -Observed $routeReachableAtActivation -Detail (
            "default console capture is '$activationDefaultName'; expected '$expectedDefaultName' to remain the default virtual route")
        if (-not $routeReachableAtActivation) {
            Add-Limitation "The pre-install audio route could not be confirmed at recording start, so a rendered phrase cannot be attributed to the product's capture path. $routeReason"
        }

        if (-not $routeReachableAtActivation) {
            # No test-owned audio route means the product may be capturing a
            # physical microphone. Never send Return: that would request a
            # provider transcription of samples the harness did not control.
            # Cancel the recording instead while preserving the GUI evidence.
            Send-RealDictationKey -Key 'escape'
            $noRouteCancelTimeoutSeconds = [Math]::Min($ResultTimeoutSeconds, 20)
            $noRouteCancelled = Wait-RealDictationHudHidden `
                -ProcessIds $agentProcessIds -TimeoutSeconds $noRouteCancelTimeoutSeconds
            Add-Segment -Name 'recording cancelled without a test-owned audio route' `
                -Observed $noRouteCancelled.Hidden -Detail (
                    "HUD hidden: $($noRouteCancelled.Hidden) after $($noRouteCancelled.ElapsedMilliseconds) ms")
            if (-not $noRouteCancelled.Hidden) {
                Add-Limitation "The HUD did not hide within $noRouteCancelTimeoutSeconds seconds after Escape; the recording was cancelled without requesting transcription because no test-owned audio route was confirmed."
            }
        } else {
            $wavPath = $PhraseWav
            if (-not $wavPath) {
                $wavPath = Join-Path $EvidenceDirectory 'phrase.wav'
                $phrase = New-RealDictationPhraseWav -Text $PhraseText -Path $wavPath
                Add-Segment -Name 'test phrase audio prepared' -Observed $true -Detail (
                    "SAPI voice '$($phrase.Voice)' synthesized the test-owned phrase as $($phrase.Format)")
            } elseif (-not (Test-Path -LiteralPath $wavPath)) {
                throw "PhraseWav does not exist: $wavPath"
            }
            Add-EvidenceFile $wavPath

            $playbackSeconds = Invoke-RealDictationWavPlayback -DeviceId $activationRoute.PairedRender.Id -Path $wavPath
            $audioFlags.WavPlayed = $true
            # Rendering proves the cable received audio. It does not prove the
            # product captured it; only the insertion assertion below does.
            Add-Segment -Name 'spoken phrase rendered into the virtual cable' -Observed $true -Detail (
                "rendered {0:N2} s into '{1}'; the product is expected to capture the paired device '{2}', but rendering alone is not evidence of capture" -f
                    $playbackSeconds, $activationRoute.PairedRender.Name, $activationRoute.VirtualCapture.Name)
            if ($playbackSeconds -lt $AudioSeconds) {
                Start-Sleep -Milliseconds ([int](($AudioSeconds - $playbackSeconds) * 1000))
            }

            $hudDuringPlayback = Find-RealDictationHudWindow -ProcessIds $agentProcessIds
            $recordingHudVisible = $null -ne $hudDuringPlayback -and
                (Get-RealDictationHudPhase -Window $hudDuringPlayback) -eq 'recording'
            Add-Segment -Name 'recording HUD stayed visible during speech' -Observed $recordingHudVisible -Detail (
                'the launched agent''s recording HUD was still visible after playback')
            if ($recordingHudVisible) {
                Save-EvidenceScreenshot -Name 'hud-after-speech' -Kind window -Handle $hudDuringPlayback.Handle
            }

            # Another tab can take the foreground during playback. Sending
            # Return then would request transcription for whatever editor is
            # active, and the product would insert the transcript there; the
            # marker check can only reject that text, not undo the insertion.
            $stop = Invoke-RealDictationGuardedStop `
                -AgentProcessIds $agentProcessIds `
                -EditorHandle $notepadWindow.Handle `
                -EditorTitlePattern $editorTitlePattern `
                -EditorFileStem $editorFileStem `
                -TimeoutSeconds $ResultTimeoutSeconds `
                -SegmentName 'test-owned editor tab active before requesting transcription' `
                -InactiveLimitation 'The test-owned editor tab lost the foreground before transcription was requested; the recording was cancelled so the transcript cannot be inserted into another document.' `
                -ForegroundLostLimitation 'The test-owned editor lost the foreground while the provider was running; the guard cancelled the pending dictation, so insertion is unverified.'
            $stopSegmentName = if ($stop.TimedOut) {
                'recording cancelled after stop timeout'
            } elseif ($stop.RequestedTranscription) {
                'dictation stopped and provider finished'
            } else {
                'recording cancelled without transcription'
            }
            Add-Segment -Name $stopSegmentName -Observed $stop.Hidden -Detail (
                "HUD hidden: $($stop.Hidden) after $($stop.ElapsedMilliseconds) ms")
            if (-not $stop.Hidden) {
                Add-Limitation "The HUD stayed visible for $ResultTimeoutSeconds seconds after stopping; the provider request or insertion never completed."
            } elseif ($stop.TimedOut) {
                Add-Limitation "The HUD did not hide within $ResultTimeoutSeconds seconds after the stop hotkey; the harness sent Escape while the foreground guard was active, so insertion is unverified."
            }

            # Re-focus the editor and verify that its active tab still names
            # this run's unique file before reading. Windows 11 Notepad hosts
            # several files in one window, and the clipboard fallback would
            # otherwise read whichever tab is active. An unverified tab must
            # leave the assertion uncredited instead of reading unrelated text.
            $editorRefocused = Set-RealDictationForegroundWindow -Handle $notepadWindow.Handle
            $activeBeforeRead = Get-RealDictationForegroundWindow
            $tabActiveBeforeRead = $editorRefocused -and
                (Test-RealDictationActiveEditorWindow -Foreground $activeBeforeRead `
                    -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern)
            Add-Segment -Name 'test-owned editor tab active before reading' `
                -Observed $tabActiveBeforeRead `
                -Detail ("foreground is '{0}' (pid {1}); expected this run's unique file '{2}'" -f
                    $(if ($activeBeforeRead) { $activeBeforeRead.Title } else { '<none>' }),
                    $(if ($activeBeforeRead) { $activeBeforeRead.ProcessId } else { 0 }),
                    $editorFileStem)
            if (-not $tabActiveBeforeRead) {
                $editorText = [pscustomobject]@{
                    Text = [string]::Empty
                    Method = 'active-tab-unverified'
                    Read = $false
                }
                Add-Limitation 'The active Notepad tab could not be verified as this run''s unique test file; the editor text was not read, so the insertion assertion is unverified.'
            } else {
                $editorText = Get-RealDictationEditorText -Handle $notepadWindow.Handle -UseClipboardFallback
                # Recheck after the read. Title checks alone cannot prove which
                # tab supplied Ctrl+A/Ctrl+C (a tab can be active only during
                # the read), so the unique document marker below is the
                # authoritative ownership gate.
                $activeAfterRead = Get-RealDictationForegroundWindow
                $tabActiveAfterRead = Test-RealDictationActiveEditorWindow -Foreground $activeAfterRead `
                    -EditorHandle $notepadWindow.Handle -TitlePattern $editorTitlePattern
                Add-Segment -Name 'test-owned editor tab active after reading' `
                    -Observed $tabActiveAfterRead `
                    -Detail ("foreground is '{0}' (pid {1}); expected this run's unique file '{2}'" -f
                        $(if ($activeAfterRead) { $activeAfterRead.Title } else { '<none>' }),
                        $(if ($activeAfterRead) { $activeAfterRead.ProcessId } else { 0 }),
                        $editorFileStem)
                if (-not $tabActiveAfterRead) {
                    $editorText = [pscustomobject]@{
                        Text = [string]::Empty
                        Method = 'active-tab-changed-during-read'
                        Read = $false
                    }
                    Add-Limitation 'The active Notepad tab changed while the editor text was read; the insertion assertion cannot be credited.'
                }
            }
            $insertion = Test-RealDictationInsertion -EditorText $editorText.Text `
                -Marker $editorMarker -Expected $PhraseText
            $match = $insertion.Comparison
            $contentOwned = [bool]($editorText.Read -and $insertion.Owned)
            Add-Segment -Name 'editor text belongs to this run''s test document' -Observed $contentOwned -Detail (
                "read via {0}; unique document marker '{1}' {2}" -f
                    $editorText.Method, $editorMarker, $(if ($contentOwned) { 'present' } else { 'missing' }))
            if ($editorText.Read -and -not $contentOwned) {
                Add-Limitation 'The read editor text did not contain this run''s unique document marker: another Notepad tab was active during the read, so the insertion assertion cannot be credited.'
            }
            # Test-RealDictationInsertion strips the marker before matching, so
            # it can never satisfy the expected phrase (for example "real
            # dictation" appears in the marker name).
            $insertionTargetHeld = [bool]$stop.InsertionTargetHeld
            $phraseInserted = [bool]($match.Matched -and $contentOwned -and $insertionTargetHeld)
            $audioFlags.PhraseMatched = $phraseInserted
            # Publish the editor/transcript text only for a document this run
            # owns. When ownership fails the text may belong to another tab, so
            # record the method and failure without copying it into the console,
            # JSON evidence or job summary.
            if ($contentOwned) {
                $insertionDetail = "editor text ({0}, {1} chars): '{2}' | expected '{3}' | matched {4}/{5} tokens" -f
                    $editorText.Method, $insertion.TranscriptText.Length,
                    $match.TranscriptNormalized,
                    $match.ExpectedNormalized,
                    $match.OrderedTokens, $match.ExpectedTokenCount
            } else {
                $insertionDetail = "editor text withheld because document ownership failed (read via {0}); expected '{1}' | matched {2}/{3} tokens" -f
                    $editorText.Method,
                    $match.ExpectedNormalized,
                    $match.OrderedTokens, $match.ExpectedTokenCount
            }
            Add-Segment -Name 'real STT phrase inserted in Notepad' -Observed $phraseInserted -Detail $insertionDetail
            if (-not $match.Matched) {
                Add-Limitation 'The focused editor did not contain the expected phrase. A provider/network failure, empty transcript or insertion failure must be treated as unverified, not as a passing transcription.'
            }
            if (-not $editorText.Read) {
                Add-Limitation "The editor text could not be read ($($editorText.Method)); the phrase assertion cannot be credited."
            }
            # No desktop screenshot is taken after insertion: the marked editor
            # text assertion is the evidence, and a desktop capture could
            # include unrelated documents that must not be uploaded.
        }
    }
} catch {
    $fatal = $_
    Add-Segment -Name 'qualification harness' -Observed $false -Detail ($_.Exception.Message -replace '\|', '/')
    Add-Limitation "The qualification harness stopped before completing the product path: $($_.Exception.Message)"
    Write-Warning "Real-dictation qualification failed: $($_.Exception.Message)"
} finally {
    # Do not close or kill Notepad here: even a new launcher PID can hand this
    # test file to a process/window containing unrelated user documents.
    # The disposable GitHub-hosted runner cleans up the editor after this job.
    # Local runs intentionally leave the editor untouched rather than risk
    # destroying another tab or unsaved work.
    $cleanupFailed = $false
    $stopHelperError = $null
    try {
        if ($installedDirectory -and $installationOwned) {
            $null = Stop-NanoDictateProcessesUnderPath -InstallDirectory $installedDirectory -TimeoutSeconds 15
        }
    } catch {
        $stopHelperError = $_
        $cleanupFailed = $true
        Write-Warning "Could not stop the NanoDictate background agent: $_"
    }
    # A hidden HUD or a quiet input interval is not proof that insertion and
    # rollback finished, so the guard stays active until every launched agent
    # process is gone. Keeping it through the editor read also prevents a late
    # insertion from being redirected if focus changes after the stop hotkey.
    # If the graceful stop helper failed or left a process behind, escalate to
    # the kill-on-close job before releasing the guard.
    $remainingAgents = @($agentProcessIds | Where-Object {
        $null -ne (Get-Process -Id $_ -ErrorAction SilentlyContinue)
    })
    $agentTerminationForced = $false
    if ($remainingAgents.Count -gt 0) {
        $agentTerminationForced = $true
        $cleanupFailed = $true
        # Terminate and close the job while the foreground guard is still
        # active. Closing the handle here, rather than leaving it for process
        # teardown after the guard thread has already been destroyed, removes
        # the ordering race between hook removal and kill-on-close.
        if ($null -ne $agentJob) {
            try {
                $agentJob.Terminate()
            } catch {
                Write-Warning "Could not terminate the launched-agent job: $_"
            }
            try {
                $agentJob.Dispose()
                $agentJob = $null
            } catch {
                Write-Warning "Could not close the launched-agent job: $_"
            }
        }
        # Retain the foreground guard until every launched agent is confirmed
        # gone. Exiting while one remains could remove the guard hook before
        # the job kill has completed, so keep waiting and retrying the hard
        # termination instead of relying on process teardown ordering.
        $lastTerminationWarning = [DateTime]::UtcNow
        $lastForceStopAttempt = [DateTime]::MinValue
        while ($true) {
            $remainingAgents = @($agentProcessIds | Where-Object {
                $null -ne (Get-Process -Id $_ -ErrorAction SilentlyContinue)
            })
            if ($remainingAgents.Count -eq 0) {
                break
            }
            # Retry the hard termination periodically; a single failed call
            # must not leave the harness waiting forever for a process that
            # can still be stopped.
            if (([DateTime]::UtcNow - $lastForceStopAttempt).TotalSeconds -ge 1) {
                $forceStopError = $null
                foreach ($remainingAgent in $remainingAgents) {
                    try {
                        Stop-Process -Id ([int]$remainingAgent) -Force -ErrorAction Stop
                    } catch {
                        $forceStopError = $_
                    }
                }
                $lastForceStopAttempt = [DateTime]::UtcNow
                if ($null -ne $forceStopError) {
                    Write-Warning "Could not force-stop a launched agent process: $forceStopError"
                }
            }
            if (([DateTime]::UtcNow - $lastTerminationWarning).TotalSeconds -ge 30) {
                Write-Warning ("Still waiting for launched agent process(es) {0} to terminate; the foreground guard remains active." -f
                    ($remainingAgents -join ', '))
                $lastTerminationWarning = [DateTime]::UtcNow
            }
            Start-Sleep -Milliseconds 100
        }
    }
    foreach ($guard in $script:retainedForegroundGuards) {
        try {
            $guard.Dispose()
        } catch {
            $cleanupFailed = $true
            Write-Warning "Could not dispose the foreground guard: $_"
            Add-Limitation "The foreground guard could not release its foreground lock ($($_.Exception.Message)); focus changes may remain blocked until the next user input."
        }
    }
    $script:retainedForegroundGuards.Clear()
    if ($null -ne $agentJob) {
        $agentJob.Dispose()
        $agentJob = $null
    }
    if ($null -ne $stopHelperError) {
        Add-Limitation "The qualification stop helper failed ($($stopHelperError.Exception.Message)); the launched agent process(es) were force-terminated before the foreground guard was released."
    } elseif ($agentTerminationForced) {
        Add-Limitation "The stop helper returned but launched agent process(es) remained; they were force-terminated before the foreground guard was released."
    }
    $uninstallConfirmed = $false
    $partialInstallation = $false
    if ($installationOwned -and $installedDirectory) {
        # Only an installation this run created may be uninstalled. A
        # pre-existing installation is refused before setup, so its uninstaller
        # can never be invoked from here.
        $uninstaller = Join-Path $installedDirectory 'unins000.exe'
        if (Test-Path -LiteralPath $uninstaller) {
            $uninstalled = $false
            try {
                Invoke-BoundedInstallerProcess -FilePath $uninstaller `
                    -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART') `
                    -Phase 'real-dictation-uninstall' -TimeoutSeconds 120 `
                    -LogDirectory $LogDirectory -InnoLogFileName 'real-dictation-uninstall.log' | Out-Null
                $uninstalled = $true
            } catch {
                $cleanupFailed = $true
                Write-Warning "Qualification cleanup uninstall failed: $_"
                Add-Limitation "The qualification uninstall failed ($($_.Exception.Message)); the installation and its uninstaller were preserved for a manual retry."
            }
            if ($uninstalled) {
                try {
                    $remainingRegistration = Get-RealDictationRegisteredInstallation
                    if ($null -eq $remainingRegistration) {
                        $uninstallConfirmed = $true
                    } else {
                        $cleanupFailed = $true
                        Write-Warning "Uninstall left NanoDictate registered at $($remainingRegistration.KeyPath); keeping $installedDirectory for a retry."
                        Add-Limitation "The qualification uninstaller left NanoDictate registered at $($remainingRegistration.KeyPath); the installation and its uninstaller were preserved for a manual retry."
                    }
                } catch {
                    # The uninstaller ran but its effect cannot be verified.
                    # Keep the installation instead of deleting a directory
                    # whose registration state is unknown.
                    $cleanupFailed = $true
                    Write-Warning "Could not verify whether the qualification uninstall removed NanoDictate's registration: $_"
                    Add-Limitation "Could not verify whether the qualification uninstall removed NanoDictate's registration ($($_.Exception.Message)); the installation and its uninstaller were preserved for a manual retry."
                }
            }
        } else {
            # A failed setup can leave partial payload files without
            # unins000.exe. They may only be removed while nothing registered
            # the directory; otherwise the registration would point at a
            # deleted installation and the operator would lose the retry path.
            # A registry read failure is not proof that nothing is registered.
            $registrationVerified = $false
            try {
                $remainingRegistration = Get-RealDictationRegisteredInstallation
                $registrationVerified = $true
            } catch {
                $cleanupFailed = $true
                Write-Warning "Could not verify whether the partial installation at $installedDirectory is registered: $_"
                Add-Limitation "Could not verify whether the partial qualification installation at $installedDirectory is registered ($($_.Exception.Message)); the directory was preserved instead of deleting an installation whose registration state is unknown."
            }
            if ($registrationVerified) {
                if ($null -eq $remainingRegistration) {
                    $partialInstallation = $true
                } else {
                    $cleanupFailed = $true
                    Write-Warning "Partial setup left NanoDictate registered at $($remainingRegistration.KeyPath); keeping $installedDirectory."
                    Add-Limitation "A partial qualification setup left NanoDictate registered at $($remainingRegistration.KeyPath); the directory was preserved instead of deleting a registered installation."
                }
            }
        }
    }
    # Recursive removal is limited to a confirmed uninstall or an unregistered
    # partial installation, so a failed uninstall keeps its uninstaller and
    # data available for a retry.
    if (($uninstallConfirmed -or $partialInstallation) -and $installedDirectory -and
        (Test-Path -LiteralPath $installedDirectory)) {
        try {
            Remove-Item -LiteralPath $installedDirectory -Recurse -Force -ErrorAction Stop
        } catch {
            $cleanupFailed = $true
            Write-Warning "Could not remove the test installation directory: $_"
            Add-Limitation "The test installation directory $installedDirectory could not be removed: $($_.Exception.Message)"
        }
    }
    # Restore the user's provider config after uninstall so the test copy can
    # never be mistaken for the local configuration.
    $configRestoreFailed = $false
    if ($configCleanupRequired) {
        $configCleanup = Complete-RealDictationProviderConfigCleanup `
            -TargetPath $configTarget -BackupPath $configBackupPath `
            -ExistedBefore $configExistedBefore
        if ($configCleanup.RestoreFailed) {
            $configRestoreFailed = $true
            $retained = if ($configCleanup.BackupRetained) {
                " The backup was retained at $configBackupPath."
            } else { '' }
            Write-Warning "Could not restore the provider config at ${configTarget}: $($configCleanup.ErrorMessage)$retained"
            Add-Limitation "The provider config at $configTarget could not be restored after the qualification.$retained"
        }
    }
    # A failed restoration keeps the backup directory so the user's config can
    # still be recovered manually; never delete it while it is the only copy.
    if (-not $configRestoreFailed -and $configBackupDirectory -and
        (Test-Path -LiteralPath $configBackupDirectory)) {
        Remove-Item -LiteralPath $configBackupDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    $evidence = Write-Evidence
    $exitCode = Get-RealDictationExitCode -FullyVerified ([bool]$evidence.fullyVerified) `
        -ProbeOnly:$ProbeOnly -Failed:([bool]$fatal -or $configRestoreFailed -or $cleanupFailed)
    exit $exitCode
}
