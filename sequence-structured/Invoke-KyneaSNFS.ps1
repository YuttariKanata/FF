[CmdletBinding()]
param(
    [string]$FamilyJson = '',
    [ValidatePattern('^[A-Za-z0-9_-]{1,32}    [ValidateSet('SNFS', 'GNFS')]
    [string]$Mode = 'SNFS',
    [ValidateRange(1, 16)]
    [int]$Threads = 8,
    [ValidateRange(60, 86400)]
    [int]$NfsRuntimeSeconds = 3600,
    [ValidateRange(120, 90000)]
    [int]$MaxRuntimeSeconds = 3900,
    [ValidateRange(1, 10000)]
    [int]$TestSieveDigits = 100,
    [ValidateRange(4, 8)]
    [int]$Degree = 4,
    [switch]$AutoDegree,
    [switch]$SkipFactorDbCheck,
    [switch]$PrepareOnly,
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $PSScriptRoot 'KyneaStructure.psm1') -Force

if ($env:FF_ROOT) {
    $configuredRoot = [IO.Path]::GetFullPath($env:FF_ROOT)
    if (-not [string]::Equals(
        $configuredRoot.TrimEnd('\', '/'),
        $repoRoot.TrimEnd('\', '/'),
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "FF_ROOT mismatch. Run .\src\set_ff_environment.ps1 from this repository."
    }
}

if ($MaxRuntimeSeconds -lt ($NfsRuntimeSeconds + 60)) {
    throw 'MaxRuntimeSeconds must be at least NfsRuntimeSeconds + 60.'
}

if ([string]::IsNullOrWhiteSpace($FamilyJson)) {
    $familyDirectory = Join-Path $repoRoot 'results\sequence-frontier'
    $latest = Get-ChildItem -LiteralPath $familyDirectory -Filter 'family-2_n_1_2-2-244-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $latest) {
        throw "No Kynea K244 family JSON found in $familyDirectory. Run Get-FamilyMembers.ps1 first."
    }
    $FamilyJson = $latest.FullName
}
$FamilyJson = (Resolve-Path -LiteralPath $FamilyJson).Path

$target = Get-KyneaFamilyRecord -Path $FamilyJson
if ($target.index -ne 244) {
    throw "This runner is intentionally pinned to K244; received K$($target.index)."
}

Write-Host 'Kynea structure verification passed.' -ForegroundColor Green
Write-Host "K_$($target.index): $($target.member_digits) digits"
Write-Host "Known prime factors: $($target.known_factor_count)"
Write-Host "Remaining cofactor:  $($target.cofactor_digits) digits"
Write-Host "FactorDB cofactor ID: $($target.cofactor_fid)"
Write-Host "Polynomial:          $($target.polynomial)"
Write-Host "Root:                2^$($target.root_exponent) = $($target.root)"
Write-Host "C mod 8:             $($target.cofactor_residue_mod_8)"
Write-Host 'Exact product and f(root) mod C checks passed.'

function Test-FactorDbReservation {
    param(
        [Parameter(Mandatory)]
        [string]$FactorId,

        [Parameter(Mandatory)]
        [string]$ExpectedDecimal
    )

    $headers = @{}
    $token = [Environment]::GetEnvironmentVariable(
        'FF_FACTORDB_API_TOKEN',
        [EnvironmentVariableTarget]::Process
    )
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $headers['X-Fdb-User-Token'] = $token
    }

    $request = @{
        jsonrpc = '2.0'
        id = 1
        method = 'get_number'
        params = @{
            target = @{ id = [long]::Parse($FactorId, [Globalization.CultureInfo]::InvariantCulture) }
            detail = 1
            decimal = $true
        }
    }
    $body = $request | ConvertTo-Json -Depth 20 -Compress

    Start-Sleep -Milliseconds 700
    $invokeParams = @{
        Uri = 'https://factordb.com/rpc'
        Method = 'Post'
        ContentType = 'application/json'
        UserAgent = 'FF-SequenceStructured/0.1 (+https://github.com/YuttariKanata/FF)'
        TimeoutSec = 60
        Headers = $headers
        HttpVersion = [Version]'1.1'
        DisableKeepAlive = $true
        Body = $body
    }
    try {
        $response = Invoke-RestMethod @invokeParams
    }
    catch {
        $statusCode = $null
        try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
        if ($statusCode -eq 429) {
            throw 'FactorDB returned HTTP 429. Stop requests and retry later; no factorization was started.'
        }
        throw
    }

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }

    $record = $response.result
    if ($null -eq $record) {
        throw 'FactorDB returned no number record.'
    }
    if ([string]$record.status -ne 'C') {
        throw "The cofactor is no longer status C (current status: $($record.status)). Refresh the family JSON."
    }
    if ([string]$record.decimal -ne $ExpectedDecimal) {
        throw 'The current FactorDB decimal value differs from the verified family JSON.'
    }
    if ([int]$record.digits -ne $ExpectedDecimal.Length) {
        throw 'The current FactorDB digit count differs from the verified family JSON.'
    }

    $projects = @($record.projects | Where-Object { $null -ne $_ })
    $reservedProjects = @(
        foreach ($project in $projects) {
            $reservation = $project.reservations
            if ($null -ne $reservation) {
                $reservationText = (@($reservation) | ForEach-Object { [string]$_ }) -join ','
                if (-not [string]::IsNullOrWhiteSpace($reservationText) -and
                    $reservationText -notmatch '^(?i:false|0|null)$') {
                    $project
                }
            }
        }
    )

    if ($reservedProjects.Count -gt 0) {
        $names = ($reservedProjects | ForEach-Object { [string]$_.name }) -join ', '
        throw "A reservation-managed FactorDB project exists ($names). No factorization was started."
    }

    if ($projects.Count -gt 0) {
        Write-Warning 'FactorDB project metadata exists; inspect the displayed projects before a long run.'
        $projects | ForEach-Object {
            Write-Host ("  {0}  {1}" -f [string]$_.name, [string]$_.url)
        }
    }
    else {
        Write-Host 'FactorDB reservation check: no project metadata returned.' -ForegroundColor Green
    }
}

if (-not $SkipFactorDbCheck) {
    Test-FactorDbReservation -FactorId $target.cofactor_fid -ExpectedDecimal $target.cofactor_decimal
}
else {
    Write-Warning 'FactorDB status/reservation check skipped by request.'
}

$yafuExe = if ($env:FF_YAFU_EXE) {
    [IO.Path]::GetFullPath($env:FF_YAFU_EXE)
}
else {
    Join-Path $repoRoot 'tools\yafu\yafu-windows-avx2.exe'
}
$gnfsDir = if ($env:FF_GNFS_DIR) {
    [IO.Path]::GetFullPath($env:FF_GNFS_DIR)
}
else {
    Join-Path $repoRoot 'tools\yafu\gnfs'
}
$yafuIni = if ($env:FF_YAFU_INI) {
    [IO.Path]::GetFullPath($env:FF_YAFU_INI)
}
else {
    Join-Path $repoRoot 'yafu.ini'
}
$resultsDir = if ($env:FF_RESULTS_DIR) {
    [IO.Path]::GetFullPath($env:FF_RESULTS_DIR)
}
else {
    Join-Path $repoRoot 'results'
}

foreach ($path in @($yafuExe, $yafuIni)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required YAFU file missing: $path"
    }
}
if (-not (Test-Path -LiteralPath (Join-Path $gnfsDir 'gnfs-lasieve4I11e.exe') -PathType Leaf)) {
    throw "GNFS sieve binary missing under $gnfsDir"
}

$workDir = Join-Path (Join-Path (Join-Path $resultsDir 'sequence-structured') "Kynea-$($target.index)\$Mode") $RunLabel
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

$workIni = Join-Path $workDir 'yafu.ini'
if (-not (Test-Path -LiteralPath $workIni -PathType Leaf)) {
    Copy-Item -LiteralPath $yafuIni -Destination $workIni
}

$stateNames = @('msieve.dat', 'siqs.dat', 'nfs.dat', 'ggnfs.job', 'nfs.job')
$stateFiles = @(
    foreach ($name in $stateNames) {
        $path = Join-Path $workDir $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { $path }
    }
)
if ($stateFiles.Count -gt 0 -and -not $Resume) {
    throw "YAFU state already exists in $workDir. Use -Resume to continue, or preserve it and choose a fresh workspace."
}
if ($Resume -and $stateFiles.Count -eq 0) {
    throw "Resume requested, but no recognized YAFU state exists in $workDir."
}

if ($Mode -eq 'SNFS') {
    $command = "snfs(2^488+2^245-1, $($target.cofactor_decimal))"
}
else {
    $command = "nfs($($target.cofactor_decimal))"
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$stdoutPath = Join-Path $workDir "stdout-$stamp.log"
$stderrPath = Join-Path $workDir "stderr-$stamp.log"
$yafuLogPath = Join-Path $workDir "yafu-$stamp.log"
$resultPath = Join-Path $workDir "result-$stamp.json"

$arguments = [System.Collections.Generic.List[string]]::new()
$arguments.Add($command)
$arguments.Add('-threads')
$arguments.Add([string]$Threads)
$arguments.Add('-ggnfs_dir')
$arguments.Add(([IO.Path]::GetFullPath($gnfsDir).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar))
$arguments.Add('-ggnfsT')
$arguments.Add([string]$NfsRuntimeSeconds)
$arguments.Add('-logfile')
$arguments.Add($yafuLogPath)
$arguments.Add('-v')

if ($Mode -eq 'SNFS') {
    $arguments.Add('-testsieve')
    $arguments.Add([string]$TestSieveDigits)
    if (-not $AutoDegree) {
        $arguments.Add('-degree')
        $arguments.Add([string]$Degree)
    }
}
if ($Mode -eq 'GNFS') { $arguments.Add('-gnfs') }
if ($Resume) { $arguments.Add('-R') }

$manifest = [PSCustomObject][ordered]@{
    target_expression       = $target.expression
    index                   = $target.index
    parent_digits           = $target.member_digits
    parent_decimal          = $target.member_decimal
    cofactor_fid            = $target.cofactor_fid
    cofactor_digits         = $target.cofactor_digits
    cofactor_decimal        = $target.cofactor_decimal
    mode                    = $Mode
    polynomial              = $target.polynomial
    polynomial_coefficients = @($target.polynomial_coefficients)
    degree                  = $target.polynomial_degree
    root                    = $target.root
    root_exponent           = $target.root_exponent
    threads                 = $Threads
    nfs_runtime_seconds     = $NfsRuntimeSeconds
    max_runtime_seconds     = $MaxRuntimeSeconds
    test_sieve_digits       = if ($Mode -eq 'SNFS') { $TestSieveDigits } else { $null }
    forced_degree           = if (($Mode -eq 'SNFS') -and (-not $AutoDegree)) { $Degree } else { $null }
    command                 = $command
    arguments               = @($arguments.ToArray())
    working_directory       = $workDir
    created_at              = (Get-Date).ToString('o')
    submitted_to_factordb   = $false
}
$manifestPath = Join-Path $workDir "job-$stamp.json"
$manifest | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $manifestPath -Encoding utf8

Write-Host ''
Write-Host "Mode:         $Mode"
Write-Host "YAFU command: $command"
Write-Host "Threads:      $Threads"
Write-Host "NFS cap:      $NfsRuntimeSeconds seconds"
Write-Host "Workspace:    $workDir"
if ($Mode -eq 'SNFS') {
    Write-Host "SNFS degree:  $(if ($AutoDegree) { 'automatic' } else { $Degree })"
    Write-Host "Test sieve:   enabled above $TestSieveDigits digits"
}
if ($PrepareOnly) {
    Write-Host 'PrepareOnly: no YAFU process was started.'
    Write-Host "Manifest:     $manifestPath"
    return
}

$processInfo = [System.Diagnostics.ProcessStartInfo]::new()
$processInfo.FileName = $yafuExe
$processInfo.WorkingDirectory = $workDir
$processInfo.UseShellExecute = $false
$processInfo.CreateNoWindow = $true
$processInfo.RedirectStandardOutput = $true
$processInfo.RedirectStandardError = $true

foreach ($argument in $arguments) {
    $processInfo.ArgumentList.Add($argument)
}

$process = [System.Diagnostics.Process]::new()
$process.StartInfo = $processInfo
$timer = [Diagnostics.Stopwatch]::StartNew()

if (-not $process.Start()) {
    throw 'Could not start YAFU.'
}

$stdoutTask = $process.StandardOutput.ReadToEndAsync()
$stderrTask = $process.StandardError.ReadToEndAsync()
$completedNormally = $process.WaitForExit($MaxRuntimeSeconds * 1000)

if (-not $completedNormally) {
    Write-Warning 'The outer runtime limit was reached; terminating the YAFU process tree.'
    try {
        $process.Kill($true)
        $process.WaitForExit()
    }
    catch {
        Write-Warning "Could not terminate the YAFU process tree cleanly: $_"
    }
}
else {
    $process.WaitForExit()
}

$timer.Stop()
$stdout = $stdoutTask.GetAwaiter().GetResult()
$stderr = $stderrTask.GetAwaiter().GetResult()
[IO.File]::WriteAllText($stdoutPath, $stdout, [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText($stderrPath, $stderr, [Text.UTF8Encoding]::new($false))

$exitCode = $null
try { $exitCode = $process.ExitCode } catch {}

$result = [PSCustomObject][ordered]@{
    target_expression     = $target.expression
    index                 = $target.index
    cofactor_fid          = $target.cofactor_fid
    cofactor_digits       = $target.cofactor_digits
    mode                  = $Mode
    completed_normally    = $completedNormally
    exit_code             = $exitCode
    elapsed_seconds       = [math]::Round($timer.Elapsed.TotalSeconds, 3)
    stdout                = $stdoutPath
    stderr                = $stderrPath
    yafu_log              = $yafuLogPath
    manifest              = $manifestPath
    working_directory     = $workDir
    completed_at          = (Get-Date).ToString('o')
    submitted_to_factordb = $false
}
$result | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $resultPath -Encoding utf8

Write-Host ''
if ($completedNormally) {
    Write-Host "YAFU exited with code $exitCode." -ForegroundColor Green
}
else {
    Write-Warning 'Runtime cap reached. Inspect the saved state before resuming; forced termination may prevent a clean checkpoint.'
}
Write-Host "Elapsed:       $($result.elapsed_seconds) seconds"
Write-Host "YAFU log:      $yafuLogPath"
Write-Host "Result:        $resultPath"
Write-Host 'No factors were submitted to FactorDB.' -ForegroundColor Cyan
)]
    [string]$RunLabel = 'default',
    [ValidateSet('SNFS', 'GNFS')]
    [string]$Mode = 'SNFS',
    [ValidateRange(1, 16)]
    [int]$Threads = 8,
    [ValidateRange(60, 86400)]
    [int]$NfsRuntimeSeconds = 3600,
    [ValidateRange(120, 90000)]
    [int]$MaxRuntimeSeconds = 3900,
    [ValidateRange(1, 10000)]
    [int]$TestSieveDigits = 100,
    [ValidateRange(4, 8)]
    [int]$Degree = 4,
    [switch]$AutoDegree,
    [switch]$SkipFactorDbCheck,
    [switch]$PrepareOnly,
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $PSScriptRoot 'KyneaStructure.psm1') -Force

if ($env:FF_ROOT) {
    $configuredRoot = [IO.Path]::GetFullPath($env:FF_ROOT)
    if (-not [string]::Equals(
        $configuredRoot.TrimEnd('\', '/'),
        $repoRoot.TrimEnd('\', '/'),
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "FF_ROOT mismatch. Run .\src\set_ff_environment.ps1 from this repository."
    }
}

if ($MaxRuntimeSeconds -lt ($NfsRuntimeSeconds + 60)) {
    throw 'MaxRuntimeSeconds must be at least NfsRuntimeSeconds + 60.'
}

if ([string]::IsNullOrWhiteSpace($FamilyJson)) {
    $familyDirectory = Join-Path $repoRoot 'results\sequence-frontier'
    $latest = Get-ChildItem -LiteralPath $familyDirectory -Filter 'family-2_n_1_2-2-244-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $latest) {
        throw "No Kynea K244 family JSON found in $familyDirectory. Run Get-FamilyMembers.ps1 first."
    }
    $FamilyJson = $latest.FullName
}
$FamilyJson = (Resolve-Path -LiteralPath $FamilyJson).Path

$target = Get-KyneaFamilyRecord -Path $FamilyJson
if ($target.index -ne 244) {
    throw "This runner is intentionally pinned to K244; received K$($target.index)."
}

Write-Host 'Kynea structure verification passed.' -ForegroundColor Green
Write-Host "K_$($target.index): $($target.member_digits) digits"
Write-Host "Known prime factors: $($target.known_factor_count)"
Write-Host "Remaining cofactor:  $($target.cofactor_digits) digits"
Write-Host "FactorDB cofactor ID: $($target.cofactor_fid)"
Write-Host "Polynomial:          $($target.polynomial)"
Write-Host "Root:                2^$($target.root_exponent) = $($target.root)"
Write-Host "C mod 8:             $($target.cofactor_residue_mod_8)"
Write-Host 'Exact product and f(root) mod C checks passed.'

function Test-FactorDbReservation {
    param(
        [Parameter(Mandatory)]
        [string]$FactorId,

        [Parameter(Mandatory)]
        [string]$ExpectedDecimal
    )

    $headers = @{}
    $token = [Environment]::GetEnvironmentVariable(
        'FF_FACTORDB_API_TOKEN',
        [EnvironmentVariableTarget]::Process
    )
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $headers['X-Fdb-User-Token'] = $token
    }

    $request = @{
        jsonrpc = '2.0'
        id = 1
        method = 'get_number'
        params = @{
            target = @{ id = [long]::Parse($FactorId, [Globalization.CultureInfo]::InvariantCulture) }
            detail = 1
            decimal = $true
        }
    }
    $body = $request | ConvertTo-Json -Depth 20 -Compress

    Start-Sleep -Milliseconds 700
    $invokeParams = @{
        Uri = 'https://factordb.com/rpc'
        Method = 'Post'
        ContentType = 'application/json'
        UserAgent = 'FF-SequenceStructured/0.1 (+https://github.com/YuttariKanata/FF)'
        TimeoutSec = 60
        Headers = $headers
        HttpVersion = [Version]'1.1'
        DisableKeepAlive = $true
        Body = $body
    }
    try {
        $response = Invoke-RestMethod @invokeParams
    }
    catch {
        $statusCode = $null
        try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
        if ($statusCode -eq 429) {
            throw 'FactorDB returned HTTP 429. Stop requests and retry later; no factorization was started.'
        }
        throw
    }

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }

    $record = $response.result
    if ($null -eq $record) {
        throw 'FactorDB returned no number record.'
    }
    if ([string]$record.status -ne 'C') {
        throw "The cofactor is no longer status C (current status: $($record.status)). Refresh the family JSON."
    }
    if ([string]$record.decimal -ne $ExpectedDecimal) {
        throw 'The current FactorDB decimal value differs from the verified family JSON.'
    }
    if ([int]$record.digits -ne $ExpectedDecimal.Length) {
        throw 'The current FactorDB digit count differs from the verified family JSON.'
    }

    $projects = @($record.projects | Where-Object { $null -ne $_ })
    $reservedProjects = @(
        foreach ($project in $projects) {
            $reservation = $project.reservations
            if ($null -ne $reservation) {
                $reservationText = (@($reservation) | ForEach-Object { [string]$_ }) -join ','
                if (-not [string]::IsNullOrWhiteSpace($reservationText) -and
                    $reservationText -notmatch '^(?i:false|0|null)$') {
                    $project
                }
            }
        }
    )

    if ($reservedProjects.Count -gt 0) {
        $names = ($reservedProjects | ForEach-Object { [string]$_.name }) -join ', '
        throw "A reservation-managed FactorDB project exists ($names). No factorization was started."
    }

    if ($projects.Count -gt 0) {
        Write-Warning 'FactorDB project metadata exists; inspect the displayed projects before a long run.'
        $projects | ForEach-Object {
            Write-Host ("  {0}  {1}" -f [string]$_.name, [string]$_.url)
        }
    }
    else {
        Write-Host 'FactorDB reservation check: no project metadata returned.' -ForegroundColor Green
    }
}

if (-not $SkipFactorDbCheck) {
    Test-FactorDbReservation -FactorId $target.cofactor_fid -ExpectedDecimal $target.cofactor_decimal
}
else {
    Write-Warning 'FactorDB status/reservation check skipped by request.'
}

$yafuExe = if ($env:FF_YAFU_EXE) {
    [IO.Path]::GetFullPath($env:FF_YAFU_EXE)
}
else {
    Join-Path $repoRoot 'tools\yafu\yafu-windows-avx2.exe'
}
$gnfsDir = if ($env:FF_GNFS_DIR) {
    [IO.Path]::GetFullPath($env:FF_GNFS_DIR)
}
else {
    Join-Path $repoRoot 'tools\yafu\gnfs'
}
$yafuIni = if ($env:FF_YAFU_INI) {
    [IO.Path]::GetFullPath($env:FF_YAFU_INI)
}
else {
    Join-Path $repoRoot 'yafu.ini'
}
$resultsDir = if ($env:FF_RESULTS_DIR) {
    [IO.Path]::GetFullPath($env:FF_RESULTS_DIR)
}
else {
    Join-Path $repoRoot 'results'
}

foreach ($path in @($yafuExe, $yafuIni)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required YAFU file missing: $path"
    }
}
if (-not (Test-Path -LiteralPath (Join-Path $gnfsDir 'gnfs-lasieve4I11e.exe') -PathType Leaf)) {
    throw "GNFS sieve binary missing under $gnfsDir"
}

$workDir = Join-Path (Join-Path $resultsDir 'sequence-structured') "Kynea-$($target.index)\$Mode"
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

$workIni = Join-Path $workDir 'yafu.ini'
if (-not (Test-Path -LiteralPath $workIni -PathType Leaf)) {
    Copy-Item -LiteralPath $yafuIni -Destination $workIni
}

$stateNames = @('msieve.dat', 'siqs.dat', 'nfs.dat', 'ggnfs.job', 'nfs.job')
$stateFiles = @(
    foreach ($name in $stateNames) {
        $path = Join-Path $workDir $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { $path }
    }
)
if ($stateFiles.Count -gt 0 -and -not $Resume) {
    throw "YAFU state already exists in $workDir. Use -Resume to continue, or preserve it and choose a fresh workspace."
}
if ($Resume -and $stateFiles.Count -eq 0) {
    throw "Resume requested, but no recognized YAFU state exists in $workDir."
}

if ($Mode -eq 'SNFS') {
    $command = "snfs(2^488+2^245-1, $($target.cofactor_decimal))"
}
else {
    $command = "nfs($($target.cofactor_decimal))"
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$stdoutPath = Join-Path $workDir "stdout-$stamp.log"
$stderrPath = Join-Path $workDir "stderr-$stamp.log"
$yafuLogPath = Join-Path $workDir "yafu-$stamp.log"
$resultPath = Join-Path $workDir "result-$stamp.json"

$arguments = [System.Collections.Generic.List[string]]::new()
$arguments.Add($command)
$arguments.Add('-threads')
$arguments.Add([string]$Threads)
$arguments.Add('-ggnfs_dir')
$arguments.Add(([IO.Path]::GetFullPath($gnfsDir).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar))
$arguments.Add('-ggnfsT')
$arguments.Add([string]$NfsRuntimeSeconds)
$arguments.Add('-logfile')
$arguments.Add($yafuLogPath)
$arguments.Add('-v')

if ($Mode -eq 'SNFS') {
    $arguments.Add('-testsieve')
    $arguments.Add([string]$TestSieveDigits)
    if (-not $AutoDegree) {
        $arguments.Add('-degree')
        $arguments.Add([string]$Degree)
    }
}
if ($Mode -eq 'GNFS') { $arguments.Add('-gnfs') }
if ($Resume) { $arguments.Add('-R') }

$manifest = [PSCustomObject][ordered]@{
    target_expression       = $target.expression
    index                   = $target.index
    parent_digits           = $target.member_digits
    parent_decimal          = $target.member_decimal
    cofactor_fid            = $target.cofactor_fid
    cofactor_digits         = $target.cofactor_digits
    cofactor_decimal        = $target.cofactor_decimal
    mode                    = $Mode
    polynomial              = $target.polynomial
    polynomial_coefficients = @($target.polynomial_coefficients)
    degree                  = $target.polynomial_degree
    root                    = $target.root
    root_exponent           = $target.root_exponent
    threads                 = $Threads
    nfs_runtime_seconds     = $NfsRuntimeSeconds
    max_runtime_seconds     = $MaxRuntimeSeconds
    test_sieve_digits       = if ($Mode -eq 'SNFS') { $TestSieveDigits } else { $null }
    forced_degree           = if (($Mode -eq 'SNFS') -and (-not $AutoDegree)) { $Degree } else { $null }
    command                 = $command
    arguments               = @($arguments.ToArray())
    working_directory       = $workDir
    created_at              = (Get-Date).ToString('o')
    submitted_to_factordb   = $false
}
$manifestPath = Join-Path $workDir "job-$stamp.json"
$manifest | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $manifestPath -Encoding utf8

Write-Host ''
Write-Host "Mode:         $Mode"
Write-Host "YAFU command: $command"
Write-Host "Threads:      $Threads"
Write-Host "NFS cap:      $NfsRuntimeSeconds seconds"
Write-Host "Workspace:    $workDir"
if ($Mode -eq 'SNFS') {
    Write-Host "SNFS degree:  $(if ($AutoDegree) { 'automatic' } else { $Degree })"
    Write-Host "Test sieve:   enabled above $TestSieveDigits digits"
}
if ($PrepareOnly) {
    Write-Host 'PrepareOnly: no YAFU process was started.'
    Write-Host "Manifest:     $manifestPath"
    return
}

$processInfo = [System.Diagnostics.ProcessStartInfo]::new()
$processInfo.FileName = $yafuExe
$processInfo.WorkingDirectory = $workDir
$processInfo.UseShellExecute = $false
$processInfo.CreateNoWindow = $true
$processInfo.RedirectStandardOutput = $true
$processInfo.RedirectStandardError = $true

foreach ($argument in $arguments) {
    $processInfo.ArgumentList.Add($argument)
}

$process = [System.Diagnostics.Process]::new()
$process.StartInfo = $processInfo
$timer = [Diagnostics.Stopwatch]::StartNew()

if (-not $process.Start()) {
    throw 'Could not start YAFU.'
}

$stdoutTask = $process.StandardOutput.ReadToEndAsync()
$stderrTask = $process.StandardError.ReadToEndAsync()
$completedNormally = $process.WaitForExit($MaxRuntimeSeconds * 1000)

if (-not $completedNormally) {
    Write-Warning 'The outer runtime limit was reached; terminating the YAFU process tree.'
    try {
        $process.Kill($true)
        $process.WaitForExit()
    }
    catch {
        Write-Warning "Could not terminate the YAFU process tree cleanly: $_"
    }
}
else {
    $process.WaitForExit()
}

$timer.Stop()
$stdout = $stdoutTask.GetAwaiter().GetResult()
$stderr = $stderrTask.GetAwaiter().GetResult()
[IO.File]::WriteAllText($stdoutPath, $stdout, [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText($stderrPath, $stderr, [Text.UTF8Encoding]::new($false))

$exitCode = $null
try { $exitCode = $process.ExitCode } catch {}

$result = [PSCustomObject][ordered]@{
    target_expression     = $target.expression
    index                 = $target.index
    cofactor_fid          = $target.cofactor_fid
    cofactor_digits       = $target.cofactor_digits
    mode                  = $Mode
    completed_normally    = $completedNormally
    exit_code             = $exitCode
    elapsed_seconds       = [math]::Round($timer.Elapsed.TotalSeconds, 3)
    stdout                = $stdoutPath
    stderr                = $stderrPath
    yafu_log              = $yafuLogPath
    manifest              = $manifestPath
    working_directory     = $workDir
    completed_at          = (Get-Date).ToString('o')
    submitted_to_factordb = $false
}
$result | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $resultPath -Encoding utf8

Write-Host ''
if ($completedNormally) {
    Write-Host "YAFU exited with code $exitCode." -ForegroundColor Green
}
else {
    Write-Warning 'Runtime cap reached. Inspect the saved state before resuming; forced termination may prevent a clean checkpoint.'
}
Write-Host "Elapsed:       $($result.elapsed_seconds) seconds"
Write-Host "YAFU log:      $yafuLogPath"
Write-Host "Result:        $resultPath"
Write-Host 'No factors were submitted to FactorDB.' -ForegroundColor Cyan
