#Requires -Version 7.6
[CmdletBinding(DefaultParameterSetName = 'Capture')]
param(
    [Parameter(ParameterSetName = 'Capture')]
    [string]$Executable = "$PSScriptRoot/../target/release/SignBouncer.exe",
    [Parameter(ParameterSetName = 'Capture')]
    [string]$OutputDirectory = "$PSScriptRoot/../docs/screenshots",
    [Parameter(ParameterSetName = 'Capture')]
    [ValidateRange(96,480)][int]$ExpectedDpi = 96,
    [Parameter(ParameterSetName = 'Capture')]
    [switch]$CheckLayout,
    [Parameter(Mandatory, ParameterSetName = 'Worker', DontShow)]
    [string]$WorkerConfig
)

$ErrorActionPreference = 'Stop'
Add-Type -Path (Join-Path $PSScriptRoot 'DemoCapture.cs')
$scenes = 'waiting','projects','signing-progress','queue-certificate'

if ($PSCmdlet.ParameterSetName -eq 'Capture') {
    $executablePath = (Resolve-Path -LiteralPath $Executable).Path
    $stage = [IO.Directory]::CreateTempSubdirectory('signbouncer-demo-').FullName
    $config = Join-Path $stage 'capture.json'
    try {
        @{exe=$executablePath; dpi=$ExpectedDpi; layout=[bool]$CheckLayout} |
            ConvertTo-Json | Set-Content -LiteralPath $config
        $exitCode = [DemoCapture]::RunIsolated((Get-Process -Id $PID).Path, $PSCommandPath, $config)
        if ($exitCode) {
            $reason = Get-Content -LiteralPath (Join-Path $stage 'error.txt') -Raw -ErrorAction SilentlyContinue
            throw "Demo screenshot worker exited with code $exitCode. $reason"
        }
        $outputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
        $out = [IO.Directory]::CreateDirectory($outputPath).FullName
        foreach ($scene in $scenes) {
            [IO.File]::Copy((Join-Path $stage "$scene.png"), (Join-Path $out "$scene.png"), $true)
        }
        Write-Host "Saved four SignBouncer demo screenshots to $out at $ExpectedDpi DPI."
    } finally {
        foreach ($file in @('capture.json','error.txt') + @($scenes | ForEach-Object { "$_.png" })) {
            [IO.File]::Delete((Join-Path $stage $file))
        }
        [IO.Directory]::Delete($stage)
    }
    return
}

$stage = Split-Path -LiteralPath $WorkerConfig
function Wait-For($Test, [string]$Failure) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($app.HasExited) { throw "The $scene demo exited before capture." }
        try { $value = & $Test; if ($value) { return $value } }
        catch [Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 70
    } while ($timer.Elapsed.TotalSeconds -lt 12)
    throw "$scene - $Failure"
}

function Find-Control($Property, $Value) {
    $window.FindFirst([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.PropertyCondition]::new($Property, $Value))
}

function Set-ClientSize([int]$Width, [int]$Height) {
    [DemoCapture]::SetClientSize($hwnd, $Width, $Height)
    $null = Wait-For {
        $client = [DemoCapture]::ClientBounds($hwnd)
        $client.Width -eq [Math]::Round($Width * $dpi / 96) -and
            $client.Height -eq [Math]::Round($Height * $dpi / 96)
    } "Could not size the client area to $Width × $Height DIPs."
}

function Check-Sidebar([int]$Height) {
    Set-ClientSize 830 $Height
    # Wait for WinUI to remeasure after Win32 applied the size.
    $null = Wait-For {
        $pane = Find-Control $element::AutomationIdProperty 'sidebar-scroll'
        $pane -and [Math]::Abs($pane.Current.BoundingRectangle.Height - $Height * $dpi / 96) -le 2
    } 'Sidebar did not resize.'
    $ids = 'nav-waiting','nav-setup','open-app-release','signing-key-status','sidebar-worker-name','app-version','theme-selector'
    foreach ($id in $ids) {
        $null = Wait-For {
            $control = Find-Control $element::AutomationIdProperty $id
            if (!$control -or $control.Current.IsOffscreen) { return }
            $bounds = $control.Current.BoundingRectangle
            $pane = (Find-Control $element::AutomationIdProperty 'sidebar-scroll').Current.BoundingRectangle
            $bounds.Width -gt 0 -and $bounds.Height -gt 0 -and
                $bounds.Top -ge $pane.Top - 1 -and $bounds.Bottom -le $pane.Bottom + 1 -and
                $bounds.Left -ge $pane.Left - 1 -and $bounds.Right -le $pane.Right + 1
        } "Sidebar control '$id' was clipped at 830 × $Height."
    }
}

function Check-ThemeSelector([string]$Style) {
    Add-Type -AssemblyName PresentationFramework
    $highContrast = [System.Windows.SystemParameters]::HighContrast
    $navy = [Drawing.Color]::FromArgb(23, 37, 47).ToArgb()
    $mint = [Drawing.Color]::FromArgb(143, 229, 197).ToArgb()
    $buttonNavy = [Drawing.Color]::FromArgb(38, 53, 63).ToArgb()
    foreach ($choice in 'light','system','dark') {
        $id = "theme-$choice"
        $item = Find-Control $element::AutomationIdProperty $id
        $pattern = [Windows.Automation.SelectionItemPattern]::Pattern
        $item.GetCurrentPattern($pattern).Select()
        $null = Wait-For {
            $fresh = Find-Control $element::AutomationIdProperty $id
            $fresh -and $fresh.GetCurrentPattern($pattern).Current.IsSelected
        } "The $Style theme selector did not select $choice."
        if ($highContrast) { continue }  # Windows supplies the contrast palette.

        # Selection changes before the compositor paints. Sample inside the two empty gutters.
        Start-Sleep -Milliseconds 200
        $null = Wait-For {
            $pane = (Find-Control $element::AutomationIdProperty 'sidebar-scroll').Current.BoundingRectangle
            $frame = [DemoCapture]::FrameBounds($hwnd)
            $inset = [Math]::Round(5 * $dpi / 96)
            $y = [Math]::Round($pane.Top - $frame.Top + 24 * $dpi / 96)
            $image = Get-WindowImage
            try {
                $sidebar = $image.GetPixel([Math]::Round($pane.Left - $frame.Left + $inset), $y)
                $page = $image.GetPixel([Math]::Round($pane.Right - $frame.Left + $inset), $y)
                if (($choice -eq 'light' -and $page.GetBrightness() -le 0.6) -or
                    ($choice -eq 'dark' -and $page.GetBrightness() -ge 0.4)) { return $false }
                if ($Style -eq 'Windows') {
                    return $sidebar.ToArgb() -ne $navy -and
                        [Math]::Abs($sidebar.GetBrightness() - $page.GetBrightness()) -lt 0.2
                }
                $option = (Find-Control $element::AutomationIdProperty $id).Current.BoundingRectangle
                $dotX = [Math]::Round($option.Left - $frame.Left + 10 * $dpi / 96)
                $dotY = [Math]::Round($option.Top - $frame.Top + $option.Height / 2)
                $dotCenter = $image.GetPixel($dotX, $dotY)
                $dotInterior = $image.GetPixel($dotX + [Math]::Round(2 * $dpi / 96), $dotY)
                $button = (Find-Control $element::AutomationIdProperty 'open-app-release').Current.BoundingRectangle
                $buttonFill = $image.GetPixel([Math]::Round($button.Left - $frame.Left + $inset),
                    [Math]::Round($button.Top - $frame.Top + $button.Height / 2))
                $sidebar.ToArgb() -eq $navy -and
                    $dotCenter.ToArgb() -eq $mint -and $dotInterior.ToArgb() -eq $mint -and $buttonFill.ToArgb() -eq $buttonNavy
            } finally { $image.Dispose() }
        } "Unexpected $Style sidebar colours in the $choice theme."
    }
}

function Check-SidebarStyles {
    $invoke = [Windows.Automation.InvokePattern]::Pattern
    (Find-Control $element::AutomationIdProperty 'nav-setup').GetCurrentPattern($invoke).Invoke()
    $toggle = [Windows.Automation.TogglePattern]::Pattern
    $control = Wait-For { Find-Control $element::AutomationIdProperty 'sidebar-match-theme' } 'Missing Setup sidebar toggle.'
    if ($control.GetCurrentPattern($toggle).Current.ToggleState -ne 'Off') { throw 'The demo should start with a navy sidebar.' }
    $null = Wait-For {
        $title = (Find-Control $element::AutomationIdProperty 'setup-heading').Current.BoundingRectangle
        $switch = (Find-Control $element::AutomationIdProperty 'sidebar-match-theme').Current.BoundingRectangle
        $title -and $switch.Width -gt 0 -and $switch.Left -ge $title.Right - 1 -and
            $switch.Top -lt $title.Bottom -and $switch.Bottom -gt $title.Top
    } 'The sidebar toggle should be to the right of the Setup heading on the same row.'
    foreach ($style in 'Windows','Navy') {
        $expectedState = if ($style -eq 'Windows') { 'On' } else { 'Off' }
        (Find-Control $element::AutomationIdProperty 'sidebar-match-theme').GetCurrentPattern($toggle).Toggle()
        $null = Wait-For {
            $fresh = Find-Control $element::AutomationIdProperty 'sidebar-match-theme'
            $fresh -and $fresh.GetCurrentPattern($toggle).Current.ToggleState -eq $expectedState
        } "The Setup toggle did not switch to $style."
        Check-ThemeSelector $style
    }
    (Find-Control $element::AutomationIdProperty 'nav-waiting').GetCurrentPattern($invoke).Invoke()
    $null = Wait-For { Find-Control $element::NameProperty $markers['waiting'] } 'Could not restore the Waiting scene.'
}

function Get-WindowImage {
    $outer = [DemoCapture]::WindowBounds($hwnd)
    $frame = [DemoCapture]::FrameBounds($hwnd)
    $bitmap = [Drawing.Bitmap]::new($outer.Width, $outer.Height, [Drawing.Imaging.PixelFormat]::Format32bppRgb)
    try {
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        try {
            $dc = $graphics.GetHdc()
            try {
                if (![DemoCapture]::PrintWindow($hwnd, $dc, 2)) { throw "Windows could not capture $scene." }
            } finally { $graphics.ReleaseHdc($dc) }
        } finally { $graphics.Dispose() }
        $rect = [Drawing.Rectangle]::new($frame.Left - $outer.Left, $frame.Top - $outer.Top, $frame.Width, $frame.Height)
        $bitmap.Clone($rect, $bitmap.PixelFormat)
    } finally { $bitmap.Dispose() }
}

function Save-Window([string]$Path) {
    $image = Get-WindowImage
    try {
        $colors = [Collections.Generic.HashSet[int]]::new()
        for ($x=12; $x -lt $image.Width; $x+=17) {
            for ($y=48; $y -lt $image.Height; $y+=17) {
                $null = $colors.Add($image.GetPixel($x,$y).ToArgb())
            }
        }
        if ($colors.Count -lt 12) { throw "Windows returned a blank or incomplete $scene frame." }
        $image.Save($Path, [Drawing.Imaging.ImageFormat]::Png)
    } finally { $image.Dispose() }
}

try {
    $settings = Get-Content -Raw -LiteralPath $WorkerConfig | ConvertFrom-Json
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
    $null = [DemoCapture]::SetThreadDpiAwarenessContext([IntPtr](-4))
    $element = [Windows.Automation.AutomationElement]
    $markers = @{
        waiting = '2 selected'
        projects = '2 authorized projects'
        'signing-progress' = 'orbit-setup.exe'
        'queue-certificate' = 'Northstar Release Engineering'
    }
    foreach ($scene in $scenes) {
        $app = Start-Process -FilePath $settings.exe -ArgumentList '--demo','--scene',$scene -PassThru -WindowStyle Hidden
        try {
            $pidFilter = [Windows.Automation.PropertyCondition]::new($element::ProcessIdProperty, $app.Id)
            $window = Wait-For {
                $element::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $pidFilter) |
                    Where-Object { $_.Current.ClassName -ceq 'WinUIDesktopWin32WindowClass' -and $_.Current.Name -like 'SignBouncer * — Demo*' } |
                    Select-Object -First 1
            } 'No demo window.'
            $hwnd = [IntPtr]$window.Current.NativeWindowHandle
            $dpi = [DemoCapture]::GetDpiForWindow($hwnd)
            if ($dpi -ne $settings.dpi) { throw "The capture monitor is $dpi DPI. Use -ExpectedDpi $dpi or a monitor at $($settings.dpi) DPI." }
            $null = Wait-For { Find-Control $element::NameProperty $markers[$scene] } 'Expected demo content did not load.'
            if ($settings.layout -and $scene -in 'waiting','queue-certificate') {
                if ($scene -eq 'waiting') { Check-SidebarStyles }
                Check-Sidebar 520
                Check-Sidebar 620
            }
            Set-ClientSize 1040 860
            # Give the compositor a frame after native layout at the final size.
            Start-Sleep -Milliseconds 200
            Save-Window (Join-Path $stage "$scene.png")
        } finally {
            if (!$app.HasExited) { $app.Kill(); $app.WaitForExit() }
            $app.Dispose()
        }
    }
} catch {
    $_.ToString() | Set-Content -LiteralPath (Join-Path $stage 'error.txt')
    exit 1
}
