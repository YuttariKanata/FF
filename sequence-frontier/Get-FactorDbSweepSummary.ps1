[CmdletBinding()]
param(
    [string]$HistoryPath = '',
    [ValidateRange(1, 1000)]
    [int]$ContributionLimit = 100,
    [string]$RecordPaths = '',
    [string[]]$Numbers = @(),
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

$recordPathList = @()
if (-not [string]::IsNullOrWhiteSpace($RecordPaths)) {
    $recordPathList = @($RecordPaths -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

$targetRecords = @($records.ToArray())
if ($recordPathList.Count -gt 0) {
    $targetRecords = @($targetRecords | Where-Object { $recordPathList -contains [string]$_.record_path })
}
elseif ($Numbers.Count -gt 0) {
    $targetRecords = @($targetRecords | Where-Object { $Numbers -contains [string]$_.number })
}

$submitted = @($targetRecords | Where-Object { $_.state -eq 'submitted' })
$complete = @($submitted | Where-Object { $_.factorization.complete -eq $true })
$totalFactors = 0
foreach ($r in $submitted) {
    $totalFactors += @($r.factorization.factors).Count
}

$contributionRows = @()
$contributionError = $null
if (-not $NoContributions) {
    try {
        # The module is re-imported for standalone use, so preserve the API's request pacing here too.
        Start-Sleep -Milliseconds 650
        $response = Get-FactorDbContributions -Skip 0 -Limit $ContributionLimit
        $contributionRows = @(Get-FactorDbProperty -InputObject $response -Name 'rows')
    }
    catch {
        $contributionError = $_.Exception.Message
        Write-Warning "Could not retrieve FactorDB contributions: $contributionError"
    }
}

$summary = [System.Collections.Generic.List[object]]::new()
foreach ($r in $targetRecords) {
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
    $pending = @($matched | Where-Object { $null -eq (Get-FactorDbProperty -InputObject $_ -Name 'counted') }).Count
    $contributionResult = if ($NoContributions) {
        'lookup skipped'
    }
    elseif ($null -ne $contributionError) {
        'lookup failed'
    }
    elseif ($r.state -ne 'submitted') {
        'not submitted'
    }
    elseif ($r.factor_submission_skipped) {
        'submission skipped (not a new credit event)'
    }
    elseif ($matched.Count -eq 0) {
        'no matching row (unconfirmed)'
    }
    else {
        "counted $counted / not counted $notCounted / pending $pending"
    }

    $factorDbStatus = ''
    if ($null -ne $r.factor_report -and $null -ne $r.factor_report.response) {
        $factorDbStatus = [string](Get-FactorDbProperty -InputObject $r.factor_report.response -Name 'status')
    }
    if ([string]::IsNullOrWhiteSpace($factorDbStatus) -and $r.factor_submission_skipped) {
        $factorDbStatus = 'already registered'
    }

    $factors = @()
    $completeValue = '—'
    if ($null -ne $r.factorization) {
        $factors = @($r.factorization.factors)
        $completeValue = [bool]$r.factorization.complete
    }

    $creditedValue = $null
    $hasCreditedValue = $false
    if ($null -ne $r.factor_report -and $null -ne $r.factor_report.response) {
        $responseObject = $r.factor_report.response
        if ($responseObject -is [System.Collections.IDictionary]) {
            foreach ($key in $responseObject.Keys) {
                if ([string]$key -ieq 'credited') {
                    $creditedValue = $responseObject[$key]
                    $hasCreditedValue = $true
                    break
                }
            }
        }
        else {
            $creditedProperty = $responseObject.PSObject.Properties['credited']
            if ($null -ne $creditedProperty) {
                $creditedValue = $creditedProperty.Value
                $hasCreditedValue = $true
            }
        }
    }
    $creditedText = if (-not $hasCreditedValue) {
        'not returned'
    }
    else {
        ConvertTo-Json -InputObject $creditedValue -Depth 10 -Compress
    }

    $summary.Add([PSCustomObject][ordered]@{
        Date = ([string]$r.finished_at)
        Digits = [int]$r.digits
        NumberPrefix = $prefix
        State = [string]$r.state
        FactorCount = $factors.Count
        Complete = $completeValue
        FactorDB = $factorDbStatus
        CreditedResponse = $creditedText
        LeaderboardCounted = $counted
        LeaderboardExcluded = $notCounted
        LeaderboardPending = $pending
        LeaderboardStatus = $contributionResult
        ECMReports = @($r.ecm_reports | Where-Object { $_.submitted -eq $true }).Count
        Seconds = if ($null -eq $r.elapsed_seconds) { $null } else { [math]::Round([double]$r.elapsed_seconds, 1) }
    })
}

Write-Host ''
Write-Host 'FactorDB sweep summary' -ForegroundColor Cyan
Write-Host "History: $HistoryPath"
Write-Host "Recorded runs: $($records.Count)"
Write-Host "Submitted factorizations: $($submitted.Count)"
Write-Host "Complete factorizations: $($complete.Count)"
Write-Host "Verified factors in submitted records: $totalFactors"
if ($recordPathList.Count -gt 0 -or $Numbers.Count -gt 0) {
    Write-Host "Candidates in this sweep: $($targetRecords.Count)"
}
else {
    Write-Host "Runs shown: $($targetRecords.Count)"
}
$acceptedEcm = 0
foreach ($r in $submitted) {
    $acceptedEcm += @($r.ecm_reports | Where-Object { $_.submitted -eq $true }).Count
}
Write-Host "Accepted ECM reports: $acceptedEcm"

if ($summary.Count -gt 0) {
    Write-Host ''
    $summary | Format-Table Date, Digits, NumberPrefix, State, FactorCount, Complete, FactorDB, CreditedResponse, LeaderboardCounted, LeaderboardExcluded, LeaderboardPending, ECMReports, Seconds -AutoSize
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
    $runCounted = ($summary | Measure-Object -Property LeaderboardCounted -Sum).Sum
    $runExcluded = ($summary | Measure-Object -Property LeaderboardExcluded -Sum).Sum
    $runPending = ($summary | Measure-Object -Property LeaderboardPending -Sum).Sum
    $runWithRows = @($summary | Where-Object { $_.LeaderboardCounted + $_.LeaderboardExcluded + $_.LeaderboardPending -gt 0 }).Count
    Write-Host ''
    Write-Host "Contribution rows fetched for lookup: $($contributionRows.Count) (API page; includes prior contributions too)"
    Write-Host "Current-run candidates with contribution rows: $runWithRows / $($targetRecords.Count)"
    Write-Host "Current-run leaderboard counted: $runCounted"
    Write-Host "Current-run leaderboard excluded: $runExcluded"
    Write-Host "Current-run leaderboard pending: $runPending"
    Write-Host 'Important: LeaderboardExcluded does not mean the contribution was not credited to your account.'
    Write-Host 'CreditedResponse is the raw report_factors credited field; Leaderboard* comes from contributions.counted.'
}
