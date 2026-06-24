# Claude usage collector v2. Sends ONLY aggregate counters (token counts, message
# counts, timestamps) to the metrics server. Chat content NEVER leaves this PC.
# v2: scans ALL local locations where Claude may store sessions —
#     every Windows user profile, WSL distros (\\wsl$), Cowork, CLAUDE_CONFIG_DIR —
#     and emits self-diagnostic scan metrics (where/how-many/how-fresh).
$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($dir)) { $dir = Join-Path $env:LOCALAPPDATA 'ClaudeMonitor' }
$logPath = Join-Path $dir 'collector.log'

function Log([string]$m) {
  $line = "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $m
  try { Add-Content -Path $logPath -Value $line -Encoding UTF8 } catch {}
  Write-Host $line
}
try { if ((Test-Path $logPath) -and ((Get-Item $logPath).Length -gt 1MB)) { Remove-Item $logPath -Force } } catch {}

try { $cfg = Get-Content (Join-Path $dir 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json }
catch { Log "FATAL: no config.json"; exit 1 }
$server = ([string]$cfg.server).TrimEnd('/')
$employee = [string]$cfg.employee
$hostName = $env:COMPUTERNAME

$spoolDir = Join-Path $dir 'spool'
if (-not (Test-Path $spoolDir)) { New-Item -ItemType Directory -Path $spoolDir -Force | Out-Null }
$statePath = Join-Path $dir 'state.json'

$nowUtc = [DateTime]::UtcNow
$lookbackHours = 35 * 24
if (Test-Path $statePath) {
  try {
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    $last = [DateTime]::Parse([string]$st.lastRun, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal))
    $h = [int][Math]::Ceiling(($nowUtc - $last).TotalHours) + 6
    if ($h -lt 78) { $lookbackHours = 78 } elseif ($h -lt 35 * 24) { $lookbackHours = $h }
  } catch {}
}
$cutoffUtc = $nowUtc.AddHours(-$lookbackHours)
$epoch = [DateTime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
function ToMs([DateTime]$d) { return [long](($d - $epoch).TotalMilliseconds) }
$nowMs = ToMs $nowUtc

function EscLabel([string]$s) { return $s.Replace('\', '\\').Replace('"', '\"') }
function Sani([string]$s) { return ($s -replace '[^a-zA-Z0-9]', '_') }

# ---- Build the list of source locations to scan ----
$sources = New-Object 'System.Collections.Generic.List[object]'
function AddSrc($path, $mode, $scope) {
  if ([string]::IsNullOrWhiteSpace($path)) { return }
  $sources.Add(@{ Path = $path; Mode = $mode; Scope = $scope })
}

# 1) Every Windows user profile (own + others if readable)
try {
  foreach ($u in (Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue)) {
    AddSrc (Join-Path $u.FullName '.claude\projects') 'code' 'win'
    AddSrc (Join-Path $u.FullName 'AppData\Roaming\Claude\local-agent-mode-sessions') 'cowork' 'cowork'
  }
} catch {}
# explicit current user (covers redirected/networked profiles)
AddSrc (Join-Path $env:USERPROFILE '.claude\projects') 'code' 'win'
AddSrc (Join-Path $env:APPDATA 'Claude\local-agent-mode-sessions') 'cowork' 'cowork'
# 2) custom config dir
if ($env:CLAUDE_CONFIG_DIR) { AddSrc (Join-Path $env:CLAUDE_CONFIG_DIR 'projects') 'code' 'configdir' }
# 3) WSL distros (sessions live inside the Linux filesystem)
foreach ($root in @('\\wsl$', '\\wsl.localhost')) {
  try {
    if (Test-Path $root) {
      foreach ($d in (Get-ChildItem $root -Directory -ErrorAction SilentlyContinue)) {
        $scope = 'wsl_' + (Sani $d.Name)
        $homeRoot = Join-Path $d.FullName 'home'
        if (Test-Path $homeRoot) {
          foreach ($hu in (Get-ChildItem $homeRoot -Directory -ErrorAction SilentlyContinue)) {
            AddSrc (Join-Path $hu.FullName '.claude\projects') 'code' $scope
          }
        }
        AddSrc (Join-Path $d.FullName 'root\.claude\projects') 'code' $scope
      }
      break
    }
  } catch {}
}

# dedupe by path (case-insensitive)
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
$srcList = @()
foreach ($s in $sources) { if ($seen.Add($s.Path.ToLowerInvariant())) { $srcList += $s } }

$tok = @{}; $msg = @{}; $act = @{}; $sess = @{}
$lastAct = [DateTime]::MinValue
$filesScanned = 0; $eventsSeen = 0
$scanFiles = @{}; $scanNewest = @{}   # self-diagnostics per scope

foreach ($src in $srcList) {
  if (-not (Test-Path $src.Path)) { continue }
  $mode = $src.Mode; $scope = $src.Scope
  $all = Get-ChildItem -Path $src.Path -Recurse -Filter *.jsonl -File -ErrorAction SilentlyContinue
  if (-not $all) { continue }
  $cnt = ($all | Measure-Object).Count
  $scanFiles[$scope] = [int]$scanFiles[$scope] + $cnt
  $mx = ($all | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1).LastWriteTimeUtc
  if ($mx -and ((-not $scanNewest.ContainsKey($scope)) -or $mx -gt $scanNewest[$scope])) { $scanNewest[$scope] = $mx }

  $files = $all | Where-Object { $_.LastWriteTimeUtc -ge $cutoffUtc }
  foreach ($f in $files) {
    $filesScanned++
    $sid = [IO.Path]::GetFileNameWithoutExtension($f.Name)
    if ($sid -eq 'audit') { $sid = $f.Directory.Name }
    try {
      foreach ($line in [IO.File]::ReadLines($f.FullName)) {
        if ($line.IndexOf('"timestamp"') -lt 0 -and $line.IndexOf('"_audit_timestamp"') -lt 0) { continue }
        $j = $null
        try { $j = ConvertFrom-Json -InputObject $line } catch { continue }
        $rawTs = $null
        if ($j.PSObject.Properties['timestamp']) { $rawTs = $j.timestamp }
        if (-not $rawTs -and $j.PSObject.Properties['_audit_timestamp']) { $rawTs = $j._audit_timestamp }
        if (-not $rawTs) { continue }
        $ts = $null
        try {
          if ($rawTs -is [string]) {
            $ts = [DateTime]::Parse($rawTs, [Globalization.CultureInfo]::InvariantCulture, ([Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal))
          } else {
            $v = [double]$rawTs
            if ($v -gt 1e12) { $ts = $epoch.AddMilliseconds($v) } else { $ts = $epoch.AddSeconds($v) }
          }
        } catch { continue }
        if ($ts -lt $cutoffUtc -or $ts -gt $nowUtc.AddHours(1)) { continue }

        $role = $null
        if ($j.type -eq 'user' -or $j.type -eq 'assistant') { $role = [string]$j.type }
        elseif ($j.PSObject.Properties['message'] -and $j.message -and $j.message.PSObject.Properties['role']) { $role = [string]$j.message.role }
        if ($role -ne 'user' -and $role -ne 'assistant') { continue }
        $eventsSeen++
        if ($ts -gt $lastAct) { $lastAct = $ts }

        $hourUtc = [DateTime]::new($ts.Year, $ts.Month, $ts.Day, $ts.Hour, 0, 0, [DateTimeKind]::Utc)
        $hourMs = ToMs $hourUtc
        $dayMs = ToMs ([DateTime]::new($ts.Year, $ts.Month, $ts.Day, 0, 0, 0, [DateTimeKind]::Utc))

        $aKey = "$mode|$hourMs"
        if (-not $act.ContainsKey($aKey)) { $act[$aKey] = New-Object 'System.Collections.Generic.HashSet[int]' }
        [void]$act[$aKey].Add([int][Math]::Floor($ts.Minute / 5))

        $sKey = "$mode|$dayMs"
        if (-not $sess.ContainsKey($sKey)) { $sess[$sKey] = New-Object 'System.Collections.Generic.HashSet[string]' }
        [void]$sess[$sKey].Add($sid)

        $side = $false
        if ($j.PSObject.Properties['isSidechain'] -and $j.isSidechain) { $side = $true }
        if ($j.PSObject.Properties['parent_tool_use_id'] -and $j.parent_tool_use_id) { $side = $true }

        if ($role -eq 'assistant') {
          $u = $null
          if ($j.PSObject.Properties['message'] -and $j.message -and $j.message.PSObject.Properties['usage']) { $u = $j.message.usage }
          if ($u) {
            foreach ($p in @(@('input', 'input_tokens'), @('output', 'output_tokens'), @('cache_read', 'cache_read_input_tokens'), @('cache_create', 'cache_creation_input_tokens'))) {
              $tname = $p[0]; $field = $p[1]
              if ($u.PSObject.Properties[$field] -and $u.$field) {
                $tKey = "$mode|$tname|$hourMs"
                if (-not $tok.ContainsKey($tKey)) { $tok[$tKey] = [long]0 }
                $tok[$tKey] = [long]$tok[$tKey] + [long]$u.$field
              }
            }
          }
          if (-not $side) { $mKey = "$mode|assistant|$hourMs"; $msg[$mKey] = [int]$msg[$mKey] + 1 }
        } else {
          $isReal = $false
          $c = $null
          if ($j.PSObject.Properties['message'] -and $j.message -and $j.message.PSObject.Properties['content']) { $c = $j.message.content }
          if ($c -is [string]) {
            if ($c.Length -gt 0 -and -not $c.StartsWith('<')) { $isReal = $true }
          } elseif ($c) {
            foreach ($part in @($c)) { if ($part.type -eq 'text') { $isReal = $true; break } }
          }
          if ($isReal -and -not $side) { $mKey = "$mode|user|$hourMs"; $msg[$mKey] = [int]$msg[$mKey] + 1 }
        }
      }
    } catch { Log "WARN file $($f.Name): $($_.Exception.Message)" }
  }
}

$L = New-Object 'System.Collections.Generic.List[string]'
$base = 'employee="' + (EscLabel $employee) + '",host="' + (EscLabel $hostName) + '"'

foreach ($k in @($tok.Keys)) {
  $p = $k.Split('|'); $mode = $p[0]; $tname = $p[1]; $hourMs = [long]$p[2]
  if ($hourMs + 3600000 -le $nowMs) {
    $L.Add('claude_local_tokens{' + $base + ',mode="' + $mode + '",type="' + $tname + '"} ' + $tok[$k] + ' ' + ($hourMs + 3599000))
  }
}
foreach ($k in @($msg.Keys)) {
  $p = $k.Split('|'); $mode = $p[0]; $role = $p[1]; $hourMs = [long]$p[2]
  if ($hourMs + 3600000 -le $nowMs) {
    $L.Add('claude_local_messages{' + $base + ',mode="' + $mode + '",role="' + $role + '"} ' + $msg[$k] + ' ' + ($hourMs + 3599000))
  }
}
foreach ($k in @($act.Keys)) {
  $p = $k.Split('|'); $mode = $p[0]; $hourMs = [long]$p[1]
  if ($hourMs + 3600000 -le $nowMs) {
    $mins = [Math]::Min(60, $act[$k].Count * 5)
    $L.Add('claude_local_active_minutes{' + $base + ',mode="' + $mode + '"} ' + $mins + ' ' + ($hourMs + 3599000))
  }
}
foreach ($k in @($sess.Keys)) {
  $p = $k.Split('|'); $mode = $p[0]; $dayMs = [long]$p[1]
  $L.Add('claude_local_sessions{' + $base + ',mode="' + $mode + '"} ' + $sess[$k].Count + ' ' + $dayMs)
}
if ($lastAct -gt [DateTime]::MinValue) {
  $L.Add('claude_local_last_activity{' + $base + '} ' + [long](((ToMs $lastAct)) / 1000) + ' ' + $nowMs)
}
# self-diagnostics: which locations had data and how fresh
foreach ($scope in @($scanFiles.Keys)) {
  $L.Add('claude_local_scan_files{' + $base + ',scope="' + $scope + '"} ' + $scanFiles[$scope] + ' ' + $nowMs)
  $ageh = -1
  if ($scanNewest.ContainsKey($scope)) { $ageh = [int][Math]::Round(($nowUtc - $scanNewest[$scope]).TotalHours) }
  $L.Add('claude_local_scan_newest_age_h{' + $base + ',scope="' + $scope + '"} ' + $ageh + ' ' + $nowMs)
}
$L.Add('claude_local_collector_heartbeat{' + $base + '} 1 ' + $nowMs)

function Send-Lines([string]$body) {
  $bytes = [Text.Encoding]::UTF8.GetBytes($body)
  $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri ($server + '/api/v1/import/prometheus') -Body $bytes -ContentType 'text/plain; charset=utf-8' -TimeoutSec 60
  if ($r.StatusCode -ge 300) { throw ('HTTP ' + $r.StatusCode) }
}

$payload = ($L -join "`n") + "`n"
$sent = $false
try {
  Send-Lines $payload
  $sent = $true
  $scopes = (@($scanFiles.Keys | ForEach-Object { "$_=$($scanFiles[$_])" }) -join ',')
  Log "OK: sent $($L.Count) samples (window ${lookbackHours}h, files $filesScanned, events $eventsSeen, scopes [$scopes])"
} catch {
  $sp = Join-Path $spoolDir ("{0:yyyyMMddHHmmss}.txt" -f (Get-Date))
  [IO.File]::WriteAllText($sp, $payload, [Text.Encoding]::UTF8)
  Log "server unreachable, spooled $($L.Count) samples: $($_.Exception.Message)"
}
if ($sent) {
  foreach ($spf in (Get-ChildItem $spoolDir -Filter *.txt -ErrorAction SilentlyContinue | Sort-Object Name)) {
    try {
      Send-Lines ([IO.File]::ReadAllText($spf.FullName))
      Remove-Item $spf.FullName -Force
      Log "spool flushed: $($spf.Name)"
    } catch { break }
  }
  [IO.File]::WriteAllText($statePath, ('{"lastRun":"' + $nowUtc.ToString('o') + '"}'), [Text.Encoding]::UTF8)
}
