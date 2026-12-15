
[CmdletBinding()]
param(
    [string]$QueuePath = ''
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$dataDir = Join-Path $root 'data'

# ------------------------------------------------------------
# Load queue
# ------------------------------------------------------------

if ([string]::IsNullOrWhiteSpace($QueuePath)) {
    $file = Get-ChildItem $dataDir -Filter 'cofactor-queue-B-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $file) {
        throw 'No cofactor queue found.'
    }

    $QueuePath = $file.FullName
}

$QueuePath = (Resolve-Path $QueuePath).Path
$queue = Get-Content $QueuePath -Raw | ConvertFrom-Json -Depth 100
$candidates = @($queue.candidates)

if ($candidates.Count -eq 0) {
    throw 'The queue contains no candidates.'
}

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------

function Get-Field {
    param(
        [object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $p = $Object.PSObject.Properties[$Name]

    if ($null -ne $p) {
        return $p.Value
    }

    return $null
}

$script:LastCall = $null
$script:RpcId = 0

function Invoke-FdbRpc {
    param(
        [string]$Method,
        [hashtable]$Params
    )

    if ($null -ne $script:LastCall) {
        $elapsed = ((Get-Date) - $script:LastCall).TotalMilliseconds
        $wait = [math]::Ceiling(650 - $elapsed)

        if ($wait -gt 0) {
            Start-Sleep -Milliseconds ([int]$wait)
        }
    }

    $script:RpcId++

    $request = @{
        jsonrpc = '2.0'
        id = $script:RpcId
        method = $Method
        params = $Params
    }

    $body = $request | ConvertTo-Json -Depth 50 -Compress

    $response = Invoke-RestMethod `
        -Uri 'https://factordb.com/rpc' `
        -Method Post `
        -UserAgent 'FF-BellFactor/0.2' `
        -ContentType 'application/json' `
        -Body $body `
        -TimeoutSec 60

    $script:LastCall = Get-Date

    if ($null -ne $response.error) {
        throw "FactorDB: $($response.error.message)"
    }

    if ($null -eq $response.result) {
        throw "Empty result from FactorDB."
    }

    return $response.result
}

# ------------------------------------------------------------
# Inspect candidates
# ------------------------------------------------------------

$reports = [System.Collections.Generic.List[object]]::new()

Write-Host "Queue: $QueuePath"
Write-Host "Candidates: $($candidates.Count)"

foreach ($candidate in $candidates) {
    $bell = [string]$candidate.bell_expression
    $fid = [string]$candidate.cofactor_fid
    $number = [string]$candidate.cofactor_decimal

    Write-Host "`nInspecting $bell ..." -ForegroundColor Cyan

    if ($number -notmatch '^\d+$') {
        throw "Invalid cofactor decimal for $bell."
    }

    $target = @{ expr = $number }

    if (-not [string]::IsNullOrWhiteSpace($fid)) {
        $numericFid = [long]0

        $parsed = [long]::TryParse(
            $fid,
            [Globalization.NumberStyles]::None,
            [Globalization.CultureInfo]::InvariantCulture,
            [ref]$numericFid
        )

        if ($parsed) {
            $target = @{ id = $numericFid }
        }
    }

    Write-Host (
        '  API target: ' +
        ($target | ConvertTo-Json -Compress)
    )

    # Request current status, projects and SNFS data.
    $record = Invoke-FdbRpc -Method 'get_number' -Params @{
        target  = $target
        decimal = $true
        detail  = 2
        snfs    = $true
    }

    $status = [string]$record.status
    $digits = [int]$record.digits
    $expectedDigits = $number.Length

    if ($digits -ne $expectedDigits) {
        throw "$bell digit count changed: expected $expectedDigits, got $digits."
    }

    $currentDecimal = [string]$record.decimal

    if (
        -not [string]::IsNullOrWhiteSpace($currentDecimal) -and
        $currentDecimal -ne $number
    ) {
        throw "Number mismatch for $bell."
    }

    # SNFS information
    $snfs = Get-Field $record 'snfs'
    $polys = @()

    if ($null -ne $snfs) {
        $polys = @(Get-Field $snfs 'polys')
    }

    $polySummaries = @(
        foreach ($poly in $polys) {
            if ($null -eq $poly) {
                continue
            }

            $coefficients = @(Get-Field $poly 'c')

            [PSCustomObject]@{
                degree     = $coefficients.Count - 1
                coefficients = $coefficients
                y1         = Get-Field $poly 'y1'
                y0         = Get-Field $poly 'y0'
                difficulty = Get-Field $poly 'difficulty'
                scaled     = Get-Field $poly 'scaled'
                skew       = Get-Field $poly 'skew'
                side       = Get-Field $poly 'side'
                murphy_e   = Get-Field $poly 'e'
                params     = Get-Field $poly 'params'
            }
        }
    )

    # Project information and reservations
    $projects = @(Get-Field $record 'projects')

    $projectSummaries = @(
        foreach ($project in $projects) {
            if ($null -eq $project) {
                continue
            }

            [PSCustomObject]@{
                name = Get-Field $project 'name'
                url = Get-Field $project 'url'
                reservations = Get-Field $project 'reservations'
            }
        }
    )

    $hasReservations = @(
        $projectSummaries | Where-Object {
            $null -ne $_.reservations -and
            [string]$_.reservations -ne ''
        }
    ).Count -gt 0

    $recommendation = switch ($status) {
        'C' {
            if ($polySummaries.Count -gt 0) {
                'SNFS_AVAILABLE'
            }
            else {
                'GENERAL_FACTORING'
            }
        }
        'CF' { 'ALREADY_PARTIALLY_FACTORED' }
        'FF' { 'ALREADY_FULLY_FACTORED' }
        'P'  { 'PRIME' }
        'PRP' { 'PROBABLE_PRIME' }
        default { 'REVIEW_REQUIRED' }
    }

    if ($hasReservations) {
        $recommendation = 'CHECK_RESERVATIONS_FIRST'
    }

    $report = [PSCustomObject]@{
        bell_expression = $bell
        factor_id = $fid
        status = $status
        digits = $digits
        expected_digits = $expectedDigits
        decimal_verified = (
            [string]::IsNullOrWhiteSpace($currentDecimal) -or
            $currentDecimal -eq $number
        )
        snfs_available = ($polySummaries.Count -gt 0)
        snfs_polynomials = $polySummaries
        projects = $projectSummaries
        has_reservations = $hasReservations
        recommendation = $recommendation
        inspected_at = (Get-Date).ToString('o')
        raw_record = $record
    }

    $reports.Add($report)

    Write-Host "  Status: $status"
    Write-Host "  Digits: $digits"
    Write-Host "  SNFS polynomials: $($polySummaries.Count)"
    Write-Host "  Projects: $($projectSummaries.Count)"
    Write-Host "  Reservations: $hasReservations"
    Write-Host "  Recommendation: $recommendation" `
        -ForegroundColor Yellow

    foreach ($project in $projectSummaries) {
        Write-Host "    Project: $($project.name)"
        Write-Host "    URL: $($project.url)"

        if ($null -ne $project.reservations) {
            Write-Host "    Reservations: $($project.reservations)"
        }
    }

    foreach ($poly in $polySummaries) {
        Write-Host "    SNFS degree: $($poly.degree)"
        Write-Host "    Difficulty: $($poly.difficulty)"
        Write-Host "    Murphy E: $($poly.murphy_e)"
    }
}

# ------------------------------------------------------------
# Save reports
# ------------------------------------------------------------

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$jsonPath = Join-Path $dataDir "factor-research-$stamp.json"
$csvPath = Join-Path $dataDir "factor-research-$stamp.csv"

$document = [PSCustomObject]@{
    schema_version = 1
    created_at = (Get-Date).ToString('o')
    source_queue = [IO.Path]::GetFileName($QueuePath)
    candidate_count = $reports.Count
    candidates = @($reports.ToArray())
}

$json = $document | ConvertTo-Json -Depth 100

[IO.File]::WriteAllText(
    $jsonPath,
    $json,
    [Text.UTF8Encoding]::new($false)
)

$summary = foreach ($r in $reports) {
    [PSCustomObject]@{
        bell = $r.bell_expression
        id = $r.factor_id
        status = $r.status
        digits = $r.digits
        snfs = $r.snfs_available
        polynomial_count = $r.snfs_polynomials.Count
        projects = $r.projects.Count
        reservations = $r.has_reservations
        recommendation = $r.recommendation
    }
}

$summary | Export-Csv -LiteralPath $csvPath -Encoding utf8

Write-Host "`nResearch complete." -ForegroundColor Green
$summary | Format-Table -AutoSize

Write-Host "`nJSON: $jsonPath"
Write-Host "CSV:  $csvPath"
Write-Host 'No factorization or submission was performed.'
