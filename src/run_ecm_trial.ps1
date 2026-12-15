[CmdletBinding()]
param(
    [string]$QueuePath = '',
    [string]$BellExpression = 'B(131)',

    [ValidateRange(1000, 1000000000)]
    [int]$B1 = 250000,

    [ValidateRange(1, 10000)]
    [int]$Curves = 25,

    [ValidateRange(0, 86400)]
    [int]$TimeLimitSeconds = 0,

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
$body = $request | ConvertTo-Json -Depth 30 -Compress
$recordResponse = Invoke-RestMethod -Uri 'https://factordb.com/rpc' -Method Post -UserAgent 'FF-BellFactor/0.5 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60
if ($null -ne $recordResponse.error) {
    throw "FactorDB error ($($recordResponse.error.code)): $($recordResponse.error.message)"
}
$record = $recordResponse.result
if ($null -eq $record) {
    throw 'FactorDB returned no number record.'
}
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
$runTag = 'B1-{0}-C{1}-T{2}-{3}' -f $B1, $Curves, $TimeLimitSeconds, (Get-Date -Format 'yyyyMMdd-HHmmss')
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
    time_limit_seconds = $TimeLimitSeconds
    ecm_executable = $ecmExe
    cpu = 'AMD Ryzen 9 5900HX (Zen 3)'
    started_at = (Get-Date).ToString('o')
    status_before_run = [string]$record.status
    projects = $projects
    command = "ecm-zen3.exe -c $Curves -one $B1 (time limit: $TimeLimitSeconds s)"
}
$job | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath (Join-Path $jobDir 'job.json') -Encoding utf8

Write-Host "Target: $BellExpression ($($number.Length) digits)" -ForegroundColor Cyan
Write-Host "Engine: $ecmExe"
Write-Host "Stage 1 bound B1: $B1"
Write-Host "Curves: $Curves (sequential loop; -c does not mean threads)"
if ($TimeLimitSeconds -gt 0) {
    Write-Host "Wall-clock time limit: $TimeLimitSeconds seconds"
}
Write-Host "Job directory: $jobDir"
Write-Host 'Starting bounded ECM trial...'

$timer = [Diagnostics.Stopwatch]::StartNew()
$timedOut = $false
$exitCode = $null
$stdoutText = ''
$stderrText = ''
$process = [Diagnostics.Process]::new()
$startInfo = [Diagnostics.ProcessStartInfo]::new()
$startInfo.FileName = $ecmExe
$startInfo.WorkingDirectory = $jobDir
$startInfo.UseShellExecute = $false
$startInfo.CreateNoWindow = $true
$startInfo.RedirectStandardInput = $true
$startInfo.RedirectStandardOutput = $true
$startInfo.RedirectStandardError = $true
$startInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
$startInfo.StandardErrorEncoding = [Text.Encoding]::UTF8
[void]$startInfo.ArgumentList.Add('-c')
[void]$startInfo.ArgumentList.Add([string]$Curves)
[void]$startInfo.ArgumentList.Add('-one')
[void]$startInfo.ArgumentList.Add([string]$B1)
$process.StartInfo = $startInfo

try {
    if (-not $process.Start()) {
        throw 'Failed to start GMP-ECM.'
    }

    # Drain both pipes asynchronously to prevent a full output buffer from
    # blocking GMP-ECM while the parent waits for it to exit.
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.StandardInput.WriteLine($number)
    $process.StandardInput.Close()

    if ($TimeLimitSeconds -gt 0) {
        $exited = $process.WaitForExit($TimeLimitSeconds * 1000)
    }
    else {
        $process.WaitForExit()
        $exited = $true
    }

    if (-not $exited) {
        $timedOut = $true
        $exitCode = -1
        Write-Warning "ECM reached its $TimeLimitSeconds-second time limit; terminating the process."
        try {
            $process.Kill($true)
        }
        catch {
            if (-not $process.HasExited) { throw }
        }
        $process.WaitForExit()
    }

    $stdoutText = $stdoutTask.GetAwaiter().GetResult()
    $stderrText = $stderrTask.GetAwaiter().GetResult()
    if (-not $timedOut) {
        $exitCode = $process.ExitCode
    }

    $runOutput = @($stdoutText -split '\r?\n') + @($stderrText -split '\r?\n')
    $logText = $stdoutText + [Environment]::NewLine + $stderrText
    [IO.File]::WriteAllText($logPath, $logText, [Text.UTF8Encoding]::new($false))
}
finally {
    $process.Dispose()
}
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
    $submissionBody = $submissionRequest | ConvertTo-Json -Depth 30 -Compress

    try {
        $response = Invoke-RestMethod -Uri 'https://factordb.com/rpc' -Method Post -UserAgent 'FF-BellFactor/0.7 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Headers $headers -Body $submissionBody -TimeoutSec 60

        if ($null -ne $response.error) {
            throw "FactorDB report_factors error ($($response.error.code)): $($response.error.message)"
        }
        if ($null -eq $response.result) {
            throw 'FactorDB report_factors returned no result.'
        }

        $submissionResponse = $response.result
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
    time_limit_seconds = $TimeLimitSeconds
    timed_out = $timedOut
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
if ($result.timed_out) {
    Write-Host 'ECM was stopped by the wall-clock time limit; any printed divisor was still checked exactly.'
}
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
