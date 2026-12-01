[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'update-proxy.ps1') -LibraryOnly
$manifest = Get-Content -Raw -LiteralPath (Join-Path $repo 'proxy-release.json') | ConvertFrom-Json
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-proxy-behavior-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$config = @{ install_dir = (Join-Path $testRoot 'installation'); port = 4141; service_name = 'fixture'; npm_registry = 'https://example.invalid/'; pages_base_url = 'https://escapecat.github.io/gc2cc' }
New-Item -ItemType Directory -Path $config.install_dir | Out-Null
$script:events = @()
$script:installed = '2.3.3'
$script:idleChecks = 0
$script:busyAt = 0
$script:failHealth = $false
$script:fetchFailure = $false
$script:fetchOtherIdentity = $false
function Get-ProxyVersion { param($Config) return $script:installed }
function Assert-ProxyIdle {
    param($Config)
    $script:idleChecks++
    if ($script:busyAt -eq $script:idleChecks) { throw 'PROXY_WAITING_FOR_IDLE: fixture active turn' }
}
function New-ProxyCandidate {
    param($Config, $Manifest, $StateDirectory)
    $script:events += 'stage'
    return @{ node = (Join-Path $Config.install_dir 'new-node.exe'); entry = (Join-Path $Config.install_dir 'new-main.js'); prefix = (Join-Path $Config.install_dir 'new-prefix') }
}
function Get-ProxyServiceSetting {
    param($Config, $Setting)
    if ($Setting -eq 'Application') { return 'C:\original\node.exe' }
    return 'C:\original\main.js start --port 4141 --host 127.0.0.1'
}
function Set-ProxyServiceSetting { param($Config, $Setting, $Value) $script:events += "$Setting=$Value" }
function Stop-ProxyService { param($Config) $script:events += 'stop' }
function Start-ProxyService { param($Config) $script:events += 'start' }
function Test-ProxyHealth {
    param($Config)
    $script:events += 'health'
    if ($script:failHealth) { $script:failHealth = $false; throw 'fixture new service failure' }
}
function Assert-Equal { param($Actual, $Expected, $Reason) if ($Actual -cne $Expected) { throw "$Reason expected=$Expected actual=$Actual" } }
function Invoke-WebRequest {
    param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec)
    [IO.File]::WriteAllText($OutFile, 'fixture downloaded bytes')
}
function Invoke-RestMethod {
    param($Uri, $TimeoutSec)
    if ($script:fetchFailure) { throw 'fixture temporary network failure' }
    $value = $manifest | ConvertTo-Json | ConvertFrom-Json
    if ($script:fetchOtherIdentity) { $value.sha256 = 'f' * 64 }
    return $value
}
try {
    Assert-ProxyManifest $manifest
    $bad = $manifest | ConvertTo-Json | ConvertFrom-Json
    $bad.package_url = 'https://example.invalid/package.tgz'
    try { Assert-ProxyManifest $bad; throw 'accepted untrusted release' } catch { if ($_ -notmatch 'origin') { throw } }
    foreach ($case in @(@('2.3.3', -1), @('2.10.1-gc2cc.1', 0), @('2.10.1-gc2cc.2', 1), @('3.0.0', 1))) {
        Assert-Equal (Compare-ProxyVersion $case[0] '2.10.1-gc2cc.1') $case[1] 'version ordering'
    }
    try { Assert-ProxyChildPath $config.install_dir (Join-Path $testRoot 'outside'); throw 'accepted outside path' } catch { if ($_ -notmatch 'outside the installation') { throw } }
    $downloadPath = Join-Path $testRoot 'package.tgz'
    [IO.File]::WriteAllText($downloadPath, 'retained previous archive')
    try { Get-VerifiedProxyDownload 'https://example.invalid/' ('1' * 64) $downloadPath; throw 'accepted corrupt download' } catch { if ($_ -notmatch 'SHA-256 mismatch') { throw } }
    Assert-Equal ([IO.File]::ReadAllText($downloadPath)) 'retained previous archive' 'bad download must not replace retained archive'
    $fixtureDigest = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes('fixture downloaded bytes'))).Replace('-', '').ToLowerInvariant()
    Get-VerifiedProxyDownload 'https://example.invalid/' $fixtureDigest $downloadPath
    Assert-Equal ([IO.File]::ReadAllText($downloadPath)) 'fixture downloaded bytes' 'verified download'

    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot -DiscoverOnly) 'pending' 'discovery'
    Assert-Equal $script:events.Count 0 'discovery must not stage, stop, or mutate the service'
    $pending = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'pending-proxy-update.json') | ConvertFrom-Json
    Assert-Equal $pending.version $manifest.version 'pending target identity'
    Assert-Equal $pending.sha256 $manifest.sha256 'pending package identity'
    Assert-ProxyDiscoveredIdentity $pending $manifest
    $pending.sha256 = 'f' * 64
    try { Assert-ProxyDiscoveredIdentity $pending $manifest; throw 'accepted changed release identity' } catch { if ($_ -notmatch 'identity changed') { throw } }

    $configPath = Join-Path $testRoot 'config.json'
    Write-ProxyJson $configPath $config
    foreach ($failureMode in @('network', 'identity')) {
        $script:fetchFailure = $failureMode -eq 'network'
        $script:fetchOtherIdentity = $failureMode -eq 'identity'
        try { Invoke-ProxyMaintenance $configPath; throw 'accepted unavailable or changed manifest' } catch { if ($_ -notmatch 'network failure|identity changed') { throw } }
        $failedAttempt = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json
        Assert-Equal $failedAttempt.state 'failed' 'pre-switch failure terminates'
        Assert-Equal $failedAttempt.sha256 $manifest.sha256 'pre-switch failure remains bound to discovered target'
        Assert-Equal $script:events.Count 0 'pre-switch failure cannot alter a service'
    }
    $script:fetchFailure = $false; $script:fetchOtherIdentity = $false

    $script:busyAt = 1
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'waiting_for_idle' 'busy maintenance'
    Assert-Equal $script:events.Count 0 'busy must leave candidate and live service untouched'
    $script:idleChecks = 0; $script:busyAt = 2
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'waiting_for_idle' 'work arrived while staging'
    Assert-Equal ($script:events -join ',') 'stage' 'second idle fence must precede any service stop'

    $script:events = @(); $script:busyAt = 0
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'completed' 'healthy candidate'
    $pointerPath = Join-Path $config.install_dir 'proxy-runtime.json'
    $pointer = Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json
    Assert-Equal $pointer.version $manifest.version 'healthy pointer'
    Assert-Equal $pointer.sha256 $manifest.sha256 'healthy hash'
    if (-not ($script:events -match '--host 127.0.0.1')) { throw 'switch discarded existing service options' }
    $completed = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json
    Assert-Equal $completed.state 'completed' 'completion status'
    if (-not $completed.updated_at -or $completed.sha256 -ne $manifest.sha256) { throw 'completion lacks fresh bound identity' }

    $oldPointer = @{ version = '2.3.3-gc2cc.1'; sha256 = ('2' * 64); node = 'old-node'; entry = 'old-entry'; prefix = 'old-prefix' }
    Write-ProxyJson $pointerPath $oldPointer
    $script:events = @(); $script:failHealth = $true
    try { Invoke-ProxyUpdate $config $manifest $testRoot; throw 'accepted bad candidate' } catch { if ($_ -notmatch 'rolled back') { throw } }
    Assert-Equal ((Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json).version) $oldPointer.version 'rollback retained previous pointer'
    if (-not ($script:events -contains 'Application=C:\original\node.exe') -or -not ($script:events -contains 'AppParameters=C:\original\main.js start --port 4141 --host 127.0.0.1')) { throw 'rollback did not restore both service settings' }
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json).state) 'failed' 'rollback remains an explicit failure'

    $script:events = @(); $script:installed = '3.0.0'
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot -DiscoverOnly) 'up_to_date' 'no downgrade discovery'
    Assert-Equal $script:events.Count 0 'discovery of older release does not change live service'
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'up_to_date' 'no downgrade execute'
    Assert-Equal ($script:events -join ',') 'health' 'already current only verifies health'
    Write-Host 'proxy updater behavior tests passed (manifest, version, discovery, busy fences, switch, rollback, stale target)'
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notlike 'gc2cc-proxy-behavior-*') { throw 'Unsafe fixture cleanup path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
