[CmdletBinding()]
param(
    [string]$InputJson = '',
    [string]$OutputDir = ''
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if ($env:FF_ROOT) {
    $configuredRoot = [IO.Path]::GetFullPath($env:FF_ROOT)
    if (-not [string]::Equals(
        $configuredRoot.TrimEnd('\','/'),
        $repoRoot.TrimEnd('\','/'),
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "FF_ROOT points to '$configuredRoot', but this script belongs to '$repoRoot'. Run .\src\set_ff_environment.ps1."
    }
}

$dataDir = Join-Path $repoRoot 'data'
$outputDir = if ([string]::IsNullOrWhiteSpace($OutputDir)) { $dataDir } else { [IO.Path]::GetFullPath($OutputDir) }
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

# ---------------------------------------------------------------------------
# Input snapshot
# ---------------------------------------------------------------------------

if ([string]::IsNullOrWhiteSpace($InputJson)) {
    $sourceFile = Get-ChildItem -LiteralPath $dataDir -Filter 'bell-B-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $sourceFile) {
        throw "No bell-B-*.json snapshot found in $dataDir. Run fetch_bell_family.ps1 first."
    }
    $InputJson = $sourceFile.FullName
}

$InputJson = (Resolve-Path -LiteralPath $InputJson).Path
$family = Get-Content -LiteralPath $InputJson -Raw | ConvertFrom-Json -Depth 100
$members = @($family.members)
if ($members.Count -eq 0) {
    throw 'The family snapshot contains no members.'
}

# ---------------------------------------------------------------------------
# FactorDB JSON-RPC client
# Current API methods used: get_number, get_factors.
# ---------------------------------------------------------------------------

$script:LastFdbCall = $null
$script:RecordsByFid = @{}
$script:RecordsByDecimal = @{}
$script:FdbUri = 'https://factordb.com:4059/rpc'
$script:FdbHeaders = @{}
$token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
if (-not [string]::IsNullOrWhiteSpace($token)) {
    $script:FdbHeaders['X-Fdb-User-Token'] = $token
}
$script:Tasks = [System.Collections.Generic.List[object]]::new()

function Invoke-FdbRpc {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][hashtable]$Params
    )

    if ($null -ne $script:LastFdbCall) {
        $elapsed = ((Get-Date) - $script:LastFdbCall).TotalMilliseconds
        $waitMs = [math]::Ceiling(650 - $elapsed)
        if ($waitMs -gt 0) {
            Start-Sleep -Milliseconds ([int]$waitMs)
        }
    }

    $request = @{
        jsonrpc = '2.0'
        id      = 1
        method  = $Method
        params  = $Params
    }
    $body = $request | ConvertTo-Json -Depth 40 -Compress

    $maxAttempts = 3
    $response = $null

    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        if ($null -ne $script:LastFdbCall) {
            $elapsed = ((Get-Date) - $script:LastFdbCall).TotalMilliseconds
            $waitMs = [math]::Ceiling(650 - $elapsed)
            if ($waitMs -gt 0) {
                Start-Sleep -Milliseconds ([int]$waitMs)
            }
        }

        # Count failed requests too, so retries continue to respect the API pacing.
        $script:LastFdbCall = Get-Date

        try {
            $response = Invoke-RestMethod -Uri $script:FdbUri -Method Post -UserAgent 'FF-BellFactor/0.6 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60 -Headers $script:FdbHeaders -HttpVersion ([Version]'1.1') -DisableKeepAlive
            break
        }
        catch {
            $statusCode = $null
            try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}

            if ($statusCode -eq 429) {
                throw 'FactorDB returned HTTP 429. Stop requests and retry later; this is not retried automatically.'
            }

            $exceptionText = $_.Exception.ToString()
            $transient = ($statusCode -ge 500 -and $statusCode -le 599) -or
                ($exceptionText -match '(?i)response ended prematurely|ResponseEnded|underlying connection was closed|connection.*(reset|aborted)|temporarily unavailable|timed out')

            if (-not $transient -or $attempt -ge $maxAttempts) {
                throw
            }

            $delaySeconds = [int](2 * [math]::Pow(2, $attempt - 1))
            Write-Warning "Temporary FactorDB transport failure during '$Method' (attempt $attempt/$maxAttempts). Retrying in $delaySeconds seconds."
            Start-Sleep -Seconds $delaySeconds
        }
    }

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }
    if ($null -eq $response.result) {
        throw "FactorDB returned no result for '$Method'."
    }

    return $response.result
}

function Get-FdbNumber {
    param(
        [Parameter(Mandatory)][string]$Decimal,
        [ValidateRange(0, 2)][int]$Detail = 1
    )

    if ($script:RecordsByDecimal.ContainsKey($Decimal)) {
        return $script:RecordsByDecimal[$Decimal]
    }

    try {
        $record = Invoke-FdbRpc -Method 'get_number' -Params @{
            target  = @{ expr = $Decimal }
            decimal = $true
            detail  = $Detail
        }
    }
    catch {
        throw "FactorDB get_number failed for expression '$Decimal': $($_.Exception.Message)"
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$record.decimal)) {
        $script:RecordsByDecimal[$Decimal] = $record
    }
    $fid = Get-RecordFid -Record $record
    if (-not [string]::IsNullOrWhiteSpace($fid)) {
        $script:RecordsByFid[$fid] = $record
    }

    return $record
}

function Get-FdbNumberById {
    param([Parameter(Mandatory)][string]$Fid)

    if ($script:RecordsByFid.ContainsKey($Fid)) {
        return $script:RecordsByFid[$Fid]
    }

    $numericId = [long]0
    $ok = [long]::TryParse(
        $Fid,
        [Globalization.NumberStyles]::None,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$numericId
    )
    if (-not $ok) {
        throw "FactorDB id is not a signed 64-bit integer: '$Fid'."
    }

    # Detail 1 returns factors and project reservations in the same lookup.
    # Cache it so resolving the decimal and expanding this node never repeats
    # the same FactorDB request.
    try {
        $record = Invoke-FdbRpc -Method 'get_number' -Params @{
            target  = @{ id = $numericId }
            decimal = $true
            detail  = 1
        }
    }
    catch {
        throw "FactorDB get_number failed for id $Fid: $($_.Exception.Message)"
    }

    $script:RecordsByFid[$Fid] = $record
    if (-not [string]::IsNullOrWhiteSpace([string]$record.decimal)) {
        $script:RecordsByDecimal[[string]$record.decimal] = $record
    }

    return $record
}

function Get-FdbField {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $Object) { return $null }

    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in $Object.Keys) {
            if ([string]$key -ieq $Name) { return $Object[$key] }
        }
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function ConvertTo-DecimalText {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return '' }
    return [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-BigInteger {
    param([Parameter(Mandatory)][string]$Decimal)

    if ($Decimal -notmatch '^\d+$') {
        throw "Expected a nonnegative decimal integer, got '$Decimal'."
    }

    return [System.Numerics.BigInteger]::Parse(
        $Decimal,
        [Globalization.NumberStyles]::None,
        [Globalization.CultureInfo]::InvariantCulture
    )
}

function ConvertTo-PositiveExponent {
    param([AllowNull()][object]$Value)

    # FactorDB may omit exponent for an ordinary first-power factor.
    if ($null -eq $Value) { return 1 }

    $text = ConvertTo-DecimalText $Value
    if ([string]::IsNullOrWhiteSpace($text)) { return 1 }
    if ($text -notmatch '^\d+$') {
        throw "Invalid factor exponent '$text'."
    }

    $exponent = 0
    $ok = [int]::TryParse(
        $text,
        [Globalization.NumberStyles]::None,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$exponent
    )
    if (-not $ok -or $exponent -lt 1 -or $exponent -gt 1000) {
        throw "Factor exponent is outside the supported range: '$text'."
    }

    return $exponent
}

function Get-RecordFid {
    param([AllowNull()][object]$Record)

    $id = Get-FdbField $Record 'id'
    $fid = Get-FdbField $id 'fid'
    if ($null -ne $fid) { return (ConvertTo-DecimalText $fid) }

    if ($id -is [string] -or $id -is [ValueType]) {
        return (ConvertTo-DecimalText $id)
    }

    return ''
}

function Get-FdbFactorRows {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$Decimal,
        [string]$Fid = ''
    )

    $rows = @($Record.factors)
    if ($rows.Count -gt 0) { return ,$rows }

    # For stored factor nodes, continue by their exact FactorDB id.
    $target = @{ expr = $Decimal }
    if (-not [string]::IsNullOrWhiteSpace($Fid)) {
        $numericId = [long]0
        if (-not [long]::TryParse($Fid, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$numericId)) {
            throw "FactorDB id is not a signed 64-bit integer: '$Fid'."
        }
        $target = @{ id = $numericId }
    }

    $result = Invoke-FdbRpc -Method 'get_factors' -Params @{
        target = $target
    }

    $rows = @($result.factors)
    if ($rows.Count -eq 0) {
        throw "FactorDB returned no factor rows for status '$($Record.status)' ($($Decimal.Length) digits)."
    }

    return ,$rows
}

function Get-ExactFactorDecimal {
    param([Parameter(Mandatory)][object]$Factor)

    $base = ConvertTo-DecimalText (Get-FdbField $Factor 'base')
    $digitsRaw = Get-FdbField $Factor 'digits'
    $digits = 0
    if ($null -ne $digitsRaw) {
        $digitsText = ConvertTo-DecimalText $digitsRaw
        if ($digitsText -match '^\d+$') {
            [void][int]::TryParse($digitsText, [ref]$digits)
        }
    }

    if ($base -match '^\d+$' -and ($digits -eq 0 -or $base.Length -eq $digits)) {
        return $base
    }

    $fid = ConvertTo-DecimalText (Get-FdbField $Factor 'fid')
    if (-not [string]::IsNullOrWhiteSpace($fid)) {
        $record = Get-FdbNumberById -Fid $fid
        $full = ConvertTo-DecimalText $record.decimal

        if ($full -match '^\d+$') {
            if ($digits -gt 0 -and $full.Length -ne $digits) {
                throw "FactorDB returned a digit-count mismatch for factor id $fid."
            }
            return $full
        }
    }

    return $null
}

function Get-FactorProduct {
    param([Parameter(Mandatory)][object[]]$Factors)

    $product = [System.Numerics.BigInteger]::One
    foreach ($factor in $Factors) {
        $value = ConvertTo-BigInteger -Decimal ([string]$factor.decimal)
        $power = [System.Numerics.BigInteger]::Pow($value, [int]$factor.exponent)
        $product = [System.Numerics.BigInteger]::Multiply($product, $power)
    }
    return $product
}

function Resolve-FactorRows {
    param(
        [Parameter(Mandatory)][object[]]$Rows,
        [Parameter(Mandatory)][string]$ParentDecimal
    )

    $parentInteger = ConvertTo-BigInteger -Decimal $ParentDecimal
    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($row in $Rows) {
        $exponent = ConvertTo-PositiveExponent (Get-FdbField $row 'exponent')
        $entries.Add([PSCustomObject]@{
            decimal  = $null
            exponent = $exponent
            status   = [string](Get-FdbField $row 'status')
            fid      = ConvertTo-DecimalText (Get-FdbField $row 'fid')
            digits   = [int](Get-FdbField $row 'digits')
            raw      = $row
        })
    }

    # First use exact factor values already present in the family response.
    # Do not issue an API request just to obtain the one remaining cofactor:
    # the exact parent product determines it by integer division.
    $missing = [System.Collections.Generic.List[int]]::new()
    for ($i = 0; $i -lt $entries.Count; $i++) {
        $base = ConvertTo-DecimalText (Get-FdbField $entries[$i].raw 'base')
        if ($base -match '^\d+$' -and ($entries[$i].digits -eq 0 -or $base.Length -eq $entries[$i].digits)) {
            $entries[$i].decimal = $base
        }
        else {
            $missing.Add($i)
        }
    }

    $reconstructIndex = -1
    $openIndices = @($missing | Where-Object {
        $entries[$_].status -in @('C', 'CF', 'X', 'U', '') -and
        $entries[$_].exponent -eq 1
    })
    if ($openIndices.Count -eq 1) {
        $reconstructIndex = [int]$openIndices[0]
    }
    elseif ($missing.Count -eq 1 -and $entries[$missing[0]].exponent -eq 1) {
        $reconstructIndex = [int]$missing[0]
    }

    # Fetch only the other preview factors. This is usually the large known
    # prime factors; the unique open cofactor is recovered after these values
    # are known, then independently checked against FactorDB's digit count.
    foreach ($index in @($missing.ToArray())) {
        if ($index -eq $reconstructIndex) { continue }
        $exact = Get-ExactFactorDecimal -Factor $entries[$index].raw
        if ([string]::IsNullOrWhiteSpace($exact)) {
            throw "Preview-only factor at row $index has no retrievable full decimal value."
        }
        $entries[$index].decimal = $exact
    }

    if ($reconstructIndex -ge 0) {
        $entry = $entries[$reconstructIndex]
        $knownProduct = [System.Numerics.BigInteger]::One
        $allKnown = $true

        for ($i = 0; $i -lt $entries.Count; $i++) {
            if ($i -eq $reconstructIndex) { continue }
            if ([string]::IsNullOrWhiteSpace([string]$entries[$i].decimal)) {
                $allKnown = $false
                break
            }
            $known = ConvertTo-BigInteger -Decimal ([string]$entries[$i].decimal)
            $power = [System.Numerics.BigInteger]::Pow($known, [int]$entries[$i].exponent)
            $knownProduct = [System.Numerics.BigInteger]::Multiply($knownProduct, $power)
        }

        if ($allKnown -and $knownProduct -gt [System.Numerics.BigInteger]::One) {
            $remainder = [System.Numerics.BigInteger]::Zero
            $recovered = [System.Numerics.BigInteger]::DivRem($parentInteger, $knownProduct, [ref]$remainder)

            if ($remainder.IsZero -and $recovered -gt 1) {
                $recoveredText = $recovered.ToString([Globalization.CultureInfo]::InvariantCulture)
                if ($entry.digits -gt 0 -and $entry.digits -ne $recoveredText.Length) {
                    throw 'Recovered factor digit count does not match FactorDB metadata.'
                }
                $entry.decimal = $recoveredText
                Write-Host "  Reconstructed one preview-only factor ($($recoveredText.Length) digits)." -ForegroundColor Cyan
            }
        }
    }

    # If the exact product did not determine the selected row, retrieve it by
    # its FactorDB id. The request also loads its factors/projects and is cached.
    for ($i = 0; $i -lt $entries.Count; $i++) {
        if ([string]::IsNullOrWhiteSpace([string]$entries[$i].decimal)) {
            $exact = Get-ExactFactorDecimal -Factor $entries[$i].raw
            if ([string]::IsNullOrWhiteSpace($exact)) {
                throw "Preview-only factor at row $i has no retrievable full decimal value."
            }
            $entries[$i].decimal = $exact
        }
    }

    $normalized = @($entries.ToArray())
    if ((Get-FactorProduct -Factors $normalized) -ne $parentInteger) {
        throw 'The exact product of FactorDB factor rows does not equal the parent integer.'
    }

    return ,$normalized
}

function Add-OpenCofactor {
    param(
        [Parameter(Mandatory)][string]$Decimal,
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$BellExpression,
        [Parameter(Mandatory)][string]$ParentDecimal,
        [Parameter(Mandatory)][string]$ParentFid,
        [Parameter(Mandatory)][int]$Multiplicity,
        [Parameter(Mandatory)][string]$Path
    )

    if ($Record.status -ne 'C') {
        throw "Internal error: Add-OpenCofactor received status '$($Record.status)'."
    }

    $recordDecimal = ConvertTo-DecimalText $Record.decimal
    if (-not [string]::IsNullOrWhiteSpace($recordDecimal) -and $recordDecimal -ne $Decimal) {
        throw "Current FactorDB decimal changed for $BellExpression at $Path."
    }

    $projects = @($Record.projects | Where-Object { $null -ne $_ })
    $script:Tasks.Add([PSCustomObject]@{
        bell_expression          = $BellExpression
        parent_fid               = $ParentFid
        parent_digits            = $ParentDecimal.Length
        parent_decimal           = $ParentDecimal
        factor_path              = $Path
        cofactor_fid             = Get-RecordFid -Record $Record
        cofactor_status          = 'C'
        cofactor_digits          = $Decimal.Length
        cofactor_decimal         = $Decimal
        exponent_in_parent       = $Multiplicity
        parent_product_verified  = $true
        projects                 = $projects
    })

    Write-Host "  Queued C factor: $($Decimal.Length) digits (multiplicity $Multiplicity)." -ForegroundColor Green
}

function Expand-FactorNode {
    param(
        [Parameter(Mandatory)][string]$Decimal,
        [Parameter(Mandatory)][string]$StatusHint,
        [Parameter(Mandatory)][string]$BellExpression,
        [Parameter(Mandatory)][string]$ParentDecimal,
        [Parameter(Mandatory)][string]$ParentFid,
        [Parameter(Mandatory)][int]$Multiplicity,
        [Parameter(Mandatory)][string]$Path,
        [string]$Fid = '',
        [int]$Depth = 0
    )

    if ($Depth -gt 12) {
        throw "Factor tree exceeded depth 12 at $BellExpression ($Path)."
    }
    if ($Multiplicity -lt 1 -or $Multiplicity -gt 1000000) {
        throw "Unexpected multiplicity $Multiplicity at $BellExpression ($Path)."
    }

    $status = $StatusHint
    $record = $null

    if ($status -in @('C', 'CF', 'X', 'U', '')) {
        if (-not [string]::IsNullOrWhiteSpace($Fid)) {
            $record = Get-FdbNumberById -Fid $Fid
        }
        else {
            $record = Get-FdbNumber -Decimal $Decimal -Detail 1
        }
        $status = [string]$record.status

        $currentDecimal = ConvertTo-DecimalText $record.decimal
        if (-not [string]::IsNullOrWhiteSpace($currentDecimal) -and $currentDecimal -ne $Decimal) {
            throw "FactorDB decimal mismatch at $BellExpression ($Path)."
        }
    }

    switch ($status) {
        'C' {
            Add-OpenCofactor -Decimal $Decimal -Record $record -BellExpression $BellExpression -ParentDecimal $ParentDecimal -ParentFid $ParentFid -Multiplicity $Multiplicity -Path $Path
            return
        }

        { $_ -in @('CF', 'X') } {
            if ($null -eq $record) {
                $record = Get-FdbNumber -Decimal $Decimal -Detail 1
            }

            $rows = Get-FdbFactorRows -Record $record -Decimal $Decimal -Fid $Fid
            $entries = Resolve-FactorRows -Rows $rows -ParentDecimal $Decimal
            if ($entries.Count -eq 1 -and $entries[0].exponent -eq 1 -and $entries[0].decimal -eq $Decimal) {
                throw "FactorDB returned a non-expanding factor row for $BellExpression ($Path); refusing a self-recursive factor tree."
            }
            Write-Host "  Expanding $status node: $($Decimal.Length) digits, $($entries.Count) known factor rows." -ForegroundColor DarkCyan

            for ($i = 0; $i -lt $entries.Count; $i++) {
                $entry = $entries[$i]
                $childExponent = [int]$entry.exponent
                if ($Multiplicity -gt [math]::Floor(1000000 / $childExponent)) {
                    throw "Nested factor multiplicity exceeds the safety limit at $BellExpression ($Path/$i)."
                }
                $childMultiplicity = $Multiplicity * $childExponent

                Expand-FactorNode -Decimal ([string]$entry.decimal) -StatusHint ([string]$entry.status) -BellExpression $BellExpression -ParentDecimal $ParentDecimal -ParentFid $ParentFid -Multiplicity $childMultiplicity -Path "$Path/$i" -Fid ([string]$entry.fid) -Depth ($Depth + 1)
            }
            return
        }

        default {
            Write-Host "  Terminal factor: status=$status, digits=$($Decimal.Length)." -ForegroundColor DarkGray
            return
        }
    }
}

# ---------------------------------------------------------------------------
# Process current family members
# ---------------------------------------------------------------------------

$candidateMembers = @($members | Where-Object { $_.member.status -in @('C', 'CF') })

Write-Host "Source: $InputJson"
Write-Host "Candidate family members in snapshot: $($candidateMembers.Count)"

foreach ($member in $candidateMembers) {
    $n = ConvertTo-DecimalText $member.x
    $expression = "B($n)"
    Write-Host ''
    Write-Host "Checking $expression ..." -ForegroundColor Cyan

    $parent = Get-FdbNumber -Decimal $expression -Detail 1
    $parentStatus = [string]$parent.status

    if ($parentStatus -notin @('C', 'CF')) {
        Write-Host "  Skipped: current status is $parentStatus." -ForegroundColor DarkYellow
        continue
    }

    $parentDecimal = ConvertTo-DecimalText $parent.decimal
    if ($parentDecimal -notmatch '^\d+$') {
        throw "FactorDB did not return the full decimal value for $expression."
    }

    $parentFid = Get-RecordFid -Record $parent

    if ($parentStatus -eq 'C' -and @($parent.factors).Count -eq 0) {
        Expand-FactorNode -Decimal $parentDecimal -StatusHint 'C' -BellExpression $expression -ParentDecimal $parentDecimal -ParentFid $parentFid -Multiplicity 1 -Path 'root' -Depth 0
        continue
    }

    $rows = @($member.factors)
    if ($rows.Count -eq 0) {
        $rows = Get-FdbFactorRows -Record $parent -Decimal $parentDecimal -Fid (Get-RecordFid -Record $parent)
    }
    $entries = Resolve-FactorRows -Rows $rows -ParentDecimal $parentDecimal
    Write-Host "  Exact factorization verified ($($parentDecimal.Length) digits)." -ForegroundColor Green

    for ($i = 0; $i -lt $entries.Count; $i++) {
        $entry = $entries[$i]
        Expand-FactorNode -Decimal ([string]$entry.decimal) -StatusHint ([string]$entry.status) -BellExpression $expression -ParentDecimal $parentDecimal -ParentFid $parentFid -Multiplicity ([int]$entry.exponent) -Path "$i" -Depth 0
    }
}

# ---------------------------------------------------------------------------
# Save queue. Full cofactor decimals are stored only in JSON.
# ---------------------------------------------------------------------------

$inputStem = [IO.Path]::GetFileNameWithoutExtension($InputJson)
$outputStem = $inputStem -replace '^bell-', 'cofactor-queue-'
$queuePath = Join-Path $outputDir "$outputStem.json"
$csvPath = Join-Path $outputDir "$outputStem.csv"

$queue = [PSCustomObject]@{
    schema_version  = 4
    created_at      = (Get-Date).ToString('o')
    source_file     = [IO.Path]::GetFileName($InputJson)
    candidate_count = $script:Tasks.Count
    candidates      = @($script:Tasks.ToArray())
}

$queueJson = $queue | ConvertTo-Json -Depth 80
[IO.File]::WriteAllText($queuePath, $queueJson, [Text.UTF8Encoding]::new($false))

if ($script:Tasks.Count -gt 0) {
    $csvRows = foreach ($task in $script:Tasks) {
        $value = [string]$task.cofactor_decimal
        $preview = if ($value.Length -le 44) {
            $value
        }
        else {
            $value.Substring(0, 18) + '...' + $value.Substring($value.Length - 16)
        }

        [PSCustomObject]@{
            bell_expression          = $task.bell_expression
            cofactor_status          = $task.cofactor_status
            cofactor_digits          = $task.cofactor_digits
            exponent_in_parent       = $task.exponent_in_parent
            cofactor_fid             = $task.cofactor_fid
            cofactor                 = $preview
            parent_product_verified  = $task.parent_product_verified
            factor_path              = $task.factor_path
            projects                 = (@($task.projects | ForEach-Object { $_.name }) -join '; ')
        }
    }

    $csvRows | Export-Csv -LiteralPath $csvPath -Encoding utf8
    $csvRows | Format-Table -AutoSize -Wrap
}
else {
    'bell_expression,cofactor_status,cofactor_digits,exponent_in_parent,cofactor_fid,cofactor,parent_product_verified,factor_path,projects' |
        Set-Content -LiteralPath $csvPath -Encoding utf8
    Write-Warning 'No unresolved C cofactors were found in the current FactorDB records.'
}

Write-Host ''
Write-Host "Queued candidates: $($script:Tasks.Count)" -ForegroundColor Green
Write-Host "Saved queue: $queuePath" -ForegroundColor Green
Write-Host "Saved summary: $csvPath" -ForegroundColor Green
Write-Host 'FactorDB was read only. No factorization was run and nothing was submitted.' -ForegroundColor Cyan
 -and ($entries[$i].digits -eq 0 -or $base.Length -eq $entries[$i].digits)) {
            $entries[$i].decimal = $base
        }
        else {
            $missing.Add($i)
        }
    }

    $reconstructIndex = -1
    $openIndices = @($missing | Where-Object {
        $entries[$_].status -in @('C', 'CF', 'X', 'U', '') -and
        $entries[$_].exponent -eq 1
    })
    if ($openIndices.Count -eq 1) {
        $reconstructIndex = [int]$openIndices[0]
    }
    elseif ($missing.Count -eq 1 -and $entries[$missing[0]].exponent -eq 1) {
        $reconstructIndex = [int]$missing[0]
    }

    # Fetch only the other preview factors. This is usually the large known
    # prime factors; the unique open cofactor is recovered after these values
    # are known, then independently checked against FactorDB's digit count.
    foreach ($index in @($missing.ToArray())) {
        if ($index -eq $reconstructIndex) { continue }
        $exact = Get-ExactFactorDecimal -Factor $entries[$index].raw
        if ([string]::IsNullOrWhiteSpace($exact)) {
            throw "Preview-only factor at row $index has no retrievable full decimal value."
        }
        $entries[$index].decimal = $exact
    }

    if ($reconstructIndex -ge 0) {
        $entry = $entries[$reconstructIndex]
        $knownProduct = [System.Numerics.BigInteger]::One
        $allKnown = $true

        for ($i = 0; $i -lt $entries.Count; $i++) {
            if ($i -eq $reconstructIndex) { continue }
            if ([string]::IsNullOrWhiteSpace([string]$entries[$i].decimal)) {
                $allKnown = $false
                break
            }
            $known = ConvertTo-BigInteger -Decimal ([string]$entries[$i].decimal)
            $power = [System.Numerics.BigInteger]::Pow($known, [int]$entries[$i].exponent)
            $knownProduct = [System.Numerics.BigInteger]::Multiply($knownProduct, $power)
        }

        if ($allKnown -and $knownProduct -gt [System.Numerics.BigInteger]::One) {
            $remainder = [System.Numerics.BigInteger]::Zero
            $recovered = [System.Numerics.BigInteger]::DivRem($parentInteger, $knownProduct, [ref]$remainder)

            if ($remainder.IsZero -and $recovered -gt 1) {
                $recoveredText = $recovered.ToString([Globalization.CultureInfo]::InvariantCulture)
                if ($entry.digits -gt 0 -and $entry.digits -ne $recoveredText.Length) {
                    throw 'Recovered factor digit count does not match FactorDB metadata.'
                }
                $entry.decimal = $recoveredText
                Write-Host "  Reconstructed one preview-only factor ($($recoveredText.Length) digits)." -ForegroundColor Cyan
            }
        }
    }

    # If the exact product did not determine the selected row, retrieve it by
    # its FactorDB id. The request also loads its factors/projects and is cached.
    for ($i = 0; $i -lt $entries.Count; $i++) {
        if ([string]::IsNullOrWhiteSpace([string]$entries[$i].decimal)) {
            $exact = Get-ExactFactorDecimal -Factor $entries[$i].raw
            if ([string]::IsNullOrWhiteSpace($exact)) {
                throw "Preview-only factor at row $i has no retrievable full decimal value."
            }
            $entries[$i].decimal = $exact
        }
    }

    $normalized = @($entries.ToArray())
    if ((Get-FactorProduct -Factors $normalized) -ne $parentInteger) {
        throw 'The exact product of FactorDB factor rows does not equal the parent integer.'
    }

    return ,$normalized
}

function Add-OpenCofactor {
    param(
        [Parameter(Mandatory)][string]$Decimal,
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$BellExpression,
        [Parameter(Mandatory)][string]$ParentDecimal,
        [Parameter(Mandatory)][string]$ParentFid,
        [Parameter(Mandatory)][int]$Multiplicity,
        [Parameter(Mandatory)][string]$Path
    )

    if ($Record.status -ne 'C') {
        throw "Internal error: Add-OpenCofactor received status '$($Record.status)'."
    }

    $recordDecimal = ConvertTo-DecimalText $Record.decimal
    if (-not [string]::IsNullOrWhiteSpace($recordDecimal) -and $recordDecimal -ne $Decimal) {
        throw "Current FactorDB decimal changed for $BellExpression at $Path."
    }

    $projects = @($Record.projects | Where-Object { $null -ne $_ })
    $script:Tasks.Add([PSCustomObject]@{
        bell_expression          = $BellExpression
        parent_fid               = $ParentFid
        parent_digits            = $ParentDecimal.Length
        parent_decimal           = $ParentDecimal
        factor_path              = $Path
        cofactor_fid             = Get-RecordFid -Record $Record
        cofactor_status          = 'C'
        cofactor_digits          = $Decimal.Length
        cofactor_decimal         = $Decimal
        exponent_in_parent       = $Multiplicity
        parent_product_verified  = $true
        projects                 = $projects
    })

    Write-Host "  Queued C factor: $($Decimal.Length) digits (multiplicity $Multiplicity)." -ForegroundColor Green
}

function Expand-FactorNode {
    param(
        [Parameter(Mandatory)][string]$Decimal,
        [Parameter(Mandatory)][string]$StatusHint,
        [Parameter(Mandatory)][string]$BellExpression,
        [Parameter(Mandatory)][string]$ParentDecimal,
        [Parameter(Mandatory)][string]$ParentFid,
        [Parameter(Mandatory)][int]$Multiplicity,
        [Parameter(Mandatory)][string]$Path,
        [string]$Fid = '',
        [int]$Depth = 0
    )

    if ($Depth -gt 12) {
        throw "Factor tree exceeded depth 12 at $BellExpression ($Path)."
    }
    if ($Multiplicity -lt 1 -or $Multiplicity -gt 1000000) {
        throw "Unexpected multiplicity $Multiplicity at $BellExpression ($Path)."
    }

    $status = $StatusHint
    $record = $null

    if ($status -in @('C', 'CF', 'X', 'U', '')) {
        if (-not [string]::IsNullOrWhiteSpace($Fid)) {
            $record = Get-FdbNumberById -Fid $Fid
        }
        else {
            $record = Get-FdbNumber -Decimal $Decimal -Detail 1
        }
        $status = [string]$record.status

        $currentDecimal = ConvertTo-DecimalText $record.decimal
        if (-not [string]::IsNullOrWhiteSpace($currentDecimal) -and $currentDecimal -ne $Decimal) {
            throw "FactorDB decimal mismatch at $BellExpression ($Path)."
        }
    }

    switch ($status) {
        'C' {
            Add-OpenCofactor -Decimal $Decimal -Record $record -BellExpression $BellExpression -ParentDecimal $ParentDecimal -ParentFid $ParentFid -Multiplicity $Multiplicity -Path $Path
            return
        }

        { $_ -in @('CF', 'X') } {
            if ($null -eq $record) {
                $record = Get-FdbNumber -Decimal $Decimal -Detail 1
            }

            $rows = Get-FdbFactorRows -Record $record -Decimal $Decimal -Fid $Fid
            $entries = Resolve-FactorRows -Rows $rows -ParentDecimal $Decimal
            if ($entries.Count -eq 1 -and $entries[0].exponent -eq 1 -and $entries[0].decimal -eq $Decimal) {
                throw "FactorDB returned a non-expanding factor row for $BellExpression ($Path); refusing a self-recursive factor tree."
            }
            Write-Host "  Expanding $status node: $($Decimal.Length) digits, $($entries.Count) known factor rows." -ForegroundColor DarkCyan

            for ($i = 0; $i -lt $entries.Count; $i++) {
                $entry = $entries[$i]
                $childExponent = [int]$entry.exponent
                if ($Multiplicity -gt [math]::Floor(1000000 / $childExponent)) {
                    throw "Nested factor multiplicity exceeds the safety limit at $BellExpression ($Path/$i)."
                }
                $childMultiplicity = $Multiplicity * $childExponent

                Expand-FactorNode -Decimal ([string]$entry.decimal) -StatusHint ([string]$entry.status) -BellExpression $BellExpression -ParentDecimal $ParentDecimal -ParentFid $ParentFid -Multiplicity $childMultiplicity -Path "$Path/$i" -Fid ([string]$entry.fid) -Depth ($Depth + 1)
            }
            return
        }

        default {
            Write-Host "  Terminal factor: status=$status, digits=$($Decimal.Length)." -ForegroundColor DarkGray
            return
        }
    }
}

# ---------------------------------------------------------------------------
# Process current family members
# ---------------------------------------------------------------------------

$candidateMembers = @($members | Where-Object { $_.member.status -in @('C', 'CF') })

Write-Host "Source: $InputJson"
Write-Host "Candidate family members in snapshot: $($candidateMembers.Count)"

foreach ($member in $candidateMembers) {
    $n = ConvertTo-DecimalText $member.x
    $expression = "B($n)"
    Write-Host ''
    Write-Host "Checking $expression ..." -ForegroundColor Cyan

    $parent = Get-FdbNumber -Decimal $expression -Detail 1
    $parentStatus = [string]$parent.status

    if ($parentStatus -notin @('C', 'CF')) {
        Write-Host "  Skipped: current status is $parentStatus." -ForegroundColor DarkYellow
        continue
    }

    $parentDecimal = ConvertTo-DecimalText $parent.decimal
    if ($parentDecimal -notmatch '^\d+$') {
        throw "FactorDB did not return the full decimal value for $expression."
    }

    $parentFid = Get-RecordFid -Record $parent

    if ($parentStatus -eq 'C' -and @($parent.factors).Count -eq 0) {
        Expand-FactorNode -Decimal $parentDecimal -StatusHint 'C' -BellExpression $expression -ParentDecimal $parentDecimal -ParentFid $parentFid -Multiplicity 1 -Path 'root' -Depth 0
        continue
    }

    $rows = @($member.factors)
    if ($rows.Count -eq 0) {
        $rows = Get-FdbFactorRows -Record $parent -Decimal $parentDecimal -Fid (Get-RecordFid -Record $parent)
    }
    $entries = Resolve-FactorRows -Rows $rows -ParentDecimal $parentDecimal
    Write-Host "  Exact factorization verified ($($parentDecimal.Length) digits)." -ForegroundColor Green

    for ($i = 0; $i -lt $entries.Count; $i++) {
        $entry = $entries[$i]
        Expand-FactorNode -Decimal ([string]$entry.decimal) -StatusHint ([string]$entry.status) -BellExpression $expression -ParentDecimal $parentDecimal -ParentFid $parentFid -Multiplicity ([int]$entry.exponent) -Path "$i" -Depth 0
    }
}

# ---------------------------------------------------------------------------
# Save queue. Full cofactor decimals are stored only in JSON.
# ---------------------------------------------------------------------------

$inputStem = [IO.Path]::GetFileNameWithoutExtension($InputJson)
$outputStem = $inputStem -replace '^bell-', 'cofactor-queue-'
$queuePath = Join-Path $outputDir "$outputStem.json"
$csvPath = Join-Path $outputDir "$outputStem.csv"

$queue = [PSCustomObject]@{
    schema_version  = 4
    created_at      = (Get-Date).ToString('o')
    source_file     = [IO.Path]::GetFileName($InputJson)
    candidate_count = $script:Tasks.Count
    candidates      = @($script:Tasks.ToArray())
}

$queueJson = $queue | ConvertTo-Json -Depth 80
[IO.File]::WriteAllText($queuePath, $queueJson, [Text.UTF8Encoding]::new($false))

if ($script:Tasks.Count -gt 0) {
    $csvRows = foreach ($task in $script:Tasks) {
        $value = [string]$task.cofactor_decimal
        $preview = if ($value.Length -le 44) {
            $value
        }
        else {
            $value.Substring(0, 18) + '...' + $value.Substring($value.Length - 16)
        }

        [PSCustomObject]@{
            bell_expression          = $task.bell_expression
            cofactor_status          = $task.cofactor_status
            cofactor_digits          = $task.cofactor_digits
            exponent_in_parent       = $task.exponent_in_parent
            cofactor_fid             = $task.cofactor_fid
            cofactor                 = $preview
            parent_product_verified  = $task.parent_product_verified
            factor_path              = $task.factor_path
            projects                 = (@($task.projects | ForEach-Object { $_.name }) -join '; ')
        }
    }

    $csvRows | Export-Csv -LiteralPath $csvPath -Encoding utf8
    $csvRows | Format-Table -AutoSize -Wrap
}
else {
    'bell_expression,cofactor_status,cofactor_digits,exponent_in_parent,cofactor_fid,cofactor,parent_product_verified,factor_path,projects' |
        Set-Content -LiteralPath $csvPath -Encoding utf8
    Write-Warning 'No unresolved C cofactors were found in the current FactorDB records.'
}

Write-Host ''
Write-Host "Queued candidates: $($script:Tasks.Count)" -ForegroundColor Green
Write-Host "Saved queue: $queuePath" -ForegroundColor Green
Write-Host "Saved summary: $csvPath" -ForegroundColor Green
Write-Host 'FactorDB was read only. No factorization was run and nothing was submitted.' -ForegroundColor Cyan
