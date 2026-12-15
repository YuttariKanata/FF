[CmdletBinding()]
param(
    [ValidateRange(0, 1000000)]
    [int]$Start = 120,

    [ValidateRange(1, 100)]
    [int]$Count = 20,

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

$script:LastFdbCall = $null
$script:FdbUris = @(
    'https://factordb.com/rpc',
    'https://factordb.com:4059/rpc'
)
$script:FdbHeaders = @{}
$token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
if (-not [string]::IsNullOrWhiteSpace($token)) {
    $script:FdbHeaders['X-Fdb-User-Token'] = $token
}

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

    $body = $request | ConvertTo-Json -Depth 30 -Compress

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
            $requestUri = $script:FdbUris[($attempt - 1) % $script:FdbUris.Count]
            $response = Invoke-RestMethod `
                -Uri $requestUri `
                -Method Post `
                -UserAgent 'FF-BellFactor/0.3 (+https://github.com/YuttariKanata/FF)' `
                -ContentType 'application/json' `
                -Body $body `
                -TimeoutSec 60 `
                -Headers $script:FdbHeaders `
                -HttpVersion ([Version]'1.1') `
                -DisableKeepAlive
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
            Write-Warning "Temporary FactorDB transport failure during '$Method' at '$requestUri' (attempt $attempt/$maxAttempts). Retrying in $delaySeconds seconds."
            Start-Sleep -Seconds $delaySeconds
        }
    }

    if ($null -ne $response.error) {
        throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
    }
    if ($null -eq $response.result) {
        throw "FactorDB returned no result for $Method."
    }

    return $response.result
}

$end = $Start + $Count - 1
Write-Host "Fetching B($Start) ... B($end)"

$family = Invoke-FdbRpc -Method 'get_family' -Params @{
    expr    = 'B(n)'
    start   = $Start
    limit   = $Count
    factors = $true
}

$members = @($family.members)
if ($members.Count -eq 0) {
    throw 'FactorDB returned no family members.'
}
if ($members.Count -lt $Count -and $null -ne $family.next) {
    throw "FactorDB returned a partial family page ($($members.Count)/$Count members; next=$($family.next)). Re-run with a smaller -Count."
}
if ($members.Count -gt $Count) {
    throw "FactorDB returned more members than requested ($($members.Count)/$Count). Refusing to write an unexpected snapshot."
}

$jsonPath = Join-Path $outputDir "bell-B-$Start-$end.json"
$csvPath  = Join-Path $outputDir "bell-B-$Start-$end.csv"

$json = $family | ConvertTo-Json -Depth 100
[IO.File]::WriteAllText(
    $jsonPath,
    $json,
    [Text.UTF8Encoding]::new($false)
)

$rows = foreach ($m in $members) {
    $factorParts = foreach ($f in @($m.factors)) {
        $base = [string]$f.base
        $digits = [int]$f.digits

        if ($base.Length -gt 40) {
            $base = $base.Substring(0, 16) + '...' + $base.Substring($base.Length - 12)
        }
        elseif ($digits -gt $base.Length) {
            $base = "$base... ($digits digits)"
        }

        $exponent = 1
        if ($null -ne $f.exponent) {
            $exponent = [int]$f.exponent
        }
        $power = if ($exponent -gt 1) { "^$exponent" } else { '' }

        "$base$power [$($f.status)]"
    }

    [PSCustomObject]@{
        n             = [string]$m.x
        status        = [string]$m.member.status
        digits        = [int]$m.member.digits
        known_factors = $factorParts -join ' * '
        id            = [string]$m.member.id
    }
}

# PowerShell 7.7+ no longer needs -NoTypeInformation.
$rows | Export-Csv -LiteralPath $csvPath -Encoding utf8

Write-Host "`nRetrieved $($members.Count) members." -ForegroundColor Green
$rows | Format-Table n, status, digits, known_factors -AutoSize -Wrap

Write-Host "`nSaved files:"
Write-Host $jsonPath
Write-Host $csvPath
if ($null -ne $family.next) {
    Write-Host "FactorDB next index: $($family.next)"
}
