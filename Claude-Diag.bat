@echo off
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -Command "$c=Get-Content -LiteralPath '%~f0' -Raw -Encoding UTF8; Invoke-Expression $c.Substring($c.LastIndexOf('#__PAYLOAD__#')+13)"
exit /b
#__PAYLOAD__#
$ErrorActionPreference='SilentlyContinue'
$server='http://10.0.0.74:8428'
$hn=$env:COMPUTERNAME; $usr=$env:USERNAME
$inv=[Globalization.CultureInfo]::InvariantCulture
$lines=New-Object System.Collections.ArrayList
function Num($x){ ([double]$x).ToString($inv) }
function Push2($scope,$count,$ageH){
  [void]$lines.Add("claude_diag_count{host=""$hn"",scope=""$scope""} $count")
  [void]$lines.Add("claude_diag_newest_age_h{host=""$hn"",scope=""$scope""} " + (Num $ageH))
}
function Probe($scope,$root,$pat){
  if(Test-Path $root){
    $fs=Get-ChildItem $root -Recurse -Filter $pat -File -ErrorAction SilentlyContinue
    $n=($fs|Measure-Object).Count
    if($n -gt 0){ $mx=($fs|Sort-Object LastWriteTime -Descending|Select-Object -First 1).LastWriteTime; $age=[math]::Round(((Get-Date)-$mx).TotalHours,1) } else { $age=-1 }
  } else { $n=0; $age=-2 }
  Push2 $scope $n $age
}
Probe 'win_user' "$env:USERPROFILE\.claude\projects" '*.jsonl'
$ac=0; $an=$null
Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
  $p="$($_.FullName)\.claude\projects"
  if(Test-Path $p){
    $fs=Get-ChildItem $p -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue
    $ac+=($fs|Measure-Object).Count
    $mx=($fs|Sort-Object LastWriteTime -Descending|Select-Object -First 1).LastWriteTime
    if($mx -and (-not $an -or $mx -gt $an)){ $an=$mx }
  }
}
if($an){ Push2 'win_all' $ac ([math]::Round(((Get-Date)-$an).TotalHours,1)) } else { Push2 'win_all' $ac -1 }
Probe 'cowork_roaming' "$env:APPDATA\Claude\local-agent-mode-sessions" 'audit.jsonl'
Probe 'cowork_local' "$env:LOCALAPPDATA\Claude\local-agent-mode-sessions" 'audit.jsonl'
if($env:CLAUDE_CONFIG_DIR){ Probe 'configdir' "$env:CLAUDE_CONFIG_DIR\projects" '*.jsonl' }
$wsllist=''
try {
  $distros=(wsl.exe -l -q) 2>$null | ForEach-Object { ($_ -replace [char]0,'').Trim() } | Where-Object { $_ }
  foreach($d in $distros){
    $wsllist+="$d "
    $out=wsl.exe -d $d bash -lc 'fs=$(find ~/.claude/projects -name "*.jsonl" 2>/dev/null); n=$(printf "%s\n" "$fs" | grep -c .); t=0; for x in $fs; do s=$(stat -c %Y "$x" 2>/dev/null); [ "$s" -gt "$t" ] && t=$s; done; echo "$n;$t"' 2>$null
    $pp="$out".Trim().Split(';')
    $n=0; $age=-1
    if($pp.Count -ge 1 -and $pp[0] -match '^\d+$'){ $n=[int]$pp[0] }
    if($pp.Count -ge 2 -and $pp[1] -match '^\d+$' -and [long]$pp[1] -gt 0){
      $dt=(Get-Date '1970-01-01Z').AddSeconds([double]$pp[1]).ToLocalTime()
      $age=[math]::Round(((Get-Date)-$dt).TotalHours,1)
    }
    Push2 ('wsl_'+($d -replace '[^a-zA-Z0-9]','_')) $n $age
  }
} catch {}
[void]$lines.Add("claude_diag_user{host=""$hn"",user=""$usr""} 1")
$body=($lines -join "`n")+"`n"
$ok='OK'
try { Invoke-RestMethod -Uri "$server/api/v1/import/prometheus" -Method Post -Body $body -TimeoutSec 25 } catch { $ok='ОШИБКА: '+$_.Exception.Message }
try { $rep="ПК: $hn`r`nУчётка: $usr`r`nWSL: $wsllist`r`nОтправка: $ok`r`n`r`n"+($lines -join "`r`n"); Set-Content -LiteralPath "$env:USERPROFILE\Desktop\claude-diag.txt" -Value $rep -Encoding UTF8 } catch {}
Add-Type -AssemblyName System.Windows.Forms | Out-Null
[System.Windows.Forms.MessageBox]::Show("Диагностика отправлена на сервер.`n`nПК: $hn`nУчётка: $usr`nWSL: $wsllist`nОтправка: $ok`n`nПодробности также в файле claude-diag.txt на Рабочем столе.","Claude - диагностика") | Out-Null
