
[CmdletBinding()]
param(
    [ValidateRange(0, 1000000)]
    [int]$Start = 120,

    [ValidateRange(1, 100)]
    [int]$Count = 20
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$dataDir = Join-Path $root 'data'

New-Item -ItemType Directory -Force -Path $dataDir |
    Out-Null

# FactorDB JSON-RPC client
function Invoke-FdbRpc {
    param(
        [Parameter(Mandatory)]
        [string]$Method,

        [Parameter(Mandatory)]
        [hashtable]$Params
    )

    $request = @{
        jsonrpc = '2.0'
        id      = 1
        method  = $Method
        params  = $Params
    }

    $body = $request |
        ConvertTo-Json -Depth 20 -Compress

    $response = Invoke-RestMethod `
        -Uri 'https://factordb.com/rpc' `
        -Method Post `
        -UserAgent 'FF-BellFactor/0.1' `
        -ContentType 'application/json' `
        -Body $body `
        -TimeoutSec 60

    if ($null -ne $response.error) {
        throw "FactorDB error: $($response.error.message)"
    }

    if ($null -eq $response.result) {
        throw 'FactorDB returned no result.'
    }

    return $response.result
}

# Retrieve Bell numbers
Write-Host "Fetching B($Start) ... B($($Start + $Count - 1))"

$family = Invoke-FdbRpc -Method 'get_family' -Params @{
    expr    = 'B(n)'
    start   = $Start
    limit   = $Count
    factors = $true
}

$members = @($family.members)

if ($members.Count -eq 0) {
    throw 'No Bell numbers were returned.'
}

# Save raw JSON
$end = $Start + $Count - 1

$jsonPath = Join-Path $dataDir "bell-B-$Start-$end.json"
$csvPath  = Join-Path $dataDir "bell-B-$Start-$end.csv"

$json = $family | ConvertTo-Json -Depth 50

[System.IO.File]::WriteAllText(
    $jsonPath,
    $json,
    [System.Text.UTF8Encoding]::new($false)
)

# Prepare summary
$rows = foreach ($m in $members) {
    $factorParts = foreach ($f in @($m.factors)) {
        $base = [string]$f.base

        if ($base.Length -gt 40) {
            $base = $base.Substring(0, 16) + '...' +
                $base.Substring($base.Length - 12)
        }

        $power = if ($f.exponent -gt 1) {
            "^$($f.exponent)"
        } else {
            ''
        }

        "$base$power [$($f.status)]"
    }

    [PSCustomObject]@{
        n             = [string]$m.x
        status        = [string]$m.member.status
        digits        = $m.member.digits
        known_factors = $factorParts -join ' * '
        id            = [string]$m.member.id
    }
}

# Save CSV
$rows | Export-Csv `
    -Path $csvPath `
    -NoTypeInformation `
    -Encoding utf8

# Display
Write-Host "`nRetrieved $($members.Count) members." `
    -ForegroundColor Green

$rows |
    Format-Table n, status, digits, known_factors -AutoSize -Wrap

Write-Host "`nSaved files:"
Write-Host $jsonPath
Write-Host $csvPath

if ($null -ne $family.next) {
    Write-Host "More members available. Next index: $($family.next)"
}
