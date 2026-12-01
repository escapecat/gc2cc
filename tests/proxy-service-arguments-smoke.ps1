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
$script:lastWritable = $null
$script:lastKey = $null
function Open-ProxyServiceParametersKey {
    param($Config, [bool]$Writable = $true)
    $script:lastWritable = $Writable
    if ($script:missingKey) { return $null }
    $script:lastKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($script:fixtureKeyName, $Writable)
    return $script:lastKey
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
    Assert-Equal $script:lastWritable $true 'Service parameter writes did not request writable access'
    Assert-Equal (Get-ProxyServiceSetting $config 'AppParameters') $value 'Production getter changed the persisted parameters'
    Assert-Equal $script:lastWritable $false 'Service parameter reads requested writable access'
    try { $null = $script:lastKey.GetValue('AppParameters'); throw 'Service read leaked its registry handle' }
    catch { if ($_.Exception.ToString() -notmatch 'closed|disposed') { throw } }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyName)
    try {
        $stored = $key.GetValue('AppParameters', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        Assert-Equal $stored $value 'Persisted parameters differ from the original string'
        Assert-Equal $key.GetValueKind('AppParameters') ([Microsoft.Win32.RegistryValueKind]::ExpandString) 'NSSM requires REG_EXPAND_SZ parameters'
    } finally { $key.Dispose() }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Node
    $start.Arguments = Get-ProxyServiceSetting $config 'AppParameters'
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
        Assert-Equal (Get-ProxyServiceSetting $config 'AppParameters') $literal 'Production getter expanded or changed literal parameters'
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyName)
        try { Assert-Equal $key.GetValue('AppParameters', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) $literal 'Rollback/literal parameters did not round-trip exactly' }
        finally { $key.Dispose() }
    }
    $unicodeProbe = Join-Path $testRoot 'utf16-pipe.js'
    [IO.File]::WriteAllText($unicodeProbe, 'process.stdout.write(Buffer.from("C:\\fixture\\main.js start --port 4141\r\n", "utf16le"))', [Text.UTF8Encoding]::new($false))
    $legacyRead = (& $Node $unicodeProbe | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'UTF-16 native pipe control probe failed' }
    if ($PSVersionTable.PSVersion.Major -eq 5 -and ($legacyRead.IndexOf([char]0) -lt 0 -or $legacyRead.IndexOf(' start ') -ge 0)) { throw 'PS5 control did not reproduce the NSSM UTF-16 pipe decoding failure' }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyName, $true)
    try {
        foreach ($setting in @('Application', 'AppDirectory', 'AppStdout', 'AppStderr')) {
            $key.SetValue($setting, ('  C:\fixture with spaces\' + [char]0x4E2D + '\%GC2CC_LITERAL%  '), [Microsoft.Win32.RegistryValueKind]::ExpandString)
        }
    } finally { $key.Dispose() }
    foreach ($setting in @('Application', 'AppDirectory', 'AppStdout', 'AppStderr')) {
        Assert-Equal (Get-ProxyServiceSetting $config $setting) ('  C:\fixture with spaces\' + [char]0x4E2D + '\%GC2CC_LITERAL%  ') 'Service getter changed whitespace/Unicode/literal environment references'
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($keyName, $true)
    try {
        $key.DeleteValue('AppStdout'); $key.DeleteValue('AppStderr')
        $key.SetValue('Application', 123, [Microsoft.Win32.RegistryValueKind]::DWord)
    } finally { $key.Dispose() }
    foreach ($setting in @('AppStdout', 'AppStderr')) { Assert-Equal (Get-ProxyServiceSetting $config $setting) '' 'Missing optional log paths did not retain the NSSM empty default' }
    try { Get-ProxyServiceSetting $config 'Application'; throw 'Non-string service value was accepted' }
    catch { if ($_ -notmatch 'Unable to read proxy service Application exactly') { throw } }
    try { Get-ProxyServiceSetting $config 'OtherValue'; throw 'Arbitrary service setting was accepted' }
    catch { if ($_ -notmatch 'setting is not supported') { throw } }
    $script:missingKey = $true
    try { Get-ProxyServiceSetting $config 'AppParameters'; throw 'Missing read key was accepted' }
    catch { if ($_ -notmatch 'Unable to read proxy service AppParameters exactly') { throw } }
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
