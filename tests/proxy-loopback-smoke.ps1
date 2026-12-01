#Requires -Version 5.1
[CmdletBinding()]
param([string]$SourceRoot = '')
$ErrorActionPreference = 'Stop'
if (-not $SourceRoot) { $SourceRoot = Split-Path -Parent $PSScriptRoot }
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-ipv4-smoke-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temporary | Out-Null
$serverPath = Join-Path $PSScriptRoot 'fixtures\ipv4-loopback-server.mjs'
$output = Join-Path $temporary 'server.out'
$errorsPath = Join-Path $temporary 'server.err'
$node = Get-Command node -CommandType Application | Select-Object -First 1
$server = Start-Process -FilePath $node.Source -ArgumentList @('"' + $serverPath + '"') -WindowStyle Hidden -PassThru -RedirectStandardOutput $output -RedirectStandardError $errorsPath
try {
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    $port = 0
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($server.HasExited) { throw 'Owned IPv4 fixture exited before listening' }
        if (Test-Path -LiteralPath $output) {
            $reader = [IO.StreamReader]::new([IO.File]::Open($output,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite))
            try { $raw = $reader.ReadToEnd().Trim() } finally { $reader.Dispose() }
            if ($raw -match '^\d+$') { $port = [int]$raw; break }
        }
        Start-Sleep -Milliseconds 50
    }
    if ($port -lt 1024) { throw 'Owned IPv4 fixture did not announce its port' }
    foreach ($leaf in @('cxp.ps1','ccp.ps1')) {
        $tokens=$null; $parseErrors=$null
        $tree=[Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceRoot $leaf),[ref]$tokens,[ref]$parseErrors)
        if ($parseErrors.Count) { throw "Wrapper parse failure: $leaf" }
        $assignment=@($tree.FindAll({param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -eq 'base'},$true))
        if ($assignment.Count -ne 1) { throw "Ambiguous wrapper endpoint: $leaf" }
        . ([ScriptBlock]::Create($assignment[0].Extent.Text))
        $endpoint = [UriBuilder]$base
        if ($endpoint.Host -ne '127.0.0.1' -or $endpoint.Scheme -ne 'http' -or $endpoint.Port -ne 4141) { throw "Wrapper must use the proxy's literal IPv4 loopback endpoint: $leaf" }
        $endpoint.Port=$port
        $base=$endpoint.Uri.AbsoluteUri.TrimEnd('/')
        foreach ($name in @('Test-Proxy','Ensure-Proxy')) {
            $definitions=@($tree.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true))
            if ($definitions.Count -ne 1) { throw "Ambiguous health function: $name" }
            . ([ScriptBlock]::Create($definitions[0].Extent.Text))
        }
        function Restart-ProxyAndWait { throw 'Healthy IPv4 listener must not restart or elevate' }
        if (-not (Test-Proxy)) { throw "Real IPv4 health check failed: $leaf" }
        if (-not (Ensure-Proxy)) { throw "Healthy IPv4 listener was rejected: $leaf" }
        Write-Output "PASS $leaf actual IPv4-only listener; no restart or elevation"
    }
} finally {
    if (-not $server.HasExited) { $server.Kill(); $server.WaitForExit() }
    $server.Dispose()
}
