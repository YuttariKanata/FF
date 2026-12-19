[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Expression,

    [Parameter(Mandatory)]
    [ValidatePattern('^-?\d+$')]
    [string]$Start,

    [ValidateRange(1, 100)]
    [int]$Count = 20,

    [switch]$IncludeFactors,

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

Write-Host "Requesting family '$Expression' from index $Start..." -ForegroundColor Cyan
$response = Get-FactorFamily -Expression $Expression -Start $Start -Count $Count -IncludeFactors:$IncludeFactors

$members = @(Get-FactorDbProperty -InputObject $response -Name 'members')
$rows = @(
    foreach ($item in $members) {
        $factorParts = @(
            foreach ($factor in @(Get-FactorDbProperty -InputObject $item -Name 'factors')) {
                $base = [string](Get-FactorDbProperty -InputObject $factor -Name 'base')
                $exponentValue = Get-FactorDbProperty -InputObject $factor -Name 'exponent'
                $exponent = if ($null -eq $exponentValue) { 1 } else { [int]$exponentValue }
                $factorStatus = [string](Get-FactorDbProperty -InputObject $factor -Name 'status')
                $power = if ($exponent -gt 1) { "^$exponent" } else { '' }
                "$base$power [$factorStatus]"
            }
        )

        $member = Get-FactorDbProperty -InputObject $item -Name 'member'
        [PSCustomObject][ordered]@{
            index         = [string](Get-FactorDbProperty -InputObject $item -Name 'x')
            id            = [string](Get-FactorDbProperty -InputObject $member -Name 'id')
            status        = [string](Get-FactorDbProperty -InputObject $member -Name 'status')
            digits        = [int](Get-FactorDbProperty -InputObject $member -Name 'digits')
            preview       = [string](Get-FactorDbProperty -InputObject $item -Name 'preview')
            tail          = [string](Get-FactorDbProperty -InputObject $item -Name 'tail')
            term          = [string](Get-FactorDbProperty -InputObject $item -Name 'term')
            known_factors = $factorParts -join ' * '
        }
    }
)

$safeExpression = ($Expression -replace '[^A-Za-z0-9._-]+', '_').Trim('_')
if ([string]::IsNullOrWhiteSpace($safeExpression)) {
    $safeExpression = 'family'
}
if ($safeExpression.Length -gt 48) {
    $safeExpression = $safeExpression.Substring(0, 48)
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$baseName = "family-$safeExpression-$Start-$stamp"
$jsonPath = Join-Path $OutputDir "$baseName.json"
$csvPath = Join-Path $OutputDir "$baseName.csv"
$next = Get-FactorDbProperty -InputObject $response -Name 'next'

$document = [PSCustomObject][ordered]@{
    schema_version   = 1
    source           = 'FactorDB JSON-RPC get_family'
    fetched_at       = (Get-Date).ToUniversalTime().ToString('o')
    expression       = $Expression
    requested_start  = $Start
    requested_count  = $Count
    returned_count   = $members.Count
    next             = $next
    factors_included = [bool]$IncludeFactors
    response         = $response
}

$json = $document | ConvertTo-Json -Depth 100
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))

if ($rows.Count -gt 0) {
    $rows | Export-Csv -LiteralPath $csvPath -Encoding utf8
}
else {
    'index,id,status,digits,preview,tail,term,known_factors' | Set-Content -LiteralPath $csvPath -Encoding utf8
}

Write-Host ''
Write-Host "Returned members: $($members.Count)/$Count"
if ($null -ne $next) {
    Write-Host "Next index:       $next"
}
if ($rows.Count -gt 0) {
    $rows | Format-Table index, status, digits, known_factors -AutoSize -Wrap
}
Write-Host ''
Write-Host 'Saved:'
Write-Host $jsonPath
Write-Host $csvPath
Write-Host 'This command only reads FactorDB; it does not create numbers or submit factors.' -ForegroundColor Cyan
