#Requires -Version 5.1
param([string]$WrapperPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'cxp.ps1'))
$ErrorActionPreference = 'Stop'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($WrapperPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0].Message }
foreach ($definition in $ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst]
}, $false)) { Invoke-Expression $definition.Extent.Text }

$base = 'http://fixture.invalid'
$script:metadata = @()
$script:catalogEntries = @()
foreach ($id in @('gpt-fixture','gemini-fixture','claude-fixture','grok-fixture','mai-fixture','custom/model-high','custom/model')) {
    $script:metadata += @{id=$id;owned_by='Experimental';capabilities=@{type='chat';supports=@{tool_calls=$true;reasoning_effort=@('low','high')};limits=@{max_context_window_tokens=200000;max_prompt_tokens=150000;max_output_tokens=32000}}}
    $script:catalogEntries += @{slug=$id;display_name=$id;visibility='list';supported_in_api=$true;base_instructions="native instructions for $id";context_window=200000;default_reasoning_level='ultra';supported_reasoning_levels=@(@{effort='ultra';description='not supported by provider'})}
}
$script:metadata += @{id='embed';capabilities=@{type='embeddings'}}
$script:catalogEntries += @{slug='embed';visibility='list';supported_in_api=$true}
$script:catalogEntries += @{slug='hidden';visibility='hide';supported_in_api=$true}
$script:catalogEntries += @{slug='unsupported';visibility='list';supported_in_api=$false}
$script:failCatalog = $false
$script:lastCatalogUri = $null
$script:lastCatalogHeaders = $null
function Invoke-WebRequest {
    param($Uri, $Headers, $TimeoutSec, [switch]$UseBasicParsing)
    if ($Headers) {
        $script:lastCatalogUri = $Uri
        $script:lastCatalogHeaders = $Headers
        if ($script:failCatalog) { throw 'Synthetic proxy outage' }
        return @{Content=(@{models=$script:catalogEntries} | ConvertTo-Json -Depth 20)}
    }
    return @{Content=(@{data=$script:metadata} | ConvertTo-Json -Depth 20)}
}
function codex { throw 'Catalog discovery must never run codex debug models or merge local instructions.' }
$models = Get-AvailableModels
if ($models.Count -ne 7) { throw "Expected seven compatible models, got $($models.Count)." }
foreach ($meta in $models) {
    if ($meta.id -notin @($script:metadata.id)) { throw 'Provider identity was changed.' }
}
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-catalog-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
try {
    $codexHome = $testRoot
    $path = Write-CodexCatalog $models
    $first = [IO.File]::ReadAllText($path)
    $entries = ($first | ConvertFrom-Json).models
    if ($entries.Count -ne 7) { throw 'Generated catalog lost compatible models.' }
    foreach ($entry in $entries) {
        if ($entry.base_instructions -ne "native instructions for $($entry.slug)") { throw 'Model instructions borrowed from another vendor.' }
        if (@($entry.supported_reasoning_levels.effort) -contains 'ultra') { throw 'Unsupported effort leaked from a template.' }
        if ($entry.default_reasoning_level -ne 'low') { throw 'Default effort does not match provider capabilities.' }
        if ($entry.auto_compact_token_limit -ne 120000) { throw 'Model input budget was lost.' }
    }
    Write-CodexCatalog $models | Out-Null
    if ([IO.File]::ReadAllText($path) -ne $first) { throw 'Repeated generation changes or amplifies model instructions.' }
    $models[0].catalogModel.display_name = 'Updated provider name'
    Write-CodexCatalog $models | Out-Null
    if ([IO.File]::ReadAllText($path) -notmatch 'Updated provider name') { throw 'Atomic replacement did not publish refreshed metadata.' }
    $first = [IO.File]::ReadAllText($path)
    $invalidModels = @([pscustomobject]@{id='broken';ctx=10;maxOut=20;catalogModel=@{slug='broken'}})
    Write-CodexCatalog $invalidModels -WarningAction SilentlyContinue | Out-Null
    if ([IO.File]::ReadAllText($path) -ne $first) { throw 'Failed refresh overwrote the last good catalog.' }
    $script:failCatalog = $true
    $rejected = $false
    try { Get-AvailableModels | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'Failed discovery must not masquerade as an empty successful list.' }

    # Verify client version discovery avoids 1 MiB legacy catalog truncation without invoking codex.
    $script:failCatalog = $false
    $savedAppData = $env:APPDATA
    $fakeRoot = Join-Path $testRoot 'gc2cc-install'
    $codexHome = Join-Path $fakeRoot 'codex-home'
    $fakePkgDir = Join-Path $fakeRoot 'codex-versions\0.171.0\node_modules\@openai\codex'
    New-Item -ItemType Directory -Path $codexHome, $fakePkgDir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fakePkgDir 'package.json'), '{"name":"@openai/codex","version":"0.171.0"}')
    try {
        $env:APPDATA = Join-Path $testRoot 'empty-appdata'
        function Get-Command { return $null }
        Get-ProxyCodexCatalog | Out-Null
        if ($script:lastCatalogUri -ne "$base/v1/models?client_version=0.171.0") {
            throw "Expected client_version query parameter, got: $($script:lastCatalogUri)"
        }
        if ($script:lastCatalogHeaders['User-Agent'] -ne 'codex_cli_rs/0.171.0 (gc2cc)') {
            throw "Expected semver User-Agent header, got: $($script:lastCatalogHeaders['User-Agent'])"
        }
        Remove-Item -LiteralPath (Join-Path $fakeRoot 'codex-versions') -Recurse -Force
        Get-ProxyCodexCatalog | Out-Null
        if ($script:lastCatalogUri -ne "$base/v1/models") {
            throw "Expected fallback catalog URI without version, got: $($script:lastCatalogUri)"
        }
        if ($script:lastCatalogHeaders['User-Agent'] -ne 'codex_cli_rs/gc2cc') {
            throw "Expected fallback User-Agent header, got: $($script:lastCatalogHeaders['User-Agent'])"
        }
    } finally {
        $env:APPDATA = $savedAppData
        Remove-Item Function:Get-Command -ErrorAction SilentlyContinue
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')
    if ([IO.Path]::GetDirectoryName($resolved) -ne $parent -or [IO.Path]::GetFileName($resolved) -notmatch '^gc2cc-catalog-test-[0-9a-f]{32}$') { throw 'Unexpected cleanup target.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
Write-Host 'CXP provider-owned model catalog behavior tests passed.'
