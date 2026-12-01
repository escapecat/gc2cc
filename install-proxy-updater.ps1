#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string] $ConfigPath = (Join-Path $env:ProgramData 'gc2cc-updater\config.json'),
    [string] $SourceDirectory = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
$config = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json
$ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($config.pages_base_url -cne 'https://escapecat.github.io/gc2cc') { throw 'Updater origin is not allowlisted' }
$stateRoot = Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))
. (Join-Path $SourceDirectory 'update-proxy.ps1') -LibraryOnly
$programRoot = Get-ProxyProgramRoot
Assert-ProxyNoReparsePath $programRoot
Assert-ProxyNoReparsePath $stateRoot
foreach ($directory in @($programRoot,$stateRoot)) {
    if (Test-Path -LiteralPath $directory) { Assert-ProxyProtectedPath $directory $directory | Out-Null }
    else { New-ProxyProtectedDirectory $directory $directory }
}
Set-ProxyProtectedDirectory $programRoot
Set-ProxyProtectedDirectory $stateRoot
Assert-ProxyProtectedPath $ConfigPath $stateRoot | Out-Null
Set-ProxyProtectedFile $ConfigPath
$config | Add-Member -NotePropertyName owner_sid -NotePropertyValue $ownerSid -Force
Write-ProxyJson $ConfigPath $config
Set-ProxyProtectedFile $ConfigPath
Get-ProxyServiceLogPath $config $stateRoot | Out-Null
Assert-ProxyProtectedPath $programRoot | Out-Null
Assert-ProxyProtectedPath $stateRoot $stateRoot | Out-Null
foreach ($name in @('pending-proxy-update.json', 'proxy-update-status.json', 'proxy-runtime.json', 'proxy-rollback.json','proxy-discovery.lock','proxy-update.lock')) {
    $existing = Join-Path $stateRoot $name
    if (Test-Path -LiteralPath $existing) { Assert-ProxyProtectedPath $existing $stateRoot | Out-Null }
}
$runtimeRoot = Get-ProxyRuntimeRoot
Assert-ProxyNoReparsePath $runtimeRoot
if (Test-Path -LiteralPath $runtimeRoot) { Assert-ProxyProtectedPath $runtimeRoot | Out-Null }
else { New-ProxyProtectedDirectory $runtimeRoot }
Set-ProxyProtectedDirectory $runtimeRoot
Assert-ProxyProtectedPath $runtimeRoot | Out-Null
Install-ProxyTrustedNssm
Get-ProxyTrustedNssm | Out-Null
foreach ($name in @('upgrade-runtime.ps1', 'update-proxy.ps1')) {
    $destination = Join-Path $programRoot $name
    Assert-ProxyNoReparsePath $destination
    if (Test-Path -LiteralPath $destination) { Assert-ProxyProtectedPath $destination | Out-Null }
    $temporary = Join-Path $programRoot ('script-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Copy-Item -LiteralPath (Join-Path $SourceDirectory $name) -Destination $temporary
        Set-ProxyProtectedFile $temporary
        if (Test-Path -LiteralPath $destination) { [IO.File]::Replace($temporary, $destination, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $destination) }
    } finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force } }
}
$script = Join-Path $programRoot 'upgrade-runtime.ps1'
$powershell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew
$execute = New-ScheduledTaskAction -Execute $powershell -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -ProxyOnly"
$discover = New-ScheduledTaskAction -Execute $powershell -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -ProxyOnly -CheckOnly"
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
foreach ($taskName in @('upgrade-proxy', 'auto-update-proxy')) {
    $folder.GetTask($taskName).SetSecurityDescriptor("D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$ownerSid)", 0)
}
Write-Output 'Proxy updater installed without changing proxy services, CLIs, credentials, or model configuration.'
