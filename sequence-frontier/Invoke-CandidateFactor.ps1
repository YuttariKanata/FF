[CmdletBinding()]
param(
    [string]$InputCsv = '',

    [ValidateRange(1, 50000)]
    [int]$CandidateIndex = 1,

    [ValidateSet('GNFS', 'ECM')]
    [string]$Mode = 'GNFS',

    [ValidateRange(1, 16)]
    [int]$Threads = 8,

    [ValidateRange(60, 86400)]
    [int]$MaxRuntimeSeconds = 3600,

    [ValidateRange(60, 86400)]
    [int]$NfsRuntimeSeconds = 1800,

    [ValidateRange(1, 10000)]
    [int]$XoverDigits = 89,

    [ValidateRange(1000, 1000000000)]
    [int]$B1 = 250000,

    [ValidateRange(1, 10000)]
    [int]$Curves = 25,

    [switch]$SkipEcm,
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'

if ($Mode -eq 'ECM' -and $Resume) {
    throw 'Resume is currently supported only for YAFU GNFS runs.'
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

if ([string]::IsNullOrWhiteSpace($InputCsv)) {
    $candidateFile = Get-ChildItem (Join-Path $repoRoot 'results\sequence-frontier') -Filter 'number-candidates-*.csv' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $candidateFile) {
        throw 'No number-candidates CSV found. Run Get-NumberCandidates.ps1 first or pass -InputCsv.'
    }
    $InputCsv = $candidateFile.FullName
}
else {
    $InputCsv = (Resolve-Path -LiteralPath $InputCsv).Path
}

$rows = @(Import-Csv -LiteralPath $InputCsv)
if ($CandidateIndex -gt $rows.Count) {
    throw "CandidateIndex $CandidateIndex exceeds the $($rows.Count) rows in $InputCsv."
}

$candidate = $rows[$CandidateIndex - 1]
if ([string]$candidate.table -notin @('C', 'U')) {
    throw "Candidate $CandidateIndex has unsupported table '$($candidate.table)'. This runner accepts C and U entries."
}

$number = [string]$candidate.number
$digits = [int]$candidate.digits
if ($number -notmatch '^[0-9]+$' -or $number.Length -ne $digits) {
    throw "Candidate $CandidateIndex has an invalid decimal value or digit count."
}

$resultsRoot = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$numberTag = $number.Substring(0, [math]::Min(12, $number.Length))
$targetTag = 'candidate-{0:D4}-{1}d-{2}' -f $CandidateIndex, $digits, $numberTag
$workDir = Join-Path (Join-Path $resultsRoot 'sequence-frontier\factorization') (Join-Path $targetTag $Mode)
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

$inputPath = Join-Path $workDir 'number.txt'
[IO.File]::WriteAllText($inputPath, $number + [Environment]::NewLine, [Text.Encoding]::ASCII)

$manifestPath = Join-Path $workDir 'target.json'
$manifest = [PSCustomObject][ordered]@{
    source_csv     = $InputCsv
    candidate_index = $CandidateIndex
    table          = [string]$candidate.table
    digits         = $digits
    number         = $number
    mode           = $Mode
}
if (Test-Path -LiteralPath $manifestPath) {
    $oldManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ([string]$oldManifest.number -ne $number) {
        throw "Work directory belongs to a different integer: $workDir"
    }
}
else {
    $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $manifestPath -Encoding utf8
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$timer = [Diagnostics.Stopwatch]::StartNew()

if ($Mode -eq 'ECM') {
    $ecmExe = if ($env:FF_ECM_EXE) { $env:FF_ECM_EXE } else { Join-Path $repoRoot 'tools\gmpecm\ecm-zen3.exe' }
    if (-not (Test-Path -LiteralPath $ecmExe -PathType Leaf)) {
        throw "GMP-ECM executable not found: $ecmExe. Run .\src\set_ff_environment.ps1."
    }

    $stdoutPath = Join-Path $workDir "ecm-stdout-$stamp.log"
    $stderrPath = Join-Path $workDir "ecm-stderr-$stamp.log"
    $resultPath = Join-Path $workDir "ecm-result-$stamp.json"

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $ecmExe
    $startInfo.WorkingDirectory = $workDir
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    [void]$startInfo.ArgumentList.Add('-c')
    [void]$startInfo.ArgumentList.Add([string]$Curves)
    [void]$startInfo.ArgumentList.Add('-one')
    [void]$startInfo.ArgumentList.Add([string]$B1)

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    if (-not $process.Start()) {
        throw 'Could not start GMP-ECM.'
    }

    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.StandardInput.WriteLine($number)
    $process.StandardInput.Close()

    $completedNormally = $process.WaitForExit($MaxRuntimeSeconds * 1000)
    if (-not $completedNormally) {
        try {
            $process.Kill($true)
            $process.WaitForExit()
        }
        catch {
            Write-Warning "Could not terminate the complete GMP-ECM process tree: $_"
        }
    }

    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $exitCode = $null
    try { $exitCode = $process.ExitCode } catch {}
    $process.Dispose()

    [IO.File]::WriteAllText($stdoutPath, $stdout, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($stderrPath, $stderr, [Text.UTF8Encoding]::new($false))

    $factorMatches = [regex]::Matches(
        ($stdout + [Environment]::NewLine + $stderr),
        '(?im)Factor found in step \d+:\s*([0-9]+)'
    )

    $foundFactor = $null
    $cofactor = $null
    $verified = $false
    if ($factorMatches.Count -gt 0) {
        $whole = [System.Numerics.BigInteger]::Parse($number, [Globalization.CultureInfo]::InvariantCulture)

        foreach ($match in $factorMatches) {
            $candidateFactorText = $match.Groups[1].Value
            $candidateFactor = [System.Numerics.BigInteger]::Parse($candidateFactorText, [Globalization.CultureInfo]::InvariantCulture)

            if ($candidateFactor -le 1 -or $candidateFactor -ge $whole) {
                continue
            }

            $remainder = [System.Numerics.BigInteger]::Zero
            $candidateCofactor = [System.Numerics.BigInteger]::DivRem($whole, $candidateFactor, [ref]$remainder)
            if ($remainder.IsZero) {
                $foundFactor = $candidateFactorText
                $cofactor = $candidateCofactor.ToString([Globalization.CultureInfo]::InvariantCulture)
                $verified = $true
                break
            }

            throw "GMP-ECM printed a purported factor that does not divide the input: $candidateFactorText"
        }
    }

    $timer.Stop()
    $result = [PSCustomObject][ordered]@{
        schema_version     = 1
        mode               = 'ECM'
        digits             = $digits
        b1                 = $B1
        curves             = $Curves
        completed_normally = $completedNormally
        exit_code          = $exitCode
        elapsed_seconds    = [math]::Round($timer.Elapsed.TotalSeconds, 3)
        factor_found       = $verified
        factor             = $foundFactor
        cofactor           = $cofactor
        factor_verified    = $verified
        primality_proven   = $false
        stdout             = $stdoutPath
        stderr             = $stderrPath
        submitted_to_factordb = $false
    }
    $result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resultPath -Encoding utf8

    Write-Host "ECM target: $digits digits; B1=$B1; curves=$Curves"
    if ($verified) {
        Write-Host "Verified factor: $foundFactor" -ForegroundColor Green
        Write-Host "Co-factor: $cofactor"
    }
    elseif ($completedNormally) {
        Write-Host 'No nontrivial factor found in this ECM batch.' -ForegroundColor Yellow
    }
    else {
        Write-Warning 'ECM runtime limit reached.'
    }
    Write-Host "Elapsed: $($result.elapsed_seconds) s"
    Write-Host "Result: $resultPath"
    Write-Host 'FactorDB submission is handled by the parent sweep after local factor verification.'
    return
}

$yafuExe = if ($env:FF_YAFU_EXE) { $env:FF_YAFU_EXE } else { Join-Path $repoRoot 'tools\yafu\yafu-windows-avx2.exe' }
$gnfsDir = if ($env:FF_GNFS_DIR) { $env:FF_GNFS_DIR } else { Join-Path $repoRoot 'tools\yafu\gnfs' }
$yafuIni = if ($env:FF_YAFU_INI) { $env:FF_YAFU_INI } else { Join-Path $repoRoot 'yafu.ini' }

foreach ($requiredPath in @($yafuExe, $yafuIni, (Join-Path $gnfsDir 'gnfs-lasieve4I11e.exe'))) {
    if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
        throw "Required YAFU/GNFS file missing: $requiredPath"
    }
}

$workIni = Join-Path $workDir 'yafu.ini'
if (-not (Test-Path -LiteralPath $workIni -PathType Leaf)) {
    Copy-Item -LiteralPath $yafuIni -Destination $workIni
}

$stateFiles = @(
    Get-ChildItem -LiteralPath $workDir -File |
        Where-Object { $_.Name -match '^(msieve\.dat|siqs\.dat|nfs\.dat|ggnfs\.job|nfs\.job)$' }
)
if ($stateFiles.Count -gt 0 -and -not $Resume) {
    throw 'YAFU state already exists. Use -Resume to continue the same run.'
}
if ($Resume -and $stateFiles.Count -eq 0) {
    throw 'Resume requested but no recognized YAFU state exists.'
}

$stdoutPath = Join-Path $workDir "yafu-stdout-$stamp.log"
$stderrPath = Join-Path $workDir "yafu-stderr-$stamp.log"
$yafuLogPath = Join-Path $workDir "yafu-$stamp.log"
$factorPath = Join-Path $workDir "factors-$stamp.txt"
$unfactoredPath = Join-Path $workDir "unfactored-$stamp.txt"
$resultPath = Join-Path $workDir "yafu-result-$stamp.json"

$arguments = @(
    ('"factor(' + $number + ')"')
    '-threads'
    "$Threads"
    '-ggnfs_dir'
    ('"' + $gnfsDir.TrimEnd('\','/') + '/"')
    '-ggnfsT'
    "$NfsRuntimeSeconds"
    '-logfile'
    ('"' + $yafuLogPath + '"')
    '-session'
    '"session.log"'
    '-of'
    ('"' + $factorPath + '"')
    '-ou'
    ('"' + $unfactoredPath + '"')
    '-no_expr'
    '-xover'
    "$XoverDigits"
    '-gnfs'
    '-v'
)
if ($SkipEcm) { $arguments += '-noecm' }
if ($Resume) { $arguments += '-R' }
$argumentLine = $arguments -join ' '

$job = [PSCustomObject][ordered]@{
    candidate_index       = $CandidateIndex
    input_digits          = $digits
    mode                  = 'generic GNFS via YAFU factor()'
    xover_digits          = $XoverDigits
    threads               = $Threads
    nfs_runtime_seconds   = $NfsRuntimeSeconds
    max_runtime_seconds   = $MaxRuntimeSeconds
    skip_ecm_pretest      = [bool]$SkipEcm
    resume                = [bool]$Resume
    arguments             = $argumentLine
    working_directory     = $workDir
    started_at            = (Get-Date).ToString('o')
}
$jobPath = Join-Path $workDir "job-$stamp.json"
$job | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $jobPath -Encoding utf8

Write-Host "YAFU target: $digits digits; generic GNFS crossover=$XoverDigits"
Write-Host "Threads: $Threads; NFS cap: $NfsRuntimeSeconds s; total cap: $MaxRuntimeSeconds s"
if (-not $SkipEcm) {
    Write-Host 'YAFU ECM pretesting: enabled.'
}
Write-Host 'SNFS recognition: disabled with -gnfs.'
Write-Host "Working directory: $workDir"

$process = Start-Process -FilePath $yafuExe -ArgumentList $argumentLine -WorkingDirectory $workDir -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru
$completedNormally = $false
$lastProgressMessage = ''
while (-not $process.HasExited) {
    if ($timer.Elapsed.TotalSeconds -ge $MaxRuntimeSeconds) {
        Write-Warning 'Overall YAFU time limit reached; terminating the process tree.'
        try {
            $process.Kill($true)
            $process.WaitForExit()
        }
        catch {
            Write-Warning "Could not terminate the complete YAFU process tree: $_"
        }
        break
    }

    [void]$process.WaitForExit(1000)
    if ($process.HasExited) {
        $completedNormally = $true
        break
    }

    $elapsedSeconds = [int]$timer.Elapsed.TotalSeconds
    $percent = [math]::Min(99, [math]::Floor(100 * $elapsedSeconds / $MaxRuntimeSeconds))
    $latestOutput = ''
    if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) {
        try {
            $latestOutput = [string](Get-Content -LiteralPath $stdoutPath -Tail 1 -ErrorAction Stop)
        }
        catch {}
    }
    $status = "Elapsed \${elapsedSeconds}s / limit \${MaxRuntimeSeconds}s"
    if (-not [string]::IsNullOrWhiteSpace($latestOutput)) {
        $status += " | $latestOutput"
    }
    Write-Progress -Id 1 -Activity 'YAFU general GNFS factorization' -Status $status -PercentComplete $percent

    if ($elapsedSeconds -gt 0 -and ($elapsedSeconds % 10) -eq 0 -and $lastProgressMessage -ne $elapsedSeconds) {
        Write-Host ("  YAFU running: {0}s elapsed ({1}% of the time limit)." -f $elapsedSeconds, $percent)
        if (-not [string]::IsNullOrWhiteSpace($latestOutput)) {
            Write-Host "  Latest YAFU output: $latestOutput"
        }
        $lastProgressMessage = [string]$elapsedSeconds
    }
}
Write-Progress -Id 1 -Activity 'YAFU general GNFS factorization' -Completed
if ($process.HasExited -and $timer.Elapsed.TotalSeconds -lt $MaxRuntimeSeconds) {
    $completedNormally = $true
}
$exitCode = $null
try { $exitCode = $process.ExitCode } catch {}
$timer.Stop()

$result = [PSCustomObject][ordered]@{
    schema_version       = 1
    mode                 = 'generic GNFS via YAFU factor()'
    input_digits         = $digits
    xover_digits         = $XoverDigits
    threads              = $Threads
    nfs_runtime_seconds  = $NfsRuntimeSeconds
    max_runtime_seconds  = $MaxRuntimeSeconds
    completed_normally   = $completedNormally
    exit_code            = $exitCode
    elapsed_seconds      = [math]::Round($timer.Elapsed.TotalSeconds, 3)
    stdout               = $stdoutPath
    stderr               = $stderrPath
    yafu_log             = $yafuLogPath
    factor_output        = $factorPath
    unfactored_output    = $unfactoredPath
    work_directory       = $workDir
    submitted_to_factordb = $false
}
$result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $resultPath -Encoding utf8

if ($completedNormally) {
    Write-Host "YAFU exited with code $exitCode."
}
else {
    Write-Warning 'Overall time limit reached. Preserve the work directory; use -Resume to continue.'
}
Write-Host "Elapsed: $($result.elapsed_seconds) s"
Write-Host "Factor output: $factorPath"
Write-Host "Unfactored output: $unfactoredPath"
Write-Host "YAFU log: $yafuLogPath"
Write-Host "Result: $resultPath"
Write-Host 'FactorDB submission is handled by the parent sweep after local factor verification.'
