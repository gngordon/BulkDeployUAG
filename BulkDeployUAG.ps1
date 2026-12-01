<#
.SYNOPSIS
Local web UI for bulk deploying Omnissa Unified Access Gateway appliances using PowerShell scripts.

.DESCRIPTION
Starts a small HTTP server bound to 127.0.0.1 only, opens the UI in your browser.
This allows the selection of multiple UAGs. For each selected, it generates a runtime version of the deployment INI files to use the with the desired installation OVA. It optionally updates the target string to use the supplied credentials, and then deploys the UAG.
This will deploy multiple UAGs concurrently, the number of which can be controlled by the Settings.ini file.

  * Choose which directory contains your UAG INI files (if not in default)
  * Select the Unified Access Gateway installation OVA image to use.  * 
  * Optionally define different target credentials to use to authenticate to install.
  * Choose which Unified Access Gateways to deploy from a list generated from the ini files in the chosen directory.
  * Review logs.

Requires
  * uagdeploy.ps1 and uagdeploy.psm1 scripts provided with the Omnissa UAG download in the uagdeploy sub-directory.
  * UAG ini file for each UAG
  * settings.ini in this folder
  * Windows PowerShell 5.1 (or PowerShell 7 on Windows)
  * VMware ovftool installed

.USAGE
  .\BulkDeployUAG.ps1
  .\BulkDeployUAG.ps1 [port] - uses the specified port for the the Web UI.

 .NOTES
    Version:        3.0
    Author:         Graeme Gordon - ggordon@omnissa.com
    Creation Date:  2026/12/01
    Purpose/Change: Bulk deploy or update Unified Access Gateway appliances
  
    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL 
    OMNISSA BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
    IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
    CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
#>
param(
    [int]$Port = 0
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Web

$SettingsFile = Join-Path $PSScriptRoot 'settings.ini'
$UiDir        = Join-Path $PSScriptRoot 'ui'

#region helpers ---------------------------------------------------------------
function ImportIni {
    param($file)
    $ini = [ordered]@{}
    $section = $null
    switch -regex -file $file {
        '^\s*#'        { continue }
        '^\[(.+)\]$'   { $section = $matches[1]; $ini[$section] = [ordered]@{} }
        '([A-Za-z0-9#_]+)=(.+)' {
            if ($null -ne $section) { $ini[$section][$matches[1]] = $matches[2].Trim() }
        }
    }
    $ini
}

# Hide secrets before text reaches the browser: the literal password values from settings.ini
# (the [Deployment] values are passed positionally, so they have no -flag to key off), then
# anything that looks like a password argument or a vi://user:password@ target.
$script:SecretValues = @()
function Hide-Secrets([string]$text) {
    foreach ($s in $script:SecretValues) { if ($s) { $text = $text.Replace($s, '[REDACTED]') } }
    $t = $text -replace '(?i)(-\w*(pwd|password)\w*\s+)("[^"]*"|\S+)', '$1[REDACTED]'
    $t -replace '(?i)(vi://[^:/@\s]+:)[^@\s]*@', '$1[REDACTED]@'
}

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), (Hide-Secrets $msg)
    [void]$script:Log.Add($line)
    if ($script:Log.Count -gt 1000) { $script:Log.RemoveRange(0, 200) }
    Write-Host $line
}

function Get-IniList([string]$folder) {
    @(Get-ChildItem -LiteralPath $folder -Filter *.ini -File | Sort-Object Name | ForEach-Object Name)
}
#endregion

#region settings --------------------------------------------------------------
$script:Log      = New-Object System.Collections.ArrayList
$script:Problems = New-Object System.Collections.ArrayList
$script:Jobs     = New-Object System.Collections.ArrayList   # status rows sent to the UI
$script:Procs    = @{}                                       # name -> Process
$script:LogFiles = @{}                                       # name -> per-appliance log file path
$script:Run      = $null                                     # parameters of the active run
$script:Quit     = $false

if (-not (Test-Path -LiteralPath $SettingsFile)) {
    Write-Host "settings.ini not found at $SettingsFile" -ForegroundColor Red
    exit 1
}

function Test-IsSecretKey([string]$key) { $key -match '(?i)(pwd|password)' }

# settings.ini ships DefaultPassword=PASSWORD as a placeholder meaning "ask me at run time"
function Get-DefaultVcPassword {
    $p = $script:S.vCenter['DefaultPassword']
    if ($p -and $p -ne 'PASSWORD') { $p } else { $null }
}

# (Re)read settings.ini and derive everything that depends on it
function Initialize-Settings {
    $script:Settings = ImportIni $SettingsFile
    $script:S = $script:Settings
    foreach ($sec in 'Files', 'Controls', 'vCenter', 'Deployment') { if (-not $script:S.Contains($sec)) { $script:S[$sec] = [ordered]@{} } }
    $s = $script:S

    $mj = $s.Controls['maxjobs'] -as [int]
    $script:MaxJobs = if ($mj -ge 1) { $mj } else { 1 }
    $script:PauseTime = if ($s.Controls['deploymentpausetime']) { $s.Controls['deploymentpausetime'] } else { 0 }
    $script:RuntimeFolder = $s.Files['runtimefolder']
    $script:DeployScript  = $s.Files['uagdeployscript']

    $secrets = @($s.Deployment.Keys | Where-Object { Test-IsSecretKey $_ } | ForEach-Object { $s.Deployment[$_] }) + (Get-DefaultVcPassword) + $vCenterPassword
    $script:SecretValues = @($secrets | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique)

    $script:Problems.Clear()
    if (-not $script:DeployScript -or -not (Test-Path -LiteralPath $script:DeployScript)) {
        [void]$script:Problems.Add("uagdeploy script not found: $($script:DeployScript). Deployments will fail until settings.ini is fixed.")
    }
    else {
        Get-Item ((Split-Path $script:DeployScript -Parent) + '\uag*.ps*') -ErrorAction SilentlyContinue | Unblock-File
    }
    if (-not (Get-Command ovftool -ErrorAction SilentlyContinue)) {
        [void]$script:Problems.Add('ovftool was not found on PATH. uagdeploy needs it unless settings.ini points to it another way.')
    }
}
Initialize-Settings
#endregion

#region settings editor -------------------------------------------------------
# settings.ini is edited line by line so comments, blank lines, order and line endings survive.
function Read-SettingsText {
    $sr = New-Object IO.StreamReader($SettingsFile, [Text.Encoding]::Default, $true)
    try { $text = $sr.ReadToEnd(); $enc = $sr.CurrentEncoding } finally { $sr.Dispose() }
    [pscustomobject]@{ Text = $text; Encoding = $enc; Eol = $(if ($text -match "`r`n") { "`r`n" } else { "`n" }) }
}

# What the browser gets. Secret values are NEVER sent - only whether one is set.
function Get-SettingsModel {
    $lines = (Read-SettingsText).Text -split "`r?`n"
    $sections = New-Object System.Collections.ArrayList
    $cur = $null; $last = $null; $blankSinceKey = $true
    $pending = New-Object System.Collections.ArrayList

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*\[(.+?)\]\s*$') {
            $cur = [pscustomobject]@{ name = $matches[1]; entries = (New-Object System.Collections.ArrayList) }
            [void]$sections.Add($cur); $pending.Clear(); $last = $null
        }
        elseif ($line -match '^\s*#\s?(.*)$') {
            $text = $matches[1].Trim()
            # A comment block directly under a key and followed by a blank line / section / EOF describes that key;
            # otherwise it describes the key below it.
            $j = $i; while ($j -lt $lines.Count -and $lines[$j] -match '^\s*#') { $j++ }
            $after = if ($j -lt $lines.Count) { $lines[$j] } else { '' }
            if ($last -and -not $blankSinceKey -and ($after -match '^\s*$' -or $after -match '^\s*\[')) {
                $last.comment = (($last.comment, $text) | Where-Object { $_ }) -join ' '
            }
            elseif ($text) { [void]$pending.Add($text) }
        }
        elseif ($cur -and $line -match '^\s*([A-Za-z0-9#_]+)\s*=(.*)$') {
            $key = $matches[1]; $val = $matches[2].Trim(); $secret = [bool](Test-IsSecretKey $key)
            $entry = [pscustomobject]@{
                key = $key; value = $(if ($secret) { '' } else { $val }); secret = $secret
                hasValue = [bool]$val; isPlaceholder = ($secret -and $val -eq 'PASSWORD')
                comment = ($pending -join ' ')
            }
            [void]$cur.entries.Add($entry); $pending.Clear(); $last = $entry; $blankSinceKey = $false
        }
        elseif ($line -match '^\s*$') { $pending.Clear(); $blankSinceKey = $true }
    }
    @{ file = $SettingsFile; locked = [bool]$script:Run; backup = $script:LastBackup
       sections = @($sections | ForEach-Object { @{ name = $_.name; entries = @($_.entries) } }) }
}

function Test-SettingValue([string]$key, $value) {
    $v = [string]$value
    if ($v -match '[\r\n]') { throw "$key must be a single line." }
    switch -regex ($key) {
        '^maxjobs$'                        { if ($v -notmatch '^\d{1,4}$' -or [int]$v -lt 1) { throw 'maxjobs must be a whole number of 1 or more.' } }
        '^(deploymentpausetime|checktime)$' { if ($v -notmatch '^\d{1,6}$') { throw "$key must be a whole number of seconds." } }
        '^(updatetarget|demo)$'            { if ($v -notin 'Yes', 'No') { throw "$key must be Yes or No." } }
        '^(disableVerification|noSSLVerify)$' { if ($v -notin '$True', '$False') { throw "$key must be `$True or `$False." } }
    }
}

# Apply only the entries the user changed. Keys/sections must already exist; nothing is added or removed.
function Save-Settings($changes) {
    if ($script:Run) { throw 'Settings cannot be changed while a run is in progress.' }
    $changes = @($changes | Where-Object { $_ })
    if ($changes.Count -eq 0) { throw 'No changes to save.' }
    foreach ($c in $changes) { Test-SettingValue $c.key $c.value }

    $raw = Read-SettingsText
    $lines = $raw.Text -split "`r?`n"
    $cur = $null; $done = @{}
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[(.+?)\]\s*$') { $cur = $matches[1] }
        elseif ($lines[$i] -match '^\s*#') { }
        elseif ($cur -and $lines[$i] -match '^(\s*([A-Za-z0-9#_]+)\s*=)') {
            $prefix = $matches[1]; $key = $matches[2]
            $c = @($changes | Where-Object { $_.section -eq $cur -and $_.key -eq $key })
            if ($c.Count -ge 1) { $lines[$i] = $prefix + [string]$c[0].value; $done["$cur|$key"] = $true }
        }
    }
    if ($done.Count -ne $changes.Count) { throw 'Some entries were not found in settings.ini. Reload the pane and try again.' }

    $backup = '{0}.bak-{1}' -f $SettingsFile, (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $SettingsFile -Destination $backup
    [IO.File]::WriteAllText($SettingsFile, ($lines -join $raw.Eol), $raw.Encoding)
    $script:LastBackup = $backup

    Initialize-Settings
    # Log key names only - never values
    Write-Log ('settings.ini updated: ' + (($changes | ForEach-Object { "$($_.section)/$($_.key)" }) -join ', '))
}
#endregion

#region deployment ------------------------------------------------------------
function New-RuntimeIni([string]$name) {
    $run = $script:Run
    $ini = ImportIni (Join-Path $run.folder $name)
    if (-not $ini.Contains('General')) { throw "No [General] section in $name" }
    $ini['General']['source'] = $run.ova

    if ($run.updateTarget) {
        $old = $ini['General']['target']
        $at  = if ($old) { $old.LastIndexOf('@') } else { -1 }
        if ($at -lt 0) { throw "target in $name has no '@' - cannot update credentials" }
        $pw = if ($run.demo) { '[REDACTED]' } else { $run.pass }
        $ini['General']['target'] = 'vi://' + $run.user + [char]58 + $pw + $old.Substring($at)
    }

    if (-not (Test-Path -LiteralPath $script:RuntimeFolder)) {
        New-Item -ItemType Directory -Path $script:RuntimeFolder | Out-Null
    }
    $path  = Join-Path $script:RuntimeFolder $name
    $lines = foreach ($sec in $ini.Keys) {
        "[$sec]"
        foreach ($k in $ini[$sec].Keys) { "$k=$($ini[$sec][$k])" }
        ''
    }
    Set-Content -LiteralPath $path -Value $lines
    $path
}

function Start-UagProcess([string]$name, [string]$runtimeIni) {
    $d = $script:Settings.Deployment
    $names = 'rootPwd','adminPwd','disableVerification','noSSLVerify','ceipEnabled','awAPIServerPwd',
             'awTunnelGatewayAPIServerPwd','awTunnelProxyAPIServerPwd','awCGAPIServerPwd','awSEGAPIServerPwd','newAdminUserPwd'
    $extra  = ($names | ForEach-Object { $d[$_] } | Where-Object { $_ }) -join ' '
    $params = '-IniFile "' + $runtimeIni + '" ' + $extra
    Write-Log ("Parameters: " + $params)
    $script = $script:DeployScript -replace "'", "''"

    # Capture everything uagdeploy writes to a per-appliance log (still shown in its own window too)
    $logDir = Join-Path $script:RuntimeFolder 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
    $logFile = Join-Path $logDir ('{0}.{1}.log' -f [IO.Path]::GetFileNameWithoutExtension($name), (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $script:LogFiles[$name] = $logFile
    $logQ = $logFile -replace "'", "''"

    Start-Process -FilePath 'PowerShell.exe' -PassThru `
        -ArgumentList "& '$script' $params *>&1 | Tee-Object -FilePath '$logQ'; Start-Sleep -s $($script:PauseTime)"
}

# Read the tail of a job's log while the deploy process may still be writing to it
function Get-JobLog([string]$name, [int]$tail = 400) {
    if (-not $script:LogFiles.ContainsKey($name) -or -not (Test-Path -LiteralPath $script:LogFiles[$name])) { return '' }
    $fs = New-Object IO.FileStream($script:LogFiles[$name], 'Open', 'Read', 'ReadWrite,Delete')
    try {
        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::Default, $true)   # detects the UTF-16 BOM Tee-Object writes on 5.1
        $lines = $sr.ReadToEnd() -split "`r?`n"
    }
    finally { $fs.Dispose() }
    Hide-Secrets (($lines | Select-Object -Last $tail) -join "`n")
}

function Start-Deployment($req) {
    if ($script:Run) { throw 'A run is already in progress.' }
    if (-not $req.folder -or -not (Test-Path -LiteralPath $req.folder -PathType Container)) { throw 'INI directory does not exist.' }
    if (-not $req.ova    -or -not (Test-Path -LiteralPath $req.ova -PathType Leaf))        { throw 'OVA image does not exist.' }

    $available = Get-IniList $req.folder
    $selected  = @($available | Where-Object { @($req.uags) -contains $_ })   # only names that really exist in the folder
    if ($selected.Count -eq 0) { throw 'No UAGs selected.' }

    $user = if ($req.user) { $req.user } else { $S.vCenter['DefaultUser'] }
    $pass = if ($req.pass) { $req.pass } else { Get-DefaultVcPassword }
    if ($req.updateTarget -and -not $req.demo -and (-not $user -or -not $pass)) { throw 'vCenter user and password are required to update target credentials.' }

    $script:Run = @{
        folder = $req.folder; ova = $req.ova; updateTarget = [bool]$req.updateTarget
        demo = [bool]$req.demo; user = $user; pass = $pass
        queue = New-Object System.Collections.Queue
    }
    $script:Jobs.Clear(); $script:Procs.Clear(); $script:LogFiles.Clear()
    foreach ($n in $selected) {
        [void]$script:Jobs.Add([pscustomobject]@{ name = $n; status = 'Queued'; started = ''; ended = ''; note = '' })
        $script:Run.queue.Enqueue($n)
    }
    Write-Log ("Run started: {0} UAG(s), demo={1}, updateTargetCredentials={2}, OVA={3}" -f $selected.Count, $script:Run.demo, $script:Run.updateTarget, $req.ova)
}

function Stop-Queue {
    if (-not $script:Run) { return }
    $script:Run.queue.Clear()
    foreach ($j in $script:Jobs) { if ($j.status -eq 'Queued') { $j.status = 'Cancelled'; $j.note = 'Removed from queue' } }
    Write-Log 'Queue cleared. Deployments already started keep running in their own windows.'
}

# Called continually from the server loop: reap finished processes, start queued ones
function Invoke-Tick {
    if (-not $script:Run) { return }

    foreach ($j in $script:Jobs) {
        if ($j.status -eq 'Running') {
            $p = $script:Procs[$j.name]
            if ($p.HasExited) {
                $j.status = 'Finished'; $j.ended = Get-Date -Format 'HH:mm:ss'
                $j.note = "Process exited (code $($p.ExitCode)). Check its window output for the appliance result."
                Write-Log "$($j.name): process finished"
            }
        }
    }

    $running = @($script:Jobs | Where-Object status -eq 'Running').Count
    while ($script:Run.queue.Count -gt 0 -and ($script:Run.demo -or $running -lt $script:MaxJobs)) {
        $name = $script:Run.queue.Dequeue()
        $j = $script:Jobs | Where-Object name -eq $name
        try {
            $ini = New-RuntimeIni $name
            Write-Log "$name`: runtime INI created ($ini)"
            if ($script:Run.demo) {
                $j.status = 'Demo'; $j.note = 'Dry run: runtime INI written (password masked), nothing deployed'
                $j.started = $j.ended = Get-Date -Format 'HH:mm:ss'
            }
            else {
                $script:Procs[$name] = Start-UagProcess $name $ini
                $j.status = 'Running'; $j.started = Get-Date -Format 'HH:mm:ss'
                $j.note = "PID $($script:Procs[$name].Id)"
                $running++
            }
        }
        catch {
            $j.status = 'Failed'; $j.ended = Get-Date -Format 'HH:mm:ss'; $j.note = $_.Exception.Message
            Write-Log "$name`: FAILED - $($_.Exception.Message)"
        }
    }

    if ($script:Run.queue.Count -eq 0) { $script:Run.pass = $null }   # drop the vCenter password from memory once nothing else needs it
    if (-not ($script:Jobs | Where-Object { $_.status -in 'Queued','Running' })) {
        Write-Log 'Run complete.'
        $script:Run = $null
    }
}
#endregion

#region http ------------------------------------------------------------------
function Send-Response($ctx, [int]$code, [string]$body, [string]$type = 'application/json') {
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    $r = $ctx.Response
    $r.StatusCode = $code
    $r.ContentType = "$type; charset=utf-8"
    $r.Headers.Add('Cache-Control', 'no-store')
    $r.Headers.Add('X-Content-Type-Options', 'nosniff')
    $r.Headers.Add('Content-Security-Policy', "default-src 'self'; frame-ancestors 'none'")
    $r.ContentLength64 = $bytes.Length
    $r.OutputStream.Write($bytes, 0, $bytes.Length)
    $r.OutputStream.Close()
}
function Send-Json($ctx, $obj, [int]$code = 200) {
    Send-Response $ctx $code (ConvertTo-Json -InputObject $obj -Depth 6 -Compress)
}
function Read-Body($ctx) {
    $sr = New-Object IO.StreamReader($ctx.Request.InputStream, [Text.Encoding]::UTF8)
    $text = $sr.ReadToEnd()
    if ($text) { $text | ConvertFrom-Json } else { [pscustomobject]@{} }
}

function Show-Browse([string]$kind, [string]$initial) {
    $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0; StartPosition = 'CenterScreen' }
    try {
        $owner.Show()
        if ($kind -eq 'folder') {
            $d = New-Object System.Windows.Forms.FolderBrowserDialog
            $d.ShowNewFolderButton = $false
            if ($initial -and (Test-Path -LiteralPath $initial)) { $d.SelectedPath = $initial }
            if ($d.ShowDialog($owner) -eq 'OK') { return $d.SelectedPath }
        }
        else {
            $d = New-Object System.Windows.Forms.OpenFileDialog
            $d.Filter = if ($kind -eq 'script') { 'PowerShell scripts (*.ps1)|*.ps1|All files (*.*)|*.*' } else { 'OVA images (*.ova)|*.ova|All files (*.*)|*.*' }
            if ($initial -and (Test-Path -LiteralPath $initial -PathType Container)) { $d.InitialDirectory = $initial }
            if ($d.ShowDialog($owner) -eq 'OK') { return $d.FileName }
        }
        return $null
    }
    finally { $owner.Close(); $owner.Dispose() }
}

$StaticFiles = @{
    '/'           = @('index.html', 'text/html')
    '/index.html' = @('index.html', 'text/html')
    '/app.js'     = @('app.js',     'text/javascript')
    '/style.css'  = @('style.css',  'text/css')
}

function Invoke-Route($ctx) {
    $req  = $ctx.Request
    $path = $req.Url.AbsolutePath

    # Block DNS-rebinding style requests
    if ($req.Headers['Host'] -ne "127.0.0.1:$script:ActualPort") { Send-Response $ctx 403 'Forbidden' 'text/plain'; return }

    if ($StaticFiles.ContainsKey($path)) {
        $f = Join-Path $UiDir $StaticFiles[$path][0]
        Send-Response $ctx 200 ([IO.File]::ReadAllText($f)) $StaticFiles[$path][1]
        return
    }

    if (-not $path.StartsWith('/api/')) { Send-Response $ctx 404 'Not found' 'text/plain'; return }
    if ($req.Headers['X-Token'] -ne $script:Token) { Send-Json $ctx @{ error = 'Invalid token' } 401; return }

    switch ("$($req.HttpMethod) $path") {
        'GET /api/config' {
            $iniFolder = $S.Files['inifolder']; if (-not ($iniFolder -and (Test-Path -LiteralPath $iniFolder))) { $iniFolder = '' }
            Send-Json $ctx @{
                iniFolder = $iniFolder; ovaFolder = $S.Files['ovafolder']
                maxJobs = $script:MaxJobs; runtimeFolder = $script:RuntimeFolder
                updateTarget = ($S.Controls['updatetarget'] -eq 'Yes')
                demo = ($S.Controls['demo'] -eq 'Yes')
                user = $S.vCenter['DefaultUser']
                hasDefaultPassword = [bool](Get-DefaultVcPassword)
                problems = @($script:Problems)
            }
        }
        'GET /api/uags' {
            $folder = $req.QueryString['folder']
            if (-not $folder -or -not (Test-Path -LiteralPath $folder -PathType Container)) { Send-Json $ctx @{ error = 'Folder not found' } 400; return }
            $items = foreach ($n in (Get-IniList $folder)) {
                $vm = ''; $target = ''
                try {
                    $g = (ImportIni (Join-Path $folder $n))['General']
                    if ($g) {
                        $vm = $g['name']
                        $t = $g['target']; if ($t) { $at = $t.LastIndexOf('@'); $target = $t.Substring($at + 1) }   # never send credentials to the browser
                    }
                } catch { }
                [pscustomobject]@{ file = $n; name = $vm; target = $target }
            }
            Send-Json $ctx @{ uags = @($items) }
        }
        'POST /api/browse' {
            $b = Read-Body $ctx
            Send-Json $ctx @{ path = (Show-Browse $b.kind $b.initial) }
        }
        'POST /api/deploy' {
            $b = Read-Body $ctx
            try {
                Start-Deployment ([pscustomobject]@{
                    folder = $b.folder; ova = $b.ova; uags = $b.uags; updateTarget = $b.updateTarget
                    demo = $b.demo; user = $b.user; pass = $b.pass })
                Send-Json $ctx @{ ok = $true }
            }
            catch { Send-Json $ctx @{ error = $_.Exception.Message } 400 }
        }
        'GET /api/joblog' {
            $n = $req.QueryString['name']
            if (-not ($script:Jobs | Where-Object name -eq $n)) { Send-Json $ctx @{ error = 'Unknown appliance' } 404; return }
            Send-Json $ctx @{ name = $n; text = (Get-JobLog $n); file = $script:LogFiles[$n] }
        }
        'GET /api/settings' { Send-Json $ctx (Get-SettingsModel) }
        'POST /api/settings' {
            $b = Read-Body $ctx
            try { Save-Settings @($b.changes); Send-Json $ctx (Get-SettingsModel) }
            catch { Send-Json $ctx @{ error = $_.Exception.Message } 400 }
        }
        'POST /api/stop'  { Stop-Queue; Send-Json $ctx @{ ok = $true } }
        'POST /api/quit'  { Send-Json $ctx @{ ok = $true }; $script:Quit = $true }
        'GET /api/state' {
            Send-Json $ctx @{
                active = [bool]$script:Run
                jobs   = @($script:Jobs)
                log    = @($script:Log | Select-Object -Last 300)
            }
        }
        default { Send-Json $ctx @{ error = 'Unknown endpoint' } 404 }
    }
}
#endregion

#region main ------------------------------------------------------------------
$script:Token = [Convert]::ToBase64String((1..24 | ForEach-Object { Get-Random -Maximum 256 } | ForEach-Object { [byte]$_ })) -replace '[+/=]', 'x'

$listener = New-Object System.Net.HttpListener
$script:ActualPort = $Port
for ($try = 0; $try -lt 20; $try++) {
    if (-not $Port) {
        $tcp = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
        $tcp.Start(); $script:ActualPort = $tcp.LocalEndpoint.Port; $tcp.Stop()
    }
    $listener.Prefixes.Clear()
    $listener.Prefixes.Add("http://127.0.0.1:$script:ActualPort/")
    try { $listener.Start(); break } catch { if ($Port) { throw } }
}
if (-not $listener.IsListening) { throw 'Could not start the local web server.' }

$url = "http://127.0.0.1:$script:ActualPort/?t=$script:Token"
Write-Host ''
Write-Host 'Bulk Deploy UAG - Web UI' -ForegroundColor Green
Write-Host "Listening on 127.0.0.1 only: $url"
Write-Host 'Press Ctrl+C or use Quit in the UI to stop. Running deployments are not affected.'
Start-Process $url

try {
    while (-not $script:Quit) {
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(500)) { Invoke-Tick; if ($script:Quit) { break } }
        if ($script:Quit) { break }
        $ctx = $task.GetAwaiter().GetResult()
        try { Invoke-Route $ctx }
        catch {
            Write-Log "Server error: $($_.Exception.Message)"
            try { Send-Json $ctx @{ error = $_.Exception.Message } 500 } catch { }
        }
        Invoke-Tick
    }
}
finally {
    $listener.Stop(); $listener.Close()
    Write-Host 'Web UI stopped.'
}
#endregion
