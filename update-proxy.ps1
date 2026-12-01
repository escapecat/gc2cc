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
    Assert-ProxyNoReparsePath $Path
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

function Test-ProxyLegacyServiceReadFailure {
    param([object] $Status, [object] $Identity)
    return (($Status.schema_version -is [int] -or $Status.schema_version -is [long]) -and $Status.schema_version -eq 1 -and
        ($Status.attempts -is [int] -or $Status.attempts -is [long]) -and $Status.state -ceq 'failed' -and $Status.attempts -eq 1 -and
        $Status.state -is [string] -and $Status.message -is [string] -and $Status.version -is [string] -and $Status.sha256 -is [string] -and
        $Identity.version -is [string] -and $Identity.sha256 -is [string] -and
        $Status.version -ceq '2.10.1-gc2cc.3' -and $Status.sha256 -ceq '42304058b77bf3c219a242766ddb439e342723b345fe1d3c781cbff7c2767316' -and
        $Status.version -ceq $Identity.version -and $Status.sha256 -ceq $Identity.sha256 -and
        $Status.message -ceq 'Existing proxy service start arguments are unrecognized')
}

function Save-ProxyServiceReadRecoveryClaim {
    param([string] $StatusPath)
    $stateDirectory = Split-Path -Parent ([IO.Path]::GetFullPath($StatusPath))
    Assert-ProxyProtectedPath $StatusPath $stateDirectory | Out-Null
    $directory = Get-ProxyPrivateStateDirectory $stateDirectory
    $claim = Join-Path $directory 'legacy-service-read-recovery-v1.json'
    Assert-ProxyNoReparsePath $claim
    if ((Get-Item -LiteralPath $StatusPath).Length -gt 65536) { throw 'Legacy proxy failure receipt is too large' }
    $original = [IO.File]::ReadAllBytes($StatusPath)
    if ($original.Length -gt 65536) { throw 'Legacy proxy failure receipt is too large' }
    $record = @{ schema_version = 1; kind = 'legacy-nssm-utf16-v1'; claimed_at = (Get-ProxyUtcNow).ToString('o'); original_status_base64 = [Convert]::ToBase64String($original) }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($record | ConvertTo-Json -Compress))
    $stream = $null
    try {
        # CreateNew and durable flush consume this exact pre-switch recovery once.
        $stream = [IO.File]::Open($claim, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } catch { throw 'Legacy proxy recovery was already claimed or could not be claimed durably; automatic replay is forbidden' }
    finally { if ($stream) { $stream.Dispose() } }
}

function Get-ProxyAttemptNumber {
    param([string] $Path, [object] $Identity)
    if (-not (Test-Path -LiteralPath $Path)) { return 1 }
    $previous = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json
    if ($previous.version -cne $Identity.version -or $previous.sha256 -cne $Identity.sha256) { return 1 }
    if (Test-ProxyLegacyServiceReadFailure $previous $Identity) {
        Save-ProxyServiceReadRecoveryClaim $Path
        return 2
    }
    if ($previous.state -notin @('completed', 'up_to_date', 'retryable_failed', 'waiting_for_idle')) { throw 'Previous proxy attempt is terminal or uncertain; automatic replay is forbidden' }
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

function Get-ProxyProgramRoot { return Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'gc2cc-updater' }
function Get-ProxyRuntimeRoot { return Join-Path (Get-ProxyProgramRoot) 'proxy-runtimes' }

function Assert-ProxyNoReparsePath {
    param([string] $Path)
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if ((Test-Path -LiteralPath $current) -and ((Get-Item -Force -LiteralPath $current).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Proxy executable path contains a reparse point' }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Assert-ProxyProtectedPath {
    param([string] $Path, [string] $Root = (Get-ProxyProgramRoot))
    $absolute = [IO.Path]::GetFullPath($Path)
    $rootPath = [IO.Path]::GetFullPath($Root)
    if ($absolute -ine $rootPath) { Assert-ProxyChildPath $rootPath $absolute | Out-Null }
    Assert-ProxyNoReparsePath $absolute
    $trusted = @('S-1-5-18', 'S-1-5-32-544')
    $ancestorOwners = $trusted + 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $current = $absolute
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $acl = Get-Acl -LiteralPath $current
            $inside = $current -ieq $rootPath -or $current.StartsWith($rootPath.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
            $owners = if ($inside) { $trusted } else { $ancestorOwners }
            if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $owners) { throw 'Proxy executable path has an untrusted owner' }
            if ($current -ieq $rootPath -and -not $acl.AreAccessRulesProtected) { throw 'Proxy executable root inherits mutable access rules' }
            $danger = if ($inside) { [Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership' } else { [Security.AccessControl.FileSystemRights]'Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership' }
            foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
                if ($rule.AccessControlType -eq 'Allow' -and -not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
                    $rule.IdentityReference.Value -notin $ancestorOwners -and ($rule.FileSystemRights -band $danger)) { throw 'Proxy executable path or ancestor is writable or replaceable by an unprivileged principal' }
            }
        }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
    return $absolute
}

function Set-ProxyProtectedDirectory {
    param([string] $Path)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    $readers = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($readers, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Set-ProxyProtectedFile {
    param([string] $Path)
    Assert-ProxyNoReparsePath $Path
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'Allow')))
    }
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')), 'ReadAndExecute', 'Allow')))
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function New-ProxyProtectedDirectory {
    param([string] $Path, [string] $Root = (Get-ProxyProgramRoot))
    Assert-ProxyNoReparsePath $Path
    if (Test-Path -LiteralPath $Path) { throw 'Refusing to reuse an existing executable staging directory' }
    Assert-ProxyProtectedPath $Path $Root | Out-Null
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18','S-1-5-32-544')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')), 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    if ($PSVersionTable.PSEdition -eq 'Core') { [IO.FileSystemAclExtensions]::CreateDirectory($acl, $Path) | Out-Null }
    else { [IO.Directory]::CreateDirectory($Path, $acl) | Out-Null }
    Assert-ProxyProtectedPath $Path | Out-Null
}

function Get-ProxyVersion {
    param([object] $Config, [string] $StateDirectory)
    $pointer = Join-Path $StateDirectory 'proxy-runtime.json'
    if (Test-Path -LiteralPath $pointer) {
        Assert-ProxyProtectedPath $pointer $StateDirectory | Out-Null
        return (Get-Content -Raw -LiteralPath $pointer | ConvertFrom-Json).version
    }
    $settings = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$($Config.service_name)\Parameters"
    $parameters = [string]$settings.AppParameters
    $index = $parameters.IndexOf(' start ', [StringComparison]::Ordinal)
    $legacy = Join-Path $Config.install_dir 'npm\global\node_modules\@jeffreycao\copilot-api\dist\main.js'
    if ($index -lt 0 -or $parameters.Substring(0, $index).Trim('"') -ine $legacy) { throw 'Legacy SCM package identity is unrecognized; refusing an automatic replacement' }
    $metadata = Join-Path (Split-Path -Parent (Split-Path -Parent $legacy)) 'package.json'
    if (-not (Test-Path -LiteralPath $metadata)) { throw 'Legacy package metadata is unavailable; refusing an automatic replacement' }
    Assert-ProxyNoReparsePath $metadata
    try { $version = [string](Get-Content -Raw -LiteralPath $metadata | ConvertFrom-Json).version }
    catch { throw 'Legacy package metadata cannot be parsed; refusing an automatic replacement' }
    if ($version -notmatch '^\d+\.\d+\.\d+(-gc2cc\.\d+)?$') { throw 'Legacy package version is unrecognized; refusing an automatic replacement' }
    # Legacy metadata can veto a downgrade, never supply privileged execution paths.
    return $version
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

function Get-ProxyRuntimeAttestation {
    param([object] $Config, [string] $Node, [string] $Entry)
    Assert-ProxyProtectedPath $Node | Out-Null
    Assert-ProxyProtectedPath $Entry | Out-Null
    $listeners = @(Get-NetTCPConnection -LocalPort ([int]$Config.port) -State Listen | Select-Object -ExpandProperty OwningProcess -Unique)
    if ($listeners.Count -ne 1) { throw 'Proxy runtime listener identity is not unique' }
    $service = Get-CimInstance Win32_Service -Filter "Name='$($Config.service_name)'"
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$listeners[0])"
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$service.ProcessId)"
    if (-not $process -or -not $parent -or $process.ProcessId -ne $listeners[0] -or $parent.ProcessId -ne $service.ProcessId -or $process.ParentProcessId -ne $service.ProcessId -or
        [string]$process.ExecutablePath -ine $Node -or [string]$parent.ExecutablePath -ine (Get-ProxyTrustedNssm)) { throw 'Proxy runtime process does not belong to the verified service' }
    $tokens = [regex]::Match([string]$process.CommandLine, '^(?:"(?<node>[^"]+)"|(?<node>\S+))\s+(?:"(?<entry>[^"]+)"|(?<entry>\S+))(?:\s|$)')
    if (-not $tokens.Success -or $tokens.Groups['node'].Value -ine $Node -or $tokens.Groups['entry'].Value -ine $Entry) { throw 'Proxy runtime executable arguments do not match the candidate' }
    return @{ verified = $true; pid = [int]$process.ProcessId; executable = $Node; entry = $Entry; service_pid = [int]$service.ProcessId; verified_at = (Get-ProxyUtcNow).ToString('o') }
}

function New-ProxyCandidate {
    param([object] $Config, [object] $Manifest, [string] $StateDirectory)
    $runtimeRoot = Assert-ProxyProtectedPath (Get-ProxyRuntimeRoot)
    $stage = Join-Path $runtimeRoot ('candidate-' + [guid]::NewGuid().ToString('N'))
    New-ProxyProtectedDirectory $stage
    $nodeRoot = Join-Path $stage "node-v$($Manifest.node_version)-win-x64"
    $prefix = Join-Path $stage 'package'
    New-Item -ItemType Directory -Path $prefix | Out-Null
    $archive = Join-Path $stage 'node.zip'
    Get-VerifiedProxyDownload $Manifest.node_url $Manifest.node_sha256 $archive
    Expand-Archive -LiteralPath $archive -DestinationPath $stage
    $node = Join-Path $nodeRoot 'node.exe'
    Assert-ProxyProtectedPath $node | Out-Null
    if ((& $node --version) -cne "v$($Manifest.node_version)") { throw 'Portable Node version validation failed' }
    $package = Join-Path $stage 'copilot-api.tgz'
    Get-VerifiedProxyDownload $Manifest.package_url $Manifest.sha256 $package
    $entry = Join-Path $prefix 'node_modules\@jeffreycao\copilot-api\dist\main.js'
    $npm = Join-Path $nodeRoot 'node_modules\npm\bin\npm-cli.js'
    Assert-ProxyProtectedPath $npm | Out-Null
    $npmLog = Join-Path $stage 'proxy-stage-npm.log'
    $oldPath = $env:Path
    $oldErrorPreference = $ErrorActionPreference
    try {
        $env:Path = "$nodeRoot;$([Environment]::SystemDirectory)"
        $ErrorActionPreference = 'Continue'
        & $node $npm install --global --prefix $prefix --cache (Join-Path $stage 'empty-npm-cache') --offline --registry 'http://127.0.0.1:9/' --no-fund --no-audit --ignore-scripts --engine-strict $package *> $npmLog
        $npmExit = $LASTEXITCODE
    } finally { $env:Path = $oldPath; $ErrorActionPreference = $oldErrorPreference }
    if ($npmExit -ne 0) {
        if (Select-String -LiteralPath $npmLog -Pattern 'EBADENGINE|ENOTCACHED|EINTEGRITY' -Quiet) { throw 'Candidate package has an incompatible engine, incomplete offline bundle, or integrity failure' }
        throw "PROXY_RETRYABLE: Candidate dependency installation failed before service mutation; see $npmLog"
    }
    $packageMetadata = Get-Content -Raw -LiteralPath (Join-Path $prefix 'node_modules\@jeffreycao\copilot-api\package.json') | ConvertFrom-Json
    if ($packageMetadata.version -cne $Manifest.version -or -not (Test-Path -LiteralPath $entry)) { throw 'Candidate package version or entry validation failed' }
    Assert-ProxyProtectedPath $entry | Out-Null
    try {
        $ErrorActionPreference = 'Continue'
        & $node $entry "--api-home=$(Join-Path $stage 'candidate-check-home')" --help *> (Join-Path $stage 'proxy-stage-check.log')
        $checkExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldErrorPreference }
    if ($checkExit -ne 0) { throw 'Candidate proxy cannot start on the portable Node runtime' }
    return @{ node = $node; entry = $entry; prefix = $prefix }
}

function Install-ProxyTrustedNssm {
    $programRoot = Get-ProxyProgramRoot
    Assert-ProxyProtectedPath $programRoot | Out-Null
    $stage = Join-Path $programRoot ('nssm-stage-' + [guid]::NewGuid().ToString('N'))
    New-ProxyProtectedDirectory $stage
    $archive = Join-Path $stage 'nssm.zip'
    $zipHash = '727d1e42275c605e0f04aba98095c38a8e1e46def453cdffce42869428aa6743'
    Get-VerifiedProxyDownload 'https://github.com/escapecat/gc2cc/releases/download/nssm-2.24/nssm-2.24.zip' $zipHash $archive
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try {
        $entry = $zip.GetEntry('nssm-2.24/win64/nssm.exe')
        if (-not $entry) { throw 'Verified NSSM archive lacks the exact win64 entry' }
        $temporary = Join-Path $stage 'nssm.exe'
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $temporary, $false)
        $stream = $entry.Open()
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $expectedExeHash = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
        finally { $stream.Dispose(); $sha.Dispose() }
    } finally { $zip.Dispose() }
    Set-ProxyProtectedFile $temporary
    if ((Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash -cne $expectedExeHash) { throw 'NSSM extraction differs from the verified ZIP entry' }
    $bin = Join-Path $programRoot 'bin'
    Assert-ProxyNoReparsePath $bin
    if (Test-Path -LiteralPath $bin) { Assert-ProxyProtectedPath $bin | Out-Null }
    else { New-ProxyProtectedDirectory $bin }
    $destination = Join-Path $bin 'nssm.exe'
    Assert-ProxyNoReparsePath $destination
    if (Test-Path -LiteralPath $destination) {
        Assert-ProxyProtectedPath $destination | Out-Null
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -cne $expectedExeHash) {
            try { $exclusive = [IO.File]::Open($destination, 'Open', 'ReadWrite', 'None'); $exclusive.Dispose() }
            catch { throw 'Protected NSSM differs and is in-use or locked; explicit maintenance is required' }
            [IO.File]::Replace($temporary, $destination, [NullString]::Value)
        }
    } else { [IO.File]::Move($temporary, $destination) }
    $receiptPath = Join-Path $programRoot 'nssm-source.json'
    if (Test-Path -LiteralPath $receiptPath) { Assert-ProxyProtectedPath $receiptPath | Out-Null }
    Write-ProxyJson $receiptPath @{ archive_sha256 = $zipHash; executable_sha256 = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash }
    Set-ProxyProtectedFile $receiptPath
    Assert-ProxyProtectedPath $destination | Out-Null
}

function Get-ProxyTrustedNssm {
    $root = Get-ProxyProgramRoot
    $path = Assert-ProxyProtectedPath (Join-Path $root 'bin\nssm.exe')
    $receiptPath = Assert-ProxyProtectedPath (Join-Path $root 'nssm-source.json')
    $receipt = Get-Content -Raw -LiteralPath $receiptPath | ConvertFrom-Json
    if ($receipt.archive_sha256 -cne '727d1e42275c605e0f04aba98095c38a8e1e46def453cdffce42869428aa6743' -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -cne $receipt.executable_sha256) { throw 'Protected NSSM does not match its verified source receipt' }
    return $path
}

function Get-ProxyServiceSetting {
    param([object] $Config, [string] $Setting)
    if ($Setting -cnotin @('Application', 'AppParameters', 'AppDirectory', 'AppStdout', 'AppStderr')) { throw 'Proxy service setting is not supported' }
    $key = $null
    try {
        # NSSM emits UTF-16 to pipes; PowerShell's native decoder can insert NULs.
        $key = Open-ProxyServiceParametersKey $Config -Writable $false
        if (-not $key) { throw 'Proxy service parameter key is missing' }
        $value = $key.GetValue($Setting, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($null -eq $value -and $Setting -cin @('AppStdout', 'AppStderr')) { return '' }
        if ($value -isnot [string] -or $key.GetValueKind($Setting) -notin @([Microsoft.Win32.RegistryValueKind]::String, [Microsoft.Win32.RegistryValueKind]::ExpandString)) { throw 'Proxy service setting is not a string' }
        return $value
    } catch { throw "Unable to read proxy service $Setting exactly" }
    finally { if ($key) { $key.Dispose() } }
}

function Open-ProxyServiceParametersKey {
    param([object] $Config, [bool] $Writable = $true)
    if ($Config.service_name -isnot [string] -or $Config.service_name -notmatch '^[A-Za-z0-9_-]{1,256}$') { throw 'Proxy service name is invalid' }
    return [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SYSTEM\CurrentControlSet\Services\$($Config.service_name)\Parameters", $Writable)
}

function Set-ProxyServiceSetting {
    param([object] $Config, [string] $Setting, [string] $Value)
    if ($Setting -ceq 'AppParameters') {
        $key = $null
        try {
            # Windows PowerShell native argument passing removes embedded path quotes.
            $key = Open-ProxyServiceParametersKey $Config
            if (-not $key) { throw 'Proxy service parameter key is missing' }
            $key.SetValue('AppParameters', $Value, [Microsoft.Win32.RegistryValueKind]::ExpandString)
            $stored = $key.GetValue('AppParameters', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($stored -isnot [string] -or $stored -cne $Value) { throw 'Proxy service parameters did not round-trip exactly' }
        } catch { throw 'Unable to set proxy service AppParameters exactly' }
        finally { if ($key) { $key.Dispose() } }
        return
    }
    $previous = $ErrorActionPreference
    try { $ErrorActionPreference = 'Continue'; & (Get-ProxyTrustedNssm) set $Config.service_name $Setting $Value *> $null; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "Unable to set proxy service $Setting" }
}

function Set-ProxyServiceImagePath {
    param([object] $Config)
    $service = Get-CimInstance Win32_Service -Filter "Name='$($Config.service_name)'"
    $result = Invoke-CimMethod -InputObject $service -MethodName Change -Arguments @{ PathName = ('"' + (Get-ProxyTrustedNssm) + '"') }
    if ($result.ReturnValue -ne 0) { throw 'Unable to migrate the proxy service to protected NSSM' }
}

function Assert-ProxyOriginalService {
    param([object] $Config, [string] $Parameters, [string] $Directory, [string] $Application)
    $service = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$($Config.service_name)"
    $image = ([string]$service.ImagePath).Trim('"')
    if ($service.ObjectName -notin @('LocalSystem', 'NT AUTHORITY\SYSTEM') -or
        $image -notin @((Join-Path $Config.install_dir 'bin\nssm.exe'), (Join-Path (Get-ProxyProgramRoot) 'bin\nssm.exe'))) { throw 'Existing SCM service identity is not a recognized proxy installation' }
    $index = $Parameters.IndexOf(' start ', [StringComparison]::Ordinal)
    if ($index -lt 0) { throw 'Existing proxy service start arguments are unrecognized' }
    $entry = $Parameters.Substring(0, $index).Trim('"')
    if ($entry -ieq (Join-Path $Config.install_dir 'npm\global\node_modules\@jeffreycao\copilot-api\dist\main.js')) {
        if ($Directory -ine $Config.install_dir) { throw 'Legacy proxy working directory is unrecognized' }
    } else {
        Assert-ProxyProtectedPath $Application | Out-Null
        Assert-ProxyProtectedPath $entry | Out-Null
        Assert-ProxyProtectedPath $Directory | Out-Null
    }
    return [string]$service.ImagePath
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
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Get-ProxyPrivateStateDirectory {
    param([string] $StateDirectory)
    $directory = Join-Path $StateDirectory 'proxy-config-snapshots'
    if (Test-Path -LiteralPath $directory) { Assert-ProxyProtectedPath $directory $StateDirectory | Out-Null }
    else { New-Item -ItemType Directory -Path $directory | Out-Null }
    Assert-ProxyNoReparsePath $directory
    Set-ProxySnapshotDirectory $directory
    return $directory
}

function Set-ProxyLogSecurity {
    param([string] $Path, [string] $OwnerSid, [switch] $Directory)
    if ($OwnerSid -notmatch '^S-1-(5-21-|12-1-)\d+(?:-\d+)+$') { throw 'Proxy log reader must be the exact installing user SID' }
    Assert-ProxyNoReparsePath $Path
    $acl = if ($Directory) { New-Object Security.AccessControl.DirectorySecurity } else { New-Object Security.AccessControl.FileSecurity }
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18','S-1-5-32-544',$OwnerSid)) {
        $rights = if ($sid -eq $OwnerSid) { 'Read' } else { 'FullControl' }
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $rule = if ($Directory) { New-Object Security.AccessControl.FileSystemAccessRule($identity, $rights, 'ContainerInherit,ObjectInherit', 'None', 'Allow') } else { New-Object Security.AccessControl.FileSystemAccessRule($identity, $rights, 'Allow') }
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Get-ProxyServiceLogPath {
    param([object] $Config, [string] $StateDirectory)
    $directory = Join-Path $StateDirectory 'service-logs'
    if (Test-Path -LiteralPath $directory) { Assert-ProxyProtectedPath $directory $StateDirectory | Out-Null }
    else { New-Item -ItemType Directory -Path $directory | Out-Null }
    Set-ProxyLogSecurity $directory $Config.owner_sid -Directory
    $path = Join-Path $directory 'copilot-api.log'
    if (Test-Path -LiteralPath $path) {
        Assert-ProxyProtectedPath $path $StateDirectory | Out-Null
        Set-ProxyLogSecurity $path $Config.owner_sid
    }
    return $path
}

function Save-ProxyConfigSnapshot {
    param([object] $Config, [string] $Path, [string] $StateDirectory)
    $verifiedPath = Assert-ProxyConfigPath $Config $Path
    $directory = Get-ProxyPrivateStateDirectory $StateDirectory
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
        param([string] $State, [string] $Message = '', [object] $Attestation = $null)
        $record = @{ schema_version = 1; state = $State; version = $Manifest.version; sha256 = $Manifest.sha256; message = $Message; attempts = $AttemptNumber; updated_at = (Get-ProxyUtcNow).ToString('o') }
        if ($Attestation) { $record.runtime_attestation = $Attestation }
        Write-ProxyJson $statusPath $record
    }
    Assert-ProxyProtectedPath $StateDirectory $StateDirectory | Out-Null
    $switchStarted = $false
    try {
    $hasProtectedRuntime = Test-Path -LiteralPath (Join-Path $StateDirectory 'proxy-runtime.json')
    $comparison = Compare-ProxyVersion (Get-ProxyVersion $Config $StateDirectory) $Manifest.version
    if (-not $hasProtectedRuntime -and $comparison -gt 0) { throw 'Legacy proxy is newer than the target; refusing a downgrade' }
    if ($hasProtectedRuntime -and $comparison -ge 0) {
        if ($DiscoverOnly) {
            Write-ProxyJson $pendingPath @{ schema_version = 1; state = 'up_to_date'; version = $Manifest.version; sha256 = $Manifest.sha256; updated_at = [DateTime]::UtcNow.ToString('o') }
        } else {
            Test-ProxyHealth $Config
            $installed = Get-Content -Raw -LiteralPath (Join-Path $StateDirectory 'proxy-runtime.json') | ConvertFrom-Json
            $attestation = Get-ProxyRuntimeAttestation $Config $installed.node $installed.entry
            & $writeStatus 'completed' 'The same or a newer proxy is already healthy; no downgrade performed.' $attestation
        }
        return 'up_to_date'
    }
    if ($DiscoverOnly) {
        Write-ProxyJson $pendingPath @{ schema_version = 1; state = 'pending'; version = $Manifest.version; sha256 = $Manifest.sha256; updated_at = [DateTime]::UtcNow.ToString('o') }
        return 'pending'
    }
        Assert-ProxyIdle $Config
        & $writeStatus 'staging'
        $root = Get-ProxyRuntimeRoot
        $candidate = New-ProxyCandidate $Config $Manifest $StateDirectory
        $node = Assert-ProxyChildPath $root $candidate.node
        $entry = Assert-ProxyChildPath $root $candidate.entry
        $prefix = Assert-ProxyChildPath $root $candidate.prefix
        foreach ($path in @($node, $entry, $prefix)) { Assert-ProxyProtectedPath $path | Out-Null }
        Assert-ProxyIdle $Config
        $previousApplication = Get-ProxyServiceSetting $Config 'Application'
        $previousParameters = Get-ProxyServiceSetting $Config 'AppParameters'
        $previousDirectory = Get-ProxyServiceSetting $Config 'AppDirectory'
        $previousStdout = Get-ProxyServiceSetting $Config 'AppStdout'
        $previousStderr = Get-ProxyServiceSetting $Config 'AppStderr'
        $previousImagePath = Assert-ProxyOriginalService $Config $previousParameters $previousDirectory $previousApplication
        $configPath = Get-ProxyDefaultConfigPath $Config $previousParameters
        $startIndex = $previousParameters.IndexOf(' start ', [StringComparison]::Ordinal)
        if ($startIndex -lt 0) { throw 'Existing proxy service start arguments are unrecognized' }
        $nextParameters = "`"$entry`"" + $previousParameters.Substring($startIndex)
        $pointerPath = Join-Path $StateDirectory 'proxy-runtime.json'
        Assert-ProxyNoReparsePath $pointerPath
        $previousPointer = if (Test-Path -LiteralPath $pointerPath) { Get-Content -Raw -LiteralPath $pointerPath | ConvertFrom-Json } else { $null }
        $nextLog = Get-ProxyServiceLogPath $Config $StateDirectory
        $previous = @{ schema_version = 1; service_name = $Config.service_name; node = $previousApplication; parameters = $previousParameters; directory = $previousDirectory; stdout = $previousStdout; stderr = $previousStderr; original_image_path = $previousImagePath; runtime = $previousPointer }
        $journalPath = Join-Path (Get-ProxyPrivateStateDirectory $StateDirectory) 'proxy-rollback.json'
        if (Test-Path -LiteralPath $journalPath) { Assert-ProxyProtectedPath $journalPath $StateDirectory | Out-Null }
        Write-ProxyJson $journalPath $previous
        & $writeStatus 'switching'
        $switchStarted = $true
        $configSnapshot = $null
        try {
            Stop-ProxyService $Config
            $configSnapshot = Save-ProxyConfigSnapshot $Config $configPath $StateDirectory
            $previous.config_snapshot = $configSnapshot
            Write-ProxyJson $journalPath $previous
            Set-ProxyServiceImagePath $Config
            Set-ProxyServiceSetting $Config 'Application' $node
            Set-ProxyServiceSetting $Config 'AppParameters' $nextParameters
            Set-ProxyServiceSetting $Config 'AppDirectory' $prefix
            Set-ProxyServiceSetting $Config 'AppStdout' $nextLog
            Set-ProxyServiceSetting $Config 'AppStderr' $nextLog
            Start-ProxyService $Config
            Test-ProxyHealth $Config
            $attestation = Get-ProxyRuntimeAttestation $Config $node $entry
            Write-ProxyJson $pointerPath @{ schema_version = 1; version = $Manifest.version; sha256 = $Manifest.sha256; node = $node; entry = $entry; prefix = $prefix }
            & $writeStatus 'completed' '' $attestation
        } catch {
            $failure = $_
            Stop-ProxyService $Config
            Assert-ProxyProtectedPath $journalPath $StateDirectory | Out-Null
            $rollback = Get-Content -Raw -LiteralPath $journalPath | ConvertFrom-Json
            if ($rollback.schema_version -ne 1 -or $rollback.service_name -cne $Config.service_name) { throw 'Protected rollback journal identity mismatch' }
            Set-ProxyServiceImagePath $Config
            Set-ProxyServiceSetting $Config 'Application' $rollback.node
            Set-ProxyServiceSetting $Config 'AppParameters' $rollback.parameters
            Set-ProxyServiceSetting $Config 'AppDirectory' $rollback.directory
            Set-ProxyServiceSetting $Config 'AppStdout' $rollback.stdout
            Set-ProxyServiceSetting $Config 'AppStderr' $rollback.stderr
            if ($configSnapshot) { Restore-ProxyConfigSnapshot $Config $configSnapshot }
            Start-ProxyService $Config
            Test-ProxyHealth $Config
            if ($previousPointer) { Write-ProxyJson $pointerPath $previousPointer }
            elseif (Test-Path -LiteralPath $pointerPath) { Remove-Item -LiteralPath $pointerPath -Force }
            throw "Candidate rolled back to the previous service: $failure"
        }
        return 'completed'
    } catch {
        if ($DiscoverOnly) { throw }
        if ($_ -match 'PROXY_WAITING_FOR_IDLE:') { & $writeStatus 'waiting_for_idle' ([string]$_); return 'waiting_for_idle' }
        $failureState = Write-ProxyFailure $statusPath $Manifest $AttemptNumber ([string]$_) $switchStarted
        if ($failureState -eq 'retryable_failed') { return $failureState }
        throw
    }
}

function Invoke-ProxyMaintenance {
    param([string] $ConfigPath, [switch] $CheckOnly)
    $stateDirectory = Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))
    Assert-ProxyProtectedPath $stateDirectory $stateDirectory | Out-Null
    Assert-ProxyProtectedPath $ConfigPath $stateDirectory | Out-Null
    foreach ($name in @('pending-proxy-update.json','proxy-update-status.json','proxy-runtime.json','proxy-rollback.json','proxy-discovery.lock','proxy-update.lock')) {
        $existing = Join-Path $stateDirectory $name
        if (Test-Path -LiteralPath $existing) { Assert-ProxyProtectedPath $existing $stateDirectory | Out-Null }
    }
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
