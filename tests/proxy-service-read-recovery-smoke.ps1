[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'update-proxy.ps1') -LibraryOnly
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-read-recovery-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$identity = @{ schema_version = 1; version = '2.10.1-gc2cc.3'; sha256 = '42304058b77bf3c219a242766ddb439e342723b345fe1d3c781cbff7c2767316' }
$original = @{ schema_version = 1; state = 'failed'; attempts = 1; version = $identity.version; sha256 = $identity.sha256; message = 'Existing proxy service start arguments are unrecognized'; updated_at = '2026-12-01T20:54:24.7491073+08:00' }
$script:protectedReads = @()
$script:privateDirectories = @()
function Assert-ProxyProtectedPath { param($Path, $Root) $script:protectedReads += $Path; return $Path }
function Set-ProxySnapshotDirectory { param($Path) $script:privateDirectories += $Path }
function Refuses { param([scriptblock]$Action) try { & $Action; throw 'Unsafe recovery accepted' } catch { if ($_ -notmatch 'automatic replay is forbidden') { throw } } }
try {
    $status = Join-Path $testRoot 'proxy-update-status.json'
    foreach ($state in @('staging', 'switching', 'failed', 'unknown', 'triggering', 'triggered', '')) {
        $bad = $original.Clone(); $bad.state = $state; $bad.message = 'unknown or post-switch failure'
        Write-ProxyJson $status $bad
        Refuses { Get-ProxyAttemptNumber $status $identity }
    }
    foreach ($field in @('schema_version', 'attempts', 'version', 'sha256', 'message')) {
        $bad = $original.Clone()
        $bad[$field] = switch ($field) { 'schema_version' { 2 } 'attempts' { 2 } 'version' { '2.10.1-gc2cc.4' } 'sha256' { 'a' * 64 } 'message' { 'Candidate rolled back to the previous service: Existing proxy service start arguments are unrecognized' } }
        if (Test-ProxyLegacyServiceReadFailure $bad $identity) { throw "Changed $field granted recovery" }
    }
    foreach ($field in @('schema_version', 'attempts')) {
        foreach ($invalid in @($true, '1', 1.0)) {
            $bad = $original.Clone(); $bad[$field] = $invalid
            if (Test-ProxyLegacyServiceReadFailure $bad $identity) { throw "Non-integer $field granted recovery" }
        }
    }
    foreach ($field in @('state', 'message', 'version', 'sha256')) {
        $bad = $original.Clone(); $bad[$field] = @($original[$field])
        if (Test-ProxyLegacyServiceReadFailure $bad $identity) { throw "Array-shaped $field granted recovery" }
    }
    if (Test-Path -LiteralPath (Join-Path $testRoot 'proxy-config-snapshots')) { throw 'Refusal created a recovery claim' }
    Write-ProxyJson $status $original
    $originalBytes = [IO.File]::ReadAllBytes($status)
    if ((Get-ProxyAttemptNumber $status $identity) -ne 2) { throw 'Exact proven failure did not advance to attempt two' }
    $claimPath = Join-Path $testRoot 'proxy-config-snapshots\legacy-service-read-recovery-v1.json'
    $claim = Get-Content -Raw -LiteralPath $claimPath | ConvertFrom-Json
    if ($claim.kind -cne 'legacy-nssm-utf16-v1' -or $claim.original_status_base64 -cne [Convert]::ToBase64String($originalBytes)) { throw 'Recovery did not preserve the exact original failure bytes' }
    if ($script:protectedReads -notcontains $status -or $script:privateDirectories -notcontains (Split-Path -Parent $claimPath)) { throw 'Recovery bypassed protected status/private snapshot directory admission' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($status)) -cne [Convert]::ToBase64String($originalBytes)) { throw 'Recovery admission overwrote the original status' }
    $claimBytes = [IO.File]::ReadAllBytes($claimPath)
    Refuses { Get-ProxyAttemptNumber $status $identity }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($claimPath)) -cne [Convert]::ToBase64String($claimBytes)) { throw 'Repeated recovery overwrote the original durable claim' }
    [IO.File]::WriteAllText($claimPath, 'partial retained claim from an interrupted attempt')
    Refuses { Get-ProxyAttemptNumber $status $identity }
    $busy = $original.Clone(); $busy.state = 'waiting_for_idle'; $busy.attempts = 2
    Write-ProxyJson $status $busy
    if ((Get-ProxyAttemptNumber $status $identity) -ne 2) { throw 'Known busy deferral lost its admitted attempt' }
    $unknown = $original.Clone(); $unknown.state = 'switching'
    Write-ProxyJson $status $unknown
    Refuses { Get-ProxyAttemptNumber $status $identity }
    Write-Output "Exact pre-switch recovery admission/retained failure/once-only claim passed on PowerShell $($PSVersionTable.PSVersion); no service/HKLM/network changes"
} finally {
    if ((Split-Path -Parent $testRoot) -ceq [IO.Path]::GetTempPath().TrimEnd('\') -and (Split-Path -Leaf $testRoot) -match '^gc2cc-read-recovery-[a-f0-9]{32}$') { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
