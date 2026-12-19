[CmdletBinding()]
param(
    [ValidateSet('C', 'CF', 'U', 'new')]
    [string[]]$Kinds = @('C', 'CF'),

    [ValidateRange(1, 10000)]
    [int]$MinOpenDigits = 1,

    [ValidateRange(0, 10000)]
    [int]$MaxOpenDigits = 0,

    [string]$OutputDir = ''
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'results\sequence-frontier'
}
else {
    $OutputDir = [IO.Path]::GetFullPath($OutputDir)
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

Write-Host 'Requesting FactorDB factor_tables...' -ForegroundColor Cyan
$response = Get-FactorTables

$frontiers = @(
    Select-FactorTableFrontiers -Response $response -Kinds $Kinds -MinOpenDigits $MinOpenDigits -MaxOpenDigits $MaxOpenDigits
)

$allFrontierCount = 0
$categories = @(Get-FactorDbProperty -InputObject $response -Name 'categories')
foreach ($category in $categories) {
    $entries = @(Get-FactorDbProperty -InputObject $category -Name 'entries')
    foreach ($entry in $entries) {
        if ($null -ne (Get-FactorDbProperty -InputObject $entry -Name 'frontier')) {
            $allFrontierCount++
        }
    }
}

$frontierCheckedUtc = $null
$frontierChecked = Get-FactorDbProperty -InputObject $response -Name 'frontier_checked'
if ($null -ne $frontierChecked) {
    $frontierCheckedUtc = [DateTimeOffset]::FromUnixTimeSeconds([long]$frontierChecked).UtcDateTime.ToString('o')
}

$document = [PSCustomObject][ordered]@{
    schema_version       = 1
    source               = 'FactorDB JSON-RPC factor_tables'
    fetched_at            = (Get-Date).ToUniversalTime().ToString('o')
    frontier_checked_utc  = $frontierCheckedUtc
    total_frontiers       = $allFrontierCount
    selected_count        = $frontiers.Count
    filters               = [PSCustomObject]@{
        kinds           = @($Kinds)
        min_open_digits = $MinOpenDigits
        max_open_digits = $MaxOpenDigits
    }
    frontiers             = @($frontiers)
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutputDir "factor-table-frontiers-$stamp.json"
$csvPath = Join-Path $OutputDir "factor-table-frontiers-$stamp.csv"

$json = $document | ConvertTo-Json -Depth 100
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))

if ($frontiers.Count -gt 0) {
    $frontiers | Export-Csv -LiteralPath $csvPath -Encoding utf8
}
else {
    'category_id,category,family,formula,parm,oeis,frontier_n,open_digits,open_count,kind' | Set-Content -LiteralPath $csvPath -Encoding utf8
}

$maxLabel = if ($MaxOpenDigits -eq 0) { 'unbounded' } else { [string]$MaxOpenDigits }
Write-Host ''
Write-Host "FactorDB frontier rows: $allFrontierCount"
Write-Host "Selected rows:          $($frontiers.Count)"
Write-Host "Kinds:                  $($Kinds -join ', ')"
Write-Host "Open digits:            $MinOpenDigits..$maxLabel"

if ($frontiers.Count -gt 0) {
    Write-Host ''
    $frontiers | Format-Table category, family, kind, open_digits, open_count, frontier_n -AutoSize -Wrap
}
else {
    Write-Host 'No frontiers matched the selected filters.' -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Saved:'
Write-Host $jsonPath
Write-Host $csvPath
if ($null -ne $frontierCheckedUtc) {
    Write-Host "FactorDB frontier cache checked (UTC): $frontierCheckedUtc"
}
