[CmdletBinding()]
param(
    [ValidateRange(0, 1000000)]
    [int]$Start = 0,
    [ValidateRange(0, 1000000)]
    [int]$End = 1000,
    [ValidateRange(1, 100)]
    [int]$PageSize = 20,
    [ValidateRange(1000, 1000000000)]
    [int]$B1 = 50000,
    [ValidateRange(1, 10000)]
    [int]$Curves = 428,
    [ValidateRange(0, 100000)]
    [int]$MaxCandidates = 0,
    [ValidateRange(0, 10080)]
    [int]$MaxRuntimeMinutes = 0,
    [string]$StatePath = '',
    [switch]$Refresh,
    [switch]$DryRun,
    [switch]$StopAfterFactor,
    [switch]$ResetState,
    [switch]$RepeatExisting
)

$ErrorActionPreference = 'Stop'

if ($End -lt $Start) {
    throw "End ($End) must be greater than or equal to Start ($Start)."
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if ($env:FF_ROOT) {
    $configuredRoot = [IO.Path]::GetFullPath($env:FF_ROOT)
    if (-not [string]::Equals($configuredRoot.TrimEnd('\','/'), $repoRoot.TrimEnd('\','/'), [StringComparison]::OrdinalIgnoreCase)) {
        throw "FF_ROOT points to '$configuredRoot', but this script belongs to '$repoRoot'. Run .\src\set_ff_environment.ps1."
    }
}

$resultsDir = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$ecmScript = Join-Path $PSScriptRoot 'run_ecm_trial.ps1'
$fetchScript = Join-Path $PSScriptRoot 'fetch_bell_family.ps1'
$extractScript = Join-Path $PSScriptRoot 'extract_bell_cofactors.ps1'

foreach ($path in @($ecmScript, $fetchScript, $extractScript)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required script missing: $path"
    }
}
if ($env:FF_ECM_EXE) {
    if (-not (Test-Path -LiteralPath $env:FF_ECM_EXE -PathType Leaf)) {
        throw "FF_ECM_EXE points to a missing file: $env:FF_ECM_EXE"
    }
}
else {
    $defaultEcm = Join-Path $repoRoot 'tools\gmpecm\ecm-zen3.exe'
    if (-not (Test-Path -LiteralPath $defaultEcm -PathType Leaf)) {
        throw "GMP-ECM executable missing. Run .\src\set_ff_environment.ps1."
    }
    $env:FF_ECM_EXE = $defaultEcm
}

$rangeTag = "B$Start-$End-P$PageSize-D25-B1-$B1-C$Curves"
$sweepRoot = Join-Path $resultsDir (Join-Path 'bell-ecm-sweep' $rangeTag)
$cacheDir = Join-Path $sweepRoot 'cache'
$taskQueueDir = Join-Path $sweepRoot 'task-queues'
New-Item -ItemType Directory -Force -Path $cacheDir, $taskQueueDir | Out-Null

if ([string]::IsNullOrWhiteSpace($StatePath)) {
    $StatePath = Join-Path $sweepRoot 'state.json'
}
else {
    $StatePath = [IO.Path]::GetFullPath($StatePath)
    $stateParent = Split-Path -Parent $StatePath
    if ($stateParent) {
        New-Item -ItemType Directory -Force -Path $stateParent | Out-Null
    }
}

function Save-SweepState {
    param(
        [Parameter(Mandatory)][object]$State,
        [Parameter(Mandatory)][string]$Path
    )
    $State.updated_at = (Get-Date).ToString('o')
    $temporaryPath = "$Path.tmp"
    $json = $State | ConvertTo-Json -Depth 100
    [IO.File]::WriteAllText($temporaryPath, $json, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
}

function Get-TaskId {
    param([Parameter(Mandatory)][string]$Decimal)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Decimal)
    $hash = [Security.Cryptography.SHA256]::HashData($bytes)
    return [Convert]::ToHexString($hash).ToLowerInvariant()
}

function Get-BellIndex {
    param([Parameter(Mandatory)][string]$Expression)
    if ($Expression -notmatch '^B\((\d+)\)$') {
        throw "Unexpected Bell expression: $Expression"
    }
    return [int]$Matches[1]
}

if ($ResetState -and (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
    $archivePath = "$StatePath.$(Get-Date -Format 'yyyyMMdd-HHmmss').bak"
    Move-Item -LiteralPath $StatePath -Destination $archivePath
    Write-Host "Previous state archived: $archivePath" -ForegroundColor Yellow
}

$config = [PSCustomObject]@{
    start = $Start
    end = $End
    target_factor_digits = 25
    b1 = $B1
    curves = $Curves
}

if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
    $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -Depth 100
    foreach ($name in @('start', 'end', 'target_factor_digits', 'b1', 'curves')) {
        if ($state.config.$name -ne $config.$name) {
            throw "State configuration mismatch for '$name'. Use a different -StatePath or -ResetState."
        }
    }
}
else {
    $state = [PSCustomObject]@{
        schema_version = 1
        config = $config
        created_at = (Get-Date).ToString('o')
        updated_at = (Get-Date).ToString('o')
        current_task = $null
        completed = @()
        last_error = $null
    }
    Save-SweepState -State $state -Path $StatePath
}

$completedRecords = [System.Collections.Generic.List[object]]::new()
$completedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($record in @($state.completed)) {
    if ($null -eq $record) { continue }
    $completedRecords.Add($record)
    if (-not [string]::IsNullOrWhiteSpace([string]$record.task_id)) {
        [void]$completedIds.Add([string]$record.task_id)
    }
}

Write-Host "Bell family range: B($Start) ... B($End)" -ForegroundColor Cyan
Write-Host "Target: unresolved composite cofactors; 25-digit factor search"
Write-Host "ECM: B1=$B1, curves=$Curves (sequential; no thread fan-out)"
Write-Host "Cache: $cacheDir"
Write-Host "State: $StatePath"
Write-Host "Completed tasks already recorded: $($completedIds.Count)"

# Prepare page snapshots and exact C-cofactor queues. These are read-only
# FactorDB operations; the actual ECM work is performed locally.
for ($pageStart = $Start; $pageStart -le $End; $pageStart += $PageSize) {
    $pageEnd = [math]::Min($End, $pageStart + $PageSize - 1)
    $snapshotPath = Join-Path $cacheDir "bell-B-$pageStart-$pageEnd.json"
    $queuePath = Join-Path $cacheDir "cofactor-queue-B-$pageStart-$pageEnd.json"

    if ($Refresh -or -not (Test-Path -LiteralPath $snapshotPath -PathType Leaf)) {
        Write-Host ""
        Write-Host "Fetching family page B($pageStart) ... B($pageEnd)" -ForegroundColor Cyan
        & $fetchScript -Start $pageStart -Count ($pageEnd - $pageStart + 1) -OutputDir $cacheDir
        if (-not (Test-Path -LiteralPath $snapshotPath -PathType Leaf)) {
            throw "Family snapshot was not created: $snapshotPath"
        }
        Start-Sleep -Milliseconds 750
    }
    else {
        Write-Host "Using cached family page B($pageStart) ... B($pageEnd)."
    }

    if ($Refresh -or -not (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
        Write-Host "Resolving open cofactors for B($pageStart) ... B($pageEnd)" -ForegroundColor Cyan
        & $extractScript -InputJson $snapshotPath -OutputDir $cacheDir
        if (-not (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
            throw "Cofactor queue was not created: $queuePath"
        }
        Start-Sleep -Milliseconds 750
    }
}

# Merge queue pages, retain only exact unresolved C leaves large enough to
# contain a proper factor of at least 25 decimal digits, and deduplicate
# repeated cofactors.
$taskMap = @{}
$queueFiles = Get-ChildItem -LiteralPath $cacheDir -Filter 'cofactor-queue-B-*.json' -File | Sort-Object Name

foreach ($queueFile in $queueFiles) {
    $queue = Get-Content -LiteralPath $queueFile.FullName -Raw | ConvertFrom-Json -Depth 100
    foreach ($candidate in @($queue.candidates)) {
        if ($null -eq $candidate) { continue }
        if ($candidate.cofactor_status -ne 'C' -or $candidate.parent_product_verified -ne $true) {
            continue
        }

        $number = [string]$candidate.cofactor_decimal
        $digits = [int]$candidate.cofactor_digits
        if ($number -notmatch '^\d+$' -or $number.Length -ne $digits) {
            throw "Invalid exact cofactor in $($candidate.bell_expression), queue $($queueFile.Name)."
        }
        if ($digits -lt 26) {
            continue
        }

        $taskId = Get-TaskId -Decimal $number
        if ($taskMap.ContainsKey($taskId)) {
            $expressions = $taskMap[$taskId].bell_expressions
            if (-not $expressions.Contains([string]$candidate.bell_expression)) {
                $expressions.Add([string]$candidate.bell_expression)
            }
            continue
        }

        $expressions = [System.Collections.Generic.List[string]]::new()
        $expressions.Add([string]$candidate.bell_expression)
        $taskMap[$taskId] = [PSCustomObject]@{
            task_id = $taskId
            candidate = $candidate
            bell_expressions = $expressions
            source_queue = $queueFile.Name
        }
    }
}

$tasks = @($taskMap.Values | Sort-Object @{ Expression = { Get-BellIndex -Expression $_.bell_expressions[0] } }, @{ Expression = { [int]$_.candidate.cofactor_digits } })

if ($MaxCandidates -gt 0 -and $tasks.Count -gt $MaxCandidates) {
    $tasks = @($tasks | Select-Object -First $MaxCandidates)
}

# Import matching completed trials from earlier manual or sweep runs. This
# prevents a local discovery (for example B(139)) from being repeated merely
# because the new factor has not been submitted to FactorDB.
if (-not $RepeatExisting) {
    foreach ($task in $tasks) {
        if ($completedIds.Contains($task.task_id)) { continue }

        $matchedResult = $null
        foreach ($expression in $task.bell_expressions) {
            $historyTag = [string]$expression -replace '[^A-Za-z0-9_-]', ''
            $historyRoot = Join-Path (Join-Path $resultsDir $historyTag) 'ecm'
            if (-not (Test-Path -LiteralPath $historyRoot -PathType Container)) { continue }

            $historyFiles = Get-ChildItem -LiteralPath $historyRoot -Filter 'result.json' -File -Recurse |
                Sort-Object LastWriteTime -Descending

            foreach ($historyFile in $historyFiles) {
                $oldResult = Get-Content -LiteralPath $historyFile.FullName -Raw | ConvertFrom-Json -Depth 50
                if ([int]$oldResult.b1 -ne $B1 -or [int]$oldResult.curves -ne $Curves) { continue }

                $oldInputPath = Join-Path $historyFile.DirectoryName 'cofactor.txt'
                if (-not (Test-Path -LiteralPath $oldInputPath -PathType Leaf)) { continue }

                $oldNumber = (Get-Content -LiteralPath $oldInputPath -Raw).Trim()
                if ($oldNumber -match '^\d+
Write-Host "Unique eligible C cofactors: $($tasks.Count)" -ForegroundColor Green
Write-Host "Already completed in state: $(@($tasks | Where-Object { $completedIds.Contains($_.task_id) }).Count)"

if ($DryRun) {
    $tasks | Select-Object @{ Name = 'Bell'; Expression = { $_.bell_expressions -join ',' } }, @{ Name = 'Digits'; Expression = { $_.candidate.cofactor_digits } }, @{ Name = 'FactorDB ID'; Expression = { $_.candidate.cofactor_fid } }, @{ Name = 'Task'; Expression = { $_.task_id.Substring(0, 12) } } | Format-Table -AutoSize
    Write-Host 'Dry run only. No ECM curves were executed.'
    return
}

$ecmStarted = Get-Date
$processedThisRun = 0
$factorsThisRun = 0

foreach ($task in $tasks) {
    if ($completedIds.Contains($task.task_id)) {
        continue
    }

    if ($MaxRuntimeMinutes -gt 0 -and ((Get-Date) - $ecmStarted).TotalMinutes -ge $MaxRuntimeMinutes) {
        Write-Host "Runtime budget reached ($MaxRuntimeMinutes minutes). State saved; resume by running the same command." -ForegroundColor Yellow
        break
    }

    $candidate = $task.candidate
    $bellExpression = [string]$candidate.bell_expression

    $singleQueuePath = Join-Path $taskQueueDir "$($task.task_id).json"
    $singleQueue = [PSCustomObject]@{
        schema_version = 4
        created_at = (Get-Date).ToString('o')
        source_file = $task.source_queue
        candidate_count = 1
        candidates = @($candidate)
    }
    $singleQueueJson = $singleQueue | ConvertTo-Json -Depth 100
    [IO.File]::WriteAllText($singleQueuePath, $singleQueueJson, [Text.UTF8Encoding]::new($false))

    $state.current_task = [PSCustomObject]@{
        task_id = $task.task_id
        bell_expressions = @($task.bell_expressions.ToArray())
        cofactor_digits = $candidate.cofactor_digits
        started_at = (Get-Date).ToString('o')
        status = 'running'
    }
    $state.last_error = $null
    Save-SweepState -State $state -Path $StatePath

    $bellTag = $bellExpression -replace '[^A-Za-z0-9_-]', ''
    $ecmRoot = Join-Path (Join-Path $resultsDir $bellTag) 'ecm'
    $beforeResults = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $ecmRoot -PathType Container) {
        foreach ($file in Get-ChildItem -LiteralPath $ecmRoot -Filter 'result.json' -File -Recurse) {
            [void]$beforeResults.Add($file.FullName)
        }
    }

    Write-Host ""
    Write-Host "[$($processedThisRun + 1)] $($task.bell_expressions -join ', ') — $($candidate.cofactor_digits)-digit C cofactor" -ForegroundColor Cyan
    $runStarted = Get-Date

    try {
        & $ecmScript -QueuePath $singleQueuePath -BellExpression $bellExpression -B1 $B1 -Curves $Curves

        $newResultFiles = @(Get-ChildItem -LiteralPath $ecmRoot -Filter 'result.json' -File -Recurse -ErrorAction SilentlyContinue | Where-Object { -not $beforeResults.Contains($_.FullName) } | Sort-Object LastWriteTime -Descending)
        if ($newResultFiles.Count -eq 0) {
            throw "ECM runner did not produce a new result.json for $bellExpression."
        }

        $ecmResultPath = $newResultFiles[0].FullName
        $ecmResult = Get-Content -LiteralPath $ecmResultPath -Raw | ConvertFrom-Json -Depth 50

        $ecmExitCode = 0
        if ($null -eq $ecmResult.exit_code -or -not [int]::TryParse([string]$ecmResult.exit_code, [ref]$ecmExitCode)) {
            throw "ECM result has no valid process exit code for $bellExpression."
        }
        if (($ecmExitCode -band 1) -ne 0) {
            throw "GMP-ECM reported an execution error (exit code $ecmExitCode) for $bellExpression."
        }
        if ($ecmResult.factor_found -eq $true) {
            if ($ecmResult.divisor_verified -ne $true -or $ecmExitCode -notin @(2, 6, 10, 14)) {
                throw "ECM reported a factor with inconsistent verification or exit code for $bellExpression."
            }
        }
        elseif ($ecmExitCode -ne 0) {
            throw "ECM found no factor but returned unexpected exit code $ecmExitCode for $bellExpression."
        }

        $record = [PSCustomObject]@{
            task_id = $task.task_id
            bell_expressions = @($task.bell_expressions.ToArray())
            cofactor_fid = [string]$candidate.cofactor_fid
            input_digits = [int]$candidate.cofactor_digits
            b1 = $B1
            curves = $Curves
            factor_found = [bool]$ecmResult.factor_found
            factor = $ecmResult.factor
            cofactor_after_split = $ecmResult.cofactor
            divisor_verified = [bool]$ecmResult.divisor_verified
            factor_primality = [string]$ecmResult.factor_primality
            elapsed_seconds = [math]::Round(((Get-Date) - $runStarted).TotalSeconds, 3)
            ecm_result = $ecmResultPath
            completed_at = (Get-Date).ToString('o')
        }

        $completedRecords.Add($record)
        [void]$completedIds.Add($task.task_id)
        $state.completed = @($completedRecords.ToArray())
        $state.current_task = $null
        $state.last_error = $null
        Save-SweepState -State $state -Path $StatePath

        $processedThisRun++
        if ($record.factor_found) {
            $factorsThisRun++
            Write-Host "NEW DIVISOR for $($task.bell_expressions -join ', '): $($record.factor)" -ForegroundColor Green
            Write-Host "Cofactor after exact division: $($record.cofactor_after_split)"
            Write-Host "Primality: $($record.factor_primality)"
            if ($StopAfterFactor) {
                Write-Host 'StopAfterFactor was specified; stopping after this discovery.' -ForegroundColor Yellow
                break
            }
        }
        else {
            Write-Host "No divisor found in this batch for $($task.bell_expressions -join ', ')."
        }
    }
    catch {
        $state.last_error = [string]$_
        if ($null -ne $state.current_task) {
            $state.current_task.status = 'interrupted_or_failed'
            $state.current_task | Add-Member -NotePropertyName error -NotePropertyValue ([string]$_) -Force
        }
        Save-SweepState -State $state -Path $StatePath
        throw
    }
}

$remaining = @($tasks | Where-Object { -not $completedIds.Contains($_.task_id) }).Count
Write-Host ""
Write-Host "ECM tasks completed this run: $processedThisRun"
Write-Host "New divisors found this run: $factorsThisRun"
Write-Host "Eligible tasks remaining: $remaining"
Write-Host "Persistent state: $StatePath"
Write-Host "ECM result files are stored under: $resultsDir"
Write-Host 'All FactorDB operations were read-only. No factor was submitted.'
 -and (Get-TaskId -Decimal $oldNumber) -eq $task.task_id) {
                    $matchedResult = [PSCustomObject]@{
                        task_id = $task.task_id
                        bell_expressions = @($task.bell_expressions.ToArray())
                        cofactor_fid = [string]$task.candidate.cofactor_fid
                        input_digits = [int]$task.candidate.cofactor_digits
                        b1 = $B1
                        curves = $Curves
                        factor_found = [bool]$oldResult.factor_found
                        factor = $oldResult.factor
                        cofactor_after_split = $oldResult.cofactor
                        divisor_verified = [bool]$oldResult.divisor_verified
                        factor_primality = [string]$oldResult.factor_primality
                        elapsed_seconds = [double]$oldResult.elapsed_seconds
                        ecm_result = $historyFile.FullName
                        completed_at = [string]$oldResult.completed_at
                        imported_existing_result = $true
                    }
                    break
                }
            }

            if ($null -ne $matchedResult) { break }
        }

        if ($null -ne $matchedResult) {
            $completedRecords.Add($matchedResult)
            [void]$completedIds.Add($task.task_id)
            Write-Host "Imported existing ECM result for $($task.bell_expressions -join ', '): factor_found=$($matchedResult.factor_found)" -ForegroundColor DarkCyan
        }
    }

    if ($completedRecords.Count -gt 0) {
        $state.completed = @($completedRecords.ToArray())
        Save-SweepState -State $state -Path $StatePath
    }
}

Write-Host ""
Write-Host "Unique eligible C cofactors: $($tasks.Count)" -ForegroundColor Green
Write-Host "Already completed in state: $(@($tasks | Where-Object { $completedIds.Contains($_.task_id) }).Count)"

if ($DryRun) {
    $tasks | Select-Object @{ Name = 'Bell'; Expression = { $_.bell_expressions -join ',' } }, @{ Name = 'Digits'; Expression = { $_.candidate.cofactor_digits } }, @{ Name = 'FactorDB ID'; Expression = { $_.candidate.cofactor_fid } }, @{ Name = 'Task'; Expression = { $_.task_id.Substring(0, 12) } } | Format-Table -AutoSize
    Write-Host 'Dry run only. No ECM curves were executed.'
    return
}

$ecmStarted = Get-Date
$processedThisRun = 0
$factorsThisRun = 0

foreach ($task in $tasks) {
    if ($completedIds.Contains($task.task_id)) {
        continue
    }

    if ($MaxRuntimeMinutes -gt 0 -and ((Get-Date) - $ecmStarted).TotalMinutes -ge $MaxRuntimeMinutes) {
        Write-Host "Runtime budget reached ($MaxRuntimeMinutes minutes). State saved; resume by running the same command." -ForegroundColor Yellow
        break
    }

    $candidate = $task.candidate
    $bellExpression = [string]$candidate.bell_expression

    $singleQueuePath = Join-Path $taskQueueDir "$($task.task_id).json"
    $singleQueue = [PSCustomObject]@{
        schema_version = 4
        created_at = (Get-Date).ToString('o')
        source_file = $task.source_queue
        candidate_count = 1
        candidates = @($candidate)
    }
    $singleQueueJson = $singleQueue | ConvertTo-Json -Depth 100
    [IO.File]::WriteAllText($singleQueuePath, $singleQueueJson, [Text.UTF8Encoding]::new($false))

    $state.current_task = [PSCustomObject]@{
        task_id = $task.task_id
        bell_expressions = @($task.bell_expressions.ToArray())
        cofactor_digits = $candidate.cofactor_digits
        started_at = (Get-Date).ToString('o')
        status = 'running'
    }
    $state.last_error = $null
    Save-SweepState -State $state -Path $StatePath

    $bellTag = $bellExpression -replace '[^A-Za-z0-9_-]', ''
    $ecmRoot = Join-Path (Join-Path $resultsDir $bellTag) 'ecm'
    $beforeResults = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $ecmRoot -PathType Container) {
        foreach ($file in Get-ChildItem -LiteralPath $ecmRoot -Filter 'result.json' -File -Recurse) {
            [void]$beforeResults.Add($file.FullName)
        }
    }

    Write-Host ""
    Write-Host "[$($processedThisRun + 1)] $($task.bell_expressions -join ', ') — $($candidate.cofactor_digits)-digit C cofactor" -ForegroundColor Cyan
    $runStarted = Get-Date

    try {
        & $ecmScript -QueuePath $singleQueuePath -BellExpression $bellExpression -B1 $B1 -Curves $Curves

        $newResultFiles = @(Get-ChildItem -LiteralPath $ecmRoot -Filter 'result.json' -File -Recurse -ErrorAction SilentlyContinue | Where-Object { -not $beforeResults.Contains($_.FullName) } | Sort-Object LastWriteTime -Descending)
        if ($newResultFiles.Count -eq 0) {
            throw "ECM runner did not produce a new result.json for $bellExpression."
        }

        $ecmResultPath = $newResultFiles[0].FullName
        $ecmResult = Get-Content -LiteralPath $ecmResultPath -Raw | ConvertFrom-Json -Depth 50

        $ecmExitCode = 0
        if ($null -eq $ecmResult.exit_code -or -not [int]::TryParse([string]$ecmResult.exit_code, [ref]$ecmExitCode)) {
            throw "ECM result has no valid process exit code for $bellExpression."
        }
        if (($ecmExitCode -band 1) -ne 0) {
            throw "GMP-ECM reported an execution error (exit code $ecmExitCode) for $bellExpression."
        }
        if ($ecmResult.factor_found -eq $true) {
            if ($ecmResult.divisor_verified -ne $true -or $ecmExitCode -notin @(2, 6, 10, 14)) {
                throw "ECM reported a factor with inconsistent verification or exit code for $bellExpression."
            }
        }
        elseif ($ecmExitCode -ne 0) {
            throw "ECM found no factor but returned unexpected exit code $ecmExitCode for $bellExpression."
        }

        $record = [PSCustomObject]@{
            task_id = $task.task_id
            bell_expressions = @($task.bell_expressions.ToArray())
            cofactor_fid = [string]$candidate.cofactor_fid
            input_digits = [int]$candidate.cofactor_digits
            b1 = $B1
            curves = $Curves
            factor_found = [bool]$ecmResult.factor_found
            factor = $ecmResult.factor
            cofactor_after_split = $ecmResult.cofactor
            divisor_verified = [bool]$ecmResult.divisor_verified
            factor_primality = [string]$ecmResult.factor_primality
            elapsed_seconds = [math]::Round(((Get-Date) - $runStarted).TotalSeconds, 3)
            ecm_result = $ecmResultPath
            completed_at = (Get-Date).ToString('o')
        }

        $completedRecords.Add($record)
        [void]$completedIds.Add($task.task_id)
        $state.completed = @($completedRecords.ToArray())
        $state.current_task = $null
        $state.last_error = $null
        Save-SweepState -State $state -Path $StatePath

        $processedThisRun++
        if ($record.factor_found) {
            $factorsThisRun++
            Write-Host "NEW DIVISOR for $($task.bell_expressions -join ', '): $($record.factor)" -ForegroundColor Green
            Write-Host "Cofactor after exact division: $($record.cofactor_after_split)"
            Write-Host "Primality: $($record.factor_primality)"
            if ($StopAfterFactor) {
                Write-Host 'StopAfterFactor was specified; stopping after this discovery.' -ForegroundColor Yellow
                break
            }
        }
        else {
            Write-Host "No divisor found in this batch for $($task.bell_expressions -join ', ')."
        }
    }
    catch {
        $state.last_error = [string]$_
        if ($null -ne $state.current_task) {
            $state.current_task.status = 'interrupted_or_failed'
            $state.current_task | Add-Member -NotePropertyName error -NotePropertyValue ([string]$_) -Force
        }
        Save-SweepState -State $state -Path $StatePath
        throw
    }
}

$remaining = @($tasks | Where-Object { -not $completedIds.Contains($_.task_id) }).Count
Write-Host ""
Write-Host "ECM tasks completed this run: $processedThisRun"
Write-Host "New divisors found this run: $factorsThisRun"
Write-Host "Eligible tasks remaining: $remaining"
Write-Host "Persistent state: $StatePath"
Write-Host "ECM result files are stored under: $resultsDir"
Write-Host 'All FactorDB operations were read-only. No factor was submitted.'
