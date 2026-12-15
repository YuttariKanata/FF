[CmdletBinding()]
param(
    [ValidateRange(0, 1000000)]
    [int]$Start = 120,

    [ValidateRange(1, 1000)]
    [int]$Count = 20
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$dataDir = Join-Path $root 'data'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null

$rpcUri = 'https://factordb.com/rpc'
$userAgent = 'FF-BellFactor/0.2 (PowerShell 7)'
$script:LastFdbCall = $null
$script:RpcId = 0

function Invoke-FdbRpc {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][hashtable]$Params
    )

    if ($null -ne $script:LastFdbCall) {
        $elapsed = ((Get-Date) - $script:LastFdbCall).TotalMilliseconds
        $waitMs = [math]::Ceiling(750 - $elapsed)
        if ($waitMs -gt 0) {
            Start-Sleep -Milliseconds ([int]$waitMs)
        }
    }

    $script:RpcId++
    $request = @{
        jsonrpc = '2.0'
        id      = $script:RpcId
        method  = $Method
        params  = $Params
    }
    $body = $request | ConvertTo-Json -Depth 30 -Compress

    try {
        $response = Invoke-RestMethod -Uri $rpcUri -Method Post -UserAgent $userAgent -ContentType 'application/json' -Body $body -TimeoutSec 60
    }
    catch {
        $statusCode = 0
        try { $statusCode = [int]$_.Exception.Response.StatusCode } catch { $statusCode = 0 }
        if ($statusCode -eq 429) {
            throw 'FactorDB returned HTTP 429. The script stopped without retrying; wait before running it again.'
        }
        throw
    }

    $script:LastFdbCall = Get-Date

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }
    if ($null -eq $response.result) {
        throw "FactorDB returned no result for $Method."
    }

    return $response.result
}

function ConvertTo-IndexText {
    param([Parameter(Mandatory)][object]$Value)
    return [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-MemberIdInfo {
    param([object]$Id)

    if ($null -eq $Id) {
        return [PSCustomObject]@{ kind = ''; fid = '' }
    }

    $kind = ''
    $fid = ''

    if ($Id -is [System.Collections.IDictionary]) {
        if ($Id.Contains('kind')) { $kind = [string]$Id['kind'] }
        if ($Id.Contains('fid') -and $null -ne $Id['fid']) { $fid = [string]$Id['fid'] }
    }
    else {
        $kindProperty = $Id.PSObject.Properties['kind']
        $fidProperty = $Id.PSObject.Properties['fid']
        if ($null -ne $kindProperty) { $kind = [string]$kindProperty.Value }
        if ($null -ne $fidProperty -and $null -ne $fidProperty.Value) { $fid = [string]$fidProperty.Value }
    }

    return [PSCustomObject]@{ kind = $kind; fid = $fid }
}

$endExclusive = [long]$Start + [long]$Count
$pageStart = [long]$Start
$pageCount = 0
$members = [System.Collections.Generic.List[object]]::new()
$seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$nextStart = $null
$complete = $false

Write-Host "Fetching B($Start) through B($($endExclusive - 1))"

while ($members.Count -lt $Count) {
    $remaining = $Count - $members.Count
    $pageCount++

    if ($pageCount -gt 100) {
        throw 'Pagination exceeded 100 pages. Stopping to avoid an unexpected API loop.'
    }

    Write-Host "Page $($pageCount): start=$pageStart, requested=$remaining"

    $page = Invoke-FdbRpc -Method 'get_family' -Params @{
        expr    = 'B(n)'
        start   = $pageStart
        limit   = $remaining
        factors = $true
    }

    $pageMembers = @($page.members)
    if ($pageMembers.Count -eq 0) {
        $nextStart = $page.next
        break
    }

    $lastReturnedIndex = $null

    foreach ($item in $pageMembers) {
        $indexText = ConvertTo-IndexText $item.x
        $index = [long]0

        if (-not [long]::TryParse($indexText, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$index)) {
            throw "Unexpected family member index: $indexText"
        }

        $lastReturnedIndex = $index

        if ($index -lt $Start -or $index -ge $endExclusive) {
            continue
        }

        if ($seen.Add($indexText)) {
            $members.Add($item)
        }
    }

    if ($members.Count -ge $Count) {
        $complete = $true
        $nextStart = $page.next
        break
    }

    if ($null -eq $page.next) {
        if ($null -ne $lastReturnedIndex -and $lastReturnedIndex -ge ($endExclusive - 1)) {
            $complete = ($members.Count -eq $Count)
        }
        break
    }

    $nextText = ConvertTo-IndexText $page.next
    $parsedNext = [long]0

    if (-not [long]::TryParse($nextText, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedNext)) {
        throw "Unexpected FactorDB next index: $nextText"
    }

    if ($parsedNext -le $pageStart) {
        throw "FactorDB pagination did not advance (start=$pageStart, next=$parsedNext)."
    }

    $nextStart = $parsedNext
    if ($nextStart -ge $endExclusive) {
        break
    }

    $pageStart = $nextStart
}

if ($members.Count -eq $Count) {
    $complete = $true
}

$endInclusive = $endExclusive - 1
$jsonPath = Join-Path $dataDir "bell-B-$Start-$endInclusive.json"
$csvPath = Join-Path $dataDir "bell-B-$Start-$endInclusive.csv"

$family = [PSCustomObject]@{
    expr            = 'B(n)'
    requested_start = $Start
    requested_count = $Count
    pages_fetched   = $pageCount
    complete        = $complete
    next            = $nextStart
    members         = @($members.ToArray())
}

$json = $family | ConvertTo-Json -Depth 60
[IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))

$rows = foreach ($item in $members) {
    $factorParts = foreach ($factor in @($item.factors)) {
        $base = [string]$factor.base
        if ($base.Length -gt 40) {
            $base = $base.Substring(0, 16) + '...' + $base.Substring($base.Length - 12)
        }

        $exponent = 1
        if ($null -ne $factor.exponent) { $exponent = [int]$factor.exponent }
        $power = if ($exponent -gt 1) { "^$exponent" } else { '' }
        "$base$power [$($factor.status)]"
    }

    $idInfo = Get-MemberIdInfo -Id $item.member.id

    [PSCustomObject]@{
        n              = [string]$item.x
        status         = [string]$item.member.status
        digits         = [int]$item.member.digits
        member_id_kind = $idInfo.kind
        member_fid     = $idInfo.fid
        known_factors  = ($factorParts -join ' * ')
    }
}

$rows | Export-Csv -LiteralPath $csvPath -Encoding utf8

$color = if ($complete) { 'Green' } else { 'Yellow' }
Write-Host "Retrieved $($members.Count) of $Count requested members." -ForegroundColor $color
$rows | Format-Table n, status, digits, member_fid, known_factors -AutoSize -Wrap

Write-Host "Pages: $pageCount"
Write-Host "Complete: $complete"
Write-Host "Saved JSON: $jsonPath"
Write-Host "Saved CSV:  $csvPath"

if (-not $complete) {
    Write-Warning 'The requested range was only partially retrieved. Inspect the JSON next field and rerun the missing range explicitly.'
}
