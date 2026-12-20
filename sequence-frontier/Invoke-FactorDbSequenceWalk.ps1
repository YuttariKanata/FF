[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Start,

    [ValidateRange(1, 100000)]
    [int]$Type = 144,

    [ValidateRange(1, 1000)]
    [int]$MaxTerms = 10,

    [ValidateRange(1, 1000)]
    [int]$MaxFactorAttempts = 100,

    [ValidateRange(1, 10000)]
    [int]$MinFactorDigits = 30,

    [ValidateRange(1, 10000)]
    [int]$MaxFactorDigits = 1000,

    [ValidateRange(1, 16)]
    [int]$Threads = 8,

    [ValidateRange(60, 86400)]
    [int]$NfsRuntimeSeconds = 900,

    [ValidateRange(60, 86400)]
    [int]$MaxRuntimeSeconds = 1800,

    [ValidateRange(1, 120)]
    [int]$PollSeconds = 3,

    [ValidateRange(1, 120)]
    [int]$PollAttempts = 20,

    [switch]$ExtendUntracked,
    [switch]$NoSubmit,
    [switch]$NoCredit,
    [switch]$RetryPreviouslyAttempted
)

$ErrorActionPreference = 'Stop'
if ($MaxFactorDigits -lt $MinFactorDigits) {
    throw 'MaxFactorDigits must be greater than or equal to MinFactorDigits.'
}

$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$resultsRoot = if ($env:FF_RESULTS_DIR) { $env:FF_RESULTS_DIR } else { Join-Path $repoRoot 'results' }
$walkDir = Join-Path $resultsRoot ("sequence-frontier\walk\type-{0}-start-{1}" -f $Type, (($Start -replace '[^0-9A-Za-z_-]', '_').Trim('_')))
New-Item -ItemType Directory -Force -Path $walkDir | Out-Null

$attemptedNumbers = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$factorAttempts = 0
$termsAdvanced = 0
$initialStatus = Get-FactorDbSequenceStatus -Start $Start -Type $Type
$initialLength = [int](Get-FactorDbProperty -InputObject $initialStatus -Name 'length')
$lastLength = $initialLength

Write-Host ''
Write-Host ("Sequence walk: type {0}, start {1}" -f $Type, $Start) -ForegroundColor Cyan
Write-Host ("Recorded length: {0}; tracked: {1}; can_extend: {2}" -f
    $initialLength,
    (Get-FactorDbProperty -InputObject $initialStatus -Name 'tracked'),
    (Get-FactorDbProperty -InputObject $initialStatus -Name 'can_extend'))
Write-Host ("Target: up to {0} new terms; C factors {1}..{2} digits." -f $MaxTerms, $MinFactorDigits, $MaxFactorDigits)

while ($termsAdvanced -lt $MaxTerms -and $factorAttempts -lt $MaxFactorAttempts) {
    $status = Get-FactorDbSequenceStatus -Start $Start -Type $Type
    $currentLengthValue = Get-FactorDbProperty -InputObject $status -Name 'length'
    $currentLength = if ($null -eq $currentLengthValue) { $lastLength } else { [int]$currentLengthValue }
    $end = Get-FactorDbProperty -InputObject $status -Name 'end'
    $endKind = [string](Get-FactorDbProperty -InputObject $end -Name 'kind')

    if ($endKind -ne 'open') {
        Write-Host "Sequence is no longer open (end=$endKind). Stopping." -ForegroundColor Yellow
        break
    }

    if ($currentLength -gt $lastLength) {
        $delta = $currentLength - $lastLength
        $termsAdvanced += $delta
        $lastLength = $currentLength
        Write-Host ("Sequence advanced by {0} term(s); current length={1}; total new terms={2}/{3}." -f
            $delta, $currentLength, $termsAdvanced, $MaxTerms) -ForegroundColor Green
        if ($termsAdvanced -ge $MaxTerms) {
            break
        }
    }

    $view = Get-FactorDbSequenceView -Start $Start -Type $Type -Part last
    $frontierRows = @(
        ConvertFrom-FactorDbSequenceViewFrontier -View $view -Type $Type -Start $Start |
            Where-Object { $_.digits -ge $MinFactorDigits -and $_.digits -le $MaxFactorDigits } |
            Sort-Object digits, number
    )

    if ($frontierRows.Count -gt 0) {
        $blocker = $frontierRows |
            Where-Object { -not $attemptedNumbers.Contains([string]$_.number) } |
            Select-Object -First 1

        if ($null -eq $blocker) {
            $numbers = @($frontierRows | ForEach-Object { $_.number }) -join ', '
            Write-Warning "The current term is still blocked by C factor(s) already attempted in this walk: $numbers. Stopping to avoid repeating an unsuccessful job."
            break
        }

        $currentTermIndex = $blocker.sequence_position
        Write-Host ''
        Write-Host ("Current frontier: term {0}; {1} C factor(s); choosing the smallest unattempted C ({2} digits)." -f
            $currentTermIndex, $frontierRows.Count, $blocker.digits) -ForegroundColor Cyan
        Write-Host ("  C = {0}" -f $blocker.number)

        $numberInfo = Get-FactorNumberDetails -Number $blocker.number -Detail 0
        $numberStatus = [string](Get-FactorDbProperty -InputObject $numberInfo -Name 'status')
        if ($numberStatus -ne 'C') {
            Write-Host "FactorDB status is '$numberStatus'; refreshing the sequence frontier instead of factoring a stale C." -ForegroundColor Yellow
            [void]$attemptedNumbers.Add([string]$blocker.number)
            continue
        }

        $attemptedNumbers.Add([string]$blocker.number) | Out-Null
        $factorAttempts++

        $candidatePath = Join-Path $walkDir ("term-{0}-candidate-{1:D4}-{2}d-{3}.csv" -f
            $currentTermIndex, $factorAttempts, $blocker.digits, $blocker.number.Substring(0, [math]::Min(12, $blocker.number.Length)))

        $candidate = [PSCustomObject][ordered]@{
            table = 'C'
            digits = $blocker.digits
            number = $blocker.number
            sequence_type = $Type
            sequence_types = [string]$Type
            sequence_type_count = 1
            sequence_type_limited = $false
            sequence_category = ''
            sequence_position = [string]$currentTermIndex
            sequence_start = $Start
            sequence_start_id = ''
            sequence_length = $currentLength
            sequence_end = 'open'
            factor_exponent = $blocker.factor_exponent
            factor_id = $blocker.factor_id
        }
        $candidate | Export-Csv -LiteralPath $candidatePath -Encoding utf8

        Write-Host ("Starting the existing YAFU/FactorDB pipeline for C #{0}." -f $factorAttempts) -ForegroundColor Cyan
        $sweepPath = Join-Path $PSScriptRoot 'Invoke-FactorDbSweep.ps1'
        $sweepArgs = @{
            Source = 'Sequences'
            InputCsv = $candidatePath
            MinDigits = $MinFactorDigits
            MaxDigits = $MaxFactorDigits
            MaxCandidates = 1
            Threads = $Threads
            NfsRuntimeSeconds = $NfsRuntimeSeconds
            MaxRuntimeSeconds = $MaxRuntimeSeconds
            NoSummary = $true
        }
        if ($NoSubmit) { $sweepArgs['NoSubmit'] = $true }
        if ($NoCredit) { $sweepArgs['NoCredit'] = $true }
        if ($RetryPreviouslyAttempted) { $sweepArgs['RetryPreviouslyAttempted'] = $true }
        & $sweepPath @sweepArgs

        Start-Sleep -Milliseconds 650
        $after = Get-FactorNumberDetails -Number $blocker.number -Detail 0
        $afterStatus = [string](Get-FactorDbProperty -InputObject $after -Name 'status')
        Write-Host "FactorDB status for this C after the attempt: $afterStatus"

        if ($afterStatus -eq 'C') {
            Write-Warning 'This C remains unfactored. The sequence cannot advance until a factor is found; stopping this walk.'
            break
        }

        continue
    }

    $canExtend = [bool](Get-FactorDbProperty -InputObject $status -Name 'can_extend')
    $tracked = [bool](Get-FactorDbProperty -InputObject $status -Name 'tracked')

    if (-not $canExtend) {
        $lastView = Get-FactorDbProperty -InputObject $view -Name 'get'
        $lastTerm = @(Get-FactorDbProperty -InputObject $lastView -Name 'terms') | Select-Object -Last 1
        $remainingFactors = @(Get-FactorDbProperty -InputObject $lastTerm -Name 'factors')
        $remainingSummary = @($remainingFactors | ForEach-Object {
            $s = [string](Get-FactorDbProperty -InputObject $_ -Name 'status')
            $b = [string](Get-FactorDbProperty -InputObject $_ -Name 'base')
            "${s}:$($b.Length)d"
        }) -join ', '
        Write-Warning "No eligible decimal C remains, but the sequence still cannot extend. Remaining frontier factors: $remainingSummary"
        break
    }

    if ($tracked) {
        Write-Host ("The frontier is fully factored. Waiting for the tracked sequence to advance (length {0})..." -f $currentLength) -ForegroundColor Cyan
        $advanced = $false
        for ($poll = 1; $poll -le $PollAttempts; $poll++) {
            Start-Sleep -Seconds $PollSeconds
            $pollStatus = Get-FactorDbSequenceStatus -Start $Start -Type $Type
            $pollLengthValue = Get-FactorDbProperty -InputObject $pollStatus -Name 'length'
            $pollLength = if ($null -eq $pollLengthValue) { $currentLength } else { [int]$pollLengthValue }
            Write-Progress -Id 3 -Activity 'Waiting for tracked sequence advancement' -Status ("Poll {0}/{1}; length={2}" -f $poll, $PollAttempts, $pollLength) -PercentComplete ([math]::Floor(100 * $poll / $PollAttempts))
            if ($pollLength -gt $currentLength) {
                Write-Progress -Id 3 -Activity 'Waiting for tracked sequence advancement' -Completed
                $advanced = $true
                break
            }
        }
        Write-Progress -Id 3 -Activity 'Waiting for tracked sequence advancement' -Completed
        if (-not $advanced) {
            Write-Warning 'The sequence is tracked and its frontier is clear, but its recorded length did not change within the polling window. Re-run the walk to continue later.'
            break
        }
        continue
    }

    if ($ExtendUntracked) {
        Write-Host 'The frontier is fully factored; explicitly extending this untracked sequence by one term.' -ForegroundColor Cyan
        $extension = Invoke-FactorDbSequenceExtension -Start $Start -Type $Type -Steps 1
        $added = Get-FactorDbProperty -InputObject $extension -Name 'terms'
        Write-Host 'Extension request completed.'
        continue
    }

    Write-Warning 'The frontier is fully factored but the sequence is not tracked. Re-run with -ExtendUntracked to explicitly create the next term.'
    break
}

$finalStatus = Get-FactorDbSequenceStatus -Start $Start -Type $Type
$finalLengthValue = Get-FactorDbProperty -InputObject $finalStatus -Name 'length'
$finalLength = if ($null -eq $finalLengthValue) { $lastLength } else { [int]$finalLengthValue }
Write-Host ''
Write-Host 'Sequence walk summary' -ForegroundColor Cyan
Write-Host "  type: $Type"
Write-Host "  start: $Start"
Write-Host "  initial length: $initialLength"
Write-Host "  final length: $finalLength"
Write-Host "  new terms: $([math]::Max(0, $finalLength - $initialLength))"
Write-Host "  C factor attempts: $factorAttempts"
Write-Host "  tracked: $(Get-FactorDbProperty -InputObject $finalStatus -Name 'tracked')"
Write-Host "  can_extend: $(Get-FactorDbProperty -InputObject $finalStatus -Name 'can_extend')"
Write-Host "  walk artifacts: $walkDir"
