[CmdletBinding()]
param(
    [string]$Tables = 'C,U',
    [ValidateRange(1, 10000)][int]$MinDigits = 90,
    [ValidateRange(1, 10000)][int]$MaxDigits = 110,
    [ValidateRange(1, 50000)][int]$CountPerDigit = 3,
    [ValidateRange(1, 5)][int]$MaxRequestAttempts = 5,
    [string]$OutputDir = ''
)

$ErrorActionPreference = 'Stop'

if ($MaxDigits -lt $MinDigits) {
    throw 'MaxDigits must be greater than or equal to MinDigits.'
}

$allowedTables = @('C', 'CF', 'PRP', 'U', 'P')
$tableList = @($Tables -split '[,;\s]+' | ForEach-Object { $_.Trim().ToUpperInvariant() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)

if ($tableList.Count -eq 0) {
    throw 'Tables must contain at least one of: C, CF, PRP, U, P.'
}
$invalidTables = @($tableList | Where-Object { $allowedTables -notcontains $_ })
if ($invalidTables.Count -gt 0) {
    throw "Invalid table(s): $($invalidTables -join ', '). Allowed values: $($allowedTables -join ', ')."
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'results\sequence-frontier'
}
else {
    $OutputDir = [IO.Path]::GetFullPath($OutputDir)
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

$totalRequests = $tableList.Count * ($MaxDigits - $MinDigits + 1)
$requestIndex = 0
$rows = [System.Collections.Generic.List[object]]::new()
$requestLog = [System.Collections.Generic.List[object]]::new()
$seen = @{}
$stopAfterRateLimit = $false

Write-Host "Downloading random FactorDB candidates..." -ForegroundColor Cyan
Write-Host "Tables: $($tableList -join ', '); digits: $MinDigits..$MaxDigits; per table/digit: $CountPerDigit"
Write-Host "Requests: $totalRequests (one exact-digit sample per table and digit)"

foreach ($table in $tableList) {
    for ($digits = $MinDigits; $digits -le $MaxDigits; $digits++) {
        $requestIndex++
        $percent = [math]::Floor(100 * $requestIndex / $totalRequests)
        Write-Progress -Activity 'FactorDB candidate download' -Status "$table / $digits digits ($requestIndex/$totalRequests)" -PercentComplete $percent

        try {
            $response = Get-FactorDownload -Table $table -Digits $digits -Count $CountPerDigit -Random -Decimal -MaxAttempts $MaxRequestAttempts
            $batchRows = @(ConvertFrom-FactorDownload -Response $response -Table $table -RequestedDigits $digits -ExactDigits)

            foreach ($row in $batchRows) {
                $key = "$($row.table)|$($row.number)"
                if ($seen.ContainsKey($key)) {
                    continue
                }
                $seen[$key] = $true
                $rows.Add($row)
            }

            $partialValue = Get-FactorDbProperty -InputObject $response -Name 'partial'
            $partial = ($null -ne $partialValue -and [bool]$partialValue)
            $reportedCount = Get-FactorDbProperty -InputObject $response -Name 'count'
            $requestLog.Add([PSCustomObject][ordered]@{
                table            = $table
                requested_digits = $digits
                requested_count  = $CountPerDigit
                returned_count   = $batchRows.Count
                api_count        = $reportedCount
                partial          = $partial
                success          = $true
                error            = $null
            })

            if ($partial) {
                Write-Warning "FactorDB cut the $table / $digits-digit batch short at its time limit."
            }
        }
        catch {
            $failureText = $_.Exception.ToString()
            $statusCode = 0
            try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}

            if ($statusCode -eq 429 -or $failureText -match '(?i)HTTP\s*429|returned HTTP 429') {
                $requestLog.Add([PSCustomObject][ordered]@{
                    table            = $table
                    requested_digits = $digits
                    requested_count  = $CountPerDigit
                    returned_count   = 0
                    api_count        = $null
                    partial          = $false
                    success          = $false
                    error            = 'HTTP 429 rate limit'
                })
                $stopAfterRateLimit = $true
                Write-Warning 'FactorDB returned HTTP 429. Stopping requests immediately; saving candidates downloaded so far.'
                break
            }

            $transient = ($statusCode -ge 500 -and $statusCode -le 599) -or
                ($failureText -match '(?i)response ended prematurely|ResponseEnded|underlying connection was closed|connection.*(reset|aborted)|temporarily unavailable|timed out')

            if (-not $transient) {
                throw
            }

            $requestLog.Add([PSCustomObject][ordered]@{
                table            = $table
                requested_digits = $digits
                requested_count  = $CountPerDigit
                returned_count   = 0
                api_count        = $null
                partial          = $false
                success          = $false
                error            = $_.Exception.Message
            })
            Write-Warning "Skipping $table / $digits-digit sample after $MaxRequestAttempts attempts: $($_.Exception.Message)"
        }
    }

    if ($stopAfterRateLimit) {
        break
    }
}

Write-Progress -Activity 'FactorDB candidate download' -Completed

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutputDir "number-candidates-$stamp.json"
$csvPath = Join-Path $OutputDir "number-candidates-$stamp.csv"

$document = [PSCustomObject][ordered]@{
    schema_version  = 1
    source          = 'FactorDB JSON-RPC download'
    fetched_at      = (Get-Date).ToUniversalTime().ToString('o')
    filters         = [PSCustomObject][ordered]@{
        tables          = @($tableList)
        min_digits      = $MinDigits
        max_digits      = $MaxDigits
        count_per_digit = $CountPerDigit
        sampling        = 'random exact digit count'
        decimal_values  = $true
    }
    request_count   = $requestLog.Count
    successful_request_count = @($requestLog | Where-Object success).Count
    failed_request_count = @($requestLog | Where-Object { -not $_.success }).Count
    candidate_count = $rows.Count
    requests        = @($requestLog.ToArray())
    candidates      = @($rows.ToArray())
}

$json = $document | ConvertTo-Json -Depth 30
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))

if ($rows.Count -gt 0) {
    $rows | Export-Csv -LiteralPath $csvPath -Encoding utf8
}
else {
    'table,digits,number' | Set-Content -LiteralPath $csvPath -Encoding utf8
}

Write-Host ''
Write-Host "API requests:      $($requestLog.Count)"
Write-Host "Successful:         $(@($requestLog | Where-Object success).Count)"
Write-Host "Failed samples:     $(@($requestLog | Where-Object { -not $_.success }).Count)"
Write-Host "Unique candidates:  $($rows.Count)"
foreach ($table in $tableList) {
    $count = @($rows | Where-Object table -eq $table).Count
    Write-Host ("{0,-4} candidates: {1}" -f $table, $count)
}
Write-Host ''
Write-Host 'Saved:'
Write-Host $jsonPath
Write-Host $csvPath
Write-Host 'JSON preserves each integer as a decimal string. Do not round-trip the CSV through spreadsheet numeric cells.'
