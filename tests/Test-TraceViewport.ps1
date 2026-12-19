#Requires -Version 7.6
# Run on a connected Windows desktop with Windows App Runtime installed. The demo generates local events only.
[CmdletBinding()]
param([string]$Executable = "$PSScriptRoot/../target/release/SignBouncer.exe")

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$element = [Windows.Automation.AutomationElement]
$children = [Windows.Automation.TreeScope]::Children
$descendants = [Windows.Automation.TreeScope]::Descendants
$proc = Start-Process -FilePath (Resolve-Path -LiteralPath $Executable).Path -ArgumentList '--demo','--page','trace' -PassThru -WindowStyle Hidden

function Await($Condition, [string]$Failure) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($proc.HasExited) { throw "Demo exited during the UI test ($($proc.ExitCode))." }
        try { $value = & $Condition; if ($value) { return $value } }
        catch [Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 60
    } while ($timer.Elapsed.TotalSeconds -lt 8)
    throw $Failure
}

function By($Property, $Value) { [Windows.Automation.PropertyCondition]::new($Property, $Value) }
function Find-Id([string]$Id) { $window.FindFirst($descendants, (By $element::AutomationIdProperty $Id)) }
function Find-Name([string]$Name) { $window.FindFirst($descendants, (By $element::NameProperty $Name)) }
function Get-TracePresenter {
    # WinUI exposes the inner presenter, while the theme selector owns another presenter with the same ID.
    $presenters = $window.FindAll($descendants, (By $element::AutomationIdProperty 'PART_ScrollPresenter'))
    foreach ($presenter in $presenters) {
        $texts = $presenter.FindAll($descendants, (By $element::ClassNameProperty 'TextBlock'))
        if ($texts | Where-Object { $_.Current.Name -match '^\d{4}-\d{2}-\d{2} \d{1,2}:\d{2}:\d{2}( [AP]M)?$' } | Select-Object -First 1) {
            return $presenter
        }
    }
}
function Get-Viewport {
    $presenter = Get-TracePresenter
    if ($presenter) { $presenter.GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern) }
}
function Is-Bottom {
    $scroll = Get-Viewport
    $scroll -and $scroll.Current.VerticallyScrollable -and $scroll.Current.VerticalScrollPercent -ge 99.9
}
function Scroll-To([int]$Percent) {
    # An append can remeasure the native repeater between the requested offset and the ScrollPattern readback.
    $null = Await {
        $scroll = Get-Viewport
        if (!$scroll) { return $false }
        if ([Math]::Abs($scroll.Current.VerticalScrollPercent - $Percent) -le 0.1) { return $true }
        $scroll.SetScrollPercent(-1, $Percent)
        return $false
    } "Could not scroll to $Percent percent."
}
function Click([string]$Name) {
    $button = Await { Find-Name $Name } "Missing $Name button."
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Latest-Message {
    $presenter = Get-TracePresenter
    if ($presenter) {
        $rows = $presenter.FindAll($descendants, (By $element::ClassNameProperty 'TextBlock'))
        if ($rows.Count) { $rows[-1].Current.Name }
    }
}
function Choose-Filter([string]$Name) {
    $choice = Await {
        $combo = Find-Id 'trace-filter'
        if (!$combo) { return }
        $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        if ($expand.Current.ExpandCollapseState -eq [Windows.Automation.ExpandCollapseState]::Collapsed) { $expand.Expand() }
        $items = $window.FindAll($descendants, (By $element::NameProperty $Name))
        $items | Where-Object { $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem -and !$_.Current.IsOffscreen } | Select-Object -First 1
    } "Missing $Name filter option."
    $choice.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}

try {
    $window = Await {
        $element::RootElement.FindAll($children, (By $element::ProcessIdProperty $proc.Id)) |
            Where-Object { $_.Current.ClassName -ceq 'WinUIDesktopWin32WindowClass' -and $_.Current.Name -like 'SignBouncer * — Demo*' } |
            Select-Object -First 1
    } 'Demo window did not open.'
    $null = Await { (Is-Bottom) -and (Latest-Message) -ceq 'Updated the sample coordinator and this PC.' } 'Opening Trace did not show the automatic update completing as its newest event.'

    Click 'Pause listening'
    $null = Await { (Is-Bottom) -and (Latest-Message) -ceq 'Paused automatic refresh.' } 'Trace did not follow an append at the bottom.'
    Click 'Resume listening'
    $null = Await { (Is-Bottom) -and (Latest-Message) -ceq 'Started listening for requests.' } 'Trace stopped following the next append.'

    Scroll-To 0
    $first = Find-Name 'Connected to GitHub as release-operator.'
    $initialTop = $first.Current.BoundingRectangle.Top
    $text = $first.GetCurrentPattern([Windows.Automation.TextPattern]::Pattern)
    $text.DocumentRange.Select()
    Click 'Pause listening'
    $null = Await { Find-Name 'Resume listening' } 'Pause did not append an event.'
    if ([Math]::Abs($first.Current.BoundingRectangle.Top - $initialTop) -gt 2 -or
        $text.GetSelection()[0].GetText(-1) -cne 'Connected to GitHub as release-operator.') {
        throw 'Appending while reading moved the viewport or lost the selected text.'
    }
    Scroll-To 100
    Click 'Resume listening'
    $null = Await { (Is-Bottom) -and (Latest-Message) -ceq 'Started listening for requests.' } 'Returning to the bottom did not resume following.'

    Choose-Filter 'northstar-labs/signing · northstar-labs/relay · run 7798 · attempt 1'
    $null = Await { (Latest-Message) -ceq 'GitHub verified the signed installer. Relay Agent 1.8.1 completed.' } 'Filtering did not show the selected job in order.'
    Choose-Filter 'All session events'
    $null = Await { (Is-Bottom) -and (Latest-Message) -ceq 'Started listening for requests.' } 'Returning to the session trace did not open at the newest event.'
    Write-Host 'Native Trace opens at the bottom, follows appends, preserves a scrolled selection and follows again after returning to the bottom.'
} finally {
    if (!$proc.HasExited) { $proc.Kill(); $proc.WaitForExit() }
    $proc.Dispose()
}
