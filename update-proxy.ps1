#Requires -Version 5.1
[CmdletBinding()]
param(
    [string] $ConfigPath = (Join-Path $env:ProgramData 'gc2cc-updater\config.json'),
    [switch] $CheckOnly,
    [switch] $LibraryOnly
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-ProxyJson {
    param([string] $Path, [object] $Value)
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
    else { [IO.File]::Move($temporary, $Path) }
}

function Assert-ProxyManifest {
    param([object] $Manifest)
    if ($Manifest.schema_version -ne 1 -or $Manifest.version -notmatch '^\d+\.\d+\.\d+-gc2cc\.\d+$') {
        throw 'Unsupported proxy release manifest'
    }
    $expected = "https://github.com/escapecat/copilot-api/releases/download/gc2cc-v$($Manifest.version)/jeffreycao-copilot-api-$($Manifest.version).tgz"
    if ($Manifest.package_url -cne $expected -or $Manifest.sha256 -notmatch '^[a-f0-9]{64}$' -or $Manifest.sha256 -eq ('0' * 64)) {
        throw 'Proxy release origin, version, or SHA-256 is invalid'
    }
    if ($Manifest.node_version -notmatch '^\d+\.\d+\.\d+$' -or
        $Manifest.node_url -cne "https://nodejs.org/dist/v$($Manifest.node_version)/node-v$($Manifest.node_version)-win-x64.zip" -or
        $Manifest.node_sha256 -notmatch '^[a-f0-9]{64}$' -or $Manifest.node_sha256 -eq ('0' * 64)) {
        throw 'Portable Node release origin or SHA-256 is invalid'
    }
}

function Assert-ProxyDiscoveredIdentity {
    param([object] $Pending, [object] $Manifest)
    if ($Pending.schema_version -ne 1 -or $Pending.state -ne 'pending' -or
        $Pending.version -cne $Manifest.version -or $Pending.sha256 -cne $Manifest.sha256) {
        throw 'Proxy release identity changed since discovery; rediscovery is required before maintenance'
    }
}

function Get-ProxyUtcNow { return [DateTimeOffset]::UtcNow }

function Convert-ProxyTimestamp {
    param([object] $Value)
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) { return [DateTimeOffset]::new($Value).ToUniversalTime() }
    if ($Value -isnot [string] -or $Value -notmatch '(Z|\+00:00)$') { throw 'Proxy retry timestamp must declare its UTC timezone' }
    return [DateTimeOffset]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
}

function Write-ProxyFailure {
    param([string] $Path, [object] $Identity, [int] $Attempts, [string] $Message, [bool] $SwitchStarted)
    $now = Get-ProxyUtcNow
    $state = 'failed'
    $retryAfter = ''
    if (-not $SwitchStarted -and $Attempts -le 4 -and $Message.Contains('PROXY_RETRYABLE:')) {
        $state = 'retryable_failed'
        $retryAfter = $now.AddMinutes(15 * [Math]::Pow(2, $Attempts - 1)).ToString('o')
    }
    Write-ProxyJson $Path @{
        schema_version = 1; state = $state; version = $Identity.version; sha256 = $Identity.sha256
        message = $Message; attempts = $Attempts; retry_after = $retryAfter; updated_at = $now.ToString('o')
    }
    return $state
}

function Get-ProxyAttemptNumber {
    param([string] $Path, [object] $Identity)
    if (-not (Test-Path -LiteralPath $Path)) { return 1 }
    $previous = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json
    if ($previous.version -cne $Identity.version -or $previous.sha256 -cne $Identity.sha256) { return 1 }
    if ($previous.state -in @('staging', 'switching', 'failed')) { throw 'Previous proxy attempt is terminal or uncertain; automatic replay is forbidden' }
    if ($previous.state -eq 'retryable_failed') {
        if ($previous.attempts -notin @(1, 2, 3, 4)) { throw 'Invalid proxy retry status; refusing an automatic replay' }
        $retryAfter = Convert-ProxyTimestamp $previous.retry_after
        if ((Get-ProxyUtcNow) -lt $retryAfter) { return 0 }
        return ([int]$previous.attempts + 1)
    }
    if ($previous.state -eq 'waiting_for_idle' -and [int]$previous.attempts -ge 1) { return [int]$previous.attempts }
    return 1
}

function Assert-ProxyChildPath {
    param([string] $Root, [string] $Path)
    $absoluteRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $absolutePath = [IO.Path]::GetFullPath($Path)
    if (-not $absolutePath.StartsWith($absoluteRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Proxy path is outside the installation: $absolutePath"
    }
    return $absolutePath
}

function Set-ProxyProtectedDirectory {
    param([string] $Path)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    $readers = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($readers, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Get-ProxyVersion {
    param([object] $Config)
    $pointer = Join-Path $Config.install_dir 'proxy-runtime.json'
    if (Test-Path -LiteralPath $pointer) {
        return (Get-Content -Raw -LiteralPath $pointer | ConvertFrom-Json).version
    }
    $package = Join-Path $Config.install_dir 'npm\global\node_modules\@jeffreycao\copilot-api\package.json'
    if (Test-Path -LiteralPath $package) {
        return (Get-Content -Raw -LiteralPath $package | ConvertFrom-Json).version
    }
    return ''
}

function Compare-ProxyVersion {
    param([string] $Installed, [string] $Target)
    if (-not $Installed) { return -1 }
    if ($Installed -notmatch '^\d+\.\d+\.\d+(-gc2cc\.\d+)?$') { throw 'Installed proxy version is unrecognized; refusing an automatic replacement' }
    $left = [version]($Installed.Replace('-gc2cc.', '.') -replace '^(\d+\.\d+\.\d+)$', '$1.0')
    $right = [version]$Target.Replace('-gc2cc.', '.')
    return $left.CompareTo($right)
}

function Get-VerifiedProxyDownload {
    param([string] $Uri, [string] $Sha256, [string] $Destination)
    if ((Test-Path -LiteralPath $Destination) -and (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -ieq $Sha256) { return }
    $temporary = "$Destination.$([guid]::NewGuid().ToString('N')).download"
    try {
        try { Invoke-WebRequest -Uri $Uri -OutFile $temporary -UseBasicParsing -TimeoutSec 180 }
        catch { throw "PROXY_RETRYABLE: Download failed before service mutation: $_" }
        if ((Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash -ine $Sha256) { throw 'Proxy or portable Node download SHA-256 mismatch' }
        Move-Item -LiteralPath $temporary -Destination $Destination -Force
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }
}

function Assert-ProxyIdle {
    param([object] $Config)
    $clients = @(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -in @('codex.exe', 'claude.exe') -or
        ($_.Name -in @('node.exe', 'bun.exe') -and $_.CommandLine -like '*--api-home*' -and $_.CommandLine -like '*copilot-api*')
    })
    if ($clients.Count) { throw "PROXY_WAITING_FOR_IDLE: $($clients.Count) native or managed-account process(es) still open" }
}

function Test-ProxyHealth {
    param([object] $Config)
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        try {
            $models = Invoke-RestMethod -Uri "http://127.0.0.1:$($Config.port)/v1/models" -TimeoutSec 2
            if ($models.data -and @($models.data).Count -gt 0) { return }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    throw 'Proxy model health check failed'
}

function New-ProxyCandidate {
    param([object] $Config, [object] $Manifest, [string] $StateDirectory)
    $root = [IO.Path]::GetFullPath($Config.install_dir)
    $runtimeRoot = Assert-ProxyChildPath $root (Join-Path $root 'proxy-runtimes')
    New-Item -ItemType Directory -Force -Path $runtimeRoot | Out-Null
    Set-ProxyProtectedDirectory $runtimeRoot
    $nodeRoot = Join-Path $runtimeRoot "node-v$($Manifest.node_version)-win-x64"
    $prefix = Join-Path $runtimeRoot "$($Manifest.version)-$($Manifest.sha256.Substring(0,12))"
    New-Item -ItemType Directory -Force -Path $prefix | Out-Null
    $archive = Join-Path $runtimeRoot "node-$($Manifest.node_sha256).zip"
    Get-VerifiedProxyDownload $Manifest.node_url $Manifest.node_sha256 $archive
    $node = Join-Path $nodeRoot 'node.exe'
    if (-not (Test-Path -LiteralPath $node)) { Expand-Archive -LiteralPath $archive -DestinationPath $runtimeRoot -Force }
    if ((& $node --version) -cne "v$($Manifest.node_version)") { throw 'Portable Node version validation failed' }
    $package = Join-Path $runtimeRoot "copilot-api-$($Manifest.sha256).tgz"
    Get-VerifiedProxyDownload $Manifest.package_url $Manifest.sha256 $package
    $entry = Join-Path $prefix 'node_modules\@jeffreycao\copilot-api\dist\main.js'
    $npm = Join-Path $nodeRoot 'node_modules\npm\bin\npm-cli.js'
    $npmLog = Join-Path $StateDirectory 'proxy-stage-npm.log'
    $oldPath = $env:Path
    $oldErrorPreference = $ErrorActionPreference
    try {
        $env:Path = "$nodeRoot;$oldPath"
        $ErrorActionPreference = 'Continue'
        & $node $npm install --global --prefix $prefix --registry $Config.npm_registry --no-fund --no-audit --ignore-scripts $package *> $npmLog
        $npmExit = $LASTEXITCODE
    } finally { $env:Path = $oldPath; $ErrorActionPreference = $oldErrorPreference }
    if ($npmExit -ne 0) { throw "PROXY_RETRYABLE: Candidate dependency installation failed before service mutation; see $npmLog" }
    $packageMetadata = Get-Content -Raw -LiteralPath (Join-Path $prefix 'node_modules\@jeffreycao\copilot-api\package.json') | ConvertFrom-Json
    if ($packageMetadata.version -cne $Manifest.version -or -not (Test-Path -LiteralPath $entry)) { throw 'Candidate package version or entry validation failed' }
    try {
        $ErrorActionPreference = 'Continue'
        & $node $entry --api-home (Join-Path $StateDirectory 'candidate-check-home') --help *> (Join-Path $StateDirectory 'proxy-stage-check.log')
        $checkExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldErrorPreference }
    if ($checkExit -ne 0) { throw 'Candidate proxy cannot start on the portable Node runtime' }
    return @{ node = $node; entry = $entry; prefix = $prefix }
}

function Get-ProxyServiceSetting {
    param([object] $Config, [string] $Setting)
    $result = (& (Join-Path $Config.install_dir 'bin\nssm.exe') get $Config.service_name $Setting | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "Unable to read proxy service $Setting" }
    return $result
}

function Set-ProxyServiceSetting {
    param([object] $Config, [string] $Setting, [string] $Value)
    & (Join-Path $Config.install_dir 'bin\nssm.exe') set $Config.service_name $Setting $Value | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Unable to set proxy service $Setting" }
}

function Stop-ProxyService {
    param([object] $Config)
    Stop-Service -Name $Config.service_name
    (Get-Service -Name $Config.service_name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
}

function Start-ProxyService {
    param([object] $Config)
    Start-Service -Name $Config.service_name
}

function Get-ProxyServiceEnvironment {
    param([object] $Config)
    $servicePath = "HKLM:\SYSTEM\CurrentControlSet\Services\$($Config.service_name)"
    $service = Get-ItemProperty -LiteralPath $servicePath
    $parameters = Get-ItemProperty -LiteralPath (Join-Path $servicePath 'Parameters')
    return @{ account = $service.ObjectName; environment = @($parameters.AppEnvironment); extra = @($parameters.AppEnvironmentExtra) }
}

function Assert-ProxyConfigPath {
    param([object] $Config, [string] $Path)
    $expected = [IO.Path]::GetFullPath((Join-Path $Config.user_home '.local\share\copilot-api\config.json'))
    if ([IO.Path]::GetFullPath($Path) -ine $expected) { throw 'Proxy config path is not the verified default config file' }
    $current = $expected
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            if ((Get-Item -Force -LiteralPath $current).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Proxy config path contains a reparse point' }
        }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
    return $expected
}

function Get-ProxyDefaultConfigPath {
    param([object] $Config, [string] $Parameters)
    if (-not $Config.user_home -or -not [IO.Path]::IsPathRooted($Config.user_home) -or $Parameters -match '(?i)--api-home') {
        throw 'Proxy config home cannot be verified; refusing a custom or missing API home'
    }
    $service = Get-ProxyServiceEnvironment $Config
    if ($service.account -notin @('LocalSystem', 'NT AUTHORITY\SYSTEM')) { throw 'Proxy service account is not the verified LocalSystem installation' }
    $environment = @{}
    foreach ($line in @($service.environment) + @($service.extra)) {
        if (-not $line) { continue }
        $index = $line.IndexOf('=')
        if ($index -le 0) { throw 'Proxy service environment cannot be verified' }
        $environment[$line.Substring(0, $index)] = $line.Substring($index + 1)
    }
    if ($environment.ContainsKey('COPILOT_API_HOME') -or
        [Environment]::GetEnvironmentVariable('COPILOT_API_HOME', 'Machine') -or
        [Environment]::GetEnvironmentVariable('COPILOT_API_HOME', 'Process') -or
        $environment['USERPROFILE'] -ine $Config.user_home -or $environment['HOME'] -ine $Config.user_home) {
        throw 'Proxy service API home is customized or differs from the verified installing user'
    }
    return Assert-ProxyConfigPath $Config (Join-Path $Config.user_home '.local\share\copilot-api\config.json')
}

function Set-ProxySnapshotDirectory {
    param([string] $Path)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Save-ProxyConfigSnapshot {
    param([object] $Config, [string] $Path, [string] $StateDirectory)
    $verifiedPath = Assert-ProxyConfigPath $Config $Path
    $directory = Join-Path $StateDirectory 'proxy-config-snapshots'
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    if ((Get-Item -Force -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Proxy snapshot directory cannot be a reparse point' }
    Set-ProxySnapshotDirectory $directory
    $backup = Join-Path $directory ($([guid]::NewGuid().ToString('N')) + '.bin')
    $exists = Test-Path -LiteralPath $verifiedPath
    $digest = ''
    if ($exists) {
        $bytes = [IO.File]::ReadAllBytes($verifiedPath)
        [IO.File]::WriteAllBytes($backup, $bytes)
        $digest = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash
    }
    return @{ path = $verifiedPath; backup = $backup; existed = $exists; sha256 = $digest }
}

function Restore-ProxyConfigSnapshot {
    param([object] $Config, [object] $Snapshot)
    $path = Assert-ProxyConfigPath $Config $Snapshot.path
    if ($Snapshot.existed) {
        if ((Get-FileHash -LiteralPath $Snapshot.backup -Algorithm SHA256).Hash -cne $Snapshot.sha256) { throw 'Proxy config snapshot integrity check failed; old service will not be restarted' }
        $temporary = "$path.$([guid]::NewGuid().ToString('N')).restore"
        try {
            [IO.File]::WriteAllBytes($temporary, [IO.File]::ReadAllBytes($Snapshot.backup))
            if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temporary, $path, [NullString]::Value) }
            else { [IO.File]::Move($temporary, $path) }
        } finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force } }
    } elseif (Test-Path -LiteralPath $path) {
        if ((Get-Item -Force -LiteralPath $path).PSIsContainer) { throw 'Proxy config path is a directory; refusing removal' }
        Remove-Item -LiteralPath $path -Force
    }
}

function Invoke-ProxyUpdate {
    param([object] $Config, [object] $Manifest, [string] $StateDirectory, [switch] $DiscoverOnly, [int] $AttemptNumber = 1)
    Assert-ProxyManifest $Manifest
    $statusPath = Join-Path $StateDirectory 'proxy-update-status.json'
    $pendingPath = Join-Path $StateDirectory 'pending-proxy-update.json'
    $writeStatus = {
        param([string] $State, [string] $Message = '')
        Write-ProxyJson $statusPath @{ schema_version = 1; state = $State; version = $Manifest.version; sha256 = $Manifest.sha256; message = $Message; attempts = $AttemptNumber; updated_at = (Get-ProxyUtcNow).ToString('o') }
    }
    $comparison = Compare-ProxyVersion (Get-ProxyVersion $Config) $Manifest.version
    if ($comparison -ge 0) {
        if ($DiscoverOnly) {
            Write-ProxyJson $pendingPath @{ schema_version = 1; state = 'up_to_date'; version = $Manifest.version; sha256 = $Manifest.sha256; updated_at = [DateTime]::UtcNow.ToString('o') }
        } else {
            Test-ProxyHealth $Config
            & $writeStatus 'completed' 'The same or a newer proxy is already healthy; no downgrade performed.'
        }
        return 'up_to_date'
    }
    if ($DiscoverOnly) {
        Write-ProxyJson $pendingPath @{ schema_version = 1; state = 'pending'; version = $Manifest.version; sha256 = $Manifest.sha256; updated_at = [DateTime]::UtcNow.ToString('o') }
        return 'pending'
    }
    $switchStarted = $false
    try {
        Assert-ProxyIdle $Config
        & $writeStatus 'staging'
        $root = [IO.Path]::GetFullPath($Config.install_dir)
        $candidate = New-ProxyCandidate $Config $Manifest $StateDirectory
        $node = Assert-ProxyChildPath $root $candidate.node
        $entry = Assert-ProxyChildPath $root $candidate.entry
        $prefix = Assert-ProxyChildPath $root $candidate.prefix
        Assert-ProxyIdle $Config
        $previousApplication = Get-ProxyServiceSetting $Config 'Application'
        $previousParameters = Get-ProxyServiceSetting $Config 'AppParameters'
        $configPath = Get-ProxyDefaultConfigPath $Config $previousParameters
        $startIndex = $previousParameters.IndexOf(' start ', [StringComparison]::Ordinal)
        if ($startIndex -lt 0) { throw 'Existing proxy service start arguments are unrecognized' }
        $nextParameters = "`"$entry`"" + $previousParameters.Substring($startIndex)
        $pointerPath = Join-Path $root 'proxy-runtime.json'
        $previousPointer = if (Test-Path -LiteralPath $pointerPath) { Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json } else { $null }
        $previous = @{ node = $previousApplication; parameters = $previousParameters; runtime = $previousPointer }
        Write-ProxyJson (Join-Path $StateDirectory 'proxy-rollback.json') $previous
        & $writeStatus 'switching'
        $switchStarted = $true
        $configSnapshot = $null
        try {
            Stop-ProxyService $Config
            $configSnapshot = Save-ProxyConfigSnapshot $Config $configPath $StateDirectory
            $previous.config_snapshot = $configSnapshot
            Write-ProxyJson (Join-Path $StateDirectory 'proxy-rollback.json') $previous
            Set-ProxyServiceSetting $Config 'Application' $node
            Set-ProxyServiceSetting $Config 'AppParameters' $nextParameters
            Start-ProxyService $Config
            Test-ProxyHealth $Config
            Write-ProxyJson $pointerPath @{ schema_version = 1; version = $Manifest.version; sha256 = $Manifest.sha256; node = $node; entry = $entry; prefix = $prefix }
            & $writeStatus 'completed'
        } catch {
            $failure = $_
            Stop-ProxyService $Config
            Set-ProxyServiceSetting $Config 'Application' $previousApplication
            Set-ProxyServiceSetting $Config 'AppParameters' $previousParameters
            if ($configSnapshot) { Restore-ProxyConfigSnapshot $Config $configSnapshot }
            Start-ProxyService $Config
            Test-ProxyHealth $Config
            if ($previousPointer) { Write-ProxyJson $pointerPath $previousPointer }
            elseif (Test-Path -LiteralPath $pointerPath) { Remove-Item -LiteralPath $pointerPath -Force }
            throw "Candidate rolled back to the previous service: $failure"
        }
        return 'completed'
    } catch {
        if ($_ -match 'PROXY_WAITING_FOR_IDLE:') { & $writeStatus 'waiting_for_idle' ([string]$_); return 'waiting_for_idle' }
        $failureState = Write-ProxyFailure $statusPath $Manifest $AttemptNumber ([string]$_) $switchStarted
        if ($failureState -eq 'retryable_failed') { return $failureState }
        throw
    }
}

function Invoke-ProxyMaintenance {
    param([string] $ConfigPath, [switch] $CheckOnly)
    $stateDirectory = Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))
    $config = Get-Content -Raw -LiteralPath $ConfigPath | ConvertFrom-Json
    if ($config.pages_base_url -cne 'https://escapecat.github.io/gc2cc' -or $config.service_name -notmatch '^[A-Za-z0-9_-]+$' -or
        [int]$config.port -lt 1 -or [int]$config.port -gt 65535 -or $config.npm_registry -notmatch '^https://') { throw 'Proxy updater configuration is invalid' }
    $lockPath = Join-Path $stateDirectory 'proxy-discovery.lock'
    if (-not $CheckOnly) { $lockPath = Join-Path $stateDirectory 'proxy-update.lock' }
    $lock = $null
    $attemptIdentity = $null
    $attemptNumber = 1
    $invokingUpdate = $false
    $canRecordFailure = $false
    try {
        $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
        if (-not $CheckOnly) {
            $attemptIdentity = Get-Content -Raw -LiteralPath (Join-Path $stateDirectory 'pending-proxy-update.json') | ConvertFrom-Json
            $attemptNumber = Get-ProxyAttemptNumber (Join-Path $stateDirectory 'proxy-update-status.json') $attemptIdentity
            if ($attemptNumber -eq 0) { return 'retryable_failed' }
            $canRecordFailure = $true
        }
        try { $manifest = Invoke-RestMethod -Uri "$($config.pages_base_url)/proxy-release.json" -TimeoutSec 30 }
        catch { throw "PROXY_RETRYABLE: Release discovery failed before service mutation: $_" }
        if (-not $CheckOnly) { Assert-ProxyDiscoveredIdentity $attemptIdentity $manifest }
        Assert-ProxyManifest $manifest
        $invokingUpdate = $true
        $result = Invoke-ProxyUpdate $config $manifest $stateDirectory -DiscoverOnly:$CheckOnly -AttemptNumber $attemptNumber
        return $result
    } catch {
        if (-not $CheckOnly -and $canRecordFailure -and $attemptIdentity.schema_version -eq 1 -and
            $attemptIdentity.version -match '^\d+\.\d+\.\d+-gc2cc\.\d+$' -and $attemptIdentity.sha256 -match '^[a-f0-9]{64}$') {
            if (-not $invokingUpdate) {
                $failureState = Write-ProxyFailure (Join-Path $stateDirectory 'proxy-update-status.json') $attemptIdentity $attemptNumber ([string]$_) $false
                if ($failureState -eq 'retryable_failed') { return $failureState }
            }
        }
        throw
    } finally { if ($lock) { $lock.Dispose() } }
}

if (-not $LibraryOnly) {
    $result = Invoke-ProxyMaintenance -ConfigPath $ConfigPath -CheckOnly:$CheckOnly
    Write-Output $result
    if ($result -eq 'waiting_for_idle') { exit 2 }
}
