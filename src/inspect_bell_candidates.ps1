[CmdletBinding()]
param(
    [string]$QueuePath = ''
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if ($env:FF_ROOT) {
    $configuredRoot = [IO.Path]::GetFullPath($env:FF_ROOT)
    if (-not [string]::Equals(
        $configuredRoot.TrimEnd('\','/'),
        $repoRoot.TrimEnd('\','/'),
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "FF_ROOT points to '$configuredRoot', but this script belongs to '$repoRoot'. Run .\src\set_ff_environment.ps1."
    }
}

$dataDir = Join-Path $repoRoot 'data'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null

if ([string]::IsNullOrWhiteSpace($QueuePath)) {
    $file = Get-ChildItem -LiteralPath $dataDir -Filter 'cofactor-queue-B-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $file) {
        throw 'No cofactor queue found. Run extract_bell_cofactors.ps1 first.'
    }
    $QueuePath = $file.FullName
}

$QueuePath = (Resolve-Path -LiteralPath $QueuePath).Path
$queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json -Depth 100
$candidates = @($queue.candidates)
if ($candidates.Count -eq 0) {
    throw 'The queue contains no candidates.'
}

$script:LastFdbCall = $null

function Invoke-FdbRpc {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][hashtable]$Params
    )

    if ($null -ne $script:LastFdbCall) {
        $elapsed = ((Get-Date) - $script:LastFdbCall).TotalMilliseconds
        $waitMs = [math]::Ceiling(650 - $elapsed)
        if ($waitMs -gt 0) {
            Start-Sleep -Milliseconds ([int]$waitMs)
        }
    }

    $request = @{
        jsonrpc = '2.0'
        id      = 1
        method  = $Method
        params  = $Params
    }
    $body = $request | ConvertTo-Json -Depth 50 -Compress

    try {
        $response = Invoke-RestMethod -Uri 'https://factordb.com/rpc' -Method Post -UserAgent 'FF-BellFactor/0.5 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60
    }
    catch {
        $statusCode = $null
        try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
        if ($statusCode -eq 429) {
            throw 'FactorDB returned HTTP 429. Stop and retry later; rapid retries can cause a temporary block.'
        }
        throw
    }

    $script:LastFdbCall = Get-Date

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }
    if ($null -eq $response.result) {
        throw "FactorDB returned no result for '$Method'."
    }

    return $response.result
}

function Get-FdbField {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $Object) { return $null }

    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in $Object.Keys) {
            if ([string]$key -ieq $Name) { return $Object[$key] }
        }
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function ConvertTo-DecimalText {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    return [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-ShortDecimal {
    param([string]$Value)

    if ($Value.Length -le 44) { return $Value }
    return $Value.Substring(0, 18) + '...' + $Value.Substring($Value.Length - 16)
}

$reports = [System.Collections.Generic.List[object]]::new()

Write-Host "Queue: $QueuePath"
Write-Host "Candidates: $($candidates.Count)"

foreach ($candidate in $candidates) {
    $bell = [string]$candidate.bell_expression
    $number = [string]$candidate.cofactor_decimal

    Write-Host ''
    Write-Host "Inspecting $bell ..." -ForegroundColor Cyan

    if ($candidate.parent_product_verified -ne $true) {
        throw "Queue entry for $bell is not marked as exactly verified."
    }
    if ($candidate.cofactor_status -ne 'C') {
        Write-Host "  Skipped queue status $($candidate.cofactor_status)." -ForegroundColor DarkYellow
        continue
    }
    if ($number -notmatch '^\d+$' -or $number.Length -ne [int]$candidate.cofactor_digits) {
        throw "Invalid cofactor decimal or digit count for $bell."
    }

    # Refresh current record. Projects are included with detail >= 1.
    $record = Invoke-FdbRpc -Method 'get_number' -Params @{
        target  = @{ expr = $number }
        decimal = $true
        detail  = 2
    }

    $status = [string]$record.status
    $digits = [int]$record.digits
    $currentDecimal = ConvertTo-DecimalText $record.decimal

    if ($status -ne 'C') {
        Write-Host "  Current status is $status; no longer an open composite. Skipped." -ForegroundColor DarkYellow
        continue
    }
    if ($digits -ne $number.Length) {
        throw "$bell digit count mismatch: queue=$($number.Length), FactorDB=$digits."
    }
    if ($currentDecimal -ne $number) {
        throw "The full decimal value returned by FactorDB does not match the queue for $bell."
    }

    # SNFS is a separate documented JSON-RPC method.
    # get_number does not expose a polys property; do not infer SNFS availability from it.
    $snfs = Invoke-FdbRpc -Method 'snfs_poly' -Params @{
        target = @{ expr = $number }
        params = $true
    }

    $polys = @($snfs.polys)
    $polySummaries = @(
        foreach ($poly in $polys) {
            if ($null -eq $poly) { continue }

            $coefficients = @($poly.c)
            [PSCustomObject]@{
                degree       = $coefficients.Count - 1
                c            = $coefficients
                y1           = $poly.y1
                y0           = $poly.y0
                skew         = $poly.skew
                difficulty   = $poly.difficulty
                scaled       = $poly.scaled
                side         = $poly.side
                murphy_e     = $poly.e
                form         = $poly.form
                params       = $poly.params
                has_params   = ($null -ne $poly.params)
            }
        }
    )

    $projects = @($record.projects | Where-Object { $null -ne $_ })
    $projectSummaries = @(
        foreach ($project in $projects) {
            if ($null -eq $project) { continue }
            [PSCustomObject]@{
                name         = $project.name
                url          = $project.url
                reservations = $project.reservations
            }
        }
    )

    $hasReservations = @(
        $projectSummaries | Where-Object {
            $null -ne $_.reservations -and
            -not [string]::IsNullOrWhiteSpace([string]$_.reservations)
        }
    ).Count -gt 0

    $recommendation = if ($hasReservations) {
        'CHECK_RESERVATIONS_FIRST'
    }
    elseif ($projectSummaries.Count -gt 0) {
        'REVIEW_PROJECTS_FIRST'
    }
    elseif ($polySummaries.Count -gt 0) {
        'SNFS_AVAILABLE'
    }
    else {
        'GENERAL_NFS_AFTER_ECM'
    }

    $report = [PSCustomObject]@{
        bell_expression    = $bell
        cofactor_fid       = [string]$candidate.cofactor_fid
        status             = $status
        digits             = $digits
        decimal_verified   = $true
        snfs_checked       = $true
        snfs_polynomial_count = $polySummaries.Count
        snfs_polynomials   = $polySummaries
        projects           = $projectSummaries
        has_reservations   = $hasReservations
        recommendation    = $recommendation
        inspected_at       = (Get-Date).ToString('o')
        raw_number_record  = $record
        raw_snfs_record    = $snfs
    }

    $reports.Add($report)

    Write-Host "  Status: $status"
    Write-Host "  Digits: $digits"
    Write-Host "  SNFS polynomials: $($polySummaries.Count)"
    Write-Host "  Projects: $($projectSummaries.Count)"
    Write-Host "  Reservations: $hasReservations"
    Write-Host "  Recommendation: $recommendation" -ForegroundColor Yellow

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
        Write-Host "    Parameters available: $($poly.has_params)"
    }
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $dataDir "factor-research-$stamp.json"
$csvPath = Join-Path $dataDir "factor-research-$stamp.csv"

$document = [PSCustomObject]@{
    schema_version  = 2
    created_at      = (Get-Date).ToString('o')
    source_queue    = [IO.Path]::GetFileName($QueuePath)
    candidate_count = $reports.Count
    candidates      = @($reports.ToArray())
}

$json = $document | ConvertTo-Json -Depth 100
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))

$summary = foreach ($r in $reports) {
    [PSCustomObject]@{
        bell               = $r.bell_expression
        id                 = $r.cofactor_fid
        status             = $r.status
        digits             = $r.digits
        snfs_checked       = $r.snfs_checked
        snfs_polynomials   = $r.snfs_polynomial_count
        projects           = $r.projects.Count
        reservations       = $r.has_reservations
        recommendation     = $r.recommendation
    }
}

if ($summary.Count -gt 0) {
    $summary | Export-Csv -LiteralPath $csvPath -Encoding utf8
    $summary | Format-Table -AutoSize
}
else {
    'bell,id,status,digits,snfs_checked,snfs_polynomials,projects,reservations,recommendation' |
        Set-Content -LiteralPath $csvPath -Encoding utf8
}

Write-Host ''
Write-Host 'Research complete.' -ForegroundColor Green
Write-Host "JSON: $jsonPath"
Write-Host "CSV:  $csvPath"
Write-Host 'No factorization or submission was performed.' -ForegroundColor Cyan
