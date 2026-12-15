[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateRange(0, 1000000)]
    [int]$BellIndex = 131,

    [string]$QueuePath = '',

    [ValidateRange(1, 10000)]
    [int]$Curves = 25,

    [ValidateRange(100, 1000000000)]
    [int]$B1 = 250000
)

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$dataDir = Join-Path $root 'data'
$resultsDir = Join-Path $root 'results'
$ecmExe = Join-Path $root 'tools\gmpecm\ecm-zen3.exe'
$rpcUri = 'https://factordb.com/rpc'

if (-not (Test-Path -LiteralPath $ecmExe -PathType Leaf)) {
    throw "GMP-ECM executable not found: $ecmExe"
}

if ([string]::IsNullOrWhiteSpace($QueuePath)) {
    $queueFile = Get-ChildItem -LiteralPath $dataDir -Filter 'cofactor-queue-B-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $queueFile) {
        throw "No cofactor queue found in $dataDir."
    }

    $QueuePath = $queueFile.FullName
}

$QueuePath = (Resolve-Path -LiteralPath $QueuePath).Path
$queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json -Depth 100
$expression = "B($BellIndex)"
$matches = @($queue.candidates | Where-Object { $_.bell_expression -eq $expression })

if ($matches.Count -ne 1) {
    throw "Expected exactly one queue entry for $expression; found $($matches.Count)."
}

$candidate = $matches[0]

if ($candidate.parent_product_verified -ne $true) {
    throw "$expression has no verified parent factorization product."
}

if ([string]$candidate.cofactor_status -ne 'C') {
    throw "$expression cofactor status is not C. Refresh the queue first."
}

$number = [string]$candidate.cofactor_decimal

if ($number -notmatch '^[1-9]\d+$') {
    throw "Invalid cofactor decimal for $expression."
}

if ([int]$candidate.cofactor_digits -ne $number.Length) {
    throw "Cofactor digit count mismatch for $expression."
}

$N = [System.Numerics.BigInteger]::Parse(
    $number,
    [Globalization.NumberStyles]::None,
    [Globalization.CultureInfo]::InvariantCulture
)

if ($N -le [System.Numerics.BigInteger]::One) {
    throw 'Input must be greater than one.'
}

# Revalidate the exact integer and its current status with FactorDB.
$rpcRequest = @{
    jsonrpc = '2.0'
    id      = 1
    method  = 'get_number'
    params  = @{
        target  = @{ expr = $number }
        decimal = $true
        detail  = 2
        snfs    = $true
    }
}

$body = $rpcRequest | ConvertTo-Json -Depth 40 -Compress

try {
    $response = Invoke-RestMethod -Uri $rpcUri -Method Post -UserAgent 'FF-BellFactor/0.5 (PowerShell 7)' -ContentType 'application/json' -Body $body -TimeoutSec 60
}
catch {
    $statusCode = 0
    try { $statusCode = [int]$_.Exception.Response.StatusCode } catch { $statusCode = 0 }
    if ($statusCode -eq 429) {
        throw 'FactorDB returned HTTP 429. No computation was started; wait before retrying.'
    }
    throw
}

if ($null -ne $response.error) {
    throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
}

$record = $response.result

if ($null -eq $record) {
    throw 'FactorDB returned no get_number result.'
}

if ([string]$record.status -ne 'C') {
    throw "FactorDB status is now $($record.status), not C. Refresh the queue."
}

if ([int]$record.digits -ne $number.Length) {
    throw 'FactorDB digit count does not match the queue.'
}

if ([string]::IsNullOrWhiteSpace([string]$record.decimal) -or [string]$record.decimal -cne $number) {
    throw 'FactorDB exact decimal does not match the queue. Refusing to run.'
}

$projects = @()
if ($null -ne $record.projects) {
    $projects = @($record.projects | Where-Object { $null -ne $_ })
}

if ($projects.Count -gt 0) {
    $names = @($projects | ForEach-Object { if ($_.name) { [string]$_.name } else { '(unnamed)' } }) -join ', '
    throw "FactorDB lists managing project(s): $names. Review project reservations before computing."
}

$snfsPolys = @()
if ($null -ne $record.snfs -and $null -ne $record.snfs.polys) {
    $snfsPolys = @($record.snfs.polys)
}

# ECM can be used as a pretest even when an SNFS polynomial exists.
# This report is recorded so later scheduling can take it into account.

$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $hashBytes = $sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($number))
}
finally {
    $sha.Dispose()
}

$hash = ([Convert]::ToHexString($hashBytes)).ToLowerInvariant()
$runDir = Join-Path (Join-Path $resultsDir $expression.Replace('(', '').Replace(')', '')) ("ecm-" + $hash.Substring(0, 16))
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

$metadataPath = Join-Path $runDir 'ecm-run.json'
$inputPath = Join-Path $runDir 'input.txt'
$stageTag = "B1-$B1-curves-$Curves"
$logPath = Join-Path $runDir "$stageTag.log"
$resultPath = Join-Path $runDir "$stageTag-result.json"

if (Test-Path -LiteralPath $metadataPath -PathType Leaf) {
    $previous = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -Depth 50
    if ([string]$previous.cofactor_decimal -cne $number) {
        throw "Existing work directory is associated with another integer: $runDir"
    }
}

[IO.File]::WriteAllText($inputPath, $number + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))

$metadata = [PSCustomObject]@{
    schema_version        = 1
    state                 = 'prepared'
    bell_expression       = $expression
    parent_fid            = [string]$candidate.parent_fid
    cofactor_fid          = [string]$candidate.cofactor_fid
    cofactor_digits       = $number.Length
    cofactor_decimal      = $number
    number_sha256         = $hash
    source_queue          = $QueuePath
    factor_db_status      = [string]$record.status
    factor_db_projects    = @($projects)
    snfs_polynomial_count = $snfsPolys.Count
    ecm_executable        = $ecmExe
    curves                = $Curves
    B1                    = $B1
    command               = "ecm-zen3.exe -c $Curves -one $B1"
    run_directory         = $runDir
    prepared_at           = (Get-Date).ToString('o')
    started_at            = $null
    finished_at           = $null
    exit_code             = $null
}

$metadata | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $metadataPath -Encoding utf8

Write-Host "Target:       $expression cofactor" -ForegroundColor Cyan
Write-Host "Digits:       $($number.Length)"
Write-Host "FactorDB ID:  $($candidate.cofactor_fid)"
Write-Host "ECM binary:   $ecmExe"
Write-Host "Curves:       $Curves"
Write-Host "B1:           $B1"
Write-Host "SNFS polys:   $($snfsPolys.Count)"
Write-Host "Work dir:     $runDir"
Write-Host 'This is a bounded ECM stage, not a promise that a factor will be found.'

if ($PSCmdlet.ShouldProcess("$expression residual cofactor ($($number.Length) digits)", "Run GMP-ECM with $Curves curves at B1=$B1")) {
    $metadata.state = 'running'
    $metadata.started_at = (Get-Date).ToString('o')
    $metadata | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $metadataPath -Encoding utf8

    $ecmArguments = @('-c', [string]$Curves, '-one', [string]$B1)
    $exitCode = $null

    try {
        $number | & $ecmExe @ecmArguments 2>&1 | Tee-Object -FilePath $logPath -Append
        $exitCode = $LASTEXITCODE
    }
    finally {
        $metadata.state = 'finished'
        $metadata.finished_at = (Get-Date).ToString('o')
        $metadata.exit_code = $exitCode
        $metadata | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $metadataPath -Encoding utf8
    }

    $logText = ''
    if (Test-Path -LiteralPath $logPath) {
        $logText = Get-Content -LiteralPath $logPath -Raw
    }

    $found = [System.Collections.Generic.List[object]]::new()
    $pattern = 'Factor found in step \d+:\s*([0-9]+)'

    foreach ($regexMatch in [regex]::Matches($logText, $pattern)) {
        $factorText = $regexMatch.Groups[1].Value
        $factor = [System.Numerics.BigInteger]::Parse(
            $factorText,
            [Globalization.NumberStyles]::None,
            [Globalization.CultureInfo]::InvariantCulture
        )

        if ($factor -le [System.Numerics.BigInteger]::One) {
            continue
        }

        if ($factor -eq $N) {
            $found.Add([PSCustomObject]@{
                value = $factorText
                kind = 'whole_input_reported'
                verified = $true
            })
            continue
        }

        if ($factor -ge $N) {
            throw "ECM reported a value outside the proper-factor range: $factorText"
        }

        if (($N % $factor) -ne [System.Numerics.BigInteger]::Zero) {
            throw "ECM output failed exact divisibility validation: $factorText"
        }

        $cofactor = [System.Numerics.BigInteger]::Divide($N, $factor)

        $found.Add([PSCustomObject]@{
            value = $factorText
            kind = 'proper_factor'
            verified = $true
            cofactor = $cofactor.ToString([Globalization.CultureInfo]::InvariantCulture)
        })
    }

    $hasProperFactor = @($found | Where-Object { $_.kind -eq 'proper_factor' }).Count -gt 0

    $outcome = if ($hasProperFactor) { 'PROPER_FACTOR_FOUND' } elseif ($found.Count -gt 0) { 'WHOLE_INPUT_ONLY' } else { 'NO_FACTOR_REPORTED' }
    $outcomeColor = if ($hasProperFactor) { 'Green' } else { 'Yellow' }

    $result = [PSCustomObject]@{
        schema_version    = 1
        bell_expression   = $expression
        cofactor_fid      = [string]$candidate.cofactor_fid
        input_digits      = $number.Length
        input_sha256      = $hash
        curves            = $Curves
        B1                = $B1
        exit_code         = $exitCode
        outcome           = $outcome
        factors           = @($found.ToArray())
        log               = $logPath
        completed_at      = (Get-Date).ToString('o')
        submitted_to_fdb  = $false
    }

    $result | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $resultPath -Encoding utf8

    Write-Host ''
    Write-Host "Outcome: $($result.outcome)" -ForegroundColor $outcomeColor
    Write-Host "Result:  $resultPath"
    Write-Host 'No factors were submitted to FactorDB.'
}
