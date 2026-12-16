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
    [switch]$RepeatExisting,
    [switch]$SubmitToFactorDB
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
    if ($Expression -notmatch '^B\((\d+)\)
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

# A task left in current_task was not committed to completed. Preserve its
# metadata, clear the active marker, and let the normal pending-task loop retry it.
if ($null -ne $state.current_task) {
    $previousTask = $state.current_task
    $previousStatus = [string]$previousTask.status
    $previousTask | Add-Member -NotePropertyName resume_detected_at -NotePropertyValue (Get-Date).ToString('o') -Force
    if ($null -eq $state.PSObject.Properties['last_interrupted_task']) {
        $state | Add-Member -NotePropertyName last_interrupted_task -NotePropertyValue $previousTask
    }
    else {
        $state.last_interrupted_task = $previousTask
    }
    $state.current_task = $null
    if ([string]::IsNullOrWhiteSpace([string]$state.last_error)) {
        $state.last_error = "Previous run ended while task $($previousTask.task_id) was active (status: $previousStatus). It remains pending and will be retried."
    }
    Save-SweepState -State $state -Path $StatePath
    Write-Warning "Previous run did not commit task $($previousTask.task_id) (status: $previousStatus). It remains pending and will be retried."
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

    $checkpointPath = "$queuePath.checkpoint"
    $needsExtraction = $Refresh -or
        -not (Test-Path -LiteralPath $queuePath -PathType Leaf) -or
        (Test-Path -LiteralPath $checkpointPath -PathType Leaf)

    if (-not $needsExtraction -and (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
        $existingQueue = Get-Content -LiteralPath $queuePath -Raw | ConvertFrom-Json -Depth 100
        if ($null -ne $existingQueue.PSObject.Properties['is_complete'] -and
            $existingQueue.is_complete -ne $true) {
            $needsExtraction = $true
        }
    }

    if ($needsExtraction) {
        Write-Host "Resolving open cofactors for B($pageStart) ... B($pageEnd)" -ForegroundColor Cyan
        & $extractScript -InputJson $snapshotPath -OutputDir $cacheDir

        if (-not (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
            throw "Cofactor queue was not created: $queuePath"
        }
        if (Test-Path -LiteralPath $checkpointPath -PathType Leaf) {
            throw "Cofactor extraction is still incomplete; checkpoint retained: $checkpointPath"
        }

        $completedQueue = Get-Content -LiteralPath $queuePath -Raw | ConvertFrom-Json -Depth 100
        if ($null -ne $completedQueue.PSObject.Properties['is_complete'] -and
            $completedQueue.is_complete -ne $true) {
            throw "Cofactor queue is marked incomplete: $queuePath"
        }
        Start-Sleep -Milliseconds 750
    }
}

# Merge queue pages, retain only exact unresolved C leaves large enough to
# contain a proper factor of at least 25 decimal digits, and deduplicate
# repeated cofactors.
$taskMap = @{}
$projectBlocked = [System.Collections.Generic.List[object]]::new()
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

        $reservations = @($candidate.projects | Where-Object {
            $null -ne $_.reservations -and
            -not [string]::IsNullOrWhiteSpace([string]$_.reservations)
        })
        if ($reservations.Count -gt 0) {
            $projectBlocked.Add([PSCustomObject]@{
                bell_expression = [string]$candidate.bell_expression
                cofactor_fid = [string]$candidate.cofactor_fid
                cofactor_digits = $digits
                projects = @($reservations | ForEach-Object { $_.name })
            })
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

# Import matching completed local ECM runs. The decimal input is hashed,
# so only exactly identical cofactors with identical ECM settings are skipped.
if (-not $RepeatExisting) {
    foreach ($task in $tasks) {
        if ($completedIds.Contains($task.task_id)) { continue }
        foreach ($expression in $task.bell_expressions) {
            $tag = [string]$expression -replace '[^A-Za-z0-9_-]', ''
            $root = Join-Path (Join-Path $resultsDir $tag) 'ecm'
            if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }

            $found = $false
            foreach ($file in (Get-ChildItem -LiteralPath $root -Filter 'result.json' -File -Recurse | Sort-Object LastWriteTime -Descending)) {
                $old = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -Depth 50
                if ([int]$old.b1 -ne $B1 -or [int]$old.curves -ne $Curves) { continue }
                $inputFile = Join-Path $file.DirectoryName 'cofactor.txt'
                if (-not (Test-Path -LiteralPath $inputFile -PathType Leaf)) { continue }
                $oldNumber = (Get-Content -LiteralPath $inputFile -Raw).Trim()
                if (($oldNumber -match '^\d+$') -and ((Get-TaskId -Decimal $oldNumber) -eq $task.task_id)) {
                    $exit = 0
                    if ($null -eq $old.exit_code -or -not [int]::TryParse([string]$old.exit_code, [ref]$exit)) { continue }
                    if (($exit -band 1) -ne 0) { continue }
                    if ($old.factor_found -eq $true -and ($old.divisor_verified -ne $true -or $exit -notin @(2, 6, 10, 14))) { continue }
                    if ($old.factor_found -ne $true -and $exit -notin @(0, 8)) { continue }

                    if ($SubmitToFactorDB -and $old.factor_found -eq $true -and $old.submitted_to_factordb -ne $true) {
                        try {
                            Write-Host "Retrying FactorDB submission from saved ECM result for $($task.bell_expressions -join ', ')." -ForegroundColor Yellow
                            $submissionInfo = Submit-SavedEcmFactor -Number $oldNumber -Factor ([string]$old.factor) -ExpectedCofactor ([string]$old.cofactor)
                            $old.submitted_to_factordb = $true
                            $old.factordb_submission = $submissionInfo.response
                            $old.factordb_submission_error = $null
                            $savedJson = $old | ConvertTo-Json -Depth 50
                            $temporaryResultPath = "$($file.FullName).tmp"
                            [IO.File]::WriteAllText($temporaryResultPath, $savedJson, [Text.UTF8Encoding]::new($false))
                            [IO.File]::Move($temporaryResultPath, $file.FullName, $true)
                            if ($submissionInfo.already_present) {
                                Write-Host "FactorDB already contains the saved divisor for $($task.bell_expressions -join ', ')." -ForegroundColor Green
                            }
                            else {
                                Write-Host "FactorDB accepted the saved divisor for $($task.bell_expressions -join ', ')." -ForegroundColor Green
                            }
                            if (-not [string]::IsNullOrWhiteSpace([string]$submissionInfo.status)) {
                                Write-Host "FactorDB status after factor registration: $($submissionInfo.status)"
                            }
                        }
                        catch {
                            $old.factordb_submission_error = [string]$_
                            $savedJson = $old | ConvertTo-Json -Depth 50
                            $temporaryResultPath = "$($file.FullName).tmp"
                            [IO.File]::WriteAllText($temporaryResultPath, $savedJson, [Text.UTF8Encoding]::new($false))
                            [IO.File]::Move($temporaryResultPath, $file.FullName, $true)
                            throw "A verified factor for $($task.bell_expressions -join ', ') is saved locally, but FactorDB submission is still unconfirmed. No ECM recomputation is needed; rerun this sweep to retry submission. Details: $($_)"
                        }
                    }

                    $record = [PSCustomObject]@{
                        task_id = $task.task_id
                        bell_expressions = @($task.bell_expressions.ToArray())
                        cofactor_fid = [string]$task.candidate.cofactor_fid
                        input_digits = [int]$task.candidate.cofactor_digits
                        b1 = $B1
                        curves = $Curves
                        factor_found = [bool]$old.factor_found
                        factor = $old.factor
                        cofactor_after_split = $old.cofactor
                        divisor_verified = [bool]$old.divisor_verified
                        factor_primality = [string]$old.factor_primality
                        submitted_to_factordb = [bool]$old.submitted_to_factordb
                        factordb_submission = $old.factordb_submission
                        factordb_submission_error = $old.factordb_submission_error
                        elapsed_seconds = [double]$old.elapsed_seconds
                        ecm_result = $file.FullName
                        completed_at = [string]$old.completed_at
                        imported_existing_result = $true
                    }
                    $completedRecords.Add($record)
                    [void]$completedIds.Add($task.task_id)
                    Write-Host "Imported prior trial for $($task.bell_expressions -join ', '): factor_found=$($record.factor_found)" -ForegroundColor DarkCyan
                    $found = $true
                    break
                }
            }
            if ($found) { break }
        }
    }

    if ($completedRecords.Count -gt 0) {
        $state.completed = @($completedRecords.ToArray())
        Save-SweepState -State $state -Path $StatePath
    }
}

if ($projectBlocked.Count -gt 0) {
    Write-Warning "$($projectBlocked.Count) cofactor(s) were skipped because FactorDB lists reservation-managed projects."
    $projectBlocked | Format-Table bell_expression, cofactor_digits, cofactor_fid, projects -AutoSize -Wrap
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
    $taskCheckpointFinalized = $false

    try {
        & $ecmScript -QueuePath $singleQueuePath -BellExpression $bellExpression -B1 $B1 -Curves $Curves -SubmitToFactorDB:$SubmitToFactorDB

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
            if ($SubmitToFactorDB -and $ecmResult.submitted_to_factordb -ne $true) {
                throw "A divisor was found for $bellExpression but FactorDB did not confirm its submission. The task remains incomplete; inspect the ECM result before resuming."
            }
        }
        elseif ($ecmExitCode -notin @(0, 8)) {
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
            submitted_to_factordb = [bool]$ecmResult.submitted_to_factordb
            factordb_submission = $ecmResult.factordb_submission
            factordb_submission_error = $ecmResult.factordb_submission_error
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
        $taskCheckpointFinalized = $true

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
        $taskCheckpointFinalized = $true
        throw
    }
    finally {
        # Ctrl+C stops the pipeline, but PowerShell runs this finally block.
        # Persist the active task as interrupted; it is deliberately NOT added
        # to completed, so the next invocation retries it from its saved input.
        if (-not $taskCheckpointFinalized -and
            $null -ne $state.current_task -and
            [string]$state.current_task.task_id -eq [string]$task.task_id) {
            if ([string]$state.current_task.status -eq 'running') {
                $state.current_task.status = 'interrupted'
                $state.current_task.interrupted_at = (Get-Date).ToString('o')
            }
            if ([string]::IsNullOrWhiteSpace([string]$state.last_error)) {
                $state.last_error = "Task $($task.task_id) stopped before its completion checkpoint; it will be retried on resume."
            }
            Save-SweepState -State $state -Path $StatePath
        }
    }
}

$remaining = @($tasks | Where-Object { -not $completedIds.Contains($_.task_id) }).Count
Write-Host ""
Write-Host "ECM tasks completed this run: $processedThisRun"
Write-Host "New divisors found this run: $factorsThisRun"
Write-Host "Eligible tasks remaining: $remaining"
Write-Host "Persistent state: $StatePath"
Write-Host "ECM result files are stored under: $resultsDir"
if ($SubmitToFactorDB) {
    Write-Host 'FactorDB factor submission was enabled; only locally verified divisors were submitted.'
}
else {
    Write-Host 'FactorDB submission was disabled. Use -SubmitToFactorDB to enable it.'
}
) {
        throw "Unexpected Bell expression: $Expression"
    }
    return [int]$Matches[1]
}

function Invoke-FactorDbRpc {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][hashtable]$Params
    )

    $headers = @{}
    $token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $headers['X-Fdb-User-Token'] = $token
    }

    $request = @{
        jsonrpc = '2.0'
        id = 1
        method = $Method
        params = $Params
    }
    $body = $request | ConvertTo-Json -Depth 30 -Compress
    $uris = @('https://factordb.com/rpc', 'https://factordb.com:4059/rpc')
    $lastError = $null

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        foreach ($uri in $uris) {
            try {
                $response = Invoke-RestMethod -Uri $uri -Method Post -UserAgent 'FF-BellFactor/0.9 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60 -Headers $headers -HttpVersion ([Version]'1.1') -DisableKeepAlive
                if ($null -ne $response.error) {
                    throw "FactorDB $Method error ($($response.error.code)): $($response.error.message)"
                }
                if ($null -eq $response.result) {
                    throw "FactorDB $Method returned no result."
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

    throw "FactorDB $Method failed after retries on both endpoints: $lastError"
}

function Submit-SavedEcmFactor {
    param(
        [Parameter(Mandatory)][string]$Number,
        [Parameter(Mandatory)][string]$Factor,
        [Parameter(Mandatory)][string]$ExpectedCofactor
    )

    $whole = [System.Numerics.BigInteger]::Parse($Number, [Globalization.CultureInfo]::InvariantCulture)
    $divisor = [System.Numerics.BigInteger]::Parse($Factor, [Globalization.CultureInfo]::InvariantCulture)
    if ($divisor -le 1 -or $divisor -ge $whole) {
        throw 'Saved ECM factor is not a proper nontrivial divisor.'
    }

    $remainder = [System.Numerics.BigInteger]::Zero
    $quotient = [System.Numerics.BigInteger]::DivRem($whole, $divisor, [ref]$remainder)
    if (-not $remainder.IsZero) {
        throw 'Saved ECM factor no longer divides its exact input.'
    }
    $quotientText = $quotient.ToString([Globalization.CultureInfo]::InvariantCulture)
    if ($quotientText -ne $ExpectedCofactor) {
        throw 'Saved ECM cofactor does not match a fresh exact division.'
    }

    $record = Invoke-FactorDbRpc -Method 'get_number' -Params @{
        target = @{ expr = $Number }
        decimal = $true
        detail = 1
    }
    if ([string]$record.decimal -ne $Number) {
        throw 'FactorDB returned a different decimal number for the saved ECM input.'
    }

    $alreadyPresent = $false
    foreach ($knownFactor in @($record.factors)) {
        if ($null -ne $knownFactor -and [string]$knownFactor.base -eq $Factor) {
            $alreadyPresent = $true
            break
        }
    }

    if ($alreadyPresent) {
        return [PSCustomObject]@{
            response = [PSCustomObject]@{
                id = $record.id
                status = $record.status
                already_present = $true
            }
            status = [string]$record.status
            already_present = $true
        }
    }

    $submissionParams = @{
        target = @{ expr = $Number }
        factors = @($Factor)
    }
    $token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $submissionParams.credit = $true
    }

    $submission = Invoke-FactorDbRpc -Method 'report_factors' -Params $submissionParams
    [PSCustomObject]@{
        response = $submission
        status = [string]$submission.status
        already_present = $false
    }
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

# A task left in current_task was not committed to completed. Preserve its
# metadata, clear the active marker, and let the normal pending-task loop retry it.
if ($null -ne $state.current_task) {
    $previousTask = $state.current_task
    $previousStatus = [string]$previousTask.status
    $previousTask | Add-Member -NotePropertyName resume_detected_at -NotePropertyValue (Get-Date).ToString('o') -Force
    if ($null -eq $state.PSObject.Properties['last_interrupted_task']) {
        $state | Add-Member -NotePropertyName last_interrupted_task -NotePropertyValue $previousTask
    }
    else {
        $state.last_interrupted_task = $previousTask
    }
    $state.current_task = $null
    if ([string]::IsNullOrWhiteSpace([string]$state.last_error)) {
        $state.last_error = "Previous run ended while task $($previousTask.task_id) was active (status: $previousStatus). It remains pending and will be retried."
    }
    Save-SweepState -State $state -Path $StatePath
    Write-Warning "Previous run did not commit task $($previousTask.task_id) (status: $previousStatus). It remains pending and will be retried."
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

    $checkpointPath = "$queuePath.checkpoint"
    $needsExtraction = $Refresh -or
        -not (Test-Path -LiteralPath $queuePath -PathType Leaf) -or
        (Test-Path -LiteralPath $checkpointPath -PathType Leaf)

    if (-not $needsExtraction -and (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
        $existingQueue = Get-Content -LiteralPath $queuePath -Raw | ConvertFrom-Json -Depth 100
        if ($null -ne $existingQueue.PSObject.Properties['is_complete'] -and
            $existingQueue.is_complete -ne $true) {
            $needsExtraction = $true
        }
    }

    if ($needsExtraction) {
        Write-Host "Resolving open cofactors for B($pageStart) ... B($pageEnd)" -ForegroundColor Cyan
        & $extractScript -InputJson $snapshotPath -OutputDir $cacheDir

        if (-not (Test-Path -LiteralPath $queuePath -PathType Leaf)) {
            throw "Cofactor queue was not created: $queuePath"
        }
        if (Test-Path -LiteralPath $checkpointPath -PathType Leaf) {
            throw "Cofactor extraction is still incomplete; checkpoint retained: $checkpointPath"
        }

        $completedQueue = Get-Content -LiteralPath $queuePath -Raw | ConvertFrom-Json -Depth 100
        if ($null -ne $completedQueue.PSObject.Properties['is_complete'] -and
            $completedQueue.is_complete -ne $true) {
            throw "Cofactor queue is marked incomplete: $queuePath"
        }
        Start-Sleep -Milliseconds 750
    }
}

# Merge queue pages, retain only exact unresolved C leaves large enough to
# contain a proper factor of at least 25 decimal digits, and deduplicate
# repeated cofactors.
$taskMap = @{}
$projectBlocked = [System.Collections.Generic.List[object]]::new()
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

        $reservations = @($candidate.projects | Where-Object {
            $null -ne $_.reservations -and
            -not [string]::IsNullOrWhiteSpace([string]$_.reservations)
        })
        if ($reservations.Count -gt 0) {
            $projectBlocked.Add([PSCustomObject]@{
                bell_expression = [string]$candidate.bell_expression
                cofactor_fid = [string]$candidate.cofactor_fid
                cofactor_digits = $digits
                projects = @($reservations | ForEach-Object { $_.name })
            })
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

# Import matching completed local ECM runs. The decimal input is hashed,
# so only exactly identical cofactors with identical ECM settings are skipped.
if (-not $RepeatExisting) {
    foreach ($task in $tasks) {
        if ($completedIds.Contains($task.task_id)) { continue }
        foreach ($expression in $task.bell_expressions) {
            $tag = [string]$expression -replace '[^A-Za-z0-9_-]', ''
            $root = Join-Path (Join-Path $resultsDir $tag) 'ecm'
            if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }

            $found = $false
            foreach ($file in (Get-ChildItem -LiteralPath $root -Filter 'result.json' -File -Recurse | Sort-Object LastWriteTime -Descending)) {
                $old = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -Depth 50
                if ([int]$old.b1 -ne $B1 -or [int]$old.curves -ne $Curves) { continue }
                if ($SubmitToFactorDB -and $old.factor_found -eq $true -and $old.submitted_to_factordb -ne $true) { continue }
                $inputFile = Join-Path $file.DirectoryName 'cofactor.txt'
                if (-not (Test-Path -LiteralPath $inputFile -PathType Leaf)) { continue }
                $oldNumber = (Get-Content -LiteralPath $inputFile -Raw).Trim()
                if (($oldNumber -match '^\d+$') -and ((Get-TaskId -Decimal $oldNumber) -eq $task.task_id)) {
                    $exit = 0
                    if ($null -eq $old.exit_code -or -not [int]::TryParse([string]$old.exit_code, [ref]$exit)) { continue }
                    if (($exit -band 1) -ne 0) { continue }
                    if ($old.factor_found -eq $true -and ($old.divisor_verified -ne $true -or $exit -notin @(2, 6, 10, 14))) { continue }
                    if ($old.factor_found -ne $true -and $exit -notin @(0, 8)) { continue }

                    $record = [PSCustomObject]@{
                        task_id = $task.task_id
                        bell_expressions = @($task.bell_expressions.ToArray())
                        cofactor_fid = [string]$task.candidate.cofactor_fid
                        input_digits = [int]$task.candidate.cofactor_digits
                        b1 = $B1
                        curves = $Curves
                        factor_found = [bool]$old.factor_found
                        factor = $old.factor
                        cofactor_after_split = $old.cofactor
                        divisor_verified = [bool]$old.divisor_verified
                        factor_primality = [string]$old.factor_primality
                        elapsed_seconds = [double]$old.elapsed_seconds
                        ecm_result = $file.FullName
                        completed_at = [string]$old.completed_at
                        imported_existing_result = $true
                    }
                    $completedRecords.Add($record)
                    [void]$completedIds.Add($task.task_id)
                    Write-Host "Imported prior trial for $($task.bell_expressions -join ', '): factor_found=$($record.factor_found)" -ForegroundColor DarkCyan
                    $found = $true
                    break
                }
            }
            if ($found) { break }
        }
    }

    if ($completedRecords.Count -gt 0) {
        $state.completed = @($completedRecords.ToArray())
        Save-SweepState -State $state -Path $StatePath
    }
}

if ($projectBlocked.Count -gt 0) {
    Write-Warning "$($projectBlocked.Count) cofactor(s) were skipped because FactorDB lists reservation-managed projects."
    $projectBlocked | Format-Table bell_expression, cofactor_digits, cofactor_fid, projects -AutoSize -Wrap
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
    $taskCheckpointFinalized = $false

    try {
        & $ecmScript -QueuePath $singleQueuePath -BellExpression $bellExpression -B1 $B1 -Curves $Curves -SubmitToFactorDB:$SubmitToFactorDB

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
            if ($SubmitToFactorDB -and $ecmResult.submitted_to_factordb -ne $true) {
                throw "A divisor was found for $bellExpression but FactorDB did not confirm its submission. The task remains incomplete; inspect the ECM result before resuming."
            }
        }
        elseif ($ecmExitCode -notin @(0, 8)) {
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
            submitted_to_factordb = [bool]$ecmResult.submitted_to_factordb
            factordb_submission = $ecmResult.factordb_submission
            factordb_submission_error = $ecmResult.factordb_submission_error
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
        $taskCheckpointFinalized = $true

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
        $taskCheckpointFinalized = $true
        throw
    }
    finally {
        # Ctrl+C stops the pipeline, but PowerShell runs this finally block.
        # Persist the active task as interrupted; it is deliberately NOT added
        # to completed, so the next invocation retries it from its saved input.
        if (-not $taskCheckpointFinalized -and
            $null -ne $state.current_task -and
            [string]$state.current_task.task_id -eq [string]$task.task_id) {
            if ([string]$state.current_task.status -eq 'running') {
                $state.current_task.status = 'interrupted'
                $state.current_task.interrupted_at = (Get-Date).ToString('o')
            }
            if ([string]::IsNullOrWhiteSpace([string]$state.last_error)) {
                $state.last_error = "Task $($task.task_id) stopped before its completion checkpoint; it will be retried on resume."
            }
            Save-SweepState -State $state -Path $StatePath
        }
    }
}

$remaining = @($tasks | Where-Object { -not $completedIds.Contains($_.task_id) }).Count
Write-Host ""
Write-Host "ECM tasks completed this run: $processedThisRun"
Write-Host "New divisors found this run: $factorsThisRun"
Write-Host "Eligible tasks remaining: $remaining"
Write-Host "Persistent state: $StatePath"
Write-Host "ECM result files are stored under: $resultsDir"
if ($SubmitToFactorDB) {
    Write-Host 'FactorDB factor submission was enabled; only locally verified divisors were submitted.'
}
else {
    Write-Host 'FactorDB submission was disabled. Use -SubmitToFactorDB to enable it.'
}
