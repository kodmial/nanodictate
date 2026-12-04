#Requires -Version 7.0
<#
.SYNOPSIS
  Cross-platform contract tests for the opt-in Windows real-dictation
  qualification (issue #254).
.DESCRIPTION
  Runs on Linux and Windows. It verifies the pure assertion/classification
  helpers with deterministic vectors and guards the workflow/documentation
  contract:
    * the qualification stays opt-in (workflow_dispatch only) and read-only;
    * it never fabricates a transcript or claims a run that did not happen;
    * the status vocabulary is exactly FULL/PARTIAL/NOT VERIFIED;
    * the harness actually drives the product path (real Double-Alt, HUD,
      virtual capture route, real provider assertion).
  On Windows it additionally exercises the real interop: foreground-lock
  acquisition with Notepad foreground, a real low-level-hook probe, and
  kill-on-close job termination including forced holder termination.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'scripts/windows-real-dictation.psm1') -Force

$script:passed = 0
$script:failed = 0

function Pass([string]$Name) {
    $script:passed++
    Write-Host "ok - $Name"
}
function Fail([string]$Name, [string]$Detail) {
    $script:failed++
    Write-Host "not ok - $Name"
    Write-Host "  $Detail"
}
function Read-Text([string]$RelativePath) {
    $path = Join-Path $repoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Missing required file: $RelativePath"
    }
    return Get-Content -LiteralPath $path -Raw
}
function Assert-Equal([string]$Name, $Actual, $Expected) {
    if ("$Actual" -eq "$Expected") { Pass $Name }
    else { Fail $Name "expected '$Expected', got '$Actual'" }
}
function Assert-True([string]$Name, [bool]$Condition, [string]$Detail) {
    if ($Condition) { Pass $Name } else { Fail $Name $Detail }
}
function Assert-Contains([string]$Name, [string]$Text, [string]$Needle) {
    if ($Text.IndexOf($Needle, [StringComparison]::Ordinal) -ge 0) { Pass $Name }
    else { Fail $Name "expected to contain: $Needle" }
}
function Assert-NotContains([string]$Name, [string]$Text, [string]$Needle) {
    if ($Text.IndexOf($Needle, [StringComparison]::Ordinal) -lt 0) { Pass $Name }
    else { Fail $Name "must not contain: $Needle" }
}
function Assert-Match([string]$Name, [string]$Text, [string]$Pattern) {
    if ([regex]::IsMatch($Text, $Pattern, [Text.RegularExpressions.RegexOptions]::Multiline)) { Pass $Name }
    else { Fail $Name "expected to match: $Pattern" }
}
function Assert-NotMatch([string]$Name, [string]$Text, [string]$Pattern) {
    if (-not [regex]::IsMatch($Text, $Pattern, [Text.RegularExpressions.RegexOptions]::Multiline)) { Pass $Name }
    else { Fail $Name "must not match: $Pattern" }
}
function Assert-Throws([string]$Name, [scriptblock]$Action, [string]$ExpectedPattern = '') {
    try {
        & $Action | Out-Null
        Fail $Name 'expected the call to throw'
    } catch {
        if (-not $ExpectedPattern -or $_.Exception.Message -match $ExpectedPattern) { Pass $Name }
        else { Fail $Name "unexpected error: $($_.Exception.Message)" }
    }
}
function New-TestDirectoryLink([string]$Path, [string]$Target) {
    if (Test-RealDictationPlatform) {
        New-Item -ItemType Junction -Path $Path -Target $Target -ErrorAction Stop | Out-Null
    } else {
        New-Item -ItemType SymbolicLink -Path $Path -Target $Target -ErrorAction Stop | Out-Null
    }
}
function Get-WorkflowTriggerNames {
    <#
      Minimal YAML-aware extraction of the top-level `on:` mapping keys.
      PowerShell ships no YAML parser, so this walks the block structurally:
      it only accepts an `on` key at column zero, so a nested `on:` (including
      one inside a block scalar) cannot be mistaken for the top-level mapping.
      It accepts a quoted `"on"` key, quoted event keys (for example
      `"workflow_call":`), explicit mapping keys (`? workflow_call` followed
      by `:`) and comments, and stops at the next top-level key. Comparing the
      complete parsed key set keeps an extra trigger from hiding behind quoting
      or explicit key syntax, which a spelling-based regex missed. Unsupported
      event-level YAML, including inline flow mappings such as
      `on: {workflow_call: null}`, is rejected instead of silently returning
      an incomplete key set.
    #>
    param([string]$Text)

    $events = [System.Collections.Generic.List[string]]::new()
    $onIndent = $null
    $eventIndent = $null
    $explicitKeyPending = $false
    foreach ($line in ($Text -split '\r?\n')) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        $indent = $line.Length - $line.TrimStart().Length
        if ($null -eq $onIndent) {
            # A top-level mapping key starts at column zero. This ignores an
            # `on:` nested in another key's value, including block scalars.
            $match = [regex]::Match($line, '^(?:"on"|''on''|on)\s*:\s*(?<inline>.*)$')
            if ($match.Success) {
                $onIndent = $indent
                $inline = $match.Groups['inline'].Value.Trim()
                if ($inline -match '^\[(?<items>[^\[\]{}]*)\]$') {
                    foreach ($item in ($Matches['items'] -split ',')) {
                        $name = $item.Trim().Trim('"', "'")
                        if ($name) { $events.Add($name) }
                    }
                } elseif ($inline -and -not $inline.StartsWith('#')) {
                    # An inline flow mapping can hide an extra trigger on the
                    # `on:` line (or continue on later lines). Reject it rather
                    # than parse only part of the event set.
                    throw "Unsupported YAML syntax in the 'on:' mapping: $trimmed"
                }
            }
            continue
        }
        if ($indent -le $onIndent) { break }
        if ($null -eq $eventIndent) { $eventIndent = $indent }
        if ($indent -ne $eventIndent) { continue }
        if ($explicitKeyPending) {
            if ($trimmed.StartsWith(':')) {
                $explicitKeyPending = $false
                continue
            }
            # An explicit key may omit its value indicator on the same line.
            $explicitKeyPending = $false
        }
        if ($trimmed.StartsWith('?')) {
            $keyText = $trimmed.Substring(1).Trim()
            $inlineValue = [regex]::Match($keyText, '^(?<key>.*?)\s+:\s*(?<value>.*)$')
            if ($inlineValue.Success) {
                $keyText = $inlineValue.Groups['key'].Value.Trim()
            } else {
                $explicitKeyPending = $true
            }
            $key = [regex]::Match($keyText, '^(?:"(?<dq>[^"]+)"|''(?<sq>[^'']+)''|(?<plain>[^:#\s][^:]*?))\s*$')
            if (-not $key.Success) {
                throw "Unsupported YAML explicit key in the 'on:' mapping: $trimmed"
            }
            $name = if ($key.Groups['dq'].Success) {
                $key.Groups['dq'].Value
            } elseif ($key.Groups['sq'].Success) {
                $key.Groups['sq'].Value
            } else {
                $key.Groups['plain'].Value.Trim()
            }
            $events.Add($name)
            continue
        }
        if ($trimmed.StartsWith(':')) {
            throw "Unexpected YAML value indicator in the 'on:' mapping: $trimmed"
        }
        $key = [regex]::Match($line, '^\s*(?:"(?<dq>[^"]+)"|''(?<sq>[^'']+)''|(?<plain>[^:#\s][^:]*?))\s*:')
        if ($key.Success) {
            $name = if ($key.Groups['dq'].Success) {
                $key.Groups['dq'].Value
            } elseif ($key.Groups['sq'].Success) {
                $key.Groups['sq'].Value
            } else {
                $key.Groups['plain'].Value.Trim()
            }
            $events.Add($name)
        } else {
            throw "Unsupported YAML syntax in the 'on:' mapping: $trimmed"
        }
    }
    if ($explicitKeyPending) {
        throw "Unsupported YAML explicit key in the 'on:' mapping: missing value indicator"
    }
    return @($events)
}

# ---------------------------------------------------------------------------
# Pure assertion helpers
# ---------------------------------------------------------------------------
$normalizationVectors = @(
    @{ Input = '  Hello, World!  '; Expected = 'hello world' },
    @{ Input = '«Привет» — мир'; Expected = 'привет мир' },
    @{ Input = "Nano-Dictate's"; Expected = 'nano dictate s' },
    @{ Input = '😀🔥'; Expected = '' },
    @{ Input = 'Café'; Expected = 'café' },
    @{ Input = "Multiple`t`nlines"; Expected = 'multiple lines' },
    @{ Input = ''; Expected = '' }
)
foreach ($vector in $normalizationVectors) {
    Assert-Equal "normalizes '$($vector.Input)'" `
        (ConvertTo-NormalizedDictationText -Text $vector.Input) $vector.Expected
}

$exact = Test-DictationPhraseInserted -Transcript 'Nano Dictate, automated check.' `
    -Expected 'nano dictate automated check'
Assert-True 'exact phrase with punctuation matches' $exact.Matched 'exact phrase'
Assert-Equal 'exact phrase reports every token' $exact.OrderedTokens 4

$ordered = Test-DictationPhraseInserted -Transcript 'So, um, Nano Dictate automated check worked.' `
    -Expected 'nano dictate automated check'
Assert-True 'ordered phrase with filler words matches' $ordered.Matched 'ordered containment'

$reordered = Test-DictationPhraseInserted -Transcript 'automated Nano Dictate check' `
    -Expected 'nano dictate automated check'
Assert-True 'reordered phrase does not match' (-not $reordered.Matched) 'order must be preserved'

$missing = Test-DictationPhraseInserted -Transcript 'Nano Dictate check' `
    -Expected 'nano dictate automated check'
Assert-True 'missing word does not match' (-not $missing.Matched) 'all tokens are required'
Assert-Equal 'missing word reports matched fraction' $missing.MatchedFraction 0.5

$emptyTranscript = Test-DictationPhraseInserted -Transcript '' -Expected 'nano dictate automated check'
Assert-True 'empty transcript does not match' (-not $emptyTranscript.Matched) 'empty transcript'

$cyrillic = Test-DictationPhraseInserted -Transcript 'Проверка нанодиктейт прошла успешно' `
    -Expected 'Проверка нанодиктейт прошла успешно'
Assert-True 'Cyrillic phrase matches' $cyrillic.Matched 'cyrillic normalization'

$loose = Test-DictationPhraseInserted -Transcript 'Nano Dictate automated' `
    -Expected 'nano dictate automated check' -MinimumMatchedFraction 0.75
Assert-True 'explicit tolerance accepts three of four tokens' $loose.Matched 'fraction tolerance'

Assert-Throws 'single-word expected phrase is rejected' {
    Test-DictationPhraseInserted -Transcript 'nano' -Expected 'nano'
} 'at least two words'

# ---------------------------------------------------------------------------
# Editor process ownership
# ---------------------------------------------------------------------------
Assert-True 'a Notepad process created by this run is owned' `
    (Test-RealDictationEditorProcessOwned -EditorProcessId 4242 -PreexistingProcessIds @(100, 200)) `
    'a new process must be cleanable'
Assert-True 'a pre-existing Notepad process is not owned' `
    (-not (Test-RealDictationEditorProcessOwned -EditorProcessId 100 -PreexistingProcessIds @(100, 200))) `
    'a shared process must never be terminated'
Assert-True 'an invalid editor process id is not owned' `
    (-not (Test-RealDictationEditorProcessOwned -EditorProcessId 0 -PreexistingProcessIds @(100))) `
    'a missing process cannot be cleaned up'

# ---------------------------------------------------------------------------
# Active editor tab verification
# ---------------------------------------------------------------------------
$activeEditorTitlePattern = [regex]::Escape('nanodictate-real-dictation-abc123')
$activeEditorForeground = [pscustomobject]@{
    Handle = 4242
    Title = 'nanodictate-real-dictation-abc123.txt - Notepad'
    ProcessId = 99
}
Assert-True 'the test-owned editor tab is active when its title is in the foreground' `
    (Test-RealDictationActiveEditorWindow -Foreground $activeEditorForeground `
        -EditorHandle 4242 -TitlePattern $activeEditorTitlePattern) `
    'a matching foreground title must verify the test tab'
Assert-True 'another Notepad tab is not treated as the test editor' `
    (-not (Test-RealDictationActiveEditorWindow -Foreground ([pscustomobject]@{
        Handle = 4242; Title = 'unrelated.txt - Notepad'; ProcessId = 99
    }) -EditorHandle 4242 -TitlePattern $activeEditorTitlePattern)) `
    'an active unrelated tab must not verify the test tab'
Assert-True 'a different foreground window is not treated as the test editor' `
    (-not (Test-RealDictationActiveEditorWindow -Foreground ([pscustomobject]@{
        Handle = 9999; Title = 'nanodictate-real-dictation-abc123.txt - Notepad'; ProcessId = 99
    }) -EditorHandle 4242 -TitlePattern $activeEditorTitlePattern)) `
    'a different foreground window must not verify the test tab'
Assert-True 'a missing foreground window is not treated as the test editor' `
    (-not (Test-RealDictationActiveEditorWindow -Foreground $null `
        -EditorHandle 4242 -TitlePattern $activeEditorTitlePattern)) `
    'a missing foreground window cannot verify the test tab'

# ---------------------------------------------------------------------------
# Editor tab isolation
# ---------------------------------------------------------------------------
$classicEditorTabs = [pscustomobject]@{
    Success = $true; TabContainerCount = 0; TabItemCount = 0; TabNames = @(); Error = $null
}
Assert-True 'a classic editor with no tab container is a single-document target' `
    ((Test-RealDictationEditorTabsIsolated -TabInfo $classicEditorTabs `
        -TitlePattern $activeEditorTitlePattern).Isolated) `
    'a single-document editor must be accepted'
$singleTestTab = [pscustomobject]@{
    Success = $true; TabContainerCount = 1; TabItemCount = 1
    TabNames = @('nanodictate-real-dictation-abc123.txt'); Error = $null
}
Assert-True 'a tabbed editor with only the test tab is a single-document target' `
    ((Test-RealDictationEditorTabsIsolated -TabInfo $singleTestTab `
        -TitlePattern $activeEditorTitlePattern).Isolated) `
    'the test tab must be accepted as the only tab'
$unrelatedSingleTab = [pscustomobject]@{
    Success = $true; TabContainerCount = 1; TabItemCount = 1
    TabNames = @('unrelated.txt'); Error = $null
}
Assert-True 'a tabbed editor whose only tab is unrelated is rejected' `
    (-not (Test-RealDictationEditorTabsIsolated -TabInfo $unrelatedSingleTab `
        -TitlePattern $activeEditorTitlePattern).Isolated) `
    'an unrelated document must not be treated as the test target'
$multiTabEditor = [pscustomobject]@{
    Success = $true; TabContainerCount = 1; TabItemCount = 2
    TabNames = @('nanodictate-real-dictation-abc123.txt', 'unrelated.txt'); Error = $null
}
Assert-True 'a tabbed editor with an unrelated tab is rejected' `
    (-not (Test-RealDictationEditorTabsIsolated -TabInfo $multiTabEditor `
        -TitlePattern $activeEditorTitlePattern).Isolated) `
    'another tab could receive the provider insertion'
$tabItemsWithoutContainer = [pscustomobject]@{
    Success = $true; TabContainerCount = 0; TabItemCount = 1
    TabNames = @('unrelated.txt'); Error = $null
}
Assert-True 'tab items without a tab container still require the test document' `
    (-not (Test-RealDictationEditorTabsIsolated -TabInfo $tabItemsWithoutContainer `
        -TitlePattern $activeEditorTitlePattern).Isolated) `
    'an exposed unrelated tab must never be treated as a single-document editor'
$uninspectedEditorTabs = [pscustomobject]@{
    Success = $false; TabContainerCount = -1; TabItemCount = -1
    TabNames = @(); Error = 'simulated UI Automation failure'
}
Assert-True 'an uninspected tab structure fails closed' `
    (-not (Test-RealDictationEditorTabsIsolated -TabInfo $uninspectedEditorTabs `
        -TitlePattern $activeEditorTitlePattern).Isolated) `
    'UI Automation failure must not be treated as isolation'

# ---------------------------------------------------------------------------
# Editor content ownership
# ---------------------------------------------------------------------------
$editorMarker = 'nanodictate-real-dictation-marker-abc123'
Assert-True 'text carrying the test document marker is owned by this run' `
    (Test-RealDictationEditorContentOwned `
        -Text "nanodictate-real-dictation-marker-abc123`r`nquick brown fox jumps" `
        -Marker $editorMarker) `
    'the marker must bind the read to the test document'
Assert-True 'text from a tab that becomes active during the read is not owned' `
    (-not (Test-RealDictationEditorContentOwned `
        -Text 'quick brown fox jumps' -Marker $editorMarker)) `
    'a tab switch during Ctrl+A/Ctrl+C must not credit another tab'
Assert-True 'an unrelated earlier transcript is not owned' `
    (-not (Test-RealDictationEditorContentOwned `
        -Text 'nanodictate-real-dictation-marker-other quick brown fox jumps' `
        -Marker $editorMarker)) `
    'another run marker must not satisfy this run'
Assert-True 'an empty read is not owned' `
    (-not (Test-RealDictationEditorContentOwned -Text '' -Marker $editorMarker)) `
    'a failed read cannot be credited'
Assert-True 'an empty marker never binds a read' `
    (-not (Test-RealDictationEditorContentOwned -Text 'quick brown fox jumps' -Marker '')) `
    'the marker must not be optional'

$markerPhrase = 'real dictation'
$markerOnlyRead = "$editorMarker`r`n"
Assert-True 'a phrase contained in the marker still proves document ownership' `
    (Test-RealDictationEditorContentOwned -Text $markerOnlyRead -Marker $editorMarker) `
    'ownership must not depend on the phrase being absent from the marker'
$markerOnlyCompared = Remove-RealDictationEditorMarker -Text $markerOnlyRead -Marker $editorMarker
Assert-Equal 'marker removal leaves no phrase behind' `
    (ConvertTo-NormalizedDictationText -Text $markerOnlyCompared) ''
Assert-True 'a phrase contained in the marker alone is not credited as insertion' `
    (-not (Test-DictationPhraseInserted -Transcript $markerOnlyCompared -Expected $markerPhrase).Matched) `
    'the seeded marker must not satisfy the phrase assertion'
$insertedAfterMarker = "$editorMarker`r`nreal dictation"
$insertedAfterMarkerCompared = Remove-RealDictationEditorMarker -Text $insertedAfterMarker -Marker $editorMarker
Assert-True 'a real insertion beside the marker is still credited' `
    ((Test-DictationPhraseInserted -Transcript $insertedAfterMarkerCompared -Expected $markerPhrase).Matched) `
    'marker removal must leave the transcribed phrase intact'
$insertedBeforeMarker = "real dictation`r`n$editorMarker"
$insertedBeforeMarkerCompared = Remove-RealDictationEditorMarker -Text $insertedBeforeMarker -Marker $editorMarker
Assert-True 'an insertion before the marker is still credited' `
    ((Test-DictationPhraseInserted -Transcript $insertedBeforeMarkerCompared -Expected $markerPhrase).Matched) `
    'the marker position must not decide the phrase assertion'

# Regression: the harness comparison must keep the expected phrase intact.
# PowerShell variable names are case-insensitive, so a local "$phraseText"
# assignment used to overwrite the $PhraseText parameter and match the editor
# text against itself.
$insertionUnrelated = Test-RealDictationInsertion `
    -EditorText "$editorMarker`r`nhello world" `
    -Marker $editorMarker -Expected 'quick brown fox jumps'
Assert-True 'an unrelated two-word transcript is not credited as insertion' `
    (-not $insertionUnrelated.Matched) `
    'an unrelated transcript must not satisfy the expected phrase'
Assert-Equal 'the expected phrase survives the unrelated comparison' `
    $insertionUnrelated.Comparison.ExpectedNormalized 'quick brown fox jumps'
Assert-Equal 'the unrelated transcript is compared unchanged' `
    $insertionUnrelated.Comparison.TranscriptNormalized 'hello world'
Assert-True 'the unrelated transcript still belongs to this run''s document' `
    $insertionUnrelated.Owned 'the marker was present, so ownership itself is not the reason'

$insertionEmpty = Test-RealDictationInsertion `
    -EditorText "$editorMarker`r`n" `
    -Marker $editorMarker -Expected 'quick brown fox jumps'
Assert-True 'an empty transcript is not credited as insertion' `
    (-not $insertionEmpty.Matched) 'a marker-only read has no transcription to credit'
Assert-Equal 'an empty transcript compares against the expected phrase' `
    $insertionEmpty.Comparison.ExpectedNormalized 'quick brown fox jumps'

$insertionUnread = Test-RealDictationInsertion -EditorText '' `
    -Marker $editorMarker -Expected 'quick brown fox jumps'
Assert-True 'an unread editor is not owned or credited' `
    (-not $insertionUnread.Owned -and -not $insertionUnread.Matched) `
    'a failed read cannot be credited'

$insertionReal = Test-RealDictationInsertion `
    -EditorText "$editorMarker`r`nquick brown fox jumps" `
    -Marker $editorMarker -Expected 'quick brown fox jumps'
Assert-True 'a real insertion is still credited' $insertionReal.Matched `
    'the marker-aware helper must not reject a genuine insertion'

# ---------------------------------------------------------------------------
# Virtual audio endpoint heuristics and routing
# ---------------------------------------------------------------------------
$physical = @(
    [pscustomobject]@{ Id = 'cap-phys'; Name = 'Microphone Array (Realtek Audio)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-phys'; Name = 'Speakers (Realtek Audio)'; Flow = 'render'; State = 'active' }
)
Assert-True 'physical microphone is not a virtual capture endpoint' `
    ($null -eq (Find-VirtualCaptureEndpoint -Endpoints $physical)) 'physical endpoints must not count'

$disabledCable = @(
    [pscustomobject]@{ Id = 'cap-cable'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'disabled' }
)
Assert-True 'disabled virtual cable is not usable' `
    ($null -eq (Find-VirtualCaptureEndpoint -Endpoints $disabledCable)) 'state must be active'

$cable = @(
    [pscustomobject]@{ Id = 'cap-cable'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-cable'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
    [pscustomobject]@{ Id = 'cap-phys'; Name = 'Microphone Array (Realtek Audio)'; Flow = 'capture'; State = 'active' }
)
$found = Find-VirtualCaptureEndpoint -Endpoints $cable
Assert-Equal 'virtual cable capture endpoint is found' $found.Endpoint.Id 'cap-cable'
Assert-Equal 'virtual cable match records its pattern' $found.MatchedPattern 'CABLE Output*'

$paired = Get-PairedRenderEndpoint -CaptureEndpoint $cable[0] -RenderEndpoints $cable
Assert-Equal 'CABLE Output pairs with CABLE Input' $paired.Endpoint.Id 'ren-cable'

$duplicateCable = @(
    [pscustomobject]@{ Id = 'cap-cable'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-cable-a'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-cable-b'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
)
$ambiguousPair = Get-PairedRenderEndpoint -CaptureEndpoint $duplicateCable[0] -RenderEndpoints $duplicateCable
Assert-True 'ambiguous duplicate render endpoints are not paired' `
    ($null -eq $ambiguousPair.Endpoint) 'the first duplicate must not be selected'
Assert-Match 'ambiguous pairing reports the duplicate endpoints' `
    $ambiguousPair.Reason 'ambiguous render endpoints'
$ambiguousRoute = Resolve-VirtualAudioRoute -Endpoints $duplicateCable `
    -DefaultCaptureEndpoint $duplicateCable[0]
Assert-True 'ambiguous render pairing blocks the reachable route' `
    (-not $ambiguousRoute.CaptureEndpointReachable) `
    'a reachable route requires one unambiguous render endpoint'

$voicemeeter = @(
    [pscustomobject]@{ Id = 'cap-vm'; Name = 'VoiceMeeter Output (VB-Audio VoiceMeeter VAIO)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-vm'; Name = 'VoiceMeeter Input (VB-Audio VoiceMeeter VAIO)'; Flow = 'render'; State = 'active' }
)
$vmPaired = Get-PairedRenderEndpoint -CaptureEndpoint $voicemeeter[0] -RenderEndpoints $voicemeeter
Assert-Equal 'VoiceMeeter Output pairs with VoiceMeeter Input' $vmPaired.Endpoint.Id 'ren-vm'

$unpaired = Get-PairedRenderEndpoint -CaptureEndpoint $cable[0] -RenderEndpoints $physical
Assert-True 'capture without a matching render group is not reachable' `
    ($null -eq $unpaired.Endpoint) $unpaired.Reason

$routeDefault = Resolve-VirtualAudioRoute -Endpoints $cable -DefaultCaptureEndpoint $cable[0]
Assert-True 'virtual default capture is the product route' $routeDefault.DefaultCaptureIsVirtual 'default route'
Assert-True 'virtual default route is reachable' $routeDefault.CaptureEndpointReachable 'reachable'
Assert-Equal 'reachable route picks the paired render endpoint' $routeDefault.PairedRender.Id 'ren-cable'

$routeNotDefault = Resolve-VirtualAudioRoute -Endpoints $cable -DefaultCaptureEndpoint $cable[2]
Assert-True 'non-default virtual cable is not the product route' (-not $routeNotDefault.DefaultCaptureIsVirtual) 'default mismatch'
Assert-Match 'non-default route explains the product default' $routeNotDefault.Reason 'default console capture endpoint is'

$routeNone = Resolve-VirtualAudioRoute -Endpoints $physical -DefaultCaptureEndpoint $physical[0]
Assert-True 'physical-only runner has no virtual route' (-not $routeNone.DefaultCaptureIsVirtual) 'no cable'
Assert-Match 'physical-only runner reports a specific limitation' $routeNone.Reason 'no active virtual capture endpoint'

$routeByName = Resolve-VirtualAudioRoute -Endpoints @(
    [pscustomobject]@{ Id = ''; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = ''; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
) -DefaultCaptureEndpoint ([pscustomobject]@{ Id = ''; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' })
Assert-True 'name-based route works when ids are empty' $routeByName.DefaultCaptureIsVirtual 'name fallback'

$twoCableRoutes = @(
    [pscustomobject]@{ Id = 'cap-a'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-a'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
    [pscustomobject]@{ Id = 'cap-b'; Name = 'VoiceMeeter Output (VB-Audio VoiceMeeter VAIO)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-b'; Name = 'VoiceMeeter Input (VB-Audio VoiceMeeter VAIO)'; Flow = 'render'; State = 'active' }
)
$routeSecondDefault = Resolve-VirtualAudioRoute -Endpoints $twoCableRoutes -DefaultCaptureEndpoint $twoCableRoutes[2]
Assert-Equal 'default virtual capture is selected over the first cable' $routeSecondDefault.VirtualCapture.Id 'cap-b'
Assert-True 'default virtual capture is the product route' $routeSecondDefault.DefaultCaptureIsVirtual 'default must win over enumeration order'
Assert-Equal 'default virtual capture pairs its own render endpoint' $routeSecondDefault.PairedRender.Id 'ren-b'

$routeSameNameDifferentId = Resolve-VirtualAudioRoute -Endpoints @(
    [pscustomobject]@{ Id = 'cap-a'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-a'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
) -DefaultCaptureEndpoint ([pscustomobject]@{ Id = 'cap-b'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' })
Assert-True 'a friendly-name match does not override different nonempty ids' `
    (-not $routeSameNameDifferentId.DefaultCaptureIsVirtual) 'ids must decide identity'

$routeExactIdFirst = Resolve-VirtualAudioRoute -Endpoints @(
    [pscustomobject]@{ Id = ''; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'cap-default'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-default'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
) -DefaultCaptureEndpoint ([pscustomobject]@{ Id = 'cap-default'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' })
Assert-Equal 'an exact capture id wins over an earlier same-named candidate' `
    $routeExactIdFirst.VirtualCapture.Id 'cap-default'
Assert-True 'the exact id candidate is the product default' `
    $routeExactIdFirst.DefaultCaptureIsVirtual 'the id match must win'

$routeAmbiguousName = Resolve-VirtualAudioRoute -Endpoints @(
    [pscustomobject]@{ Id = ''; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = ''; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = 'ren-cable'; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
) -DefaultCaptureEndpoint ([pscustomobject]@{ Id = ''; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' })
Assert-True 'an ambiguous friendly-name fallback is not the product default' `
    (-not $routeAmbiguousName.DefaultCaptureIsVirtual) 'a name must identify exactly one candidate'

$routeNoRenderId = Resolve-VirtualAudioRoute -Endpoints @(
    [pscustomobject]@{ Id = 'cap-cable'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' }
    [pscustomobject]@{ Id = ''; Name = 'CABLE Input (VB-Audio Virtual Cable)'; Flow = 'render'; State = 'active' }
) -DefaultCaptureEndpoint ([pscustomobject]@{ Id = 'cap-cable'; Name = 'CABLE Output (VB-Audio Virtual Cable)'; Flow = 'capture'; State = 'active' })
Assert-True 'a render endpoint without a usable device id is not reachable' `
    (-not $routeNoRenderId.CaptureEndpointReachable) 'playback needs a device id'
Assert-Match 'an unusable render id is explained' `
    $routeNoRenderId.PairedRenderReason 'no usable device id'

$defaultPhraseTokens = (Get-DictationTokens -Text 'quick brown fox jumps').Count
Assert-Equal 'default qualification phrase has four tokens' $defaultPhraseTokens 4
Assert-True 'default qualification phrase passes the harness token guard' `
    ($defaultPhraseTokens -ge 2) 'the default phrase must satisfy the minimum-two-token guard'

# ---------------------------------------------------------------------------
# Verdict vocabulary
# ---------------------------------------------------------------------------
$guiPass = [pscustomobject]@{
    AppLaunched = $true; EditorFocused = $true; DoubleAltDelivered = $true
    HudAppeared = $true; RecordingPhase = $true
}
$audioPass = [pscustomobject]@{
    VirtualCaptureEndpointPresent = $true; DefaultCaptureIsVirtual = $true
    WavPlayed = $true; PhraseMatched = $true
}
$guiFail = [pscustomobject]@{
    AppLaunched = $false; EditorFocused = $false; DoubleAltDelivered = $false
    HudAppeared = $false; RecordingPhase = $false
}
$audioFail = [pscustomobject]@{
    VirtualCaptureEndpointPresent = $false; DefaultCaptureIsVirtual = $false
    WavPlayed = $false; PhraseMatched = $false
}

$full = Get-RealDictationVerdict -Gui $guiPass -Audio $audioPass
Assert-Equal 'complete evidence is FULL E2E VERIFIED' $full.Status 'FULL E2E VERIFIED'
Assert-True 'FULL has no unverified segments' ($full.UnverifiedSegments.Count -eq 0) 'unverified list'

$guiOnly = Get-RealDictationVerdict -Gui $guiPass -Audio $audioFail
Assert-Equal 'GUI-only evidence is PARTIAL VERIFIED' $guiOnly.Status 'PARTIAL VERIFIED'
Assert-Equal 'GUI-only evidence names the four audio segments' $guiOnly.UnverifiedSegments.Count 4

$guiWithoutRecording = [pscustomobject]@{
    AppLaunched = $true; EditorFocused = $true; DoubleAltDelivered = $true
    HudAppeared = $true; RecordingPhase = $false
}
$activationOnly = Get-RealDictationVerdict -Gui $guiWithoutRecording -Audio $audioFail
Assert-Equal 'activation without a recording HUD is not a partial leg' `
    $activationOnly.Status 'NOT VERIFIED / HOSTED RUNNER BLOCKED'
Assert-True 'activation without recording names the missing recording phase' `
    ($activationOnly.UnverifiedSegments -contains 'recording HUD phase reached') 'recording phase must be required'

$audioOnly = Get-RealDictationVerdict -Gui $guiFail -Audio $audioPass
Assert-Equal 'audio-only evidence is PARTIAL VERIFIED' $audioOnly.Status 'PARTIAL VERIFIED'

$blocked = Get-RealDictationVerdict -Gui $guiFail -Audio $audioFail
Assert-Equal 'no evidence is NOT VERIFIED / HOSTED RUNNER BLOCKED' $blocked.Status 'NOT VERIFIED / HOSTED RUNNER BLOCKED'

$probe = Get-RealDictationVerdict -Gui $guiFail -Audio $audioFail -ProbeOnly
Assert-Equal 'probe-only run is reported separately' $probe.Status 'NOT VERIFIED / PROBE ONLY'

Assert-Equal 'fatal harness failure exits 1' (Get-RealDictationExitCode -Failed) 1
Assert-Equal 'full verification exits 0' `
    (Get-RealDictationExitCode -FullyVerified $true) 0
Assert-Equal 'a non-full qualification exits 2' `
    (Get-RealDictationExitCode -FullyVerified $false) 2
Assert-Equal 'a completed probe-only run exits 0' `
    (Get-RealDictationExitCode -FullyVerified $false -ProbeOnly) 0
Assert-Equal 'a failed probe-only run exits 1' `
    (Get-RealDictationExitCode -FullyVerified $false -ProbeOnly -Failed) 1

# ---------------------------------------------------------------------------
# HUD attribution
# ---------------------------------------------------------------------------
$recordingHud = [pscustomobject]@{ Handle = 11; Width = 220; Height = 178 }
$recordingBaseline = @([pscustomobject]@{ Handle = 11; Width = 220; Height = 178; Phase = 'recording' })
Assert-Equal 'HUD geometry classifies the recording panel' `
    (Get-RealDictationHudPhase -Window $recordingHud) 'recording'
Assert-Equal 'HUD phase scales with the observed width' `
    (Get-RealDictationHudPhase -Window ([pscustomobject]@{ Handle = 14; Width = 440; Height = 356 })) 'recording'
Assert-True 'an unchanged pre-existing recording HUD is not a new activation' `
    (-not (Test-RealDictationHudChanged -Window $recordingHud -Baseline $recordingBaseline)) `
    'a baseline window that never changes must not credit activation'
Assert-True 'a resize of a pre-existing recording HUD is not a new activation' `
    (-not (Test-RealDictationHudChanged -Window ([pscustomobject]@{ Handle = 11; Width = 440; Height = 356 }) -Baseline $recordingBaseline)) `
    'recording-to-recording geometry changes must not credit activation'
$idleBaseline = @([pscustomobject]@{ Handle = 12; Width = 220; Height = 150; Phase = 'starting-or-error' })
Assert-True 'a pre-existing starting HUD that reaches recording without the test hotkey is not a new activation' `
    (-not (Test-RealDictationHudChanged -Window ([pscustomobject]@{ Handle = 12; Width = 220; Height = 178 }) -Baseline $idleBaseline)) `
    'an earlier capture can advance starting to recording when its first audio block arrives'
Assert-True 'a new HUD handle is not credited while a pre-existing HUD is visible' `
    (-not (Test-RealDictationHudChanged -Window ([pscustomobject]@{ Handle = 13; Width = 220; Height = 178 }) -Baseline $recordingBaseline)) `
    'HUD attribution requires a hidden baseline'
Assert-True 'a HUD that appears after a hidden baseline is attributable' `
    (Test-RealDictationHudChanged -Window ([pscustomobject]@{ Handle = 13; Width = 220; Height = 178 }) -Baseline @()) `
    'a window observed while no agent HUD was visible is a post-hotkey appearance'

# ---------------------------------------------------------------------------
# Summary rendering
# ---------------------------------------------------------------------------
$summary = Format-RealDictationSummary -Evidence ([pscustomobject]@{
    status = 'PARTIAL VERIFIED'
    tested = [pscustomobject]@{
        source = 'published'; version = '0.1.46'; commit = 'abc123'; installerSha256 = 'deadbeef'
    }
    environment = [pscustomobject]@{
        runnerImage = 'win22 20261101'
        run = [pscustomobject]@{ runUrl = 'https://github.com/example/actions/runs/1' }
        session = [pscustomobject]@{ sessionId = 1; desktopName = 'Default'; inputDesktopAvailable = $true }
    }
    segments = @(
        [pscustomobject]@{ name = 'HUD appeared after Double-Alt'; observed = $true; detail = 'visible after 240 ms' }
        [pscustomobject]@{ name = 'virtual capture endpoint present'; observed = $false; detail = 'no active virtual capture endpoint' }
    )
    limitations = @('no active virtual capture endpoint is installed on this runner')
    evidenceFiles = @('windows/artifacts/real-dictation/evidence.json')
})
Assert-Contains 'summary states the verdict' $summary '**Status: PARTIAL VERIFIED**'
Assert-Contains 'summary links the Actions run' $summary 'https://github.com/example/actions/runs/1'
Assert-Contains 'summary lists the observed limitation' $summary 'no active virtual capture endpoint is installed'
Assert-Contains 'summary warns that a segment pass is not verification' $summary 'A per-segment PASS only means that step was observed'

$summaryWithoutProbe = Format-RealDictationSummary -Evidence ([pscustomobject]@{
    status = 'NOT VERIFIED / HOSTED RUNNER BLOCKED'
    tested = [pscustomobject]@{
        source = 'published'; version = 'unknown'; commit = 'unknown'; installerSha256 = ''
    }
    environment = [pscustomobject]@{
        runnerImage = ''; session = $null
    }
    segments = @()
    limitations = @('the session probe failed')
    evidenceFiles = @()
})
Assert-Contains 'summary survives a failed session probe' $summaryWithoutProbe 'probe unavailable'
Assert-Contains 'summary states a blocked verdict' $summaryWithoutProbe '**Status: NOT VERIFIED / HOSTED RUNNER BLOCKED**'

# ---------------------------------------------------------------------------
# Workflow and harness contracts
# ---------------------------------------------------------------------------
$workflow = Read-Text '.github/workflows/windows-real-dictation.yml'
Assert-Contains 'qualification workflow is manually dispatched' $workflow 'workflow_dispatch:'
Assert-Match 'qualification workflow is read-only' $workflow '(?m)^permissions:\s*\r?\n\s+contents: read\s*$'
Assert-NotContains 'qualification workflow has no pull_request trigger' $workflow 'pull_request'
# Parse the `on:` mapping structurally and assert its complete event set.
# Workflow_run, workflow_call or any other extra trigger must fail this, even
# when the key is quoted, not only push and schedule.
$triggerNames = @(Get-WorkflowTriggerNames -Text $workflow)
Assert-Equal 'qualification workflow declares exactly the workflow_dispatch trigger' `
    ($triggerNames -join ',') 'workflow_dispatch'
Assert-Equal 'trigger parsing includes a quoted extra event' `
    ((Get-WorkflowTriggerNames -Text "`"on`":`n  workflow_dispatch:`n  `"workflow_call`":`n    inputs: {}`n") -join ',') `
    'workflow_dispatch,workflow_call'
Assert-Equal 'trigger parsing reads an explicit mapping key' `
    ((Get-WorkflowTriggerNames -Text "on:`n  workflow_dispatch:`n  ? workflow_call`n  :`n") -join ',') `
    'workflow_dispatch,workflow_call'
Assert-Equal 'trigger parsing reads a flow sequence' `
    ((Get-WorkflowTriggerNames -Text "on: [workflow_dispatch]`n") -join ',') 'workflow_dispatch'
Assert-Throws 'trigger parsing rejects an inline flow mapping' {
    Get-WorkflowTriggerNames -Text "on: {workflow_call: null,`n  workflow_dispatch: null}`n"
} 'Unsupported YAML'
Assert-Throws 'trigger parsing rejects a single-line inline flow mapping' {
    Get-WorkflowTriggerNames -Text "on: {workflow_dispatch: null}`n"
} 'Unsupported YAML'
Assert-Equal 'trigger parsing ignores an on key inside a block scalar' `
    ((Get-WorkflowTriggerNames -Text "name: |`n  on:`n    workflow_dispatch:`non:`n  workflow_dispatch:`n  workflow_call:`n") -join ',') `
    'workflow_dispatch,workflow_call'
Assert-Equal 'trigger parsing ignores an indented on key' `
    ((Get-WorkflowTriggerNames -Text "jobs:`n  build:`n    on: ignored`non:`n  workflow_dispatch:`n") -join ',') `
    'workflow_dispatch'
Assert-Throws 'trigger parsing rejects unsupported event-level YAML' {
    Get-WorkflowTriggerNames -Text "on:`n  - workflow_dispatch`n"
} 'Unsupported YAML'
Assert-NotContains 'qualification workflow uses no secrets' $workflow 'secrets.'
Assert-Contains 'qualification job uses the hosted Windows runner' $workflow 'runs-on: windows-latest'
Assert-Contains 'qualification runs its own contract tests first' $workflow 'scripts/test-windows-real-dictation.ps1'
Assert-Match 'qualification skips contract tests for probe-only dispatches' `
    $workflow '(?s)- name: Verify qualification harness contracts\s+if: \$\{\{ !inputs\.probe_only \}\}\s+shell: pwsh'
Assert-Contains 'qualification runs the real harness' $workflow 'windows/package/test-real-dictation.ps1'
Assert-Contains 'qualification accepts a probe-only feasibility run' $workflow 'ND_PROBE_ONLY'
Assert-Contains 'qualification accepts a test-owned phrase WAV' $workflow 'ND_PHRASE_WAV'
Assert-Contains 'qualification accepts a non-secret provider config' $workflow 'ND_CONFIG_PATH'
Assert-Contains 'qualification can test the published installer' $workflow 'source:'
Assert-Contains 'qualification can test an exact-commit candidate' $workflow 'candidate'
Assert-Contains 'qualification retains evidence on failure' $workflow 'if: always()'
Assert-Contains 'qualification uploads evidence artifacts' $workflow 'windows/artifacts/real-dictation/**'
Assert-Contains 'qualification documents default-branch dispatch registration' $workflow 'not found on the default branch'
Assert-Contains 'qualification artifact name includes the run attempt' $workflow '${{ github.run_attempt }}'
Assert-Match 'qualification requires a descendant path at a directory boundary' `
    $workflow 'StartsWith\(\$prefix, \[StringComparison\]::OrdinalIgnoreCase\)'
Assert-Contains 'qualification rejects a config inside uploaded evidence' `
    $workflow 'ND_CONFIG_PATH must not point into an uploaded evidence directory'
Assert-Match 'qualification gates candidate setup on a non-probe full run' `
    $workflow "inputs\.source == 'candidate' && !inputs\.probe_only"
Assert-Match 'qualification keeps the candidate installer out of probe-only runs' `
    $workflow "ND_PROBE_ONLY -ne 'true'"
Assert-Match 'qualification skips fixture resolution in probe-only runs' `
    $workflow '(?s)if \(\$env:ND_PROBE_ONLY -ne ''true''\) \{\s*foreach \(\$option'

# The qualification workflow is dispatch-only, so its focused contract tests
# also run there. A separate non-required pull-request check gives them a
# passing result without becoming a new pass condition on the required Windows
# host job (issue #254 keeps CI gates unchanged).
$windowsHostWorkflow = Read-Text '.github/workflows/windows.yml'
Assert-NotContains 'required Windows host CI does not run the qualification contract tests' `
    $windowsHostWorkflow 'pwsh -NoProfile -File scripts/test-windows-real-dictation.ps1'
Assert-NotContains 'required Windows host CI does not trigger on qualification-only scripts' `
    $windowsHostWorkflow 'scripts/windows-real-dictation'
Assert-NotContains 'required Windows host CI does not trigger on the qualification workflow' `
    $windowsHostWorkflow 'windows-real-dictation.yml'
Assert-Contains 'required Windows host CI keeps the Windows product path filter' `
    $windowsHostWorkflow "'windows/**'"
$contractWorkflow = Read-Text '.github/workflows/windows-real-dictation-contracts.yml'
Assert-Match 'a separate non-required check runs on pull requests' `
    $contractWorkflow '(?m)^  pull_request:'
Assert-Contains 'the separate check runs the qualification contract tests' `
    $contractWorkflow 'pwsh -NoProfile -File scripts/test-windows-real-dictation.ps1'
Assert-Contains 'the separate check runs the Windows-only registry helper tests' `
    $contractWorkflow 'runs-on: windows-latest'

$harness = Read-Text 'windows/package/test-real-dictation.ps1'
Assert-Contains 'harness installs the actual installer' $harness 'Invoke-BoundedInstallerProcess'
Assert-Contains 'harness verifies the published SHA-256' $harness 'SHA256SUMS.txt'
Assert-Contains 'harness resolves the tested published release commit' $harness 'commits/v$resolvedVersion'
Assert-Contains 'harness records an unknown tested commit when release resolution fails' `
    $harness "`$script:testedCommit = 'unknown'"
Assert-Contains 'published qualification starts with an unknown tested commit' `
    $harness "`$testedCommit = if (`$Source -eq 'candidate' -and `$env:GITHUB_SHA) { `$env:GITHUB_SHA } else { 'unknown' }"
Assert-Contains 'published qualification requires a validated release commit' `
    $harness "if (`$null -ne `$releaseCommit -and [string]`$releaseCommit.sha -match '^[0-9a-fA-F]{40}$')"
Assert-Contains 'workflow checkout SHA stays in environment.run.sha' `
    $harness 'sha = [string]$env:GITHUB_SHA'
Assert-Match 'harness gates the phrase token count on a full run' `
    $harness 'if \(-not \$ProbeOnly -and \(Get-DictationTokens -Text \$PhraseText\)\.Count -lt 2\)'
Assert-Contains 'harness requires an interactive input desktop' $harness 'InputDesktopAvailable'
Assert-Match 'harness stops a full run before setup without an input desktop' `
    $harness '(?s)if \(-not \$sessionProbe\.InputDesktopAvailable\) \{.*?no installer was downloaded or run.*?Get-RealDictationExitCode -FullyVerified \$false.*?exit \$blockedExitCode.*?# Install the actual distribution'
Assert-Contains 'harness enumerates real WASAPI endpoints' $harness 'Get-RealDictationAudioEndpoint'
Assert-Contains 'harness focuses Notepad' $harness "notepad.exe"
Assert-Contains 'harness tolerates packaged Notepad hosting' $harness 'Get-RealDictationWindowByTitlePattern'
Assert-Contains 'harness scopes the editor fallback to its own unique file' $harness 'nanodictate-real-dictation-'
Assert-Contains 'harness requires its unique file for initial editor discovery' `
    $harness 'Where-Object { $_.Title -match $editorTitlePattern }'
Assert-NotContains 'harness initial editor discovery does not accept any Notepad title' `
    $harness "`$_.Title -match 'Notepad'"
Assert-NotContains 'harness does not infer Notepad tab ownership from a PID' `
    $harness 'Test-RealDictationEditorProcessOwned'
Assert-NotContains 'harness never closes potentially shared Notepad windows' `
    $harness 'CloseMainWindow()'
Assert-NotContains 'harness never force-stops the Notepad launcher' `
    $harness 'Stop-Process -Id $notepadProcess.Id'
Assert-NotContains 'harness never force-stops the discovered Notepad host' `
    $harness 'Stop-Process -Id $notepadWindow.ProcessId'
Assert-NotContains 'harness never force-stops Notepad by process name' `
    $harness 'Stop-Process -Name notepad'
Assert-Contains 'harness verifies the test-owned editor tab before reading' `
    $harness 'test-owned editor tab active before reading'
Assert-Contains 'harness refuses to read an unverified editor tab' `
    $harness "Method = 'active-tab-unverified'"
Assert-Contains 'harness rechecks the test-owned editor tab after reading' `
    $harness 'test-owned editor tab active after reading'
Assert-Contains 'harness rejects text read while the editor tab changed' `
    $harness "Method = 'active-tab-changed-during-read'"
Assert-Contains 'harness seeds a run-unique marker into its test document' `
    $harness "`$editorMarker = 'nanodictate-real-dictation-marker-'"
Assert-Contains 'harness binds the read text to its test document marker' `
    $harness 'Test-RealDictationInsertion -EditorText $editorText.Text'
Assert-Contains 'harness matches against the expected phrase parameter' `
    $harness '-Marker $editorMarker -Expected $PhraseText'
# PowerShell variable names are case-insensitive, so a differently cased
# assignment (for example $PHRASETEXT = $insertion.TranscriptText) must also be
# rejected. A case-sensitive regex misses it, and a case-insensitive one would
# also match the parameter default, so inspect real assignment targets with the
# PowerShell parser.
$harnessTokens = $null
$harnessParseErrors = $null
$harnessAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repoRoot 'windows/package/test-real-dictation.ps1'), [ref]$harnessTokens, [ref]$harnessParseErrors)
Assert-True 'harness parses without syntax errors' ($harnessParseErrors.Count -eq 0) `
    ($harnessParseErrors -join '; ')
$phraseReassignments = @($harnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
    $node.Left.VariablePath.UserPath -eq 'PhraseText'
}, $true))
Assert-Equal 'harness never reassigns the expected phrase variable' $phraseReassignments.Count 0
Assert-NotContains 'harness no longer reuses the expected phrase variable name' `
    $harness '$phraseText'
Assert-Contains 'harness requires marker ownership before crediting insertion' `
    $harness '$phraseInserted = [bool]($match.Matched -and $contentOwned -and $insertionTargetHeld)'
Assert-Contains 'harness sends a real Double-Alt' $harness 'Send-RealDictationDoubleAlt'
Assert-Contains 'harness observes the recording HUD phase' $harness 'RecordingObserved'
Assert-Contains 'harness routes the WAV into the virtual cable' $harness 'Invoke-RealDictationWavPlayback'
Assert-Contains 'harness asserts the inserted phrase through the marker-aware helper' `
    $harness 'Test-RealDictationInsertion'
Assert-Contains 'harness stops dictation through the product hotkey' $harness "Send-RealDictationKey -Key 'return'"
Assert-Contains 'harness applies an operator provider config' $harness 'config.toml'
Assert-Contains 'harness never uploads the user config' $harness 'never uploaded'
Assert-Contains 'harness records the observed limitation list' $harness 'Add-Limitation'
Assert-Contains 'harness documents that limitations never become passes' $harness 'never converted into a pass'
Assert-Contains 'harness fails a non-full qualification run' $harness 'Get-RealDictationExitCode'
Assert-Contains 'harness captures screenshot evidence' $harness 'Save-EvidenceScreenshot'
Assert-Contains 'harness requires window evidence for a window screenshot' `
    $harness '$result.WindowEvidence'
Assert-Contains 'harness records screenshot capture failures instead of aborting' `
    $harness 'was not captured because the capture call failed'
Assert-Match 'harness catches screenshot capture exceptions and continues' `
    $harness '(?s)try \{\s*\$result = Save-RealDictationScreenshot.*?\}\s*catch \{.*?return'
Assert-Contains 'harness restores a replaced provider config' $harness '$configExistedBefore'
Assert-Contains 'harness resolves a config backup outside evidence directories' `
    $harness 'Resolve-RealDictationConfigBackupDirectory'
Assert-Contains 'harness excludes both evidence directories from the config backup' `
    $harness '-ExcludedDirectory @($EvidenceDirectory, $LogDirectory)'
Assert-NotContains 'harness does not use the raw temp path for the config backup' `
    $harness 'Join-Path ([System.IO.Path]::GetTempPath())'
Assert-Contains 'harness captures the pre-install config state' `
    $harness 'Get-RealDictationProviderConfigState'
Assert-Match 'harness snapshots the config before invoking setup' `
    $harness '(?s)\$configTarget = Join-Path \$env:APPDATA.*?Get-RealDictationProviderConfigState.*?Invoke-BoundedInstallerProcess -FilePath \$installer'
Assert-Match 'harness requires cleanup before setup can create the config' `
    $harness '(?s)\$configCleanupRequired = \$true.*?Invoke-BoundedInstallerProcess -FilePath \$installer'
Assert-Contains 'harness delegates config restoration and retention' `
    $harness 'Complete-RealDictationProviderConfigCleanup'
Assert-Match 'harness keeps the backup directory when restoration fails' `
    $harness '(?s)if \(-not \$configRestoreFailed.*?Remove-Item -LiteralPath \$configBackupDirectory'
Assert-Contains 'harness reports a failed config restoration' `
    $harness 'Could not restore the provider config'
Assert-Contains 'harness detects a registered installation before setup' `
    $harness 'Get-RealDictationRegisteredInstallation'
Assert-Match 'harness refuses a registered installation before invoking setup' `
    $harness '(?s)Get-RealDictationRegisteredInstallation.*?throw "A registered NanoDictate installation'
Assert-Contains 'harness refuses a non-empty installation directory before setup' `
    $harness 'already contains files'
Assert-Match 'harness removes partial setup files when no uninstaller exists' `
    $harness '(?s)unins000\.exe.*?Remove-Item -LiteralPath \$installedDirectory -Recurse -Force'
Assert-Contains 'harness records an audio probe error instead of aborting' `
    $harness "'audio endpoint probe'"
Assert-Contains 'harness keeps the GUI leg when the audio probe fails' $harness '$audioProbeError'
Assert-Contains 'harness reads the shared startup entry through the module helper' `
    $harness 'Get-RealDictationStartupEntry -KeyPath $startupKeyPath -ValueName ''NanoDictate'''
Assert-Contains 'harness refuses an existing NanoDictate startup entry' `
    $harness 'existing NanoDictate startup entry already exists'
Assert-Contains 'harness refuses to assume an unreadable startup entry is absent' `
    $harness 'Could not read the NanoDictate startup entry'
Assert-Contains 'harness rechecks the test tab before requesting transcription' `
    $harness 'test-owned editor tab active before requesting transcription'
Assert-Contains 'harness cancels instead of transcribing into another editor' `
    $harness 'the recording was cancelled so the transcript cannot be inserted into another document'
Assert-Contains 'harness requires an isolated desktop before activation' `
    $harness 'isolated desktop before activation'
Assert-Contains 'harness refuses a shared desktop before recording' `
    $harness 'Refusing to activate dictation on a shared desktop'
Assert-Contains 'harness enumerates every visible desktop window for isolation' `
    $harness 'Get-RealDictationDesktopWindow'
Assert-Equal 'harness uses the guarded stop only in the routed playback path' `
    ([regex]::Matches($harness, [regex]::Escape('Invoke-RealDictationGuardedStop `')).Count) 1
Assert-Match 'harness cancels a no-route recording with Escape instead of Return' `
    $harness '(?s)if \(-not \$routeReachableAtActivation\) \{.*?Send-RealDictationKey -Key ''escape''.*?Wait-RealDictationHudHidden.*?\} else \{'
Assert-Contains 'harness installs an event-driven foreground guard before Return' `
    $harness 'New-RealDictationForegroundGuard'
Assert-Match 'harness checks the guard before sending Return' `
    $harness '(?s)\$guard\.Start\(\).*?if \(-not \$guard\.CheckNow\(\)\).*?Send-RealDictationKey -Key ''return'''
Assert-Contains 'harness verifies the guard hook immediately before Return' `
    $harness '$hookVerified = $guard.VerifyKeyboardHook(500)'
Assert-Match 'harness cancels when the guard hook no longer acknowledges a probe' `
    $harness '(?s)\$hookVerified = \$guard\.VerifyKeyboardHook\(500\).*?if \(\$hookVerified -and \$guard\.CheckNow\(\)\).*?Send-RealDictationKey -Key ''return'''
Assert-Contains 'harness verifies the guard hook again after provider completion' `
    $harness '$hookHealthyAfterCompletion = $guard.VerifyKeyboardHook(500)'
Assert-Match 'harness withholds insertion credit when the guard hook stops answering' `
    $harness '(?s)\$null -eq \$waitError -and \$hookHealthyAfterCompletion -eq \$true'
Assert-Contains 'harness reports a foreground-lock release failure as cleanup failure' `
    $harness 'could not release its foreground lock'
Assert-Contains 'harness fails closed when the guard does not acquire the foreground lock' `
    $harness 'did not acquire the foreground lock'
Assert-Contains 'harness cancels when the foreground guard reports a loss' `
    $harness '$guard.CancelSent'
Assert-Contains 'harness fails closed when the foreground guard cannot be installed' `
    $harness 'The foreground guard could not be installed'
Assert-NotContains 'harness no longer polls foreground ownership in the HUD wait' `
    $harness 'HoldForegroundHandle'
Assert-Contains 'harness requires the guarded stop to have requested transcription' `
    $harness '$insertionTargetHeld = [bool]$stop.InsertionTargetHeld'
Assert-Contains 'harness retains every foreground guard for the whole run' `
    $harness '$script:retainedForegroundGuards.Add($guard)'
Assert-NotContains 'harness does not treat a quiet input interval as insertion completion' `
    $harness 'LastInjectedInputMilliseconds'
Assert-NotContains 'harness no longer disposes the guard while insertion may still be in flight' `
    $harness 'Wait-RealDictationInsertionSettled'
Assert-Contains 'harness retains the guard when the HUD wait throws' `
    $harness '$waitError = $_'
Assert-Match 'harness terminates and closes the launched-agent job before waiting' `
    $harness '(?s)\$agentJob\.Terminate\(\).*?\$agentJob\.Dispose\(\).*?while \(\$true\)'
Assert-Match 'harness retains the foreground guard until agent termination is confirmed' `
    $harness '(?s)while \(\$true\).*?if \(\$remainingAgents\.Count -eq 0\)\s*\{\s*break\s*\}.*?\$guard\.Dispose\(\)'
Assert-Match 'harness marks an unconfirmed launched-agent stop as a cleanup failure' `
    $harness '(?s)\$remainingAgents = @\(\$agentProcessIds.*?\$agentTerminationForced = \$true\s+\$cleanupFailed = \$true'
Assert-Contains 'harness records a stop-helper failure as cleanup failure' `
    $harness '$cleanupFailed = $true'
Assert-Match 'harness keeps insertion credit independent of a quiet interval' `
    $harness '(?s)\$insertionTargetHeld = \[bool\]\(\$requested.*?\$null -eq \$waitError -and\s+\$hookHealthyAfterCompletion -eq \$true -and\s+\$postStopEditorIsolation\.Isolated'
Assert-Contains 'harness checks that the editor exposes only the test document' `
    $harness 'single-document editor before activation'
Assert-Contains 'harness refuses to activate dictation in a multi-document editor' `
    $harness 'Refusing to activate dictation in a multi-document editor'
Assert-Contains 'harness rechecks editor isolation immediately before Return' `
    $harness '$editorIsolation = Get-RealDictationEditorIsolation'
Assert-Contains 'harness rechecks the foreground after target inspections immediately before Return' `
    $harness 'if ($desktopIsolated -and $editorIsolated -and $guard.CheckNow()) {'
Assert-Contains 'harness rechecks the insertion target through provider completion' `
    $harness 'insertion target held through provider completion'
Assert-Contains 'harness withholds credit when the editor stops being single-document' `
    $harness 'did not remain a single-document insertion target through provider completion'
Assert-Contains 'harness records the activation-time default capture flag' `
    $harness '$audioFlags.DefaultCaptureIsVirtual = $routeReachableAtActivation'
Assert-Contains 'harness preserves the uninstaller when uninstallation is unconfirmed' `
    $harness '$uninstallConfirmed'
Assert-Contains 'harness removes only unregistered partial installations' `
    $harness '$partialInstallation'
Assert-Contains 'harness verifies registration before removing a partial installation' `
    $harness '$registrationVerified'
Assert-Contains 'harness preserves a directory whose registration state is unknown' `
    $harness 'registration state is unknown'
Assert-NotMatch 'harness does not treat a registration read error as confirmed absence' `
    $harness '(?s)catch \{\s*\$remainingRegistration = \$null'
Assert-Contains 'harness exits nonzero when the provider config cannot be restored' `
    $harness '-Failed:([bool]$fatal -or $configRestoreFailed -or $cleanupFailed)'

$uninstallKeys = @(Get-RealDictationUninstallRegistryPaths -AppId 'NanoDictate')
Assert-Equal 'uninstall registration probes three registry scopes' $uninstallKeys.Count 3
Assert-True 'uninstall registration probes the per-user key' `
    ($uninstallKeys -contains 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\NanoDictate_is1') `
    'the per-user uninstall key is missing'
Assert-True 'uninstall registration probes the machine-wide key' `
    ($uninstallKeys -contains 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\NanoDictate_is1') `
    'the machine-wide uninstall key is missing'
Assert-True 'uninstall registration probes the 32-bit machine-wide key' `
    ($uninstallKeys -contains 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\NanoDictate_is1') `
    'the 32-bit machine-wide uninstall key is missing'
$guidAppId = '{12345678-1234-1234-1234-123456789012}'
$guidKeys = @(Get-RealDictationUninstallRegistryPaths -AppId $guidAppId)
Assert-True 'a GUID AppId also receives the Inno Setup suffix' `
    ($guidKeys -contains "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\${guidAppId}_is1") `
    'the suffixed GUID uninstall key is missing'
if (-not (Test-RealDictationPlatform)) {
    Assert-True 'registered installation lookup is empty off Windows' `
        ($null -eq (Get-RealDictationRegisteredInstallation)) `
        'a non-Windows host must not probe the Windows registry'
}
$missingStartupKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run\NanoDictateTest-' + [guid]::NewGuid().ToString('N')
$missingStartupEntry = Get-RealDictationStartupEntry -KeyPath $missingStartupKey
Assert-True 'startup entry lookup treats a missing key as a confirmed absence' `
    (-not $missingStartupEntry.EntryExists -and -not $missingStartupEntry.Error) `
    'a missing startup key must not be reported as a read failure'

if (Test-RealDictationPlatform) {
    # Exercise the real helper against the real registry so a value read
    # failure cannot be mistaken for a confirmed absence.
    $startupTestKeyName = 'NanoDictateQualificationTest-' + [guid]::NewGuid().ToString('N')
    $startupTestKey = 'HKCU:\Software\' + $startupTestKeyName
    New-Item -Path $startupTestKey -Force | Out-Null
    try {
        $absentValueEntry = Get-RealDictationStartupEntry -KeyPath $startupTestKey -ValueName 'NanoDictate'
        Assert-True 'startup entry lookup treats a missing value as a confirmed absence' `
            ($absentValueEntry.KeyExists -and -not $absentValueEntry.EntryExists -and -not $absentValueEntry.Error) `
            'a missing startup value must not be reported as a read failure'

        $expectedStartupCommand = 'C:\scoop\apps\nanodictate\current\NanoDictate.App.exe'
        New-ItemProperty -Path $startupTestKey -Name 'NanoDictate' `
            -Value $expectedStartupCommand -PropertyType String -Force | Out-Null
        $existingValueEntry = Get-RealDictationStartupEntry -KeyPath $startupTestKey -ValueName 'NanoDictate'
        Assert-True 'startup entry lookup reports an existing value and its command' `
            ($existingValueEntry.EntryExists -and -not $existingValueEntry.Error -and
                $existingValueEntry.Command -eq $expectedStartupCommand) `
            'an existing startup value must be reported with its command'

        # Keep an open handle with ChangePermissions so the original ACL can be
        # restored after denying QueryValues. Set-Acl reopens the key, which
        # fails once the current user can no longer query it.
        $startupTestKeyHandle = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(
            'Software\' + $startupTestKeyName,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
            [System.Security.AccessControl.RegistryRights]::ReadPermissions -bor
                [System.Security.AccessControl.RegistryRights]::ChangePermissions)
        $startupTestAcl = $startupTestKeyHandle.GetAccessControl(
            [System.Security.AccessControl.AccessControlSections]::Access)
        $startupDenyRule = [System.Security.AccessControl.RegistryAccessRule]::new(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
            [System.Security.AccessControl.RegistryRights]::QueryValues,
            [System.Security.AccessControl.AccessControlType]::Deny)
        $deniedStartupTestAcl = $startupTestKeyHandle.GetAccessControl(
            [System.Security.AccessControl.AccessControlSections]::Access)
        $deniedStartupTestAcl.AddAccessRule($startupDenyRule)
        $startupTestKeyHandle.SetAccessControl($deniedStartupTestAcl)
        try {
            $unreadableValueEntry = Get-RealDictationStartupEntry -KeyPath $startupTestKey -ValueName 'NanoDictate'
            Assert-True 'startup entry lookup reports a registry read failure instead of an absence' `
                ([bool]$unreadableValueEntry.Error -and -not $unreadableValueEntry.EntryExists) `
                'a registry read failure must not be reported as a confirmed absence'
        } finally {
            $startupTestKeyHandle.SetAccessControl($startupTestAcl)
            $startupTestKeyHandle.Dispose()
        }
    } finally {
        Remove-Item -LiteralPath $startupTestKey -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (Test-RealDictationPlatform) {
    # Exercise the real guard and job interop on Windows instead of only the
    # stubs used by the harness scenarios. These checks record whether the
    # foreground lock is actually acquired with Notepad foreground, whether
    # the real low-level hook answers a probe, and whether a kill-on-close job
    # still terminates its child when the job-holding process is force-killed.
    $realInteropRoot = Join-Path $repoRoot ('.opencode-tmp/real-interop-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $realInteropRoot | Out-Null
    $pwshPath = (Get-Process -Id $PID).Path
    try {
        $jobChild = Start-Process -FilePath $pwshPath `
            -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 120') -PassThru
        $realJob = $null
        try {
            $realJob = New-RealDictationAgentJob
            $realJob.Assign([int]$jobChild.Id)
        } finally {
            if ($null -ne $realJob) {
                $realJob.Dispose()
                $realJob = $null
            }
        }
        $jobChildExited = $jobChild.WaitForExit(5000)
        Assert-True 'real kill-on-close job terminates an assigned process when its handle closes' `
            $jobChildExited "assigned process $($jobChild.Id) survived job-handle close"
        if (-not $jobChildExited) {
            Stop-Process -Id $jobChild.Id -Force -ErrorAction SilentlyContinue
            $null = $jobChild.WaitForExit(5000)
        }
        $jobChild.Dispose()

        $holderScript = Join-Path $realInteropRoot 'job-holder.ps1'
        $holderPidFile = Join-Path $realInteropRoot 'assigned.pid'
        $modulePath = Join-Path $repoRoot 'scripts/windows-real-dictation.psm1'
        Set-Content -LiteralPath $holderScript -Encoding utf8 -Value @'
param([string]$ModulePath, [string]$PidFile)
$ErrorActionPreference = 'Stop'
Import-Module $ModulePath -Force
$job = New-RealDictationAgentJob
$child = Start-Process -FilePath (Get-Process -Id $PID).Path `
    -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 120') -PassThru
$job.Assign([int]$child.Id)
Set-Content -LiteralPath $PidFile -Value $child.Id
try {
    Start-Sleep -Seconds 120
} finally {
    $job.Dispose()
}
'@
        $holder = Start-Process -FilePath $pwshPath `
            -ArgumentList @('-NoProfile', '-File', "`"$holderScript`"", '-ModulePath', "`"$modulePath`"", '-PidFile', "`"$holderPidFile`"") `
            -PassThru
        $holderDeadline = [DateTime]::UtcNow.AddSeconds(15)
        while (-not (Test-Path -LiteralPath $holderPidFile) -and [DateTime]::UtcNow -lt $holderDeadline) {
            Start-Sleep -Milliseconds 100
        }
        Assert-True 'real kill-on-close job holder records its assigned process' `
            (Test-Path -LiteralPath $holderPidFile -PathType Leaf) 'the holder did not record an assigned process'
        $assignedPid = 0
        if (Test-Path -LiteralPath $holderPidFile -PathType Leaf) {
            $assignedPid = [int](Get-Content -LiteralPath $holderPidFile -Raw).Trim()
        }
        $assignedAlive = $assignedPid -gt 0 -and
            $null -ne (Get-Process -Id $assignedPid -ErrorAction SilentlyContinue)
        Assert-True 'real kill-on-close job keeps its assigned process alive while the holder runs' `
            $assignedAlive "assigned process $assignedPid is not running"
        if (-not $holder.HasExited) {
            Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue
        }
        $null = $holder.WaitForExit(5000)
        $assignedGone = $false
        $assignedDeadline = [DateTime]::UtcNow.AddSeconds(10)
        while ([DateTime]::UtcNow -lt $assignedDeadline) {
            if ($assignedPid -le 0 -or
                $null -eq (Get-Process -Id $assignedPid -ErrorAction SilentlyContinue)) {
                $assignedGone = $true
                break
            }
            Start-Sleep -Milliseconds 100
        }
        Assert-True 'forced termination of the job holder kills the assigned process' `
            $assignedGone "assigned process $assignedPid survived forced holder termination"
        if (-not $assignedGone -and $assignedPid -gt 0) {
            Stop-Process -Id $assignedPid -Force -ErrorAction SilentlyContinue
        }
        $holder.Dispose()

        $sessionProbe = Get-RealDictationSessionProbe
        if (-not $sessionProbe.InputDesktopAvailable) {
            Write-Host 'skip - real foreground guard requires an interactive input desktop'
        } else {
            $preexistingNotepads = @(Get-Process notepad -ErrorAction SilentlyContinue |
                ForEach-Object { [int]$_.Id })
            $guardStem = 'nanodictate-real-guard-' + [guid]::NewGuid().ToString('N')
            $guardDocument = Join-Path $realInteropRoot ($guardStem + '.txt')
            Set-Content -LiteralPath $guardDocument -Value 'real foreground guard probe'
            $notepad = Start-Process -FilePath 'notepad.exe' `
                -ArgumentList ('"{0}"' -f $guardDocument) -PassThru
            $guardWindow = $null
            $guardDeadline = [DateTime]::UtcNow.AddSeconds(30)
            while ([DateTime]::UtcNow -lt $guardDeadline) {
                $guardWindow = Get-RealDictationWindowByTitlePattern `
                    -Pattern ([regex]::Escape($guardStem))
                if ($null -ne $guardWindow) { break }
                Start-Sleep -Milliseconds 200
            }
            Assert-True 'real foreground guard can open the test editor' `
                ($null -ne $guardWindow) 'Notepad did not expose the unique test document'
            if ($null -ne $guardWindow) {
                $guardFocused = Set-RealDictationForegroundWindow -Handle $guardWindow.Handle
                Assert-True 'real foreground guard test can focus Notepad' `
                    ([bool]$guardFocused) 'SetForegroundWindow did not focus the test editor'
                $realGuard = $null
                try {
                    $realGuard = New-RealDictationForegroundGuard -Handle $guardWindow.Handle `
                        -TitlePattern ([regex]::Escape($guardStem))
                    $realGuard.Start()
                    Assert-True 'real foreground guard acquires the foreground lock while Notepad is foreground' `
                        ([bool]$realGuard.ForegroundLocked) 'LockSetForegroundWindow(LSFW_LOCK) was not acquired'
                    Assert-True 'real foreground guard observes the focused test editor' `
                        ([bool]$realGuard.CheckNow()) 'the guard reported the test editor as not active'
                    Assert-True 'real low-level keyboard hook acknowledges the pre-insertion probe' `
                        ([bool]$realGuard.VerifyKeyboardHook(1000)) 'the real hook did not acknowledge the F24 probe'
                    # The pre-Return probe succeeded; model Windows silently
                    # removing the hook before the post-completion probe.
                    $realGuard.SimulateKeyboardHookLossForTest()
                    $hookLossDetected = $false
                    $hookLossDeadline = [DateTime]::UtcNow.AddSeconds(5)
                    while ([DateTime]::UtcNow -lt $hookLossDeadline) {
                        if (-not [bool]$realGuard.VerifyKeyboardHook(100)) {
                            $hookLossDetected = $true
                            break
                        }
                        Start-Sleep -Milliseconds 50
                    }
                    Assert-True 'real foreground guard detects a keyboard hook removed during provider completion' `
                        $hookLossDetected 'the guard still acknowledged a probe after its real hook was removed'
                    Assert-True 'real foreground guard keeps the foreground lock after keyboard hook loss' `
                        ([bool]$realGuard.ForegroundLocked) 'removing the real hook also released the foreground lock'
                    Assert-True 'real foreground guard still observes the test editor after keyboard hook loss' `
                        ([bool]$realGuard.CheckNow()) 'the guard lost the test editor when only its keyboard hook was removed'
                } finally {
                    if ($null -ne $realGuard) {
                        $realGuard.Dispose()
                    }
                }
                Assert-True 'real foreground guard releases the foreground lock when disposed' `
                    (-not [bool]$realGuard.ForegroundLocked) 'the guard still reports a held foreground lock'
                Assert-True 'real foreground guard detects that its keyboard hook was removed' `
                    (-not [bool]$realGuard.VerifyKeyboardHook(100)) 'a disposed guard still acknowledged a hook probe'
            }

            # Simulate the harness being forcibly terminated while its real
            # guard and kill-on-close job are active. The assigned child samples
            # a real focus and Return while the holder is alive and after it
            # disappears, recording each sampled action. The test passes when
            # the OS terminates that child, the samples show no action after
            # the holder exited, and the second target observes no input in the
            # sampled window. It does not establish whether guard removal or
            # child exit happened first.
            if ($null -ne $guardWindow) {
                $terminationFocused = Set-RealDictationForegroundWindow -Handle $guardWindow.Handle
                Assert-True 'forced termination test can focus the guarded editor' `
                    ([bool]$terminationFocused) 'SetForegroundWindow did not focus the test editor'
                $terminationRoot = Join-Path $realInteropRoot 'forced-termination'
                New-Item -ItemType Directory -Force -Path $terminationRoot | Out-Null
                $terminationChildScript = Join-Path $terminationRoot 'agent.ps1'
                $terminationHolderScript = Join-Path $terminationRoot 'holder.ps1'
                $terminationPidFile = Join-Path $terminationRoot 'assigned.pid'
                $terminationArmedFile = Join-Path $terminationRoot 'agent.armed'
                $terminationReadyFile = Join-Path $terminationRoot 'guard.ready'
                $terminationErrorFile = Join-Path $terminationRoot 'holder.error'
                $terminationMarker = Join-Path $terminationRoot 'agent-acted'
                $terminationAttemptFile = Join-Path $terminationRoot 'agent-attempts.log'
                $terminationTargetHandleFile = Join-Path $terminationRoot 'target.handle'
                Set-Content -LiteralPath $terminationChildScript -Encoding utf8 -Value @'
param(
    [int]$ParentPid,
    [string]$Marker,
    [string]$ArmedFile,
    [string]$AttemptFile,
    [string]$ModulePath,
    [string]$TargetHandleFile
)
Import-Module $ModulePath -Force
Initialize-RealDictationInterop
$parent = [System.Diagnostics.Process]::GetProcessById($ParentPid)
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
[System.IO.File]::WriteAllText($ArmedFile, 'armed')
# Keep sampling attempts while the holder may still be alive and after it
# disappears. The holder publishes the second target handle only after it owns
# the guard and foreground lock, so from then on every sampled attempt is
# directed at that target. The job must terminate this child before it can act,
# so no post-exit action should be observed; a blind delay here would hide a
# slow kill.
$targetHandle = [long]0
while ($true) {
    if ($targetHandle -eq 0 -and (Test-Path -LiteralPath $TargetHandleFile -PathType Leaf)) {
        $rawHandle = (Get-Content -LiteralPath $TargetHandleFile -Raw).Trim()
        if ($rawHandle -match '^\d+$') {
            $targetHandle = [long]$rawHandle
        }
    }
    $parentExited = $parent.HasExited
    $phase = if ($parentExited) { 'after-exit' } else { 'alive' }
    $injected = $false
    if ($targetHandle -gt 0) {
        [System.IO.File]::AppendAllText($AttemptFile, "$phase-attempt:$($stopwatch.ElapsedTicks)`n")
        try {
            # Try to take the published target, then inject a real Return even
            # when the foreground lock rejects the focus change: the key still
            # exercises the guard's input filter, and the target log records
            # whether anything actually reached the target.
            $null = Set-RealDictationForegroundWindow -Handle $targetHandle -TimeoutMilliseconds 100
            Send-RealDictationKey -Key 'return'
            $injected = $true
            [System.IO.File]::AppendAllText($AttemptFile, "$phase-input:$($stopwatch.ElapsedTicks)`n")
        } catch {
        }
    }
    [System.IO.File]::AppendAllText($AttemptFile, "$phase`:$($stopwatch.ElapsedTicks)`n")
    if ($parentExited) {
        $markerText = if ($injected) {
            'parent-exited-before-child-was-killed-after-input'
        } else {
            'parent-exited-before-child-was-killed'
        }
        [System.IO.File]::WriteAllText($Marker, $markerText)
    }
    Start-Sleep -Milliseconds 5
}
'@
                Set-Content -LiteralPath $terminationHolderScript -Encoding utf8 -Value @'
param(
    [string]$ModulePath,
    [string]$ChildScript,
    [string]$PidFile,
    [string]$ArmedFile,
    [string]$AttemptFile,
    [string]$ReadyFile,
    [string]$MarkerFile,
    [string]$ErrorFile,
    [long]$TargetHandle,
    [string]$TargetHandleFile,
    [string]$TitlePattern
)
$ErrorActionPreference = 'Stop'
$job = $null
$child = $null
$guard = $null
try {
    Import-Module $ModulePath -Force
    $job = New-RealDictationAgentJob
    # Run the child in the holder's console so starting it cannot create a
    # window that takes the foreground from the guarded editor.
    $child = Start-Process -FilePath (Get-Process -Id $PID).Path `
        -ArgumentList @('-NoProfile', '-File', "`"$ChildScript`"", '-ParentPid', [string]$PID,
            '-Marker', "`"$MarkerFile`"", '-ArmedFile', "`"$ArmedFile`"",
            '-AttemptFile', "`"$AttemptFile`"", '-ModulePath', "`"$ModulePath`"",
            '-TargetHandleFile', "`"$TargetHandleFile`"") `
        -NoNewWindow -PassThru
    $job.Assign([int]$child.Id)
    Set-Content -LiteralPath $PidFile -Value $child.Id
    # Ready means the assigned child is actually watching the holder, not just
    # that a process id was recorded before it could exit.
    $armedDeadline = [DateTime]::UtcNow.AddSeconds(10)
    while (-not (Test-Path -LiteralPath $ArmedFile -PathType Leaf) -and
        -not $child.HasExited -and [DateTime]::UtcNow -lt $armedDeadline) {
        Start-Sleep -Milliseconds 50
    }
    if (-not (Test-Path -LiteralPath $ArmedFile -PathType Leaf)) {
        throw "the assigned child did not arm (exited: $($child.HasExited))"
    }
    # Launching the child can change the foreground, so focus the test editor
    # again from the process that will own the guard.
    if (-not (Set-RealDictationForegroundWindow -Handle $TargetHandle)) {
        throw 'the holder could not focus the guarded editor'
    }
    $guard = New-RealDictationForegroundGuard -Handle $TargetHandle -TitlePattern $TitlePattern
    $guard.Start()
    if (-not [bool]$guard.ForegroundLocked) {
        throw 'the holder guard did not acquire the foreground lock'
    }
    if (-not [bool]$guard.CheckNow()) {
        throw 'the holder guard lost the test editor'
    }
    if (-not [bool]$guard.VerifyKeyboardHook(1000)) {
        throw 'the holder guard hook did not acknowledge a probe'
    }
    Set-Content -LiteralPath $ReadyFile -Value 'ready'
    Start-Sleep -Seconds 120
} catch {
    Set-Content -LiteralPath $ErrorFile -Value ($_ | Out-String) -ErrorAction SilentlyContinue
    throw
} finally {
    if ($null -ne $child -and -not $child.HasExited) {
        Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue
    }
    if ($null -ne $job) {
        $job.Dispose()
    }
    if ($null -ne $guard) {
        $guard.Dispose()
    }
}
'@
                $terminationTargetScript = Join-Path $terminationRoot 'target.ps1'
                $terminationTargetLog = Join-Path $terminationRoot 'target-input.log'
                $terminationTargetReady = Join-Path $terminationRoot 'target.ready'
                $terminationTargetTitle = 'nanodictate-real-target-' + [guid]::NewGuid().ToString('N')
                Set-Content -LiteralPath $terminationTargetScript -Encoding utf8 -Value @'
param(
    [string]$Title,
    [string]$LogFile,
    [string]$ReadyFile
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$script:targetLogFile = $LogFile
$script:targetReadyFile = $ReadyFile
$form = New-Object System.Windows.Forms.Form
$form.Text = $Title
$form.Width = 360
$form.Height = 220
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.Left = 40
$form.Top = 40
$form.KeyPreview = $true
$form.Add_KeyDown({
    param($sender, $eventArgs)
    [System.IO.File]::AppendAllText($script:targetLogFile, "key:$($eventArgs.KeyCode)`n")
})
$form.Add_Shown({
    [System.IO.File]::WriteAllText($script:targetReadyFile, 'ready')
})
[System.Windows.Forms.Application]::Run($form)
'@
                $terminationChildPid = 0
                $terminationHolder = $null
                $terminationTarget = $null
                $terminationTargetWindow = $null
                try {
                    # Start the holder before the second target. The guard's
                    # foreground lock is only granted while the holder may set
                    # the foreground window; in CI that permission was lost once
                    # another process owned the foreground, so starting the
                    # target first made LockSetForegroundWindow fail. The holder
                    # now locks with the guarded editor foreground, then the
                    # target handle is published to the assigned child.
                    $terminationHolder = Start-Process -FilePath $pwshPath `
                        -ArgumentList @('-NoProfile', '-File', "`"$terminationHolderScript`"",
                            '-ModulePath', "`"$modulePath`"", '-ChildScript', "`"$terminationChildScript`"",
                            '-PidFile', "`"$terminationPidFile`"", '-ArmedFile', "`"$terminationArmedFile`"",
                            '-AttemptFile', "`"$terminationAttemptFile`"",
                            '-ReadyFile', "`"$terminationReadyFile`"", '-ErrorFile', "`"$terminationErrorFile`"",
                            '-MarkerFile', "`"$terminationMarker`"", '-TargetHandle', [string]$guardWindow.Handle,
                            '-TargetHandleFile', "`"$terminationTargetHandleFile`"",
                            '-TitlePattern', [string]([regex]::Escape($guardStem))) -NoNewWindow -PassThru
                    $terminationDeadline = [DateTime]::UtcNow.AddSeconds(30)
                    while (-not (Test-Path -LiteralPath $terminationReadyFile -PathType Leaf) -and
                        -not $terminationHolder.HasExited -and
                        [DateTime]::UtcNow -lt $terminationDeadline) {
                        Start-Sleep -Milliseconds 100
                    }
                    $terminationReady = Test-Path -LiteralPath $terminationReadyFile -PathType Leaf
                    $terminationFailure = ''
                    if (-not $terminationReady -and
                        (Test-Path -LiteralPath $terminationErrorFile -PathType Leaf)) {
                        $terminationFailure = [string](Get-Content -LiteralPath $terminationErrorFile -Raw)
                        $terminationFailure = $terminationFailure.Trim()
                        if ($terminationFailure.Length -gt 1000) {
                            $terminationFailure = $terminationFailure.Substring(0, 1000)
                        }
                    }
                    Assert-True 'forced termination test starts a real foreground guard, a live assigned agent, and a job' `
                        $terminationReady `
                        $(if ($terminationFailure) {
                            "the holder did not confirm its real guard and job before the forced termination: $terminationFailure"
                        } else {
                            'the holder did not confirm its real guard and job before the forced termination'
                        })
                    if (Test-Path -LiteralPath $terminationPidFile -PathType Leaf) {
                        $terminationChildPid = [int](Get-Content -LiteralPath $terminationPidFile -Raw).Trim()
                    }
                    $terminationChildArmed = Test-Path -LiteralPath $terminationArmedFile -PathType Leaf
                    $terminationChildAlive = $terminationChildPid -gt 0 -and
                        $terminationChildArmed -and
                        $null -ne (Get-Process -Id $terminationChildPid -ErrorAction SilentlyContinue)
                    Assert-True 'forced termination test keeps a live assigned agent under the guard' `
                        $terminationChildAlive `
                        "assigned process $terminationChildPid is not running or did not arm ($terminationChildArmed)"
                    # Only exercise the forced termination when the readiness
                    # assertions above succeeded. Otherwise a later pass would
                    # not verify the guarded agent and job at all.
                    if ($terminationReady -and $terminationChildAlive) {
                        # Start the target only while the guard already holds the
                        # foreground lock. A minimized start keeps it from taking
                        # the editor's foreground before the child attempts input.
                        $terminationTarget = Start-Process -FilePath $pwshPath `
                            -ArgumentList @('-NoProfile', '-Sta',
                                '-File', "`"$terminationTargetScript`"",
                                '-Title', "`"$terminationTargetTitle`"",
                                '-LogFile', "`"$terminationTargetLog`"",
                                '-ReadyFile', "`"$terminationTargetReady`"") `
                            -WindowStyle Minimized -PassThru
                        $targetDeadline = [DateTime]::UtcNow.AddSeconds(15)
                        while (-not (Test-Path -LiteralPath $terminationTargetReady -PathType Leaf) -and
                            -not $terminationTarget.HasExited -and
                            [DateTime]::UtcNow -lt $targetDeadline) {
                            Start-Sleep -Milliseconds 100
                        }
                        $terminationTargetWindow = Get-RealDictationWindowByTitlePattern `
                            -Pattern ([regex]::Escape($terminationTargetTitle))
                        Assert-True 'forced termination test starts a test-owned second target' `
                            ($null -ne $terminationTargetWindow) `
                            'the second target window did not appear'
                        if ($null -ne $terminationTargetWindow) {
                            # Publish the handle so the assigned child attempts to
                            # focus and inject into the target while the holder is
                            # still alive, not only after it disappears.
                            Set-Content -LiteralPath $terminationTargetHandleFile `
                                -Value ([string]([long]$terminationTargetWindow.Handle))
                        }
                        # Require at least one injected key while the holder is
                        # alive so forced termination happens under pressure.
                        $attemptDeadline = [DateTime]::UtcNow.AddSeconds(10)
                        while ([DateTime]::UtcNow -lt $attemptDeadline) {
                            if (Test-Path -LiteralPath $terminationAttemptFile -PathType Leaf) {
                                $aliveAttempts = @(Get-Content -LiteralPath $terminationAttemptFile |
                                    Where-Object { $_ -like 'alive-input:*' })
                                if ($aliveAttempts.Count -gt 0) { break }
                            }
                            Start-Sleep -Milliseconds 50
                        }
                        if (-not $terminationHolder.HasExited) {
                            Stop-Process -Id $terminationHolder.Id -Force -ErrorAction SilentlyContinue
                        }
                        $null = $terminationHolder.WaitForExit(5000)
                        $terminationChildGone = $false
                        $terminationDeadline = [DateTime]::UtcNow.AddSeconds(10)
                        while ([DateTime]::UtcNow -lt $terminationDeadline) {
                            if ($null -eq (Get-Process -Id $terminationChildPid -ErrorAction SilentlyContinue)) {
                                $terminationChildGone = $true
                                break
                            }
                            Start-Sleep -Milliseconds 100
                        }
                        Assert-True 'forced termination of the harness kills the guarded agent' `
                            $terminationChildGone "assigned process $terminationChildPid survived the forced holder termination"
                        Start-Sleep -Milliseconds 500
                        $terminationAttempts = @(if (Test-Path -LiteralPath $terminationAttemptFile -PathType Leaf) {
                            Get-Content -LiteralPath $terminationAttemptFile
                        })
                        $terminationAliveAttempts = @($terminationAttempts |
                            Where-Object { $_ -like 'alive-input:*' })
                        $terminationAfterExitAttempts = @($terminationAttempts |
                            Where-Object { $_ -like 'after-exit:*' })
                        # These logs are samples, not a continuous observation:
                        # a nonempty alive-input record proves only that at
                        # least one attempt was sampled before termination, and
                        # an empty target log proves only that no input was
                        # observed. That the guard is gone after the holder
                        # exits is checked independently by the control Return
                        # below, while child exit is checked by the
                        # job-termination assertion above; neither establishes
                        # which event happened first.
                        Assert-True 'forced termination test sampled an input attempt before the holder was terminated' `
                            ($terminationAliveAttempts.Count -gt 0) `
                            'the assigned agent produced no sampled input attempt before the holder was terminated'
                        Assert-True 'forced termination test sampled no action after the holder exited' `
                            ($terminationAfterExitAttempts.Count -eq 0 -and
                                -not (Test-Path -LiteralPath $terminationMarker -PathType Leaf)) `
                            'the assigned agent recorded a sampled action after the guard holder was force-terminated'
                        $terminationTargetKeys = @(if (Test-Path -LiteralPath $terminationTargetLog -PathType Leaf) {
                            Get-Content -LiteralPath $terminationTargetLog
                        })
                        # Escape is the guard's cancellation key, not insertion
                        # content, so a passed-through Escape does not count as
                        # the guarded agent delivering input to the target.
                        $terminationTargetInsertions = @($terminationTargetKeys |
                            Where-Object { $_ -ne 'key:Escape' })
                        Assert-True 'forced termination test observed no input at the test-owned second target' `
                            ($terminationTargetInsertions.Count -eq 0) `
                            ("the second target logged input during the sampled window: $($terminationTargetInsertions -join ', ')")
                        # Prove the target observation is live and the guard hook is
                        # gone: after the holder exits, the test can focus the same
                        # target and inject Return.
                        $targetControlFocused = $false
                        if ($null -ne $terminationTargetWindow) {
                            $targetControlFocused = [bool](Set-RealDictationForegroundWindow `
                                -Handle $terminationTargetWindow.Handle -TimeoutMilliseconds 2000)
                        }
                        if ($targetControlFocused) {
                            Send-RealDictationKey -Key 'return'
                            Start-Sleep -Milliseconds 300
                        }
                        $terminationTargetControlKeys = @(if (Test-Path -LiteralPath $terminationTargetLog -PathType Leaf) {
                            Get-Content -LiteralPath $terminationTargetLog
                        })
                        $terminationTargetControlReturn = @($terminationTargetControlKeys |
                            Where-Object { $_ -eq 'key:Return' -or $_ -eq 'key:Enter' })
                        Assert-True 'forced termination test verifies the second target records input without a guard' `
                            ($targetControlFocused -and $terminationTargetControlReturn.Count -gt 0) `
                            'the second target did not record the control Return input'
                    }
                } finally {
                    if ($null -ne $terminationHolder) {
                        if (-not $terminationHolder.HasExited) {
                            Stop-Process -Id $terminationHolder.Id -Force -ErrorAction SilentlyContinue
                        }
                        $null = $terminationHolder.WaitForExit(5000)
                    }
                    if ($terminationChildPid -gt 0 -and
                        $null -ne (Get-Process -Id $terminationChildPid -ErrorAction SilentlyContinue)) {
                        Stop-Process -Id $terminationChildPid -Force -ErrorAction SilentlyContinue
                    }
                    if ($null -ne $terminationTarget) {
                        if (-not $terminationTarget.HasExited) {
                            Stop-Process -Id $terminationTarget.Id -Force -ErrorAction SilentlyContinue
                        }
                        $null = $terminationTarget.WaitForExit(5000)
                        $terminationTarget.Dispose()
                    }
                    if ($null -ne $terminationHolder) {
                        $terminationHolder.Dispose()
                    }
                }
            }
            $guardProcessIds = @()
            if ($null -ne $guardWindow) { $guardProcessIds += [int]$guardWindow.ProcessId }
            if ($null -ne $notepad) { $guardProcessIds += [int]$notepad.Id }
            foreach ($processId in ($guardProcessIds | Select-Object -Unique)) {
                if ($processId -gt 0 -and $preexistingNotepads -notcontains $processId) {
                    Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } finally {
        Remove-Item -LiteralPath $realInteropRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$configRestoreRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('nd-config-restore-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $configRestoreRoot | Out-Null
try {
    $restoreTarget = Join-Path $configRestoreRoot 'config.toml'
    $restoreBackup = Join-Path $configRestoreRoot 'config.backup.toml'
    Set-Content -LiteralPath $restoreTarget -Value 'test-copy'
    Set-Content -LiteralPath $restoreBackup -Value 'original'
    Restore-RealDictationProviderConfig -TargetPath $restoreTarget -BackupPath $restoreBackup -ExistedBefore $true
    Assert-Equal 'restores the preserved provider config' `
        (Get-Content -LiteralPath $restoreTarget -Raw).Trim() 'original'

    Set-Content -LiteralPath $restoreTarget -Value 'test-copy'
    Restore-RealDictationProviderConfig -TargetPath $restoreTarget -BackupPath '' -ExistedBefore $false
    Assert-True 'removes only the config created by the test' `
        (-not (Test-Path -LiteralPath $restoreTarget)) `
        'a test-created config must not remain after cleanup'

    Assert-Throws 'a missing config backup fails restoration' {
        Restore-RealDictationProviderConfig -TargetPath $restoreTarget `
            -BackupPath (Join-Path $configRestoreRoot 'missing.toml') -ExistedBefore $true
    } 'backup is missing'

    $snapshotRoot = Join-Path $configRestoreRoot 'snapshot'
    $snapshotTarget = Join-Path $snapshotRoot 'config.toml'
    $snapshotBackupDirectory = Join-Path $snapshotRoot 'backup'
    New-Item -ItemType Directory -Force -Path $snapshotRoot | Out-Null
    $missingSnapshot = Get-RealDictationProviderConfigState `
        -TargetPath $snapshotTarget -BackupDirectory $snapshotBackupDirectory
    Assert-True 'a missing config is recorded as absent before installation' `
        (-not $missingSnapshot.ExistedBefore) 'config must be recorded as absent'
    Assert-True 'a missing config has no backup' `
        ($null -eq $missingSnapshot.BackupPath) 'a missing config must not produce a backup'
    Set-Content -LiteralPath $snapshotTarget -Value 'installer-default'
    $missingCleanup = Complete-RealDictationProviderConfigCleanup `
        -TargetPath $snapshotTarget -BackupPath $missingSnapshot.BackupPath `
        -ExistedBefore $missingSnapshot.ExistedBefore
    Assert-True 'cleanup removes a config created after the pre-install snapshot' `
        (-not (Test-Path -LiteralPath $snapshotTarget)) `
        'a config created by the installer must be removed'

    Set-Content -LiteralPath $snapshotTarget -Value 'original'
    $existingSnapshot = Get-RealDictationProviderConfigState `
        -TargetPath $snapshotTarget -BackupDirectory $snapshotBackupDirectory
    Assert-True 'an existing config is recorded before installation' `
        $existingSnapshot.ExistedBefore 'config must be recorded as present'
    Assert-True 'an existing config is preserved before installation' `
        ($existingSnapshot.BackupPath -and
            (Test-Path -LiteralPath $existingSnapshot.BackupPath -PathType Leaf)) `
        'backup was not created'
    Set-Content -LiteralPath $snapshotTarget -Value 'installer-replacement'
    $existingCleanup = Complete-RealDictationProviderConfigCleanup `
        -TargetPath $snapshotTarget -BackupPath $existingSnapshot.BackupPath `
        -ExistedBefore $existingSnapshot.ExistedBefore
    Assert-True 'cleanup after a pre-install snapshot does not fail' `
        (-not $existingCleanup.RestoreFailed) $existingCleanup.ErrorMessage
    Assert-Equal 'cleanup restores the config captured before installation' `
        (Get-Content -LiteralPath $snapshotTarget -Raw).Trim() 'original'

    $evidenceRoot = Join-Path $configRestoreRoot 'evidence'
    $logRoot = Join-Path $configRestoreRoot 'logs'
    $nestedEvidence = Join-Path $evidenceRoot 'nested'
    New-Item -ItemType Directory -Force -Path $nestedEvidence, $logRoot | Out-Null
    $backupDirectory = Resolve-RealDictationConfigBackupDirectory `
        -ExcludedDirectory @($evidenceRoot, $logRoot) `
        -CandidateDirectory @($nestedEvidence)
    Assert-True 'config backup directory is outside the evidence directory' `
        (-not (Test-RealDictationPathInside -Path $backupDirectory -Directory $evidenceRoot)) `
        "resolved inside $evidenceRoot"
    Assert-True 'config backup directory is outside the log directory' `
        (-not (Test-RealDictationPathInside -Path $backupDirectory -Directory $logRoot)) `
        "resolved inside $logRoot"
    Assert-True 'config backup directory exists' `
        (Test-Path -LiteralPath $backupDirectory -PathType Container) `
        "missing $backupDirectory"
    Remove-Item -LiteralPath $backupDirectory -Recurse -Force -ErrorAction SilentlyContinue

    $scratchEvidence = Join-Path $configRestoreRoot 'scratch-evidence'
    $nestedScratchEvidence = Join-Path $scratchEvidence 'nested'
    New-Item -ItemType Directory -Force -Path $nestedScratchEvidence | Out-Null
    $scratchDirectory = Resolve-RealDictationScratchDirectory `
        -ExcludedDirectory @($scratchEvidence) `
        -CandidateDirectory @($nestedScratchEvidence)
    Assert-True 'scratch staging stays outside the uploaded evidence directory' `
        (-not (Test-RealDictationPathInside -Path $scratchDirectory -Directory $scratchEvidence)) `
        "resolved inside $scratchEvidence"
    Assert-True 'scratch staging creates a writable directory' `
        (Test-Path -LiteralPath $scratchDirectory -PathType Container) `
        "missing $scratchDirectory"
    Remove-Item -LiteralPath $scratchDirectory -Recurse -Force -ErrorAction SilentlyContinue

    $aliasReal = Join-Path $configRestoreRoot 'alias-real'
    $aliasLink = Join-Path $configRestoreRoot 'alias-link'
    $aliasNested = Join-Path $aliasReal 'nested'
    New-Item -ItemType Directory -Force -Path $aliasNested | Out-Null
    New-TestDirectoryLink -Path $aliasLink -Target $aliasReal
    Assert-True 'path containment resolves a directory alias' `
        (Test-RealDictationPathInside -Path (Join-Path $aliasLink 'nested') -Directory $aliasReal) `
        "alias $aliasLink must resolve under $aliasReal"
    Assert-True 'path containment resolves an aliased directory' `
        (Test-RealDictationPathInside -Path $aliasNested -Directory $aliasLink) `
        "alias $aliasLink must resolve under $aliasReal"

    $aliasEvidence = Join-Path $configRestoreRoot 'alias-evidence'
    New-TestDirectoryLink -Path $aliasEvidence -Target $aliasReal
    $aliasedBackupDirectory = Resolve-RealDictationConfigBackupDirectory `
        -ExcludedDirectory @($aliasEvidence) `
        -CandidateDirectory @($aliasReal)
    Assert-True 'config backup avoids a directory alias to the candidate' `
        (-not (Test-RealDictationPathInside -Path $aliasedBackupDirectory -Directory $aliasEvidence)) `
        "resolved inside $aliasEvidence"
    Assert-True 'config backup avoids the aliased candidate directory' `
        (-not (Test-RealDictationPathInside -Path $aliasedBackupDirectory -Directory $aliasReal)) `
        "resolved inside $aliasReal"
    Remove-Item -LiteralPath $aliasedBackupDirectory -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $aliasEvidence -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $aliasLink -Force -ErrorAction SilentlyContinue

    $partialTarget = Join-Path $configRestoreRoot 'partial-config.toml'
    $partialSource = Join-Path $configRestoreRoot 'operator-config.toml'
    $partialBackupDirectory = Join-Path $configRestoreRoot 'partial-backup'
    Set-Content -LiteralPath $partialTarget -Value 'original'
    Set-Content -LiteralPath $partialSource -Value 'replacement'
    $partialBackup = Backup-RealDictationProviderConfig `
        -TargetPath $partialTarget -BackupDirectory $partialBackupDirectory
    Assert-True 'preserves the existing config before replacement' `
        ($partialBackup -and (Test-Path -LiteralPath $partialBackup -PathType Leaf)) `
        'backup was not created'
    Assert-Throws 'a partial replacement failure is surfaced' {
        Set-RealDictationProviderConfig -TargetPath $partialTarget -SourcePath $partialSource `
            -CopyItem {
                param($From, $To)
                Set-Content -LiteralPath $To -Value 'partial'
                throw 'simulated partial replacement failure'
            }
    } 'simulated partial replacement failure'
    Assert-Equal 'a partial replacement writes partial content before failing' `
        (Get-Content -LiteralPath $partialTarget -Raw).Trim() 'partial'
    Assert-Equal 'a partial replacement leaves the original backup intact' `
        (Get-Content -LiteralPath $partialBackup -Raw).Trim() 'original'
    $partialCleanup = Complete-RealDictationProviderConfigCleanup `
        -TargetPath $partialTarget -BackupPath $partialBackup -ExistedBefore $true
    Assert-True 'a partial replacement failure does not fail cleanup' `
        (-not $partialCleanup.RestoreFailed) $partialCleanup.ErrorMessage
    Assert-Equal 'a partial replacement failure restores the original config immediately' `
        (Get-Content -LiteralPath $partialTarget -Raw).Trim() 'original'
    Assert-True 'a partial replacement failure removes the restored backup' `
        (-not (Test-Path -LiteralPath $partialBackup)) 'backup must not remain'
    Set-RealDictationProviderConfig -TargetPath $partialTarget -SourcePath $partialSource
    Assert-Equal 'applies the supplied provider config' `
        (Get-Content -LiteralPath $partialTarget -Raw).Trim() 'replacement'

    $blockedParent = Join-Path $configRestoreRoot 'not-a-directory'
    Set-Content -LiteralPath $blockedParent -Value 'blocks directory creation'
    $retainedTarget = Join-Path $blockedParent 'config.toml'
    $retainedBackupDirectory = Join-Path $configRestoreRoot 'retained-backup'
    New-Item -ItemType Directory -Force -Path $retainedBackupDirectory | Out-Null
    $retainedBackup = Join-Path $retainedBackupDirectory 'config.toml'
    Set-Content -LiteralPath $retainedBackup -Value 'original'
    $retained = Complete-RealDictationProviderConfigCleanup `
        -TargetPath $retainedTarget -BackupPath $retainedBackup -ExistedBefore $true
    Assert-True 'a failed restoration is reported' $retained.RestoreFailed 'restoration should fail'
    Assert-True 'a failed restoration retains the backup' $retained.BackupRetained 'backup must be retained'
    Assert-True 'the retained backup still exists' `
        (Test-Path -LiteralPath $retainedBackup -PathType Leaf) 'backup was deleted'

    $cleanTarget = Join-Path $configRestoreRoot 'clean-config.toml'
    $cleanBackupDirectory = Join-Path $configRestoreRoot 'clean-backup'
    New-Item -ItemType Directory -Force -Path $cleanBackupDirectory | Out-Null
    $cleanBackup = Join-Path $cleanBackupDirectory 'config.toml'
    Set-Content -LiteralPath $cleanTarget -Value 'test-copy'
    Set-Content -LiteralPath $cleanBackup -Value 'original'
    $cleanup = Complete-RealDictationProviderConfigCleanup `
        -TargetPath $cleanTarget -BackupPath $cleanBackup -ExistedBefore $true
    Assert-True 'successful cleanup reports no restore failure' `
        (-not $cleanup.RestoreFailed) 'unexpected restore failure'
    Assert-Equal 'successful cleanup restores the original config' `
        (Get-Content -LiteralPath $cleanTarget -Raw).Trim() 'original'
    Assert-True 'successful cleanup removes the backup' `
        (-not (Test-Path -LiteralPath $cleanBackup)) 'backup must not remain'

    # Run the real harness with stub modules so setup fails after creating or
    # replacing the user config. This exercises the harness finally block, not
    # just the cleanup helper, and proves a failed installation still restores
    # an existing config or removes one the installer created.
    $failureRoot = Join-Path $configRestoreRoot 'installer-failure'
    $harnessRoot = Join-Path $failureRoot 'repo'
    $harnessPackage = Join-Path $harnessRoot 'windows/package'
    $stubScripts = Join-Path $harnessRoot 'scripts'
    New-Item -ItemType Directory -Force -Path $harnessPackage, $stubScripts | Out-Null
    $harnessCopy = Join-Path $harnessPackage 'test-real-dictation.ps1'
    Copy-Item -LiteralPath (Join-Path $repoRoot 'windows/package/test-real-dictation.ps1') `
        -Destination $harnessCopy -Force
    $realModulePath = Join-Path $repoRoot 'scripts/windows-real-dictation.psm1'
    $moduleStub = @'
Import-Module '__REAL_MODULE__' -Force
$script:RealDictationTestHookProbeCount = 0
function Test-RealDictationPlatform { return $true }
function Get-RealDictationSessionProbe {
    return [pscustomobject]@{
        SessionId = 1
        DesktopName = 'Default'
        InputDesktopAvailable = $env:ND_TEST_INPUT_DESKTOP_UNAVAILABLE -ne '1'
        UserInteractive = $true
    }
}
function Get-RealDictationAudioEndpoint {
    param([string]$DefaultFlow = 'capture')
    if ($env:ND_TEST_AUDIO_PROBE_MODE -eq 'throw') {
        throw 'simulated MMDevice enumeration failure'
    }
    if ($env:ND_TEST_AUDIO_ROUTE -eq 'virtual') {
        $capture = [pscustomobject]@{
            Id = 'virtual-cable-capture'; Name = 'Virtual Cable (capture)'
            Flow = 'capture'; State = 'active'; FormatTag = 1
            Channels = 1; SampleRate = 16000; BitsPerSample = 16
        }
        $render = [pscustomobject]@{
            Id = 'virtual-cable-render'; Name = 'Virtual Cable (render)'
            Flow = 'render'; State = 'active'; FormatTag = 1
            Channels = 1; SampleRate = 16000; BitsPerSample = 16
        }
        return [pscustomobject]@{
            Endpoints = @($capture, $render)
            DefaultCapture = $capture
        }
    }
    return [pscustomobject]@{ Endpoints = @(); DefaultCapture = $null }
}
$script:RealDictationTestActivation = $false
$script:RealDictationTestHudWasActivated = $false
$script:RealDictationTestEditorTitle = 'nanodictate-real-dictation-test.txt'
$script:RealDictationTestEditorPath = ''
$script:RealDictationTestAgentId = 8675309
function Start-Process {
    param([string]$FilePath, $ArgumentList, [switch]$PassThru)
    $candidate = (@($ArgumentList) -join ' ').Trim().Trim('"')
    if ($candidate) {
        $script:RealDictationTestEditorTitle = [System.IO.Path]::GetFileName($candidate)
        $script:RealDictationTestEditorPath = $candidate
    }
    return [pscustomobject]@{ Id = 4242 }
}
function Get-RealDictationProcessWindow {
    param([int]$ProcessId)
    $agentId = if ($env:ND_TEST_AGENT_PID) {
        [int]$env:ND_TEST_AGENT_PID
    } else {
        $script:RealDictationTestAgentId
    }
    if ($ProcessId -eq 4242) {
        return [pscustomobject]@{
            Handle = 111; ProcessId = 4242; Visible = $true
            Title = "$script:RealDictationTestEditorTitle - Notepad"
            Width = 800; Height = 600
        }
    }
    if ($ProcessId -eq $agentId -and $env:ND_TEST_HUD_WAIT_THROW -and
        $script:RealDictationTestHudWasActivated -and -not $script:RealDictationTestActivation) {
        throw 'simulated HUD observation failure'
    }
    if ($ProcessId -eq $agentId -and $script:RealDictationTestActivation) {
        return [pscustomobject]@{
            Handle = 222; ProcessId = $agentId; Visible = $true
            Title = 'NanoDictate'; Width = 220; Height = 178
        }
    }
    return @()
}
function Get-RealDictationWindowByTitlePattern {
    param([string]$Pattern)
    if ($script:RealDictationTestEditorTitle -match $Pattern) {
        return [pscustomobject]@{
            Handle = 111; ProcessId = 4242; Visible = $true
            Title = "$script:RealDictationTestEditorTitle - Notepad"
            Width = 800; Height = 600
        }
    }
    return $null
}
function Get-RealDictationForegroundWindow {
    return [pscustomobject]@{
        Handle = 111; ProcessId = 4242
        Title = "$script:RealDictationTestEditorTitle - Notepad"
    }
}
function Get-RealDictationDesktopWindow {
    $windows = @(
        [pscustomobject]@{
            Handle = 111; ProcessId = 4242; Visible = $true
            Title = "$script:RealDictationTestEditorTitle - Notepad"
            ClassName = 'Notepad'; Width = 800; Height = 600
        },
        [pscustomobject]@{
            Handle = 333; ProcessId = $PID; Visible = $true
            Title = 'harness'; ClassName = 'ConsoleWindowClass'
            Width = 800; Height = 600
        }
    )
    if ($env:ND_TEST_EXTRA_DESKTOP_WINDOW) {
        $windows += [pscustomobject]@{
            Handle = 444; ProcessId = 5555; Visible = $true
            Title = 'another editor'; ClassName = 'Notepad'
            Width = 800; Height = 600
        }
    }
    return $windows
}
function Get-RealDictationEditorTabInfo {
    param([long]$Handle)
    if ($env:ND_TEST_EDITOR_TABS -eq 'shared') {
        return [pscustomobject]@{
            Success = $true; TabContainerCount = 1; TabItemCount = 2
            TabNames = @($script:RealDictationTestEditorTitle, 'unrelated.txt')
            Error = $null
        }
    }
    return [pscustomobject]@{
        Success = $true; TabContainerCount = 1; TabItemCount = 1
        TabNames = @($script:RealDictationTestEditorTitle)
        Error = $null
    }
}
function New-RealDictationForegroundGuard {
    param([long]$Handle, [string]$TitlePattern)
    if ($env:ND_TEST_GUARD_EVENTS) {
        Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value 'guard-create'
    }
    $script:RealDictationTestGuardCheckCount = 0
    $guard = [pscustomobject]@{
        ForegroundLost = $false
        CancelSent = $false
        ForegroundLocked = -not [bool]$env:ND_TEST_GUARD_LOCK_FAILURE
    }
    $guard | Add-Member -MemberType ScriptProperty -Name LastInjectedInputMilliseconds -Value {
        if ($env:ND_TEST_GUARD_INSERTION_ACTIVE) {
            return [Environment]::TickCount64
        }
        return 0
    }
    $guard | Add-Member -MemberType ScriptMethod -Name Start -Value { }
    $guard | Add-Member -MemberType ScriptMethod -Name CheckNow -Value {
        $script:RealDictationTestGuardCheckCount++
        if ($env:ND_TEST_GUARD_INACTIVE_BEFORE_RETURN -and
            $script:RealDictationTestGuardCheckCount -eq 2) {
            return $false
        }
        return $true
    }
    $guard | Add-Member -MemberType ScriptMethod -Name VerifyKeyboardHook -Value {
        param([int]$TimeoutMilliseconds)
        $script:RealDictationTestHookProbeCount++
        if ($env:ND_TEST_GUARD_HOOK_FAILURE -eq 'before' -and
            $script:RealDictationTestHookProbeCount -eq 1) {
            return $false
        }
        if ($env:ND_TEST_GUARD_HOOK_FAILURE -eq 'after' -and
            $script:RealDictationTestHookProbeCount -eq 2) {
            return $false
        }
        return $true
    }
    $guard | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        if ($env:ND_TEST_GUARD_EVENTS) {
            $agentAlive = $false
            if ($env:ND_TEST_AGENT_PID) {
                $agentAlive = $null -ne (Get-Process -Id ([int]$env:ND_TEST_AGENT_PID) `
                    -ErrorAction SilentlyContinue)
            }
            $eventName = if ($agentAlive) { 'dispose-agent-alive' } else { 'dispose' }
            Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value $eventName
        }
        if ($env:ND_TEST_GUARD_UNLOCK_FAILURE) {
            throw 'simulated foreground lock release failure'
        }
    }
    $script:RealDictationTestGuard = $guard
    return $guard
}
function New-RealDictationAgentJob {
    if ($env:ND_TEST_GUARD_EVENTS) {
        Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value 'job-create'
    }
    $job = [pscustomobject]@{}
    $job | Add-Member -MemberType ScriptMethod -Name Assign -Value {
        param([int]$ProcessId)
        if ($env:ND_TEST_GUARD_EVENTS) {
            Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value "job-assign:$ProcessId"
        }
    }
    $job | Add-Member -MemberType ScriptMethod -Name Terminate -Value {
        if ($env:ND_TEST_GUARD_EVENTS) {
            Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value 'job-terminate'
        }
    }
    $job | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        if ($env:ND_TEST_GUARD_EVENTS) {
            Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value 'job-dispose'
        }
    }
    return $job
}
function New-RealDictationPhraseWav {
    param([string]$Text, [string]$Path)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    Set-Content -LiteralPath $Path -Value 'simulated Pcm WAV' -Encoding ascii
    return [pscustomobject]@{ Voice = 'stub'; Format = '16 kHz 16-bit mono PCM' }
}
function Invoke-RealDictationWavPlayback {
    param([string]$DeviceId, [string]$Path)
    return 4.0
}
function Get-RealDictationEditorText {
    param([long]$Handle, [switch]$UseClipboardFallback)
    if ($env:ND_TEST_GUARD_RESUME_AFTER_QUIET -and $env:ND_TEST_GUARD_EVENTS) {
        # Simulate a provider insertion that starts only after the HUD hid and
        # after an initially quiet input stream (including before its first
        # injected event). The guard must still be active at this point.
        Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value 'insertion-resumed-after-quiet'
    }
    $content = if ($script:RealDictationTestEditorPath -and
        (Test-Path -LiteralPath $script:RealDictationTestEditorPath -PathType Leaf)) {
        Get-Content -LiteralPath $script:RealDictationTestEditorPath -Raw
    } else {
        ''
    }
    $phrase = if ($env:ND_TEST_EDITOR_PHRASE) { $env:ND_TEST_EDITOR_PHRASE } else { 'two words' }
    return [pscustomobject]@{
        Text = $content.TrimEnd() + "`r`n" + $phrase
        Method = 'stub'
        Read = $true
    }
}
function Set-RealDictationForegroundWindow {
    param([long]$Handle)
    return $true
}
function Send-RealDictationDoubleAlt {
    param([int]$GapMilliseconds = 90)
    $script:RealDictationTestActivation = $true
    $script:RealDictationTestHudWasActivated = $true
}
function Send-RealDictationKey {
    param([string]$Key)
    if ($env:ND_TEST_GUARD_EVENTS -and $Key -in @('return', 'escape')) {
        Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value $Key
    }
    if ($env:ND_TEST_GUARD_LOST_AT_COMPLETION -and $script:RealDictationTestGuard -and
        $Key -eq 'return') {
        $script:RealDictationTestGuard.ForegroundLost = $true
        $script:RealDictationTestGuard.CancelSent = $true
    }
    if ($env:ND_TEST_HUD_IGNORE_RETURN -and $Key -eq 'return') {
        return
    }
    if ($Key -in @('return', 'escape')) {
        $script:RealDictationTestActivation = $false
    }
}
function Save-RealDictationScreenshot {
    param([string]$Kind, [long]$Handle, [string]$Path)
    return [pscustomobject]@{
        Saved = $false; Path = $Path; Method = 'stub'
        Width = 0; Height = 0; NonBlankPixels = 0; WindowEvidence = $false
    }
}
function Resolve-VirtualAudioRoute {
    param($Endpoints, $DefaultCaptureEndpoint)
    if ($env:ND_TEST_AUDIO_ROUTE -eq 'virtual') {
        $capture = [pscustomobject]@{
            Id = 'virtual-cable-capture'; Name = 'Virtual Cable (capture)'
            Flow = 'capture'; State = 'active'
        }
        $render = [pscustomobject]@{
            Id = 'virtual-cable-render'; Name = 'Virtual Cable (render)'
            Flow = 'render'; State = 'active'
        }
        return [pscustomobject]@{
            VirtualCapture = $capture
            DefaultCapture = $capture
            DefaultCaptureIsVirtual = $true
            CaptureEndpointReachable = $true
            PairedRender = $render
            Reason = 'simulated virtual capture route'
            PairedRenderReason = 'simulated paired render endpoint'
        }
    }
    return [pscustomobject]@{
        VirtualCapture = $null
        DefaultCaptureIsVirtual = $false
        PairedRender = $null
        Reason = 'simulated missing virtual capture endpoint'
        PairedRenderReason = 'simulated missing paired render endpoint'
    }
}
function Get-RealDictationStartupEntry {
    param(
        [string]$KeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
        [string]$ValueName = 'NanoDictate'
    )
    $entry = [pscustomobject]@{
        KeyPath = $KeyPath
        ValueName = $ValueName
        KeyExists = $true
        EntryExists = $false
        Command = ''
        Error = $null
    }
    switch ($env:ND_TEST_STARTUP_ENTRY_MODE) {
        'existing' {
            $entry.EntryExists = $true
            $entry.Command = 'C:\scoop\apps\nanodictate\current\NanoDictate.App.exe'
        }
        'error' {
            $entry.Error = 'simulated registry read failure'
        }
    }
    return $entry
}
function Get-RealDictationRegisteredInstallation {
    param([string]$AppId = 'NanoDictate')
    if ($env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER -and
        (Test-Path -LiteralPath $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER)) {
        throw 'simulated uninstall registration read failure'
    }
    if ($env:ND_TEST_REGISTERED_INSTALL_LOCATION) {
        return [pscustomobject]@{
            KeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\NanoDictate_is1'
            InstallLocation = $env:ND_TEST_REGISTERED_INSTALL_LOCATION
        }
    }
    return $null
}
Export-ModuleMember -Function *
'@
    $moduleStub = $moduleStub.Replace('__REAL_MODULE__', $realModulePath.Replace("'", "''"))
    Set-Content -LiteralPath (Join-Path $stubScripts 'windows-real-dictation.psm1') `
        -Value $moduleStub -Encoding utf8
    $runnerStub = @'
function Invoke-BoundedInstallerProcess {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$Phase,
        [int]$TimeoutSeconds,
        [string]$LogDirectory,
        [string]$InnoLogFileName
    )
    if ($env:ND_TEST_INSTALLER_SUCCESS) {
        $installDirectory = Join-Path $env:LOCALAPPDATA 'Programs\NanoDictate'
        New-Item -ItemType Directory -Force -Path $installDirectory | Out-Null
        foreach ($name in @(
                'NanoDictate.App.exe', 'NanoDictate.App.dll', 'NanoDictate.App.runtimeconfig.json',
                'nanodictate_core.dll', 'config.example.toml', 'coreclr.dll', 'hostfxr.dll')) {
            Set-Content -LiteralPath (Join-Path $installDirectory $name) -Value 'simulated payload' -Encoding utf8
        }
        $target = $env:ND_TEST_INSTALLER_CONFIG
        if ($target) {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
            Set-Content -LiteralPath $target -Value 'active_provider = "test"' -Encoding utf8
        }
        return [pscustomobject]@{ ExitCode = 0 }
    }
    if ($env:ND_TEST_INSTALLER_MARKER) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $env:ND_TEST_INSTALLER_MARKER) | Out-Null
        Set-Content -LiteralPath $env:ND_TEST_INSTALLER_MARKER -Value 'invoked' -Encoding utf8
    }
    if ($env:ND_TEST_INSTALLER_PARTIAL) {
        $partialDirectory = Join-Path $env:LOCALAPPDATA 'Programs\NanoDictate'
        New-Item -ItemType Directory -Force -Path $partialDirectory -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath (Join-Path $partialDirectory 'partial-install.tmp') -Value 'partial' -Encoding utf8 -ErrorAction Stop
        if ($env:ND_TEST_INSTALLER_PARTIAL_MARKER) {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $env:ND_TEST_INSTALLER_PARTIAL_MARKER) | Out-Null
            Set-Content -LiteralPath $env:ND_TEST_INSTALLER_PARTIAL_MARKER -Value 'payload-created' -Encoding utf8
        }
    }
    $target = $env:ND_TEST_INSTALLER_CONFIG
    if ($target) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
        Set-Content -LiteralPath $target -Value 'installer-created' -Encoding utf8
    }
    throw 'simulated installer failure after creating the user config'
}
function Stop-NanoDictateProcessesUnderPath {
    param([string]$InstallDirectory, [int]$TimeoutSeconds = 15)
    if ($env:ND_TEST_GUARD_EVENTS) {
        Add-Content -LiteralPath $env:ND_TEST_GUARD_EVENTS -Value 'agent-stop'
    }
    if ($env:ND_TEST_AGENT_STOP_FAILS -and
        (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'Programs\NanoDictate\NanoDictate.App.exe'))) {
        throw 'simulated agent stop failure'
    }
    return 0
}
function Start-NanoDictateBackgroundIfNeeded {
    param([string]$InstallDirectory, [int]$TimeoutSeconds = 30)
    if ($env:ND_TEST_AGENT_PID) {
        # A separate process can outlive a failed graceful stop, so the harness
        # must exercise the job/hard-termination path rather than its own PID.
        return @([pscustomobject]@{ Id = [int]$env:ND_TEST_AGENT_PID })
    }
    return @([pscustomobject]@{ Id = 8675309 })
}
Export-ModuleMember -Function 'Invoke-BoundedInstallerProcess', 'Stop-NanoDictateProcessesUnderPath', 'Start-NanoDictateBackgroundIfNeeded'
'@
    Set-Content -LiteralPath (Join-Path $stubScripts 'windows-installer-runner.psm1') `
        -Value $runnerStub -Encoding utf8
    $fakeInstaller = Join-Path $failureRoot 'setup.exe'
    Set-Content -LiteralPath $fakeInstaller -Value 'simulated installer payload' -Encoding utf8
    $operatorConfig = Join-Path $failureRoot 'operator-config.toml'
    Set-Content -LiteralPath $operatorConfig -Value 'operator-config' -Encoding utf8
    $pwshPath = (Get-Process -Id $PID).Path
    $savedEnvironment = @{
        APPDATA = $env:APPDATA
        LOCALAPPDATA = $env:LOCALAPPDATA
        RUNNER_TEMP = $env:RUNNER_TEMP
        TMPDIR = $env:TMPDIR
        TMP = $env:TMP
        TEMP = $env:TEMP
        GITHUB_STEP_SUMMARY = $env:GITHUB_STEP_SUMMARY
        GITHUB_OUTPUT = $env:GITHUB_OUTPUT
        ND_TEST_INSTALLER_CONFIG = $env:ND_TEST_INSTALLER_CONFIG
        ND_TEST_INSTALLER_MARKER = $env:ND_TEST_INSTALLER_MARKER
        ND_TEST_INSTALLER_PARTIAL = $env:ND_TEST_INSTALLER_PARTIAL
        ND_TEST_INSTALLER_PARTIAL_MARKER = $env:ND_TEST_INSTALLER_PARTIAL_MARKER
        ND_TEST_INSTALLER_SUCCESS = $env:ND_TEST_INSTALLER_SUCCESS
        ND_TEST_AUDIO_PROBE_MODE = $env:ND_TEST_AUDIO_PROBE_MODE
        ND_TEST_REGISTERED_INSTALL_LOCATION = $env:ND_TEST_REGISTERED_INSTALL_LOCATION
        ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER
        ND_TEST_EXTRA_DESKTOP_WINDOW = $env:ND_TEST_EXTRA_DESKTOP_WINDOW
        ND_TEST_EDITOR_TABS = $env:ND_TEST_EDITOR_TABS
        ND_TEST_STARTUP_ENTRY_MODE = $env:ND_TEST_STARTUP_ENTRY_MODE
        ND_TEST_AUDIO_ROUTE = $env:ND_TEST_AUDIO_ROUTE
        ND_TEST_GUARD_LOST_AT_COMPLETION = $env:ND_TEST_GUARD_LOST_AT_COMPLETION
        ND_TEST_GUARD_INACTIVE_BEFORE_RETURN = $env:ND_TEST_GUARD_INACTIVE_BEFORE_RETURN
        ND_TEST_GUARD_HOOK_FAILURE = $env:ND_TEST_GUARD_HOOK_FAILURE
        ND_TEST_GUARD_LOCK_FAILURE = $env:ND_TEST_GUARD_LOCK_FAILURE
        ND_TEST_GUARD_UNLOCK_FAILURE = $env:ND_TEST_GUARD_UNLOCK_FAILURE
        ND_TEST_EDITOR_PHRASE = $env:ND_TEST_EDITOR_PHRASE
        ND_TEST_HUD_IGNORE_RETURN = $env:ND_TEST_HUD_IGNORE_RETURN
        ND_TEST_GUARD_EVENTS = $env:ND_TEST_GUARD_EVENTS
        ND_TEST_HUD_WAIT_THROW = $env:ND_TEST_HUD_WAIT_THROW
        ND_TEST_GUARD_INSERTION_ACTIVE = $env:ND_TEST_GUARD_INSERTION_ACTIVE
        ND_TEST_GUARD_RESUME_AFTER_QUIET = $env:ND_TEST_GUARD_RESUME_AFTER_QUIET
        ND_TEST_AGENT_PID = $env:ND_TEST_AGENT_PID
        ND_TEST_AGENT_STOP_FAILS = $env:ND_TEST_AGENT_STOP_FAILS
        ND_TEST_INPUT_DESKTOP_UNAVAILABLE = $env:ND_TEST_INPUT_DESKTOP_UNAVAILABLE
    }
    try {
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
        $env:ND_TEST_EDITOR_TABS = ''
        $env:ND_TEST_AUDIO_ROUTE = ''
        $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
        $env:ND_TEST_GUARD_INACTIVE_BEFORE_RETURN = ''
        $env:ND_TEST_GUARD_HOOK_FAILURE = ''
        $env:ND_TEST_GUARD_LOCK_FAILURE = ''
        $env:ND_TEST_GUARD_UNLOCK_FAILURE = ''
        $env:ND_TEST_EDITOR_PHRASE = ''
        $env:ND_TEST_HUD_IGNORE_RETURN = ''
        $env:ND_TEST_GUARD_EVENTS = ''
        $env:ND_TEST_HUD_WAIT_THROW = ''
        $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
        $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = ''
        $env:ND_TEST_AGENT_PID = ''
        $env:ND_TEST_AGENT_STOP_FAILS = ''
        $env:ND_TEST_INPUT_DESKTOP_UNAVAILABLE = ''
        $env:ND_TEST_INSTALLER_SUCCESS = ''

        # A probe-only run never uses PhraseText, so a short phrase must not
        # block its session/audio evidence. A full run must still reject it.
        $phraseProbeRoot = Join-Path $failureRoot ('phrase-probe-' + [guid]::NewGuid().ToString('N'))
        $phraseProbeEvidence = Join-Path $phraseProbeRoot 'evidence'
        $phraseProbeLogs = Join-Path $phraseProbeRoot 'logs'
        $phraseProbeTemp = Join-Path $phraseProbeRoot 'temp'
        New-Item -ItemType Directory -Force -Path `
            $phraseProbeEvidence, $phraseProbeLogs, $phraseProbeTemp | Out-Null
        $env:APPDATA = Join-Path $phraseProbeRoot 'appdata'
        $env:LOCALAPPDATA = Join-Path $phraseProbeRoot 'localappdata'
        $env:RUNNER_TEMP = $phraseProbeTemp
        $env:TMPDIR = $phraseProbeTemp
        $env:TMP = $phraseProbeTemp
        $env:TEMP = $phraseProbeTemp
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_AUDIO_ROUTE = ''
        $phraseProbeMarker = Join-Path $phraseProbeRoot 'installer-invoked.txt'
        $env:ND_TEST_INSTALLER_MARKER = $phraseProbeMarker
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller -ProbeOnly `
            -PhraseText 'hello' -EvidenceDirectory $phraseProbeEvidence `
            -LogDirectory $phraseProbeLogs *> (Join-Path $phraseProbeRoot 'probe.log')
        $probeOnlyExitCode = $LASTEXITCODE
        Assert-Equal 'probe-only run accepts a phrase a full run would reject' `
            $probeOnlyExitCode 0
        Assert-True 'probe-only run does not invoke setup' `
            (-not (Test-Path -LiteralPath $phraseProbeMarker)) `
            'the installer ran during a probe-only dispatch'
        $phraseProbeEvidencePath = Join-Path $phraseProbeEvidence 'evidence.json'
        if (Test-Path -LiteralPath $phraseProbeEvidencePath -PathType Leaf) {
            $phraseProbeEvidenceJson = Get-Content -LiteralPath $phraseProbeEvidencePath -Raw | ConvertFrom-Json
            Assert-Equal 'probe-only run reports its separate status' `
                $phraseProbeEvidenceJson.status 'NOT VERIFIED / PROBE ONLY'
        } else {
            Fail 'probe-only run writes evidence' 'evidence.json is missing'
        }
        $phraseFullMarker = Join-Path $phraseProbeRoot 'installer-full-invoked.txt'
        $env:ND_TEST_INSTALLER_MARKER = $phraseFullMarker
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'hello' -EvidenceDirectory $phraseProbeEvidence `
            -LogDirectory $phraseProbeLogs *> (Join-Path $phraseProbeRoot 'full.log')
        $fullInvalidPhraseExitCode = $LASTEXITCODE
        Assert-Equal 'full run still rejects a one-word phrase' `
            $fullInvalidPhraseExitCode 1
        Assert-True 'full run does not invoke setup for an invalid phrase' `
            (-not (Test-Path -LiteralPath $phraseFullMarker)) `
            'the installer ran despite an invalid full-run phrase'
        if (Test-Path -LiteralPath $phraseProbeEvidencePath -PathType Leaf) {
            $fullInvalidPhraseEvidence = Get-Content -LiteralPath $phraseProbeEvidencePath -Raw | ConvertFrom-Json
            Assert-True 'full invalid phrase records the token guard' `
                (@($fullInvalidPhraseEvidence.limitations |
                    Where-Object { $_ -match 'at least two words' }).Count -eq 1) `
                'the evidence does not record the rejected phrase'
        }

        # A full run without an interactive input desktop must record the
        # limitation and stop before downloading or installing the product.
        # The parent summary/output sentinels prove the stubbed child cannot
        # append its simulated verdict to the Actions job files.
        $blockedRoot = Join-Path $failureRoot ('input-desktop-' + [guid]::NewGuid().ToString('N'))
        $blockedEvidence = Join-Path $blockedRoot 'evidence'
        $blockedLogs = Join-Path $blockedRoot 'logs'
        $blockedTemp = Join-Path $blockedRoot 'temp'
        New-Item -ItemType Directory -Force -Path `
            $blockedEvidence, $blockedLogs, $blockedTemp | Out-Null
        $env:APPDATA = Join-Path $blockedRoot 'appdata'
        $env:LOCALAPPDATA = Join-Path $blockedRoot 'localappdata'
        $env:RUNNER_TEMP = $blockedTemp
        $env:TMPDIR = $blockedTemp
        $env:TMP = $blockedTemp
        $env:TEMP = $blockedTemp
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_AUDIO_ROUTE = ''
        $env:ND_TEST_INPUT_DESKTOP_UNAVAILABLE = '1'
        $blockedMarker = Join-Path $blockedRoot 'installer-invoked.txt'
        $env:ND_TEST_INSTALLER_MARKER = $blockedMarker
        $parentSummary = Join-Path $blockedRoot 'parent-summary.md'
        $parentOutput = Join-Path $blockedRoot 'parent-output.txt'
        Set-Content -LiteralPath $parentSummary -Value 'parent summary' -Encoding utf8
        Set-Content -LiteralPath $parentOutput -Value 'parent output' -Encoding utf8
        $env:GITHUB_STEP_SUMMARY = $parentSummary
        $env:GITHUB_OUTPUT = $parentOutput
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $blockedEvidence `
            -LogDirectory $blockedLogs *> (Join-Path $blockedRoot 'harness.log')
        $blockedExitCode = $LASTEXITCODE
        $env:ND_TEST_INPUT_DESKTOP_UNAVAILABLE = ''
        Assert-Equal 'no input desktop: full run exits through the non-full path' `
            $blockedExitCode 2
        Assert-True 'no input desktop: setup is never invoked' `
            (-not (Test-Path -LiteralPath $blockedMarker)) `
            'the installer ran despite the missing input desktop'
        Assert-Equal 'no input desktop: parent job summary is unchanged' `
            (Get-Content -LiteralPath $parentSummary -Raw).Trim() 'parent summary'
        Assert-Equal 'no input desktop: parent job output is unchanged' `
            (Get-Content -LiteralPath $parentOutput -Raw).Trim() 'parent output'
        $blockedEvidencePath = Join-Path $blockedEvidence 'evidence.json'
        Assert-True 'no input desktop: harness writes evidence' `
            (Test-Path -LiteralPath $blockedEvidencePath -PathType Leaf) 'evidence.json is missing'
        if (Test-Path -LiteralPath $blockedEvidencePath -PathType Leaf) {
            $blockedEvidenceJson = Get-Content -LiteralPath $blockedEvidencePath -Raw | ConvertFrom-Json
            Assert-Equal 'no input desktop: status reports the hosted-runner limitation' `
                $blockedEvidenceJson.status 'NOT VERIFIED / HOSTED RUNNER BLOCKED'
            Assert-True 'no input desktop: evidence records the stopped full run' `
                (@($blockedEvidenceJson.limitations |
                    Where-Object { $_ -match 'no installer was downloaded or run' }).Count -eq 1) `
                'the evidence does not record the pre-setup stop'
        }
        $failureScenarios = @(
            @{ Name = 'installer failure restores the pre-existing config'; Existing = 'original'; NoRunnerTemp = $false }
            @{ Name = 'installer failure removes a config it created'; Existing = $null; NoRunnerTemp = $false }
            @{ Name = 'installer failure without RUNNER_TEMP keeps scratch outside evidence'; Existing = $null; NoRunnerTemp = $true }
        )
        foreach ($scenario in $failureScenarios) {
            $scenarioRoot = Join-Path $failureRoot ([guid]::NewGuid().ToString('N'))
            $appData = Join-Path $scenarioRoot 'appdata'
            $localAppData = Join-Path $scenarioRoot 'localappdata'
            $tempDirectory = Join-Path $scenarioRoot 'temp'
            $evidenceDirectory = Join-Path $scenarioRoot 'evidence'
            $logDirectory = Join-Path $scenarioRoot 'logs'
            New-Item -ItemType Directory -Force -Path `
                $appData, $localAppData, $tempDirectory, $evidenceDirectory, $logDirectory | Out-Null
            $target = Join-Path $appData 'NanoDictate\config.toml'
            if ($null -ne $scenario.Existing) {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
                Set-Content -LiteralPath $target -Value $scenario.Existing -Encoding utf8
            }
            $env:APPDATA = $appData
            $env:LOCALAPPDATA = $localAppData
            if ($scenario.NoRunnerTemp) {
                Remove-Item -Path 'Env:RUNNER_TEMP' -ErrorAction SilentlyContinue
            } else {
                $env:RUNNER_TEMP = $tempDirectory
            }
            $env:TMPDIR = $tempDirectory
            $env:TMP = $tempDirectory
            $env:TEMP = $tempDirectory
            $env:ND_TEST_INSTALLER_CONFIG = $target
            $env:ND_TEST_INSTALLER_MARKER = ''
            $env:ND_TEST_INSTALLER_PARTIAL = ''
            $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
            $env:ND_TEST_INSTALLER_SUCCESS = ''
            $env:ND_TEST_AUDIO_PROBE_MODE = ''
            $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
            $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
            $env:ND_TEST_STARTUP_ENTRY_MODE = ''
            $env:GITHUB_STEP_SUMMARY = ''
            $env:GITHUB_OUTPUT = ''
            & $pwshPath -NoProfile -File $harnessCopy `
                -Source candidate -InstallerPath $fakeInstaller -ConfigPath $operatorConfig `
                -PhraseText 'two words' -EvidenceDirectory $evidenceDirectory `
                -LogDirectory $logDirectory *> (Join-Path $scenarioRoot 'harness.log')
            $exitCode = $LASTEXITCODE
            Assert-Equal "$($scenario.Name): harness reports the installer failure" $exitCode 1
            $evidencePath = Join-Path $evidenceDirectory 'evidence.json'
            Assert-True "$($scenario.Name): harness writes evidence after the failure" `
                (Test-Path -LiteralPath $evidencePath -PathType Leaf) 'evidence.json is missing'
            if (Test-Path -LiteralPath $evidencePath -PathType Leaf) {
                $failureEvidence = Get-Content -LiteralPath $evidencePath -Raw | ConvertFrom-Json
                $fatalSegments = @($failureEvidence.segments | Where-Object { $_.name -eq 'qualification harness' })
                Assert-True "$($scenario.Name): evidence records the simulated installer failure" `
                    ($fatalSegments.Count -eq 1 -and
                        $fatalSegments[0].detail -match 'simulated installer failure') `
                    'the failure segment did not describe the installer failure'
            }
            if ($scenario.NoRunnerTemp) {
                Assert-True "$($scenario.Name): no temp staging remains inside the evidence directory" `
                    (-not (Test-Path -LiteralPath (Join-Path $evidenceDirectory '.tmp'))) `
                    'the harness staged local temp inside the uploaded evidence directory'
            }
            if ($null -ne $scenario.Existing) {
                Assert-True "$($scenario.Name): restored config still exists" `
                    (Test-Path -LiteralPath $target -PathType Leaf) 'restored config is missing'
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    Assert-Equal "$($scenario.Name): config content is restored" `
                        (Get-Content -LiteralPath $target -Raw).Trim() $scenario.Existing
                }
            } else {
                Assert-True "$($scenario.Name): created config is removed" `
                    (-not (Test-Path -LiteralPath $target)) `
                    'an installer-created config must not remain after a failed setup'
            }
        }

        # A registered installation in another directory must stop the harness
        # before Inno Setup's UsePreviousAppDir can reuse and modify it.
        $registeredRoot = Join-Path $failureRoot ('registered-' + [guid]::NewGuid().ToString('N'))
        $registeredAppData = Join-Path $registeredRoot 'appdata'
        $registeredLocalAppData = Join-Path $registeredRoot 'localappdata'
        $registeredTemp = Join-Path $registeredRoot 'temp'
        $registeredEvidence = Join-Path $registeredRoot 'evidence'
        $registeredLogs = Join-Path $registeredRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $registeredAppData, $registeredLocalAppData, $registeredTemp, `
            $registeredEvidence, $registeredLogs | Out-Null
        $registeredInstall = Join-Path $registeredRoot 'elsewhere/NanoDictate'
        New-Item -ItemType Directory -Force -Path $registeredInstall | Out-Null
        $registeredSentinel = Join-Path $registeredInstall 'NanoDictate.App.exe'
        Set-Content -LiteralPath $registeredSentinel -Value 'pre-existing' -Encoding utf8
        $installerMarker = Join-Path $registeredRoot 'installer-invoked.txt'
        $env:APPDATA = $registeredAppData
        $env:LOCALAPPDATA = $registeredLocalAppData
        $env:RUNNER_TEMP = $registeredTemp
        $env:TMPDIR = $registeredTemp
        $env:TMP = $registeredTemp
        $env:TEMP = $registeredTemp
        $env:ND_TEST_INSTALLER_CONFIG = ''
        $env:ND_TEST_INSTALLER_MARKER = $installerMarker
        $env:ND_TEST_INSTALLER_PARTIAL = ''
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
        $env:ND_TEST_INSTALLER_SUCCESS = ''
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = $registeredInstall
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $registeredEvidence `
            -LogDirectory $registeredLogs *> (Join-Path $registeredRoot 'harness.log')
        $registeredExitCode = $LASTEXITCODE
        Assert-Equal 'registered installation: harness refuses the run' $registeredExitCode 1
        Assert-True 'registered installation: setup is never invoked' `
            (-not (Test-Path -LiteralPath $installerMarker)) `
            'the installer ran despite a registered installation'
        Assert-True 'registered installation: the pre-existing payload is untouched' `
            (Test-Path -LiteralPath $registeredSentinel -PathType Leaf) `
            'the pre-existing installation was modified'
        $registeredEvidencePath = Join-Path $registeredEvidence 'evidence.json'
        Assert-True 'registered installation: harness writes evidence after refusing' `
            (Test-Path -LiteralPath $registeredEvidencePath -PathType Leaf) 'evidence.json is missing'
        if (Test-Path -LiteralPath $registeredEvidencePath -PathType Leaf) {
            $registeredEvidenceJson = Get-Content -LiteralPath $registeredEvidencePath -Raw | ConvertFrom-Json
            $registeredFatal = @($registeredEvidenceJson.segments | Where-Object { $_.name -eq 'qualification harness' })
            Assert-True 'registered installation: evidence names the registration guard' `
                ($registeredFatal.Count -eq 1 -and
                    $registeredFatal[0].detail -match 'registered NanoDictate installation') `
                'the failure segment did not describe the registered installation'
        }

        # A startup entry must be protected whether it can be read or not. A
        # confirmed absence proceeds to setup, an existing entry refuses, and a
        # registry read failure refuses rather than assuming the value is absent.
        $startupScenarios = @(
            @{ Name = 'startup entry absent'; Mode = ''; Refuse = $false; Detail = '' }
            @{ Name = 'startup entry existing'; Mode = 'existing'; Refuse = $true; Detail = 'existing NanoDictate startup entry' }
            @{ Name = 'startup entry unreadable'; Mode = 'error'; Refuse = $true; Detail = 'Could not read the NanoDictate startup entry' }
        )
        foreach ($scenario in $startupScenarios) {
            $startupRoot = Join-Path $failureRoot ('startup-' + [guid]::NewGuid().ToString('N'))
            $startupAppData = Join-Path $startupRoot 'appdata'
            $startupLocalAppData = Join-Path $startupRoot 'localappdata'
            $startupTemp = Join-Path $startupRoot 'temp'
            $startupEvidence = Join-Path $startupRoot 'evidence'
            $startupLogs = Join-Path $startupRoot 'logs'
            New-Item -ItemType Directory -Force -Path `
                $startupAppData, $startupLocalAppData, $startupTemp, `
                $startupEvidence, $startupLogs | Out-Null
            $env:APPDATA = $startupAppData
            $env:LOCALAPPDATA = $startupLocalAppData
            $env:RUNNER_TEMP = $startupTemp
            $env:TMPDIR = $startupTemp
            $env:TMP = $startupTemp
            $env:TEMP = $startupTemp
            $env:ND_TEST_INSTALLER_CONFIG = ''
            $startupMarker = Join-Path $startupRoot 'installer-invoked.txt'
            $env:ND_TEST_INSTALLER_MARKER = $startupMarker
            $env:ND_TEST_INSTALLER_PARTIAL = ''
            $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
            $env:ND_TEST_INSTALLER_SUCCESS = ''
            $env:ND_TEST_AUDIO_PROBE_MODE = ''
            $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
            $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
            $env:ND_TEST_STARTUP_ENTRY_MODE = $scenario.Mode
            $env:GITHUB_STEP_SUMMARY = ''
            $env:GITHUB_OUTPUT = ''
            & $pwshPath -NoProfile -File $harnessCopy `
                -Source candidate -InstallerPath $fakeInstaller `
                -PhraseText 'two words' -EvidenceDirectory $startupEvidence `
                -LogDirectory $startupLogs *> (Join-Path $startupRoot 'harness.log')
            $startupExitCode = $LASTEXITCODE
            if ($scenario.Refuse) {
                Assert-Equal "$($scenario.Name): harness refuses the run" $startupExitCode 1
                Assert-True "$($scenario.Name): setup is never invoked" `
                    (-not (Test-Path -LiteralPath $startupMarker)) `
                    'the installer ran despite an unsafe startup entry state'
                $startupEvidencePath = Join-Path $startupEvidence 'evidence.json'
                Assert-True "$($scenario.Name): harness writes evidence after refusing" `
                    (Test-Path -LiteralPath $startupEvidencePath -PathType Leaf) 'evidence.json is missing'
                if (Test-Path -LiteralPath $startupEvidencePath -PathType Leaf) {
                    $startupEvidenceJson = Get-Content -LiteralPath $startupEvidencePath -Raw | ConvertFrom-Json
                    $startupFatal = @($startupEvidenceJson.segments | Where-Object { $_.name -eq 'qualification harness' })
                    Assert-True "$($scenario.Name): evidence names the startup guard" `
                        ($startupFatal.Count -eq 1 -and
                            $startupFatal[0].detail -match [regex]::Escape($scenario.Detail)) `
                        'the failure segment did not describe the startup entry guard'
                }
            } else {
                Assert-Equal "$($scenario.Name): harness proceeds to the installer" $startupExitCode 1
                Assert-True "$($scenario.Name): a confirmed absent entry does not block setup" `
                    (Test-Path -LiteralPath $startupMarker -PathType Leaf) `
                    'the installer was never invoked despite a confirmed absent startup entry'
            }
        }

        # A failed setup that leaves payload files without unins000.exe must
        # still be cleaned up because the directory is test-owned.
        $partialRoot = Join-Path $failureRoot ('partial-' + [guid]::NewGuid().ToString('N'))
        $partialAppData = Join-Path $partialRoot 'appdata'
        $partialLocalAppData = Join-Path $partialRoot 'localappdata'
        $partialTemp = Join-Path $partialRoot 'temp'
        $partialEvidence = Join-Path $partialRoot 'evidence'
        $partialLogs = Join-Path $partialRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $partialAppData, $partialLocalAppData, $partialTemp, `
            $partialEvidence, $partialLogs | Out-Null
        $env:APPDATA = $partialAppData
        $env:LOCALAPPDATA = $partialLocalAppData
        $env:RUNNER_TEMP = $partialTemp
        $env:TMPDIR = $partialTemp
        $env:TMP = $partialTemp
        $env:TEMP = $partialTemp
        $env:ND_TEST_INSTALLER_CONFIG = ''
        $partialMarker = Join-Path $partialRoot 'installer-invoked.txt'
        $partialPayloadMarker = Join-Path $partialRoot 'installer-payload-created.txt'
        $env:ND_TEST_INSTALLER_MARKER = $partialMarker
        $env:ND_TEST_INSTALLER_PARTIAL = '1'
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = $partialPayloadMarker
        $env:ND_TEST_INSTALLER_SUCCESS = ''
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $partialEvidence `
            -LogDirectory $partialLogs *> (Join-Path $partialRoot 'harness.log')
        $partialExitCode = $LASTEXITCODE
        Assert-Equal 'partial setup: harness reports the installer failure' $partialExitCode 1
        # Prove the installer stub actually ran and created the partial payload:
        # an early harness exit would also leave no install directory and look clean.
        Assert-True 'partial setup: the installer stub ran before cleanup' `
            (Test-Path -LiteralPath $partialMarker -PathType Leaf) `
            'the installer marker is missing, so the cleanup assertion is meaningless'
        Assert-True 'partial setup: the installer stub created the partial payload' `
            (Test-Path -LiteralPath $partialPayloadMarker -PathType Leaf) `
            'the payload marker is missing, so the cleanup assertion is meaningless'
        $partialInstallDirectory = Join-Path $partialLocalAppData 'Programs\NanoDictate'
        Assert-True 'partial setup: leftovers are removed without an uninstaller' `
            (-not (Test-Path -LiteralPath $partialInstallDirectory)) `
            'partial installation files remained after cleanup'

        # If the uninstall registration cannot be read, the directory's state is
        # unknown. The harness must preserve the partial payload and report the
        # lookup as a cleanup failure instead of deleting a possibly registered
        # installation.
        $unreadableRoot = Join-Path $failureRoot ('unreadable-registration-' + [guid]::NewGuid().ToString('N'))
        $unreadableAppData = Join-Path $unreadableRoot 'appdata'
        $unreadableLocalAppData = Join-Path $unreadableRoot 'localappdata'
        $unreadableTemp = Join-Path $unreadableRoot 'temp'
        $unreadableEvidence = Join-Path $unreadableRoot 'evidence'
        $unreadableLogs = Join-Path $unreadableRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $unreadableAppData, $unreadableLocalAppData, $unreadableTemp, `
            $unreadableEvidence, $unreadableLogs | Out-Null
        $env:APPDATA = $unreadableAppData
        $env:LOCALAPPDATA = $unreadableLocalAppData
        $env:RUNNER_TEMP = $unreadableTemp
        $env:TMPDIR = $unreadableTemp
        $env:TMP = $unreadableTemp
        $env:TEMP = $unreadableTemp
        $env:ND_TEST_INSTALLER_CONFIG = ''
        $env:ND_TEST_INSTALLER_MARKER = Join-Path $unreadableRoot 'installer-invoked.txt'
        $env:ND_TEST_INSTALLER_PARTIAL = '1'
        $unreadablePayloadMarker = Join-Path $unreadableRoot 'installer-payload-created.txt'
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = $unreadablePayloadMarker
        $env:ND_TEST_INSTALLER_SUCCESS = ''
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        # The marker appears only after setup starts, so the preflight lookup
        # succeeds while the post-failure cleanup lookup cannot be verified.
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = $unreadablePayloadMarker
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $unreadableHarnessLog = Join-Path $unreadableRoot 'harness.log'
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $unreadableEvidence `
            -LogDirectory $unreadableLogs *> $unreadableHarnessLog
        $unreadableExitCode = $LASTEXITCODE
        Assert-Equal 'unreadable registration: harness reports the installer failure' `
            $unreadableExitCode 1
        $unreadableInstallDirectory = Join-Path $unreadableLocalAppData 'Programs\NanoDictate'
        Assert-True 'unreadable registration: the installation directory is preserved' `
            (Test-Path -LiteralPath $unreadableInstallDirectory) `
            'a directory with unknown registration state was deleted'
        Assert-True 'unreadable registration: the partial payload is preserved for a retry' `
            (Test-Path -LiteralPath (Join-Path $unreadableInstallDirectory 'partial-install.tmp') -PathType Leaf) `
            'the partial installation payload was deleted'
        Assert-True 'unreadable registration: the lookup failure is reported as a cleanup failure' `
            ((Get-Content -LiteralPath $unreadableHarnessLog -Raw) -match
                'Could not verify whether the partial installation') `
            'the harness log does not report the registration lookup failure'
        $unreadableEvidencePath = Join-Path $unreadableEvidence 'evidence.json'
        Assert-True 'unreadable registration: harness writes evidence' `
            (Test-Path -LiteralPath $unreadableEvidencePath -PathType Leaf) 'evidence.json is missing'
        if (Test-Path -LiteralPath $unreadableEvidencePath -PathType Leaf) {
            $unreadableEvidenceJson = Get-Content -LiteralPath $unreadableEvidencePath -Raw | ConvertFrom-Json
            $registrationLimitations = @($unreadableEvidenceJson.limitations |
                Where-Object { $_ -match 'registration state is unknown' })
            Assert-True 'unreadable registration: evidence records the preserved directory' `
                ($registrationLimitations.Count -eq 1) `
                'the evidence does not explain why the directory was preserved'
        }

        # A shared desktop is not a safe insertion target. When another
        # application window is visible before activation, the harness must
        # refuse to send Double-Alt instead of risking a transcript in another
        # document.
        $sharedRoot = Join-Path $failureRoot ('shared-desktop-' + [guid]::NewGuid().ToString('N'))
        $sharedAppData = Join-Path $sharedRoot 'appdata'
        $sharedLocalAppData = Join-Path $sharedRoot 'localappdata'
        $sharedTemp = Join-Path $sharedRoot 'temp'
        $sharedEvidence = Join-Path $sharedRoot 'evidence'
        $sharedLogs = Join-Path $sharedRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $sharedAppData, $sharedLocalAppData, $sharedTemp, `
            $sharedEvidence, $sharedLogs | Out-Null
        $env:APPDATA = $sharedAppData
        $env:LOCALAPPDATA = $sharedLocalAppData
        $env:RUNNER_TEMP = $sharedTemp
        $env:TMPDIR = $sharedTemp
        $env:TMP = $sharedTemp
        $env:TEMP = $sharedTemp
        $env:ND_TEST_INSTALLER_CONFIG = Join-Path $sharedAppData 'NanoDictate\config.toml'
        $env:ND_TEST_INSTALLER_MARKER = ''
        $env:ND_TEST_INSTALLER_PARTIAL = ''
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
        $env:ND_TEST_INSTALLER_SUCCESS = '1'
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = '1'
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $sharedEvidence `
            -LogDirectory $sharedLogs *> (Join-Path $sharedRoot 'harness.log')
        $sharedExitCode = $LASTEXITCODE
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
        Assert-Equal 'shared desktop: harness refuses to activate dictation' $sharedExitCode 1
        $sharedEvidencePath = Join-Path $sharedEvidence 'evidence.json'
        Assert-True 'shared desktop: harness writes evidence after refusing' `
            (Test-Path -LiteralPath $sharedEvidencePath -PathType Leaf) 'evidence.json is missing'
        if (Test-Path -LiteralPath $sharedEvidencePath -PathType Leaf) {
            $sharedEvidenceJson = Get-Content -LiteralPath $sharedEvidencePath -Raw | ConvertFrom-Json
            $isolationSegments = @($sharedEvidenceJson.segments |
                Where-Object { $_.name -eq 'isolated desktop before activation' })
            Assert-True 'shared desktop: evidence records the failed isolation check' `
                ($isolationSegments.Count -eq 1 -and -not $isolationSegments[0].observed) `
                'the isolation segment is missing or did not fail'
            $sharedFatal = @($sharedEvidenceJson.segments |
                Where-Object { $_.name -eq 'qualification harness' })
            Assert-True 'shared desktop: evidence names the isolation refusal' `
                ($sharedFatal.Count -eq 1 -and
                    $sharedFatal[0].detail -match 'Refusing to activate dictation on a shared desktop') `
                'the failure segment does not describe the shared desktop'
        }

        # An editor window with another tab is not a single-document insertion
        # target even when its active tab and top-level handle still match the
        # unique test file. Refuse to start recording instead of risking the
        # provider result in the unrelated tab.
        $tabbedRoot = Join-Path $failureRoot ('tabbed-editor-' + [guid]::NewGuid().ToString('N'))
        $tabbedAppData = Join-Path $tabbedRoot 'appdata'
        $tabbedLocalAppData = Join-Path $tabbedRoot 'localappdata'
        $tabbedTemp = Join-Path $tabbedRoot 'temp'
        $tabbedEvidence = Join-Path $tabbedRoot 'evidence'
        $tabbedLogs = Join-Path $tabbedRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $tabbedAppData, $tabbedLocalAppData, $tabbedTemp, `
            $tabbedEvidence, $tabbedLogs | Out-Null
        $env:APPDATA = $tabbedAppData
        $env:LOCALAPPDATA = $tabbedLocalAppData
        $env:RUNNER_TEMP = $tabbedTemp
        $env:TMPDIR = $tabbedTemp
        $env:TMP = $tabbedTemp
        $env:TEMP = $tabbedTemp
        $env:ND_TEST_INSTALLER_CONFIG = Join-Path $tabbedAppData 'NanoDictate\config.toml'
        $env:ND_TEST_INSTALLER_MARKER = ''
        $env:ND_TEST_INSTALLER_PARTIAL = ''
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
        $env:ND_TEST_INSTALLER_SUCCESS = '1'
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
        $env:ND_TEST_EDITOR_TABS = 'shared'
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $tabbedEvidence `
            -LogDirectory $tabbedLogs *> (Join-Path $tabbedRoot 'harness.log')
        $tabbedExitCode = $LASTEXITCODE
        $env:ND_TEST_EDITOR_TABS = ''
        Assert-Equal 'tabbed editor: harness refuses to activate dictation' $tabbedExitCode 1
        $tabbedEvidencePath = Join-Path $tabbedEvidence 'evidence.json'
        Assert-True 'tabbed editor: harness writes evidence after refusing' `
            (Test-Path -LiteralPath $tabbedEvidencePath -PathType Leaf) 'evidence.json is missing'
        if (Test-Path -LiteralPath $tabbedEvidencePath -PathType Leaf) {
            $tabbedEvidenceJson = Get-Content -LiteralPath $tabbedEvidencePath -Raw | ConvertFrom-Json
            $tabbedSegments = @($tabbedEvidenceJson.segments |
                Where-Object { $_.name -eq 'single-document editor before activation' })
            Assert-True 'tabbed editor: evidence records the failed single-document check' `
                ($tabbedSegments.Count -eq 1 -and -not $tabbedSegments[0].observed) `
                'the single-document editor segment is missing or did not fail'
            $tabbedFatal = @($tabbedEvidenceJson.segments |
                Where-Object { $_.name -eq 'qualification harness' })
            Assert-True 'tabbed editor: evidence names the multi-document refusal' `
                ($tabbedFatal.Count -eq 1 -and
                    $tabbedFatal[0].detail -match 'Refusing to activate dictation in a multi-document editor') `
                'the failure segment does not describe the multi-document editor'
        }

        # An audio probe outcome must not abort the GUI leg. Run the real
        # harness once with an MMDevice probe exception and once with a
        # successful probe that finds no endpoint. Both runs must still install,
        # launch the editor and reach the recording HUD, while playback and
        # insertion stay unverified. The two probe outcomes must remain
        # distinguishable in the evidence.
        $probeScenarios = @(
            @{ Name = 'audio probe exception'; Mode = 'throw'; ExpectProbeError = $true }
            @{ Name = 'audio probe without an endpoint'; Mode = 'empty'; ExpectProbeError = $false }
        )
        foreach ($scenario in $probeScenarios) {
            $probeRoot = Join-Path $failureRoot ('probe-' + [guid]::NewGuid().ToString('N'))
            $probeAppData = Join-Path $probeRoot 'appdata'
            $probeLocalAppData = Join-Path $probeRoot 'localappdata'
            $probeTemp = Join-Path $probeRoot 'temp'
            $probeEvidence = Join-Path $probeRoot 'evidence'
            $probeLogs = Join-Path $probeRoot 'logs'
            New-Item -ItemType Directory -Force -Path `
                $probeAppData, $probeLocalAppData, $probeTemp, `
                $probeEvidence, $probeLogs | Out-Null
            $env:APPDATA = $probeAppData
            $env:LOCALAPPDATA = $probeLocalAppData
            $env:RUNNER_TEMP = $probeTemp
            $env:TMPDIR = $probeTemp
            $env:TMP = $probeTemp
            $env:TEMP = $probeTemp
            $env:ND_TEST_INSTALLER_CONFIG = Join-Path $probeAppData 'NanoDictate\config.toml'
            $env:ND_TEST_INSTALLER_MARKER = ''
            $env:ND_TEST_INSTALLER_PARTIAL = ''
            $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
            $env:ND_TEST_INSTALLER_SUCCESS = '1'
            $env:ND_TEST_AUDIO_PROBE_MODE = $scenario.Mode
            $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
            $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
            $env:ND_TEST_STARTUP_ENTRY_MODE = ''
            $env:GITHUB_STEP_SUMMARY = ''
            $env:GITHUB_OUTPUT = ''
            & $pwshPath -NoProfile -File $harnessCopy `
                -Source candidate -InstallerPath $fakeInstaller `
                -PhraseText 'two words' -EvidenceDirectory $probeEvidence `
                -LogDirectory $probeLogs *> (Join-Path $probeRoot 'harness.log')
            $probeExitCode = $LASTEXITCODE
            Assert-Equal "$($scenario.Name): the GUI leg completes despite the probe outcome" `
                $probeExitCode 2
            $probeEvidencePath = Join-Path $probeEvidence 'evidence.json'
            Assert-True "$($scenario.Name): harness writes evidence" `
                (Test-Path -LiteralPath $probeEvidencePath -PathType Leaf) 'evidence.json is missing'
            if (Test-Path -LiteralPath $probeEvidencePath -PathType Leaf) {
                $probeEvidenceJson = Get-Content -LiteralPath $probeEvidencePath -Raw | ConvertFrom-Json
                $probeSegments = @($probeEvidenceJson.segments)
                $probeErrorSegments = @($probeSegments | Where-Object { $_.name -eq 'audio endpoint probe' })
                if ($scenario.ExpectProbeError) {
                    Assert-True "$($scenario.Name): the original probe error is recorded" `
                        ($probeErrorSegments.Count -eq 1 -and
                            $probeErrorSegments[0].detail -match 'simulated MMDevice enumeration failure') `
                        'the probe error segment is missing or does not name the original error'
                } else {
                    Assert-True "$($scenario.Name): a successful probe is not reported as an error" `
                        ($probeErrorSegments.Count -eq 0) `
                        'a successful probe must not create an audio probe error segment'
                    $missingEndpoint = @($probeSegments | Where-Object { $_.name -eq 'virtual capture endpoint present' })
                    Assert-True "$($scenario.Name): the successful probe records the missing endpoint" `
                        ($missingEndpoint.Count -eq 1 -and -not $missingEndpoint[0].observed) `
                        'the missing virtual capture endpoint was not recorded as an observed failure'
                }
                $guiSegments = @($probeSegments | Where-Object {
                    $_.name -in @(
                        'product installed and background agent started',
                        'HUD appeared after Double-Alt',
                        'HUD reached the recording phase') -and $_.observed
                })
                Assert-Equal "$($scenario.Name): the GUI leg is observed after the probe" `
                    $guiSegments.Count 3
                Assert-Equal "$($scenario.Name): the run is a verified GUI leg only" `
                    $probeEvidenceJson.status 'PARTIAL VERIFIED'
                Assert-True "$($scenario.Name): playback and insertion stay unverified" `
                    ((@($probeEvidenceJson.unverifiedSegments) -contains 'WAV rendered into the virtual cable') -and
                        (@($probeEvidenceJson.unverifiedSegments) -contains 'real STT phrase inserted in editor')) `
                    'the audio leg must remain unverified'
                $renderedSegments = @($probeSegments | Where-Object { $_.name -eq 'spoken phrase rendered into the virtual cable' })
                $insertedSegments = @($probeSegments | Where-Object { $_.name -eq 'real STT phrase inserted in Notepad' })
                Assert-True "$($scenario.Name): no playback or insertion is credited" `
                    ($renderedSegments.Count -eq 0 -and $insertedSegments.Count -eq 0) `
                    'an unresolved audio route must not reach playback or insertion'
            }
        }

        # A focus change after Return but before provider completion must not be
        # credited as an insertion. Run the complete stubbed path once as a
        # control and once with the guard reporting the loss during completion.
        $guardScenarios = @(
            @{ Name = 'insertion target held through provider completion'; Lost = $false; HookFailure = ''; LockFailure = ''; UnlockFailure = ''; ExitCode = 0 }
            @{ Name = 'focus change during provider completion'; Lost = $true; HookFailure = ''; LockFailure = ''; UnlockFailure = ''; ExitCode = 2 }
            @{ Name = 'guard hook silently removed before Return'; Lost = $false; HookFailure = 'before'; LockFailure = ''; UnlockFailure = ''; ExitCode = 2 }
            @{ Name = 'guard hook silently removed after Return'; Lost = $false; HookFailure = 'after'; LockFailure = ''; UnlockFailure = ''; ExitCode = 2 }
            @{ Name = 'foreground lock unavailable'; Lost = $false; HookFailure = ''; LockFailure = '1'; UnlockFailure = ''; ExitCode = 2 }
            @{ Name = 'foreground lock release failure'; Lost = $false; HookFailure = ''; LockFailure = ''; UnlockFailure = '1'; ExitCode = 1 }
        )
        foreach ($scenario in $guardScenarios) {
            $guardRoot = Join-Path $failureRoot ('guard-' + [guid]::NewGuid().ToString('N'))
            $guardAppData = Join-Path $guardRoot 'appdata'
            $guardLocalAppData = Join-Path $guardRoot 'localappdata'
            $guardTemp = Join-Path $guardRoot 'temp'
            $guardEvidence = Join-Path $guardRoot 'evidence'
            $guardLogs = Join-Path $guardRoot 'logs'
            New-Item -ItemType Directory -Force -Path `
                $guardAppData, $guardLocalAppData, $guardTemp, `
                $guardEvidence, $guardLogs | Out-Null
            $env:APPDATA = $guardAppData
            $env:LOCALAPPDATA = $guardLocalAppData
            $env:RUNNER_TEMP = $guardTemp
            $env:TMPDIR = $guardTemp
            $env:TMP = $guardTemp
            $env:TEMP = $guardTemp
            $env:ND_TEST_INSTALLER_CONFIG = Join-Path $guardAppData 'NanoDictate\config.toml'
            $env:ND_TEST_INSTALLER_MARKER = ''
            $env:ND_TEST_INSTALLER_PARTIAL = ''
            $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
            $env:ND_TEST_INSTALLER_SUCCESS = '1'
            $env:ND_TEST_AUDIO_PROBE_MODE = ''
            $env:ND_TEST_AUDIO_ROUTE = 'virtual'
            $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
            $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
            $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
            $env:ND_TEST_EDITOR_TABS = ''
            $env:ND_TEST_STARTUP_ENTRY_MODE = ''
            $env:ND_TEST_EDITOR_PHRASE = 'two words'
            $env:ND_TEST_GUARD_LOST_AT_COMPLETION = if ($scenario.Lost) { '1' } else { '' }
            $env:ND_TEST_GUARD_HOOK_FAILURE = $scenario.HookFailure
            $env:ND_TEST_GUARD_LOCK_FAILURE = $scenario.LockFailure
            $env:ND_TEST_GUARD_UNLOCK_FAILURE = $scenario.UnlockFailure
            $env:GITHUB_STEP_SUMMARY = ''
            $env:GITHUB_OUTPUT = ''
            & $pwshPath -NoProfile -File $harnessCopy `
                -Source candidate -InstallerPath $fakeInstaller `
                -PhraseText 'two words' -EvidenceDirectory $guardEvidence `
                -LogDirectory $guardLogs *> (Join-Path $guardRoot 'harness.log')
            $guardExitCode = $LASTEXITCODE
            Assert-Equal "$($scenario.Name): harness exit code" `
                $guardExitCode $scenario.ExitCode
            $guardEvidencePath = Join-Path $guardEvidence 'evidence.json'
            Assert-True "$($scenario.Name): harness writes evidence" `
                (Test-Path -LiteralPath $guardEvidencePath -PathType Leaf) 'evidence.json is missing'
            if (Test-Path -LiteralPath $guardEvidencePath -PathType Leaf) {
                $guardEvidenceJson = Get-Content -LiteralPath $guardEvidencePath -Raw | ConvertFrom-Json
                $guardSegments = @($guardEvidenceJson.segments)
                $heldSegments = @($guardSegments |
                    Where-Object { $_.name -eq 'insertion target held through provider completion' })
                $insertedSegments = @($guardSegments |
                    Where-Object { $_.name -eq 'real STT phrase inserted in Notepad' })
                if ($scenario.UnlockFailure) {
                    Assert-True "$($scenario.Name): evidence records the release failure" `
                        (@($guardEvidenceJson.limitations |
                            Where-Object { $_.Contains('could not release its foreground lock') }).Count -eq 1) `
                        'the evidence does not record the foreground-lock release failure'
                } elseif ($scenario.LockFailure) {
                    Assert-True "$($scenario.Name): the phrase is not credited" `
                        ($insertedSegments.Count -eq 1 -and -not $insertedSegments[0].observed) `
                        'an unavailable foreground lock must not credit insertion'
                    Assert-True "$($scenario.Name): evidence records the missing foreground lock" `
                        (@($guardEvidenceJson.limitations |
                            Where-Object { $_.Contains('did not acquire the foreground lock') }).Count -eq 1) `
                        'the evidence does not record the missing foreground lock'
                } elseif ($scenario.HookFailure) {
                    Assert-True "$($scenario.Name): the phrase is not credited" `
                        ($insertedSegments.Count -eq 1 -and -not $insertedSegments[0].observed) `
                        'a removed keyboard hook must not credit insertion'
                    $expectedLimitation = if ($scenario.HookFailure -eq 'before') {
                        'did not acknowledge an injected probe'
                    } else {
                        'stopped acknowledging probes during provider completion'
                    }
                    Assert-True "$($scenario.Name): evidence records the unanswered hook probe" `
                        (@($guardEvidenceJson.limitations |
                            Where-Object { $_.Contains($expectedLimitation) }).Count -eq 1) `
                        'the evidence does not record the unanswered hook probe'
                    if ($scenario.HookFailure -eq 'after') {
                        Assert-True "$($scenario.Name): insertion target is not held" `
                            ($heldSegments.Count -eq 1 -and -not $heldSegments[0].observed) `
                            'a removed keyboard hook must not hold the insertion target'
                    }
                } elseif ($scenario.Lost) {
                    Assert-Equal "$($scenario.Name): insertion target is not held" `
                        $heldSegments.Count 1
                    Assert-True "$($scenario.Name): the loss is recorded as unverified" `
                        ($heldSegments.Count -eq 1 -and -not $heldSegments[0].observed) `
                        'the insertion target segment is missing or was credited'
                    Assert-True "$($scenario.Name): the phrase is not credited" `
                        ($insertedSegments.Count -eq 1 -and -not $insertedSegments[0].observed) `
                        'a focus change during completion must not credit insertion'
                    Assert-True "$($scenario.Name): evidence names the foreground loss" `
                        (@($guardEvidenceJson.limitations |
                            Where-Object { $_ -match 'lost the foreground while the provider was running' }).Count -eq 1) `
                        'the evidence does not record the provider-completion focus loss'
                } else {
                    Assert-True "$($scenario.Name): insertion target remains held" `
                        ($heldSegments.Count -eq 1 -and $heldSegments[0].observed) `
                        'the control run did not hold the insertion target'
                    Assert-True "$($scenario.Name): the phrase is credited" `
                        ($insertedSegments.Count -eq 1 -and $insertedSegments[0].observed) `
                        'the control run did not credit the inserted phrase'
                }
            }
        }

        # A focus change immediately before Return must cancel the playback stop
        # path without requesting transcription. The guard's second synchronous
        # check models the last-moment target loss after the desktop and tab
        # inspections have completed. The no-route path never sends Return at
        # all: it must send Escape and hide the recording HUD even though the
        # guard was never installed.
        $inactiveScenarios = @(
            @{ Name = 'playback path target lost before Return'; AudioRoute = 'virtual'; Segment = 'test-owned editor tab active before requesting transcription'; SegmentObserved = $false; LimitationPattern = 'lost the foreground before' }
            @{ Name = 'no-route path cancels without requesting transcription'; AudioRoute = ''; Segment = 'recording cancelled without a test-owned audio route'; SegmentObserved = $true; LimitationPattern = 'could not be confirmed at recording start' }
        )
        foreach ($scenario in $inactiveScenarios) {
            $inactiveRoot = Join-Path $failureRoot ('inactive-before-return-' + [guid]::NewGuid().ToString('N'))
            $inactiveAppData = Join-Path $inactiveRoot 'appdata'
            $inactiveLocalAppData = Join-Path $inactiveRoot 'localappdata'
            $inactiveTemp = Join-Path $inactiveRoot 'temp'
            $inactiveEvidence = Join-Path $inactiveRoot 'evidence'
            $inactiveLogs = Join-Path $inactiveRoot 'logs'
            New-Item -ItemType Directory -Force -Path `
                $inactiveAppData, $inactiveLocalAppData, $inactiveTemp, `
                $inactiveEvidence, $inactiveLogs | Out-Null
            $env:APPDATA = $inactiveAppData
            $env:LOCALAPPDATA = $inactiveLocalAppData
            $env:RUNNER_TEMP = $inactiveTemp
            $env:TMPDIR = $inactiveTemp
            $env:TMP = $inactiveTemp
            $env:TEMP = $inactiveTemp
            $env:ND_TEST_INSTALLER_CONFIG = Join-Path $inactiveAppData 'NanoDictate\config.toml'
            $env:ND_TEST_INSTALLER_MARKER = ''
            $env:ND_TEST_INSTALLER_PARTIAL = ''
            $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
            $env:ND_TEST_INSTALLER_SUCCESS = '1'
            $env:ND_TEST_AUDIO_PROBE_MODE = ''
            $env:ND_TEST_AUDIO_ROUTE = $scenario.AudioRoute
            $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
            $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
            $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
            $env:ND_TEST_EDITOR_TABS = ''
            $env:ND_TEST_STARTUP_ENTRY_MODE = ''
            $env:ND_TEST_EDITOR_PHRASE = 'two words'
            $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
            $env:ND_TEST_GUARD_INACTIVE_BEFORE_RETURN = '1'
            $env:ND_TEST_GUARD_HOOK_FAILURE = ''
            $env:ND_TEST_GUARD_LOCK_FAILURE = ''
            $env:ND_TEST_GUARD_UNLOCK_FAILURE = ''
            $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
            $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = ''
            $env:ND_TEST_HUD_IGNORE_RETURN = ''
            $env:ND_TEST_HUD_WAIT_THROW = ''
            $inactiveEventsPath = Join-Path $inactiveRoot 'guard-events.log'
            $env:ND_TEST_GUARD_EVENTS = $inactiveEventsPath
            $env:GITHUB_STEP_SUMMARY = ''
            $env:GITHUB_OUTPUT = ''
            & $pwshPath -NoProfile -File $harnessCopy `
                -Source candidate -InstallerPath $fakeInstaller `
                -PhraseText 'two words' -EvidenceDirectory $inactiveEvidence `
                -LogDirectory $inactiveLogs *> (Join-Path $inactiveRoot 'harness.log')
            $inactiveExitCode = $LASTEXITCODE
            $env:ND_TEST_GUARD_INACTIVE_BEFORE_RETURN = ''
            $env:ND_TEST_GUARD_EVENTS = ''
            Assert-Equal "$($scenario.Name): harness reports partial verification" `
                $inactiveExitCode 2
            $inactiveEvents = @(if (Test-Path -LiteralPath $inactiveEventsPath -PathType Leaf) {
                Get-Content -LiteralPath $inactiveEventsPath
            })
            Assert-True "$($scenario.Name): Return is never sent after the target is lost" `
                ([Array]::IndexOf($inactiveEvents, 'return') -lt 0) `
                "guard events: $($inactiveEvents -join ', ')"
            Assert-True "$($scenario.Name): Escape cancels the unsafe recording" `
                ([Array]::IndexOf($inactiveEvents, 'escape') -ge 0) `
                "guard events: $($inactiveEvents -join ', ')"
            $inactiveEvidencePath = Join-Path $inactiveEvidence 'evidence.json'
            Assert-True "$($scenario.Name): harness writes evidence" `
                (Test-Path -LiteralPath $inactiveEvidencePath -PathType Leaf) 'evidence.json is missing'
            if (Test-Path -LiteralPath $inactiveEvidencePath -PathType Leaf) {
                $inactiveEvidenceJson = Get-Content -LiteralPath $inactiveEvidencePath -Raw | ConvertFrom-Json
                $inactiveSegments = @($inactiveEvidenceJson.segments |
                    Where-Object { $_.name -eq $scenario.Segment })
                Assert-True "$($scenario.Name): evidence records the cancellation result" `
                    ($inactiveSegments.Count -eq 1 -and
                        $inactiveSegments[0].observed -eq $scenario.SegmentObserved) `
                    'the cancellation segment is missing or has the wrong result'
                Assert-True "$($scenario.Name): evidence names the cancellation reason" `
                    (@($inactiveEvidenceJson.limitations |
                        Where-Object { $_ -match [regex]::Escape($scenario.LimitationPattern) }).Count -eq 1) `
                    'the evidence does not record why the recording was cancelled'
                if ($scenario.AudioRoute -eq 'virtual') {
                    $inactiveInserted = @($inactiveEvidenceJson.segments |
                        Where-Object { $_.name -eq 'real STT phrase inserted in Notepad' })
                    Assert-True "$($scenario.Name): insertion remains unverified" `
                        ($inactiveInserted.Count -eq 1 -and -not $inactiveInserted[0].observed) `
                        'a cancelled recording must not credit insertion'
                }
            }
        }

        # If the playback stop hotkey does not hide the HUD, the harness must
        # request cancellation while the foreground guard is still active, then
        # dispose the guard only after the product acknowledges the cancel.
        # Prove that a timed-out stop cannot credit an insertion.
        $env:ND_TEST_GUARD_HOOK_FAILURE = ''
        $env:ND_TEST_GUARD_LOCK_FAILURE = ''
        $env:ND_TEST_GUARD_UNLOCK_FAILURE = ''
        $stopTimeoutScenarios = @(
            @{ Name = 'playback stop timeout'; AudioRoute = 'virtual'; ExpectInsertion = $true }
        )
        foreach ($scenario in $stopTimeoutScenarios) {
            $timeoutRoot = Join-Path $failureRoot ('stop-timeout-' + [guid]::NewGuid().ToString('N'))
            $timeoutAppData = Join-Path $timeoutRoot 'appdata'
            $timeoutLocalAppData = Join-Path $timeoutRoot 'localappdata'
            $timeoutTemp = Join-Path $timeoutRoot 'temp'
            $timeoutEvidence = Join-Path $timeoutRoot 'evidence'
            $timeoutLogs = Join-Path $timeoutRoot 'logs'
            New-Item -ItemType Directory -Force -Path `
                $timeoutAppData, $timeoutLocalAppData, $timeoutTemp, `
                $timeoutEvidence, $timeoutLogs | Out-Null
            $env:APPDATA = $timeoutAppData
            $env:LOCALAPPDATA = $timeoutLocalAppData
            $env:RUNNER_TEMP = $timeoutTemp
            $env:TMPDIR = $timeoutTemp
            $env:TMP = $timeoutTemp
            $env:TEMP = $timeoutTemp
            $env:ND_TEST_INSTALLER_CONFIG = Join-Path $timeoutAppData 'NanoDictate\config.toml'
            $env:ND_TEST_INSTALLER_MARKER = ''
            $env:ND_TEST_INSTALLER_PARTIAL = ''
            $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
            $env:ND_TEST_INSTALLER_SUCCESS = '1'
            $env:ND_TEST_AUDIO_PROBE_MODE = ''
            $env:ND_TEST_AUDIO_ROUTE = $scenario.AudioRoute
            $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
            $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
            $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
            $env:ND_TEST_EDITOR_TABS = ''
            $env:ND_TEST_STARTUP_ENTRY_MODE = ''
            $env:ND_TEST_EDITOR_PHRASE = 'two words'
            $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
            $env:ND_TEST_HUD_IGNORE_RETURN = '1'
            $guardEventsPath = Join-Path $timeoutRoot 'guard-events.log'
            $env:ND_TEST_GUARD_EVENTS = $guardEventsPath
            $env:GITHUB_STEP_SUMMARY = ''
            $env:GITHUB_OUTPUT = ''
            & $pwshPath -NoProfile -File $harnessCopy `
                -Source candidate -InstallerPath $fakeInstaller `
                -PhraseText 'two words' -EvidenceDirectory $timeoutEvidence `
                -LogDirectory $timeoutLogs -ResultTimeoutSeconds 5 `
                *> (Join-Path $timeoutRoot 'harness.log')
            $timeoutExitCode = $LASTEXITCODE
            $env:ND_TEST_HUD_IGNORE_RETURN = ''
            $env:ND_TEST_GUARD_EVENTS = ''
            Assert-Equal "$($scenario.Name): harness reports partial verification" `
                $timeoutExitCode 2
            $guardEvents = if (Test-Path -LiteralPath $guardEventsPath -PathType Leaf) {
                @(Get-Content -LiteralPath $guardEventsPath)
            } else {
                @()
            }
            $escapeIndex = [Array]::IndexOf($guardEvents, 'escape')
            $disposeIndex = [Array]::IndexOf($guardEvents, 'dispose')
            Assert-True "$($scenario.Name): cancellation is sent before the guard is disposed" `
                ($escapeIndex -ge 0 -and $disposeIndex -ge 0 -and $escapeIndex -lt $disposeIndex) `
                "guard events: $($guardEvents -join ', ')"
            $timeoutEvidencePath = Join-Path $timeoutEvidence 'evidence.json'
            Assert-True "$($scenario.Name): harness writes evidence" `
                (Test-Path -LiteralPath $timeoutEvidencePath -PathType Leaf) 'evidence.json is missing'
            if (Test-Path -LiteralPath $timeoutEvidencePath -PathType Leaf) {
                $timeoutEvidenceJson = Get-Content -LiteralPath $timeoutEvidencePath -Raw | ConvertFrom-Json
                Assert-True "$($scenario.Name): evidence records the timed-out cancellation" `
                    (@($timeoutEvidenceJson.limitations |
                        Where-Object { $_ -match 'did not hide within 5 seconds' }).Count -eq 1) `
                    'the evidence does not record the stop-timeout cancellation'
                if ($scenario.ExpectInsertion) {
                    $timeoutInserted = @($timeoutEvidenceJson.segments |
                        Where-Object { $_.name -eq 'real STT phrase inserted in Notepad' })
                    Assert-True "$($scenario.Name): the timed-out run does not credit insertion" `
                        ($timeoutInserted.Count -eq 1 -and -not $timeoutInserted[0].observed) `
                        'a stop timeout must leave insertion unverified'
                }
            }
        }

        # A HUD observation failure must not dispose the guard. Cancellation
        # is sent while the guard is active and the guard is retained because
        # insertion completion is unknown.
        $waitThrowRoot = Join-Path $failureRoot ('wait-throw-' + [guid]::NewGuid().ToString('N'))
        $waitThrowAppData = Join-Path $waitThrowRoot 'appdata'
        $waitThrowLocalAppData = Join-Path $waitThrowRoot 'localappdata'
        $waitThrowTemp = Join-Path $waitThrowRoot 'temp'
        $waitThrowEvidence = Join-Path $waitThrowRoot 'evidence'
        $waitThrowLogs = Join-Path $waitThrowRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $waitThrowAppData, $waitThrowLocalAppData, $waitThrowTemp, `
            $waitThrowEvidence, $waitThrowLogs | Out-Null
        $env:APPDATA = $waitThrowAppData
        $env:LOCALAPPDATA = $waitThrowLocalAppData
        $env:RUNNER_TEMP = $waitThrowTemp
        $env:TMPDIR = $waitThrowTemp
        $env:TMP = $waitThrowTemp
        $env:TEMP = $waitThrowTemp
        $env:ND_TEST_INSTALLER_CONFIG = Join-Path $waitThrowAppData 'NanoDictate\config.toml'
        $env:ND_TEST_INSTALLER_MARKER = ''
        $env:ND_TEST_INSTALLER_PARTIAL = ''
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
        $env:ND_TEST_INSTALLER_SUCCESS = '1'
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_AUDIO_ROUTE = 'virtual'
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
        $env:ND_TEST_EDITOR_TABS = ''
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:ND_TEST_EDITOR_PHRASE = 'two words'
        $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
        $env:ND_TEST_HUD_IGNORE_RETURN = ''
        $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
        $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = ''
        $env:ND_TEST_HUD_WAIT_THROW = '1'
        $waitThrowEventsPath = Join-Path $waitThrowRoot 'guard-events.log'
        $env:ND_TEST_GUARD_EVENTS = $waitThrowEventsPath
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $waitThrowEvidence `
            -LogDirectory $waitThrowLogs -ResultTimeoutSeconds 5 `
            *> (Join-Path $waitThrowRoot 'harness.log')
        $waitThrowExitCode = $LASTEXITCODE
        $env:ND_TEST_HUD_WAIT_THROW = ''
        $env:ND_TEST_GUARD_EVENTS = ''
        Assert-Equal 'HUD wait failure: harness reports partial verification' `
            $waitThrowExitCode 2
        $waitThrowEvents = @(if (Test-Path -LiteralPath $waitThrowEventsPath -PathType Leaf) {
            Get-Content -LiteralPath $waitThrowEventsPath
        })
        Assert-True 'HUD wait failure: cancellation is sent while the guard is active' `
            ([Array]::IndexOf($waitThrowEvents, 'escape') -ge 0) `
            "guard events: $($waitThrowEvents -join ', ')"
        $waitThrowGuardIndex = [Array]::IndexOf($waitThrowEvents, 'guard-create')
        $waitThrowStopIndex = -1
        for ($index = $waitThrowGuardIndex + 1; $index -lt $waitThrowEvents.Count; $index++) {
            if ($waitThrowEvents[$index] -eq 'agent-stop') {
                $waitThrowStopIndex = $index
                break
            }
        }
        Assert-True 'HUD wait failure: the guard stays active until the agent is stopped' `
            ($waitThrowGuardIndex -ge 0 -and $waitThrowStopIndex -gt $waitThrowGuardIndex -and
                [Array]::IndexOf($waitThrowEvents, 'dispose') -gt $waitThrowStopIndex) `
            "guard events: $($waitThrowEvents -join ', ')"
        $waitThrowEvidencePath = Join-Path $waitThrowEvidence 'evidence.json'
        if (Test-Path -LiteralPath $waitThrowEvidencePath -PathType Leaf) {
            $waitThrowEvidenceJson = Get-Content -LiteralPath $waitThrowEvidencePath -Raw | ConvertFrom-Json
            Assert-True 'HUD wait failure: evidence records the unconfirmed stop' `
                (@($waitThrowEvidenceJson.limitations |
                    Where-Object { $_ -match 'HUD wait failed after the stop hotkey' }).Count -eq 1) `
                'the evidence does not record the HUD wait failure'
        } else {
            Fail 'HUD wait failure: harness writes evidence' 'evidence.json is missing'
        }

        # A separate agent process can outlive a failed graceful stop. The
        # harness must escalate to the kill-on-close job/hard termination, keep
        # the foreground guard active until the agent is confirmed gone, and
        # never dispose the guard while that independent process still runs.
        $unconfirmedRoot = Join-Path $failureRoot ('agent-unconfirmed-' + [guid]::NewGuid().ToString('N'))
        $unconfirmedAppData = Join-Path $unconfirmedRoot 'appdata'
        $unconfirmedLocalAppData = Join-Path $unconfirmedRoot 'localappdata'
        $unconfirmedTemp = Join-Path $unconfirmedRoot 'temp'
        $unconfirmedEvidence = Join-Path $unconfirmedRoot 'evidence'
        $unconfirmedLogs = Join-Path $unconfirmedRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $unconfirmedAppData, $unconfirmedLocalAppData, $unconfirmedTemp, `
            $unconfirmedEvidence, $unconfirmedLogs | Out-Null
        $unconfirmedAgent = Start-Process -FilePath $pwshPath `
            -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 120') -PassThru
        $env:APPDATA = $unconfirmedAppData
        $env:LOCALAPPDATA = $unconfirmedLocalAppData
        $env:RUNNER_TEMP = $unconfirmedTemp
        $env:TMPDIR = $unconfirmedTemp
        $env:TMP = $unconfirmedTemp
        $env:TEMP = $unconfirmedTemp
        $env:ND_TEST_INSTALLER_CONFIG = Join-Path $unconfirmedAppData 'NanoDictate\config.toml'
        $env:ND_TEST_INSTALLER_MARKER = ''
        $env:ND_TEST_INSTALLER_PARTIAL = ''
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
        $env:ND_TEST_INSTALLER_SUCCESS = '1'
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_AUDIO_ROUTE = 'virtual'
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
        $env:ND_TEST_EDITOR_TABS = ''
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:ND_TEST_EDITOR_PHRASE = 'two words'
        $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
        $env:ND_TEST_HUD_IGNORE_RETURN = ''
        $env:ND_TEST_HUD_WAIT_THROW = ''
        $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
        $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = ''
        $env:ND_TEST_AGENT_PID = [string]$unconfirmedAgent.Id
        $env:ND_TEST_AGENT_STOP_FAILS = '1'
        $unconfirmedEventsPath = Join-Path $unconfirmedRoot 'guard-events.log'
        $env:ND_TEST_GUARD_EVENTS = $unconfirmedEventsPath
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $unconfirmedEvidence `
            -LogDirectory $unconfirmedLogs *> (Join-Path $unconfirmedRoot 'harness.log')
        $unconfirmedExitCode = $LASTEXITCODE
        $env:ND_TEST_AGENT_PID = ''
        $env:ND_TEST_AGENT_STOP_FAILS = ''
        $env:ND_TEST_GUARD_EVENTS = ''
        $unconfirmedAgentStillRunning = $null -ne (Get-Process -Id $unconfirmedAgent.Id `
            -ErrorAction SilentlyContinue)
        $unconfirmedEvents = @(if (Test-Path -LiteralPath $unconfirmedEventsPath -PathType Leaf) {
            Get-Content -LiteralPath $unconfirmedEventsPath
        })
        Assert-Equal 'failed stop with separate agent: harness fails cleanup' `
            $unconfirmedExitCode 1
        Assert-True 'failed stop with separate agent: the independent agent is terminated' `
            (-not $unconfirmedAgentStillRunning) `
            "separate agent pid $($unconfirmedAgent.Id) is still running"
        Assert-True 'failed stop with separate agent: the guard is disposed only after the agent is gone' `
            ([Array]::IndexOf($unconfirmedEvents, 'guard-create') -ge 0 -and
                [Array]::IndexOf($unconfirmedEvents, 'dispose') -ge 0 -and
                [Array]::IndexOf($unconfirmedEvents, 'dispose-agent-alive') -lt 0) `
            "guard events: $($unconfirmedEvents -join ', ')"
        Assert-True 'failed stop with separate agent: the job is assigned and terminated' `
            ([Array]::IndexOf($unconfirmedEvents, 'job-create') -ge 0 -and
                [Array]::IndexOf($unconfirmedEvents, "job-assign:$($unconfirmedAgent.Id)") -ge 0 -and
                [Array]::IndexOf($unconfirmedEvents, 'job-terminate') -ge 0) `
            "guard events: $($unconfirmedEvents -join ', ')"
        $jobDisposeIndex = [Array]::IndexOf($unconfirmedEvents, 'job-dispose')
        $guardDisposeIndex = [Array]::IndexOf($unconfirmedEvents, 'dispose')
        Assert-True 'failed stop with separate agent: the job is closed before the guard is released' `
            ($jobDisposeIndex -ge 0 -and $guardDisposeIndex -gt $jobDisposeIndex) `
            "guard events: $($unconfirmedEvents -join ', ')"
        if ($unconfirmedAgentStillRunning) {
            Stop-Process -Id $unconfirmedAgent.Id -Force -ErrorAction SilentlyContinue
        }
        $unconfirmedEvidencePath = Join-Path $unconfirmedEvidence 'evidence.json'
        if (Test-Path -LiteralPath $unconfirmedEvidencePath -PathType Leaf) {
            $unconfirmedEvidenceJson = Get-Content -LiteralPath $unconfirmedEvidencePath -Raw | ConvertFrom-Json
            Assert-True 'failed stop with separate agent: evidence records the forced termination' `
                (@($unconfirmedEvidenceJson.limitations |
                    Where-Object { $_ -match 'force-terminated before the foreground guard was released' }).Count -eq 1) `
                'the evidence does not record the forced agent termination'
        } else {
            Fail 'failed stop with separate agent: harness writes evidence' 'evidence.json is missing'
        }

        # A delayed insertion can start only after the HUD has hidden and the
        # injected-input stream has already been quiet, including before its
        # first event. Simulate that late insertion during the editor read and
        # prove the guard is still active: it may only be disposed after the
        # launched agent has been stopped.
        $resumeRoot = Join-Path $failureRoot ('insertion-resume-' + [guid]::NewGuid().ToString('N'))
        $resumeAppData = Join-Path $resumeRoot 'appdata'
        $resumeLocalAppData = Join-Path $resumeRoot 'localappdata'
        $resumeTemp = Join-Path $resumeRoot 'temp'
        $resumeEvidence = Join-Path $resumeRoot 'evidence'
        $resumeLogs = Join-Path $resumeRoot 'logs'
        New-Item -ItemType Directory -Force -Path `
            $resumeAppData, $resumeLocalAppData, $resumeTemp, `
            $resumeEvidence, $resumeLogs | Out-Null
        $env:APPDATA = $resumeAppData
        $env:LOCALAPPDATA = $resumeLocalAppData
        $env:RUNNER_TEMP = $resumeTemp
        $env:TMPDIR = $resumeTemp
        $env:TMP = $resumeTemp
        $env:TEMP = $resumeTemp
        $env:ND_TEST_INSTALLER_CONFIG = Join-Path $resumeAppData 'NanoDictate\config.toml'
        $env:ND_TEST_INSTALLER_MARKER = ''
        $env:ND_TEST_INSTALLER_PARTIAL = ''
        $env:ND_TEST_INSTALLER_PARTIAL_MARKER = ''
        $env:ND_TEST_INSTALLER_SUCCESS = '1'
        $env:ND_TEST_AUDIO_PROBE_MODE = ''
        $env:ND_TEST_AUDIO_ROUTE = 'virtual'
        $env:ND_TEST_REGISTERED_INSTALL_LOCATION = ''
        $env:ND_TEST_REGISTERED_INSTALL_ERROR_MARKER = ''
        $env:ND_TEST_EXTRA_DESKTOP_WINDOW = ''
        $env:ND_TEST_EDITOR_TABS = ''
        $env:ND_TEST_STARTUP_ENTRY_MODE = ''
        $env:ND_TEST_EDITOR_PHRASE = 'two words'
        $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
        $env:ND_TEST_HUD_IGNORE_RETURN = ''
        $env:ND_TEST_HUD_WAIT_THROW = ''
        # No injected input has been observed yet: the quiet interval starts
        # before the delayed insertion's first event.
        $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
        $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = '1'
        $resumeEventsPath = Join-Path $resumeRoot 'guard-events.log'
        $env:ND_TEST_GUARD_EVENTS = $resumeEventsPath
        $env:GITHUB_STEP_SUMMARY = ''
        $env:GITHUB_OUTPUT = ''
        & $pwshPath -NoProfile -File $harnessCopy `
            -Source candidate -InstallerPath $fakeInstaller `
            -PhraseText 'two words' -EvidenceDirectory $resumeEvidence `
            -LogDirectory $resumeLogs -ResultTimeoutSeconds 5 `
            *> (Join-Path $resumeRoot 'harness.log')
        $resumeExitCode = $LASTEXITCODE
        $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
        $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = ''
        $env:ND_TEST_GUARD_EVENTS = ''
        Assert-Equal 'delayed insertion: harness still reports full verification' `
            $resumeExitCode 0
        $resumeEvents = @(if (Test-Path -LiteralPath $resumeEventsPath -PathType Leaf) {
            Get-Content -LiteralPath $resumeEventsPath
        })
        $resumeGuardIndex = [Array]::IndexOf($resumeEvents, 'guard-create')
        $resumeInsertionIndex = [Array]::IndexOf($resumeEvents, 'insertion-resumed-after-quiet')
        $resumeStopIndex = -1
        for ($index = $resumeGuardIndex + 1; $index -lt $resumeEvents.Count; $index++) {
            if ($resumeEvents[$index] -eq 'agent-stop') {
                $resumeStopIndex = $index
                break
            }
        }
        $resumeDisposeIndex = [Array]::IndexOf($resumeEvents, 'dispose')
        Assert-True 'delayed insertion: the quiet interval ends before the first insertion event' `
            ($resumeGuardIndex -ge 0 -and $resumeInsertionIndex -gt $resumeGuardIndex) `
            "guard events: $($resumeEvents -join ', ')"
        Assert-True 'delayed insertion: the guard is not disposed when the delayed insertion resumes' `
            ($resumeDisposeIndex -gt $resumeInsertionIndex) `
            "guard events: $($resumeEvents -join ', ')"
        Assert-True 'delayed insertion: the guard is disposed only after the agent stops' `
            ($resumeStopIndex -gt $resumeInsertionIndex -and $resumeDisposeIndex -gt $resumeStopIndex) `
            "guard events: $($resumeEvents -join ', ')"
        $resumeEvidencePath = Join-Path $resumeEvidence 'evidence.json'
        if (Test-Path -LiteralPath $resumeEvidencePath -PathType Leaf) {
            $resumeEvidenceJson = Get-Content -LiteralPath $resumeEvidencePath -Raw | ConvertFrom-Json
            $resumeInserted = @($resumeEvidenceJson.segments |
                Where-Object { $_.name -eq 'real STT phrase inserted in Notepad' })
            Assert-True 'delayed insertion: the protected insertion is still credited' `
                ($resumeInserted.Count -eq 1 -and $resumeInserted[0].observed) `
                'a delayed insertion protected by the retained guard should be credited'
        } else {
            Fail 'delayed insertion: harness writes evidence' 'evidence.json is missing'
        }

        $env:ND_TEST_AUDIO_ROUTE = ''
        $env:ND_TEST_GUARD_LOST_AT_COMPLETION = ''
        $env:ND_TEST_GUARD_INACTIVE_BEFORE_RETURN = ''
        $env:ND_TEST_GUARD_HOOK_FAILURE = ''
        $env:ND_TEST_GUARD_LOCK_FAILURE = ''
        $env:ND_TEST_GUARD_UNLOCK_FAILURE = ''
        $env:ND_TEST_EDITOR_PHRASE = ''
        $env:ND_TEST_HUD_IGNORE_RETURN = ''
        $env:ND_TEST_GUARD_EVENTS = ''
        $env:ND_TEST_HUD_WAIT_THROW = ''
        $env:ND_TEST_GUARD_INSERTION_ACTIVE = ''
        $env:ND_TEST_GUARD_RESUME_AFTER_QUIET = ''
        $env:ND_TEST_AGENT_PID = ''
        $env:ND_TEST_AGENT_STOP_FAILS = ''
        $env:ND_TEST_INPUT_DESKTOP_UNAVAILABLE = ''
    } finally {
        foreach ($name in $savedEnvironment.Keys) {
            if ($null -eq $savedEnvironment[$name]) {
                Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
            } else {
                Set-Item -Path "Env:$name" -Value $savedEnvironment[$name]
            }
        }
    }
} finally {
    Remove-Item -LiteralPath $configRestoreRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Assert-Contains 'harness verifies the test-owned editor before activation' `
    $harness 'test-owned editor tab active before activation'
Assert-Match 'harness verifies the test tab after collecting the HUD baseline' `
    $harness '(?s)\$hudBaseline = @\(Get-RealDictationHudBaseline.*?\$activationStillReady = Test-RealDictationActiveEditorWindow'
Assert-Match 'harness aborts instead of sending Double-Alt when the test tab changed' `
    $harness "(?s)\`$activationStillReady = Test-RealDictationActiveEditorWindow.*?if \(-not \`$activationStillReady\) \{\s*throw 'Refusing to send Double-Alt:.*?\}\s*Send-RealDictationDoubleAlt"
Assert-Contains 'harness rechecks the capture route at activation' $harness '$routeReachableAtActivation'
Assert-Contains 'harness separates rendering from capture evidence' `
    $harness 'rendering alone is not evidence of capture'
Assert-Contains 'harness withholds editor text when ownership fails' `
    $harness 'editor text withheld because document ownership failed'
Assert-NotContains 'harness never captures the desktop' $harness '-Kind desktop'
Assert-Contains 'harness resolves scratch staging outside uploaded evidence' `
    $harness '$tempRoot = Resolve-RealDictationScratchDirectory -ExcludedDirectory @($EvidenceDirectory, $LogDirectory)'
Assert-Contains 'harness falls back to the system temp path when RUNNER_TEMP is absent' `
    $harness 'if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }'
Assert-NotContains 'harness never stages local temp inside the evidence directory' `
    $harness "Join-Path `$EvidenceDirectory '.tmp'"
Assert-Match 'harness stages screenshots outside the uploaded evidence directory' `
    $harness '(?s)\$capturePath = Join-Path \$tempRoot.*?Save-RealDictationScreenshot -Kind \$Kind -Handle \$Handle -Path \$capturePath'
Assert-Match 'harness discards screen-region fallback captures' `
    $harness "(?s)elseif \(\`$result\.Saved -and \`$result\.NonBlankPixels -gt 0\) \{.*?Remove-Item -LiteralPath \`$result\.Path.*?was discarded"
Assert-Contains 'harness publishes only verified window screenshots' `
    $harness 'Move-Item -LiteralPath $result.Path -Destination $path -Force -ErrorAction Stop'
Assert-Match 'harness records a failed screenshot publication instead of aborting' `
    $harness "(?s)Move-Item -LiteralPath \`$result\.Path.*?catch \{.*?could not be published as evidence"
Assert-NotContains 'harness never adds a screen-region fallback to evidence' `
    $harness "Add-EvidenceFile `$result.Path"
Assert-Contains 'harness uninstalls only an installation it created' $harness '$installationOwned'
Assert-Contains 'harness refuses a pre-existing local installation' `
    $harness 'pre-existing NanoDictate installation exists'
Assert-Contains 'harness bounds release requests with deadlines' $harness '-TimeoutSec'
Assert-Contains 'harness scopes HUD probes to the launched agent' $harness 'AgentProcessIds'
Assert-Contains 'harness only credits a HUD when the baseline was hidden' `
    $harness 'Test-RealDictationHudChanged -Window $window -Baseline $Baseline'
Assert-Contains 'harness records the HUD phase in its activation baseline' `
    $harness 'Phase = Get-RealDictationHudPhase -Window $window'
Assert-Contains 'harness classifies observed HUD phases through the shared helper' `
    $harness 'Get-RealDictationHudPhase -Window $observation'

$module = Read-Text 'scripts/windows-real-dictation.psm1'
Assert-Contains 'module exposes the three-status verdict' $module "FULL E2E VERIFIED"
Assert-Contains 'module exposes the blocked status' $module 'NOT VERIFIED / HOSTED RUNNER BLOCKED'
Assert-Contains 'module keeps a specific no-cable reason' $module 'no active virtual capture endpoint is installed on this runner'
Assert-Contains 'module does not mock the product' $module 'Nothing here mocks a transcript'
Assert-Contains 'module synthesizes the phrase as 16 kHz 16-bit mono PCM' $module '$stream.Format.Type = 18'
Assert-Match 'module sets the PCM format before opening the WAV stream' `
    $module '(?s)\$stream\.Format\.Type = 18.*?\$stream\.Open\('
Assert-Contains 'module accepts only capture and render default flows' `
    $module '[ValidateSet(''capture'', ''render'')][string]$DefaultFlow'
Assert-Contains 'module requires a usable render id for a reachable route' `
    $module '$pairedRenderUsable'
Assert-Contains 'module distinguishes an unreadable startup entry from an absent one' `
    $module 'Get-RealDictationStartupEntry'
Assert-Contains 'module confirms startup absence from enumerated value names' `
    $module '$key.GetValueNames()'
Assert-Contains 'module distinguishes an unreadable uninstall registration from a missing one' `
    $module 'Could not read the NanoDictate uninstall registration'
Assert-Contains 'module opens uninstall keys with errors enabled' `
    $module '$null = Get-Item -LiteralPath $keyPath -ErrorAction Stop'
Assert-Contains 'module reads uninstall properties with errors enabled' `
    $module '$properties = Get-ItemProperty -LiteralPath $keyPath -ErrorAction Stop'
Assert-NotContains 'module no longer swallows uninstall registration read errors' `
    $module 'Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue'
Assert-Contains 'module exposes desktop-window enumeration for isolation checks' `
    $module 'function Get-RealDictationDesktopWindow'
Assert-Contains 'module inspects editor tabs before transcription' `
    $module 'function Get-RealDictationEditorTabInfo'
Assert-Contains 'module classifies a single-document editor as isolated' `
    $module 'function Test-RealDictationEditorTabsIsolated'
Assert-Contains 'module exposes the event-driven foreground guard' `
    $module 'function New-RealDictationForegroundGuard'
$tabHelper = Read-Text 'scripts/windows-real-dictation-tabs.ps1'
Assert-Contains 'tab helper inspects the editor window through UI Automation' `
    $tabHelper 'AutomationElement]::FromHandle'
Assert-Contains 'tab helper reports tab containers and tab items' `
    $tabHelper 'TabContainerCount'
Assert-Contains 'tab helper fails closed when UI Automation cannot inspect the window' `
    $tabHelper 'Success = $false'
$tabHelperTokens = $null
$tabHelperParseErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repoRoot 'scripts/windows-real-dictation-tabs.ps1'),
    [ref]$tabHelperTokens, [ref]$tabHelperParseErrors)
Assert-True 'tab helper parses without syntax errors' ($tabHelperParseErrors.Count -eq 0) `
    ($tabHelperParseErrors -join '; ')

$interop = Read-Text 'scripts/windows-real-dictation-interop.cs'
Assert-Contains 'interop injects real keyboard input' $interop 'SendInput(1, new[] { input }'
Assert-Contains 'interop sizes the x64 INPUT union' $interop 'private struct MouseInput'
Assert-Match 'interop sizes PROPVARIANT for the native x64 layout' `
    $interop '(?s)StructLayout\(LayoutKind\.Explicit, Size = 24\).*?struct PropVariant'
Assert-Contains 'interop renders into a real WASAPI endpoint' $interop 'PlayWavToDevice'
Assert-Contains 'interop probes the interactive desktop' $interop 'OpenInputDesktop'
Assert-Contains 'interop reads classic editor text with a bounded WM_GETTEXT' $interop 'SendMessageTimeout'
Assert-Contains 'interop bounds PrintWindow capture' $interop 'TryPrintWindowPixels'
Assert-Contains 'interop reports screen-region captures separately' $interop 'Method = "screen-region"'
Assert-Contains 'interop marks only PrintWindow captures as window evidence' `
    $interop 'WindowEvidence = true'
Assert-Contains 'interop enforces a playback deadline' $interop 'playbackBudgetMilliseconds'
Assert-Contains 'interop rejects overlong WAV input' $interop 'MaxPlaybackSeconds'
Assert-Contains 'interop rejects WAVs without complete PCM frames' $interop 'dataLength % bytesPerFrame'
Assert-Match 'interop checks the default-endpoint HRESULT before absence' `
    $interop '(?s)GetDefaultAudioEndpoint\(ParseFlow\(flow\), ParseRole\(role\), out device\);\s*if \(hr == ElementNotFound\)\s*\{\s*return null;\s*\}.*?ThrowIfFailed'
Assert-Match 'interop checks the enumeration HRESULT before absence' `
    $interop '(?s)EnumAudioEndpoints\(flow, StateAll, out collection\);\s*if \(hr == ElementNotFound\)\s*\{\s*return;\s*\}\s*ThrowIfFailed'
Assert-Contains 'interop restores the target window asynchronously' `
    $interop 'ShowWindowAsync(target, SwRestore)'
Assert-NotContains 'interop never blocks on synchronous ShowWindow' `
    $interop 'ShowWindow(target, SwRestore)'
Assert-Contains 'interop bounds the focus retry with the worker join' $interop 'worker.Join(budget)'
Assert-Contains 'interop shares the focus deadline with the retry worker' `
    $interop 'long deadlineMilliseconds = budget;'
Assert-Match 'interop rechecks the focus deadline after AttachThreadInput' `
    $interop '(?s)attached = true;.*?stopwatch\.ElapsedMilliseconds >= deadlineMilliseconds.*?BringWindowToTop\(target\);'
Assert-Contains 'interop detaches the focus worker input queue in finally' `
    $interop 'if (attached)'
Assert-Contains 'interop drains the render buffer before crediting playback' `
    $interop 'frames remain queued'
Assert-Contains 'interop installs a foreground/title WinEvent hook' `
    $interop 'SetWinEventHook'
Assert-Contains 'interop watches foreground changes for the guard' `
    $interop 'EventSystemForeground'
Assert-Contains 'interop watches title changes for the guard' `
    $interop 'EventObjectNameChange'
Assert-Contains 'interop cancels dictation on the guard event thread' `
    $interop 'Native.SendEscapeKey()'
Assert-Contains 'interop installs a low-level keyboard hook for insertion isolation' `
    $interop 'SetWindowsHookEx'
Assert-Contains 'interop uses the low-level keyboard hook type' `
    $interop 'WhKeyboardLl'
Assert-Contains 'interop filters only injected insertion input' `
    $interop 'LlkhfInjected'
Assert-Contains 'interop lets the Escape cancellation through the insertion filter' `
    $interop 'Native.VkEscape'
Assert-Contains 'interop exposes the last injected input as diagnostics only' `
    $interop 'LastInjectedInputMilliseconds'
Assert-Contains 'interop records every injected keyboard event' `
    $interop 'Interlocked.Exchange(ref _lastInjectedInputMilliseconds, Environment.TickCount64)'
Assert-Contains 'interop discards injected input when the target is no longer active' `
    $interop 'return new IntPtr(1);'
Assert-Contains 'interop probes the low-level keyboard hook for silent removal' `
    $interop 'VerifyKeyboardHook'
Assert-Contains 'interop can model a hook removed during provider completion' `
    $interop 'SimulateKeyboardHookLossForTest'
Assert-Contains 'interop rejects a probe after its real keyboard hook is gone' `
    $interop 'if (_keyboardHook == IntPtr.Zero)'
Assert-Contains 'interop uses a harmless untranslated key for the hook probe' `
    $interop 'VkF24'
Assert-Contains 'interop acknowledges the injected hook probe from the callback' `
    $interop 'ProbeExtraInfoBase'
Assert-Contains 'interop removes the insertion filter when the guard is disposed' `
    $interop 'UnhookWindowsHookEx'
Assert-Contains 'interop holds a foreground lock during provider completion' `
    $interop 'LockSetForegroundWindow'
Assert-Contains 'interop uses the foreground-lock code' `
    $interop 'LsfwLock'
Assert-Contains 'interop exposes whether the foreground lock is held' `
    $interop 'ForegroundLocked'
Assert-Contains 'interop releases the foreground lock after the input filter is removed' `
    $interop 'Native.UnlockForegroundWindow()'
Assert-Contains 'interop enumerates all visible desktop windows' `
    $interop 'FindDesktopWindows'
Assert-Contains 'interop creates a kill-on-close job object for launched agents' `
    $interop 'JobObjectLimitKillOnJobClose'
Assert-Contains 'interop assigns launched processes to the job object' `
    $interop 'AssignProcessToJobObject'
Assert-Contains 'interop terminates the launched-agent job' `
    $interop 'TerminateJobObject'
Assert-Contains 'module exposes the launched-agent job boundary' `
    (Read-Text 'scripts/windows-real-dictation.psm1') 'New-RealDictationAgentJob'
Assert-Contains 'harness isolates the launched agent in the job boundary' `
    $harness '$agentJob = New-RealDictationAgentJob'
Assert-Contains 'harness assigns the launched agent to the job' `
    $harness '$agentJob.Assign($agentProcessId)'
Assert-Contains 'harness terminates the job before releasing the guard' `
    $harness '$agentJob.Terminate()'

$realContract = Read-Text 'scripts/test-windows-real-dictation.ps1'
Assert-Match 'real forced-termination test acquires the guard before creating the second target' `
    $realContract '(?s)\$terminationHolder = Start-Process.*?\$terminationReady = Test-Path.*?\$terminationTarget = Start-Process'
Assert-Contains 'real forced-termination test publishes the target after the guard owns the lock' `
    $realContract 'Set-Content -LiteralPath $terminationTargetHandleFile'
Assert-Contains 'real forced-termination child attempts input while the holder is alive' `
    $realContract '"$phase-input:$($stopwatch.ElapsedTicks)'
Assert-Contains 'real forced-termination test records attempts after the holder exits' `
    $realContract '"$phase`:$($stopwatch.ElapsedTicks)'

$validation = Read-Text 'windows/VALIDATION.md'
Assert-Contains 'validation documents the opt-in workflow' $validation 'windows-real-dictation.yml'
Assert-Contains 'validation uses the accepted status vocabulary' $validation 'FULL E2E VERIFIED'
Assert-Contains 'validation names the unverified state' $validation 'NOT VERIFIED'
Assert-Match 'validation states the current hosted evidence status' $validation 'no hosted real-dictation qualification run\s+has been observed'
Assert-Contains 'validation records the default-branch dispatch blocker' $validation 'not found on the default branch'
Assert-Contains 'validation does not call the registration blocker a runner limitation' $validation 'workflow-registration blocker'
Assert-Contains 'validation documents the real hook-loss contract check' `
    $validation 'silently removed hook during provider completion'
Assert-Contains 'validation documents the sampled forced-termination guard check' `
    $validation 'sampled attempts'
Assert-Contains 'validation documents that the forced-termination guard is gone' `
    $validation 'guard is gone.'
Assert-NotContains 'validation does not claim a passed hosted dictation run' $validation 'FULL E2E VERIFIED on'

Write-Host ''
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
