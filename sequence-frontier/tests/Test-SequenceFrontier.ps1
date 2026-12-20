$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot '..\SequenceFrontier.psm1'
$parseTargets = @(
    $modulePath
    (Join-Path $PSScriptRoot '..\Get-NumberCandidates.ps1')
    (Join-Path $PSScriptRoot '..\Get-CandidateDetails.ps1')
    (Join-Path $PSScriptRoot '..\Invoke-CandidateFactor.ps1')
    (Join-Path $PSScriptRoot '..\Invoke-FactorDbSweep.ps1')
    (Join-Path $PSScriptRoot '..\Show-FactorDbSequence.ps1')
    (Join-Path $PSScriptRoot '..\Find-FactorDbWalkCandidates.ps1')
    (Join-Path $PSScriptRoot '..\Invoke-FactorDbSequenceWalk.ps1')
    (Join-Path $PSScriptRoot '..\Get-FactorDbSweepSummary.ps1')
    (Join-Path $PSScriptRoot '..\Set-FactorDbToken.ps1')
)

foreach ($parseTarget in $parseTargets) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        $parseTarget,
        [ref]$tokens,
        [ref]$parseErrors
    )
    if ($parseErrors.Count -gt 0) {
        $details = $parseErrors | ForEach-Object {
            '{0}:{1}: {2}' -f $_.Extent.StartLineNumber, $_.Extent.StartColumnNumber, $_.Message
        }
        throw ('PowerShell parser errors in ' + $parseTarget + ': ' + ($details -join [Environment]::NewLine))
    }
}

Import-Module -Name $modulePath -Force

function Assert-Equal {
    param(
        [Parameter(Mandatory)][object]$Actual,
        [Parameter(Mandatory)][object]$Expected,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Actual -ne $Expected) {
        throw "$Message (expected '$Expected', got '$Actual')."
    }
}

$contributionsCommand = Get-Command Get-FactorDbContributions -ErrorAction SilentlyContinue
Assert-Equal -Actual ($null -ne $contributionsCommand) -Expected $true -Message 'Contributions wrapper is exported by the module'
$sequencesCommand = Get-Command Get-FactorDbSequences -ErrorAction SilentlyContinue
Assert-Equal -Actual ($null -ne $sequencesCommand) -Expected $true -Message 'Sequence listing wrapper is exported by the module'
$sequenceParserCommand = Get-Command ConvertFrom-FactorDbSequenceListing -ErrorAction SilentlyContinue
Assert-Equal -Actual ($null -ne $sequenceParserCommand) -Expected $true -Message 'Sequence listing parser is exported by the module'

$sequenceListCommand = Get-Command Get-FactorDbSequences -ErrorAction SilentlyContinue
Assert-Equal -Actual ($null -ne $sequenceListCommand.Parameters['All']) -Expected $true -Message 'All-start-range sequence paging is supported'
Assert-Equal -Actual ($null -ne $sequenceListCommand.Parameters['After']) -Expected $true -Message 'Sequence cursor paging is supported'

$sequenceEndsCommand = Get-Command Get-FactorDbSequenceEnds -ErrorAction SilentlyContinue
Assert-Equal -Actual ($null -ne $sequenceEndsCommand) -Expected $true -Message 'Sequence-end download wrapper is exported by the module'
$sequenceEndsParserCommand = Get-Command ConvertFrom-FactorDbSequenceEnds -ErrorAction SilentlyContinue
Assert-Equal -Actual ($null -ne $sequenceEndsParserCommand) -Expected $true -Message 'Sequence-end parser is exported by the module'

Assert-Equal -Actual ($null -ne (Get-Command ConvertFrom-FactorDbWalkListing -ErrorAction SilentlyContinue)) -Expected $true -Message 'Sequence walk listing parser is exported'
Assert-Equal -Actual ($null -ne (Get-Command Get-FactorDbSequences -ErrorAction SilentlyContinue)) -Expected $true -Message 'Sequence listing reader is exported'

$walkSequenceResponse = [PSCustomObject]@{
    sequences = @(
        [PSCustomObject]@{
            start = '692'
            start_id = '692'
            length = 181
            last_id = '123456789'
            tracked = $true
            end = [PSCustomObject]@{ kind = 'open' }
            factors = @(
                [PSCustomObject]@{ base = '3'; digits = 1; exponent = 1; status = 'P'; fid = '1' },
                [PSCustomObject]@{ base = ('7' * 79); digits = 79; exponent = 1; status = 'C'; fid = '2' },
                [PSCustomObject]@{ base = ('8' * 91); digits = 91; exponent = 2; status = 'C'; fid = '3' }
            )
        },
        [PSCustomObject]@{
            start = '693'
            start_id = '693'
            length = 10
            end = [PSCustomObject]@{ kind = 'cycle' }
            factors = @(
                [PSCustomObject]@{ base = ('9' * 80); digits = 80; exponent = 1; status = 'C'; fid = '4' }
            )
        }
    )
}
$walkCandidates = @(ConvertFrom-FactorDbWalkListing -Response $walkSequenceResponse -Type 144 -MinDigits 30 -MaxDigits 100)
Assert-Equal -Actual $walkCandidates.Count -Expected 1 -Message 'Walk discovery includes only open sequences with in-range C blockers'
Assert-Equal -Actual $walkCandidates[0].sequence_start -Expected '692' -Message 'Walk candidate retains the sequence start'
Assert-Equal -Actual $walkCandidates[0].sequence_length -Expected 181 -Message 'Walk candidate retains its current sequence length'
Assert-Equal -Actual $walkCandidates[0].sequence_tracked -Expected $true -Message 'Walk candidate retains tracked status'
Assert-Equal -Actual $walkCandidates[0].c_factor_count -Expected 2 -Message 'Walk candidate includes all eligible C blockers'
Assert-Equal -Actual $walkCandidates[0].min_c_digits -Expected 79 -Message 'Walk candidate ranks by smallest blocking C size'
Assert-Equal -Actual $walkCandidates[0].blockers[1].exponent -Expected 2 -Message 'Walk candidate retains C factor exponent'

$oversizedListing = [PSCustomObject]@{
    sequences = @(
        [PSCustomObject]@{
            start = '695'
            length = 20
            end = [PSCustomObject]@{ kind = 'open' }
            factors = @(
                [PSCustomObject]@{ base = ('9' * 200); digits = 1200; exponent = 1; status = 'C'; fid = '5' }
            )
        }
    )
}
$oversizedCandidates = @(
    ConvertFrom-FactorDbWalkListing -Response $oversizedListing -Type 54 -MinDigits 30 -MaxDigits 200
)
Assert-Equal -Actual $oversizedCandidates.Count -Expected 0 -Message 'Out-of-range abbreviated factors are filtered before base-length validation'

$inRangeMismatchListing = [PSCustomObject]@{
    sequences = @(
        [PSCustomObject]@{
            start = '696'
            length = 20
            end = [PSCustomObject]@{ kind = 'open' }
            factors = @(
                [PSCustomObject]@{ base = ('9' * 30); digits = 31; exponent = 1; status = 'C'; fid = '6' }
            )
        }
    )
}
$inRangeMismatchRejected = $false
try {
    ConvertFrom-FactorDbWalkListing -Response $inRangeMismatchListing -Type 54 -MinDigits 30 -MaxDigits 200
}
catch {
    $inRangeMismatchRejected = $true
}
Assert-Equal -Actual $inRangeMismatchRejected -Expected $true -Message 'In-range abbreviated or inconsistent factors are rejected'

Assert-Equal -Actual ($null -ne (Get-Command Get-FactorDbSequenceStatus -ErrorAction SilentlyContinue)) -Expected $true -Message 'Sequence status reader is exported'
Assert-Equal -Actual ($null -ne (Get-Command Get-FactorDbSequenceView -ErrorAction SilentlyContinue)) -Expected $true -Message 'Read-only sequence view is exported'
Assert-Equal -Actual ($null -ne (Get-Command Get-FactorDbSequenceTerms -ErrorAction SilentlyContinue)) -Expected $true -Message 'Sequence term reader is exported'
Assert-Equal -Actual ($null -ne (Get-Command Invoke-FactorDbSequenceExtension -ErrorAction SilentlyContinue)) -Expected $true -Message 'Sequence extension command is exported'
Assert-Equal -Actual ($null -ne (Get-Command Set-FactorDbSequenceTracking -ErrorAction SilentlyContinue)) -Expected $true -Message 'Sequence tracking command is exported'

$wireExpression = ConvertTo-FactorDbWireTarget -Start '692'
Assert-Equal -Actual $wireExpression.expr -Expected '692' -Message 'Decimal sequence start is encoded as a WireTarget expression'
$wireId = ConvertTo-FactorDbWireTarget -Start 'id:12345'
Assert-Equal -Actual $wireId.id -Expected 12345 -Message 'Explicit FactorDB IDs are encoded as WireTarget IDs'
[void](Invoke-FactorDbSequenceExtension -Start '692' -Type 144 -Steps 1 -WhatIf)
[void](Set-FactorDbSequenceTracking -Start '692' -Type 144 -Track $true -WhatIf)

$sequenceEndsResponse = [PSCustomObject]@{
    count = 3
    numbers = @(
        ('1' * 30),
        ('2' * 31),
        '2^100+1'
    )
}
$sequenceEndRows = @(ConvertFrom-FactorDbSequenceEnds -Response $sequenceEndsResponse -Type 144 -MinDigits 30 -MaxDigits 31 -Count 10)
Assert-Equal -Actual $sequenceEndRows.Count -Expected 2 -Message 'Sequence-end download keeps decimal blockers in the digit range'
Assert-Equal -Actual $sequenceEndRows[0].table -Expected 'C' -Message 'Sequence-end blockers are tagged as C candidates'
Assert-Equal -Actual $sequenceEndRows[0].sequence_type -Expected 144 -Message 'Sequence-end type provenance'
Assert-Equal -Actual $sequenceEndRows[0].digits -Expected 30 -Message 'Sequence-end decimal digit count'
Assert-Equal -Actual $sequenceEndRows[1].sequence_type_count -Expected 3 -Message 'Sequence-end type rarity count'

$walkView = [PSCustomObject]@{
    get = [PSCustomObject]@{
        length = 181
        terms = @(
            [PSCustomObject]@{
                index = 180
                factors = @(
                    [PSCustomObject]@{ base = '3'; digits = 1; exponent = 1; status = 'P' },
                    [PSCustomObject]@{ base = ('7' * 79); digits = 79; exponent = 1; status = 'C'; fid = '1100000016544336007' }
                )
            }
        )
    }
}
$viewBlockers = @(ConvertFrom-FactorDbSequenceViewFrontier -View $walkView -Type 144 -Start '692')
Assert-Equal -Actual $viewBlockers.Count -Expected 1 -Message 'Sequence view parser extracts C blockers'
Assert-Equal -Actual $viewBlockers[0].sequence_position -Expected '180' -Message 'Sequence view parser retains term index'
Assert-Equal -Actual $viewBlockers[0].digits -Expected 79 -Message 'Sequence view parser retains blocker digits'
Assert-Equal -Actual $viewBlockers[0].factor_id -Expected '1100000016544336007' -Message 'Sequence view parser retains FactorDB ID'

$invalidSequenceEndsRangeRejected = $false
try {
    ConvertFrom-FactorDbSequenceEnds -Response $sequenceEndsResponse -Type 144 -MinDigits 40 -MaxDigits 30
}
catch {
    $invalidSequenceEndsRangeRejected = $true
}
Assert-Equal -Actual $invalidSequenceEndsRangeRejected -Expected $true -Message 'Invalid sequence-end digit range rejected'

$response = [PSCustomObject]@{
    categories = @(
        [PSCustomObject]@{
            id = 1
            name = 'Powers'
            entries = @(
                [PSCustomObject]@{
                    name = 'small-C'
                    formula = '2^n-1'
                    parm = 'v=n'
                    oeis = 'A000225'
                    frontier = [PSCustomObject]@{
                        n = 11
                        open_digits = 60
                        open_count = 1
                        kind = 'C'
                    }
                },
                [PSCustomObject]@{
                    name = 'medium-CF'
                    formula = '3^n+1'
                    parm = 'v=n'
                    oeis = ''
                    frontier = [PSCustomObject]@{
                        n = 17
                        open_digits = 95
                        open_count = 2
                        kind = 'CF'
                    }
                },
                [PSCustomObject]@{
                    name = 'large-U'
                    formula = '5^n-1'
                    parm = 'v=n'
                    oeis = ''
                    frontier = [PSCustomObject]@{
                        n = 19
                        open_digits = 300
                        open_count = 1
                        kind = 'U'
                    }
                },
                [PSCustomObject]@{
                    name = 'too-large'
                    formula = '7^n+1'
                    parm = 'v=n'
                    oeis = ''
                    frontier = [PSCustomObject]@{
                        n = 23
                        open_digits = 600
                        open_count = 1
                        kind = 'C'
                    }
                },
                [PSCustomObject]@{
                    name = 'frontier-not-computed'
                    formula = '11^n-1'
                    parm = 'v=n'
                    oeis = ''
                }
            )
        }
    )
}

$defaultRows = @(
    Select-FactorTableFrontiers -Response $response -Kinds @('C', 'CF') -MinOpenDigits 80 -MaxOpenDigits 400
)

Assert-Equal -Actual $defaultRows.Count -Expected 1 -Message 'Default status and digit filters'
Assert-Equal -Actual $defaultRows[0].family -Expected 'medium-CF' -Message 'Selected family'
Assert-Equal -Actual $defaultRows[0].open_digits -Expected 95 -Message 'Open digit count'

$withUntested = @(
    Select-FactorTableFrontiers -Response $response -Kinds @('C', 'CF', 'U') -MinOpenDigits 80 -MaxOpenDigits 400
)

Assert-Equal -Actual $withUntested.Count -Expected 2 -Message 'Including U frontiers'

$sequenceResponse = [PSCustomObject]@{
    sequences = @(
        [PSCustomObject]@{
            start_id = '276'
            start = '276'
            length = 7
            end = 'open'
            factors = @(
                [PSCustomObject]@{ base = '1234567890123456789012345678901'; exponent = 1; status = 'C'; fid = '101' },
                [PSCustomObject]@{ base = '97'; exponent = 1; status = 'P'; fid = '102' }
            )
        },
        [PSCustomObject]@{
            start_id = '220'
            start = '220'
            length = 2
            end = 'open'
            factors = @(
                [PSCustomObject]@{ base = '98765432109876543210987654321012'; exponent = 2; status = 'U'; fid = '201' },
                [PSCustomObject]@{ base = '101'; exponent = 1; status = 'PRP'; fid = '202' }
            )
        }
    )
}
$sequenceCandidates = @(
    ConvertFrom-FactorDbSequenceListing -Response $sequenceResponse -Type 1 -Category 0 -Offset 0 -MinDigits 30 -MaxDigits 32
)
Assert-Equal -Actual $sequenceCandidates.Count -Expected 2 -Message 'Sequence blockers are extracted and digit-filtered'
Assert-Equal -Actual $sequenceCandidates[0].table -Expected 'C' -Message 'Sequence C blocker status'
Assert-Equal -Actual $sequenceCandidates[0].digits -Expected 31 -Message 'Sequence blocker digit count'
Assert-Equal -Actual $sequenceCandidates[0].sequence_length -Expected 7 -Message 'Sequence length metadata'
Assert-Equal -Actual $sequenceCandidates[1].table -Expected 'U' -Message 'Sequence U blocker status'
Assert-Equal -Actual $sequenceCandidates[1].factor_exponent -Expected 2 -Message 'Sequence blocker exponent metadata'
Assert-Equal -Actual $sequenceCandidates[1].sequence_position -Expected 2 -Message 'Sequence ordering is preserved'

$invalidSequenceRangeRejected = $false
try {
    ConvertFrom-FactorDbSequenceListing -Response $sequenceResponse -MinDigits 40 -MaxDigits 30
}
catch {
    $invalidSequenceRangeRejected = $true
}
Assert-Equal -Actual $invalidSequenceRangeRejected -Expected $true -Message 'Invalid sequence blocker digit range rejected'

$downloadResponse = [PSCustomObject]@{
    count = 2
    numbers = @(
        '123456789012345678901234567890',
        '987654321098765432109876543210'
    )
}
$downloadRows = @(ConvertFrom-FactorDownload -Response $downloadResponse -Table C -RequestedDigits 30 -ExactDigits)
Assert-Equal -Actual $downloadRows.Count -Expected 2 -Message 'Download row count'
Assert-Equal -Actual $downloadRows[0].table -Expected 'C' -Message 'Download table status'
Assert-Equal -Actual $downloadRows[0].digits -Expected 30 -Message 'Download digit count'
Assert-Equal -Actual $downloadRows[0].number -Expected '123456789012345678901234567890' -Message 'Decimal string remains exact'

$invalidDecimalResponse = [PSCustomObject]@{ numbers = @('12345+1') }
$invalidDecimalRejected = $false
try {
    ConvertFrom-FactorDownload -Response $invalidDecimalResponse -Table U -RequestedDigits 6
}
catch {
    $invalidDecimalRejected = $true
}
Assert-Equal -Actual $invalidDecimalRejected -Expected $true -Message 'Non-decimal response rejected'

$wrongDigitsResponse = [PSCustomObject]@{ numbers = @('1234') }
$wrongDigitsRejected = $false
try {
    ConvertFrom-FactorDownload -Response $wrongDigitsResponse -Table C -RequestedDigits 5 -ExactDigits
}
catch {
    $wrongDigitsRejected = $true
}
Assert-Equal -Actual $wrongDigitsRejected -Expected $true -Message 'Wrong exact digit count rejected'

$invalidModeRejected = $false
try {
    Get-FactorDownload -Table C -Digits 100 -Random -RandomLast
}
catch {
    $invalidModeRejected = $true
}
Assert-Equal -Actual $invalidModeRejected -Expected $true -Message 'Conflicting download modes rejected before network access'

$invalidRetryCountRejected = $false
try {
    Get-FactorDownload -Table C -Digits 100 -MaxAttempts 6
}
catch {
    $invalidRetryCountRejected = $true
}
Assert-Equal -Actual $invalidRetryCountRejected -Expected $true -Message 'Download retry count is bounded before network access'


$snfsDetailRejected = $false
try {
    Get-FactorNumberDetails -Number '123456789' -Detail 1 -IncludeSnfs
}
catch {
    $snfsDetailRejected = $true
}
Assert-Equal -Actual $snfsDetailRejected -Expected $true -Message 'SNFS lookup requires detail level 2'

$invalidNumberRejected = $false
try {
    Get-FactorNumberDetails -Number '12345+1' -Detail 2 -IncludeSnfs
}
catch {
    $invalidNumberRejected = $true
}
Assert-Equal -Actual $invalidNumberRejected -Expected $true -Message 'Number lookup accepts decimal strings only'


$exactFactorization = Test-FactorDbFactorList -Number '77' -Factors @('7', '11')
Assert-Equal -Actual $exactFactorization.complete -Expected $true -Message 'Exact factor product verification'
Assert-Equal -Actual $exactFactorization.remaining_cofactor -Expected '1' -Message 'Exact factorization remainder'

$partialFactorization = Test-FactorDbFactorList -Number '77' -Factors @('7')
Assert-Equal -Actual $partialFactorization.complete -Expected $false -Message 'Partial factorization status'
Assert-Equal -Actual $partialFactorization.remaining_cofactor -Expected '11' -Message 'Partial factorization remainder'

$wrongFactorRejected = $false
try {
    Test-FactorDbFactorList -Number '77' -Factors @('10')
}
catch {
    $wrongFactorRejected = $true
}
Assert-Equal -Actual $wrongFactorRejected -Expected $true -Message 'Non-divisor rejected before submission'

$trivialFactorRejected = $false
try {
    Test-FactorDbFactorList -Number '77' -Factors @('77')
}
catch {
    $trivialFactorRejected = $true
}
Assert-Equal -Actual $trivialFactorRejected -Expected $true -Message 'Whole-number factor rejected'

Write-Host 'All SequenceFrontier and FactorDB reporting tests passed.' -ForegroundColor Green
