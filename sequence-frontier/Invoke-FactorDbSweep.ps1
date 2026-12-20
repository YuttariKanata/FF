[CmdletBinding()]
param(
    [ValidateSet('RareSequences', 'Sequences', 'RandomC')]
    [string]$Source = 'RareSequences',

    [string]$InputCsv = '',

    [ValidateRange(-1, 100000)]
    [int]$SequenceCategory = 0,

    [ValidateRange(1, 100000)]
    [int]$SequenceType = 1,

    [ValidateRange(1, 500)]
    [int]$MaxSequenceType = 144,

    [ValidateRange(1, 5000)]
    [int]$SequencePerTypeCount = 500,

    [ValidateRange(1, 500)]
    [int]$SequencePageSize = 500,

    [ValidateRange(1, 50000)]
    [int]$MaxSequences = 5000,

    [ValidateRange(1, 50000)]
    [int]$SequencePoolSize = 100,

    [ValidateSet('length', 'start', 'driver', 'composite')]
    [string]$SequenceSort = 'length',

    [ValidateSet('asc', 'desc')]
    [string]$SequenceDirection = 'asc',

    [ValidateRange(0, 50000)]
    [int]$CandidateIndex = 0,

    [ValidateRange(1, 10000)]
    [int]$MinDigits = 30,

    [ValidateRange(1, 10000)]
    [int]$MaxDigits = 89,

    [ValidateRange(1, 50000)]
    [int]$CountPerDigit = 3,

    [ValidateRange(1, 10000)]
    [int]$MaxCandidates = 5,

    [ValidateRange(1, 16)]
    [int]$Threads = 8,

    [ValidateRange(60, 86400)]
    [int]$MaxRuntimeSeconds = 1800,

    [ValidateRange(60, 86400)]
    [int]$NfsRuntimeSeconds = 900,

    [ValidateRange(1, 10000)]
    [int]$XoverDigits = 89,

    [switch]$NoSubmit,
    [switch]$NoCredit,
    [switch]$RetryPreviouslyAttempted,
    [switch]$StopOnError,
    [ValidateRange(1, 1000)]
    [int]$SummaryContributionLimit = 100,
    [switch]$NoSummary
)

$ErrorActionPreference = 'Stop'

if ($MaxDigits -lt $MinDigits) {
    throw 'MaxDigits must be greater than or equal to MinDigits.'
}

if (-not $PSBoundParameters.ContainsKey('Source') -and
    -not [string]::IsNullOrWhiteSpace($InputCsv) -and
    [IO.Path]::GetFileName($InputCsv) -like 'number-candidates-*.csv') {
    $Source = 'RandomC'
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

$resultsRoot = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$autoDir = Join-Path $resultsRoot 'sequence-frontier\auto-sweep'
New-Item -ItemType Directory -Force -Path $autoDir | Out-Null
$historyPath = Join-Path $autoDir 'history.jsonl'

$seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
if ((Test-Path -LiteralPath $historyPath) -and -not $RetryPreviouslyAttempted) {
    foreach ($line in Get-Content -LiteralPath $historyPath) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $old = $line | ConvertFrom-Json
            if (-not [string]::IsNullOrWhiteSpace([string]$old.number)) {
                [void]$seen.Add([string]$old.number)
            }
        }
        catch {
            Write-Warning 'Ignoring one malformed line in auto-sweep history.'
        }
    }
}

if ([string]::IsNullOrWhiteSpace($InputCsv)) {
    if ($Source -eq 'RandomC') {
        $downloadScript = Join-Path $PSScriptRoot 'Get-NumberCandidates.ps1'
        & $downloadScript -Tables C -MinDigits $MinDigits -MaxDigits $MaxDigits -CountPerDigit $CountPerDigit

        $candidateFile = Get-ChildItem -LiteralPath (Join-Path $repoRoot 'results\sequence-frontier') -Filter 'number-candidates-*.csv' -File |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
        if ($null -eq $candidateFile) {
            throw 'Candidate download completed without producing a CSV file.'
        }

        $metadataPath = Join-Path $candidateFile.DirectoryName ($candidateFile.BaseName + '.json')
        if (Test-Path -LiteralPath $metadataPath -PathType Leaf) {
            $downloadMetadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
            $rateLimitHit = @($downloadMetadata.requests | Where-Object { $_.error -eq 'HTTP 429 rate limit' }).Count -gt 0
            if ($rateLimitHit) {
                throw "FactorDB returned HTTP 429 during candidate download. No factoring or reporting was started. Successful downloads were saved to '$($candidateFile.FullName)'; wait before processing this CSV manually."
            }
        }

        $InputCsv = $candidateFile.FullName
    }
    elseif ($Source -eq 'RareSequences') {
        if ($PSBoundParameters.ContainsKey('CountPerDigit')) {
            Write-Warning 'CountPerDigit is used only by -Source RandomC; RareSequences uses SequencePerTypeCount.'
        }

        $rawSequenceCandidates = [System.Collections.Generic.List[object]]::new()
        $typeSummaries = [System.Collections.Generic.List[object]]::new()
        $unsupportedTypes = [System.Collections.Generic.List[int]]::new()
        $nonDecimalCount = 0
        $scanRateLimited = $false
        $scanError = $null
        $lastScannedType = 0
        $scanTimer = [Diagnostics.Stopwatch]::StartNew()

        Write-Host 'Scanning FactorDB sequence types...' -ForegroundColor Cyan
        Write-Host "Type IDs=1..$MaxSequenceType; blocker digits=$MinDigits..$MaxDigits; per-type cap=$SequencePerTypeCount"
        Write-Host 'Priority: exact rarer types first, then shorter blockers.'

        for ($type = 1; $type -le $MaxSequenceType; $type++) {
            $lastScannedType = $type
            try {
                $sequenceEndResponse = Get-FactorDbSequenceEnds -Type $type -MinDigits $MinDigits -MaxDigits $MaxDigits -Count $SequencePerTypeCount
            }
            catch {
                $message = $_.Exception.Message
                if ($message -match '(?i)HTTP 429|rate limit') {
                    $scanRateLimited = $true
                    $scanError = $message
                    Write-Warning "FactorDB rate limit reached while scanning type $type. The completed prefix will be saved; no factoring will start."
                    break
                }
                if ($message -match '(?i)(unknown|invalid|unsupported|not found).{0,40}(sequence )?type|(sequence )?type.{0,40}(unknown|invalid|unsupported|not found)') {
                    $unsupportedTypes.Add($type)
                    continue
                }
                throw
            }

            $numbers = @(Get-FactorDbProperty -InputObject $sequenceEndResponse -Name 'numbers')
            $reportedCount = Get-FactorDbProperty -InputObject $sequenceEndResponse -Name 'count'
            if ($null -eq $reportedCount) {
                $reportedCount = $numbers.Count
            }
            $limited = [bool](Get-FactorDbProperty -InputObject $sequenceEndResponse -Name 'limited') -or
                ($numbers.Count -ge $SequencePerTypeCount)
            $decimalCount = @($numbers | Where-Object { ([string]$_) -match '\A[0-9]+\z' }).Count
            $nonDecimalCount += $numbers.Count - $decimalCount

            $typeRows = @(ConvertFrom-FactorDbSequenceEnds -Response $sequenceEndResponse -Type $type -MinDigits $MinDigits -MaxDigits $MaxDigits -Count $SequencePerTypeCount)

            if ($numbers.Count -gt 0) {
                $typeSummaries.Add([PSCustomObject][ordered]@{
                    type = $type
                    returned_count = [int]$reportedCount
                    decimal_candidates = $typeRows.Count
                    count_is_lower_bound = $limited
                })
            }

            foreach ($candidate in $typeRows) {
                $rawSequenceCandidates.Add($candidate)
            }

            $typeLabel = if ($numbers.Count -eq 0) { 'no blockers' } elseif ($limited) { "$reportedCount+ candidates (cap reached)" } else { "$reportedCount candidates" }
            $shortestLabel = if ($typeRows.Count -gt 0) { "shortest $($typeRows[0].digits)d" } else { 'no decimal candidate' }
            Write-Progress -Id 2 -Activity 'FactorDB rare-sequence discovery' -Status ("Type {0}/{1}: {2}; {3}; total rows {4}" -f $type, $MaxSequenceType, $typeLabel, $shortestLabel, $rawSequenceCandidates.Count) -PercentComplete ([math]::Floor(100 * $type / $MaxSequenceType))
            if (($type % 5) -eq 0 -or $type -eq $MaxSequenceType) {
                Write-Host ("  [{0,3}/{1}] types with blockers={2}; rows={3}; elapsed={4:n0}s; latest type {5}: {6}, {7}" -f $type, $MaxSequenceType, $typeSummaries.Count, $rawSequenceCandidates.Count, $scanTimer.Elapsed.TotalSeconds, $type, $typeLabel, $shortestLabel)
            }
        }

        Write-Progress -Id 2 -Activity 'FactorDB rare-sequence discovery' -Completed
        $scanTimer.Stop()

        if ($rawSequenceCandidates.Count -eq 0) {
            throw "No decimal C blockers in the $MinDigits-$MaxDigits digit range were found in type IDs 1..$MaxSequenceType."
        }

        # Merge duplicate integers across types, retaining every type as provenance.
        $candidateByNumber = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($candidate in $rawSequenceCandidates) {
            $number = [string]$candidate.number
            if (-not $candidateByNumber.ContainsKey($number)) {
                $candidateByNumber.Add($number, [PSCustomObject][ordered]@{
                    table = 'C'
                    digits = [int]$candidate.digits
                    number = $number
                    sequence_type = [int]$candidate.sequence_type
                    sequence_types = [System.Collections.Generic.List[string]]::new()
                    sequence_type_count = [int]$candidate.sequence_type_count
                    sequence_type_limited = [bool]$candidate.sequence_type_limited
                    sequence_category = ''
                    sequence_position = ''
                    sequence_start = ''
                    sequence_start_id = ''
                    sequence_length = ''
                    sequence_end = 'open'
                    factor_exponent = 1
                    factor_id = ''
                })
            }

            $entry = $candidateByNumber[$number]
            $typeText = [string]$candidate.sequence_type
            if (-not $entry.sequence_types.Contains($typeText)) {
                $entry.sequence_types.Add($typeText)
            }
            $betterType = (-not [bool]$candidate.sequence_type_limited -and [bool]$entry.sequence_type_limited) -or
                ([bool]$candidate.sequence_type_limited -eq [bool]$entry.sequence_type_limited -and [int]$candidate.sequence_type_count -lt [int]$entry.sequence_type_count)
            if ($betterType) {
                $entry.sequence_type = [int]$candidate.sequence_type
                $entry.sequence_type_count = [int]$candidate.sequence_type_count
                $entry.sequence_type_limited = [bool]$candidate.sequence_type_limited
            }
        }

        $rankedCandidates = @($candidateByNumber.Values | Sort-Object @{ Expression = { if ($_.sequence_type_limited) { 1 } else { 0 } } }, @{ Expression = { [int]$_.sequence_type_count } }, @{ Expression = { [int]$_.digits } }, @{ Expression = { [int]$_.sequence_type } })
        $topPreview = @(
            $rankedCandidates | Select-Object -First 15 | ForEach-Object {
                [PSCustomObject]@{
                    Type = $_.sequence_type
                    OpenCount = if ($_.sequence_type_limited) { "$($_.sequence_type_count)+" } else { [string]$_.sequence_type_count }
                    Digits = $_.digits
                    NumberPreview = if ($_.number.Length -gt 32) { $_.number.Substring(0, 20) + '...' + $_.number.Substring($_.number.Length - 8) } else { $_.number }
                    Sources = $_.sequence_types.Count
                }
            }
        )
        Write-Host ''
        Write-Host 'Top rare-sequence candidates (before history filtering):' -ForegroundColor Cyan
        $topPreview | Format-Table -AutoSize | Out-Host
        $sequenceCandidates = [System.Collections.Generic.List[object]]::new()
        foreach ($candidate in $rankedCandidates) {
            if ($CandidateIndex -eq 0 -and $seen.Contains([string]$candidate.number)) {
                continue
            }
            $candidate.sequence_types = @($candidate.sequence_types.ToArray() | Sort-Object { [int]$_ }) -join ','
            $sequenceCandidates.Add($candidate)
            if ($sequenceCandidates.Count -ge $SequencePoolSize) {
                break
            }
        }

        if ($sequenceCandidates.Count -eq 0) {
            throw "All discovered RareSequences candidates in the $MinDigits-$MaxDigits digit range have already been attempted. Use -RetryPreviouslyAttempted to include them again."
        }

        $sequenceDir = Join-Path $resultsRoot 'sequence-frontier'
        New-Item -ItemType Directory -Force -Path $sequenceDir | Out-Null
        $sequenceStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $candidateFile = Join-Path $sequenceDir "rare-sequence-candidates-$sequenceStamp.csv"
        $metadataPath = Join-Path $sequenceDir "rare-sequence-candidates-$sequenceStamp.json"
        $sequenceCandidates.ToArray() | Export-Csv -LiteralPath $candidateFile -Encoding utf8

        $sequenceMetadata = [PSCustomObject][ordered]@{
            schema_version = 1
            source = 'FactorDB download_seq_ends'
            fetched_at = (Get-Date).ToUniversalTime().ToString('o')
            filters = [PSCustomObject][ordered]@{
                type_min = 1
                type_max = $MaxSequenceType
                min_blocker_digits = $MinDigits
                max_blocker_digits = $MaxDigits
                per_type_count_cap = $SequencePerTypeCount
                sequence_pool_size = $SequencePoolSize
                priority = 'uncapped rarest type first, then shorter blocker'
            }
            scan = [PSCustomObject][ordered]@{
                types_with_blockers = $typeSummaries.Count
                unsupported_type_ids = @($unsupportedTypes.ToArray())
                types_scanned_through = $lastScannedType
                scan_complete = -not $scanRateLimited
                rate_limited = $scanRateLimited
                scan_error = $scanError
                raw_decimal_candidate_rows = $rawSequenceCandidates.Count
                unique_candidates_before_history = $candidateByNumber.Count
                non_decimal_expressions_skipped = $nonDecimalCount
                selected_candidate_count = $sequenceCandidates.Count
                type_summaries = @($typeSummaries.ToArray() | Sort-Object returned_count, type)
            }
            candidate_count = $sequenceCandidates.Count
            candidates = @($sequenceCandidates.ToArray())
        }
        [IO.File]::WriteAllText($metadataPath, ($sequenceMetadata | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))

        Write-Host ("Found {0} unique decimal blockers; selected {1} after history exclusion." -f $candidateByNumber.Count, $sequenceCandidates.Count)
        Write-Host "Skipped compact expressions: $nonDecimalCount; unsupported type IDs: $($unsupportedTypes.Count)"
        Write-Host "Rare-sequence candidates saved: $candidateFile"
        Write-Host "Sequence metadata saved: $metadataPath"
        if ($scanRateLimited) {
            Write-Warning "Partial scan saved to '$candidateFile'. No factorization or reporting was started. Process the saved CSV explicitly after the rate limit clears."
            return
        }
        $InputCsv = $candidateFile
    }
    else {
        if ($PSBoundParameters.ContainsKey('CountPerDigit')) {
            Write-Warning 'CountPerDigit is used only by -Source RandomC; sequence mode uses SequencePoolSize.'
        }

        $sequenceCandidates = [System.Collections.Generic.List[object]]::new()
        $sequenceSeen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $sequenceOffset = 0
        $sequencesScanned = 0

        Write-Host 'Reading FactorDB open sequences...' -ForegroundColor Cyan
        Write-Host "Type=$SequenceType; category=$SequenceCategory; end=open; sort=$SequenceSort $SequenceDirection"
        Write-Host "Target blocker digits=$MinDigits..$MaxDigits; pool cap=$SequencePoolSize; scan cap=$MaxSequences"

        while ($sequencesScanned -lt $MaxSequences -and $sequenceCandidates.Count -lt $SequencePoolSize) {
            $pageLimit = [math]::Min($SequencePageSize, $MaxSequences - $sequencesScanned)
            $sequenceResponse = Get-FactorDbSequences -Type $SequenceType -Category $SequenceCategory -Offset $sequenceOffset -Limit $pageLimit -EndKind 'open' -Sort $SequenceSort -Direction $SequenceDirection
            $pageSequences = @(Get-FactorDbProperty -InputObject $sequenceResponse -Name 'sequences')
            if ($pageSequences.Count -eq 0) {
                break
            }

            $pageCandidates = @(ConvertFrom-FactorDbSequenceListing -Response $sequenceResponse -Type $SequenceType -Category $SequenceCategory -Offset $sequenceOffset -MinDigits $MinDigits -MaxDigits $MaxDigits -Statuses @('C', 'U'))
            foreach ($candidate in $pageCandidates) {
                if ($sequenceCandidates.Count -ge $SequencePoolSize) {
                    break
                }
                if ($CandidateIndex -eq 0 -and $seen.Contains([string]$candidate.number)) {
                    continue
                }
                if ($sequenceSeen.Add([string]$candidate.number)) {
                    $sequenceCandidates.Add($candidate)
                }
            }

            $sequencesScanned += $pageSequences.Count
            $sequenceOffset += $pageSequences.Count
            Write-Host ("Scanned {0} sequences; found {1} unique open composites." -f $sequencesScanned, $sequenceCandidates.Count)

            if ($pageSequences.Count -lt $pageLimit) {
                break
            }
        }

        if ($sequenceCandidates.Count -eq 0) {
            throw "No C/U blockers in the $MinDigits-$MaxDigits digit range were found among the first $sequencesScanned open sequences. Increase MaxSequences, change SequenceCategory, or adjust the digit range."
        }

        $sequenceDir = Join-Path $resultsRoot 'sequence-frontier'
        New-Item -ItemType Directory -Force -Path $sequenceDir | Out-Null
        $sequenceStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $candidateFile = Join-Path $sequenceDir "sequence-candidates-$sequenceStamp.csv"
        $metadataPath = Join-Path $sequenceDir "sequence-candidates-$sequenceStamp.json"
        $sequenceCandidates.ToArray() | Export-Csv -LiteralPath $candidateFile -NoTypeInformation -Encoding utf8

        $sequenceMetadata = [PSCustomObject][ordered]@{
            schema_version = 1
            source = 'FactorDB list_sequences'
            fetched_at = (Get-Date).ToUniversalTime().ToString('o')
            filters = [PSCustomObject][ordered]@{
                type = $SequenceType
                category = $SequenceCategory
                end_kind = 'open'
                sort = $SequenceSort
                direction = $SequenceDirection
                min_blocker_digits = $MinDigits
                max_blocker_digits = $MaxDigits
                max_sequences_scanned = $MaxSequences
                sequences_scanned = $sequencesScanned
                sequence_pool_size = $SequencePoolSize
            }
            candidate_count = $sequenceCandidates.Count
            candidates = @($sequenceCandidates.ToArray())
        }
        [IO.File]::WriteAllText($metadataPath, ($sequenceMetadata | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))

        Write-Host "Sequence candidates saved: $candidateFile"
        Write-Host "Sequence metadata saved: $metadataPath"
        $InputCsv = $candidateFile
    }
}
else {
    $InputCsv = (Resolve-Path -LiteralPath $InputCsv).Path
}

$rows = @(Import-Csv -LiteralPath $InputCsv)
if ($rows.Count -eq 0) {
    throw "Candidate CSV is empty: $InputCsv"
}

$pool = [System.Collections.Generic.List[object]]::new()
if ($CandidateIndex -gt 0) {
    if ($CandidateIndex -gt $rows.Count) {
        throw "CandidateIndex $CandidateIndex exceeds the $($rows.Count) rows in $InputCsv."
    }

    $indices = @($CandidateIndex - 1)
}
else {
    $indices = @(0..($rows.Count - 1))
}

foreach ($i in $indices) {
    $row = $rows[$i]
    $number = [string]$row.number
    $table = [string]$row.table
    $digits = 0
    if (-not [int]::TryParse([string]$row.digits, [ref]$digits)) { continue }
    $allowedTables = if ($Source -eq 'Sequences') { @('C', 'U') } else { @('C') }
    if ($allowedTables -notcontains $table -or $digits -lt $MinDigits -or $digits -gt $MaxDigits) { continue }
    if ($number -notmatch '^[0-9]+$' -or $number.Length -ne $digits) { continue }
    if ($CandidateIndex -eq 0 -and $seen.Contains($number)) { continue }

    $pool.Add([PSCustomObject]@{
        candidate_index = $i + 1
        table = $table
        digits = $digits
        number = $number
        sequence_type = [string]$row.sequence_type
        sequence_types = [string]$row.sequence_types
        sequence_type_count = [string]$row.sequence_type_count
        sequence_type_limited = [string]$row.sequence_type_limited
        sequence_category = [string]$row.sequence_category
        sequence_position = [string]$row.sequence_position
        sequence_start = [string]$row.sequence_start
        sequence_start_id = [string]$row.sequence_start_id
        sequence_length = [string]$row.sequence_length
        sequence_end = [string]$row.sequence_end
        factor_exponent = [string]$row.factor_exponent
        factor_id = [string]$row.factor_id
    })
}

if ($pool.Count -eq 0) {
    if ($CandidateIndex -gt 0) {
        throw "CandidateIndex $CandidateIndex is not a valid $Source candidate within the requested digit range."
    }
    Write-Host "No unattempted $Source candidates remain in this CSV."
    return
}

if ($CandidateIndex -gt 0) {
    $selected = @($pool[0])
    Write-Host "Explicit candidate selection: CSV row $CandidateIndex (history exclusion bypassed)."
}
elseif ($Source -in @('Sequences', 'RareSequences')) {
    $take = [math]::Min($MaxCandidates, $pool.Count)
    $selected = @($pool.ToArray() | Select-Object -First $take)
    if ($Source -eq 'RareSequences') {
        Write-Host "Rare-sequence priority preserved: rarest exact type first, then shortest blocker; selected $take."
    }
    else {
        Write-Host "Sequence order preserved: first $take eligible blockers from the sorted sequence list."
    }
}
else {
    $take = [math]::Min($MaxCandidates, $pool.Count)
    $selected = @($pool.ToArray() | Get-Random -Count $take)
}
$credit = -not $NoCredit

Write-Host "FactorDB automatic sweep"
Write-Host "Candidate source: $Source"
Write-Host "Source file: $InputCsv"
Write-Host "Candidates selected: $($selected.Count)"
if ($Source -in @('RareSequences', 'Sequences')) {
    $selectionPreview = @(
        $selected | ForEach-Object {
            [PSCustomObject]@{
                Row = $_.candidate_index
                Digits = $_.digits
                Type = $_.sequence_type
                TypeOpenCount = if ([string]$_.sequence_type_limited -eq 'True') { "$($_.sequence_type_count)+" } else { $_.sequence_type_count }
                SourceTypes = $_.sequence_types
                NumberPreview = if ($_.number.Length -gt 32) { $_.number.Substring(0, 20) + '...' + $_.number.Substring($_.number.Length - 8) } else { $_.number }
            }
        }
    )
    Write-Host 'Selected candidate details:' -ForegroundColor Cyan
    $selectionPreview | Format-Table -AutoSize | Out-Host
}
Write-Host "YAFU: $Threads threads; NFS cap=$NfsRuntimeSeconds s; total cap=$MaxRuntimeSeconds s"
Write-Host "FactorDB submission: $(if ($NoSubmit) { 'disabled (dry run)' } else { 'enabled' })"
Write-Host "Factor credit requested: $credit"
Write-Host "History: $historyPath"

function Get-YafuFactorization {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Number
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }

    $target = [System.Numerics.BigInteger]::Parse($Number, [Globalization.CultureInfo]::InvariantCulture)
    foreach ($line in Get-Content -LiteralPath $Path) {
        $parts = @($line.Trim() -split '/')
        if ($parts.Count -lt 2 -or $parts[0] -ne $Number) { continue }

        $factors = [System.Collections.Generic.List[string]]::new()
        $remaining = $target
        $firstFactor = $true
        foreach ($factorText in $parts[1..($parts.Count - 1)]) {
            if ($factorText -notmatch '^[0-9]+$') {
                throw "YAFU factor output contains a non-decimal factor: '$factorText'."
            }
            $factor = [System.Numerics.BigInteger]::Parse($factorText, [Globalization.CultureInfo]::InvariantCulture)
            if ($factor -le [System.Numerics.BigInteger]::One -or $factor -gt $remaining -or ($firstFactor -and $factor -eq $remaining)) {
                throw "YAFU factor output contains an invalid nontrivial factor: '$factorText'."
            }
            $remainder = [System.Numerics.BigInteger]::Zero
            $quotient = [System.Numerics.BigInteger]::DivRem($remaining, $factor, [ref]$remainder)
            if (-not $remainder.IsZero) {
                throw "YAFU factor $factorText does not divide the remaining cofactor."
            }
            $factors.Add($factorText)
            $remaining = $quotient
            $firstFactor = $false
        }

        if ($factors.Count -gt 0) {
            return [PSCustomObject][ordered]@{
                factors = @($factors.ToArray())
                remaining_cofactor = $remaining.ToString([Globalization.CultureInfo]::InvariantCulture)
                complete = $remaining.IsOne
            }
        }
    }

    return $null
}

function Get-YafuEcmFinds {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }

    $log = Get-Content -LiteralPath $Path -Raw
    $pattern = '(?im)^\s*prp\d+\s*=\s*(?<factor>[0-9]+)\s+\(curve\s+(?<curve>\d+)\s+stg(?<stage>\d+)\s+B1=(?<b1>\d+)\s+sigma=(?<sigma>\d+)\s+thread=\d+\)'
    $matches = [regex]::Matches($log, $pattern)
    $finds = [System.Collections.Generic.List[object]]::new()
    foreach ($match in $matches) {
        $finds.Add([PSCustomObject][ordered]@{
            factor = $match.Groups['factor'].Value
            curve = [int]$match.Groups['curve'].Value
            stage = [int]$match.Groups['stage'].Value
            b1 = [long]$match.Groups['b1'].Value
            sigma = $match.Groups['sigma'].Value
            param = 1
            parameterization = 'GMP-ECM 7 default'
        })
    }
    return @($finds.ToArray())
}

$runnerPath = Join-Path $PSScriptRoot 'Invoke-CandidateFactor.ps1'
$currentRunRecords = [System.Collections.Generic.List[string]]::new()
$completed = 0

foreach ($item in $selected) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $number = [string]$item.number
    $candidateIndex = [int]$item.candidate_index
    $digits = [int]$item.digits

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $recordPath = Join-Path $autoDir "candidate-$stamp-$($number.Substring(0, [math]::Min(12, $number.Length))).json"
    $currentRunRecords.Add($recordPath)
    $record = [ordered]@{
        schema_version = 1
        started_at = (Get-Date).ToString('o')
        input_csv = $InputCsv
        candidate_index = $candidateIndex
        digits = $digits
        number = $number
        source = $Source
        sequence_context = if ($Source -in @('Sequences', 'RareSequences')) {
            [PSCustomObject][ordered]@{
                type = $item.sequence_type
                types = $item.sequence_types
                type_open_composite_count = $item.sequence_type_count
                type_count_is_lower_bound = $item.sequence_type_limited
                category = $item.sequence_category
                position = $item.sequence_position
                start = $item.sequence_start
                start_id = $item.sequence_start_id
                length = $item.sequence_length
                end = $item.sequence_end
                factor_exponent = $item.factor_exponent
                factor_id = $item.factor_id
                sort = if ($Source -eq 'RareSequences') { 'rarest type then digits' } else { $SequenceSort }
                direction = if ($Source -eq 'RareSequences') { 'asc' } else { $SequenceDirection }
            }
        } else { $null }
        state = 'running'
        factorization = $null
        factor_report = $null
        ecm_reports = @()
        error = $null
        elapsed_seconds = $null
        record_path = $recordPath
    }

    try {
        Write-Host ''
        Write-Host "[$($completed + 1)/$($selected.Count)] $digits digits, CSV row $candidateIndex"

        $numberTag = $number.Substring(0, [math]::Min(12, $number.Length))
        $targetTag = 'candidate-{0:D4}-{1}d-{2}' -f $candidateIndex, $digits, $numberTag
        $workDir = Join-Path (Join-Path $resultsRoot 'sequence-frontier\factorization') (Join-Path $targetTag 'GNFS')
        $yafuResultFile = $null
        if (Test-Path -LiteralPath $workDir -PathType Container) {
            $yafuResultFile = Get-ChildItem -LiteralPath $workDir -Filter 'yafu-result-*.json' -File |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
        }

        $current = Get-FactorNumberDetails -Number $number -Detail 0
        $currentStatus = [string](Get-FactorDbProperty -InputObject $current -Name 'status')
        $acceptableStartStatuses = if ($Source -eq 'RareSequences') { @('C') } elseif ($item.table -eq 'U') { @('C', 'CF', 'U') } else { @('C', 'CF') }
        if ($acceptableStartStatuses -notcontains $currentStatus -and $null -eq $yafuResultFile) {
            $record.state = 'skipped-current-status'
            $record.current_status = $currentStatus
            Write-Host "Skipped: FactorDB status is '$currentStatus'; expected $($acceptableStartStatuses -join ' or ')."
            continue
        }
        if ($currentStatus -notin @('C', 'CF', 'U', 'FF')) {
            $record.state = 'skipped-current-status'
            $record.current_status = $currentStatus
            Write-Host "Skipped: FactorDB status is '$currentStatus'."
            continue
        }

        if ($null -eq $yafuResultFile) {
            & $runnerPath -InputCsv $InputCsv -CandidateIndex $candidateIndex -Mode GNFS -Threads $Threads -XoverDigits $XoverDigits -NfsRuntimeSeconds $NfsRuntimeSeconds -MaxRuntimeSeconds $MaxRuntimeSeconds
            $yafuResultFile = Get-ChildItem -LiteralPath $workDir -Filter 'yafu-result-*.json' -File |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
        }
        else {
            Write-Host "Reusing existing YAFU result: $($yafuResultFile.FullName)"
        }

        if ($null -eq $yafuResultFile) {
            throw "YAFU did not produce a result JSON in $workDir."
        }

        $yafuResult = Get-Content -LiteralPath $yafuResultFile.FullName -Raw | ConvertFrom-Json
        $factorization = Get-YafuFactorization -Path ([string]$yafuResult.factor_output) -Number $number
        if ($null -eq $factorization) {
            $record.state = if ($yafuResult.completed_normally) { 'no-factor-found' } else { 'runtime-limit-no-factor-output' }
            $record.yafu_result = $yafuResultFile.FullName
            Write-Host 'No verified factorization was written by YAFU.' -ForegroundColor Yellow
            continue
        }

        $record.factorization = $factorization
        $record.yafu_result = $yafuResultFile.FullName
        Write-Host 'Locally verified factorization:' -ForegroundColor Cyan
        for ($factorIndex = 0; $factorIndex -lt $factorization.factors.Count; $factorIndex++) {
            $factorText = [string]$factorization.factors[$factorIndex]
            Write-Host ("  factor {0}: {1} digits; {2}" -f ($factorIndex + 1), $factorText.Length, $factorText)
        }
        Write-Host ("  remaining cofactor: {0}" -f $factorization.remaining_cofactor)
        Write-Host ("  complete: {0}" -f $factorization.complete)

        if ($NoSubmit) {
            $record.state = 'dry-run-factorization-verified'
            Write-Host "Verified factors: $($factorization.factors -join ' × ')"
            Write-Host "Remaining cofactor: $($factorization.remaining_cofactor)"
            continue
        }

        $latest = Get-FactorNumberDetails -Number $number -Detail 0
        $latestStatus = [string](Get-FactorDbProperty -InputObject $latest -Name 'status')
        if ($latestStatus -in @('C', 'CF', 'U')) {
            $factorReport = Submit-FactorDbFactors -Number $number -Factors ([string[]]$factorization.factors) -Credit:$credit
            $record.factor_report = $factorReport
            $creditedValue = Get-FactorDbProperty -InputObject $factorReport.response -Name 'credited'
            Write-Host "FactorDB number status: $($factorReport.response.status)" -ForegroundColor Green
            Write-Host "FactorDB credited field: $(if ($null -eq $creditedValue) { '<not returned>' } else { $creditedValue })"
            if ($null -ne $creditedValue -and [string]$creditedValue -eq '0') {
                Write-Host 'No contribution credit was awarded for this report (the factorization itself was still accepted).' -ForegroundColor Yellow
            }
        }
        else {
            $record.factor_submission_skipped = "Current FactorDB status is $latestStatus; avoiding a duplicate factor report."
            Write-Host "FactorDB status is $latestStatus; skipping duplicate factor submission."
        }

        $ecmFinds = @(Get-YafuEcmFinds -Path ([string]$yafuResult.yafu_log))
        $submittedEcm = [System.Collections.Generic.List[object]]::new()
        foreach ($find in $ecmFinds) {
            if ($factorization.factors -notcontains $find.factor) { continue }
            if ($find.stage -ne 1) {
                Write-Warning "Skipping ECM stage $($find.stage) metadata for $($find.factor): YAFU did not provide a concrete B2 bound."
                continue
            }

            try {
                $ecmReport = Submit-FactorDbEcmFind -Factor $find.factor -Param $find.param -Sigma $find.sigma -B1 $find.b1
                $entry = [PSCustomObject][ordered]@{
                    find = $find
                    report = $ecmReport
                    submitted = [bool]$ecmReport.response.ok
                }
                $submittedEcm.Add($entry)
                if ($entry.submitted) {
                    Write-Host "ECM find recorded: $($find.factor) (B1=$($find.b1), sigma=$($find.sigma))" -ForegroundColor Green
                }
                else {
                    Write-Warning "FactorDB did not accept ECM metadata for $($find.factor): $($ecmReport.response.error)"
                }
            }
            catch {
                $submittedEcm.Add([PSCustomObject][ordered]@{
                    find = $find
                    submitted = $false
                    error = $_.Exception.Message
                })
                Write-Warning "ECM metadata was not recorded for $($find.factor): $_"
            }
        }

        $record.ecm_reports = @($submittedEcm.ToArray())
        $record.state = 'submitted'
    }
    catch {
        $record.state = 'error'
        $record.error = $_.Exception.ToString()
        Write-Warning "Candidate failed: $_"
        if ($StopOnError) {
            throw
        }
    }
    finally {
        $timer.Stop()
        $record.elapsed_seconds = [math]::Round($timer.Elapsed.TotalSeconds, 3)
        $record.finished_at = (Get-Date).ToString('o')
        $record | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $recordPath -Encoding utf8
        ($record | ConvertTo-Json -Depth 30 -Compress) | Add-Content -LiteralPath $historyPath -Encoding utf8
        [void]$seen.Add($number)
        $completed++
        Write-Host "Run record: $recordPath"
    }
}

Write-Host ''
Write-Host "Sweep finished. Attempted $completed candidate(s)."
Write-Host "History: $historyPath"

if (-not $NoSummary) {
    Write-Host ''
    Write-Host 'Current sweep credit results' -ForegroundColor Cyan
    $summaryScript = Join-Path $PSScriptRoot 'Get-FactorDbSweepSummary.ps1'
    $summaryArgs = @{
        HistoryPath = $historyPath
        RecordPaths = ($currentRunRecords.ToArray() -join ';')
        ContributionLimit = $SummaryContributionLimit
    }
    if ($NoSubmit -or $NoCredit) {
        $summaryArgs['NoContributions'] = $true
    }
    & $summaryScript @summaryArgs
}
