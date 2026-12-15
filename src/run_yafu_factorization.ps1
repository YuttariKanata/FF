[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateRange(0, 1000000)]
    [int]$BellIndex = 131,

    [string]$QueuePath = '',

    [ValidateRange(1, 16)]
    [int]$Threads = 8,

    [ValidateRange(60, 604800)]
    [int]$NfsSeconds = 1800,

    [ValidateSet('none', 'noecm', 'light', 'normal', 'deep', 'custom', 'bayesian')]
    [string]$Plan = 'light'
)

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$dataDir = Join-Path $root 'data'
$resultsDir = Join-Path $root 'results'
$yafuExe = Join-Path $root 'tools\yafu\yafu-windows-avx2.exe'
$yafuIni = Join-Path $root 'yafu.ini'
$gnfsDir = Join-Path $root 'tools\yafu\gnfs'

foreach ($path in @($yafuExe, $yafuIni)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required YAFU file not found: $path"
    }
}

if (-not (Test-Path -LiteralPath $gnfsDir -PathType Container)) {
    throw "GGNFS directory not found: $gnfsDir"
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
    throw "$expression has no verified parent product."
}

if ([string]$candidate.cofactor_status -ne 'C') {
    throw "$expression cofactor status is not C. Refresh the queue."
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

# Read-only current-state check.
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
    $response = Invoke-RestMethod -Uri 'https://factordb.com/rpc' -Method Post -UserAgent 'FF-BellFactor/0.5 (PowerShell 7)' -ContentType 'application/json' -Body $body -TimeoutSec 60
}
catch {
    $statusCode = 0
    try { $statusCode = [int]$_.Exception.Response.StatusCode } catch { $statusCode = 0 }
    if ($statusCode -eq 429) {
        throw 'FactorDB returned HTTP 429. No YAFU job was started; wait before retrying.'
    }
    throw
}

if ($null -ne $response.error) {
    throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
}

$record = $response.result

if ($null -eq $record) {
    throw 'FactorDB returned no result.'
}

if ([string]$record.status -ne 'C') {
    throw "FactorDB status is now $($record.status), not C. Refresh the queue."
}

if ([int]$record.digits -ne $number.Length) {
    throw 'FactorDB digit count differs from the queued value.'
}

if ([string]::IsNullOrWhiteSpace([string]$record.decimal) -or [string]$record.decimal -cne $number) {
    throw 'FactorDB decimal does not match the verified queue value.'
}

$projects = @()
if ($null -ne $record.projects) {
    $projects = @($record.projects | Where-Object { $null -ne $_ })
}
if ($projects.Count -gt 0) {
    $names = @($projects | ForEach-Object { if ($_.name) { [string]$_.name } else { '(unnamed)' } }) -join ', '
    throw "FactorDB lists project management for this number: $names. Check reservation rules first."
}

$snfsPolys = @()
if ($null -ne $record.snfs -and $null -ne $record.snfs.polys) {
    $snfsPolys = @($record.snfs.polys)
}
if ($snfsPolys.Count -gt 0) {
    throw 'FactorDB has an SNFS polynomial for this cofactor. Use a dedicated SNFS job instead of this generic factor() runner.'
}

$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $hashBytes = $sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($number))
}
finally {
    $sha.Dispose()
}

$hash = ([Convert]::ToHexString($hashBytes)).ToLowerInvariant()
$bellDir = Join-Path $resultsDir "B$BellIndex"
$runDir = Join-Path $bellDir ("yafu-" + $hash.Substring(0, 16))
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

$metadataPath = Join-Path $runDir 'run.json'
$inputPath = Join-Path $runDir 'input.txt'
$logPath = Join-Path $runDir 'yafu.log'

if (Test-Path -LiteralPath $metadataPath -PathType Leaf) {
    $old = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -Depth 50
    if ([string]$old.cofactor_decimal -cne $number) {
        throw "Existing YAFU work directory refers to a different integer: $runDir"
    }
}
else {
    $existingFiles = @(Get-ChildItem -LiteralPath $runDir -Force -File)
    if ($existingFiles.Count -gt 0) {
        throw "Work directory is nonempty but has no run.json. Inspect it manually: $runDir"
    }
}

# Copy the CPU-specific tune_info into the isolated work directory.
$baseIni = Get-Content -LiteralPath $yafuIni -Raw
$gnfsPathForIni = $gnfsDir.TrimEnd([char]'\', [char]'/') + '\'
$localIni = $baseIni.TrimEnd() + [Environment]::NewLine +
    "threads=$Threads" + [Environment]::NewLine +
    "ggnfs_dir=$gnfsPathForIni" + [Environment]::NewLine

[IO.File]::WriteAllText(
    (Join-Path $runDir 'yafu.ini'),
    $localIni,
    [Text.UTF8Encoding]::new($false)
)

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
    yafu_executable       = $yafuExe
    yafu_ini_source       = $yafuIni
    ggnfs_directory       = $gnfsDir
    threads               = $Threads
    plan                  = $Plan
    nfs_timeout_seconds   = $NfsSeconds
    run_directory         = $runDir
    prepared_at           = (Get-Date).ToString('o')
    started_at            = $null
    finished_at           = $null
    exit_code             = $null
}

$metadata | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $metadataPath -Encoding utf8

$gnfsPathForCli = $gnfsDir.TrimEnd([char]'\', [char]'/') + '\'
$arguments = @(
    "factor($number)",
    '-threads', [string]$Threads,
    '-plan', $Plan,
    '-ggnfs_dir', $gnfsPathForCli,
    '-ggnfsT', [string]$NfsSeconds,
    '-one',
    '-op', 'primes.txt',
    '-of', 'factorization.txt',
    '-ou', 'unfactored.txt',
    '-no_expr',
    '-v'
)

Write-Host "Target:       $expression cofactor" -ForegroundColor Cyan
Write-Host "Digits:       $($number.Length)"
Write-Host "FactorDB ID:  $($candidate.cofactor_fid)"
Write-Host "YAFU:         $yafuExe"
Write-Host "Threads:      $Threads"
Write-Host "Plan:         $Plan"
Write-Host "NFS timeout:  $NfsSeconds seconds (NFS phase only)"
Write-Host "Work dir:     $runDir"
Write-Host 'The NFS timeout is not a wall-clock limit for the entire factor() run.'

if ($PSCmdlet.ShouldProcess("$expression residual ($($number.Length) digits)", "Run YAFU factor() with $Threads threads and NFS-phase timeout $NfsSeconds seconds")) {
    $metadata.state = 'running'
    $metadata.started_at = (Get-Date).ToString('o')
    $metadata | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $metadataPath -Encoding utf8

    $previousLocation = Get-Location
    $exitCode = $null

    try {
        Set-Location -LiteralPath $runDir
        & $yafuExe @arguments 2>&1 | Tee-Object -FilePath $logPath -Append
        $exitCode = $LASTEXITCODE
    }
    finally {
        Set-Location -LiteralPath $previousLocation
        $metadata.state = 'finished'
        $metadata.finished_at = (Get-Date).ToString('o')
        $metadata.exit_code = $exitCode
        $metadata | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $metadataPath -Encoding utf8
    }

    Write-Host ''
    Write-Host "YAFU exit code: $exitCode"
    Write-Host "Log:            $logPath"
    Write-Host "Factors:        $(Join-Path $runDir 'factorization.txt')"
    Write-Host "Unfactored:     $(Join-Path $runDir 'unfactored.txt')"
    Write-Host 'No factors were submitted to FactorDB.'
}
