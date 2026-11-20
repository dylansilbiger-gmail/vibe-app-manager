<#
  App Manager - a small desktop window to start, stop, restart and watch the
  local web-app servers on this PC. No server of its own.

  Apps live in apps.json next to this script (edit in the window or by hand).
  Each app:
    name    display name (unique)
    folder  working directory the start command runs in
    start   command, run by Windows PowerShell in that folder (.\run.ps1, npm run dev, ...)
    ports   TCP ports the app listens on - all listening = Running
    url     opened by "Open in browser" / double-click
    match   optional text found in the listening process's command line; used to tell
            apps apart when they share a port (e.g. two Vite apps on 3000)

  Server output goes to logs\<name>.log (overwritten on each start).
  Closing this window does NOT stop the apps.
#>
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Root      = $PSScriptRoot
$script:AppsFile  = Join-Path $Root 'apps.json'
$script:StateFile = Join-Path $Root 'state.json'
$script:LogDir    = Join-Path $Root 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$example = Join-Path $Root 'apps.example.json'
if (-not (Test-Path -LiteralPath $AppsFile) -and (Test-Path -LiteralPath $example)) { Copy-Item -LiteralPath $example -Destination $AppsFile }

# ---------------------------------------------------------------- config / state
function New-AppRecord($src) {
    [pscustomobject]@{
        name   = [string]$src.name
        folder = [string]$src.folder
        start  = [string]$src.start
        ports  = @($src.ports | Where-Object { "$_" -match '^\d+$' } | ForEach-Object { [int]$_ })
        url    = [string]$src.url
        match  = [string]$src.match
    }
}

function Load-Apps {
    $list = New-Object System.Collections.ArrayList
    if (Test-Path -LiteralPath $AppsFile) {
        $raw = Get-Content -LiteralPath $AppsFile -Raw
        if ($raw -and $raw.Trim()) {
            $parsed = $raw | ConvertFrom-Json
            foreach ($a in $parsed) { [void]$list.Add((New-AppRecord $a)) }
        }
    }
    , $list
}

function Save-Apps {
    $rows = @($script:Apps | ForEach-Object {
        [ordered]@{ name = $_.name; folder = $_.folder; start = $_.start; ports = @($_.ports); url = $_.url; match = $_.match }
    })
    ConvertTo-Json -InputObject $rows -Depth 5 | Set-Content -LiteralPath $AppsFile -Encoding UTF8
    $script:AppsStamp = (Get-Item -LiteralPath $AppsFile).LastWriteTimeUtc
}

# pick up hand edits to apps.json while the window is open
function Sync-AppsFile {
    if (-not (Test-Path -LiteralPath $AppsFile)) { return }
    $stamp = (Get-Item -LiteralPath $AppsFile).LastWriteTimeUtc
    if ($stamp -ne $script:AppsStamp) {
        try { $script:Apps = Load-Apps; $script:AppsStamp = $stamp; $lv.Items.Clear() }
        catch { $barText.Text = "apps.json could not be read: $($_.Exception.Message)" }
    }
}

# state = launcher process started by this tool, per app name (survives closing the window)
function Load-State {
    $h = @{}
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $o = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) {
                $h[$p.Name] = [pscustomobject]@{ pid = [int]$p.Value.pid; started = [datetime]$p.Value.started }
            }
        } catch { }
    }
    $h
}

function Save-State {
    $o = [ordered]@{}
    foreach ($k in $script:State.Keys) {
        $o[$k] = [ordered]@{ pid = $script:State[$k].pid; started = $script:State[$k].started.ToString('o') }
    }
    ConvertTo-Json -InputObject $o -Depth 4 | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

# ---------------------------------------------------------------- process / port helpers
function Get-Listeners {
    # port -> owning PID, from netstat (fast, no admin needed)
    $map = @{}
    foreach ($line in (& netstat.exe -ano)) {
        $p = $line.Trim() -split '\s+'
        if ($p.Count -eq 5 -and $p[0] -eq 'TCP' -and $p[2] -match ':0$') {
            $port = [int]($p[1].Substring($p[1].LastIndexOf(':') + 1))
            if (-not $map.ContainsKey($port)) { $map[$port] = [int]$p[4] }
        }
    }
    $map
}

$script:CmdCache = @{}
function Get-CmdLine([int]$procId) {
    if (-not $CmdCache.ContainsKey($procId)) {
        $c = (Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction SilentlyContinue).CommandLine
        $CmdCache[$procId] = [string]$c
    }
    $CmdCache[$procId]
}

$script:ParentCache = @{}
function Get-ParentId([int]$procId) {
    if (-not $ParentCache.ContainsKey($procId)) {
        $ParentCache[$procId] = [int](Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction SilentlyContinue).ParentProcessId
    }
    $ParentCache[$procId]
}

# true when $procId is the launcher this tool started for $app, or a process under it
function Test-StartedHere($app, [int]$procId) {
    $l = Get-Launcher $app
    if (-not $l) { return $false }
    $id = $procId
    for ($depth = 0; $depth -lt 8 -and $id -gt 4; $depth++) {
        if ($id -eq $l.Id) { return $true }
        $id = Get-ParentId $id
    }
    $false
}

function Test-Match($app, [int]$procId) {
    if (-not $app.match) { return $true }
    # apps started here run as "powershell -EncodedCommand ...", so the match text is not
    # readable in their command line: recognise them by the launcher's process tree instead
    if (Test-StartedHere $app $procId) { return $true }
    (Get-CmdLine $procId).IndexOf($app.match, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Get-Launcher($app) {
    $s = $script:State[$app.name]
    if (-not $s) { return $null }
    $p = Get-Process -Id $s.pid -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    try {   # guard against PID reuse: must be the process we started
        if ([math]::Abs(($p.StartTime - $s.started).TotalSeconds) -lt 15) { return $p }
    } catch { }
    $null
}

function Stop-Tree([int]$procId) {
    if ($procId -gt 4) { & taskkill.exe /PID $procId /T /F 2>&1 | Out-Null }
}

function Get-LogPath($app) { Join-Path $LogDir (($app.name -replace '[^\w\-]+', '_') + '.log') }

function Show-Msg($text, $icon = 'Information') {
    [void][System.Windows.Forms.MessageBox]::Show($text, 'App Manager', 'OK', $icon)
}

# ---------------------------------------------------------------- status
function Get-AppStatus($app, $listen) {
    $C = [System.Drawing.Color]
    $r = [pscustomobject]@{ Text = 'Stopped'; Color = $C::Gray; Pids = @() }
    if (-not $app.folder -or -not $app.start) { $r.Text = 'Not set up - click Edit'; $r.Color = $C::DarkGoldenrod; return $r }

    $launcher = Get-Launcher $app
    $n = @($app.ports).Count
    $up = 0; $foreign = 0; $pids = @()
    foreach ($port in $app.ports) {
        if ($listen.ContainsKey($port)) {
            $owner = $listen[$port]
            if (Test-Match $app $owner) { $up++; if ($pids -notcontains $owner) { $pids += $owner } }
            else { $foreign++ }
        }
    }
    $r.Pids = $pids

    if ($n -gt 0 -and $up -eq $n)  { $r.Text = 'Running'; $r.Color = $C::Green }
    elseif ($up -gt 0)             { $r.Text = "Partial ($up of $n ports)"; $r.Color = $C::DarkOrange }
    elseif ($foreign -gt 0)        { $r.Text = 'Port used by another program'; $r.Color = $C::Firebrick }
    elseif ($launcher) {
        if ($n -eq 0) { $r.Text = 'Running (no port to check)'; $r.Color = $C::Green; $r.Pids = @($launcher.Id) }
        elseif (((Get-Date) - $script:State[$app.name].started).TotalSeconds -lt 180) { $r.Text = 'Starting...'; $r.Color = $C::DarkOrange }
        else { $r.Text = 'Not listening - see log'; $r.Color = $C::Firebrick }
    }
    elseif ($script:State.ContainsKey($app.name)) { $r.Text = 'Exited - see log'; $r.Color = $C::Firebrick }
    $r
}

# ---------------------------------------------------------------- actions
function Start-App($app, [switch]$Quiet) {
    if (-not $app.folder -or -not $app.start) {
        if (-not $Quiet) { Show-Msg "$($app.name) has no folder/start command yet. Click Edit to set it up." }
        return
    }
    if (-not (Test-Path -LiteralPath $app.folder)) {
        if (-not $Quiet) { Show-Msg "Folder not found:`n$($app.folder)" 'Warning' }
        return
    }
    $st = Get-AppStatus $app (Get-Listeners)
    if ($st.Text -eq 'Running' -or $st.Text -like 'Starting*' -or $st.Text -like 'Partial*') { return }
    if ($st.Text -like 'Port used*') {
        if (-not $Quiet) { Show-Msg "$($app.name): port(s) $($app.ports -join ', ') are held by another program (another app sharing the port?). Stop it first." 'Warning' }
        return
    }

    $log = Get-LogPath $app
    $folderLit = $app.folder.Replace("'", "''")
    $label = $app.start.Replace("'", "''")
    $ps = @"
`$ProgressPreference = 'SilentlyContinue'; `$env:NO_COLOR = '1'; `$env:FORCE_COLOR = '0'; `$env:PYTHONUNBUFFERED = '1'
Set-Location -LiteralPath '$folderLit'
Write-Output ('==== App Manager start ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' :: $label')
$($app.start)
"@
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ps))
    $cmdArgs = "/d /c powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc > `"$log`" 2>&1"
    $p = Start-Process cmd.exe -ArgumentList $cmdArgs -WorkingDirectory $app.folder -WindowStyle Hidden -PassThru
    $script:State[$app.name] = [pscustomobject]@{ pid = $p.Id; started = $p.StartTime }
    Save-State
}

function Stop-App($app) {
    $l = Get-Launcher $app
    if ($l) { Stop-Tree $l.Id }
    # also catch servers started outside this tool (a terminal, VS Code, ...)
    $listen = Get-Listeners
    foreach ($port in $app.ports) {
        if ($listen.ContainsKey($port)) {
            $owner = $listen[$port]
            if (Test-Match $app $owner) { Stop-Tree $owner }
        }
    }
    if ($script:State.ContainsKey($app.name)) { $script:State.Remove($app.name); Save-State }
}

function Wait-Stopped($app, [int]$seconds = 15) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        $listen = Get-Listeners
        $busy = @($app.ports | Where-Object { $listen.ContainsKey($_) -and (Test-Match $app $listen[$_]) })
        if ($busy.Count -eq 0) { return }
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 300
    }
}

# ---------------------------------------------------------------- add / edit dialog
function Show-AppDialog($app) {
    $f = New-Object System.Windows.Forms.Form
    if ($app) { $f.Text = 'Edit app' } else { $f.Text = 'Add app' }
    $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.ClientSize = New-Object System.Drawing.Size(560, 420)
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $fields = @(
        @{ key = 'name';   label = 'Name' },
        @{ key = 'folder'; label = 'Folder (working directory)' },
        @{ key = 'start';  label = 'Start command - runs in PowerShell in that folder, e.g.  .\run.ps1   or   npm run dev' },
        @{ key = 'ports';  label = 'Ports, comma-separated, e.g. 3000, 3001 (all listening = Running)' },
        @{ key = 'url';    label = 'URL to open, e.g. http://localhost:3000' },
        @{ key = 'match';  label = 'Match text (optional) - text in the server''s command line; needed when apps share a port' }
    )
    $boxes = @{}
    $y = 12
    foreach ($fd in $fields) {
        $lb = New-Object System.Windows.Forms.Label
        $lb.Text = $fd.label; $lb.AutoSize = $true; $lb.Location = New-Object System.Drawing.Point(12, $y)
        $f.Controls.Add($lb)
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.Location = New-Object System.Drawing.Point(12, ($y + 20)); $tb.Width = 536
        if ($fd.key -eq 'folder') { $tb.Width = 446 }
        if ($app) {
            if ($fd.key -eq 'ports') { $tb.Text = ($app.ports -join ', ') } else { $tb.Text = [string]$app.($fd.key) }
        }
        $f.Controls.Add($tb)
        $boxes[$fd.key] = $tb
        if ($fd.key -eq 'folder') {
            $bb = New-Object System.Windows.Forms.Button
            $bb.Text = 'Browse...'; $bb.Location = New-Object System.Drawing.Point(464, ($y + 19)); $bb.Width = 84
            $bb.Add_Click({
                $d = New-Object System.Windows.Forms.FolderBrowserDialog
                if ($boxes.folder.Text -and (Test-Path -LiteralPath $boxes.folder.Text)) { $d.SelectedPath = $boxes.folder.Text }
                if ($d.ShowDialog() -eq 'OK') { $boxes.folder.Text = $d.SelectedPath }
            })
            $f.Controls.Add($bb)
        }
        $y += 60
    }

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Save'; $ok.Location = New-Object System.Drawing.Point(380, ($y + 8)); $ok.Width = 80
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.Location = New-Object System.Drawing.Point(468, ($y + 8)); $cancel.Width = 80
    $cancel.DialogResult = 'Cancel'
    $f.Controls.Add($ok); $f.Controls.Add($cancel)
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $result = @{ value = $null }
    $ok.Add_Click({
        $name = $boxes.name.Text.Trim()
        if (-not $name) { Show-Msg 'Name is required.' 'Warning'; return }
        $dupe = $script:Apps | Where-Object { $_.name -eq $name -and (-not $app -or $_.name -ne $app.name) }
        if ($dupe) { Show-Msg "An app named '$name' already exists." 'Warning'; return }
        $portText = $boxes.ports.Text.Trim()
        $parts = @($portText -split '[,;\s]+' | Where-Object { $_ })
        foreach ($p in $parts) {
            if ($p -notmatch '^\d+$' -or [int]$p -lt 1 -or [int]$p -gt 65535) { Show-Msg "'$p' is not a valid port." 'Warning'; return }
        }
        $result.value = New-AppRecord @{
            name = $name; folder = $boxes.folder.Text.Trim(); start = $boxes.start.Text.Trim()
            ports = $parts; url = $boxes.url.Text.Trim(); match = $boxes.match.Text.Trim()
        }
        $f.DialogResult = 'OK'
        $f.Close()
    })

    [void]$f.ShowDialog($script:Form)
    $result.value
}

# ---------------------------------------------------------------- main window
$script:Apps  = Load-Apps
$script:AppsStamp = $null
if (Test-Path -LiteralPath $AppsFile) { $script:AppsStamp = (Get-Item -LiteralPath $AppsFile).LastWriteTimeUtc }
$script:State = Load-State
$script:Busy  = $false

$script:Form = New-Object System.Windows.Forms.Form
$Form.Text = 'App Manager - local servers'
$Form.ClientSize = New-Object System.Drawing.Size(1020, 380)
$Form.MinimumSize = New-Object System.Drawing.Size(760, 300)
$Form.StartPosition = 'CenterScreen'
$Form.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)

$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false
$lv.GridLines = $true; $lv.Dock = 'Fill'
foreach ($c in @(@('App', 230), @('Status', 190), @('Ports', 90), @('PID', 80), @('URL', 190), @('Folder', 300))) {
    [void]$lv.Columns.Add($c[0], $c[1])
}
$boldFont = New-Object System.Drawing.Font($lv.Font, [System.Drawing.FontStyle]::Bold)

$side = New-Object System.Windows.Forms.FlowLayoutPanel
$side.Dock = 'Right'; $side.Width = 150; $side.FlowDirection = 'TopDown'; $side.WrapContents = $false
$side.Padding = New-Object System.Windows.Forms.Padding(6)

$bar = New-Object System.Windows.Forms.StatusStrip
$barText = New-Object System.Windows.Forms.ToolStripStatusLabel
$barText.Spring = $true; $barText.TextAlign = 'MiddleLeft'
[void]$bar.Items.Add($barText)

function Get-Selected {
    if ($lv.SelectedIndices.Count -eq 0) { return $null }
    $script:Apps[$lv.SelectedIndices[0]]
}

function Refresh-View {
    Sync-AppsFile
    $listen = Get-Listeners
    foreach ($k in @($CmdCache.Keys)) { if ($listen.Values -notcontains $k) { $CmdCache.Remove($k) } }
    $ParentCache.Clear()   # PIDs get reused; parent links are cheap to look up again
    $lv.BeginUpdate()
    try {
        if ($lv.Items.Count -ne $script:Apps.Count) {
            $sel = -1; if ($lv.SelectedIndices.Count) { $sel = $lv.SelectedIndices[0] }
            $lv.Items.Clear()
            foreach ($a in $script:Apps) {
                $it = New-Object System.Windows.Forms.ListViewItem($a.name)
                $it.UseItemStyleForSubItems = $false
                1..5 | ForEach-Object { [void]$it.SubItems.Add('') }
                [void]$lv.Items.Add($it)
            }
            if ($sel -ge 0 -and $sel -lt $lv.Items.Count) { $lv.Items[$sel].Selected = $true }
        }
        for ($i = 0; $i -lt $script:Apps.Count; $i++) {
            $a = $script:Apps[$i]; $it = $lv.Items[$i]
            $s = Get-AppStatus $a $listen
            $it.Text = $a.name
            $it.SubItems[1].Text = $s.Text; $it.SubItems[1].ForeColor = $s.Color; $it.SubItems[1].Font = $boldFont
            $it.SubItems[2].Text = ($a.ports -join ', ')
            $it.SubItems[3].Text = ($s.Pids -join ', ')
            $it.SubItems[4].Text = $a.url
            $it.SubItems[5].Text = $a.folder
        }
    } finally { $lv.EndUpdate() }
    $barText.Text = 'Checked ' + (Get-Date).ToString('HH:mm:ss') + '  -  refreshes every 3 s  -  closing this window does not stop the apps'
}

function Invoke-Action([scriptblock]$work) {
    if ($script:Busy) { return }
    $script:Busy = $true
    $Form.Cursor = 'WaitCursor'
    try { & $work } catch { Show-Msg $_.Exception.Message 'Error' }
    finally { $Form.Cursor = 'Default'; $script:Busy = $false; Refresh-View }
}

function Add-Button($text, [scriptblock]$onClick, [int]$gapAfter = 0) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Width = 134; $b.Height = 30
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, (4 + $gapAfter))
    $b.Add_Click($onClick)
    $side.Controls.Add($b)
}

Add-Button 'Start' { $a = Get-Selected; if ($a) { Invoke-Action { Start-App $a } } }
Add-Button 'Stop' { $a = Get-Selected; if ($a) { Invoke-Action { Stop-App $a } } }
Add-Button 'Restart' {
    $a = Get-Selected
    if ($a) { Invoke-Action { Stop-App $a; Wait-Stopped $a; Start-App $a } }
} 10
Add-Button 'Open in browser' {
    $a = Get-Selected
    if ($a -and $a.url) { Start-Process $a.url }
}
Add-Button 'View log' {
    $a = Get-Selected
    if ($a) {
        $log = Get-LogPath $a
        if (Test-Path -LiteralPath $log) { Start-Process notepad.exe -ArgumentList "`"$log`"" }
        else { Show-Msg "No log yet for $($a.name) - it is written when the app is started from here." }
    }
}
Add-Button 'Open folder' {
    $a = Get-Selected
    if ($a -and $a.folder -and (Test-Path -LiteralPath $a.folder)) { Start-Process explorer.exe -ArgumentList "`"$($a.folder)`"" }
} 10
Add-Button 'Add app...' {
    $new = Show-AppDialog $null
    if ($new) { [void]$script:Apps.Add($new); Save-Apps; Refresh-View }
}
Add-Button 'Edit...' {
    $a = Get-Selected
    if (-not $a) { return }
    $idx = $lv.SelectedIndices[0]
    $new = Show-AppDialog $a
    if ($new) {
        if ($new.name -ne $a.name -and $script:State.ContainsKey($a.name)) {
            $script:State[$new.name] = $script:State[$a.name]; $script:State.Remove($a.name); Save-State
        }
        $script:Apps[$idx] = $new; Save-Apps; Refresh-View
    }
}
Add-Button 'Remove' {
    $a = Get-Selected
    if (-not $a) { return }
    $ans = [System.Windows.Forms.MessageBox]::Show("Remove '$($a.name)' from the list?`n(The app itself is not touched or stopped.)", 'App Manager', 'YesNo', 'Question')
    if ($ans -eq 'Yes') { $script:Apps.Remove($a); Save-Apps; Refresh-View }
} 10
Add-Button 'Start all' { Invoke-Action { foreach ($a in @($script:Apps)) { Start-App $a -Quiet } } }
Add-Button 'Stop all' {
    $ans = [System.Windows.Forms.MessageBox]::Show('Stop every app in the list?', 'App Manager', 'YesNo', 'Question')
    if ($ans -eq 'Yes') { Invoke-Action { foreach ($a in @($script:Apps)) { Stop-App $a } } }
}

$lv.Add_DoubleClick({ $a = Get-Selected; if ($a -and $a.url) { Start-Process $a.url } })

$Form.Controls.Add($lv)
$Form.Controls.Add($side)
$Form.Controls.Add($bar)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({ if (-not $script:Busy) { Refresh-View } })

$Form.Add_Shown({ Refresh-View; if ($lv.Items.Count) { $lv.Items[0].Selected = $true }; $timer.Start() })
$Form.Add_FormClosed({ $timer.Stop() })

[void]$Form.ShowDialog()
