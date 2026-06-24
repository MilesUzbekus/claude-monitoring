$ErrorActionPreference = 'Stop'
$server = '__SERVER__'
$collectorB64 = '__COLLECTOR_B64__'

$candidates = @((Join-Path $env:ProgramData 'ClaudeMonitor'), (Join-Path $env:PUBLIC 'ClaudeMonitor'))
$dir = $null
foreach ($c in $candidates) {
  try {
    New-Item -ItemType Directory -Force -Path $c | Out-Null
    $t = Join-Path $c '.wtest'; [IO.File]::WriteAllText($t, 'x'); Remove-Item $t -Force
    $dir = $c; break
  } catch {}
}
if (-not $dir) { throw 'Нет доступной папки для установки (ProgramData/Public недоступны).' }

[IO.File]::WriteAllBytes((Join-Path $dir 'collect.ps1'), [Convert]::FromBase64String($collectorB64))

$vbs = 'Set s=CreateObject("WScript.Shell") : s.Run "powershell -NoProfile -ExecutionPolicy Bypass -File ""' + $dir + '\collect.ps1""", 0, True'
[IO.File]::WriteAllText((Join-Path $dir 'run.vbs'), $vbs, (New-Object Text.ASCIIEncoding))

$cfgPath = Join-Path $dir 'config.json'
$default = $env:USERNAME
if (Test-Path $cfgPath) { try { $e = (Get-Content $cfgPath -Raw | ConvertFrom-Json).employee; if ($e) { $default = $e } } catch {} }
$name = $env:CLAUDE_EMP
if ([string]::IsNullOrWhiteSpace($name)) {
  try {
    Add-Type -AssemblyName Microsoft.VisualBasic
    $name = [Microsoft.VisualBasic.Interaction]::InputBox('Как показывать этого сотрудника на дашборде? (например, фамилия и имя)', 'Установка мониторинга Claude', $default)
  } catch { $name = $default }
}
if ([string]::IsNullOrWhiteSpace($name)) { $name = $default }

$cfg = '{"employee":' + (ConvertTo-Json $name) + ',"server":' + (ConvertTo-Json $server) + '}'
[IO.File]::WriteAllText($cfgPath, $cfg, (New-Object Text.UTF8Encoding $false))

cmd /c "schtasks /Delete /TN ClaudeUsageCollector /F >nul 2>&1"
$tr = 'wscript.exe ' + $dir + '\run.vbs'
schtasks /Create /TN 'ClaudeUsageCollector' /TR $tr /SC HOURLY /MO 1 /F /RL LIMITED | Out-Null
$ok = ($LASTEXITCODE -eq 0)

# force full re-scan so newly-scanned locations (WSL, other profiles) backfill their history
Remove-Item (Join-Path $dir 'state.json') -ErrorAction SilentlyContinue
try { & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'collect.ps1') | Out-Null } catch {}

if ($ok) {
  $msg = "Готово. Сотрудник: $name`n`nДанные о работе в Claude отправляются на сервер автоматически каждый час. Содержимое чатов не передаётся.`n`nПапка: $dir"
  $icon = 'OKOnly,Information'
} else {
  $msg = "Файлы установлены, но не удалось создать задачу планировщика (возможно, нет прав).`nСотрудник: $name`n`nЗапустите установщик правой кнопкой → «Запуск от имени администратора»."
  $icon = 'OKOnly,Exclamation'
}
if ([string]::IsNullOrWhiteSpace($env:CLAUDE_EMP)) {
  try { Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.Interaction]::MsgBox($msg, $icon, 'Мониторинг Claude') | Out-Null } catch { Write-Host $msg }
} else { Write-Host $msg }
