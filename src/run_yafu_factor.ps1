[CmdletBinding()]
param(
    [string]$QueuePath = '',
    [string]$BellExpression = 'B(131)',
    [ValidateRange(1, 16)][int]$Threads = 8,
    [ValidateRange(60, 86400)][int]$MaxRuntimeSeconds = 3600,
    [ValidateRange(60, 86400)][int]$NfsRuntimeSeconds = 1800,
    [switch]$SkipEcm,
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

if ($env:FF_ROOT) {
    $configuredRoot = [IO.Path]::GetFullPath($env:FF_ROOT)
    if (-not [string]::Equals($configuredRoot.TrimEnd('\','/'), $repoRoot.TrimEnd('\','/'), [StringComparison]::OrdinalIgnoreCase)) {
        throw "FF_ROOT mismatch. Run .\src\set_ff_environment.ps1."
    }
}

$dataDir = if ($env:FF_DATA_DIR) { $env:FF_DATA_DIR } else { Join-Path $repoRoot 'data' }
$resultsDir = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$yafuExe = if ($env:FF_YAFU_EXE) { $env:FF_YAFU_EXE } else { Join-Path $repoRoot 'tools\yafu\yafu-windows-avx2.exe' }
$gnfsDir = if ($env:FF_GNFS_DIR) { $env:FF_GNFS_DIR } else { Join-Path $repoRoot 'tools\yafu\gnfs' }
$yafuIni = if ($env:FF_YAFU_INI) { $env:FF_YAFU_INI } else { Join-Path $repoRoot 'yafu.ini' }

foreach ($path in @($yafuExe, $yafuIni)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required file missing: $path" }
}
if (-not (Test-Path -LiteralPath (Join-Path $gnfsDir 'gnfs-lasieve4I11e.exe') -PathType Leaf)) {
    throw "GNFS sieve binary missing under $gnfsDir"
}

if ([string]::IsNullOrWhiteSpace($QueuePath)) {
    $queueFile = Get-ChildItem -LiteralPath $dataDir -Filter 'cofactor-queue-B-*.json' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($null -eq $queueFile) { throw 'No cofactor queue found. Run extract_bell_cofactors.ps1 first.' }
    $QueuePath = $queueFile.FullName
}

$QueuePath = (Resolve-Path -LiteralPath $QueuePath).Path
$queue = Get-Content -LiteralPath $QueuePath -Raw | ConvertFrom-Json -Depth 100
$candidate = @($queue.candidates) | Where-Object { $_.bell_expression -eq $BellExpression } | Select-Object -First 1
if ($null -eq $candidate) { throw "No queue entry for $BellExpression." }
if ($candidate.parent_product_verified -ne $true) { throw 'Queue entry has not passed exact product verification.' }
if ($candidate.cofactor_status -ne 'C') { throw 'Queue entry is not a C cofactor.' }

$number = [string]$candidate.cofactor_decimal
if ($number -notmatch '^\d+$' -or $number.Length -ne [int]$candidate.cofactor_digits) {
    throw 'Invalid cofactor decimal or digit count.'
}

# Re-check current FactorDB state and reservations before a long run.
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
$response = Invoke-RestMethod -Uri 'https://factordb.com/rpc' -Method Post -UserAgent 'FF-BellFactor/0.6 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60
if ($null -ne $response.error) { throw "FactorDB error: $($response.error.message)" }

$record = $response.result
if ($null -eq $record -or [string]$record.status -ne 'C') {
    throw "The current FactorDB status is not C. Refresh the queue."
}
if ([string]$record.decimal -ne $number -or [int]$record.digits -ne $number.Length) {
    throw 'Current FactorDB decimal/digit count does not match the verified queue.'
}

$projects = @($record.projects)
$reservations = @($projects | Where-Object {
    $null -ne $_.reservations -and -not [string]::IsNullOrWhiteSpace([string]$_.reservations)
})
if ($reservations.Count -gt 0) {
    $names = ($reservations | ForEach-Object { $_.name }) -join ', '
    throw "A reservation-managed project exists: $names. Review its rules before factoring."
}
if ($projects.Count -gt 0) {
    Write-Warning 'Project metadata exists for this number; review the project details before proceeding.'
    $projects | ForEach-Object { Write-Host "$($_.name) $($_.url)" }
}

$bellTag = $BellExpression -replace '[^A-Za-z0-9_-]', ''
$workDir = Join-Path (Join-Path $resultsDir $bellTag) 'yafu'
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

# YAFU reads yafu.ini from its working directory. Keep a private copy beside
# all number-specific NFS files so different Bell candidates cannot collide.
$workIni = Join-Path $workDir 'yafu.ini'
if (-not (Test-Path -LiteralPath $workIni -PathType Leaf)) {
    Copy-Item -LiteralPath $yafuIni -Destination $workIni
}

$stateFiles = @(
    Get-ChildItem -LiteralPath $workDir -File |
        Where-Object { $_.Name -match '^(msieve\.dat|siqs\.dat|nfs\.dat|ggnfs\.job|nfs\.job)
)
if ($stateFiles.Count -gt 0 -and -not $Resume) {
    throw 'YAFU state already exists. Use -Resume to continue, or use a clean work directory.'
}
if ($Resume -and $stateFiles.Count -eq 0) {
    throw 'Resume requested but no recognized YAFU state exists.'
}

$inputPath = Join-Path $workDir 'cofactor.txt'
[IO.File]::WriteAllText($inputPath, $number + [Environment]::NewLine, [Text.Encoding]::ASCII)

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$stdoutPath = Join-Path $workDir "stdout-$stamp.log"
$stderrPath = Join-Path $workDir "stderr-$stamp.log"
$yafuLogPath = Join-Path $workDir "yafu-$stamp.log"
$factorPath = Join-Path $workDir "factors-$stamp.txt"
$unfactoredPath = Join-Path $workDir "unfactored-$stamp.txt"

$expressionArgument = '"factor(' + $number + ')"'
$gnfsArgument = '"' + $gnfsDir.TrimEnd('\','/') + '/"'
$logArgument = '"' + $yafuLogPath + '"'
$factorArgument = '"' + $factorPath + '"'
$unfactoredArgument = '"' + $unfactoredPath + '"'

$arguments = @(
    $expressionArgument
    '-threads'
    "$Threads"
    '-ggnfs_dir'
    $gnfsArgument
    '-ggnfsT'
    "$NfsRuntimeSeconds"
    '-logfile'
    $logArgument
    '-session'
    '"session.log"'
    '-of'
    $factorArgument
    '-ou'
    $unfactoredArgument
    '-no_expr'
    '-v'
)
if ($SkipEcm) { $arguments += '-noecm' }
if ($Resume) { $arguments += '-R' }
$argumentLine = $arguments -join ' '

$job = [PSCustomObject]@{
    bell_expression = $BellExpression
    factor_id = [string]$candidate.cofactor_fid
    digits = $number.Length
    cpu = 'AMD Ryzen 9 5900HX (Zen 3)'
    threads = $Threads
    max_runtime_seconds = $MaxRuntimeSeconds
    nfs_runtime_seconds = $NfsRuntimeSeconds
    skip_yafu_ecm = [bool]$SkipEcm
    resume = [bool]$Resume
    arguments = $argumentLine
    working_directory = $workDir
    started_at = (Get-Date).ToString('o')
}
$jobPath = Join-Path $workDir "job-$stamp.json"
$job | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $jobPath -Encoding utf8

Write-Host "Target: $BellExpression ($($number.Length) digits)" -ForegroundColor Cyan
Write-Host "Threads: $Threads; NFS cap: $NfsRuntimeSeconds s; overall cap: $MaxRuntimeSeconds s"
Write-Host "Working directory: $workDir"
Write-Host 'Starting bounded YAFU factor() run...'

$timer = [Diagnostics.Stopwatch]::StartNew()
$process = Start-Process -FilePath $yafuExe -ArgumentList $argumentLine -WorkingDirectory $workDir -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru

$completedNormally = $process.WaitForExit($MaxRuntimeSeconds * 1000)
if (-not $completedNormally) {
    try {
        $process.Kill($true)
        $process.WaitForExit()
    }
    catch {
        Write-Warning "Could not terminate all YAFU child processes cleanly: $_"
    }
}
$timer.Stop()

$exitCode = $null
try { $exitCode = $process.ExitCode } catch {}

$result = [PSCustomObject]@{
    bell_expression = $BellExpression
    factor_id = [string]$candidate.cofactor_fid
    input_digits = $number.Length
    threads = $Threads
    nfs_runtime_seconds = $NfsRuntimeSeconds
    max_runtime_seconds = $MaxRuntimeSeconds
    completed_normally = $completedNormally
    exit_code = $exitCode
    elapsed_seconds = [math]::Round($timer.Elapsed.TotalSeconds, 3)
    stdout = $stdoutPath
    stderr = $stderrPath
    yafu_log = $yafuLogPath
    factor_output = $factorPath
    unfactored_output = $unfactoredPath
    work_directory = $workDir
    completed_at = (Get-Date).ToString('o')
    submitted_to_factordb = $false
}
$resultPath = Join-Path $workDir "result-$stamp.json"
$result | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $resultPath -Encoding utf8

Write-Host ''
if ($completedNormally) {
    Write-Host "YAFU exited with code $exitCode." -ForegroundColor Green
}
else {
    Write-Warning 'Overall time limit reached. The YAFU process tree was stopped; preserve the work directory and use -Resume next time.'
}
Write-Host "Elapsed: $($result.elapsed_seconds) seconds"
Write-Host "YAFU log: $yafuLogPath"
Write-Host "Factor output: $factorPath"
Write-Host "Unfactored output: $unfactoredPath"
Write-Host "Result: $resultPath"
Write-Host 'Nothing was submitted to FactorDB.' -ForegroundColor Cyan
 }
)
if ($stateFiles.Count -gt 0 -and -not $Resume) {
    throw 'YAFU state already exists. Use -Resume to continue, or use a clean work directory.'
}
if ($Resume -and $stateFiles.Count -eq 0) {
    throw 'Resume requested but no recognized YAFU state exists.'
}

$inputPath = Join-Path $workDir 'cofactor.txt'
[IO.File]::WriteAllText($inputPath, $number + [Environment]::NewLine, [Text.Encoding]::ASCII)

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$stdoutPath = Join-Path $workDir "stdout-$stamp.log"
$stderrPath = Join-Path $workDir "stderr-$stamp.log"
$yafuLogPath = Join-Path $workDir "yafu-$stamp.log"
$factorPath = Join-Path $workDir "factors-$stamp.txt"
$unfactoredPath = Join-Path $workDir "unfactored-$stamp.txt"

$expressionArgument = '"factor(' + $number + ')"'
$gnfsArgument = '"' + $gnfsDir.TrimEnd('\','/') + '/"'
$logArgument = '"' + $yafuLogPath + '"'
$factorArgument = '"' + $factorPath + '"'
$unfactoredArgument = '"' + $unfactoredPath + '"'

$arguments = @(
    $expressionArgument
    '-threads'
    "$Threads"
    '-ggnfs_dir'
    $gnfsArgument
    '-ggnfsT'
    "$NfsRuntimeSeconds"
    '-logfile'
    $logArgument
    '-session'
    '"session.log"'
    '-of'
    $factorArgument
    '-ou'
    $unfactoredArgument
    '-no_expr'
    '-v'
)
if ($SkipEcm) { $arguments += '-noecm' }
if ($Resume) { $arguments += '-R' }
$argumentLine = $arguments -join ' '

$job = [PSCustomObject]@{
    bell_expression = $BellExpression
    factor_id = [string]$candidate.cofactor_fid
    digits = $number.Length
    cpu = 'AMD Ryzen 9 5900HX (Zen 3)'
    threads = $Threads
    max_runtime_seconds = $MaxRuntimeSeconds
    nfs_runtime_seconds = $NfsRuntimeSeconds
    skip_yafu_ecm = [bool]$SkipEcm
    resume = [bool]$Resume
    arguments = $argumentLine
    working_directory = $workDir
    started_at = (Get-Date).ToString('o')
}
$jobPath = Join-Path $workDir "job-$stamp.json"
$job | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $jobPath -Encoding utf8

Write-Host "Target: $BellExpression ($($number.Length) digits)" -ForegroundColor Cyan
Write-Host "Threads: $Threads; NFS cap: $NfsRuntimeSeconds s; overall cap: $MaxRuntimeSeconds s"
Write-Host "Working directory: $workDir"
Write-Host 'Starting bounded YAFU factor() run...'

$timer = [Diagnostics.Stopwatch]::StartNew()
$process = Start-Process -FilePath $yafuExe -ArgumentList $argumentLine -WorkingDirectory $workDir -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru

$completedNormally = $process.WaitForExit($MaxRuntimeSeconds * 1000)
if (-not $completedNormally) {
    try {
        $process.Kill($true)
        $process.WaitForExit()
    }
    catch {
        Write-Warning "Could not terminate all YAFU child processes cleanly: $_"
    }
}
$timer.Stop()

$exitCode = $null
try { $exitCode = $process.ExitCode } catch {}

$result = [PSCustomObject]@{
    bell_expression = $BellExpression
    factor_id = [string]$candidate.cofactor_fid
    input_digits = $number.Length
    threads = $Threads
    nfs_runtime_seconds = $NfsRuntimeSeconds
    max_runtime_seconds = $MaxRuntimeSeconds
    completed_normally = $completedNormally
    exit_code = $exitCode
    elapsed_seconds = [math]::Round($timer.Elapsed.TotalSeconds, 3)
    stdout = $stdoutPath
    stderr = $stderrPath
    yafu_log = $yafuLogPath
    factor_output = $factorPath
    unfactored_output = $unfactoredPath
    work_directory = $workDir
    completed_at = (Get-Date).ToString('o')
    submitted_to_factordb = $false
}
$resultPath = Join-Path $workDir "result-$stamp.json"
$result | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $resultPath -Encoding utf8

Write-Host ''
if ($completedNormally) {
    Write-Host "YAFU exited with code $exitCode." -ForegroundColor Green
}
else {
    Write-Warning 'Overall time limit reached. The YAFU process tree was stopped; preserve the work directory and use -Resume next time.'
}
Write-Host "Elapsed: $($result.elapsed_seconds) seconds"
Write-Host "YAFU log: $yafuLogPath"
Write-Host "Factor output: $factorPath"
Write-Host "Unfactored output: $unfactoredPath"
Write-Host "Result: $resultPath"
Write-Host 'Nothing was submitted to FactorDB.' -ForegroundColor Cyan
