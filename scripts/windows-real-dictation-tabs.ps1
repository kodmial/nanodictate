#Requires -Version 5.1
<#
.SYNOPSIS
  Reports the tab structure of the real-dictation test editor window.

.DESCRIPTION
  Runs under Windows PowerShell because System.Windows.Automation is part of
  the .NET Framework/Windows Desktop runtime, not the PowerShell 7 runtime used
  by the qualification harness. The harness calls this helper to prove that the
  editor window exposes only this run's document before it asks the product to
  request transcription. A window with several tabs would let an unrelated
  document receive the provider result.

  The helper always writes one JSON object to stdout. When UI Automation cannot
  inspect the window it reports Success=false so the harness can fail closed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][long]$Handle
)

$ErrorActionPreference = 'Stop'
try {
    if ($Handle -le 0) {
        throw 'A positive editor window handle is required.'
    }
    Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
    Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
    $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Handle)
    if ($null -eq $root) {
        throw 'UI Automation could not attach to the editor window.'
    }

    $tabCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Tab)
    $tabItemCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::TabItem)
    $tabContainers = $root.FindAll(
        [System.Windows.Automation.TreeScope]::Descendants, $tabCondition)
    $tabItems = $root.FindAll(
        [System.Windows.Automation.TreeScope]::Descendants, $tabItemCondition)
    $names = @()
    for ($index = 0; $index -lt $tabItems.Count; $index++) {
        $names += [string]$tabItems.Item($index).Current.Name
    }

    [pscustomobject]@{
        Success = $true
        TabContainerCount = [int]$tabContainers.Count
        TabItemCount = [int]$tabItems.Count
        TabNames = @($names)
        Error = $null
    } | ConvertTo-Json -Compress -Depth 4
} catch {
    [pscustomobject]@{
        Success = $false
        TabContainerCount = -1
        TabItemCount = -1
        TabNames = @()
        Error = $_.Exception.Message
    } | ConvertTo-Json -Compress -Depth 4
}
