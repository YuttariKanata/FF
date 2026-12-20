[CmdletBinding()]
param(
    [string]$HistoryPath = '',
    [ValidateRange(1, 1000)]
    [int]$ContributionLimit = 100,
    [switch]$NoContributions
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$resultsRoot = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
if ([string]::IsNullOrWhiteSpace($HistoryPath)) {
    $HistoryPath = Join-Path $resultsRoot 'sequence-frontier\auto-sweep\history.jsonl'
}
else {
    $HistoryPath = (Resolve-Path -LiteralPath $HistoryPath).Path
}
if (-not (Test-Path -LiteralPath $HistoryPath -PathType Leaf)) {
    throw "Sweep history not found: $HistoryPath"
}

Import-Module (Join-Path $PSScriptRoot 'SequenceFrontier.psm1') -Force

$records = [System.Collections.Generic.List[object]]::new()
$lineNumber = 0
foreach ($line in Get-Content -LiteralPath $HistoryPath) {
    $lineNumber++
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try {
        $records.Add(($line | ConvertFrom-Json))
    }
    catch {
        Write-Warning "Ignoring malformed history line $lineNumber."
    }
}

$submitted = @($records | Where-Object { $_.state -eq 'submitted' })
$complete = @($submitted | Where-Object { $_.factorization.complete -eq $true })
$totalFactors = 0
foreach ($r in $submitted) {
    $totalFactors += @($r.factorization.factors).Count
}

$contributionRows = @()
$contributionError = $null
if (-not $NoContributions) {
    try {
        $response = Invoke-FactorDbRpc -Method 'contributions' -Params @{ skip = 0; limit = $ContributionLimit }
        $contributionRows = @(Get-FactorDbProperty -InputObject $response -Name 'rows')
    }
    catch {
        $contributionError = $_.Exception.Message
        Write-Warning "Could not retrieve FactorDB contributions: $contributionError"
    }
}

$summary = [System.Collections.Generic.List[object]]::new()
foreach ($r in $submitted) {
    $parentPreview = [string]$r.number
    $prefixLength = [math]::Min(24, $parentPreview.Length)
    $prefix = $parentPreview.Substring(0, $prefixLength)
    $matched = @($contributionRows | Where-Object {
        $parentDigitsValue = Get-FactorDbProperty -InputObject $_ -Name 'parent_digits'
        $parentPreviewValue = Get-FactorDbProperty -InputObject $_ -Name 'parent_preview'
        ($null -ne $parentDigitsValue) -and
        ([int]$parentDigitsValue -eq [int]$r.digits) -and
        (-not [string]::IsNullOrEmpty([string]$parentPreviewValue)) -and
        ([string]$parentPreviewValue).StartsWith($prefix, [StringComparison]::Ordinal)
    })
    $counted = @($matched | Where-Object { (Get-FactorDbProperty -InputObject $_ -Name 'counted') -eq $true }).Count
    $notCounted = @($matched | Where-Object { (Get-FactorDbProperty -InputObject $_ -Name 'counted') -eq $false }).Count
    $unknown = $matched.Count - $counted - $notCounted

    $factorDbStatus = ''
    if ($null -ne $r.factor_report -and $null -ne $r.factor_report.response) {
        $factorDbStatus = [string](Get-FactorDbProperty -InputObject $r.factor_report.response -Name 'status')
    }
    if ([string]::IsNullOrWhiteSpace($factorDbStatus) -and $r.factor_submission_skipped) {
        $factorDbStatus = 'already registered'
    }

    $summary.Add([PSCustomObject][ordered]@{
        Date = ([string]$r.finished_at)
        Digits = [int]$r.digits
        NumberPrefix = $prefix
        FactorCount = @($r.factorization.factors).Count
        Complete = [bool]$r.factorization.complete
        FactorDB = $factorDbStatus
        CreditTrue = $counted
        CreditFalse = $notCounted
        CreditUnknown = $unknown
        ECMReports = @($r.ecm_reports | Where-Object { $_.submitted -eq $true }).Count
        Seconds = [math]::Round([double]$r.elapsed_seconds, 1)
    })
}

Write-Host ''
Write-Host 'FactorDB sweep summary' -ForegroundColor Cyan
Write-Host "History: $HistoryPath"
Write-Host "Recorded runs: $($records.Count)"
Write-Host "Submitted factorizations: $($submitted.Count)"
Write-Host "Complete factorizations: $($complete.Count)"
Write-Host "Verified factors reported: $totalFactors"
$acceptedEcm = 0
foreach ($r in $submitted) {
    $acceptedEcm += @($r.ecm_reports | Where-Object { $_.submitted -eq $true }).Count
}
Write-Host "Accepted ECM reports: $acceptedEcm"

if ($summary.Count -gt 0) {
    Write-Host ''
    $summary | Format-Table Date, Digits, NumberPrefix, FactorCount, Complete, FactorDB, CreditTrue, CreditFalse, CreditUnknown, ECMReports, Seconds -AutoSize
}

if ($NoContributions) {
    Write-Host ''
    Write-Host 'Contribution lookup skipped (-NoContributions).'
}
elseif ($null -ne $contributionError) {
    Write-Host ''
    Write-Host "Credit totals unavailable: $contributionError" -ForegroundColor Yellow
}
else {
    $allTrue = @($contributionRows | Where-Object { (Get-FactorDbProperty -InputObject $_ -Name 'counted') -eq $true }).Count
    $allFalse = @($contributionRows | Where-Object { (Get-FactorDbProperty -InputObject $_ -Name 'counted') -eq $false }).Count
    Write-Host ''
    Write-Host "Recent contribution rows fetched: $($contributionRows.Count)"
    Write-Host "Counted rows in fetched window: $allTrue"
    Write-Host "Does-not-count rows in fetched window: $allFalse"
    Write-Host 'Per-run credit matching uses parent digit count and the first 24 decimal digits; unmatched rows are not assumed to be zero-credit.'
}
