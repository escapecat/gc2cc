#Requires -Version 5.1
param([string]$WrapperPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'cxp.ps1'))
$ErrorActionPreference = 'Stop'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($wrapperPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0].Message }
foreach ($definition in $ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst]
}, $false)) {
    Invoke-Expression $definition.Extent.Text
}

function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -ne $Expected) { throw "$Label`: expected '$Expected', got '$Actual'." }
}

$base = 'http://fixture.invalid'
# Synthetic limits exercise the budget independently of live model availability.
$script:fixtureModels = @(
    @{ id = 'gpt-5.5'; capabilities = @{ limits = @{
        max_context_window_tokens = 1178000; max_prompt_tokens = 1050000; max_output_tokens = 128000
    } } },
    @{ id = 'gpt-5.4'; capabilities = @{ limits = @{
        max_context_window_tokens = 1050000; max_prompt_tokens = 922000; max_output_tokens = 128000
    } } },
    @{ id = 'gemini-fixture'; capabilities = @{ limits = @{
        max_context_window_tokens = 200000; max_prompt_tokens = 190000; max_output_tokens = 50000
    } } }
)
function Invoke-WebRequest {
    if ($args -contains '-Headers') {
        $entries = @($script:fixtureModels | ForEach-Object {
            @{slug=$_.id;display_name=$_.id;visibility='list';supported_in_api=$true;base_instructions='fixture instructions'}
        })
        return @{ Content = (@{ models = $entries } | ConvertTo-Json -Depth 10) }
    }
    return @{ Content = (@{ data = $script:fixtureModels } | ConvertTo-Json -Depth 10) }
}
$models = Get-AvailableModels
$largeModel = $models | Where-Object id -eq 'gpt-5.5'
Assert-Equal $largeModel.maxPrompt 1050000 'Provider input limit survives discovery'
Assert-Equal $largeModel.maxOut 128000 'Provider output limit survives discovery'

$budget = Get-CodexContextBudget $largeModel
Assert-Equal $budget.contextWindow 1178000 'Real context window is preserved'
Assert-Equal $budget.inputLimit 1050000 'Input ceiling'
Assert-Equal $budget.autoCompactLimit 840000 'Compaction reserves twenty percent of input capacity'
if ($budget.autoCompactLimit -ge $budget.inputLimit) { throw 'Compaction would begin after the input ceiling.' }
if (940000 -lt $budget.autoCompactLimit) { throw 'A near-limit session still would not compact.' }

$smallerModel = $models | Where-Object id -eq 'gpt-5.4'
Assert-Equal (Get-CodexContextBudget $smallerModel).autoCompactLimit 737600 'Sibling model uses its own input limit'
Assert-Equal (Get-CodexContextBudget ([pscustomobject]@{ctx=200000;maxOut=50000})).inputLimit 150000 'Missing prompt limit reserves output'
Assert-Equal (Get-CodexContextBudget ([pscustomobject]@{ctx=200000;maxPrompt=190000;maxOut=50000})).inputLimit 150000 'Combined window also constrains input'
Assert-Equal (Get-CodexContextBudget ([pscustomobject]@{ctx=200000;maxPrompt=120000;maxOut=50000})).inputLimit 120000 'Stricter prompt limit wins'
Assert-Equal (Get-CodexContextBudget ([pscustomobject]@{ctx=200000})).autoCompactLimit 160000 'Missing output metadata remains bounded'
Assert-Equal (Get-CodexContextBudget ([pscustomobject]@{ctx=0})) $null 'Missing context leaves native defaults'
$invalidRejected = $false
try { Get-CodexContextBudget ([pscustomobject]@{ctx=100;maxOut=100}) | Out-Null } catch { $invalidRejected = $true }
Assert-Equal $invalidRejected $true 'Impossible metadata fails closed'

$catalog = @(Merge-CodexCatalogModels @($models | ForEach-Object { $_.catalogModel }) $models)
foreach ($meta in $models) {
    $entry = $catalog | Where-Object slug -eq $meta.id
    $expected = Get-CodexContextBudget $meta
    Assert-Equal $entry.context_window $expected.contextWindow 'Catalog context'
    Assert-Equal $entry.max_context_window $expected.contextWindow 'Catalog max context'
    Assert-Equal $entry.auto_compact_token_limit $expected.autoCompactLimit 'Catalog compaction threshold'
    Assert-Equal $entry.base_instructions 'fixture instructions' 'Catalog preserves native instructions'
    $arguments = @(Get-CodexContextArguments $meta)
    if ($arguments -notcontains "model_auto_compact_token_limit=$($expected.autoCompactLimit)") { throw 'Launch/catalog threshold drift.' }
    if ($arguments -notcontains 'model_auto_compact_token_limit_scope="total"') { throw 'Preserved prefix is excluded from the trigger.' }
}

$testDirectory = Join-Path ([IO.Path]::GetTempPath()) ('gc2cc-context-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testDirectory | Out-Null
try {
    $codexHome = $testDirectory
    $testConfig = Join-Path $testDirectory 'config.toml'
    [IO.File]::WriteAllText($testConfig, "model_auto_compact_token_limit_scope = `"body_after_prefix`"`n[model_providers.fixture]`nname = `"fixture`"`n")
    Set-CodexTomlOverrides (Join-Path $testDirectory 'catalog.json')
    $config = Get-Content -Raw -LiteralPath $testConfig
    if ($config -notmatch 'model_auto_compact_token_limit_scope = "total"') { throw 'Managed TOML still excludes the prefix.' }
    if ($config -match 'body_after_prefix') { throw 'Stale scope remains in managed TOML.' }
    if ($config -notmatch 'name = "fixture"') { throw 'Unrelated provider configuration changed.' }
    Set-CodexTomlOverrides (Join-Path $testDirectory 'catalog.json')
    Assert-Equal (Get-Content -Raw -LiteralPath $testConfig) $config 'Config update is idempotent'

    function Write-CodexCatalog { return (Join-Path $testDirectory 'catalog.json') }
    function codex { $script:capturedLaunchArguments = @($args) }
    $savedCodeHome = $env:CODEX_HOME
    $savedApiKey = $env:OPENAI_API_KEY
    try {
        Invoke-CodexWithModel 'gpt-5.5' @{reasoningEfforts=@{};bypassPermissions=$false} @('app-server') $null
    } finally {
        $env:CODEX_HOME = $savedCodeHome
        $env:OPENAI_API_KEY = $savedApiKey
    }
    if ($script:capturedLaunchArguments -notcontains 'model_auto_compact_token_limit=840000') { throw 'Actual launch uses a stale threshold.' }
    if ($script:capturedLaunchArguments -notcontains 'model_auto_compact_token_limit_scope="total"') { throw 'Actual launch excludes the prefix.' }
    if ($script:capturedLaunchArguments -notcontains 'model_context_window=1178000') { throw 'Actual launch changes the real window.' }
    if ($script:capturedLaunchArguments -notcontains 'app-server') { throw 'Launch dropped the requested native operation.' }
    if (@($script:capturedLaunchArguments | Where-Object { $_ -match '^model_max_output_tokens\s*=' }).Count) { throw 'Actual launch passes an unsupported output-limit override.' }

    # Exercise the actual launcher (not just its context helper) across vendors
    # and both native dispatch paths. The codex stub never starts a model or API.
    foreach ($case in @(
        @{model='gpt-5.5';window=1178000;compact=840000;input=$null},
        @{model='gemini-fixture';window=200000;compact=120000;input='fixture stdin'},
        @{model='unknown-fixture';window=$null;compact=$null;input=$null}
    )) {
        try {
            Invoke-CodexWithModel $case.model @{reasoningEfforts=@{};bypassPermissions=$false} @('app-server','--stdio') $case.input
        } finally {
            $env:CODEX_HOME = $savedCodeHome
            $env:OPENAI_API_KEY = $savedApiKey
        }
        $actual = @($script:capturedLaunchArguments)
        if (@($actual | Where-Object { $_ -match '^model_max_output_tokens\s*=' }).Count) { throw 'Unsupported override leaked into a vendor or stdin launch.' }
        if ($actual -notcontains ('model="' + $case.model + '"')) { throw 'Launch changed the requested model identity.' }
        if ($actual -notcontains 'app-server' -or $actual -notcontains '--stdio') { throw 'Launch changed native passthrough arguments.' }
        if ($case.window) {
            if ($actual -notcontains "model_context_window=$($case.window)") { throw 'Launch lost the provider context window.' }
            if ($actual -notcontains "model_auto_compact_token_limit=$($case.compact)") { throw 'Launch no longer reserves provider output capacity.' }
            if ($actual -notcontains 'model_auto_compact_token_limit_scope="total"') { throw 'Launch lost full-context compaction scope.' }
        } elseif (@($actual | Where-Object { $_ -match '^model_(context_window|auto_compact_token_limit|auto_compact_token_limit_scope)=' }).Count) {
            throw 'Missing model metadata must preserve native context defaults.'
        }
    }
} finally {
    $resolvedTest = [IO.Path]::GetFullPath($testDirectory)
    $expectedParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ([IO.Path]::GetDirectoryName($resolvedTest) -ne $expectedParent -or [IO.Path]::GetFileName($resolvedTest) -notmatch '^gc2cc-context-test-[0-9a-f]{32}$') {
        throw 'Refusing to remove an unexpected test directory.'
    }
    Remove-Item -LiteralPath $resolvedTest -Recurse -Force
}
Write-Host 'CXP context budget behavior tests passed (no model or production runtime invoked).'
