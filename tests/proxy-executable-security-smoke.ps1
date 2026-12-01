[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'update-proxy.ps1') -LibraryOnly
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-security-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$script:programRoot = Join-Path $testRoot 'protected'
New-Item -ItemType Directory -Path (Join-Path $script:programRoot 'proxy-runtimes'), (Join-Path $script:programRoot 'bin') -Force | Out-Null
function Get-ProxyProgramRoot { return $script:programRoot }
$script:badOwner = ''; $script:badWriter = ''; $script:reparse = ''; $script:downloads = 0
$userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
function Get-Acl {
    param($LiteralPath)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $owner = if ($LiteralPath -eq $script:badOwner) { $userSid } else { New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544') }
    $acl.SetOwner($owner)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18','S-1-5-32-544')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'Allow')))
    }
    if ($LiteralPath -eq $script:badWriter) { $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($userSid, 'DeleteSubdirectoriesAndFiles,Write', 'Allow'))) }
    return $acl
}
function Get-Item {
    param([switch]$Force,$LiteralPath)
    if ($LiteralPath -eq $script:reparse) { return [pscustomobject]@{ Attributes = [IO.FileAttributes]::ReparsePoint } }
    Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath -Force:$Force
}
function Set-Acl { param($LiteralPath,$AclObject) $script:lastAcl = $AclObject }
function Get-VerifiedProxyDownload { param($Uri,$Sha256,$Destination) $script:downloads++; throw 'Unexpected download in a refusal fixture' }
function Refuses { param([scriptblock]$Action,[string]$Pattern) try { & $Action; throw 'Unsafe fixture was accepted' } catch { if ($_ -notmatch $Pattern) { throw } } }
try {
    Assert-ProxyProtectedPath (Get-ProxyRuntimeRoot) | Out-Null
    $script:badOwner = Get-ProxyRuntimeRoot
    Refuses { Assert-ProxyProtectedPath (Get-ProxyRuntimeRoot) } 'untrusted owner'
    $script:badOwner = ''; $script:badWriter = $script:programRoot
    Refuses { New-ProxyCandidate @{} @{} $testRoot } 'writable or replaceable'
    if ($script:downloads -ne 0) { throw 'Untrusted root reached download or executable admission' }
    $script:badWriter = ''; $script:reparse = Get-ProxyRuntimeRoot
    Refuses { Assert-ProxyProtectedPath (Get-ProxyRuntimeRoot) } 'reparse'
    $script:reparse = ''
    Set-ProxyProtectedDirectory $script:programRoot
    if ($script:lastAcl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') { throw 'Directory protection retains an installing-user owner' }
    if (-not $script:lastAcl.AreAccessRulesProtected) { throw 'Directory protection retains inherited write access' }
    $exe = Join-Path $script:programRoot 'bin\nssm.exe'
    [IO.File]::WriteAllText($exe, 'not executable fixture bytes')
    Write-ProxyJson (Join-Path $script:programRoot 'nssm-source.json') @{ archive_sha256 = '727d1e42275c605e0f04aba98095c38a8e1e46def453cdffce42869428aa6743'; executable_sha256 = ('0' * 64) }
    Refuses { Get-ProxyTrustedNssm } 'verified source receipt'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipFixture = Join-Path $testRoot 'fixture.zip'
    $zip = [IO.Compression.ZipFile]::Open($zipFixture, 'Create')
    try {
        $zipEntry = $zip.CreateEntry('nssm-2.24/win64/nssm.exe')
        $writer = New-Object IO.StreamWriter($zipEntry.Open())
        try { $writer.Write('authenticated ZIP fixture controller bytes') } finally { $writer.Dispose() }
    } finally { $zip.Dispose() }
    function New-ProxyProtectedDirectory { param($Path,$Root) if (Test-Path -LiteralPath $Path) { throw 'Existing staging fixture' }; New-Item -ItemType Directory -Path $Path | Out-Null }
    function Get-VerifiedProxyDownload { param($Uri,$Sha256,$Destination) Copy-Item -LiteralPath $zipFixture -Destination $Destination }
    Install-ProxyTrustedNssm
    [IO.File]::SetLastWriteTimeUtc($exe, [DateTime]'2000-01-01')
    Install-ProxyTrustedNssm
    if ([IO.File]::GetLastWriteTimeUtc($exe) -ne [DateTime]'2000-01-01') { throw 'Repeated bootstrap rewrites an unchanged protected NSSM executable' }
    [IO.File]::WriteAllText($exe, 'different locked controller fixture')
    $locked = [IO.File]::Open($exe, 'Open', 'Read', 'Read')
    try { Refuses { Install-ProxyTrustedNssm } 'in-use or locked' } finally { $locked.Dispose() }
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'update-proxy.ps1'), [ref]$null, [ref]$null)
    $candidate = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'New-ProxyCandidate' }, $true).Body.Extent.Text
    if ($candidate.Contains('if (-not (Test-Path -LiteralPath $node))') -or -not $candidate.Contains("'candidate-' + [guid]::NewGuid()") -or
        $candidate.IndexOf('Get-VerifiedProxyDownload $Manifest.node_url') -ge $candidate.IndexOf('Expand-Archive') -or
        $candidate.IndexOf('Expand-Archive') -ge $candidate.IndexOf('& $node --version') -or
        -not $candidate.Contains("--offline --registry 'http://127.0.0.1:9/'") -or -not $candidate.Contains('--engine-strict') -or -not $candidate.Contains("'empty-npm-cache'")) { throw 'Fresh verified protected Node/offline consumer source boundary changed' }
    function Get-VerifiedProxyDownload { param($Uri,$Sha256,$Destination) throw 'fixture Node ZIP SHA-256 mismatch before execution' }
    $manifestForHash = Get-Content -Raw -LiteralPath (Join-Path $repo 'proxy-release.json') | ConvertFrom-Json
    Refuses { New-ProxyCandidate @{} $manifestForHash $testRoot } 'ZIP SHA-256 mismatch before execution'
    $legacyConfig = @{ install_dir = (Join-Path $testRoot 'legacy-user'); service_name = 'fixture'; pages_base_url = 'https://escapecat.github.io/gc2cc'; npm_registry = 'https://example.invalid/'; port = 4141 }
    $state = Join-Path $testRoot 'state'
    $legacyPackage = Join-Path $legacyConfig.install_dir 'npm\global\node_modules\@jeffreycao\copilot-api'
    New-Item -ItemType Directory -Path $legacyPackage,$state -Force | Out-Null
    $script:legacyEntry = Join-Path $legacyPackage 'dist\main.js'
    function Get-ItemProperty { param($LiteralPath) return [pscustomobject]@{ AppParameters = "$script:legacyEntry start --port 4141" } }
    function Stop-ProxyService { param($Config) $script:stops++ }
    $script:stops = 0
    Write-ProxyJson (Join-Path $legacyPackage 'package.json') @{ version = '9.0.0' }
    Write-ProxyJson (Join-Path $legacyConfig.install_dir 'proxy-runtime.json') @{ version = '99.0.0' }
    if ((Get-ProxyVersion $legacyConfig $state) -ne '9.0.0') { throw 'Privileged version admission trusts a user pointer instead of SCM-bound legacy metadata' }
    $manifest = Get-Content -Raw -LiteralPath (Join-Path $repo 'proxy-release.json') | ConvertFrom-Json
    Refuses { Invoke-ProxyUpdate $legacyConfig $manifest $state } 'newer than the target'
    if ($script:stops -ne 0) { throw 'Legacy newer package reached service mutation' }
    Write-ProxyJson (Join-Path $legacyPackage 'package.json') @{ version = 'unrecognized' }
    Refuses { Invoke-ProxyUpdate $legacyConfig $manifest $state } 'version is unrecognized'
    Write-ProxyJson (Join-Path $legacyPackage 'package.json') @{}
    Refuses { Invoke-ProxyUpdate $legacyConfig $manifest $state } 'version is unrecognized'
    [IO.File]::WriteAllText((Join-Path $legacyPackage 'package.json'), 'private-malformed-fixture-do-not-echo')
    Refuses { Invoke-ProxyUpdate $legacyConfig $manifest $state } 'metadata cannot be parsed'
    $failure = Get-Content -Raw -LiteralPath (Join-Path $state 'proxy-update-status.json')
    if ($failure.Contains('private-malformed-fixture-do-not-echo') -or $script:stops -ne 0) { throw 'Legacy metadata refusal leaks contents or mutates a service' }
    $script:badOwner = Join-Path $state 'config.json'
    Write-ProxyJson $script:badOwner $legacyConfig
    Refuses { Invoke-ProxyMaintenance $script:badOwner } 'untrusted owner'
    $script:badOwner = ''; $script:reparse = Join-Path $state 'proxy-update.lock'
    [IO.File]::WriteAllText($script:reparse, '')
    Refuses { Invoke-ProxyMaintenance (Join-Path $state 'config.json') } 'reparse'
    $script:reparse = ''
    $script:stageCalls = 0
    function New-ProxyCandidate { param($Config,$Manifest,$StateDirectory) $script:stageCalls++; throw 'fixture reached protected staging' }
    function Assert-ProxyIdle { param($Config) }
    Write-ProxyJson (Join-Path $legacyPackage 'package.json') @{ version = $manifest.version }
    Refuses { Invoke-ProxyUpdate $legacyConfig $manifest $state } 'fixture reached protected staging'
    if ($script:stageCalls -ne 1 -or $script:stops -ne 0) { throw 'Equal-version legacy layout was incorrectly considered a protected completed migration' }
    function Get-ProxyTrustedNssm { return $exe }
    $node = Join-Path (Get-ProxyRuntimeRoot) 'node.exe'; $entry = Join-Path (Get-ProxyRuntimeRoot) 'main.js'
    [IO.File]::WriteAllText($node, 'not executable fixture bytes'); [IO.File]::WriteAllText($entry, 'fixture')
    $script:wrongParent = $false; $script:wrongEntry = $false; $script:wrongPid = $false
    function Get-NetTCPConnection { param($LocalPort,$State) return [pscustomobject]@{ OwningProcess = 43 } }
    function Get-CimInstance {
        param($ClassName,$Filter)
        if ($ClassName -eq 'Win32_Service') { return [pscustomobject]@{ ProcessId = 42 } }
        if ($Filter -eq 'ProcessId=42') { return [pscustomobject]@{ ProcessId = 42; ExecutablePath = $exe } }
        $parent = if ($script:wrongParent) { 99 } else { 42 }
        $argument = if ($script:wrongEntry) { $entry + '.other' } else { $entry }
        $pidValue = if ($script:wrongPid) { 99 } else { 43 }
        return [pscustomobject]@{ ProcessId = $pidValue; ParentProcessId = $parent; ExecutablePath = $node; CommandLine = "`"$node`" `"$argument`" start --sensitive=never-return-this" }
    }
    $evidence = Get-ProxyRuntimeAttestation @{port=4141;service_name='fixture'} $node $entry
    if (-not $evidence.verified -or ($evidence | ConvertTo-Json).Contains('never-return-this')) { throw 'Process attestation is missing or leaks raw arguments' }
    $script:wrongParent = $true
    Refuses { Get-ProxyRuntimeAttestation @{port=4141;service_name='fixture'} $node $entry } 'verified service'
    $script:wrongParent = $false; $script:wrongEntry = $true
    Refuses { Get-ProxyRuntimeAttestation @{port=4141;service_name='fixture'} $node $entry } 'arguments do not match'
    $script:wrongEntry = $false; $script:wrongPid = $true
    Refuses { Get-ProxyRuntimeAttestation @{port=4141;service_name='fixture'} $node $entry } 'verified service'
    foreach ($wrapper in @('cxp.ps1','ccp.ps1')) {
        $source = Get-Content -Raw -LiteralPath (Join-Path $repo $wrapper)
        if ($source.Contains("`$nssmEsc") -or -not $source.Contains('Restart-Service -Name $proxyService')) { throw 'Wrapper may elevate a user-writable service controller' }
    }
    Write-Host 'protected executable security fixtures passed (no executable, service, network or administrator mutation)'
} finally {
    if ((Split-Path -Parent $testRoot) -ne [IO.Path]::GetTempPath().TrimEnd('\')) { throw 'Unsafe security fixture cleanup' }
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
