[CmdletBinding()]
param(
    [string]$InputJson = ''
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$dataDir = Join-Path $root 'data'

if ([string]::IsNullOrWhiteSpace($InputJson)) {
    $sourceFile = Get-ChildItem -LiteralPath $dataDir -Filter 'bell-B-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $sourceFile) {
        throw "No bell-B-*.json file found in $dataDir"
    }

    $InputJson = $sourceFile.FullName
}

$InputJson = (Resolve-Path -LiteralPath $InputJson).Path
$family = Get-Content -LiteralPath $InputJson -Raw | ConvertFrom-Json -Depth 100
$members = @($family.members)

if ($members.Count -eq 0) {
    throw 'The input JSON contains no family members.'
}

# All FactorDB requests are sequential and separated by at least 650 ms.
$script:RpcId = 0
$script:LastFdbCall = $null

function Wait-FdbRateLimit {
    if ($null -ne $script:LastFdbCall) {
        $elapsed = ((Get-Date) - $script:LastFdbCall).TotalMilliseconds
        $wait = [math]::Ceiling(650 - $elapsed)
        if ($wait -gt 0) {
            Start-Sleep -Milliseconds ([int]$wait)
        }
    }
}

function Invoke-FdbRpc {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][hashtable]$Params
    )

    Wait-FdbRateLimit
    $script:RpcId++

    $request = @{
        jsonrpc = '2.0'
        id      = $script:RpcId
        method  = $Method
        params  = $Params
    }

    $body = $request | ConvertTo-Json -Depth 30 -Compress
    $response = Invoke-RestMethod `
        -Uri 'https://factordb.com/rpc' `
        -Method Post `
        -UserAgent 'FF-BellFactor/0.4' `
        -ContentType 'application/json' `
        -Body $body `
        -TimeoutSec 60

    $script:LastFdbCall = Get-Date

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }
    if ($null -eq $response.result) {
        throw "FactorDB returned no result for $Method."
    }

    return $response.result
}

function Get-FdbNumber {
    param(
        [Parameter(Mandatory)][string]$Target,
        [int]$Detail = 0
    )

    return Invoke-FdbRpc -Method 'get_number' -Params @{
        target  = @{ expr = $Target }
        decimal = $true
        detail  = $Detail
    }
}

function Get-JsonScalarText {
    param(
        [Parameter(Mandatory)]
        [System.Text.Json.JsonElement]$Element
    )

    switch ($Element.ValueKind.ToString()) {
        'String' { return $Element.GetString() }
        'Number' { return $Element.GetRawText() }
        default  { throw "Expected a JSON string or number, got $($Element.ValueKind)." }
    }
}

function ConvertTo-PositiveExponent {
    param([Parameter(Mandatory)][string]$Text)

    if ($Text -notmatch '^\d+$') {
        throw "Invalid factor exponent: [$Text]"
    }

    $value = 0
    $ok = [int]::TryParse(
        $Text,
        [Globalization.NumberStyles]::None,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$value
    )

    if (-not $ok -or $value -lt 1 -or $value -gt 1000) {
        throw "Factor exponent is outside the supported range: [$Text]"
    }

    return $value
}

function Get-FdbClassicFactorization {
    param([Parameter(Mandatory)][string]$Target)

    # The classic read-only API has a documented, simple schema:
    # { id, status, factors: [[full_decimal_base, exponent], ...] }.
    # In particular, every digit of each factor is returned; no fid or
    # preview-object parsing is needed here.
    Wait-FdbRateLimit

    $encoded = [uri]::EscapeDataString($Target)
    $uri = "https://factordb.com/api?query=$encoded"
    $response = Invoke-WebRequest `
        -Uri $uri `
        -Method Get `
        -UserAgent 'FF-BellFactor/0.4' `
        -TimeoutSec 60

    $script:LastFdbCall = Get-Date
    $document = [System.Text.Json.JsonDocument]::Parse($response.Content)

    try {
        $json = $document.RootElement
        $status = Get-JsonScalarText -Element ($json.GetProperty('status'))
        $factorRows = [System.Collections.Generic.List[object]]::new()

        $factorArray = $null
        try {
            $factorArray = $json.GetProperty('factors')
        }
        catch {
            $factorArray = $null
        }

        if ($null -ne $factorArray -and $factorArray.ValueKind.ToString() -eq 'Array') {
            foreach ($row in $factorArray.EnumerateArray()) {
                if ($row.ValueKind.ToString() -ne 'Array') {
                    throw "Unexpected classic FactorDB factor row for $Target."
                }

                $parts = [System.Collections.Generic.List[System.Text.Json.JsonElement]]::new()
                foreach ($part in $row.EnumerateArray()) {
                    $parts.Add($part)
                }

                if ($parts.Count -lt 2) {
                    throw "Incomplete classic FactorDB factor row for $Target."
                }

                $base = Get-JsonScalarText -Element $parts[0]
                $exponentText = Get-JsonScalarText -Element $parts[1]
                $exponent = ConvertTo-PositiveExponent -Text $exponentText

                if ($base -notmatch '^\d+$') {
                    throw "FactorDB did not return a full decimal factor for $Target."
                }

                $factorRows.Add([PSCustomObject]@{
                    base     = $base
                    exponent = $exponent
                })
            }
        }

        return [PSCustomObject]@{
            status  = $status
            factors = @($factorRows.ToArray())
        }
    }
    finally {
        $document.Dispose()
    }
}

function ConvertTo-BigInteger {
    param([Parameter(Mandatory)][string]$Decimal)

    if ($Decimal -notmatch '^\d+$') {
        throw "Not a nonnegative decimal integer: [$Decimal]"
    }

    return [System.Numerics.BigInteger]::Parse(
        $Decimal,
        [Globalization.NumberStyles]::None,
        [Globalization.CultureInfo]::InvariantCulture
    )
}

function Get-FactorProduct {
    param([object[]]$Factors)

    $product = [System.Numerics.BigInteger]::One

    foreach ($factor in $Factors) {
        $base = ConvertTo-BigInteger -Decimal ([string]$factor.base)
        $exponent = [int]$factor.exponent
        $power = [System.Numerics.BigInteger]::Pow($base, $exponent)
        $product = [System.Numerics.BigInteger]::Multiply($product, $power)
    }

    return $product
}

function Get-RecordFid {
    param([object]$Record)

    $id = $Record.id
    if ($null -eq $id) { return '' }

    if ($id -is [string] -or $id -is [ValueType]) {
        return [string]$id
    }

    if ($id -is [System.Collections.IDictionary]) {
        if ($id.Contains('fid') -and $null -ne $id['fid']) {
            return [string]$id['fid']
        }
    }
    else {
        $property = $id.PSObject.Properties['fid']
        if ($null -ne $property -and $null -ne $property.Value) {
            return [string]$property.Value
        }
    }

    return ''
}

function Get-ShortDecimal {
    param([string]$Value)

    if ($Value.Length -le 48) { return $Value }
    return $Value.Substring(0, 18) + '...' + $Value.Substring($Value.Length - 16)
}

$script:Tasks = [System.Collections.Generic.List[object]]::new()

function Expand-FactorNode {
    param(
        [Parameter(Mandatory)][string]$Value,
        [Parameter(Mandatory)][int]$Multiplicity,
        [Parameter(Mandatory)][string]$BellExpression,
        [Parameter(Mandatory)][string]$ParentDecimal,
        [Parameter(Mandatory)][string]$ParentFid,
        [Parameter(Mandatory)][string]$Path,
        [int]$Depth = 0
    )

    if ($Depth -gt 10) {
        throw "Factor tree is deeper than 10 levels at $BellExpression ($Path)."
    }
    if ($Multiplicity -lt 1 -or $Multiplicity -gt 1000000) {
        throw "Unexpected multiplicity $Multiplicity at $BellExpression ($Path)."
    }

    $record = Get-FdbNumber -Target $Value -Detail 1
    $status = [string]$record.status

    $recordDecimal = [string]$record.decimal
    if (-not [string]::IsNullOrWhiteSpace($recordDecimal) -and
        $recordDecimal -ne $Value) {
        throw "FactorDB decimal mismatch at $BellExpression ($Path)."
    }

    switch ($status) {
        'C' {
            $projects = @()
            if ($null -ne $record.projects) {
                $projects = @($record.projects)
            }

            $script:Tasks.Add([PSCustomObject]@{
                bell_expression         = $BellExpression
                parent_fid              = $ParentFid
                parent_digits           = $ParentDecimal.Length
                parent_decimal          = $ParentDecimal
                factor_path             = $Path
                cofactor_fid            = Get-RecordFid -Record $record
                cofactor_status         = $status
                cofactor_digits         = $Value.Length
                cofactor_decimal        = $Value
                exponent_in_parent      = $Multiplicity
                parent_product_verified = $true
                projects                = $projects
            })

            Write-Host "  Queued C factor: $($Value.Length) digits (multiplicity $Multiplicity)." `
                -ForegroundColor Green
            return
        }

        'CF' {
            $classic = Get-FdbClassicFactorization -Target $Value

            if ($classic.status -ne 'CF' -or $classic.factors.Count -eq 0) {
                throw "Could not retrieve the known factorization of CF node at $BellExpression ($Path)."
            }

            $valueInteger = ConvertTo-BigInteger -Decimal $Value
            $factorProduct = Get-FactorProduct -Factors @($classic.factors)

            if ($factorProduct -ne $valueInteger) {
                throw "Factor product mismatch inside CF node at $BellExpression ($Path)."
            }

            for ($i = 0; $i -lt $classic.factors.Count; $i++) {
                $child = $classic.factors[$i]
                $childMultiplicity = $Multiplicity * [int]$child.exponent

                Expand-FactorNode `
                    -Value ([string]$child.base) `
                    -Multiplicity $childMultiplicity `
                    -BellExpression $BellExpression `
                    -ParentDecimal $ParentDecimal `
                    -ParentFid $ParentFid `
                    -Path "$Path/$i" `
                    -Depth ($Depth + 1)
            }
            return
        }

        default {
            Write-Host "  Terminal factor: status=$status, digits=$($Value.Length)." `
                -ForegroundColor DarkGray
            return
        }
    }
}

$candidateMembers = @(
    $members | Where-Object { $_.member.status -in @('C', 'CF') }
)

Write-Host "Source: $InputJson"
Write-Host "Candidate family members in snapshot: $($candidateMembers.Count)"

foreach ($member in $candidateMembers) {
    $n = [string]$member.x
    $expression = "B($n)"
    Write-Host "`nChecking $expression ..." -ForegroundColor Cyan

    $parent = Get-FdbNumber -Target $expression -Detail 0
    $parentStatus = [string]$parent.status

    if ($parentStatus -notin @('C', 'CF')) {
        Write-Host "  Skipped: current status is $parentStatus." -ForegroundColor DarkYellow
        continue
    }

    $parentDecimal = [string]$parent.decimal
    $parentInteger = ConvertTo-BigInteger -Decimal $parentDecimal
    $parentFid = Get-RecordFid -Record $parent

    $classic = Get-FdbClassicFactorization -Target $expression

    if ($classic.status -ne $parentStatus) {
        throw "Status changed between API reads for $expression ($parentStatus vs $($classic.status)); rerun the script."
    }

    if ($classic.factors.Count -eq 0) {
        if ($parentStatus -ne 'C') {
            throw "$expression is CF but the classic API returned no factors."
        }

        # No known factors: the Bell number itself is the unresolved cofactor.
        Expand-FactorNode `
            -Value $parentDecimal `
            -Multiplicity 1 `
            -BellExpression $expression `
            -ParentDecimal $parentDecimal `
            -ParentFid $parentFid `
            -Path 'root' `
            -Depth 0

        continue
    }

    # Verify the complete known factor list against the exact Bell number.
    $product = Get-FactorProduct -Factors @($classic.factors)

    if ($product -ne $parentInteger) {
        throw "Known factor product does not equal $expression. No queue entry was created for this member."
    }

    Write-Host "  Exact factorization verified ($($parentDecimal.Length) digits)." `
        -ForegroundColor Green

    for ($i = 0; $i -lt $classic.factors.Count; $i++) {
        $factor = $classic.factors[$i]

        Expand-FactorNode `
            -Value ([string]$factor.base) `
            -Multiplicity ([int]$factor.exponent) `
            -BellExpression $expression `
            -ParentDecimal $parentDecimal `
            -ParentFid $parentFid `
            -Path "$i" `
            -Depth 0
    }
}

# Save exact queue and a human-readable summary.
$inputStem = [IO.Path]::GetFileNameWithoutExtension($InputJson)
$outputStem = $inputStem -replace '^bell-', 'cofactor-queue-'
$queuePath = Join-Path $dataDir "$outputStem.json"
$csvPath = Join-Path $dataDir "$outputStem.csv"

$queue = [PSCustomObject]@{
    schema_version  = 3
    created_at      = (Get-Date).ToString('o')
    source_file     = [IO.Path]::GetFileName($InputJson)
    candidate_count = $script:Tasks.Count
    candidates      = @($script:Tasks.ToArray())
}

$queueJson = $queue | ConvertTo-Json -Depth 60
[IO.File]::WriteAllText(
    $queuePath,
    $queueJson,
    [Text.UTF8Encoding]::new($false)
)

if ($script:Tasks.Count -gt 0) {
    $csvRows = foreach ($task in $script:Tasks) {
        [PSCustomObject]@{
            bell_expression         = $task.bell_expression
            cofactor_status         = $task.cofactor_status
            cofactor_digits         = $task.cofactor_digits
            exponent_in_parent      = $task.exponent_in_parent
            cofactor_fid            = $task.cofactor_fid
            cofactor                = Get-ShortDecimal -Value $task.cofactor_decimal
            parent_product_verified = $task.parent_product_verified
            factor_path             = $task.factor_path
            projects                = (@($task.projects | ForEach-Object { $_.name }) -join '; ')
        }
    }

    $csvRows | Export-Csv -LiteralPath $csvPath -Encoding utf8
    $csvRows | Format-Table -AutoSize -Wrap
}
else {
    'bell_expression,cofactor_status,cofactor_digits,exponent_in_parent,cofactor_fid,cofactor,parent_product_verified,factor_path,projects' |
        Set-Content -LiteralPath $csvPath -Encoding utf8
    Write-Warning 'No unresolved C factors were found in the current records.'
}

Write-Host "`nQueued candidates: $($script:Tasks.Count)" -ForegroundColor Green
Write-Host "Saved queue: $queuePath" -ForegroundColor Green
Write-Host "Saved summary: $csvPath" -ForegroundColor Green
Write-Host 'No factorization was started and nothing was submitted to FactorDB.' -ForegroundColor Cyan
