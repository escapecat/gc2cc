[CmdletBinding()]
param([string] $Node = (Get-Command node.exe -ErrorAction Stop).Source)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'update-proxy.ps1') -LibraryOnly
$keyName = 'Software\gc2cc-service-arguments-test-' + [guid]::NewGuid().ToString('N')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-service-arguments-' + [guid]::NewGuid().ToString('N'))
$config = @{ service_name = 'synthetic-proxy' }
$originalOpener = ${function:Open-ProxyServiceParametersKey}
$script:missingKey = $false
$script:fixtureKeyName = $keyName
function Open-ProxyServiceParametersKey {
    param($Config)
    if ($script:missingKey) { return $null }
    return [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($script:fixtureKeyName, $true)
}
function Get-ProxyTrustedNssm { throw 'AppParameters must not cross a native NSSM argument boundary' }
function Assert-Equal { param($Actual, $Expected, $Message) if ($Actual -cne $Expected) { throw $Message } }
$createdKey = $false
try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    $probe = Join-Path $testRoot 'entry with spaces.js'
    [IO.File]::WriteAllText($probe, 'process.stdout.write(JSON.stringify(process.argv.slice(2)))', [Text.UTF8Encoding]::new($false))
    $created = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($keyName)
    $createdKey = $true
    $created.Dispose()
    $value = '"' + $probe + '" start --port 4141 --label "two words" --empty "" --path "C:\Program Files\fixture"'
    $legacy = & $Node $probe set synthetic-proxy AppParameters $value
    if ($LASTEXITCODE -ne 0) { throw 'Native argv control probe failed' }
    $legacyArgs = ConvertFrom-Json -InputObject $legacy
    if ($PSVersionTable.PSVersion.Major -eq 5 -and $legacyArgs[-1] -ceq $value) { throw 'The PS5 control did not exercise the native quote-loss boundary' }
    Set-ProxyServiceSetting $config 'AppParameters' $value
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyName)
    try {
        $stored = $key.GetValue('AppParameters', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        Assert-Equal $stored $value 'Persisted parameters differ from the original string'
        Assert-Equal $key.GetValueKind('AppParameters') ([Microsoft.Win32.RegistryValueKind]::ExpandString) 'NSSM requires REG_EXPAND_SZ parameters'
    } finally { $key.Dispose() }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Node
    $start.Arguments = $stored
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEnd()
        if (-not $process.WaitForExit(10000) -or $process.ExitCode -ne 0) { throw 'Stored command-line process probe failed' }
        $received = ConvertFrom-Json -InputObject $output
        Assert-Equal $received.Count 9 'Stored command line did not preserve the argument count'
        $expected = @('start', '--port', '4141', '--label', 'two words', '--empty', '', '--path', 'C:\Program Files\fixture')
        Assert-Equal ($received | ConvertTo-Json -Compress) ($expected | ConvertTo-Json -Compress) 'Stored command line changed an argument'
    } finally { $process.Dispose() }
    foreach ($literal in @('"C:\Program Files\fixture\main.js" start --flag "%GC2CC_UNSET_VARIABLE%"', '"C:\Program Files\fixture\main.js" start --label "Unicode-' + [char]0x4E2D + '"')) {
        Set-ProxyServiceSetting $config 'AppParameters' $literal
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyName)
        try { Assert-Equal $key.GetValue('AppParameters', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) $literal 'Rollback/literal parameters did not round-trip exactly' }
        finally { $key.Dispose() }
    }
    $script:missingKey = $true
    try { Set-ProxyServiceSetting $config 'AppParameters' $value; throw 'Missing registry key was accepted' }
    catch { if ($_ -notmatch 'Unable to set proxy service AppParameters exactly') { throw } }
    foreach ($invalid in @('', '..\another', 'name\Parameters', 'name''quoted')) {
        try { & $originalOpener @{ service_name = $invalid }; throw 'Invalid service name was accepted' }
        catch { if ($_ -notmatch 'Proxy service name is invalid') { throw } }
    }
    Write-Output "Service parameter registry/native-process round-trip passed on PowerShell $($PSVersionTable.PSVersion); no service/HKLM mutation"
} finally {
    if ($createdKey -and $keyName -match '^Software\\gc2cc-service-arguments-test-[a-f0-9]{32}$') { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($keyName, $false) }
    if ((Split-Path -Parent $testRoot) -ceq [IO.Path]::GetTempPath().TrimEnd('\') -and (Split-Path -Leaf $testRoot) -match '^gc2cc-service-arguments-[a-f0-9]{32}$') { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
