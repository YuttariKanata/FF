[CmdletBinding()]
param(
    [ValidateRange(1, 500)]
    [int]$MaxSequenceType = 144,
    [ValidateRange(1, 500)]
    [int]$PageSize = 500,
    [ValidateRange(1, 100)]
    [int]$MaxPagesPerType = 2,
    [ValidateRange(1, 10000)]
    [int]$MinFactorDigits = 30,
    [ValidateRange(1, 10000)]
    [int]$MaxFactorDigits = 200,
    [ValidateRange(1, 200)]
    [int]$MaxShownCandidates = 40,
    [ValidateRange(0, 100000)]
    [int]$CandidateIndex = 0,
    [ValidateRange(1, 1000)]
    [int]$MaxTerms = 10,
    [ValidateRange(1, 16)]
    [int]$Threads = 8,
    [ValidateRange(60, 86400)]
    [int]$NfsRuntimeSeconds = 900,
    [ValidateRange(60, 86400)]
    [int]$MaxRuntimeSeconds = 1800,
    [ValidateRange(1, 120)]
    [int]$PollSeconds = 3,
    [ValidateRange(1, 120)]
    [int]$PollAttempts = 20,
    [switch]$ExtendUntracked,
    [switch]$NoSubmit,
    [switch]$NoCredit,
    [switch]$RetryPreviouslyAttempted,
    [switch]$NoWalk
)

$ErrorActionPreference = 'Stop'
if ($MaxFactorDigits -lt $MinFactorDigits) {
    throw 'MaxFactorDigits must be greater than or equal to MinFactorDigits.'
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

$resultsRoot = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$outputDir = Join-Path $resultsRoot 'sequence-frontier\walk-discovery'
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

$allCandidates = [System.Collections.Generic.List[object]]::new()
$typeStatistics = [System.Collections.Generic.List[object]]::new()
$unsupportedTypes = [System.Collections.Generic.List[int]]::new()
$scanRateLimited = $false
$scanError = $null
$lastScannedType = 0
$scanTimer = [Diagnostics.Stopwatch]::StartNew()

Write-Host ''
Write-Host 'FactorDB sequence walk discovery' -ForegroundColor Cyan
Write-Host "Types: 1..$MaxSequenceType; C factor digits: $MinFactorDigits..$MaxFactorDigits"
Write-Host "Page size: $PageSize; maximum pages per type: $MaxPagesPerType"
Write-Host 'Sorting: smallest blocking C first; type rarity breaks ties.'
Write-Host ''

for ($type = 1; $type -le $MaxSequenceType; $type++) {
    $lastScannedType = $type
    $after = ''
    $pagesRead = 0
    $typeCandidates = [System.Collections.Generic.List[object]]::new()
    $hasMore = $false

    while ($pagesRead -lt $MaxPagesPerType) {
        try {
            $response = Get-FactorDbSequences -Type $type -Limit $PageSize -EndKind 'open' -Sort 'composite' -Direction 'asc' -All -After $after
        }
        catch {
            $message = $_.Exception.Message
            if ($message -match '(?i)HTTP 429|rate limit') {
                $scanRateLimited = $true
                $scanError = $message
                Write-Warning "FactorDB rate limit reached at type $type. Saving completed discovery prefix; no sequence will be walked."
                break
            }
            if ($message -match '(?i)(unknown|invalid|unsupported|not found).{0,40}(sequence )?type|(sequence )?type.{0,40}(unknown|invalid|unsupported|not found)') {
                $unsupportedTypes.Add($type)
                break
            }
            throw
        }

        $sequences = @(Get-FactorDbProperty -InputObject $response -Name 'sequences')
        if ($sequences.Count -eq 0) {
            $hasMore = $false
            break
        }

        $pageCandidates = @(ConvertFrom-FactorDbWalkListing -Response $response -Type $type -MinDigits $MinFactorDigits -MaxDigits $MaxFactorDigits)
        foreach ($candidate in $pageCandidates) {
            $typeCandidates.Add($candidate)
        }

        $pagesRead++
        $next = [string](Get-FactorDbProperty -InputObject $response -Name 'next')
        $hasMore = -not [string]::IsNullOrWhiteSpace($next)
        if (-not $hasMore) {
            break
        }
        $after = $next
    }

    $typeLimited = $hasMore
    if ($typeCandidates.Count -gt 0) {
        $typeStatistics.Add([PSCustomObject][ordered]@{
            type = $type
            sequences_with_C = $typeCandidates.Count
            pages_read = $pagesRead
            count_is_lower_bound = $typeLimited
        })

        foreach ($candidate in $typeCandidates) {
            $candidate | Add-Member -NotePropertyName type_sequence_count -NotePropertyValue $typeCandidates.Count
            $candidate | Add-Member -NotePropertyName type_count_is_lower_bound -NotePropertyValue $typeLimited
            $allCandidates.Add($candidate)
        }
    }

    $progressStatus = "Type $type/$MaxSequenceType; walkable sequences=$($allCandidates.Count); pages=$pagesRead"
    Write-Progress -Id 4 -Activity 'Discovering FactorDB sequences to walk' -Status $progressStatus -PercentComplete ([math]::Floor(100 * $type / $MaxSequenceType))

    if (($type % 5) -eq 0 -or $type -eq $MaxSequenceType) {
        $latest = if ($typeCandidates.Count -gt 0) { "$($typeCandidates.Count) sequences with C" } else { 'no eligible sequence' }
        Write-Host ("  [{0,3}/{1}] walkable sequences={2}; latest type {3}; elapsed={4:n0}s" -f $type, $MaxSequenceType, $allCandidates.Count, $latest, $scanTimer.Elapsed.TotalSeconds)
    }

    if ($scanRateLimited) {
        break
    }
}

Write-Progress -Id 4 -Activity 'Discovering FactorDB sequences to walk' -Completed
$scanTimer.Stop()

if ($allCandidates.Count -eq 0) {
    throw "No open sequence with a C blocker in the $MinFactorDigits-$MaxFactorDigits digit range was found in types 1..$lastScannedType."
}

$ranked = @($allCandidates | Sort-Object @{ Expression = { [int]$_.min_c_digits } }, @{ Expression = { if ($_.type_count_is_lower_bound) { 1 } else { 0 } } }, @{ Expression = { [int]$_.type_sequence_count } }, @{ Expression = { [int]$_.sequence_type } }, @{ Expression = { [int]$_.sequence_length } })

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$csvPath = Join-Path $outputDir "walk-candidates-$stamp.csv"
$jsonPath = Join-Path $outputDir "walk-candidates-$stamp.json"

$csvRows = [System.Collections.Generic.List[object]]::new()
for ($i = 0; $i -lt $ranked.Count; $i++) {
    $candidate = $ranked[$i]
    $blockerSummary = @(
        $candidate.blockers | Sort-Object digits, number | ForEach-Object {
            $number = [string]$_.number
            $preview = if ($number.Length -gt 28) { $number.Substring(0, 16) + '...' + $number.Substring($number.Length - 8) } else { $number }
            "{0}d:{1}" -f $_.digits, $preview
        }
    ) -join '; '

    $csvRows.Add([PSCustomObject][ordered]@{
        candidate_index = $i + 1
        sequence_type = $candidate.sequence_type
        sequence_start = $candidate.sequence_start
        sequence_start_arg = $candidate.sequence_start_arg
        sequence_start_id = $candidate.sequence_start_id
        sequence_start_exponent = $candidate.sequence_start_exponent
        sequence_length = $candidate.sequence_length
        sequence_tracked = $candidate.sequence_tracked
        type_sequence_count = $candidate.type_sequence_count
        type_count_is_lower_bound = $candidate.type_count_is_lower_bound
        c_factor_count = $candidate.c_factor_count
        min_c_digits = $candidate.min_c_digits
        max_c_digits = $candidate.max_c_digits
        blocking_C = $blockerSummary
    })
}

$csvRows.ToArray() | Export-Csv -LiteralPath $csvPath -Encoding utf8
$metadata = [PSCustomObject][ordered]@{
    schema_version = 1
    source = 'FactorDB list_sequences all=true sort=composite'
    fetched_at = (Get-Date).ToUniversalTime().ToString('o')
    filters = [PSCustomObject][ordered]@{
        type_min = 1
        type_max = $MaxSequenceType
        min_C_digits = $MinFactorDigits
        max_C_digits = $MaxFactorDigits
        page_size = $PageSize
        max_pages_per_type = $MaxPagesPerType
    }
    scan = [PSCustomObject][ordered]@{
        scan_complete = -not $scanRateLimited
        rate_limited = $scanRateLimited
        scan_error = $scanError
        types_scanned_through = $lastScannedType
        unsupported_type_ids = @($unsupportedTypes.ToArray())
        types_with_walkable_sequences = $typeStatistics.Count
        walkable_sequence_count = $ranked.Count
        elapsed_seconds = [math]::Round($scanTimer.Elapsed.TotalSeconds, 2)
        type_statistics = @($typeStatistics.ToArray())
    }
    candidates = @($ranked)
}
[IO.File]::WriteAllText($jsonPath, ($metadata | ConvertTo-Json -Depth 40), [Text.UTF8Encoding]::new($false))

Write-Host ''
Write-Host ("Discovery finished in {0:n1}s." -f $scanTimer.Elapsed.TotalSeconds) -ForegroundColor Green
Write-Host ("Open sequences with eligible C factors: {0}" -f $ranked.Count)
Write-Host ("Types with candidates: {0}; unsupported type IDs: {1}" -f $typeStatistics.Count, $unsupportedTypes.Count)
Write-Host "CSV: $csvPath"
Write-Host "JSON: $jsonPath"

if ($scanRateLimited) {
    Write-Warning 'The scan is partial because of FactorDB rate limiting. Review the saved files, but rerun discovery before treating the ranking as complete.'
    return
}

$shown = [math]::Min($MaxShownCandidates, $csvRows.Count)
Write-Host ''
Write-Host ("Top {0} sequences (smallest C blockers first):" -f $shown) -ForegroundColor Cyan
$csvRows | Select-Object -First $shown | Format-Table candidate_index, sequence_type, sequence_start, sequence_length, sequence_tracked, type_sequence_count, c_factor_count, min_c_digits, max_c_digits, blocking_C -AutoSize | Out-Host

if ($NoWalk) {
    Write-Host 'NoWalk was specified; discovery only, no sequence was modified.'
    return
}

$selectedIndex = $CandidateIndex
if ($selectedIndex -eq 0) {
    $inputText = Read-Host 'Enter the candidate_index to walk (press Enter to stop)'
    if ([string]::IsNullOrWhiteSpace($inputText)) {
        Write-Host 'No sequence selected.'
        return
    }
    if (-not [int]::TryParse($inputText, [ref]$selectedIndex)) {
        throw "Invalid candidate index: $inputText"
    }
}

if ($selectedIndex -lt 1 -or $selectedIndex -gt $ranked.Count) {
    throw "CandidateIndex $selectedIndex is outside the available range 1..$($ranked.Count)."
}

$chosen = $ranked[$selectedIndex - 1]
Write-Host ''
Write-Host ("Selected: type {0}, start {1}, length {2}, shortest C {3} digits." -f $chosen.sequence_type, $chosen.sequence_start, $chosen.sequence_length, $chosen.min_c_digits) -ForegroundColor Green

$walkPath = Join-Path $PSScriptRoot 'Invoke-FactorDbSequenceWalk.ps1'
$walkArgs = @{
    Start = [string]$chosen.sequence_start_arg
    Type = [int]$chosen.sequence_type
    MaxTerms = $MaxTerms
    Threads = $Threads
    NfsRuntimeSeconds = $NfsRuntimeSeconds
    MaxRuntimeSeconds = $MaxRuntimeSeconds
    MinFactorDigits = $MinFactorDigits
    MaxFactorDigits = $MaxFactorDigits
    PollSeconds = $PollSeconds
    PollAttempts = $PollAttempts
}
if ($ExtendUntracked) { $walkArgs['ExtendUntracked'] = $true }
if ($NoSubmit) { $walkArgs['NoSubmit'] = $true }
if ($NoCredit) { $walkArgs['NoCredit'] = $true }
if ($RetryPreviouslyAttempted) { $walkArgs['RetryPreviouslyAttempted'] = $true }
& $walkPath @walkArgs
