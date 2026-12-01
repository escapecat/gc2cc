[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'update-proxy.ps1') -LibraryOnly
$manifest = Get-Content -Raw -LiteralPath (Join-Path $repo 'proxy-release.json') | ConvertFrom-Json
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-proxy-behavior-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$config = @{ install_dir = (Join-Path $testRoot 'installation'); user_home = (Join-Path $testRoot 'fixture user'); owner_sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; port = 4141; service_name = 'fixture'; npm_registry = 'https://example.invalid/'; pages_base_url = 'https://escapecat.github.io/gc2cc' }
New-Item -ItemType Directory -Path $config.install_dir | Out-Null
$script:fixtureProgramRoot = Join-Path $testRoot 'protected-program'
function Get-ProxyProgramRoot { return $script:fixtureProgramRoot }
function Assert-ProxyProtectedPath { param($Path, $Root) return $Path }
function Assert-ProxyOriginalService { param($Config, $Parameters, $Directory) return 'legacy-nssm.exe' }
function Set-ProxyServiceImagePath { param($Config) $script:events += 'protected-service-image' }
function Get-ProxyRuntimeAttestation {
    param($Config, $Node, $Entry)
    if ($script:failAttestation) { $script:failAttestation = $false; throw 'fixture runtime process identity mismatch' }
    return @{ verified = $true; pid = 123; executable = $Node; entry = $Entry; service_pid = 122; verified_at = (Get-ProxyUtcNow).ToString('o') }
}
$proxyConfigPath = Join-Path $config.user_home '.local\share\copilot-api\config.json'
New-Item -ItemType Directory -Path (Split-Path -Parent $proxyConfigPath) -Force | Out-Null
$originalConfigBytes = [Text.UTF8Encoding]::new($true).GetPreamble() + [Text.Encoding]::UTF8.GetBytes("{`r`n  `"fixture`": `"original`"`r`n}`r`n")
[IO.File]::WriteAllBytes($proxyConfigPath, $originalConfigBytes)
$tokenPath = Join-Path (Split-Path -Parent $proxyConfigPath) 'github_token'
[IO.File]::WriteAllText($tokenPath, 'fixture token must never change')
$script:events = @()
$script:installed = '2.3.3'
$script:idleChecks = 0
$script:busyAt = 0
$script:failHealth = $false
$script:fetchFailure = $false
$script:fetchOtherIdentity = $false
$script:fakeNow = [DateTimeOffset]::UtcNow
$script:stageFailure = $false
$script:failAttestation = $false
$script:currentApplication = 'C:\original\node.exe'
$script:migrateConfig = $false
$script:expectRestoredConfig = $false
$script:snapshotAcls = @()
$script:logAcls = @()
$script:customHomeEnvironment = $false
function Set-Acl {
    param($LiteralPath, $AclObject)
    if ($LiteralPath -like '*proxy-config-snapshots*') { $script:snapshotAcls += ,$AclObject }
    elseif ($LiteralPath -like '*service-logs*') { $script:logAcls += ,$AclObject }
}
function Get-ProxyServiceEnvironment {
    param($Config)
    $extra = @("USERPROFILE=$($Config.user_home)", "HOME=$($Config.user_home)")
    if ($script:customHomeEnvironment) { $extra += 'COPILOT_API_HOME=C:\custom' }
    return @{ account = 'LocalSystem'; environment = @(); extra = $extra }
}
function Get-ProxyUtcNow { return $script:fakeNow }
function Get-ProxyVersion { param($Config) return $script:installed }
function Assert-ProxyIdle {
    param($Config)
    $script:idleChecks++
    if ($script:busyAt -eq $script:idleChecks) { throw 'PROXY_WAITING_FOR_IDLE: fixture active turn' }
}
function New-ProxyCandidate {
    param($Config, $Manifest, $StateDirectory)
    $script:events += 'stage'
    if ($script:stageFailure) { throw 'PROXY_RETRYABLE: fixture dependency download failed before service mutation' }
    $runtimeRoot = Get-ProxyRuntimeRoot
    return @{ node = (Join-Path $runtimeRoot 'new-node.exe'); entry = (Join-Path $runtimeRoot 'new-prefix\main.js'); prefix = (Join-Path $runtimeRoot 'new-prefix') }
}
function Get-ProxyServiceSetting {
    param($Config, $Setting)
    if ($Setting -eq 'Application') { return 'C:\original\node.exe' }
    if ($Setting -eq 'AppDirectory') { return $Config.install_dir }
    return 'C:\original\main.js start --port 4141 --host 127.0.0.1'
}
function Set-ProxyServiceSetting {
    param($Config, $Setting, $Value)
    $script:events += "$Setting=$Value"
    if ($Setting -eq 'Application') { $script:currentApplication = $Value }
}
function Stop-ProxyService { param($Config) $script:events += 'stop' }
function Start-ProxyService {
    param($Config)
    $script:events += 'start'
    if ($script:currentApplication -ne 'C:\original\node.exe' -and $script:migrateConfig) {
        [IO.File]::WriteAllText($proxyConfigPath, '{"migrated":true}')
    } elseif ($script:expectRestoredConfig) {
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes($proxyConfigPath))) ([Convert]::ToBase64String($originalConfigBytes)) 'old service must observe exact original bytes before restart'
    }
}
function Test-ProxyHealth {
    param($Config)
    $script:events += 'health'
    if ($script:failHealth) { $script:failHealth = $false; throw 'PROXY_RETRYABLE: fixture new service failure after switching' }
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
    try { Get-ProxyDefaultConfigPath $config 'main.js --api-home=C:\custom start --port 4141'; throw 'accepted custom API home' } catch { if ($_ -notmatch 'custom or missing API home') { throw } }
    $script:customHomeEnvironment = $true
    try { Get-ProxyDefaultConfigPath $config 'main.js start --port 4141'; throw 'accepted custom environment API home' } catch { if ($_ -notmatch 'customized or differs') { throw } }
    $script:customHomeEnvironment = $false
    try { Assert-ProxyConfigPath $config $tokenPath; throw 'accepted credential as config file' } catch { if ($_ -notmatch 'verified default config file') { throw } }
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
    $script:fetchFailure = $true
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        if ($attempt -le 4) {
            Assert-Equal (Invoke-ProxyMaintenance $configPath) 'retryable_failed' 'temporary network failure is retryable'
        } else {
            try { Invoke-ProxyMaintenance $configPath; throw 'accepted endless retry' } catch { if ($_ -notmatch 'PROXY_RETRYABLE:') { throw } }
        }
        $failedAttempt = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json
        Assert-Equal $failedAttempt.attempts $attempt 'retry counter persists'
        Assert-Equal $failedAttempt.sha256 $manifest.sha256 'pre-switch failure remains bound to discovered target'
        Assert-Equal $script:events.Count 0 'pre-switch failure cannot alter a service'
        if ($attempt -le 4) {
            $expected = $script:fakeNow.AddMinutes(15 * [Math]::Pow(2, $attempt - 1))
            Assert-Equal ((Convert-ProxyTimestamp $failedAttempt.retry_after).UtcDateTime.Ticks) $expected.UtcDateTime.Ticks 'bounded exponential backoff'
            Assert-Equal (Invoke-ProxyMaintenance $configPath) 'retryable_failed' 'not-due retry does nothing'
            Invoke-ProxyUpdate $config $manifest $testRoot -DiscoverOnly | Out-Null
            Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json).attempts) $attempt 'discovery cannot reset retry counter'
            $script:fakeNow = $expected.AddSeconds(1)
        } else { Assert-Equal $failedAttempt.state 'failed' 'retry exhaustion terminates explicitly' }
    }
    try { Invoke-ProxyMaintenance $configPath; throw 'accepted terminal replay' } catch { if ($_ -notmatch 'automatic replay is forbidden') { throw } }
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json).attempts) 5 'terminal replay must retain exhausted counter'
    Write-ProxyJson (Join-Path $testRoot 'proxy-update-status.json') @{ state = 'completed'; version = $manifest.version; sha256 = $manifest.sha256 }
    $script:fetchFailure = $false; $script:fetchOtherIdentity = $true
    try { Invoke-ProxyMaintenance $configPath; throw 'accepted changed manifest' } catch { if ($_ -notmatch 'identity changed') { throw } }
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json).state) 'failed' 'identity change is not transient'
    $script:fetchFailure = $false; $script:fetchOtherIdentity = $false

    $script:busyAt = 1
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'waiting_for_idle' 'busy maintenance'
    Assert-Equal $script:events.Count 0 'busy must leave candidate and live service untouched'
    $script:idleChecks = 0; $script:busyAt = 2
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'waiting_for_idle' 'work arrived while staging'
    Assert-Equal ($script:events -join ',') 'stage' 'second idle fence must precede any service stop'

    $script:events = @(); $script:busyAt = 0
    $script:stageFailure = $true
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'retryable_failed' 'pre-switch dependency error is safe to retry'
    Assert-Equal ($script:events -join ',') 'stage' 'staging failure cannot stop a service'
    $script:stageFailure = $false; $script:events = @()
    $script:migrateConfig = $true
    Assert-Equal (Invoke-ProxyUpdate $config $manifest $testRoot) 'completed' 'healthy candidate'
    Assert-Equal ([IO.File]::ReadAllText($proxyConfigPath)) '{"migrated":true}' 'successful switch keeps migrated config'
    $pointerPath = Join-Path $testRoot 'proxy-runtime.json'
    $pointer = Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json
    Assert-Equal $pointer.version $manifest.version 'healthy pointer'
    Assert-Equal $pointer.sha256 $manifest.sha256 'healthy hash'
    if (-not ($script:events -match '--host 127.0.0.1')) { throw 'switch discarded existing service options' }
    $completed = Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json
    Assert-Equal $completed.state 'completed' 'completion status'
    Assert-Equal $completed.runtime_attestation.verified $true 'completion requires exact process attestation'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $config.install_dir 'proxy-runtime.json')) $false 'SYSTEM never writes a user-directory authority pointer'
    if (-not $completed.updated_at -or $completed.sha256 -ne $manifest.sha256) { throw 'completion lacks fresh bound identity' }

    $oldPointer = @{ version = '2.3.3-gc2cc.1'; sha256 = ('2' * 64); node = 'old-node'; entry = 'old-entry'; prefix = 'old-prefix' }
    Write-ProxyJson $pointerPath $oldPointer
    [IO.File]::WriteAllBytes($proxyConfigPath, $originalConfigBytes)
    $script:expectRestoredConfig = $true
    $script:events = @(); $script:failHealth = $true
    try { Invoke-ProxyUpdate $config $manifest $testRoot; throw 'accepted bad candidate' } catch { if ($_ -notmatch 'rolled back') { throw } }
    Assert-Equal ((Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json).version) $oldPointer.version 'rollback retained previous pointer'
    if (-not ($script:events -contains 'Application=C:\original\node.exe') -or -not ($script:events -contains 'AppParameters=C:\original\main.js start --port 4141 --host 127.0.0.1')) { throw 'rollback did not restore both service settings' }
    Assert-Equal @($script:events | Where-Object { $_ -eq 'protected-service-image' }).Count 2 'rollback keeps the trusted service host instead of restoring the legacy NSSM path'
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-config-snapshots\proxy-rollback.json') | ConvertFrom-Json).original_image_path) 'legacy-nssm.exe' 'legacy host path is audit evidence only'
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json).state) 'failed' 'rollback remains an explicit failure'
    Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes($proxyConfigPath))) ([Convert]::ToBase64String($originalConfigBytes)) 'failed switch restores config BOM and line endings'
    $snapshot = (Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-config-snapshots\proxy-rollback.json') | ConvertFrom-Json).config_snapshot
    [IO.File]::WriteAllText($snapshot.backup, 'corrupted fixture backup')
    try { Restore-ProxyConfigSnapshot $config $snapshot; throw 'accepted corrupt config backup' } catch { if ($_ -notmatch 'integrity check failed') { throw } }
    Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes($proxyConfigPath))) ([Convert]::ToBase64String($originalConfigBytes)) 'corrupt backup cannot overwrite config'
    Assert-Equal ([IO.File]::ReadAllText($tokenPath)) 'fixture token must never change' 'config rollback never modifies credentials'
    foreach ($acl in $script:snapshotAcls) {
        Assert-Equal $acl.AreAccessRulesProtected $true 'snapshot directory disables inherited user access'
        $allowed = @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value })
        Assert-Equal (($allowed | Sort-Object) -join ',') 'S-1-5-18,S-1-5-32-544' 'config snapshots permit only SYSTEM and administrators'
    }
    foreach ($acl in $script:logAcls) {
        $rules = @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]))
        $allowed = @($rules | ForEach-Object { $_.IdentityReference.Value })
        Assert-Equal (($allowed | Sort-Object) -join ',') ((@('S-1-5-18','S-1-5-32-544',$config.owner_sid) | Sort-Object) -join ',') 'service log reader is the exact installation owner, not Users'
        $ownerRule = @($rules | Where-Object { $_.IdentityReference.Value -eq $config.owner_sid })[0]
        Assert-Equal ([bool]($ownerRule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Write)) $false 'log reader cannot write logs'
    }
    Assert-Equal (Test-Path -LiteralPath (Join-Path $testRoot 'proxy-rollback.json')) $false 'raw SCM arguments are never written to user-readable state root'
    $script:expectRestoredConfig = $false
    Remove-Item -LiteralPath $proxyConfigPath
    $script:failHealth = $true
    try { Invoke-ProxyUpdate $config $manifest $testRoot; throw 'accepted failed absent-config switch' } catch { if ($_ -notmatch 'rolled back') { throw } }
    Assert-Equal (Test-Path -LiteralPath $proxyConfigPath) $false 'rollback restores original config absence'
    Assert-Equal ([IO.File]::ReadAllText($tokenPath)) 'fixture token must never change' 'absence rollback deletes only exact config file'
    $script:failAttestation = $true
    try { Invoke-ProxyUpdate $config $manifest $testRoot; throw 'accepted unverified listener identity' } catch { if ($_ -notmatch 'rolled back') { throw } }
    Assert-Equal ((Get-Content -Raw -LiteralPath (Join-Path $testRoot 'proxy-update-status.json') | ConvertFrom-Json).state) 'failed' 'HTTP health without process identity cannot complete'
    Assert-Equal ((Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json).version) $oldPointer.version 'attestation failure retains previous runtime authority'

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
