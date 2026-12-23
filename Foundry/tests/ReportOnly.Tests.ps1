# Dependency-free, offline regression checks for the report-only control flow.
# Do not authenticate or call Azure. Parallel subscription checks are replaced with
# a synthetic fixture because the script runs them in separate runspaces.
$ErrorActionPreference = 'Stop'
$path = Join-Path (Split-Path -Parent $PSScriptRoot) 'EnableFoundryPurview.ps1'
$source = Get-Content -LiteralPath $path -Raw
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Sample did not parse.' }
if ($ast.ParamBlock.Parameters.Name.VariablePath.UserPath -notcontains 'ReportOnly') {
    throw 'The ReportOnly parameter is missing.'
}
$parallelCheck = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Invoke-ParallelCheck'
}, $true)
if (-not $parallelCheck) { throw 'Could not locate the parallel check to stub.' }

$stub = @'
function Invoke-ParallelCheck {
    param($Items, $Token, $ApiVersion, $MaxThreads)
    $script:checkCalls++
    foreach ($item in $Items) {
        $isError = $script:allErrors -or $item.subscriptionId -eq 'synthetic-error'
        @{
            Id = $item.subscriptionId
            Name = $item.displayName
            Policy = $null
            Enabled = if ($isError) { $null } else { $item.subscriptionId -eq 'synthetic-enabled' }
            Error = if ($isError) { 'Synthetic query error' } else { $null }
        }
    }
}
'@
$source = $source.Substring(0, $parallelCheck.Extent.StartOffset) + $stub +
    $source.Substring($parallelCheck.Extent.EndOffset)
$sample = [scriptblock]::Create($source)

# All Azure and menu entry points are fakes. Any unexpected REST call fails.
function Import-Module { param($Name, $ErrorAction); if ($Name -ne 'Az.Accounts') { throw "Unexpected module: $Name" } }
function Connect-AzAccount { $script:signInCalls++ }
function Get-AzAccessToken { param($ResourceUrl); [pscustomobject]@{ Token = 'synthetic-token' } }
function Invoke-RestMethod {
    param($Uri, $Headers, $Method, $Body, $ErrorAction)
    if ($Uri -like 'https://management.azure.com/subscriptions?*' -and -not $Method) {
        return @{ value = @(
            @{ subscriptionId = 'synthetic-enabled'; displayName = 'Enabled' }
            @{ subscriptionId = 'synthetic-disabled'; displayName = 'Disabled' }
            @{ subscriptionId = 'synthetic-error'; displayName = 'Error' }
        ) }
    }
    if ($Uri -like 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?*' -and $Method -eq 'POST') {
        return @{ data = @(@{ subscriptionId = 'synthetic-disabled' }) }
    }
    throw "Unexpected REST request in offline test: $Method $Uri"
}
function Read-Host {
    param($Prompt)
    $script:menuCalls++
    if (-not $script:allowMenu) { throw 'Report-only mode reached the action menu.' }
    return 'Q'
}
function Assert-Equal($actual, $expected, $label) {
    if ($actual -ne $expected) { throw "$label expected $expected, got $actual" }
}

$script:OutputThreshold = 50 # Match the sample script scope when invoked through its test scriptblock.
$script:allowMenu = $false
$script:allErrors = $false
$script:menuCalls = 0
$script:checkCalls = 0
$script:signInCalls = 0
$outputDir = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    $rows = @(& $sample -ReportOnly -Output $outputDir)
    Assert-Equal $rows.Count 3 'All status rows returned'
    Assert-Equal @($rows | Where-Object { $_.Enabled -eq $true }).Count 1 'Enabled row'
    Assert-Equal @($rows | Where-Object { $_.Enabled -eq $false }).Count 1 'Disabled row'
    Assert-Equal @($rows | Where-Object { $_.Error }).Count 1 'Error row'
    Assert-Equal $script:menuCalls 0 'Menu bypassed'
    Assert-Equal $script:checkCalls 1 'Status checked once'
    Assert-Equal $script:signInCalls 1 'Authentication call retained'
    $report = Get-ChildItem -LiteralPath $outputDir -Filter 'PurviewResults_*.txt'
    Assert-Equal @($report).Count 1 'File generated'
    if ((Get-Content -LiteralPath $report.FullName -Raw) -notmatch 'Report-only mode') {
        throw 'Expected report-only completion marker in output file.'
    }

    $rows = @(& $sample -FilterOpenAiSubscriptions -ReportOnly)
    Assert-Equal $rows.Count 1 'Filtered row count'
    Assert-Equal $rows[0].Id 'synthetic-disabled' 'Filter retained'
    Assert-Equal $script:menuCalls 0 'Filtered report bypassed menu'

    $script:allErrors = $true
    $rows = @(& $sample -ReportOnly)
    Assert-Equal @($rows | Where-Object { $_.Error }).Count 3 'All query errors returned'
    Assert-Equal $script:menuCalls 0 'Error-only report bypassed menu'
    $script:allErrors = $false

    $script:allowMenu = $true
    $rows = @(& $sample)
    Assert-Equal $script:menuCalls 1 'Default mode still offers menu'
    Assert-Equal $rows.Count 3 'Default mode returns rows'
    Write-Host 'PASS: report-only mode, output, filtering, all-errors and default interactive mode.'
} finally {
    if (Test-Path -LiteralPath $outputDir) { Remove-Item -LiteralPath $outputDir -Recurse -Force }
}
