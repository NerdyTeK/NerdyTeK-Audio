# NerdyTeK shared helpers - the same "Report a problem" and "How to use" in every NerdyTeK Windows app.
# Made by TeK / NerdyTeK. Each app keeps its own copy of this file next to its .ps1 and loads it at start.
# If this file is missing or broken the app still runs; its two buttons just say so.
#
#   Show-NerdyReport   one block of plain text with everything needed to fix a problem, to copy or save.
#                      It never sends anything by itself: you are the one who pastes it somewhere.
#                      Privacy: no passwords, no Windows user name, no PC name, no device serial numbers.
#   Show-NerdyHelp     a "what is this?" list: every button and icon with one line on what it does.
#
# Both take -Look @{ bg; card; text; dim; accent } so they wear the app's own colours.

$script:NerdySharedVersion = '1.0'

function New-NerdyBrush([string]$hex) { (New-Object Windows.Media.BrushConverter).ConvertFromString($hex) }

function Get-NerdyLook($look) {
    $d = @{ bg = '#121214'; card = '#25262B'; text = '#F2F4FA'; dim = '#B3B5C2'; accent = '#5B9BFF' }
    if ($look) { foreach ($k in @($d.Keys)) { if ($look[$k] -match '^#[0-9A-Fa-f]{6}$') { $d[$k] = [string]$look[$k] } } }
    return $d
}

# a small dark window with a rounded edge in the app's colour; returns @{ win; body } (body is a StackPanel)
function New-NerdyWindow([string]$title, $look, [double]$width = 620, [double]$height = 560) {
    $L = Get-NerdyLook $look
    $w = New-Object Windows.Window
    $w.Title = $title; $w.Width = $width; $w.Height = $height
    $w.WindowStyle = 'None'; $w.AllowsTransparency = $true; $w.Background = [Windows.Media.Brushes]::Transparent
    $w.ResizeMode = 'NoResize'; $w.WindowStartupLocation = 'CenterScreen'; $w.Topmost = $true; $w.ShowInTaskbar = $true
    $w.FontFamily = New-Object Windows.Media.FontFamily 'Segoe UI Variable Display, Segoe UI Variable Text, Segoe UI'
    $frame = New-Object Windows.Controls.Border
    $frame.CornerRadius = New-Object Windows.CornerRadius 18
    $frame.Background = New-NerdyBrush $L.bg; $frame.BorderBrush = New-NerdyBrush $L.accent
    $frame.BorderThickness = New-Object Windows.Thickness 1; $frame.Padding = New-Object Windows.Thickness 20, 14, 20, 16
    $dock = New-Object Windows.Controls.DockPanel
    # heading: the title, and an X
    $head = New-Object Windows.Controls.Grid; $head.Background = [Windows.Media.Brushes]::Transparent
    $head.Margin = New-Object Windows.Thickness 0, 0, 0, 10
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $title; $t.FontSize = 18; $t.FontWeight = [Windows.FontWeights]::SemiBold
    $t.Foreground = New-NerdyBrush $L.text; $t.VerticalAlignment = 'Center'
    $x = New-NerdyButton ([string][char]0xE711) $L; $x.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $x.FontSize = 10
    $x.HorizontalAlignment = 'Right'; $x.ToolTip = 'Close'; $x.Tag = $w
    $x.Add_Click({ param($s, $e) $s.Tag.Close() })
    $null = $head.Children.Add($t); $null = $head.Children.Add($x)
    $head.Tag = $w
    $head.Add_MouseLeftButtonDown({ param($s, $e) try { $s.Tag.DragMove() } catch { } })
    [Windows.Controls.DockPanel]::SetDock($head, 'Top')
    $null = $dock.Children.Add($head)
    $frame.Child = $dock; $w.Content = $frame
    return @{ win = $w; dock = $dock; look = $L }
}

function New-NerdyButton([string]$text, $L) {
    $b = New-Object Windows.Controls.Button
    $b.Content = $text; $b.Cursor = [Windows.Input.Cursors]::Hand
    $b.Foreground = New-NerdyBrush $L.text; $b.Background = New-NerdyBrush $L.card
    $b.BorderThickness = New-Object Windows.Thickness 0
    $b.Padding = New-Object Windows.Thickness 14, 7, 14, 7; $b.Margin = New-Object Windows.Thickness 0, 0, 8, 0
    $b.FontWeight = [Windows.FontWeights]::SemiBold; $b.FontSize = 12
    # round corners without a template: the button's own chrome border is found once it is drawn
    $b.Add_Loaded({ param($s, $e)
        try {
            $c = [Windows.Media.VisualTreeHelper]::GetChild($s, 0)
            if ($c -is [Windows.Controls.Border]) { $c.CornerRadius = New-Object Windows.CornerRadius 13 }
        } catch { }
    })
    return $b
}

# ---------------------------------------------------------------------------------------------------------
# the report text
function Get-NerdyReport {
    param([string]$App, [string]$Version, [string]$LogPath, [string]$CfgPath, [string[]]$Hide = @(), [string[]]$Extra = @())
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('=== NerdyTeK report ===')
    $lines.Add("App: $App $Version")
    $lines.Add('When: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    try { $lines.Add('Windows: ' + [Environment]::OSVersion.Version.ToString() + $(if ([Environment]::Is64BitOperatingSystem) { ' (64-bit)' } else { ' (32-bit)' })) } catch { }
    try { $lines.Add('PowerShell: ' + $PSVersionTable.PSVersion.ToString()) } catch { }
    try {
        $sw = [Windows.SystemParameters]::PrimaryScreenWidth; $sh = [Windows.SystemParameters]::PrimaryScreenHeight
        $lines.Add("Main screen: $([int]$sw) x $([int]$sh) (in Windows' own units)")
    } catch { }
    foreach ($x in $Extra) { if ($x) { $lines.Add([string]$x) } }
    $lines.Add('')
    $lines.Add('--- settings ---')
    try {
        if ($CfgPath -and (Test-Path $CfgPath)) {
            $j = Get-Content -Path $CfgPath -Raw | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if ($p.Name -match 'pass|token|secret|apikey|^key$') { $lines.Add("$($p.Name) = (not shown)"); continue }
                $v = $p.Value
                if ($v -is [array]) { $lines.Add("$($p.Name) = ($(@($v).Count) saved)") }
                elseif ($null -ne $v -and $v.GetType().Name -eq 'PSCustomObject') { $lines.Add("$($p.Name) = (a group)") }
                else { $lines.Add("$($p.Name) = $v") }
            }
        } else { $lines.Add('(no settings file yet)') }
    } catch { $lines.Add("(settings could not be read: $($_.Exception.Message))") }
    $lines.Add('')
    $lines.Add('--- the last things the app wrote in its log ---')
    try {
        if ($LogPath -and (Test-Path $LogPath)) { foreach ($l in @(Get-Content -Path $LogPath -Tail 80)) { $lines.Add([string]$l) } }
        else { $lines.Add('(no log yet)') }
    } catch { $lines.Add("(log could not be read: $($_.Exception.Message))") }
    $lines.Add('=== end of report ===')
    $text = ($lines -join "`r`n")
    # privacy: take out the Windows user name, the PC name, the home folder, and anything the app asked to hide
    $masks = @()
    try { if ($env:USERPROFILE) { $masks += $env:USERPROFILE } } catch { }
    try { if ($env:USERNAME -and $env:USERNAME.Length -ge 3) { $masks += $env:USERNAME } } catch { }
    try { if ($env:COMPUTERNAME -and $env:COMPUTERNAME.Length -ge 3) { $masks += $env:COMPUTERNAME } } catch { }
    foreach ($h in $Hide) { if ($h -and ([string]$h).Length -ge 3) { $masks += [string]$h } }
    foreach ($m in ($masks | Sort-Object Length -Descending)) { $text = $text.Replace($m, '(hidden)') }
    return $text
}

function Show-NerdyReport {
    param([string]$App, [string]$Version, [string]$LogPath, [string]$CfgPath, [string[]]$Hide = @(), [string[]]$Extra = @(),
          [string]$Where = 'send it to TeK', [string]$Url = '', $Look = $null)
    $text = Get-NerdyReport -App $App -Version $Version -LogPath $LogPath -CfgPath $CfgPath -Hide $Hide -Extra $Extra
    $n = New-NerdyWindow "$App - report a problem" $Look 680 600
    $L = $n.look
    $say = New-Object Windows.Controls.TextBlock; $say.TextWrapping = 'Wrap'; $say.FontSize = 13; $say.Foreground = New-NerdyBrush $L.dim
    $say.Margin = New-Object Windows.Thickness 0, 0, 0, 10
    $say.Text = "Say in a line or two what went wrong and what you were doing. Then copy the report below and $Where. " +
                'It has no passwords, no user name, no PC name and nothing about what you were listening to except what the log shows. Read it first if you like: nothing is sent until you paste it.'
    [Windows.Controls.DockPanel]::SetDock($say, 'Top'); $null = $n.dock.Children.Add($say)
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.Margin = New-Object Windows.Thickness 0, 10, 0, 0
    $status = New-Object Windows.Controls.TextBlock; $status.FontSize = 12; $status.Foreground = New-NerdyBrush $L.accent; $status.VerticalAlignment = 'Center'
    $box = New-Object Windows.Controls.TextBox
    $box.Text = $text; $box.IsReadOnly = $true; $box.AcceptsReturn = $true; $box.TextWrapping = 'NoWrap'
    $box.VerticalScrollBarVisibility = 'Auto'; $box.HorizontalScrollBarVisibility = 'Auto'
    $box.FontFamily = New-Object Windows.Media.FontFamily 'Consolas'; $box.FontSize = 11.5
    $box.Background = New-NerdyBrush $L.card; $box.Foreground = New-NerdyBrush $L.text; $box.BorderThickness = New-Object Windows.Thickness 0
    $box.Padding = New-Object Windows.Thickness 10
    $copy = New-NerdyButton 'Copy the report' $L; $copy.Tag = @{ box = $box; status = $status }
    $copy.Add_Click({ param($s, $e) try { [Windows.Clipboard]::SetText([string]$s.Tag.box.Text); $s.Tag.status.Text = 'Copied. Paste it with Ctrl+V.' } catch { $s.Tag.status.Text = 'Windows would not copy it. Use Save instead.' } })
    $save = New-NerdyButton 'Save to my Desktop' $L; $save.Tag = @{ box = $box; status = $status; app = $App }
    $save.Add_Click({ param($s, $e)
        try {
            $f = Join-Path ([Environment]::GetFolderPath('Desktop')) ("NerdyTeK report - $($s.Tag.app) - " + (Get-Date -Format 'yyyy-MM-dd HHmm') + '.txt')
            Set-Content -Path $f -Value ([string]$s.Tag.box.Text) -Encoding UTF8
            $s.Tag.status.Text = 'Saved on your Desktop.'
        } catch { $s.Tag.status.Text = "Could not save: $($_.Exception.Message)" }
    })
    $null = $row.Children.Add($copy); $null = $row.Children.Add($save)
    if ($Url -match '^https://') {
        $open = New-NerdyButton 'Open the report page' $L; $open.Tag = $Url
        $open.Add_Click({ param($s, $e) try { Start-Process ([string]$s.Tag) } catch { } })
        $null = $row.Children.Add($open)
    }
    $null = $row.Children.Add($status)
    [Windows.Controls.DockPanel]::SetDock($row, 'Bottom'); $null = $n.dock.Children.Add($row)
    $null = $n.dock.Children.Add($box)
    $n.win.Show()
    return $n.win
}

# ---------------------------------------------------------------------------------------------------------
# "what is this?": $Items is a list of @{ head = 'Section' } or @{ icon = 0xE767; name = 'Mute'; text = 'What it does' }
# (icon is a Segoe MDL2 Assets code, or leave it out and the first letter of the name is shown)
function Show-NerdyHelp {
    param([string]$App, [object[]]$Items, [string]$Intro = '', $Look = $null)
    $n = New-NerdyWindow "$App - how to use it" $Look 620 640
    $L = $n.look
    $sv = New-Object Windows.Controls.ScrollViewer; $sv.VerticalScrollBarVisibility = 'Auto'
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = New-Object Windows.Thickness 0, 0, 8, 0
    if ($Intro) {
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $Intro; $t.TextWrapping = 'Wrap'; $t.FontSize = 13
        $t.Foreground = New-NerdyBrush $L.dim; $t.Margin = New-Object Windows.Thickness 0, 0, 0, 8
        $null = $sp.Children.Add($t)
    }
    foreach ($it in $Items) {
        if ($it.head) {
            $h = New-Object Windows.Controls.TextBlock; $h.Text = ([string]$it.head).ToUpper(); $h.FontSize = 11; $h.FontWeight = [Windows.FontWeights]::SemiBold
            $h.Foreground = New-NerdyBrush $L.accent; $h.Margin = New-Object Windows.Thickness 0, 12, 0, 6
            $null = $sp.Children.Add($h); continue
        }
        $g = New-Object Windows.Controls.Grid; $g.Margin = New-Object Windows.Thickness 0, 4, 0, 4
        $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength 44
        $c1 = New-Object Windows.Controls.ColumnDefinition
        $g.ColumnDefinitions.Add($c0); $g.ColumnDefinitions.Add($c1)
        $tile = New-Object Windows.Controls.Border; $tile.Width = 32; $tile.Height = 32; $tile.CornerRadius = New-Object Windows.CornerRadius 16
        $tile.Background = New-NerdyBrush $L.card; $tile.VerticalAlignment = 'Top'; $tile.HorizontalAlignment = 'Left'
        $gl = New-Object Windows.Controls.TextBlock; $gl.HorizontalAlignment = 'Center'; $gl.VerticalAlignment = 'Center'; $gl.Foreground = New-NerdyBrush $L.text
        if ($it.icon) { $gl.FontFamily = New-Object Windows.Media.FontFamily 'Segoe MDL2 Assets'; $gl.FontSize = 14; $gl.Text = [string][char][int]$it.icon }
        else { $gl.FontSize = 13; $gl.FontWeight = [Windows.FontWeights]::SemiBold; $gl.Text = ([string]$it.name).Substring(0, 1) }
        $tile.Child = $gl
        $tx = New-Object Windows.Controls.StackPanel
        $nm = New-Object Windows.Controls.TextBlock; $nm.Text = [string]$it.name; $nm.FontSize = 13; $nm.FontWeight = [Windows.FontWeights]::SemiBold; $nm.Foreground = New-NerdyBrush $L.text
        $ds = New-Object Windows.Controls.TextBlock; $ds.Text = [string]$it.text; $ds.FontSize = 12.5; $ds.TextWrapping = 'Wrap'; $ds.Foreground = New-NerdyBrush $L.dim
        $null = $tx.Children.Add($nm); $null = $tx.Children.Add($ds)
        [Windows.Controls.Grid]::SetColumn($tx, 1)
        $null = $g.Children.Add($tile); $null = $g.Children.Add($tx)
        $null = $sp.Children.Add($g)
    }
    $sv.Content = $sp
    $null = $n.dock.Children.Add($sv)
    $n.win.Show()
    return $n.win
}
