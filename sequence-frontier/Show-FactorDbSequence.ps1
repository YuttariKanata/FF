[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Start = '692',

    [ValidateRange(1, 100000)]
    [int]$Type = 144,

    [string]$OutputPath = ''
)

$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot 'SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

Write-Host "Reading FactorDB sequence type $Type, start $Start (read-only)..." -ForegroundColor Cyan
$status = Get-FactorDbSequenceStatus -Start $Start -Type $Type
$view = Get-FactorDbSequenceView -Start $Start -Type $Type -Part last

$summary = [PSCustomObject][ordered]@{
    start = $Start
    type = $Type
    read_only = $true
    status = $status
    last_view = $view
    fetched_at = (Get-Date).ToUniversalTime().ToString('o')
}

$statusName = [string](Get-FactorDbProperty -InputObject $status -Name 'status')
$tracked = Get-FactorDbProperty -InputObject $status -Name 'tracked'
$canExtend = Get-FactorDbProperty -InputObject $status -Name 'can_extend'

Write-Host ''
Write-Host 'Sequence status' -ForegroundColor Cyan
Write-Host "  status: $(if ($statusName) { $statusName } else { '<not supplied>' })"
Write-Host "  tracked: $(if ($null -eq $tracked) { '<not supplied>' } else { $tracked })"
Write-Host "  can_extend: $(if ($null -eq $canExtend) { '<not supplied>' } else { $canExtend })"
Write-Host ''
Write-Host 'Raw sequence status + last-term view:' -ForegroundColor Cyan
$summary | ConvertTo-Json -Depth 40

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $outputDir = Join-Path $repoRoot 'results\sequence-frontier'
    New-Item -ItemType Directory -Force -Path $outputDir | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutputPath = Join-Path $outputDir "sequence-view-type-$Type-start-$Start-$stamp.json"
}
else {
    $parent = Split-Path -Parent $OutputPath
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
}

[IO.File]::WriteAllText($OutputPath, ($summary | ConvertTo-Json -Depth 40), [Text.UTF8Encoding]::new($false))
Write-Host "Saved read-only sequence snapshot: $OutputPath" -ForegroundColor Green
