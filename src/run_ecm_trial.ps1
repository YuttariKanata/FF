[CmdletBinding()]
param(
    [string]$QueuePath = '',
    [string]$BellExpression = 'B(131)',

    [ValidateRange(1000, 1000000000)]
    [int]$B1 = 250000,

    [ValidateRange(1, 10000)]
    [int]$Curves = 25,

    [switch]$SubmitToFactorDB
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

$script:FdbUri = 'https://factordb.com/rpc'
$fdbHeaders = @{}
$token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
if (-not [string]::IsNullOrWhiteSpace($token)) {
    $fdbHeaders['X-Fdb-User-Token'] = $token
}

function Invoke-FactorDbRpc {
    param(
        [Parameter(Mandatory)][hashtable]$Request,
        [Parameter(Mandatory)][hashtable]$Headers,
        [Parameter(Mandatory)][string]$Operation
    )

    $body = $Request | ConvertTo-Json -Depth 30 -Compress
    $uris = @('https://factordb.com/rpc', 'https://factordb.com:4059/rpc')
    $lastError = $null

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        foreach ($uri in $uris) {
            try {
                $response = Invoke-RestMethod -Uri $uri -Method Post -UserAgent 'FF-BellFactor/0.9 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60 -Headers $Headers -HttpVersion ([Version]'1.1') -DisableKeepAlive
                if ($null -ne $response.error) {
                    throw "FactorDB $Operation error ($($response.error.code)): $($response.error.message)"
                }
                if ($null -eq $response.result) {
                    throw "FactorDB $Operation returned no result."
                }
                return $response.result
            }
            catch {
                $lastError = [string]$_
            }
        }

        if ($attempt -lt 3) {
            Start-Sleep -Seconds ([math]::Min(2 * $attempt, 6))
        }
    }

    throw "FactorDB $Operation failed after retries on both endpoints: $lastError"
}

$dataDir = if ($env:FF_DATA_DIR) { $env:FF_DATA_DIR } else { Join-Path $repoRoot 'data' }
$resultsDir = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$ecmExe = if ($env:FF_ECM_EXE) { $env:FF_ECM_EXE } else { Join-Path $repoRoot 'tools\gmpecm\ecm-zen3.exe' }

if (-not (Test-Path -LiteralPath $ecmExe -PathType Leaf)) {
    throw "GMP-ECM executable not found: $ecmExe. Run .\src\set_ff_environment.ps1."
}

if ([string]::IsNullOrWhiteSpace($QueuePath)) {
    $queueFile = Get-ChildItem -LiteralPath $dataDir -Filter 'cofactor-queue-B-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $queueFile) {
        throw 'No cofactor queue found. Run extract_bell_cofactors.ps1 first.'
    }
    $QueuePath = $queueFile.FullName
}

$QueuePath = (Resolve-Path -LiteralPath $QueuePath).Path
$queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json -Depth 100
$candidates = @($queue.candidates)
$candidate = $candidates | Where-Object { $_.bell_expression -eq $BellExpression } | Select-Object -First 1

if ($null -eq $candidate) {
    throw "No queue entry for $BellExpression in $QueuePath."
}
if ($candidate.parent_product_verified -ne $true) {
    throw "Queue entry $BellExpression has not passed exact parent-product verification."
}
if ($candidate.cofactor_status -ne 'C') {
    throw "Queue entry $BellExpression is not a current C cofactor."
}

$number = [string]$candidate.cofactor_decimal
if ($number -notmatch '^\d+$' -or $number.Length -ne [int]$candidate.cofactor_digits) {
    throw "Invalid cofactor decimal or digit count for $BellExpression."
}

# One read-only status check immediately before computation.
$request = @{
    jsonrpc = '2.0'
    id = 1
    method = 'get_number'
    params = @{
        target = @{ expr = $number }
        decimal = $true
        detail = 1
    }
}
$record = Invoke-FactorDbRpc -Request $request -Headers $fdbHeaders -Operation 'get_number'
if ([string]$record.status -ne 'C') {
    throw "The cofactor status changed to '$($record.status)'. Refresh the queue before factoring."
}
if ([string]$record.decimal -ne $number -or [int]$record.digits -ne $number.Length) {
    throw 'The current FactorDB number does not exactly match the queued decimal.'
}

$projects = @($record.projects | Where-Object { $null -ne $_ })
$reservations = @(
    $projects | Where-Object {
        $null -ne $_.reservations -and
        -not [string]::IsNullOrWhiteSpace([string]$_.reservations)
    }
)
if ($reservations.Count -gt 0) {
    $names = ($reservations | ForEach-Object { $_.name }) -join ', '
    throw "FactorDB lists project reservations ($names). Review the project reservation instructions before starting."
}
if ($projects.Count -gt 0) {
    Write-Warning 'FactorDB lists project(s) for this number. Review the saved metadata before starting further long-running work.'
    $projects | ForEach-Object { Write-Host "Project: $($_.name) $($_.url)" }
}

$bellTag = $BellExpression -replace '[^A-Za-z0-9_-]', ''
$runTag = 'B1-{0}-C{1}-{2}' -f $B1, $Curves, (Get-Date -Format 'yyyyMMdd-HHmmss')
$jobDir = Join-Path (Join-Path $resultsDir $bellTag) (Join-Path 'ecm' $runTag)
New-Item -ItemType Directory -Force -Path $jobDir | Out-Null

$inputPath = Join-Path $jobDir 'cofactor.txt'
$logPath = Join-Path $jobDir 'ecm.log'
$resultPath = Join-Path $jobDir 'result.json'

[IO.File]::WriteAllText($inputPath, $number + [Environment]::NewLine, [Text.Encoding]::ASCII)

$job = [PSCustomObject]@{
    schema_version = 1
    bell_expression = $BellExpression
    factor_id = [string]$candidate.cofactor_fid
    cofactor_digits = $number.Length
    b1 = $B1
    curves = $Curves
    ecm_executable = $ecmExe
    cpu = 'AMD Ryzen 9 5900HX (Zen 3)'
    started_at = (Get-Date).ToString('o')
    status_before_run = [string]$record.status
    projects = $projects
    command = "ecm-zen3.exe -c $Curves -one $B1"
}
$job | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath (Join-Path $jobDir 'job.json') -Encoding utf8

Write-Host "Target: $BellExpression ($($number.Length) digits)" -ForegroundColor Cyan
Write-Host "Engine: $ecmExe"
Write-Host "Stage 1 bound B1: $B1"
Write-Host "Curves: $Curves (sequential loop; -c does not mean threads)"
Write-Host "Job directory: $jobDir"
Write-Host 'Starting bounded ECM trial...'

$timer = [Diagnostics.Stopwatch]::StartNew()
$runOutput = @($number | & $ecmExe -c $Curves -one $B1 2>&1 | Tee-Object -FilePath $logPath)
$exitCode = $LASTEXITCODE
$timer.Stop()

$factorMatches = [regex]::Matches(
    ($runOutput -join [Environment]::NewLine),
    '(?im)Factor found in step \d+:\s*([0-9]+)'
)

$foundFactor = $null
$cofactor = $null
if ($factorMatches.Count -gt 0) {
    $whole = [System.Numerics.BigInteger]::Parse(
        $number,
        [Globalization.CultureInfo]::InvariantCulture
    )

    foreach ($match in $factorMatches) {
        $candidateFactorText = $match.Groups[1].Value
        $candidateFactor = [System.Numerics.BigInteger]::Parse(
            $candidateFactorText,
            [Globalization.CultureInfo]::InvariantCulture
        )

        if ($candidateFactor -le 1 -or $candidateFactor -ge $whole) {
            continue
        }

        $remainder = [System.Numerics.BigInteger]::Zero
        $candidateCofactor = [System.Numerics.BigInteger]::DivRem(
            $whole,
            $candidateFactor,
            [ref]$remainder
        )

        if ($remainder.IsZero) {
            $foundFactor = $candidateFactorText
            $cofactor = $candidateCofactor.ToString([Globalization.CultureInfo]::InvariantCulture)
            break
        }

        throw "GMP-ECM printed a purported factor that does not divide the input: $candidateFactorText"
    }
}

$submittedToFactorDB = $false
$submissionResponse = $null
$submissionError = $null

if ($SubmitToFactorDB -and $null -ne $foundFactor) {
    if ($null -eq $cofactor) {
        throw 'Internal error: refusing FactorDB submission without an exact complementary cofactor.'
    }

    $token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
    $headers = @{}
    $submissionParams = @{
        target = @{ expr = $number }
        factors = @([string]$foundFactor)
    }

    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $headers['X-Fdb-User-Token'] = $token
        $submissionParams.credit = $true
    }

    $submissionRequest = @{
        jsonrpc = '2.0'
        id = 1
        method = 'report_factors'
        params = $submissionParams
    }
    try {
        $submissionResponse = Invoke-FactorDbRpc -Request $submissionRequest -Headers $headers -Operation 'report_factors'
        $submittedToFactorDB = $true
        Write-Host 'FactorDB accepted the report_factors request.' -ForegroundColor Green
        if ($null -ne $submissionResponse.status) {
            Write-Host "FactorDB status: $($submissionResponse.status)"
        }
    }
    catch {
        $submissionError = [string]$_
        Write-Warning "The divisor is locally verified, but FactorDB submission failed: $submissionError"
    }
}

$result = [PSCustomObject]@{
    schema_version = 1
    bell_expression = $BellExpression
    factor_id = [string]$candidate.cofactor_fid
    input_digits = $number.Length
    b1 = $B1
    curves = $Curves
    exit_code = $exitCode
    elapsed_seconds = [math]::Round($timer.Elapsed.TotalSeconds, 3)
    factor_found = ($null -ne $foundFactor)
    factor = $foundFactor
    cofactor = $cofactor
    divisor_verified = ($null -ne $foundFactor)
    factor_primality = 'not_proven'
    log = $logPath
    completed_at = (Get-Date).ToString('o')
    submitted_to_factordb = $submittedToFactorDB
    factordb_submission = $submissionResponse
    factordb_submission_error = $submissionError
}

$result | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $resultPath -Encoding utf8

Write-Host ''
if ($null -ne $foundFactor) {
    Write-Host "Verified nontrivial divisor found: $foundFactor" -ForegroundColor Green
    Write-Host "Co-factor: $cofactor"
    Write-Host 'The divisor has been checked exactly; primality has not yet been proved.'
}
else {
    Write-Host 'No nontrivial factor was found in this ECM batch.' -ForegroundColor Yellow
}
Write-Host "Elapsed: $($result.elapsed_seconds) seconds"
Write-Host "Log: $logPath"
Write-Host "Result: $resultPath"
if ($SubmitToFactorDB) {
    if ($submittedToFactorDB) {
        Write-Host 'FactorDB submission completed.' -ForegroundColor Green
    }
    elseif ($null -ne $foundFactor) {
        Write-Warning 'FactorDB submission was not confirmed; see result.json.'
    }
    else {
        Write-Host 'No factor was found, so nothing was submitted.'
    }
}
else {
    Write-Host 'FactorDB submission disabled. Use -SubmitToFactorDB to enable it.'
}
