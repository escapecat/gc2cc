#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string] $ConfigPath = (Join-Path $env:ProgramData 'gc2cc-updater\config.json'),
    [string] $SourceDirectory = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
$config = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json
if ($config.pages_base_url -cne 'https://escapecat.github.io/gc2cc') { throw 'Updater origin is not allowlisted' }
$programRoot = Join-Path $env:ProgramFiles 'gc2cc-updater'
$stateRoot = Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))
New-Item -ItemType Directory -Path $programRoot, $stateRoot -Force | Out-Null
. (Join-Path $SourceDirectory 'update-proxy.ps1') -LibraryOnly
Set-ProxyProtectedDirectory $programRoot
Set-ProxyProtectedDirectory $stateRoot
foreach ($name in @('upgrade-runtime.ps1', 'update-proxy.ps1')) {
    Copy-Item -LiteralPath (Join-Path $SourceDirectory $name) -Destination (Join-Path $programRoot $name) -Force
}
$script = Join-Path $programRoot 'upgrade-runtime.ps1'
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew
$execute = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -ProxyOnly"
$discover = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -ProxyOnly -CheckOnly"
$machineDigest = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($env:COMPUTERNAME))
$offsetSeconds = [BitConverter]::ToUInt32($machineDigest, 0) % 900
$nextCheck = [DateTime]::Today.AddHours(4).AddMinutes(15).AddSeconds($offsetSeconds)
while ($nextCheck -le (Get-Date)) { $nextCheck = $nextCheck.AddMinutes(15) }
$trigger = New-ScheduledTaskTrigger -Once -At $nextCheck -RepetitionInterval (New-TimeSpan -Minutes 15)
Register-ScheduledTask -TaskPath '\gc2cc\' -TaskName 'upgrade-proxy' -Action $execute -Principal $principal -Settings $settings -Description 'Switch only the validated proxy runtime after Mori has fenced and drained idle native lanes.' -Force | Out-Null
Register-ScheduledTask -TaskPath '\gc2cc\' -TaskName 'auto-update-proxy' -Action $discover -Trigger $trigger -Principal $principal -Settings $settings -Description 'Discover a validated owned proxy release; Mori performs the idle-fenced maintenance handoff.' -Force | Out-Null
$scheduler = New-Object -ComObject 'Schedule.Service'
$scheduler.Connect()
$folder = $scheduler.GetFolder('\gc2cc')
$ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
foreach ($taskName in @('upgrade-proxy', 'auto-update-proxy')) {
    $folder.GetTask($taskName).SetSecurityDescriptor("D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$ownerSid)", 0)
}
Write-Output 'Proxy updater installed without changing proxy services, CLIs, credentials, or model configuration.'
