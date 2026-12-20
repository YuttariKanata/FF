[CmdletBinding()]
param(
    [string]$FamilyJson = '',
    [ValidateSet('SNFS', 'GNFS')]
    [string]$Mode = 'SNFS',
    [ValidateRange(1, 16)]
    [int]$Threads = 8,
    [ValidatePattern('^[A-Za-z0-9_-]{1,32}$')]
    [string]$RunLabel = 'snfs-deg4',
    [switch]$Resume
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$structuredRoot = Join-Path $repoRoot 'sequence-structured'
Import-Module (Join-Path $structuredRoot 'KyneaStructure.psm1') -Force

if ([string]::IsNullOrWhiteSpace($FamilyJson)) {
    $familyDirectory = Join-Path $repoRoot 'results\sequence-frontier'
    $latest = Get-ChildItem -LiteralPath $familyDirectory -Filter 'family-2_n_1_2-2-244-*.json' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $latest) {
        throw "No K244 family JSON found in $familyDirectory. Fetch it with Get-FamilyMembers.ps1 first."
    }
    $FamilyJson = $latest.FullName
}
$FamilyJson = (Resolve-Path -LiteralPath $FamilyJson).Path

$target = Get-KyneaFamilyRecord -Path $FamilyJson
if ($target.index -ne 244) {
    throw "This initial CADO-NFS runner is pinned to K244; received K$($target.index)."
}

Write-Host 'Local Kynea snapshot verification passed.' -ForegroundColor Green
Write-Host "K_244: $($target.member_digits) digits"
Write-Host "Remaining cofactor: $($target.cofactor_digits) digits"
Write-Host "FactorDB cofactor ID: $($target.cofactor_fid)"

$headers = @{}
$token = [Environment]::GetEnvironmentVariable(
    'FF_FACTORDB_API_TOKEN',
    [EnvironmentVariableTarget]::Process
)
if (-not [string]::IsNullOrWhiteSpace($token)) {
    $headers['X-Fdb-User-Token'] = $token
}

$request = @{
    jsonrpc = '2.0'
    id = 1
    method = 'get_number'
    params = @{
        target = @{ id = [long]::Parse($target.cofactor_fid, [Globalization.CultureInfo]::InvariantCulture) }
        detail = 1
        decimal = $true
    }
}
$body = $request | ConvertTo-Json -Depth 20 -Compress
$invokeParams = @{
    Uri = 'https://factordb.com/rpc'
    Method = 'Post'
    ContentType = 'application/json'
    UserAgent = 'FF-CadoNFS/0.1 (+https://github.com/YuttariKanata/FF)'
    TimeoutSec = 60
    Headers = $headers
    HttpVersion = [Version]'1.1'
    DisableKeepAlive = $true
    Body = $body
}

Start-Sleep -Milliseconds 700
try {
    $response = Invoke-RestMethod @invokeParams
}
catch {
    $statusCode = $null
    try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
    if ($statusCode -eq 429) {
        throw 'FactorDB returned HTTP 429. Stop requests and retry later; CADO-NFS was not started.'
    }
    throw
}

if ($null -ne $response.error) {
    throw "FactorDB RPC error ($($response.error.code)): $($response.error.message)"
}
$record = $response.result
if ($null -eq $record) {
    throw 'FactorDB returned no number record; CADO-NFS was not started.'
}
if ([string]$record.status -ne 'C') {
    throw "The cofactor is no longer status C (current status: $($record.status)); refresh the family snapshot."
}
if ([string]$record.decimal -ne $target.cofactor_decimal) {
    throw 'The current FactorDB decimal differs from the local snapshot; refresh it before continuing.'
}
if ([int]$record.digits -ne $target.cofactor_digits) {
    throw 'The current FactorDB digit count differs from the local snapshot.'
}

$projects = @($record.projects | Where-Object { $null -ne $_ })
$reservedProjects = @(
    foreach ($project in $projects) {
        $reservation = $project.reservations
        if ($null -ne $reservation) {
            $reservationText = (@($reservation) | ForEach-Object { [string]$_ }) -join ','
            if (-not [string]::IsNullOrWhiteSpace($reservationText) -and
                $reservationText -notmatch '^(?i:false|0|null)$') {
                $project
            }
        }
    }
)
if ($reservedProjects.Count -gt 0) {
    $names = ($reservedProjects | ForEach-Object { [string]$_.name }) -join ', '
    throw "A reservation-managed FactorDB project exists ($names). CADO-NFS was not started."
}
if ($projects.Count -gt 0) {
    Write-Warning 'FactorDB project metadata exists; inspect it before a long computation.'
    $projects | ForEach-Object { Write-Host ("  {0} {1}" -f $_.name, $_.url) }
}
else {
    Write-Host 'FactorDB reservation check passed; no project metadata was returned.' -ForegroundColor Green
}

$wsl = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
if ($null -eq $wsl) {
    throw 'wsl.exe was not found. Install WSL2 and an Ubuntu 22.04/24.04 distribution first.'
}

$runner = Join-Path $PSScriptRoot 'run-kynea-cado.sh'
$wslRunner = (& wsl.exe --exec wslpath -a $runner).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($wslRunner)) {
    throw 'Could not translate the CADO-NFS runner path into WSL. Check that a default WSL2 distribution is installed.'
}
$wslFamilyJson = (& wsl.exe --exec wslpath -a $FamilyJson).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($wslFamilyJson)) {
    throw 'Could not translate the family JSON path into WSL.'
}

$wslArgs = @(
    '--exec', 'bash', $wslRunner,
    '--family-json', $wslFamilyJson,
    '--mode', $Mode,
    '--threads', [string]$Threads,
    '--run-label', $RunLabel
)
if ($Resume) {
    $wslArgs += '--resume'
}

Write-Host ''
Write-Host "Launching CADO-NFS through WSL2 ($Mode, $Threads threads)..." -ForegroundColor Cyan
& wsl.exe @wslArgs
if ($LASTEXITCODE -ne 0) {
    throw "CADO-NFS/WSL returned exit code $LASTEXITCODE. Inspect its Linux work directory before retrying."
}
