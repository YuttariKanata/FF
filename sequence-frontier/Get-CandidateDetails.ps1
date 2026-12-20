[CmdletBinding()]
param(
    [string]$InputCsv = '',

    [ValidateRange(0, 50000)]
    [int]$MaxCandidates = 0,

    [string]$OutputDir = ''
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

if ([string]::IsNullOrWhiteSpace($InputCsv)) {
    $candidateFile = Get-ChildItem (Join-Path $repoRoot 'results\sequence-frontier') -Filter 'number-candidates-*.csv' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $candidateFile) {
        throw 'No candidate CSV found. Run Get-NumberCandidates.ps1 first or pass -InputCsv.'
    }
    $InputCsv = $candidateFile.FullName
}
else {
    $InputCsv = (Resolve-Path -LiteralPath $InputCsv).Path
}

$inputRows = @(Import-Csv -LiteralPath $InputCsv)
if ($inputRows.Count -eq 0) {
    throw "Candidate CSV is empty: $InputCsv"
}

foreach ($required in @('table', 'digits', 'number')) {
    if ($inputRows[0].PSObject.Properties.Name -notcontains $required) {
        throw "Candidate CSV is missing required column '$required'."
    }
}

if ($MaxCandidates -gt 0) {
    $inputRows = @($inputRows | Select-Object -First $MaxCandidates)
}

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'results\sequence-frontier'
}
else {
    $OutputDir = [IO.Path]::GetFullPath($OutputDir)
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

$records = [System.Collections.Generic.List[object]]::new()
$summary = [System.Collections.Generic.List[object]]::new()
$index = 0
$stoppedByRateLimit = $false

Write-Host "Inspecting $($inputRows.Count) candidates with get_number(detail=2, snfs=true)..." -ForegroundColor Cyan

foreach ($candidate in $inputRows) {
    $index++
    $number = [string]$candidate.number
    $digits = [int]$candidate.digits
    $table = [string]$candidate.table

    Write-Progress -Activity 'FactorDB candidate inspection' -Status "$table / $digits digits ($index/$($inputRows.Count))" -PercentComplete ([math]::Floor(100 * $index / $inputRows.Count))

    $record = [PSCustomObject][ordered]@{
        source_table = $table
        input_digits = $digits
        number       = $number
        result       = $null
        error        = $null
    }

    try {
        $detail = Get-FactorNumberDetails -Number $number -Detail 2 -IncludeSnfs
        $record.result = $detail
    }
    catch {
        $record.error = $_.Exception.Message
        Write-Warning "Lookup failed for candidate $index ($digits digits): $($record.error)"
        $records.Add($record)

        if ($record.error -match '(?i)HTTP 429') {
            $stoppedByRateLimit = $true
            break
        }
        continue
    }

    $records.Add($record)

    $idObject = Get-FactorDbProperty -InputObject $detail -Name 'id'
    $familiesObject = Get-FactorDbProperty -InputObject $detail -Name 'families'
    $familyRows = @(Get-FactorDbProperty -InputObject $familiesObject -Name 'rows')
    $projectRows = @(Get-FactorDbProperty -InputObject $detail -Name 'projects')
    $snfsObject = Get-FactorDbProperty -InputObject $detail -Name 'snfs'
    $snfsPolys = @(Get-FactorDbProperty -InputObject $snfsObject -Name 'polys')

    $familyLabels = @(
        foreach ($family in $familyRows) {
            $formula = [string](Get-FactorDbProperty -InputObject $family -Name 'formula')
            $description = [string](Get-FactorDbProperty -InputObject $family -Name 'description')
            if (-not [string]::IsNullOrWhiteSpace($formula)) {
                $formula
            }
            elseif (-not [string]::IsNullOrWhiteSpace($description)) {
                $description
            }
        }
    )

    $projectLabels = @(
        foreach ($project in $projectRows) {
            [string](Get-FactorDbProperty -InputObject $project -Name 'name')
        }
    )

    $polyDifficulties = @(
        foreach ($poly in $snfsPolys) {
            $difficulty = Get-FactorDbProperty -InputObject $poly -Name 'difficulty'
            if ($null -ne $difficulty) { [double]$difficulty }
        }
    )

    $summary.Add([PSCustomObject][ordered]@{
        index             = $index
        table             = $table
        digits            = [int](Get-FactorDbProperty -InputObject $detail -Name 'digits')
        status            = [string](Get-FactorDbProperty -InputObject $detail -Name 'status')
        fid               = [string](Get-FactorDbProperty -InputObject $idObject -Name 'fid')
        id_kind           = [string](Get-FactorDbProperty -InputObject $idObject -Name 'kind')
        term              = [string](Get-FactorDbProperty -InputObject $detail -Name 'term')
        perfect_power     = [bool](Get-FactorDbProperty -InputObject $detail -Name 'perfect_power')
        family_count      = [int](Get-FactorDbProperty -InputObject $familiesObject -Name 'total')
        families          = $familyLabels -join ' | '
        project_count     = $projectRows.Count
        projects          = $projectLabels -join ' | '
        snfs_poly_count   = $snfsPolys.Count
        snfs_best_difficulty = if ($polyDifficulties.Count -gt 0) { ($polyDifficulties | Measure-Object -Minimum).Minimum } else { $null }
        number            = $number
        error             = ''
    })

    if (($index % 5) -eq 0) {
        Write-Host "Inspected $index / $($inputRows.Count)"
    }
}

Write-Progress -Activity 'FactorDB candidate inspection' -Completed

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutputDir "candidate-details-$stamp.json"
$csvPath = Join-Path $OutputDir "candidate-details-$stamp.csv"

$document = [PSCustomObject][ordered]@{
    schema_version       = 1
    source               = 'FactorDB JSON-RPC get_number'
    fetched_at           = (Get-Date).ToUniversalTime().ToString('o')
    input_csv            = $InputCsv
    requested_candidates = $inputRows.Count
    inspected_candidates = $records.Count
    detail               = 2
    snfs                 = $true
    stopped_by_rate_limit = $stoppedByRateLimit
    records              = @($records.ToArray())
}

$json = $document | ConvertTo-Json -Depth 60
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))

if ($summary.Count -gt 0) {
    $summary | Export-Csv -LiteralPath $csvPath -Encoding utf8
}
else {
    'index,table,digits,status,fid,id_kind,term,perfect_power,family_count,families,project_count,projects,snfs_poly_count,snfs_best_difficulty,number,error' |
        Set-Content -LiteralPath $csvPath -Encoding utf8
}

Write-Host ''
Write-Host "Inspected: $($records.Count) / $($inputRows.Count)"
Write-Host "With family metadata: $(@($summary | Where-Object family_count -gt 0).Count)"
Write-Host "With SNFS polynomials: $(@($summary | Where-Object snfs_poly_count -gt 0).Count)"
Write-Host "With project metadata: $(@($summary | Where-Object project_count -gt 0).Count)"
if ($stoppedByRateLimit) {
    Write-Warning 'FactorDB rate limit reached. The JSON contains the completed prefix; wait before retrying the remaining candidates.'
}
Write-Host ''
Write-Host 'Saved:'
Write-Host $jsonPath
Write-Host $csvPath
